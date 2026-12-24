using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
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
/// certificate as its DTLS certificate. It's the Android app's Go transport (Pion), built
/// as a C library (<c>droplet_iphone.dll</c>, from windows-net/iphonelink) and called
/// here. The mesh key stays in .NET: the library asks it to sign each handshake.
/// One at a time per process.
/// </summary>
public sealed unsafe class IphoneTransport : IDisposable
{
    const string Lib = "droplet_iphone";

    const int EventLog = 0, EventOpened = 1, EventText = 2, EventBinary = 3, EventClosed = 4;

    static readonly Lock Gate = new();
    static IphoneTransport? current;

    readonly MeshIdentity identity;
    readonly Func<IIphoneChannel, IIphoneReceiver?> opened;
    readonly ILogger log;
    readonly ConcurrentDictionary<long, Channel> channels = new();
    int disposed;

    IphoneTransport(MeshIdentity identity, Func<IIphoneChannel, IIphoneReceiver?> opened, ILogger log)
    {
        this.identity = identity;
        this.opened = opened;
        this.log = log;
    }

    /// <summary>The UDP port it listens on.</summary>
    public int Port { get; private set; }

    /// <summary>
    /// Whether the library is here at all (a build without it, or a platform it wasn't built
    /// for, runs without the iPhone link). Null if it is, else why not.
    /// </summary>
    public static string? Unavailable()
    {
        try
        {
            if (NativeLibrary.TryLoad(Lib, typeof(IphoneTransport).Assembly, null, out var h))
            {
                NativeLibrary.Free(h);
                return null;
            }
        }
        catch (Exception e) when (e is BadImageFormatException or DllNotFoundException)
        {
        }
        return "the iPhone link's library (droplet_iphone) isn't part of this build";
    }

    /// <summary>
    /// Listens on the first free UDP port of <paramref name="port"/> to port+tries-1, with
    /// the mesh certificate. <paramref name="opened"/> gets each browser's channel once it's
    /// open and returns who receives from it. Throws <see cref="InvalidOperationException"/>
    /// saying why it can't.
    /// </summary>
    public static IphoneTransport Start(MeshIdentity identity, int port, int tries, Func<IIphoneChannel, IIphoneReceiver?> opened, ILogger? log = null)
    {
        ArgumentNullException.ThrowIfNull(identity);
        ArgumentNullException.ThrowIfNull(opened);
        if (Unavailable() is { } why)
        {
            throw new InvalidOperationException(why);
        }
        var t = new IphoneTransport(identity, opened, log ?? NullLogger.Instance);
        lock (Gate)
        {
            current?.Dispose();
            current = t;
            var der = identity.Der;
            int got;
            fixed (byte* p = der)
            {
                got = DropletIphoneListen(port, tries, p, der.Length, &OnEvent, &OnSign);
            }
            if (got <= 0)
            {
                current = null;
                throw new InvalidOperationException($"no free UDP port from {port} to {port + Math.Max(tries, 1) - 1}");
            }
            t.Port = got;
        }
        return t;
    }

    /// <summary>Stops listening and drops every connection.</summary>
    public void Dispose()
    {
        if (Interlocked.Exchange(ref disposed, 1) != 0)
        {
            return;
        }
        lock (Gate)
        {
            if (current == this)
            {
                DropletIphoneStop();
                current = null;
            }
        }
    }

    sealed class Channel(long id, string address, string dtlsFp) : IIphoneChannel
    {
        public IIphoneReceiver? Receiver { get; set; }

        public string Address => address;

        public string DtlsFp => dtlsFp;

        public long Buffered => Math.Max(0, DropletIphoneBuffered(id));

        public bool SendText(string text)
        {
            var b = Encoding.UTF8.GetBytes(text);
            return Send(b, true);
        }

        public bool SendBinary(ReadOnlySpan<byte> data) => Send(data, false);

        bool Send(ReadOnlySpan<byte> data, bool text)
        {
            fixed (byte* p = data)
            {
                return DropletIphoneSend(id, text ? 1 : 0, p, data.Length) == 0;
            }
        }

        public void Close() => DropletIphoneClose(id);
    }

    void Event(long conn, int kind, ReadOnlySpan<byte> data)
    {
        switch (kind)
        {
            case EventLog:
                log.LogInformation("{Line}", Encoding.UTF8.GetString(data));
                break;
            case EventOpened:
                {
                    var info = Json.ParseObject(data.ToArray()) ?? [];
                    var ch = new Channel(conn, info.Str("address") ?? "", info.Str("fp") ?? "");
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
            case EventText:
                if (channels.TryGetValue(conn, out var t))
                {
                    t.Receiver?.OnText(Encoding.UTF8.GetString(data));
                }
                break;
            case EventBinary:
                if (channels.TryGetValue(conn, out var b))
                {
                    b.Receiver?.OnBinary(data.ToArray());
                }
                break;
            case EventClosed:
                if (channels.TryRemove(conn, out var c))
                {
                    c.Receiver?.OnClose();
                }
                break;
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    static void OnEvent(long conn, int kind, byte* data, int length)
    {
        try
        {
            var t = Volatile.Read(ref current);
            t?.Event(conn, kind, new ReadOnlySpan<byte>(data, Math.Max(0, length)));
        }
        catch (Exception)
        {
            // never let an exception cross into Go
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    static int OnSign(byte* digest, int length, byte* output, int capacity)
    {
        try
        {
            var t = Volatile.Read(ref current);
            if (t is null)
            {
                return 0;
            }
            var sig = t.identity.SignDigest(new ReadOnlySpan<byte>(digest, length));
            if (sig.Length > capacity)
            {
                return 0;
            }
            sig.CopyTo(new Span<byte>(output, capacity));
            return sig.Length;
        }
        catch (Exception)
        {
            return 0;
        }
    }

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int DropletIphoneListen(int port, int tries, byte* cert, int certLen,
        delegate* unmanaged[Cdecl]<long, int, byte*, int, void> onEvent, delegate* unmanaged[Cdecl]<byte*, int, byte*, int, int> onSign);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern void DropletIphoneStop();

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern int DropletIphoneSend(long conn, int text, byte* data, int length);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern long DropletIphoneBuffered(long conn);

    [DllImport(Lib, CallingConvention = CallingConvention.Cdecl)]
    static extern void DropletIphoneClose(long conn);
}
