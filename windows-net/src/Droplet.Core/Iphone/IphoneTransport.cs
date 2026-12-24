using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.Text;
using System.Text.Json.Nodes;
using Droplet.Core.Common;
using Droplet.Core.Mesh;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;

namespace Droplet.Core.Iphone;

/// <summary>One browser's data channel: the transport's connection in the app, a fake in tests.</summary>
public interface IIphoneChannel
{
    /// <summary>The browser's IP address.</summary>
    string Address { get; }

    /// <summary>SHA-256 of the browser's DTLS certificate in this handshake, lowercase hex.</summary>
    string DtlsFp { get; }

    /// <summary>Sends one text frame. False when the connection is gone or the frame too large.</summary>
    bool SendText(string text);

    /// <summary>Sends one binary frame.</summary>
    bool SendBinary(ReadOnlySpan<byte> data);

    /// <summary>Bytes waiting to go.</summary>
    long Buffered { get; }

    /// <summary>Ends the connection.</summary>
    void Close();
}

/// <summary>What arrives on a channel, in order, on the transport's thread for it.</summary>
public interface IIphoneReceiver
{
    /// <summary>A text frame.</summary>
    void OnText(string text);

    /// <summary>A binary frame.</summary>
    void OnBinary(byte[] data);

    /// <summary>The channel closed (once).</summary>
    void OnClose();
}

/// <summary>
/// The iPhone link's transport (docs/iphone.md §1): a UDP port that answers a browser's
/// WebRTC connection with no signalling server, as an ICE-lite peer with the mesh
/// certificate as its DTLS certificate. It's the Android app's Go transport (Pion), run as
/// a helper process (<c>droplet-iphone.exe</c>, from windows-net/iphonelink) that this
/// talks to over its stdin and stdout; it exits when the app does. A separate process
/// because Go's runtime and .NET's don't share a process's signals and exceptions well.
/// </summary>
public sealed class IphoneTransport : IDisposable
{
    const byte InStart = 1, InText = 2, InBinary = 3, InClose = 4;
    const byte OutLog = 0, OutListening = 1, OutOpened = 2, OutText = 3, OutBinary = 4, OutFailed = 5, OutClosed = 6;

    /// <summary>The helper's file name on this platform.</summary>
    public static string HelperName => OperatingSystem.IsWindows() ? "droplet-iphone.exe" : "droplet-iphone";

    readonly Process process;
    readonly Stream input;
    readonly Func<IIphoneChannel, IIphoneReceiver?> opened;
    readonly ILogger log;
    readonly ConcurrentDictionary<ulong, Channel> channels = new();
    readonly Lock writeGate = new();
    readonly TaskCompletionSource<(int Port, string? Error)> started = new(TaskCreationOptions.RunContinuationsAsynchronously);
    int disposed;

    IphoneTransport(Process process, Func<IIphoneChannel, IIphoneReceiver?> opened, ILogger log)
    {
        this.process = process;
        this.opened = opened;
        this.log = log;
        input = process.StandardInput.BaseStream;
    }

    /// <summary>The UDP port it listens on.</summary>
    public int Port { get; private set; }

    /// <summary>
    /// Where the helper is: <paramref name="helper"/> if given, else next to the app. Null if
    /// it isn't there (a build without it runs without the iPhone link).
    /// </summary>
    public static string? Find(string? helper = null)
    {
        var path = helper ?? Path.Combine(AppContext.BaseDirectory, HelperName);
        return File.Exists(path) ? path : null;
    }

    /// <summary>
    /// Starts the helper and listens on the first free UDP port of <paramref name="port"/> to
    /// port+tries-1, with the mesh certificate. <paramref name="opened"/> gets each browser's
    /// channel once it's open and returns who receives from it. Throws
    /// <see cref="InvalidOperationException"/> saying why it can't.
    /// </summary>
    public static IphoneTransport Start(MeshIdentity identity, int port, int tries, Func<IIphoneChannel, IIphoneReceiver?> opened,
        ILogger? log = null, string? helper = null)
    {
        ArgumentNullException.ThrowIfNull(identity);
        ArgumentNullException.ThrowIfNull(opened);
        var path = Find(helper) ?? throw new InvalidOperationException($"the iPhone link's helper ({HelperName}) isn't part of this build");
        var info = new ProcessStartInfo(path)
        {
            RedirectStandardInput = true, RedirectStandardOutput = true, RedirectStandardError = true, UseShellExecute = false, CreateNoWindow = true,
        };
        Process process;
        try
        {
            process = Process.Start(info) ?? throw new InvalidOperationException("the iPhone link's helper didn't start");
        }
        catch (System.ComponentModel.Win32Exception e)
        {
            throw new InvalidOperationException($"the iPhone link's helper didn't start: {e.Message}", e);
        }
        var t = new IphoneTransport(process, opened, log ?? NullLogger.Instance);
        _ = Task.Run(t.ReadAsync);
        _ = Task.Run(t.ReadErrorsAsync);
        var cert = identity.Der;
        var key = identity.ExportKey();
        var data = new byte[8 + cert.Length + key.Length];
        BinaryPrimitives.WriteUInt16BigEndian(data, (ushort)port);
        BinaryPrimitives.WriteUInt16BigEndian(data.AsSpan(2), (ushort)Math.Max(tries, 1));
        BinaryPrimitives.WriteUInt32BigEndian(data.AsSpan(4), (uint)cert.Length);
        cert.CopyTo(data, 8);
        key.CopyTo(data, 8 + cert.Length);
        var wrote = t.Write(InStart, 0, data);
        CryptographicZero(key, data);
        if (!wrote)
        {
            t.Dispose();
            throw new InvalidOperationException("the iPhone link's helper stopped at once");
        }
        (int Port, string? Error) got;
        try
        {
            got = t.started.Task.WaitAsync(TimeSpan.FromSeconds(10)).GetAwaiter().GetResult();
        }
        catch (TimeoutException)
        {
            got = (0, "the iPhone link's helper didn't answer");
        }
        if (got.Port <= 0)
        {
            t.Dispose();
            throw new InvalidOperationException(got.Error ?? $"no free UDP port from {port}");
        }
        t.Port = got.Port;
        return t;
    }

    static void CryptographicZero(params byte[][] buffers)
    {
        foreach (var b in buffers)
        {
            System.Security.Cryptography.CryptographicOperations.ZeroMemory(b);
        }
    }

    /// <summary>Stops listening, drops every connection and ends the helper.</summary>
    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0)
        {
            return;
        }
        try
        {
            input.Dispose(); // the helper exits when its stdin closes
            if (!process.WaitForExit(2000))
            {
                process.Kill();
            }
        }
        catch (Exception e) when (e is InvalidOperationException or IOException or System.ComponentModel.Win32Exception)
        {
        }
        process.Dispose();
        foreach (var c in channels.Values)
        {
            c.Ended();
        }
        channels.Clear();
    }

    bool Write(byte kind, ulong conn, ReadOnlySpan<byte> data)
    {
        if (Volatile.Read(ref disposed) != 0)
        {
            return false;
        }
        var h = new byte[13];
        BinaryPrimitives.WriteUInt32BigEndian(h, (uint)(9 + data.Length));
        h[4] = kind;
        BinaryPrimitives.WriteUInt64BigEndian(h.AsSpan(5), conn);
        try
        {
            lock (writeGate)
            {
                input.Write(h);
                input.Write(data);
                input.Flush();
            }
            return true;
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException)
        {
            return false;
        }
    }

    async Task ReadAsync()
    {
        var output = process.StandardOutput.BaseStream;
        var h = new byte[13];
        try
        {
            while (true)
            {
                await output.ReadExactlyAsync(h).ConfigureAwait(false);
                var n = (int)BinaryPrimitives.ReadUInt32BigEndian(h);
                if (n < 9 || n - 9 > IphoneProtocol.MaxFrame + 64)
                {
                    break;
                }
                var data = new byte[n - 9];
                await output.ReadExactlyAsync(data).ConfigureAwait(false);
                Event(h[4], BinaryPrimitives.ReadUInt64BigEndian(h.AsSpan(5)), data);
            }
        }
        catch (Exception e) when (e is EndOfStreamException or IOException or ObjectDisposedException)
        {
        }
        started.TrySetResult((0, "the iPhone link's helper stopped"));
        if (Volatile.Read(ref disposed) == 0)
        {
            log.LogWarning("iphone: the iPhone link's helper stopped");
        }
        foreach (var c in channels.Values)
        {
            c.Ended();
        }
        channels.Clear();
    }

    async Task ReadErrorsAsync()
    {
        try
        {
            while (await process.StandardError.ReadLineAsync().ConfigureAwait(false) is { } line)
            {
                log.LogWarning("iphone: {Line}", line);
            }
        }
        catch (Exception e) when (e is IOException or ObjectDisposedException or InvalidOperationException)
        {
        }
    }

    sealed class Channel(IphoneTransport t, ulong id, string address, string dtlsFp) : IIphoneChannel
    {
        int closed;

        public IIphoneReceiver? Receiver { get; set; }

        public string Address => address;

        public string DtlsFp => dtlsFp;

        // the helper keeps each browser's buffer under 1 MB, and the pipe holds back the rest
        public long Buffered => 0;

        public bool SendText(string text) => Send(InText, Encoding.UTF8.GetBytes(text));

        public bool SendBinary(ReadOnlySpan<byte> data) => Send(InBinary, data);

        bool Send(byte kind, ReadOnlySpan<byte> data) =>
            Volatile.Read(ref closed) == 0 && data.Length <= IphoneProtocol.MaxFrame && t.Write(kind, id, data);

        public void Close()
        {
            if (Volatile.Read(ref closed) == 0)
            {
                t.Write(InClose, id, []);
            }
        }

        /// <summary>The connection ended: once.</summary>
        public void Ended()
        {
            if (Interlocked.Exchange(ref closed, 1) == 0)
            {
                Receiver?.OnClose();
            }
        }
    }

    void Event(byte kind, ulong conn, byte[] data)
    {
        switch (kind)
        {
            case OutLog:
                log.LogInformation("{Line}", Encoding.UTF8.GetString(data));
                break;
            case OutListening:
                started.TrySetResult((data.Length >= 2 ? BinaryPrimitives.ReadUInt16BigEndian(data) : 0, null));
                break;
            case OutFailed:
                started.TrySetResult((0, Encoding.UTF8.GetString(data)));
                break;
            case OutOpened:
                {
                    var info = Json.ParseObject(data) ?? [];
                    var ch = new Channel(this, conn, info.Str("address") ?? "", info.Str("fp") ?? "");
                    channels[conn] = ch;
                    try
                    {
                        ch.Receiver = opened(ch);
                    }
                    catch (Exception e)
                    {
                        log.LogWarning(e, "iphone: a browser's channel opened");
                        ch.Close();
                    }
                    break;
                }
            case OutText:
                if (channels.TryGetValue(conn, out var t))
                {
                    t.Receiver?.OnText(Encoding.UTF8.GetString(data));
                }
                break;
            case OutBinary:
                if (channels.TryGetValue(conn, out var b))
                {
                    b.Receiver?.OnBinary(data);
                }
                break;
            case OutClosed:
                if (channels.TryRemove(conn, out var c))
                {
                    c.Ended();
                }
                break;
        }
    }
}
