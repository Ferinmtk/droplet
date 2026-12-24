using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Droplet.Core.Common;
using Droplet.Core.Mesh;

namespace Droplet.Core.Iphone;

/// <summary>
/// The iPhone link (docs/iphone.md): the droplet web app on an iPhone talks to this PC over
/// a WebRTC data channel, with no server in between. The transport is
/// <see cref="IphoneTransport"/>; this is what goes over the channel (§3), as the
/// reference's webrtc/protocol.py and the Android app's Iphone.kt.
/// </summary>
public static partial class IphoneProtocol
{
    /// <summary>The protocol's version.</summary>
    public const int Version = 1;

    /// <summary>The UDP port: the mesh's TCP port number.</summary>
    public const int DefaultPort = MeshProtocol.DefaultPort;

    /// <summary>The web app the QR code opens.</summary>
    public const string AppUrl = "https://droplet.noxeratech.com/app/";

    /// <summary>A QR code lets a browser ask to pair for this long.</summary>
    public static readonly TimeSpan TokenTtl = TimeSpan.FromMinutes(10);

    /// <summary>Data in one binary frame (plus the 8-byte id).</summary>
    public const int Chunk = 16 * 1024;

    /// <summary>Stop sending while this much waits to go.</summary>
    public const long HighWater = 1024 * 1024;

    /// <summary>Bytes of UTF-8 in one frame.</summary>
    public const int MaxFrame = 256 * 1024;

    /// <summary>The largest file.</summary>
    public const long MaxFile = 64L * 1024 * 1024 * 1024;

    /// <summary>A channel that neither proves itself nor pairs in this long is closed.</summary>
    public static readonly TimeSpan AuthTimeout = TimeSpan.FromSeconds(30);

    /// <summary>How long a sent file waits for its answer.</summary>
    public static readonly TimeSpan AckTimeout = TimeSpan.FromSeconds(60);

    /// <summary>What this side understands besides v1.</summary>
    public static readonly IReadOnlyList<string> Features = MeshNode.Features;

    /// <summary>A file's id: 32 lowercase hex.</summary>
    [GeneratedRegex("^[0-9a-f]{32}$")]
    public static partial Regex FileId();

    [GeneratedRegex("^[0-9A-Za-z_-]{8,64}$")]
    internal static partial Regex MessageId();

    /// <summary>One frame, as it goes: compact JSON, UTF-8 (not \u escapes).</summary>
    public static string Encode(JsonObject msg) => Encoding.UTF8.GetString(Json.ToUtf8(msg));

    /// <summary>Whether a message fits in one frame.</summary>
    public static bool Fits(JsonObject msg) => Json.ToUtf8(msg).Length <= MaxFrame;

    /// <summary>What a paired app signs to prove itself: bound to this DTLS session and this nonce.</summary>
    public static byte[] AuthTranscript(string fpKey, string fpServer, string fpDtls, string nonce) =>
        Encoding.ASCII.GetBytes(string.Join('\n', "droplet-webrtc-auth-v1", fpKey, fpServer, fpDtls, nonce));

    /// <summary>Base64url with no padding.</summary>
    public static string B64Url(ReadOnlySpan<byte> raw) => Convert.ToBase64String(raw).TrimEnd('=').Replace('+', '-').Replace('/', '_');

    /// <summary>The QR code's payload (docs/iphone.md §2).</summary>
    public static JsonObject Payload(string name, string peerId, string fp, IEnumerable<string> addresses, int port, string token) => new()
    {
        ["v"] = 1, ["n"] = name.Length > 40 ? name[..40] : name, ["i"] = peerId, ["f"] = B64Url(Convert.FromHexString(fp)),
        ["a"] = Json.Array(addresses.Take(4)), ["p"] = port, ["t"] = token,
    };

    /// <summary>The link the QR code holds: the web app, with everything in the fragment (never sent to the website).</summary>
    public static string Link(string appUrl, JsonObject payload) =>
        $"{appUrl.TrimEnd('#')}#pair={B64Url(Json.ToUtf8(payload))}";
}

/// <summary>What a connection needs from the rest of the app (<see cref="IphoneBridge"/> implements it).</summary>
public interface IIphoneHost
{
    /// <summary>This PC's peer id, name and mesh fingerprint.</summary>
    (string Id, string Name, string Fp) ServerInfo();

    /// <summary>A trusted browser's entry, or null.</summary>
    TrustEntry? Browser(string fp);

    /// <summary>Whether a QR code's token is good now.</summary>
    bool TokenOk(string? token);

    /// <summary>Pairing step 1 (docs/mesh.md §9.3, as a browser).</summary>
    (int Status, JsonObject Body) PairOpen(JsonObject body);

    /// <summary>Pairing step 2.</summary>
    (int Status, JsonObject Body) PairConfirm(string rid, JsonObject body);

    /// <summary>Where a request stands.</summary>
    string PairStatus(string rid);

    /// <summary>The app gave up.</summary>
    void PairCancel(string rid);

    /// <summary>The app proved who it is.</summary>
    void Authenticated(IphoneConn conn);

    /// <summary>A message for the mesh node (the raw frame, already checked to be one).</summary>
    void Deliver(IphoneConn conn, string frame);

    /// <summary>A file arrived whole, in <paramref name="part"/>: keep it (moved away). Returns where.</summary>
    string Received(IphoneConn conn, string fid, string part, string name, string mime);

    /// <summary>Whether this file was received already.</summary>
    bool AlreadyReceived(IphoneConn conn, string fid);

    /// <summary>Where files arriving are written while they come.</summary>
    string IncomingDir { get; }

    /// <summary>The channel closed.</summary>
    void Closed(IphoneConn conn);

    /// <summary>How this PC treats the browser, for its welcome.</summary>
    JsonObject? Perm(string fp);

    /// <summary>The answer refusing a file it offers, or null to take it.</summary>
    JsonObject? RefuseFile(IphoneConn conn, JsonObject msg);

    /// <summary>A file on its way here: its start (dir "in"), progress, or its end.</summary>
    void Transfer(IphoneConn conn, string fid, string? dir = null, string? name = null, long? size = null, long? done = null,
        string? state = null, string? error = null);

    /// <summary>The name the browser says it has now: null, or the name it's known by here.</summary>
    string? Renamed(IphoneConn conn, string fp, string? name);

    /// <summary>Runs <paramref name="run"/> after <paramref name="delay"/>.</summary>
    void Schedule(TimeSpan delay, Action run);

    /// <summary>A log line.</summary>
    void Log(string message);
}

/// <summary>One browser's channel, as docs/iphone.md §3. Frames arrive in order on one thread.</summary>
[System.Diagnostics.CodeAnalysis.SuppressMessage("Design", "CA1001",
    Justification = "The semaphore holds no wait handle here (only WaitAsync is used); nothing to dispose.")]
public sealed class IphoneConn : IIphoneReceiver
{
    sealed class Incoming(string id, string name, string mime, long size, string part, FileStream output)
    {
        public string Id => id;
        public string Name => name;
        public string Mime => mime;
        public long Size => size;
        public string Part => part;
        public FileStream Output => output;
        public long Got { get; set; }
    }

    readonly IIphoneHost host;
    readonly ConcurrentDictionary<string, Incoming> incoming = new();   // by the first 16 hex of the id
    readonly ConcurrentDictionary<string, TaskCompletionSource<(bool Ok, string Why)>> waiting = new();
    readonly SemaphoreSlim sendLock = new(1, 1);
    int closed;

    /// <summary>A connection over <paramref name="channel"/>.</summary>
    public IphoneConn(IIphoneHost host, IIphoneChannel channel)
    {
        this.host = host ?? throw new ArgumentNullException(nameof(host));
        Channel = channel ?? throw new ArgumentNullException(nameof(channel));
    }

    /// <summary>The channel.</summary>
    public IIphoneChannel Channel { get; }

    /// <summary>The nonce the app signs.</summary>
    public string Nonce { get; } = Hex.Random(32);

    /// <summary>The app's key fingerprint, once it proved who it is.</summary>
    public string? Fp { get; private set; }

    /// <summary>Its name.</summary>
    public string Name { get; private set; } = "";

    /// <summary>Whether it closed.</summary>
    public bool IsClosed => Volatile.Read(ref closed) != 0;

    /// <summary>Its open pairing request.</summary>
    public string? Pairing { get; private set; }

    /// <summary>What the app understands besides v1.</summary>
    public IReadOnlyList<string> Features { get; private set; } = [];

    /// <summary>The node's link for it, once it's authenticated (set by the bridge).</summary>
    public object? Link { get; set; }

    /// <summary>The browser's address.</summary>
    public string Address => Channel.Address;

    // --- sending -----------------------------------------------------------------------

    /// <summary>Sends a message. False when it's gone or too large for a frame.</summary>
    public bool Send(JsonObject msg)
    {
        ArgumentNullException.ThrowIfNull(msg);
        if (IsClosed)
        {
            return false;
        }
        var frame = IphoneProtocol.Encode(msg);
        if (Encoding.UTF8.GetByteCount(frame) > IphoneProtocol.MaxFrame)
        {
            host.Log($"iphone: not sending a {msg.Str("t")} too large for the channel");
            return false;
        }
        try
        {
            return Channel.SendText(frame);
        }
        catch (Exception)
        {
            return false;
        }
    }

    /// <summary>Ends the connection.</summary>
    public void Close()
    {
        if (Interlocked.Exchange(ref closed, 1) != 0)
        {
            return;
        }
        if (Pairing is { } rid && Fp is null)
        {
            host.PairCancel(rid);
        }
        foreach (var f in incoming.Values)
        {
            Drop(f);
        }
        incoming.Clear();
        foreach (var w in waiting.Values)
        {
            w.TrySetResult((false, "the connection closed"));
        }
        try
        {
            Channel.Close();
        }
        catch (Exception)
        {
        }
        host.Closed(this);
    }

    static void Drop(Incoming f)
    {
        try
        {
            f.Output.Dispose();
            File.Delete(f.Part);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
        }
    }

    // --- arriving ----------------------------------------------------------------------

    /// <summary>The channel opened: say hello.</summary>
    public void Opened()
    {
        var (id, name, fp) = host.ServerInfo();
        Send(new JsonObject
        {
            ["t"] = "server-hello", ["v"] = IphoneProtocol.Version, ["id"] = id, ["name"] = name, ["os"] = MeshProtocol.Os, ["fp"] = fp,
            ["nonce"] = Nonce,
        });
        host.Schedule(IphoneProtocol.AuthTimeout, () =>
        {
            if (Fp is null && Pairing is null && !IsClosed)
            {
                host.Log($"iphone: {Address} didn't say who it is; closing");
                Close();
            }
        });
    }

    /// <inheritdoc/>
    public void OnClose() => Close();

    /// <inheritdoc/>
    public void OnBinary(byte[] data)
    {
        ArgumentNullException.ThrowIfNull(data);
        if (IsClosed || Fp is null || data.Length < 8)
        {
            return;
        }
        Chunk(data);
    }

    /// <inheritdoc/>
    public void OnText(string text)
    {
        if (IsClosed || text is null || text.Length > IphoneProtocol.MaxFrame)
        {
            return;
        }
        if (Json.ParseObject(text) is not { } msg)
        {
            return;
        }
        var t = msg.Str("t");
        switch (t)
        {
            case "ping":
                Send(new JsonObject { ["t"] = "pong" });
                return;
            case "auth":
                Auth(msg);
                return;
            case "pair":
                Pair(msg);
                return;
            case "pair-confirm":
                PairConfirm(msg);
                return;
            case "pair-cancel":
                if (Pairing is { } rid)
                {
                    host.PairCancel(rid);
                }
                return;
        }
        if (Fp is null)
        {
            return; // nothing else before it has said who it is
        }
        switch (t)
        {
            case "file":
                FileOffer(msg);
                break;
            case "file-end":
                FileEnd(msg);
                break;
            case "ack" or "nack":
                if (msg.Str("id") is { } aid && waiting.TryGetValue(aid, out var w))
                {
                    var err = msg.Str("error") ?? "";
                    w.TrySetResult((t == "ack", err.Length > 200 ? err[..200] : err));
                }
                host.Deliver(this, text);
                break;
            case "refused":
                // the app paused sharing with this PC: a file it was sent waits, and goes on resume
                if (msg.Str("id") is { } rid2 && waiting.TryGetValue(rid2, out var wr))
                {
                    var why = msg.Str("why") == Perms.WhyPaused ? "paused" : "denied";
                    var err = msg.Str("error") ?? "";
                    wr.TrySetResult((false, $"{why}: {(err.Length > 200 ? err[..200] : err)}"));
                }
                host.Deliver(this, text);
                break;
            case "cancel":
                Cancelled(msg);
                host.Deliver(this, text);
                break;
            case "text" or "unpair" or "ring" or "ring-stop" or "perm" or "link" or "rename":
                host.Deliver(this, text);
                break;
            case "clip":
                if (msg["text"] is JsonValue v && v.TryGetValue<string>(out _))
                {
                    host.Deliver(this, text);
                }
                else if (msg.Str("id") is { } cid)
                {
                    Send(new JsonObject { ["t"] = "nack", ["id"] = cid.Length > 64 ? cid[..64] : cid, ["error"] = "no text" });
                }
                break;
        }
    }

    // --- who it is ---------------------------------------------------------------------

    void Auth(JsonObject msg)
    {
        if (Fp is not null)
        {
            return;
        }
        byte[] spki, sig;
        try
        {
            spki = TrustEntry.P256Spki(msg.Str("key"));
            var s = msg.Str("sig") ?? throw new FormatException();
            sig = Convert.FromBase64String(s);
        }
        catch (FormatException)
        {
            Send(new JsonObject { ["t"] = "auth-failed", ["error"] = "malformed", ["paired"] = false });
            return;
        }
        var keyFp = Fingerprint.Of(spki);
        if (host.Browser(keyFp) is not { } entry)
        {
            Send(new JsonObject { ["t"] = "auth-failed", ["error"] = "this device isn't paired with it", ["paired"] = false });
            return;
        }
        var (id, myName, myFp) = host.ServerInfo();
        if (!Certificates.VerifyKey(spki, sig, IphoneProtocol.AuthTranscript(keyFp, myFp, Channel.DtlsFp, Nonce)))
        {
            host.Log($"iphone: {entry.Name} at {Address} failed the challenge");
            Send(new JsonObject { ["t"] = "auth-failed", ["error"] = "the proof didn't check out", ["paired"] = true });
            Close();
            return;
        }
        Name = host.Renamed(this, keyFp, msg.Str("name")) ?? entry.Name;
        Features = (msg.Strings("features") ?? []).Take(20).ToList();
        Fp = keyFp;
        Pairing = null;
        var welcome = new JsonObject
        {
            ["t"] = "welcome", ["v"] = IphoneProtocol.Version, ["id"] = id, ["name"] = myName, ["os"] = MeshProtocol.Os, ["caps"] = new JsonArray(),
            ["features"] = Json.Array(IphoneProtocol.Features),
        };
        if (host.Perm(keyFp) is { } perm)
        {
            welcome["perm"] = perm;
        }
        Send(welcome);
        host.Log($"iphone: {entry.Name} connected from {Address}");
        host.Authenticated(this);
    }

    void Pair(JsonObject msg)
    {
        if (Fp is not null || Pairing is not null)
        {
            return;
        }
        if (!host.TokenOk(msg.Str("token")))
        {
            Send(new JsonObject { ["t"] = "pair-failed", ["error"] = "this pairing code has expired: show a new QR code and scan it" });
            return;
        }
        var (status, output) = host.PairOpen(msg);
        if (status != 200 || output.Str("request") is not { } rid)
        {
            Send(new JsonObject { ["t"] = "pair-failed", ["error"] = output.Str("error") is { Length: > 0 } e ? e : $"refused ({status})" });
            return;
        }
        Pairing = rid;
        Send(new JsonObject { ["t"] = "pair-nonce", ["request"] = rid, ["nonce"] = output.Str("nonce") });
    }

    void PairConfirm(JsonObject msg)
    {
        if (Pairing is not { } rid || Fp is not null)
        {
            return;
        }
        var (status, output) = host.PairConfirm(rid, msg);
        if (status != 200)
        {
            Pairing = null;
            Send(new JsonObject { ["t"] = "pair-failed", ["error"] = output.Str("error") is { Length: > 0 } e ? e : $"refused ({status})" });
            return;
        }
        Send(new JsonObject { ["t"] = "pair-state", ["state"] = PairState.Waiting });
        WatchPairing(rid, PairState.Waiting);
    }

    void WatchPairing(string rid, string last)
    {
        host.Schedule(TimeSpan.FromMilliseconds(500), () =>
        {
            if (IsClosed || Pairing != rid)
            {
                return;
            }
            var state = host.PairStatus(rid);
            if (state != last)
            {
                Send(new JsonObject { ["t"] = "pair-state", ["state"] = state });
            }
            if (state == PairState.Waiting)
            {
                WatchPairing(rid, state);
            }
        });
    }

    // --- files arriving ------------------------------------------------------------------

    void FileOffer(JsonObject msg)
    {
        if (msg.Str("id") is not { } fid || !IphoneProtocol.FileId().IsMatch(fid))
        {
            return;
        }
        var size = msg["size"] is JsonValue sv && sv.TryGetValue<long>(out var n) ? n : -1;
        if (size < 0 || size > IphoneProtocol.MaxFile)
        {
            Send(new JsonObject { ["t"] = "nack", ["id"] = fid, ["error"] = "bad size" });
            return;
        }
        if (host.RefuseFile(this, msg) is { } no)
        {
            Send(no); // files are off for it, or it's paused: its data frames are dropped
            return;
        }
        if (host.AlreadyReceived(this, fid))
        {
            Send(new JsonObject { ["t"] = "ack", ["id"] = fid });
            return;
        }
        var key = fid[..16];
        if (incoming.ContainsKey(key))
        {
            return;
        }
        var name = SafeName.Of(msg.Str("name"));
        var mime = msg.Str("mime") is { Length: <= 100 } m && m.Contains('/', StringComparison.Ordinal) ? m : "application/octet-stream";
        var dir = host.IncomingDir;
        string part;
        FileStream output;
        try
        {
            Directory.CreateDirectory(dir);
            if (size > new DriveInfo(Path.GetFullPath(dir)).AvailableFreeSpace)
            {
                Send(new JsonObject { ["t"] = "nack", ["id"] = fid, ["error"] = "not enough space on the PC" });
                return;
            }
            part = Path.Combine(dir, $".iphone-{Fp![..16]}-{fid}.part");
            output = new FileStream(part, FileMode.Create, FileAccess.Write, FileShare.None);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or ArgumentException)
        {
            Send(new JsonObject { ["t"] = "nack", ["id"] = fid, ["error"] = $"can't save it: {e.Message}" });
            return;
        }
        incoming[key] = new Incoming(fid, name, mime, size, part, output);
        host.Transfer(this, fid, dir: "in", name: name, size: size, done: 0, state: TransferState.Active);
    }

    void Chunk(byte[] data)
    {
        var key = Convert.ToHexStringLower(data, 0, 8);
        if (!incoming.TryGetValue(key, out var f))
        {
            return;
        }
        var body = data.Length - 8;
        f.Got += body;
        if (f.Got > f.Size)
        {
            Stop(f, "more data than it said");
            return;
        }
        try
        {
            f.Output.Write(data, 8, body);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException)
        {
            Stop(f, $"can't save it: {e.Message}");
            return;
        }
        host.Transfer(this, f.Id, done: f.Got);
    }

    /// <summary>Stops taking a file and deletes what came; <paramref name="why"/> (if any) goes back as a nack.</summary>
    void Stop(Incoming f, string? why, string state = TransferState.Failed)
    {
        incoming.TryRemove(f.Id[..16], out _);
        Drop(f);
        host.Transfer(this, f.Id, state: state, error: why);
        if (why is not null)
        {
            Send(new JsonObject { ["t"] = "nack", ["id"] = f.Id, ["error"] = why });
        }
    }

    /// <summary>The app cancelled a file: one it was sending (drop what came) or one it was being sent.</summary>
    void Cancelled(JsonObject msg)
    {
        if (msg.Str("id") is not { } fid || !IphoneProtocol.FileId().IsMatch(fid))
        {
            return;
        }
        if (incoming.TryGetValue(fid[..16], out var f) && f.Id == fid)
        {
            Stop(f, null, TransferState.Cancelled);
        }
        if (waiting.TryGetValue(fid, out var w))
        {
            w.TrySetResult((false, $"cancelled: {(Name.Length > 0 ? Name : "the iPhone")} cancelled it"));
        }
    }

    /// <summary>Cancelled here: stop taking the file, delete it, and tell the app.</summary>
    public bool CancelReceive(string fid)
    {
        if (fid is null || fid.Length < 16 || !incoming.TryGetValue(fid[..16], out var f) || f.Id != fid)
        {
            return false;
        }
        Stop(f, null, TransferState.Cancelled);
        Send(new JsonObject { ["t"] = "cancel", ["id"] = fid });
        return true;
    }

    /// <summary>Whether this file is arriving from it now.</summary>
    public bool Receiving(string fid) => fid is { Length: >= 16 } && incoming.TryGetValue(fid[..16], out var f) && f.Id == fid;

    void FileEnd(JsonObject msg)
    {
        if (msg.Str("id") is not { } fid || !IphoneProtocol.FileId().IsMatch(fid) || !incoming.TryGetValue(fid[..16], out var f) || f.Id != fid)
        {
            return;
        }
        if (f.Got != f.Size)
        {
            Stop(f, $"got {f.Got} of {f.Size} bytes");
            return;
        }
        incoming.TryRemove(fid[..16], out _);
        try
        {
            f.Output.Dispose();
            host.Received(this, fid, f.Part, f.Name, f.Mime);
        }
        catch (Exception e)
        {
            Drop(f);
            host.Transfer(this, fid, state: TransferState.Failed, error: e.Message);
            Send(new JsonObject { ["t"] = "nack", ["id"] = fid, ["error"] = $"can't save it: {e.Message}" });
            return;
        }
        host.Transfer(this, fid, done: f.Size, state: TransferState.Done);
        Send(new JsonObject { ["t"] = "ack", ["id"] = fid });
    }

    // --- files leaving -------------------------------------------------------------------

    /// <summary>
    /// Sends a file: "ok" once the browser acknowledged it, else why not: "refused: …" when it
    /// refused it for good, "paused: …" or "cancelled…" as the node's delivery expects, else
    /// why it stopped (it's tried again). <paramref name="stop"/> is checked between frames.
    /// </summary>
    public async Task<string> SendFileAsync(string fid, string name, long size, string mime, Func<Stream> open,
        Func<string?>? stop = null, Action<long>? progress = null, CancellationToken ct = default)
    {
        ArgumentNullException.ThrowIfNull(fid);
        ArgumentNullException.ThrowIfNull(open);
        stop ??= () => null;
        await sendLock.WaitAsync(ct).ConfigureAwait(false);
        var w = new TaskCompletionSource<(bool Ok, string Why)>(TaskCreationOptions.RunContinuationsAsynchronously);
        waiting[fid] = w;
        try
        {
            if (IsClosed)
            {
                return "the connection closed";
            }
            if (!Send(new JsonObject { ["t"] = "file", ["id"] = fid, ["name"] = name, ["size"] = size, ["mime"] = mime }))
            {
                return "the connection closed";
            }
            var key = Convert.FromHexString(fid[..16]);
            long sent = 0;
            var buf = new byte[8 + IphoneProtocol.Chunk];
            key.CopyTo(buf, 0);
            await using (var input = open())
            {
                while (sent < size)
                {
                    while (!IsClosed && !w.Task.IsCompleted && Channel.Buffered > IphoneProtocol.HighWater && stop() is null)
                    {
                        await Task.Delay(5, ct).ConfigureAwait(false);
                    }
                    if (stop() is { } why)
                    {
                        return why;
                    }
                    if (IsClosed || w.Task.IsCompleted)
                    {
                        break;
                    }
                    var n = await input.ReadAsync(buf.AsMemory(8, (int)Math.Min(IphoneProtocol.Chunk, size - sent)), ct).ConfigureAwait(false);
                    if (n <= 0)
                    {
                        return "refused: the file got shorter while it was sent";
                    }
                    if (!Channel.SendBinary(buf.AsSpan(0, 8 + n)))
                    {
                        break;
                    }
                    sent += n;
                    progress?.Invoke(sent);
                }
            }
            if (w.Task.IsCompleted)
            {
                var (ok, why) = w.Task.Result;
                if (!ok && (why.StartsWith("paused:", StringComparison.Ordinal) || why.StartsWith("cancelled", StringComparison.Ordinal)))
                {
                    return why;
                }
                return ok ? "ok" : $"refused: {why}";
            }
            if (IsClosed || sent < size)
            {
                return $"the connection closed at {sent} bytes";
            }
            Send(new JsonObject { ["t"] = "file-end", ["id"] = fid });
            var deadline = DateTimeOffset.UtcNow + IphoneProtocol.AckTimeout;
            while (!w.Task.IsCompleted)
            {
                try
                {
                    await w.Task.WaitAsync(TimeSpan.FromMilliseconds(200), ct).ConfigureAwait(false);
                }
                catch (TimeoutException)
                {
                }
                if (w.Task.IsCompleted)
                {
                    break;
                }
                if (stop() is { } why)
                {
                    return why;
                }
                if (DateTimeOffset.UtcNow > deadline)
                {
                    return "no answer";
                }
            }
            var (done, reason) = w.Task.Result;
            if (done)
            {
                return "ok";
            }
            if (reason == "the connection closed" || reason.StartsWith("paused:", StringComparison.Ordinal) || reason.StartsWith("cancelled", StringComparison.Ordinal))
            {
                return reason;
            }
            return $"refused: {reason}";
        }
        catch (IOException e)
        {
            return $"refused: can't read it: {e.Message}";
        }
        finally
        {
            waiting.TryRemove(fid, out _);
            sendLock.Release();
        }
    }
}
