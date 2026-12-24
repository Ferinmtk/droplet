using System.Collections.Concurrent;
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Droplet.Core.Common;
using Droplet.Core.Mesh;
using Microsoft.Extensions.Logging;

namespace Droplet.Core.Iphone;

/// <summary>
/// The iPhone link in the mesh node (the reference's webrtc/bridge.py): the QR code, pairing
/// through the node's own requests, and each connected iPhone as a link like any other
/// (things for it wait in the outbox until it connects, which is when the web app is open).
/// </summary>
public sealed class IphoneBridge : IIphoneHost, IDisposable
{
    readonly MeshNode node;
    readonly ILogger log;
    readonly string appUrl;
    readonly ConcurrentDictionary<string, DateTimeOffset> tokens = new();
    readonly ConcurrentDictionary<IphoneConn, byte> conns = new();
    readonly CancellationTokenSource stop = new();
    IphoneTransport? transport;

    internal IphoneBridge(MeshNode node, ILogger log, string? appUrl = null)
    {
        this.node = node;
        this.log = log;
        this.appUrl = string.IsNullOrEmpty(appUrl) ? IphoneProtocol.AppUrl : appUrl;
    }

    /// <summary>The UDP port it listens on (0 until the transport has started, or with none).</summary>
    public int Port => transport?.Port ?? FixedPort;

    /// <summary>For tests with no transport: the port the QR code says.</summary>
    internal int FixedPort { get; set; }

    /// <summary>The connected iPhones that proved who they are.</summary>
    public IReadOnlyList<IphoneConn> Connected => conns.Keys.Where(c => c.Fp is not null && !c.IsClosed).ToList();

    /// <summary>Starts the transport on the first free UDP port from <paramref name="port"/>. Throws <see cref="InvalidOperationException"/> saying why it can't.</summary>
    internal void Start(int port, int tries, string? helper = null)
    {
        transport = IphoneTransport.Start(node.Identity, port, tries, Opened, log, helper);
    }

    /// <summary>A browser's channel opened (the transport, or a test's fake).</summary>
    public IphoneConn Opened(IIphoneChannel channel)
    {
        var conn = new IphoneConn(this, channel);
        conns[conn] = 0;
        conn.Opened();
        return conn;
    }

    /// <inheritdoc/>
    public void Dispose()
    {
        stop.Cancel();
        foreach (var c in conns.Keys)
        {
            c.Close();
        }
        transport?.Dispose();
        stop.Dispose();
    }

    // --- the QR code ----------------------------------------------------------------------

    /// <summary>A new one-time token, good for <see cref="IphoneProtocol.TokenTtl"/>.</summary>
    public string NewToken()
    {
        var token = IphoneProtocol.B64Url(RandomNumberGenerator.GetBytes(16));
        var now = DateTimeOffset.UtcNow;
        foreach (var (t, exp) in tokens)
        {
            if (exp <= now)
            {
                tokens.TryRemove(t, out _);
            }
        }
        tokens[token] = now + IphoneProtocol.TokenTtl;
        return token;
    }

    /// <summary>LAN addresses first (IPv4: the transport is), then a tailnet address.</summary>
    public List<string> Addresses()
    {
        var found = node.LocalAddresses().Where(a => System.Net.IPAddress.TryParse(a, out var ip) &&
            ip.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork && !System.Net.IPAddress.IsLoopback(ip)).ToList();
        return [.. found.Where(a => !Common.Addresses.IsTailnet(a)).Take(3), .. found.Where(Common.Addresses.IsTailnet).Take(1)];
    }

    /// <summary>The link for the QR code (with a new token), or null when this PC has no address an iPhone could reach.</summary>
    public string? QrLink()
    {
        var a = Addresses();
        if (a.Count == 0 || Port == 0)
        {
            return null;
        }
        return IphoneProtocol.Link(appUrl, IphoneProtocol.Payload(node.Name, node.PeerId, node.Identity.Fingerprint, a, Port, NewToken()));
    }

    // --- IIphoneHost -----------------------------------------------------------------------

    /// <inheritdoc/>
    public (string Id, string Name, string Fp) ServerInfo() => (node.PeerId, node.Name, node.Identity.Fingerprint);

    /// <inheritdoc/>
    public TrustEntry? Browser(string fp) => node.Trust.Get(fp) is { IsBrowser: true } e ? e : null;

    /// <inheritdoc/>
    public bool TokenOk(string? token) => token is not null && tokens.TryGetValue(token, out var exp) && exp > DateTimeOffset.UtcNow;

    /// <inheritdoc/>
    public (int Status, JsonObject Body) PairOpen(JsonObject body)
    {
        ArgumentNullException.ThrowIfNull(body);
        var b = new JsonObject();
        foreach (var k in new[] { "key", "name", "os", "commit" })
        {
            if (body[k] is { } v)
            {
                b[k] = v.DeepClone();
            }
        }
        if (string.IsNullOrEmpty(b.Str("os")))
        {
            b["os"] = "ios";
        }
        return node.Incoming.Open(b, node.PeerId, node.Name, browser: true);
    }

    /// <inheritdoc/>
    public (int Status, JsonObject Body) PairConfirm(string rid, JsonObject body)
    {
        ArgumentNullException.ThrowIfNull(body);
        var b = new JsonObject();
        foreach (var k in new[] { "nonce", "sig" })
        {
            if (body[k] is { } v)
            {
                b[k] = v.DeepClone();
            }
        }
        return node.Incoming.Confirm(rid, b);
    }

    /// <inheritdoc/>
    public string PairStatus(string rid) => node.Incoming.Status(rid).Body.Str("state") ?? PairState.Expired;

    /// <inheritdoc/>
    public void PairCancel(string rid) => node.Incoming.Cancel(rid);

    /// <inheritdoc/>
    public void Authenticated(IphoneConn conn) => node.AddBrowserLink(conn);

    /// <inheritdoc/>
    public void Deliver(IphoneConn conn, string frame)
    {
        ArgumentNullException.ThrowIfNull(conn);
        (conn.Link as BrowserSocket)?.Push(frame);
    }

    /// <inheritdoc/>
    public string Received(IphoneConn conn, string fid, string part, string name, string mime)
    {
        ArgumentNullException.ThrowIfNull(conn);
        var entry = node.Trust.Get(conn.Fp) ?? throw new InvalidOperationException("not trusted any more");
        return node.BrowserReceived(entry, fid, part, name);
    }

    /// <inheritdoc/>
    public bool AlreadyReceived(IphoneConn conn, string fid) => conn?.Fp is { } fp && node.Completed.Has(fp, fid) is not null;

    /// <inheritdoc/>
    public string IncomingDir => node.IncomingDir;

    /// <inheritdoc/>
    public void Closed(IphoneConn conn)
    {
        ArgumentNullException.ThrowIfNull(conn);
        conns.TryRemove(conn, out _);
        if (conn.Link is BrowserSocket s)
        {
            s.Ended();
            log.LogInformation("iphone: {Who} disconnected", conn.Name);
        }
    }

    /// <inheritdoc/>
    public JsonObject? Perm(string fp) => node.PermFor(fp);

    /// <inheritdoc/>
    public JsonObject? RefuseFile(IphoneConn conn, JsonObject msg)
    {
        ArgumentNullException.ThrowIfNull(conn);
        ArgumentNullException.ThrowIfNull(msg);
        var entry = node.Trust.Get(conn.Fp);
        if (Perms.Check(entry, new JsonObject { ["t"] = "file" }, node.PausedAll) is not { } no)
        {
            return null;
        }
        var text = Perms.RefusalText(node.Name, no.Why, no.Cap);
        log.LogInformation("iphone: refused a file from {Who}: {Why}", conn.Name, no.Why == Perms.WhyPaused ? "paused" : "files are off");
        var fid = msg.Str("id");
        return no.Why == Perms.WhyPaused
            ? new JsonObject { ["t"] = "refused", ["re"] = "file", ["id"] = fid, ["cap"] = no.Cap, ["why"] = no.Why, ["error"] = text }
            : new JsonObject { ["t"] = "nack", ["id"] = fid, ["error"] = text, ["cap"] = no.Cap, ["why"] = no.Why };
    }

    /// <inheritdoc/>
    public void Transfer(IphoneConn conn, string fid, string? dir = null, string? name = null, long? size = null, long? done = null,
        string? state = null, string? error = null)
    {
        if (conn?.Fp is not { } fp)
        {
            return;
        }
        node.BrowserTransfer(fp, conn.Name, fid, dir, name, size, done, state, error);
    }

    /// <inheritdoc/>
    public string? Renamed(IphoneConn conn, string fp, string? name)
    {
        if (node.Trust.Rename(fp, name) is not { } e)
        {
            return null;
        }
        log.LogInformation("iphone: the iPhone is called {Name} now", e.Name);
        return e.Name;
    }

    /// <inheritdoc/>
    public void Schedule(TimeSpan delay, Action run)
    {
        ArgumentNullException.ThrowIfNull(run);
        _ = Task.Delay(delay, stop.Token).ContinueWith(t =>
        {
            if (!t.IsCanceled)
            {
                try
                {
                    run();
                }
                catch (Exception e)
                {
                    log.LogWarning(e, "iphone: a timer");
                }
            }
        }, TaskScheduler.Default);
    }

    /// <inheritdoc/>
    public void Log(string message) => log.LogInformation("{Message}", message);

    /// <summary>Cancelled here: an incoming file from an iPhone.</summary>
    public bool CancelReceive(string fid) => conns.Keys.Any(c => c.Receiving(fid) && c.CancelReceive(fid));
}
