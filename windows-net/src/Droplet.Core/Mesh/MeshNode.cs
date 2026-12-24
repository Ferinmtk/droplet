using System.Collections.Concurrent;
using System.Net.Sockets;
using System.Net.WebSockets;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.RegularExpressions;
using Droplet.Core.Common;
using Droplet.Core.Iphone;
using Droplet.Core.Platform;
using Droplet.Core.Remote;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;

namespace Droplet.Core.Mesh;

/// <summary>No route reaches the peer right now.</summary>
public sealed class NoRouteException(string message) : Exception(message);

/// <summary>
/// What the mesh needs from the rest of the app: who this device is, and the hub.
/// Every hub call may throw.
/// </summary>
public interface IMeshHost
{
    /// <summary>The capabilities to announce (what's switched on and works).</summary>
    IReadOnlyList<string> MeshCaps { get; }

    /// <summary>This device's name.</summary>
    string DeviceName { get; }

    /// <summary>This device's id on its hub, once let in; null otherwise.</summary>
    string? HubDeviceId { get; }

    /// <summary>The hub's id, once let in; null otherwise.</summary>
    string? HubId { get; }

    /// <summary>The latest state published, by kind (media...), for new links.</summary>
    IReadOnlyDictionary<string, JsonNode?> LastStates { get; }

    /// <summary>Whether the hub's live connection is up.</summary>
    bool HubConnected { get; }

    /// <summary>Whether a device has a live connection to the hub now.</summary>
    bool HubOnline(string deviceId);

    /// <summary>Sends a message over the hub's live connection.</summary>
    Task<bool> HubSendAsync(JsonObject message);

    /// <summary>A chat message through the hub (<c>POST /text</c>), held for an offline device.</summary>
    Task HubTextAsync(string deviceId, string body, CancellationToken ct);

    /// <summary>A file through the hub (<c>POST /upload?to=</c>), held for an offline device.</summary>
    Task HubUploadAsync(string deviceId, string path, string name, string mime, CancellationToken ct);

    /// <summary>Rings a device through the hub's ring API (which also reaches a closed app by push).</summary>
    Task HubRingAsync(string deviceId, bool stopRing, CancellationToken ct);

    /// <summary>Pause everything (docs/mesh.md §9.9): nothing is shared with any device. Kept by the host, so it survives a restart.</summary>
    bool PausedEverything { get; }

    /// <summary>Pauses (or resumes) everything, and keeps it.</summary>
    void SetPausedEverything(bool on);

    /// <summary>
    /// Gives this device a new name, already checked, and keeps it (docs/mesh.md §9.11). With a
    /// hub, the hub names it: the app renames it there first. Throws when it can't.
    /// </summary>
    void SetDeviceName(string name) => throw new NotSupportedException("this device is renamed in Settings");
}

/// <summary>A host with no hub: the mesh alone.</summary>
public class NoHubHost(string deviceName, IReadOnlyList<string>? caps = null) : IMeshHost
{
    string? renamed;

    /// <inheritdoc/>
    public virtual IReadOnlyList<string> MeshCaps => caps ?? [];

    /// <inheritdoc/>
    public virtual string DeviceName => Volatile.Read(ref renamed) ?? deviceName;

    /// <inheritdoc/>
    public virtual void SetDeviceName(string name) => Volatile.Write(ref renamed, name);

    /// <inheritdoc/>
    public virtual string? HubDeviceId => null;

    /// <inheritdoc/>
    public virtual string? HubId => null;

    /// <inheritdoc/>
    public virtual IReadOnlyDictionary<string, JsonNode?> LastStates => new Dictionary<string, JsonNode?>();

    /// <inheritdoc/>
    public virtual bool HubConnected => false;

    /// <inheritdoc/>
    public virtual bool HubOnline(string deviceId) => false;

    /// <inheritdoc/>
    public virtual Task<bool> HubSendAsync(JsonObject message) => Task.FromResult(false);

    /// <inheritdoc/>
    public virtual Task HubTextAsync(string deviceId, string body, CancellationToken ct) => throw new NoRouteException("no hub");

    /// <inheritdoc/>
    public virtual Task HubUploadAsync(string deviceId, string path, string name, string mime, CancellationToken ct) =>
        throw new NoRouteException("no hub");

    /// <inheritdoc/>
    public virtual Task HubRingAsync(string deviceId, bool stopRing, CancellationToken ct) => throw new NoRouteException("no hub");

    bool pausedEverything;

    /// <inheritdoc/>
    public virtual bool PausedEverything => Volatile.Read(ref pausedEverything);

    /// <inheritdoc/>
    public virtual void SetPausedEverything(bool on) => Volatile.Write(ref pausedEverything, on);
}

/// <summary>How a mesh node is set up.</summary>
public sealed record MeshOptions
{
    /// <summary>The trust list (and, with the file store, the identity).</summary>
    public required string ConfigDir { get; init; }

    /// <summary>Outbox, chat, the record of received files, files being sent.</summary>
    public required string DataDir { get; init; }

    /// <summary>Where files sent directly are saved.</summary>
    public required string Downloads { get; init; }

    /// <summary>A fixed port; null for the first free one in 1739–1749.</summary>
    public int? Port { get; init; }

    /// <summary>Bytes a second when serving files; 0 for no limit.</summary>
    public long MaxRate { get; init; }

    /// <summary>Announce and browse over mDNS.</summary>
    public bool Announce { get; init; } = true;

    /// <summary>This machine's LAN addresses, the main one first.</summary>
    public Func<IReadOnlyList<string>> LocalAddresses { get; init; } = Addresses.Lan;

    /// <summary>This machine's IPv4 default gateways: on a phone's hotspot, the phone.</summary>
    public Func<IReadOnlyList<string>> Gateways { get; init; } = Addresses.Gateways;

    /// <summary>How often the outbox looks for routes (and at once when a peer or the hub appears).</summary>
    public TimeSpan RetryEvery { get; init; } = TimeSpan.FromSeconds(15);

    /// <summary>Where the identity is kept; default: <see cref="FileIdentityStore"/> in <see cref="ConfigDir"/>.</summary>
    public IIdentityStore? IdentityStore { get; init; }

    /// <summary>Logging.</summary>
    public ILoggerFactory? LoggerFactory { get; init; }

    /// <summary>
    /// Listen for iPhones (docs/iphone.md) on UDP, from <see cref="IphonePort"/> (or the mesh
    /// port) up to 1749. Needs the transport's library; without it the node runs without the iPhone link.
    /// </summary>
    public bool Iphone { get; init; }

    /// <summary>The iPhone link's first UDP port to try; null for the mesh port's number.</summary>
    public int? IphonePort { get; init; }

    /// <summary>The web app the iPhone QR code opens.</summary>
    public string? IphoneAppUrl { get; init; }

    /// <summary>Where the iPhone link's helper process is; null for next to the app.</summary>
    public string? IphoneHelper { get; init; }
}

/// <summary>A pairing this device started: what to show while the owner compares the codes.</summary>
/// <param name="Request">Its id.</param>
/// <param name="Code">The code.</param>
/// <param name="PeerId">The peer's id.</param>
/// <param name="PeerName">The peer's name.</param>
/// <param name="PeerFp">The peer's fingerprint.</param>
/// <param name="Address">Where it was reached.</param>
public sealed record PairStart(string Request, string Code, string PeerId, string PeerName, string PeerFp, string Address);

/// <summary>
/// The mesh peer (docs/mesh.md): links to other devices, what arrives over them, and how
/// messages leave. For each message this device sends, the first route that works:
/// <list type="number">
/// <item>direct LAN: an open link, or a new one to an address from mDNS or one that worked before;</item>
/// <item>direct tailnet: the peer's tailnet address, from the hub's roster;</item>
/// <item>through the hub, when it's connected and knows the peer;</item>
/// <item>the hub's mailbox, when the hub knows the peer but the peer is offline;</item>
/// <item>the outbox: kept here, and sent when the peer or the hub appears.</item>
/// </list>
/// Live control (<c>input</c>, <c>media</c>, <c>cmd</c>), <c>clip</c> and <c>ring</c> use
/// 1–3 only; chat and files use 1–5. Each peer's queue goes out in order.
/// </summary>
public sealed partial class MeshNode : IMeshServerHandler, IAsyncDisposable
{
    static readonly TimeSpan LanTimeout = TimeSpan.FromSeconds(1.5);
    static readonly TimeSpan TailnetTimeout = TimeSpan.FromSeconds(4);
    static readonly TimeSpan AckTimeout = TimeSpan.FromSeconds(10);
    static readonly TimeSpan Stall = TimeSpan.FromSeconds(60);
    static readonly TimeSpan IdleClose = TimeSpan.FromSeconds(300);

    /// <summary>
    /// Accepting a pairing request trusts the other device at once, but it trusts this one only
    /// when its own owner has confirmed the code and it has polled for the answer: seconds, or
    /// minutes, later. Until then its TLS refuses this device's certificate. So for this long
    /// after accepting, a peer that can't be reached directly is tried again every
    /// <see cref="PairRetry"/> instead of every <see cref="MeshOptions.RetryEvery"/>.
    /// </summary>
    internal static readonly TimeSpan PairGrace = TimeSpan.FromSeconds(120);
    internal static readonly TimeSpan PairRetry = TimeSpan.FromSeconds(2);
    static readonly string[] Live = ["input", "media", "cmd"];

    /// <summary>
    /// What this peer understands besides v1 (docs/mesh.md §9.11), in its hello as <c>features</c>:
    /// <c>cancel</c> (stop a transfer), <c>link</c> (a web link, opened on your own devices), <c>rename</c>.
    /// </summary>
    public static readonly IReadOnlyList<string> Features = ["cancel", "link", "rename"];

    /// <summary>Links opened at most, from one device, in a minute (the rest wait in Messages).</summary>
    internal const int OpenLinks = 5;

    readonly IMeshHost host;
    readonly MeshOptions options;
    readonly RemoteDispatcher? dispatcher;
    readonly PlatformServices services;
    readonly ILogger log;
    readonly Lock gate = new();
    readonly Dictionary<string, List<MeshLink>> links = [];
    readonly ConcurrentDictionary<string, SemaphoreSlim> dialLocks = new();
    readonly ConcurrentDictionary<string, (TaskCompletionSource<(bool Ok, string Error)> Waiter, string Fp)> acks = new();
    readonly ConcurrentDictionary<string, Offer> offers = new();
    readonly ConcurrentDictionary<string, OutgoingPairing> outgoing = new();
    readonly ConcurrentDictionary<string, DateTimeOffset> accepted = new();   // fp → when this device accepted its pairing request
    readonly ConcurrentDictionary<string, ConcurrentDictionary<string, JsonNode?>> peerState = new();
    readonly ConcurrentDictionary<string, RemotePerm> remotePerm = new();   // what each linked peer said about how it treats this device: a hint
    readonly ConcurrentDictionary<string, Refusal> refusals = new();        // fp → the last thing it refused from this device, and why
    readonly Dictionary<(string Fp, string T), long> refusedAt = [];        // when this device last told a peer no, per type; under gate
    readonly HashSet<(string, string)> downloading = [];
    readonly ConcurrentDictionary<(string Fp, string Id), CancellationTokenSource> downloadStops = new();
    readonly ConcurrentDictionary<(string Fp, string Id), string> downloadCancel = new(); // who cancelled it: "here" or "sender"
    readonly ConcurrentDictionary<(string Fp, string Id), byte> cancelledIn = new();     // cancelled here: a re-offer is refused
    readonly ConcurrentDictionary<string, string> cancelJobs = new();                    // outbox jobs cancelled while on their way → why
    readonly Dictionary<string, List<long>> opened = [];                                 // fp → when links from it were opened; under gate
    readonly HashSet<string> workers = [];
    readonly HashSet<(string Gateway, string Fp)> gatewayMisses = []; // a gateway that wasn't that peer; under gate
    readonly Lock workersGate = new();
    readonly SemaphoreSlim kick = new(0, 1);
    readonly CancellationTokenSource stop = new();
    readonly List<Task> background = [];
    readonly Lock backgroundGate = new();
    MeshServer? server;
    PeerDirectory? directory;

    /// <summary>Creates a node; <see cref="StartAsync"/> starts it.</summary>
    /// <param name="host">The rest of the app: who this is, and the hub.</param>
    /// <param name="options">Where things are kept, and the port.</param>
    /// <param name="dispatcher">Handles remote control arriving over links; null ignores it.</param>
    /// <param name="services">Notifications and the ring sound for what arrives.</param>
    public MeshNode(IMeshHost host, MeshOptions options, RemoteDispatcher? dispatcher = null, PlatformServices? services = null)
    {
        this.host = host ?? throw new ArgumentNullException(nameof(host));
        this.options = options ?? throw new ArgumentNullException(nameof(options));
        this.dispatcher = dispatcher;
        this.services = services ?? new PlatformServices();
        log = options.LoggerFactory?.CreateLogger("droplet.mesh") ?? NullLogger.Instance;
        Identity = MeshIdentity.LoadOrCreate(options.IdentityStore ?? new FileIdentityStore(options.ConfigDir));
        Trust = new TrustList(Path.Combine(options.ConfigDir, "trust.json"), Identity.Fingerprint);
        Trust.CertificatesChanged += OnTrustChanged;
        Incoming = new IncomingPairings(Identity);
        Incoming.Ready += OnPairRequest;
        Knocks = new HotspotKnocks(Identity.Fingerprint);
        Completed = new CompletedFiles(Path.Combine(options.DataDir, "received.json"));
        Outbox = new Outbox(Path.Combine(options.DataDir, "outbox.json"));
        Chat = new ChatLog(Path.Combine(options.DataDir, "chat.jsonl"));
    }

    /// <summary>This device's mesh identity.</summary>
    public MeshIdentity Identity { get; }

    /// <summary>The trust list.</summary>
    public TrustList Trust { get; }

    /// <summary>Pairing requests from other devices.</summary>
    public IncomingPairings Incoming { get; }

    /// <summary>Offers already received.</summary>
    public CompletedFiles Completed { get; }

    /// <summary>What's waiting to be delivered.</summary>
    public Outbox Outbox { get; }

    /// <summary>Chat sent and received directly.</summary>
    public ChatLog Chat { get; }

    /// <summary>Files on their way, either way, with progress (docs/mesh.md §9.11).</summary>
    public Transfers Transfers { get; } = new();

    /// <summary>The mesh port, once started.</summary>
    public int Port { get; private set; }

    /// <summary>TLS handshakes refused.</summary>
    public long Refused => server?.Refused ?? 0;

    /// <summary>
    /// The devices on this network: announcing themselves over mDNS, at the gateway, or that
    /// asked this one who it is (a phone's hotspot, docs/mesh.md §9.10). One each, mDNS first.
    /// </summary>
    public IReadOnlyList<SeenPeer> Nearby
    {
        get
        {
            var output = (directory?.Peers() ?? []).ToList();
            var fps = output.Select(s => s.Fp).ToHashSet();
            output.AddRange(GatewayScan.Peers().Concat(Knocks.Peers()).Where(s => s.Fp != Identity.Fingerprint && fps.Add(s.Fp)));
            return output;
        }
    }

    /// <summary>The devices that asked this one who it is (a hotspot it serves, docs/mesh.md §9.10).</summary>
    public HotspotKnocks Knocks { get; }

    /// <summary>The gateways that said who they are, while a Pair screen asks (<see cref="ScanGatewaysAsync"/>).</summary>
    public GatewayScan GatewayScan { get; } = new();

    /// <summary>The port a gateway is asked at (tests move it).</summary>
    public int GatewayPort { get; set; } = MeshProtocol.DefaultPort;

    /// <summary>
    /// Asks each gateway that's due who it is: a droplet device serving this network's hotspot
    /// answers, and lists this one in turn (docs/mesh.md §9.10). The Pair screen calls it while
    /// it's open; <paramref name="force"/> skips the back-off. Returns the gateways that answered.
    /// </summary>
    public async Task<IReadOnlyList<SeenPeer>> ScanGatewaysAsync(bool force = false, CancellationToken ct = default)
    {
        var mine = Hotspot.Me(PeerId, Identity.Fingerprint, Name, Port);
        var before = GatewayScan.Peers().Select(s => s.Fp).ToHashSet();
        foreach (var gw in GatewayScan.Due(options.Gateways(), force))
        {
            SeenPeer? seen = null;
            try
            {
                seen = await Hotspot.AskAsync(gw, GatewayPort, mine, ct).ConfigureAwait(false);
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException or IOException)
            {
                log.LogDebug("mesh: no droplet device answers at the gateway {Gateway}: {Error}", gw, e.Message);
            }
            if (seen is not null && seen.Fp == Identity.Fingerprint)
            {
                seen = null;
            }
            if (seen is not null && !before.Contains(seen.Fp))
            {
                log.LogInformation("mesh: {Name} is at the gateway ({Gateway}): it can be paired with", seen.Name, gw);
            }
            GatewayScan.Result(gw, seen);
        }
        return GatewayScan.Peers();
    }

    /// <summary>This device's peer id.</summary>
    public string PeerId => Identity.PeerId(host.HubDeviceId);

    /// <summary>This device's name.</summary>
    public string Name => host.DeviceName;

    /// <summary>A chat message arrived directly (a new one, not a repeat).</summary>
    public event Action<ChatEntry>? TextReceived;

    /// <summary>A file arrived directly: (peer, saved path).</summary>
    public event Action<TrustEntry, string>? FileReceived;

    /// <summary>A peer asks to pair: show the code, and answer with <see cref="PairAnswer"/>.</summary>
    public event Action<PairRequestInfo>? PairingRequested;

    /// <summary>A peer is trusted now, by pairing.</summary>
    public event Action<TrustEntry>? Paired;

    /// <summary>An outbox job was delivered or failed.</summary>
    public event Action<OutboxJob>? JobFinished;

    /// <summary>A peer rang this device (its name), or stopped (null).</summary>
    public event Action<string?>? Rung;

    /// <summary>A peer published state: (fp, kind, data).</summary>
    public event Action<string, string, JsonNode?>? PeerStateChanged;

    /// <summary>
    /// What's shared with a peer changed (its fingerprint), or with every peer (null): a switch
    /// or pause here, what it said about how it treats this device, or something it refused.
    /// </summary>
    public event Action<string?>? SharingChanged;

    // --- lifecycle -----------------------------------------------------------------------

    /// <summary>Opens the mesh port, announces this device, and starts delivering.</summary>
    public async Task StartAsync(CancellationToken ct = default)
    {
        server = await MeshServer.StartAsync(this, Identity, options.Port, options.LoggerFactory, ct).ConfigureAwait(false);
        Port = server.Port;
        log.LogInformation("mesh: listening on port {Port} as {Id} (fingerprint {Fp})", Port, PeerId, Identity.Fingerprint);
        if (options.Announce)
        {
            directory = new PeerDirectory(Identity.Fingerprint, options.LocalAddresses, options.LoggerFactory?.CreateLogger("droplet.mesh.discovery"));
            directory.Seen += OnSeen;
            await directory.StartAsync(Port, Txt()).ConfigureAwait(false);
        }
        if (options.Iphone)
        {
            StartIphone();
        }
        Track(Task.Run(DeliverLoopAsync, CancellationToken.None));
        Track(Task.Run(HousekeepingAsync, CancellationToken.None));
        // the gateways as they are now: a probe the thread pool starts late mustn't look at a network joined since
        var gateways = options.Gateways();
        Track(Task.Run(() => ProbeGatewaysQuietlyAsync(gateways), CancellationToken.None));
        Kick();
    }

    // --- the iPhone link (docs/iphone.md) ------------------------------------------------------

    /// <summary>The iPhone link, when it's running.</summary>
    public IphoneBridge? Iphone { get; private set; }

    /// <summary>Why the iPhone link isn't running (null when it is, or wasn't asked for).</summary>
    public string? IphoneOff { get; private set; }

    void StartIphone()
    {
        var bridge = new IphoneBridge(this, options.LoggerFactory?.CreateLogger("droplet.iphone") ?? NullLogger.Instance, options.IphoneAppUrl);
        var first = options.IphonePort ?? Port;
        try
        {
            bridge.Start(first, first is >= MeshProtocol.DefaultPort and <= 1749 ? 1749 - first + 1 : 1, options.IphoneHelper);
            Iphone = bridge;
            IphoneOff = null;
            log.LogInformation("iphone: listening for iPhones on UDP port {Port}", bridge.Port);
        }
        catch (InvalidOperationException e)
        {
            bridge.Dispose();
            IphoneOff = e.Message;
            log.LogWarning("iphone: {Why}; the app runs without the iPhone link", e.Message);
        }
    }

    /// <summary>For the bridge and tests: a bridge with no transport, fed by fake channels.</summary>
    internal IphoneBridge UseIphoneBridge()
    {
        Iphone ??= new IphoneBridge(this, options.LoggerFactory?.CreateLogger("droplet.iphone") ?? NullLogger.Instance, options.IphoneAppUrl);
        return Iphone;
    }

    internal IReadOnlyList<string> LocalAddresses() => options.LocalAddresses();

    /// <summary>Where files from an iPhone are written while they come.</summary>
    internal string IncomingDir => Path.Combine(options.DataDir, "incoming");

    /// <summary>An iPhone proved who it is: it's a link now, and what waited for it goes.</summary>
    internal MeshLink AddBrowserLink(IphoneConn conn)
    {
        var socket = new BrowserSocket(conn);
        conn.Link = socket;
        var link = new MeshLink(socket, conn.Fp!, conn.Address, outbound: false, OnMessageAsync, OnClose, log)
        {
            Kind = "webrtc", MaxFrame = IphoneProtocol.MaxFrame, Browser = conn,
        };
        link.Hello = new JsonObject { ["name"] = conn.Name, ["os"] = "ios", ["features"] = Json.Array(conn.Features) };
        link.Keep = true;
        link.MarkReady();
        AddLink(link);
        Trust.Learn(link.Fp, os: "ios");
        remotePerm.TryRemove(link.Fp, out _);
        Track(link.RunAsync());
        Kick();
        SharingChanged?.Invoke(link.Fp);
        return link;
    }

    /// <summary>A file from an iPhone arrived whole in <paramref name="part"/>: kept in the downloads folder under a safe, unique name. Returns where.</summary>
    internal string BrowserReceived(TrustEntry entry, string fid, string part, string name)
    {
        Directory.CreateDirectory(options.Downloads);
        string path;
        while (true)
        {
            path = SafeName.Unique(options.Downloads, name);
            try
            {
                File.Move(part, path, overwrite: false);
                break;
            }
            catch (IOException) when (File.Exists(path))
            {
                // the name was taken meanwhile: pick the next
            }
        }
        Completed.Add(entry.Fp, fid, path);
        log.LogInformation("iphone: saved {Path} from {Who}", path, entry.Name);
        services.Notifications?.Show(new Notification
        {
            Title = $"{entry.Label} sent a file", Body = Path.GetFileName(path), Tag = $"file-{fid}",
            Click = new NotificationAction("Open", NotificationActionKind.OpenFile, path),
            Buttons = [new NotificationAction("Show in folder", NotificationActionKind.ShowInFolder, path)],
        });
        FileReceived?.Invoke(entry, path);
        return path;
    }

    /// <summary>An iPhone's file on its way here: its start, progress and end, for the transfer list.</summary>
    internal void BrowserTransfer(string fp, string peer, string fid, string? dir, string? name, long? size, long? done, string? state, string? error)
    {
        var label = Trust.Get(fp)?.Label ?? peer;
        if (dir == "in" && state == TransferState.Active)
        {
            Transfers.Start(fid, "in", fp, label, name ?? "", size ?? 0, "webrtc");
            return;
        }
        if (done is { } d && state is null or TransferState.Active)
        {
            Transfers.Progress(fid, d);
        }
        if (state is TransferState.Done or TransferState.Failed or TransferState.Cancelled)
        {
            Transfers.Finish(fid, state, state == TransferState.Cancelled && error is null ? $"{label} cancelled it" : error);
        }
    }

    /// <summary>
    /// The iPhone's Send clipboard: always a tap there (a browser can't watch its clipboard),
    /// so it's applied even with automatic clipboard sync off, and answered (docs/iphone.md §3.4).
    /// </summary>
    async Task ClipFromIphoneAsync(MeshLink link, TrustEntry entry, JsonObject msg)
    {
        var text = msg.Str("text");
        var cid = msg.Str("id") is { } id && TextIdPattern().IsMatch(id) ? id : null;
        string? error;
        if (string.IsNullOrEmpty(text))
        {
            error = "no text";
        }
        else if (dispatcher is null)
        {
            error = "this PC can't set its clipboard";
        }
        else
        {
            Dispatched?.Invoke(msg);
            error = await dispatcher.ApplyClipAsync(text, entry.Label).ConfigureAwait(false);
        }
        if (cid is not null)
        {
            await link.SendAsync(error is null
                ? new JsonObject { ["t"] = "ack", ["id"] = cid }
                : new JsonObject { ["t"] = "nack", ["id"] = cid, ["error"] = error }).ConfigureAwait(false);
        }
    }

    /// <summary>Sends a file over an iPhone's channel (a browser can't fetch from the mesh port).</summary>
    async Task<string> BrowserFileAsync(MeshLink link, IphoneConn conn, OutboxJob job)
    {
        Stream Open() => new FileStream(job.Path!, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1, true);
        // the offer is only how a cancel here reaches this send (CancelOutAsync cancels it)
        var offer = new Offer(job.Id, link.Fp, job.Name!, job.Size, job.Mime!, Open, () => FileChanged(job));
        offers[job.Id] = offer;
        try
        {
            if (cancelJobs.ContainsKey(job.Id))
            {
                return "cancelled";
            }
            return await conn.SendFileAsync(job.Id, job.Name!, job.Size, job.Mime!, Open,
                stop: () => offer.Cancelled ? $"cancelled: {cancelJobs.GetValueOrDefault(job.Id) ?? "cancelled here"}"
                    : stop.IsCancellationRequested ? "stopping"
                    : Trust.Get(link.Fp) is null ? "refused: not trusted any more" : null,
                progress: n => Transfers.Progress(job.Id, n), ct: stop.Token).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
            return "stopping";
        }
        finally
        {
            offers.TryRemove(job.Id, out _);
        }
    }

    List<KeyValuePair<string, string>> Txt() =>
        PeerDirectory.TxtRecords(PeerId, Identity.Fingerprint, Name, host.MeshCaps, host.HubId);

    /// <summary>
    /// The hello (or welcome) this device sends on a link. To the peer <paramref name="fp"/>:
    /// only the caps it may use, and how this device treats it (<c>perm</c>, docs/mesh.md §9.9).
    /// </summary>
    public JsonObject Hello(string t = "hello", string? fp = null)
    {
        var hello = new JsonObject
        {
            ["t"] = t, ["id"] = PeerId, ["name"] = Name, ["caps"] = Json.Array(host.MeshCaps), ["os"] = MeshProtocol.Os,
            ["v"] = MeshProtocol.Version, ["port"] = Port,
        };
        if (SendsFeatures)
        {
            hello["features"] = Json.Array(Features);
        }
        if (fp is not null)
        {
            hello["caps"] = Json.Array(CapsFor(fp));
            if (SendsPerm)
            {
                hello["perm"] = PermFor(fp);
            }
        }
        return hello;
    }

    // --- permissions (docs/mesh.md §9.9) -----------------------------------------------------

    /// <summary>Pause everything: nothing is shared with any device.</summary>
    public bool PausedAll => host.PausedEverything;

    /// <summary>The caps a peer is told about: only what it may use here (none while paused).</summary>
    public List<string> CapsFor(string fp)
    {
        var entry = Trust.Get(fp);
        if (entry is null || entry.Paused || PausedAll)
        {
            return [];
        }
        return host.MeshCaps.Where(c => !Perms.CapNeeds.TryGetValue(c, out var need) || Perms.Allowed(entry, need)).ToList();
    }

    /// <summary>How this device treats a peer, as it tells it (<c>perm</c>): <c>{"paused", "allow"}</c>.</summary>
    public JsonObject PermFor(string fp) => Perms.RemoteView(Trust.Get(fp), PausedAll);

    /// <summary>What a peer said about how it treats this device, while a link with it is open (its word counts only then); null otherwise, or for an older peer.</summary>
    public RemotePerm? RemotePermOf(string fp) => OpenLink(fp) is not null ? remotePerm.GetValueOrDefault(fp) : null;

    /// <summary>The last thing a peer refused from this device, or null.</summary>
    public Refusal? LastRefusal(string fp) => refusals.GetValueOrDefault(fp);

    /// <summary>
    /// Throws <see cref="RefusedException"/> unless <paramref name="msg"/> may go to the peer:
    /// by this device's settings, then by what the peer said it would take (a hint, so nothing
    /// goes that it would only refuse).
    /// </summary>
    public void MaySend(string fp, JsonObject msg, TrustEntry? entry = null)
    {
        ArgumentNullException.ThrowIfNull(msg);
        if (SendRegardless)
        {
            return;
        }
        entry ??= Trust.Get(fp);
        var name = entry?.Name ?? "that device";
        if (Perms.Check(entry, msg, PausedAll, outgoing: true) is { } no)
        {
            throw new RefusedException(Perms.LocalText(name, no.Why, no.Cap, PausedAll), no.Why, no.Cap, local: true);
        }
        // only while a link is open: its hello brought the peer's latest word, and a peer that
        // changed its mind while away says so in the hello of the next link
        var cap = Perms.Capability(msg);
        if (Perms.RemoteRefuses(RemotePermOf(fp), cap) is { } why && !Perms.Always.Contains(msg.Str("t") ?? ""))
        {
            throw new RefusedException(Perms.RefusalText(name, why, cap), why, cap, local: false);
        }
    }

    /// <summary>For tests: send whatever is asked, as an older or misbehaving peer would, so only the receiver's own checks stand in the way.</summary>
    internal bool SendRegardless { get; set; }

    /// <summary>For tests: false leaves <c>perm</c> out of hello and welcome, as an older peer does.</summary>
    internal bool SendsPerm { get; set; } = true;

    /// <summary>For tests: false leaves <c>features</c> out of hello and welcome, and ignores <c>cancel</c>, as an older peer does.</summary>
    internal bool SendsFeatures { get; set; } = true;

    /// <summary>What a peer said it understands besides v1, on its open link; none for an older peer, or with no link open.</summary>
    public IReadOnlyList<string> FeaturesOf(string fp) => OpenLink(fp)?.Hello.Strings("features") ?? [];

    /// <summary>For tests: a remote-control message (input, media, cmd, clip, rpc) from a peer, as it's handed to the dispatcher.</summary>
    internal event Action<JsonObject>? Dispatched;

    /// <summary>For tests: every message that arrives over a link, (sender, message), before anything is done with it.</summary>
    internal event Action<string, JsonObject>? Received;

    bool Permits(string fp, JsonObject msg)
    {
        try
        {
            MaySend(fp, msg);
            return true;
        }
        catch (RefusedException)
        {
            return false;
        }
    }

    /// <summary>Chat and files: refused at once when a switch says no; a pause only makes them wait.</summary>
    void MayQueue(string fp, string t, TrustEntry entry)
    {
        try
        {
            MaySend(fp, Perms.Message(t), entry);
        }
        catch (RefusedException e) when (e.Why == Perms.WhyPaused)
        {
        }
    }

    /// <summary>
    /// Changes what the owner decided about a peer (its relation, switches, pause), and tells it
    /// if it's linked. Throws <see cref="ArgumentException"/> for an unknown peer, relation or capability.
    /// </summary>
    public TrustEntry SetPerms(string fp, string? relation = null, IReadOnlyDictionary<string, bool>? allow = null, bool? paused = null)
    {
        var entry = Trust.SetPerms(fp, relation, allow, paused);
        var off = string.Join(", ", Perms.Off(entry));
        var whose = entry.IsOther ? "someone else's" : "your own";
        log.LogInformation("mesh: {Who}: {State}{Switches}", entry.Name, entry.Paused ? "paused" : "sharing",
            relation is not null || allow is not null ? $" ({whose}; off: {(off.Length > 0 ? off : "nothing")})" : "");
        Track(TellPermsAsync([fp]));
        SharingChanged?.Invoke(fp);
        return entry;
    }

    /// <summary>Pauses (or resumes) sharing with every device at once, kept across restarts, and tells the linked ones.</summary>
    public void PauseEverything(bool on)
    {
        host.SetPausedEverything(on);
        log.LogInformation("mesh: {What}", on ? "everything paused" : "everything resumed");
        List<string> fps;
        lock (gate)
        {
            fps = [.. links.Keys];
        }
        Track(TellPermsAsync(fps));
        SharingChanged?.Invoke(null);
    }

    /// <summary>Tells linked peers how they're treated now (<c>perm</c>), and sends what waited for a resume.</summary>
    async Task TellPermsAsync(List<string> fps)
    {
        foreach (var fp in fps)
        {
            if (OpenLink(fp) is { } link)
            {
                var view = PermFor(fp);
                await link.SendAsync(new JsonObject
                {
                    ["t"] = "perm", ["paused"] = view["paused"]?.DeepClone(), ["allow"] = view["allow"]?.DeepClone(), ["caps"] = Json.Array(CapsFor(fp)),
                }).ConfigureAwait(false);
            }
        }
        Kick();
    }

    /// <summary>
    /// Says no to the sender, so it can show why. Acknowledged messages get an answer for that
    /// id: a nack for good when the capability is off, <c>refused</c> when paused (it waits, and
    /// goes on resume). The rest get one <c>refused</c> every few seconds at most.
    /// </summary>
    async Task RefuseAsync(MeshLink link, TrustEntry entry, JsonObject msg, string why, string cap)
    {
        var t = msg.Str("t") ?? "";
        var text = Perms.RefusalText(Name, why, cap);
        var mid = msg.Str("id") is { Length: <= 64 } id ? id : null;
        if (mid is not null && t is "text" or "offer" or "clip" or "file" or "link")
        {
            log.LogInformation("mesh: refused {T} from {Who}: {Why}", t, entry.Name, why == Perms.WhyPaused ? "paused" : $"{cap} is off");
            await link.SendAsync(why == Perms.WhyDenied
                ? new JsonObject { ["t"] = "nack", ["id"] = mid, ["error"] = text, ["cap"] = cap, ["why"] = why }
                : new JsonObject { ["t"] = "refused", ["re"] = t, ["id"] = mid, ["cap"] = cap, ["why"] = why, ["error"] = text }).ConfigureAwait(false);
            return;
        }
        var now = Environment.TickCount64;
        lock (gate)
        {
            if (refusedAt.TryGetValue((link.Fp, t), out var at) && now - at < 5000)
            {
                return;
            }
            refusedAt[(link.Fp, t)] = now;
        }
        log.LogInformation("mesh: refused {T} from {Who}: {Why}", t, entry.Name, why == Perms.WhyPaused ? "paused" : $"{cap} is off");
        await link.SendAsync(new JsonObject { ["t"] = "refused", ["re"] = t, ["cap"] = cap, ["why"] = why, ["error"] = text }).ConfigureAwait(false);
    }

    void LearnRemotePerm(string fp, JsonNode? perm)
    {
        var got = Perms.ParseRemote(perm);
        if (got is null)
        {
            remotePerm.TryRemove(fp, out _); // an older peer: it takes everything, as before
        }
        else
        {
            remotePerm[fp] = got;
            if (!got.Paused && refusals.TryGetValue(fp, out var old) && old.Why == Perms.WhyPaused)
            {
                refusals.TryRemove(fp, out _);
            }
        }
        SharingChanged?.Invoke(fp);
    }

    void GotRefused(MeshLink link, TrustEntry entry, JsonObject msg)
    {
        var why = msg.Str("why") == Perms.WhyPaused ? Perms.WhyPaused : Perms.WhyDenied;
        var cap = msg.Str("cap") is { } c && Perms.Capabilities.Contains(c) ? c : null;
        var text = msg.Str("error") is { Length: > 0 } error ? error : Perms.RefusalText(entry.Name, why, cap);
        text = text.Length > 200 ? text[..200] : text;
        var re = msg.Str("re") ?? "";
        refusals[link.Fp] = new Refusal(re.Length > 20 ? re[..20] : re, cap, why, text, DateTimeOffset.UtcNow);
        log.LogInformation("mesh: {Who} refused: {Text}", entry.Name, text);
        if (msg.Str("id") is { } oid)
        {
            if (acks.TryGetValue(oid, out var w) && w.Fp == link.Fp)
            {
                w.Waiter.TrySetResult((false, $"{why}: {text}"));
            }
            if (offers.TryGetValue(oid, out var o) && o.Fp == link.Fp)
            {
                o.Finish(false, $"{why}: {text}");
            }
        }
        SharingChanged?.Invoke(link.Fp);
    }

    /// <summary>
    /// A message that came through the hub: why it's refused ("paused" or "denied"), or null.
    /// The sender is the hub's device <c>from.id</c>; one this device trusts gets its own
    /// switches, and any other device of the hub's counts as your own (the same user's hub),
    /// except that Pause everything stops all of it.
    /// </summary>
    public string? CheckHubMessage(JsonObject msg)
    {
        ArgumentNullException.ThrowIfNull(msg);
        var sender = (msg["from"] as JsonObject)?.Str("id");
        var entry = sender is null ? null : Trust.All().FirstOrDefault(e => e.Id == sender);
        if (entry is null)
        {
            return PausedAll && !Perms.Always.Contains(msg.Str("t") ?? "") ? Perms.WhyPaused : null;
        }
        return Perms.Check(entry, msg, PausedAll)?.Why;
    }

    /// <summary>
    /// Whether a broadcast (clip, state) may go to the hub, which hands it to every device it
    /// has. Not while everything is paused, and a clipboard not while any device the hub lists
    /// is paused or has the clipboard off here.
    /// </summary>
    public bool HubMayShare(JsonObject msg)
    {
        ArgumentNullException.ThrowIfNull(msg);
        if (PausedAll)
        {
            return false;
        }
        if (Perms.Capability(msg) != Perms.Clipboard)
        {
            return true;
        }
        var hubId = host.HubId;
        return !Trust.All().Any(e => !string.IsNullOrEmpty(hubId) && e.Hub == hubId && (e.Paused || !Perms.Allowed(e, Perms.Clipboard)));
    }

    /// <inheritdoc/>
    public bool MayFetch(string fp) => Perms.Check(Trust.Get(fp), Perms.Message("offer"), PausedAll, outgoing: true) is null;

    /// <summary>What the hub's roster needs from this device (<c>POST /api/mesh/announce</c>).</summary>
    public JsonObject AnnounceBody() => new()
    {
        ["fp"] = Identity.Fingerprint, ["cert_pem"] = Identity.CertificatePem, ["port"] = Port,
        ["lan"] = Json.Array(Addresses.Clean(options.LocalAddresses().Where(a => !Addresses.IsTailnet(a)))),
        ["os"] = MeshProtocol.Os, ["caps"] = Json.Array(host.MeshCaps), ["v"] = MeshProtocol.Version,
    };

    /// <summary>Announces again over mDNS if what this device says about itself changed (a new hub, name or caps).</summary>
    public async Task RefreshAnnouncementAsync()
    {
        var d = directory;
        if (d is null || !d.Announcing)
        {
            return;
        }
        var txt = Txt();
        if (!txt.SequenceEqual(d.Txt))
        {
            await d.UpdateAsync(txt).ConfigureAwait(false);
        }
    }

    async Task HousekeepingAsync()
    {
        while (!stop.IsCancellationRequested)
        {
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(30), stop.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            foreach (var link in AllLinks().Where(l => l.Outbound && !l.Keep && l.Idle > IdleClose))
            {
                await link.CloseAsync(WebSocketCloseStatus.NormalClosure, "idle").ConfigureAwait(false);
            }
            try
            {
                await RefreshAnnouncementAsync().ConfigureAwait(false);
            }
            catch (Exception e)
            {
                log.LogWarning(e, "mesh: announcing again");
            }
            await ProbeGatewaysQuietlyAsync().ConfigureAwait(false);
        }
    }

    async Task ProbeGatewaysQuietlyAsync(IReadOnlyList<string>? gateways = null)
    {
        try
        {
            await ProbeGatewaysAsync(gateways).ConfigureAwait(false);
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception e)
        {
            log.LogWarning(e, "mesh: looking for a paired device at the gateway");
        }
    }

    /// <summary>
    /// Links with a trusted device that is this network's gateway: a phone serving a hotspot.
    /// Android doesn't announce on a hotspot it serves, and can't see who joined it, so
    /// neither side would find the other. The phone is always the hotspot's gateway, though.
    /// The link stays open (it's how the phone knows this device is there), and only the
    /// device whose certificate is pinned for that peer gets one. A gateway that turned out
    /// not to be a peer isn't tried for it again until the network changes. Returns the link, or null.
    /// </summary>
    /// <param name="gateways">The gateways to look at; null for this machine's now.</param>
    public async Task<MeshLink?> ProbeGatewaysAsync(IReadOnlyList<string>? gateways = null)
    {
        gateways ??= options.Gateways();
        lock (gate)
        {
            gatewayMisses.RemoveWhere(m => !gateways.Contains(m.Gateway));
        }
        foreach (var gw in gateways)
        {
            if (AllLinks().Any(l => l.Address == gw && !l.Closed))
            {
                continue;
            }
            var listening = new Dictionary<int, bool>();
            foreach (var entry in Trust.All())
            {
                var port = entry.Port ?? MeshProtocol.DefaultPort;
                if (entry.IsBrowser || OpenLink(entry.Fp) is not null || GatewayMissed(gw, entry.Fp))
                {
                    continue;
                }
                if (!listening.TryGetValue(port, out var up))
                {
                    listening[port] = up = await ListeningAsync(gw, port).ConfigureAwait(false);
                }
                if (!up)
                {
                    continue; // nothing listening there: no peer at this gateway on that port
                }
                var gateFp = dialLocks.GetOrAdd(entry.Fp, _ => new SemaphoreSlim(1, 1));
                await gateFp.WaitAsync(stop.Token).ConfigureAwait(false);
                MeshLink? link;
                try
                {
                    link = OpenLink(entry.Fp) is null ? await DialAsync(entry, gw, port, "lan").ConfigureAwait(false) : null;
                }
                finally
                {
                    gateFp.Release();
                }
                if (link is null)
                {
                    if (OpenLink(entry.Fp) is null)
                    {
                        lock (gate)
                        {
                            gatewayMisses.Add((gw, entry.Fp));
                        }
                    }
                    continue;
                }
                link.Keep = true;
                log.LogInformation("mesh: link open with {Who} at the gateway ({Address}): its hotspot", entry.Name, gw);
                return link;
            }
        }
        return null;
    }

    bool GatewayMissed(string gw, string fp)
    {
        lock (gate)
        {
            return gatewayMisses.Contains((gw, fp));
        }
    }

    async Task<bool> ListeningAsync(string address, int port)
    {
        using var tcp = new TcpClient();
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
        cts.CancelAfter(LanTimeout);
        try
        {
            await tcp.ConnectAsync(address, port, cts.Token).ConfigureAwait(false);
            return true;
        }
        catch (Exception e) when ((e is SocketException or OperationCanceledException) && !stop.IsCancellationRequested)
        {
            return false;
        }
    }

    /// <inheritdoc/>
    public async ValueTask DisposeAsync()
    {
        await stop.CancelAsync().ConfigureAwait(false);
        Kick();
        foreach (var link in AllLinks())
        {
            await link.CloseAsync(WebSocketCloseStatus.EndpointUnavailable, "going away").ConfigureAwait(false);
        }
        Iphone?.Dispose();
        if (directory is not null)
        {
            await directory.DisposeAsync().ConfigureAwait(false);
        }
        if (server is not null)
        {
            await server.DisposeAsync().ConfigureAwait(false);
        }
        Task[] pending;
        lock (backgroundGate)
        {
            pending = [.. background];
        }
        try
        {
            await Task.WhenAll(pending).WaitAsync(TimeSpan.FromSeconds(5)).ConfigureAwait(false);
        }
        catch (Exception e) when (e is TimeoutException or OperationCanceledException)
        {
        }
        foreach (var og in outgoing.Values)
        {
            og.Dispose();
        }
        Identity.Dispose();
    }

    void Track(Task task)
    {
        lock (backgroundGate)
        {
            background.RemoveAll(t => t.IsCompleted);
            background.Add(task);
        }
    }

    void Kick()
    {
        try
        {
            kick.Release();
        }
        catch (SemaphoreFullException)
        {
        }
        catch (ObjectDisposedException)
        {
        }
    }

    // --- trust ------------------------------------------------------------------------------

    /// <inheritdoc/>
    public TrustEntry? Trusted(string fp) => Trust.GetTlsPeer(fp);

    void OnTrustChanged()
    {
        List<MeshLink> gone;
        lock (gate)
        {
            gone = links.Where(p => Trust.Get(p.Key) is null).SelectMany(p => p.Value).ToList();
        }
        foreach (var link in gone)
        {
            _ = link.CloseAsync(WebSocketCloseStatus.PolicyViolation, "not trusted any more");
        }
        foreach (var j in Outbox.Queued().Where(j => Trust.Get(j.Fp) is null))
        {
            Outbox.Update(j.Id, x => x with { State = JobState.Failed, Error = "that peer isn't trusted any more" });
        }
    }

    /// <summary>Trusts exactly the hub's roster (and whoever was paired directly). Returns (added, removed).</summary>
    public (int Added, int Removed) ApplyRoster(JsonObject data, string hubId)
    {
        ArgumentNullException.ThrowIfNull(data);
        if (data["peers"] is not JsonArray peers)
        {
            throw new FormatException("the hub's roster wasn't a list of peers");
        }
        var entries = new List<TrustEntry>();
        foreach (var p in peers.OfType<JsonObject>())
        {
            if (p.Str("fp") == Identity.Fingerprint)
            {
                continue;
            }
            try
            {
                entries.Add(TrustEntry.Make(p.Str("id"), p.Str("name"), p.Str("cert_pem"), TrustSource.Roster, p.Strings("lan"), p.Int("port"),
                    p.Str("tailnet_ip"), p.Str("os"), p.Strings("caps"), p.Str("fp"), hubId));
            }
            catch (FormatException e)
            {
                log.LogWarning("mesh: skipping a roster entry for {Who}: {Error}", p.Str("name") ?? p.Str("id"), e.Message);
            }
        }
        var (added, removed) = Trust.SyncRoster(entries, hubId);
        if (added > 0 || removed > 0)
        {
            log.LogInformation("mesh: the hub's roster: {Count} peer(s), {Added} new, {Removed} removed", entries.Count, added, removed);
        }
        Kick();
        return (added, removed);
    }

    // --- links ------------------------------------------------------------------------------

    List<MeshLink> AllLinks()
    {
        lock (gate)
        {
            return links.Values.SelectMany(l => l).ToList();
        }
    }

    void AddLink(MeshLink link)
    {
        lock (gate)
        {
            if (!links.TryGetValue(link.Fp, out var list))
            {
                links[link.Fp] = list = [];
            }
            list.Add(link);
        }
    }

    void OnClose(MeshLink link)
    {
        lock (gate)
        {
            if (links.TryGetValue(link.Fp, out var list))
            {
                list.Remove(link);
                if (list.Count == 0)
                {
                    links.Remove(link.Fp);
                }
            }
        }
        if (link.SentInput)
        {
            dispatcher?.ReleaseInput(); // a drag mustn't outlive the controller
        }
        if (link.IsReady)
        {
            log.LogInformation("mesh: link with {Who} ({Address}) closed", link.Hello.Str("name") ?? Fingerprint.Short(link.Fp), link.Address);
        }
    }

    /// <inheritdoc/>
    public async Task OnLinkAsync(WebSocket ws, TrustEntry entry, string address)
    {
        var link = new MeshLink(ws, entry.Fp, address, outbound: false, OnMessageAsync, OnClose, log);
        AddLink(link);
        var run = link.RunAsync();
        // a link with no hello within 15 s is closed
        var hello = await Task.WhenAny(link.Ready, Task.Delay(MeshProtocol.HelloTimeout, stop.Token)).ConfigureAwait(false);
        if (hello != link.Ready && !link.Closed)
        {
            await link.CloseAsync(WebSocketCloseStatus.PolicyViolation, "expected hello").ConfigureAwait(false);
        }
        await run.ConfigureAwait(false);
    }

    async Task<MeshLink?> DialAsync(TrustEntry entry, string address, int port, string kind)
    {
        var timeout = kind == "tailnet" ? TailnetTimeout : LanTimeout;
        var handler = MeshTls.Handler(Identity, entry.Fp, connectTimeout: timeout);
        var invoker = new HttpMessageInvoker(handler, disposeHandler: true);
        var ws = new ClientWebSocket();
        ws.Options.KeepAliveInterval = MeshProtocol.IdlePing;
        ws.Options.KeepAliveTimeout = MeshProtocol.DeadAfter - MeshProtocol.IdlePing;
        ws.Options.SetRequestHeader("User-Agent", MeshProtocol.UserAgent);
        var uri = new Uri($"wss://{Addresses.HostPort(address, port)}/mesh");
        try
        {
            using var cts = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
            cts.CancelAfter(timeout * 3 + TimeSpan.FromSeconds(10));
            await ws.ConnectAsync(uri, invoker, cts.Token).ConfigureAwait(false);
        }
        catch (Exception e) when (e is WebSocketException or HttpRequestException or OperationCanceledException or IOException)
        {
            log.LogDebug("mesh: couldn't open a link to {Who} at {Address}:{Port}: {Error}", entry.Name, address, port, e.Message);
            ws.Dispose();
            invoker.Dispose();
            return null;
        }
        var link = new MeshLink(ws, entry.Fp, address, outbound: true, OnMessageAsync, OnClose, log, invoker) { Kind = kind, Port = port };
        AddLink(link);
        Track(link.RunAsync());
        await link.SendAsync(Hello("hello", entry.Fp)).ConfigureAwait(false);
        var ok = await Task.WhenAny(link.Ready, Task.Delay(MeshProtocol.HelloTimeout, stop.Token)).ConfigureAwait(false) == link.Ready &&
                 link.Ready.IsCompletedSuccessfully;
        if (!ok)
        {
            await link.CloseAsync(WebSocketCloseStatus.PolicyViolation, "no welcome").ConfigureAwait(false);
            return null;
        }
        Trust.Learn(entry.Fp, address, port, tailnet: kind == "tailnet");
        accepted.TryRemove(entry.Fp, out _);
        return link;
    }

    /// <summary>Where a peer may be reached: mDNS first, then its known LAN addresses and the gateway, then its tailnet address.</summary>
    internal List<(string Address, int Port, string Kind)> Candidates(TrustEntry entry)
    {
        var output = new List<(string, int, string)>();
        var port = entry.Port ?? MeshProtocol.DefaultPort;
        if (directory is not null)
        {
            foreach (var s in directory.ByFp(entry.Fp))
            {
                output.AddRange(s.Addresses.Select(a => (a, s.Port, Addresses.IsTailnet(a) ? "tailnet" : "lan")));
            }
        }
        output.AddRange(entry.Lan.Select(a => (a, port, Addresses.IsTailnet(a) ? "tailnet" : "lan")));
        // a phone serving a hotspot doesn't announce itself on it, but it's the hotspot's gateway
        output.AddRange(options.Gateways().Where(gw => !GatewayMissed(gw, entry.Fp)).Select(gw => (gw, port, "lan")));
        if (entry.TailnetIp is { } t)
        {
            output.Add((t, port, "tailnet"));
        }
        // LAN first, then the tailnet (a stable sort), each address and port once
        return output.OrderBy(c => c.Item3 == "tailnet").DistinctBy(c => (c.Item1, c.Item2)).ToList();
    }

    /// <summary>The newest ready link with a peer, or null.</summary>
    public MeshLink? OpenLink(string fp)
    {
        lock (gate)
        {
            return links.TryGetValue(fp, out var list)
                ? list.Where(l => l.IsReady && !l.Closed).MaxBy(l => l.Opened)
                : null;
        }
    }

    /// <summary>An open link with the peer (routes 1–2), dialling one if need be.</summary>
    public async Task<MeshLink?> DirectAsync(string fp, bool dial = true)
    {
        var link = OpenLink(fp);
        if (link is not null || !dial)
        {
            return link;
        }
        if (Trust.Get(fp) is not { } entry || entry.IsBrowser)
        {
            return null; // an iPhone is never dialled: it connects while its web app is open
        }
        var gateFp = dialLocks.GetOrAdd(fp, _ => new SemaphoreSlim(1, 1));
        await gateFp.WaitAsync(stop.Token).ConfigureAwait(false);
        try
        {
            link = OpenLink(fp);
            if (link is not null)
            {
                return link;
            }
            foreach (var (address, port, kind) in Candidates(entry))
            {
                link = await DialAsync(entry, address, port, kind).ConfigureAwait(false);
                if (link is not null)
                {
                    log.LogInformation("mesh: link open with {Who} over {Kind} ({Address}:{Port})", entry.Name, kind, address, port);
                    return link;
                }
            }
            return null;
        }
        finally
        {
            gateFp.Release();
        }
    }

    /// <summary>Sends to every peer with an open link that may have it (state, clipboard). Returns whether any got it.</summary>
    public async Task<bool> BroadcastAsync(JsonObject msg)
    {
        ArgumentNullException.ThrowIfNull(msg);
        List<string> fps;
        lock (gate)
        {
            fps = [.. links.Keys];
        }
        var sent = false;
        foreach (var fp in fps)
        {
            if (OpenLink(fp) is { } link && Permits(fp, msg))
            {
                sent |= await link.SendAsync((JsonObject)msg.DeepClone()).ConfigureAwait(false);
            }
        }
        return sent;
    }

    // --- what arrives -----------------------------------------------------------------------------

    [GeneratedRegex("^[0-9A-Za-z_-]{8,64}$")]
    private static partial Regex TextIdPattern();

    async Task OnMessageAsync(MeshLink link, JsonObject msg)
    {
        if (Trust.Get(link.Fp) is not { } entry)
        {
            await link.CloseAsync(WebSocketCloseStatus.PolicyViolation, "not trusted").ConfigureAwait(false);
            return;
        }
        var t = msg.Str("t");
        Received?.Invoke(link.Fp, msg);
        if (!link.IsReady)
        {
            if ((t == "hello" && !link.Outbound) || (t == "welcome" && link.Outbound))
            {
                link.Hello = msg;
                Trust.Learn(link.Fp, link.Outbound ? null : link.Address, msg.Int("port"), msg.Str("name"), msg.Str("id"), msg.Str("os"),
                    msg["caps"] is JsonArray ? msg.Strings("caps") : null, link.Kind == "tailnet");
                LearnRemotePerm(link.Fp, msg["perm"]);
                if (t == "hello")
                {
                    await link.SendAsync(Hello("welcome", link.Fp)).ConfigureAwait(false);
                    log.LogInformation("mesh: {Who} connected from {Address}", entry.Name, link.Address);
                }
                link.MarkReady();
                foreach (var (kind, data) in host.LastStates)
                {
                    var state = new JsonObject { ["t"] = "state", ["kind"] = kind, ["data"] = data?.DeepClone() };
                    if (Perms.Check(entry, state, PausedAll, outgoing: true) is null)
                    {
                        await link.SendAsync(state).ConfigureAwait(false);
                    }
                }
                Kick();
            }
            return; // nothing else counts before the hello
        }
        if (t == "perm")
        {
            // how the peer treats this device now: a hint for the UI, and a resume lets what waited go
            LearnRemotePerm(link.Fp, msg);
            if (msg["caps"] is JsonArray)
            {
                Trust.Learn(link.Fp, caps: msg.Strings("caps"));
            }
            Kick();
            return;
        }
        if (t == "refused")
        {
            GotRefused(link, entry, msg);
            return;
        }
        if (Perms.Check(entry, msg, PausedAll) is { } no)
        {
            await RefuseAsync(link, entry, msg, no.Why, no.Cap).ConfigureAwait(false);
            return;
        }
        switch (t)
        {
            case "ping":
                await link.SendAsync(new JsonObject { ["t"] = "pong" }).ConfigureAwait(false);
                break;
            case "text":
                await ReceiveTextAsync(link, entry, msg).ConfigureAwait(false);
                break;
            case "link":
                await ReceiveLinkAsync(link, entry, msg).ConfigureAwait(false);
                break;
            case "cancel" when SendsFeatures:
                await GotCancelAsync(link, entry, msg).ConfigureAwait(false);
                break;
            case "rename":
                if (Trust.Rename(link.Fp, msg.Str("name")) is { } renamed)
                {
                    log.LogInformation("mesh: {Who} is called {Name} now", entry.Name, renamed.Name);
                    link.Hello["name"] = renamed.Name;
                    SharingChanged?.Invoke(link.Fp);
                }
                break;
            case "ack" or "nack":
                if (msg.Str("id") is { } id)
                {
                    var error = msg.Str("error") ?? "";
                    error = error.Length > 200 ? error[..200] : error;
                    if (acks.TryGetValue(id, out var w) && w.Fp == link.Fp)
                    {
                        w.Waiter.TrySetResult((t == "ack", error));
                    }
                    if (offers.TryGetValue(id, out var o) && o.Fp == link.Fp)
                    {
                        o.Finish(t == "ack", error);
                    }
                }
                break;
            case "offer":
                await ReceiveOfferAsync(link, entry, msg).ConfigureAwait(false);
                break;
            case "ring":
                log.LogInformation("mesh: {Who} is ringing this device", entry.Name);
                services.Notifications?.Show(new Notification
                {
                    Title = $"{entry.Label} is looking for this PC", Body = "droplet is ringing it.", Tag = "droplet-ring", Urgent = true,
                    Click = new NotificationAction("Stop", NotificationActionKind.StopRing),
                    Buttons = [new NotificationAction("Stop", NotificationActionKind.StopRing)],
                });
                services.Sound?.StartRing();
                Rung?.Invoke(entry.Label);
                break;
            case "ring-stop":
                services.Sound?.StopRing();
                services.Notifications?.Clear("droplet-ring");
                Rung?.Invoke(null);
                break;
            case "notify":
                // a phone's notification: a toast, replaced by the next with the same key
                // (the settings' switch and Pause decide whether it shows)
                services.Notifications?.Show(PhoneNotifications.Toast(msg, entry.Label, link.Fp));
                break;
            case "notify-removed":
                if (PhoneNotifications.RemovedTag(msg, link.Fp) is { } removed)
                {
                    services.Notifications?.Clear(removed);
                }
                break;
            case "unpair":
                if (entry.Source is TrustSource.Paired or TrustSource.Browser)
                {
                    log.LogInformation("mesh: {Who} unpaired from this device", entry.Name);
                    Trust.Remove(link.Fp);
                }
                else
                {
                    log.LogInformation("mesh: {Who} asked to unpair, but the hub vouches for it; remove it on the hub", entry.Name);
                }
                break;
            case "state":
                {
                    var kind = msg.Str("kind") ?? "";
                    kind = kind.Length > 20 ? kind[..20] : kind;
                    if (kind.Length > 0)
                    {
                        var data = msg["data"]?.DeepClone();
                        peerState.GetOrAdd(link.Fp, _ => new())[kind] = data;
                        PeerStateChanged?.Invoke(link.Fp, kind, data);
                    }
                    break;
                }
            case "clip" when link.Browser is not null:
                await ClipFromIphoneAsync(link, entry, msg).ConfigureAwait(false);
                break;
            case "input" or "media" or "cmd" or "clip" or "rpc":
                {
                    Dispatched?.Invoke(msg);
                    if (dispatcher is null)
                    {
                        break;
                    }
                    var output = (JsonObject)msg.DeepClone();
                    output.Remove("to");
                    // who sent it is the authenticated peer, whatever the message says
                    output["from"] = new JsonObject { ["id"] = entry.Id, ["name"] = entry.Name };
                    if (t == "input")
                    {
                        link.SentInput = true;
                    }
                    await dispatcher.DispatchAsync(output, new PeerSource(this, link.Fp)).ConfigureAwait(false);
                    break;
                }
            // hello, welcome, pong, rpc-result and anything newer: nothing to do
        }
    }

    async Task ReceiveTextAsync(MeshLink link, TrustEntry entry, JsonObject msg)
    {
        var mid = msg.Str("id");
        var body = msg.Str("body");
        if (mid is null || !TextIdPattern().IsMatch(mid))
        {
            return;
        }
        if (string.IsNullOrEmpty(body) || Encoding.UTF8.GetByteCount(body) > MeshProtocol.MaxText)
        {
            await link.SendAsync(new JsonObject { ["t"] = "nack", ["id"] = mid, ["error"] = "empty or too long" }).ConfigureAwait(false);
            return;
        }
        var ts = msg.Num("ts") ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        var chat = new ChatEntry { Id = $"{link.Fp[..16]}:{mid}", Dir = "in", Fp = link.Fp, Peer = entry.Id, Name = entry.Name, Body = body, Ts = ts };
        var fresh = Chat.Add(chat);
        await link.SendAsync(new JsonObject { ["t"] = "ack", ["id"] = mid }).ConfigureAwait(false);
        if (fresh)
        {
            log.LogInformation("mesh: message from {Who}", entry.Name);
            // a message that's nothing but a link gets an Open button; it's never opened by itself
            var url = Links.OnlyUrl(body);
            services.Notifications?.Show(new Notification
            {
                Title = entry.Label, Body = body, Tag = $"chat-{link.Fp[..16]}",
                Buttons = url is null ? [] : [new NotificationAction("Open link", NotificationActionKind.OpenUrl, url)],
            });
            TextReceived?.Invoke(chat);
        }
    }

    /// <summary>
    /// A web link (docs/mesh.md §9.11). From your own device it opens in the browser here (at
    /// most <see cref="OpenLinks"/> a minute); from someone else's it waits in Messages with an
    /// Open button. Never anything but http(s).
    /// </summary>
    async Task ReceiveLinkAsync(MeshLink link, TrustEntry entry, JsonObject msg)
    {
        var mid = msg.Str("id");
        if (mid is null || !TextIdPattern().IsMatch(mid))
        {
            return;
        }
        string url;
        try
        {
            url = Links.CheckUrl(msg.Str("url"));
        }
        catch (ArgumentException e)
        {
            await link.SendAsync(new JsonObject { ["t"] = "nack", ["id"] = mid, ["error"] = e.Message }).ConfigureAwait(false);
            return;
        }
        var ts = msg.Num("ts") ?? DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        var open = !entry.IsOther && MayOpen(link.Fp);
        var chat = new ChatEntry
        {
            Id = $"{link.Fp[..16]}:{mid}", Dir = "in", Fp = link.Fp, Peer = entry.Id, Name = entry.Name, Body = url, Ts = ts, Kind = "link", Opened = open,
        };
        var fresh = Chat.Add(chat);
        await link.SendAsync(new JsonObject { ["t"] = "ack", ["id"] = mid }).ConfigureAwait(false);
        if (!fresh)
        {
            return;
        }
        log.LogInformation("mesh: link from {Who}{How}", entry.Name, open ? " (opening it)" : "");
        var openAction = new NotificationAction("Open link", NotificationActionKind.OpenUrl, url);
        if (open && services.Browser?.Open(url) == true)
        {
            services.Notifications?.Show(new Notification { Title = $"{entry.Label} opened a link", Body = url, Tag = $"chat-{link.Fp[..16]}" });
        }
        else
        {
            services.Notifications?.Show(new Notification
            {
                Title = $"{entry.Label} sent a link", Body = url, Tag = $"chat-{link.Fp[..16]}", Click = openAction, Buttons = [openAction],
            });
        }
        TextReceived?.Invoke(chat);
    }

    bool MayOpen(string fp)
    {
        var now = Environment.TickCount64;
        lock (gate)
        {
            var recent = opened.GetValueOrDefault(fp, []).Where(t => now - t < 60_000).ToList();
            var ok = recent.Count < OpenLinks;
            if (ok)
            {
                recent.Add(now);
            }
            opened[fp] = recent;
            return ok;
        }
    }

    async Task ReceiveOfferAsync(MeshLink link, TrustEntry entry, JsonObject msg)
    {
        OfferInfo offer;
        try
        {
            offer = FileReceiver.Check(msg);
        }
        catch (DownloadException e)
        {
            await link.SendAsync(new JsonObject { ["t"] = "nack", ["id"] = msg.Str("id") ?? "", ["error"] = e.Message }).ConfigureAwait(false);
            return;
        }
        if (Completed.Has(link.Fp, offer.Id) is not null)
        {
            // already here: the last ack must have been lost
            await link.SendAsync(new JsonObject { ["t"] = "ack", ["id"] = offer.Id }).ConfigureAwait(false);
            return;
        }
        if (cancelledIn.ContainsKey((link.Fp, offer.Id)))
        {
            // cancelled here, and offered again by a sender that didn't understand cancel
            await link.SendAsync(new JsonObject
            {
                ["t"] = "nack", ["id"] = offer.Id, ["error"] = $"{Name} cancelled it", ["why"] = "cancelled",
            }).ConfigureAwait(false);
            return;
        }
        lock (gate)
        {
            if (!downloading.Add((link.Fp, offer.Id)))
            {
                return;
            }
        }
        var hosts = new List<(string, int)>
        {
            (link.Address, link.Outbound ? link.Port ?? MeshProtocol.DefaultPort : Clean.Port(link.Hello.Int("port")) ?? MeshProtocol.DefaultPort),
        };
        hosts.AddRange(Candidates(entry).Select(c => (c.Address, c.Port)).Where(h => !hosts.Contains(h)));
        Track(Task.Run(() => DownloadAsync(entry, offer, hosts)));
    }

    async Task DownloadAsync(TrustEntry entry, OfferInfo offer, List<(string, int)> hosts)
    {
        JsonObject? reply = null;
        var key = (entry.Fp, offer.Id);
        using var cts = CancellationTokenSource.CreateLinkedTokenSource(stop.Token);
        downloadStops[key] = cts;
        Transfers.Start(offer.Id, "in", entry.Fp, entry.Name, offer.Name, offer.Size);
        try
        {
            log.LogInformation("mesh: receiving {Name} ({Size} bytes) from {Who}", offer.Name, offer.Size, entry.Name);
            var path = await FileReceiver.DownloadAsync(Identity, entry.Fp, hosts, offer, options.Downloads,
                m => log.LogInformation("mesh: {Message}", m), (got, _) => Transfers.Progress(offer.Id, got), ct: cts.Token).ConfigureAwait(false);
            Completed.Add(entry.Fp, offer.Id, path);
            Transfers.Finish(offer.Id, TransferState.Done);
            log.LogInformation("mesh: saved {Path} from {Who}", path, entry.Name);
            services.Notifications?.Show(new Notification
            {
                Title = $"{entry.Label} sent a file", Body = Path.GetFileName(path), Tag = $"file-{offer.Id}",
                Click = new NotificationAction("Open", NotificationActionKind.OpenFile, path),
                Buttons = [new NotificationAction("Show in folder", NotificationActionKind.ShowInFolder, path)],
            });
            FileReceived?.Invoke(entry, path);
            reply = new JsonObject { ["t"] = "ack", ["id"] = offer.Id };
        }
        catch (Exception e) when (e is OperationCanceledException or DownloadException)
        {
            if (await CancelledAsync(key, e).ConfigureAwait(false))
            {
                // cancelled, here or by the sender: what came is deleted
                FileReceiver.DropPartial(options.Downloads, entry.Fp, offer.Id);
                var here = downloadCancel.GetValueOrDefault(key) == "here";
                if (here)
                {
                    cancelledIn[key] = 0; // before it shows as cancelled, so a re-offer that follows is refused
                }
                Transfers.Finish(offer.Id, TransferState.Cancelled, here ? "cancelled here" : $"{entry.Label} cancelled it");
                log.LogInformation("mesh: receiving {Name} from {Who} cancelled {How}", offer.Name, entry.Name, here ? "here" : "by the sender");
                // the sender cancelled: it knows. Cancelled here: tell it (an older sender ignores
                // that, and is refused when it offers it again)
                if (here)
                {
                    reply = new JsonObject { ["t"] = "cancel", ["id"] = offer.Id };
                }
            }
            else if (e is DownloadException de)
            {
                log.LogWarning("mesh: receiving {Name} from {Who} failed: {Error}", offer.Name, entry.Name, de.Message);
                Transfers.Finish(offer.Id, de.Permanent ? TransferState.Failed : TransferState.Waiting, de.Message);
                reply = de.Permanent ? new JsonObject { ["t"] = "nack", ["id"] = offer.Id, ["error"] = de.Message } : null;
            }
            else
            {
                Transfers.Finish(offer.Id, TransferState.Waiting, "stopped");
            }
        }
        catch (Exception e)
        {
            log.LogWarning(e, "mesh: receiving {Name} failed", offer.Name);
            Transfers.Finish(offer.Id, TransferState.Failed, e.Message);
        }
        finally
        {
            downloadStops.TryRemove(key, out _);
            downloadCancel.TryRemove(key, out _);
            lock (gate)
            {
                downloading.Remove((entry.Fp, offer.Id));
            }
        }
        if (reply is not null && !stop.IsCancellationRequested)
        {
            var link = await DirectAsync(entry.Fp).ConfigureAwait(false);
            if (link is null || !await link.SendAsync(reply).ConfigureAwait(false))
            {
                log.LogInformation("mesh: couldn't tell {Who} about {Name}; it will offer it again", entry.Name, offer.Name);
            }
        }
    }

    /// <summary>
    /// Whether a download that stopped was cancelled. The sender stops serving as it says so, so
    /// "it doesn't offer it any more" may arrive a moment before its <c>cancel</c>: wait for that briefly.
    /// </summary>
    async Task<bool> CancelledAsync((string Fp, string Id) key, Exception e)
    {
        if (downloadCancel.ContainsKey(key))
        {
            return true;
        }
        if (e is DownloadException { Permanent: true } && !stop.IsCancellationRequested)
        {
            for (var i = 0; i < 20 && !downloadCancel.ContainsKey(key); i++)
            {
                await Task.Delay(50).ConfigureAwait(false);
            }
        }
        return downloadCancel.ContainsKey(key);
    }

    // --- cancelling (docs/mesh.md §9.11) ---------------------------------------------------------

    /// <summary>
    /// The peer cancelled a transfer: one it was sending here (stop fetching it, and drop what
    /// came), or one this device was sending it (it doesn't want it). Only the other end of a
    /// transfer can cancel it.
    /// </summary>
    async Task GotCancelAsync(MeshLink link, TrustEntry entry, JsonObject msg)
    {
        if (msg.Str("id") is not { Length: <= 64 } id)
        {
            return;
        }
        var key = (link.Fp, id);
        if (downloadStops.TryGetValue(key, out var cts))
        {
            downloadCancel.TryAdd(key, "sender");
            await StopAsync(cts).ConfigureAwait(false);
            return;
        }
        if (Outbox.Get(id) is { } job && job.Fp == link.Fp && !JobState.IsFinished(job.State))
        {
            await CancelOutAsync(job, $"{entry.Label} cancelled it", tell: false).ConfigureAwait(false);
        }
    }

    /// <summary>
    /// Stops a transfer, or a send still waiting in the outbox, by its id (or the start of it, 6
    /// characters or more). The other device is told. Throws <see cref="ArgumentException"/>
    /// when nothing (or more than one thing) matches.
    /// </summary>
    public async Task<CancelResult> CancelAsync(string id)
    {
        var tid = (id ?? "").Trim().ToLowerInvariant();
        if (tid.Length == 0)
        {
            throw new ArgumentException("say which transfer: its id");
        }
        bool Match(string i) => i == tid || (tid.Length >= 6 && i.StartsWith(tid, StringComparison.Ordinal));
        var downloads = downloadStops.Keys.Where(k => Match(k.Id)).ToList();
        var jobs = Outbox.Queued().Where(j => Match(j.Id)).ToList();
        if (downloads.Count + jobs.Count > 1)
        {
            throw new ArgumentException($"\"{tid}\" matches more than one transfer: give more of its id");
        }
        if (downloads.Count == 1 && downloadStops.TryGetValue(downloads[0], out var cts))
        {
            var key = downloads[0];
            downloadCancel[key] = "here";
            await StopAsync(cts).ConfigureAwait(false);
            var t = Transfers.Get(key.Id);
            log.LogInformation("mesh: cancelling {Name} from {Who}", t?.Name ?? key.Id, t?.Peer ?? Fingerprint.Short(key.Fp));
            return new CancelResult(key.Id, "in", t?.Name, t?.Peer);
        }
        if (jobs.Count == 1)
        {
            await CancelOutAsync(jobs[0], "cancelled here", tell: true).ConfigureAwait(false);
            return new CancelResult(jobs[0].Id, "out", jobs[0].Name, jobs[0].Peer);
        }
        if (Iphone is { } iphone && Transfers.List().FirstOrDefault(x => x.Dir == "in" && x.State == TransferState.Active && Match(x.Id)) is { } tin &&
            iphone.CancelReceive(tin.Id))
        {
            return new CancelResult(tin.Id, "in", tin.Name, tin.Peer);
        }
        throw new ArgumentException("no transfer with that id is going on (it may have finished already)");
    }

    static async Task StopAsync(CancellationTokenSource cts)
    {
        try
        {
            await cts.CancelAsync().ConfigureAwait(false);
        }
        catch (ObjectDisposedException)
        {
            // it finished meanwhile
        }
    }

    /// <summary>Cancels something this device sends: tells the peer, stops serving it, and marks it cancelled.</summary>
    async Task CancelOutAsync(OutboxJob job, string why, bool tell)
    {
        cancelJobs[job.Id] = why;
        var offer = offers.GetValueOrDefault(job.Id);
        // told first: the receiver then knows why the file stops coming
        if (tell && OpenLink(job.Fp) is { } link && (offer is not null || job.Attempts > 0))
        {
            await link.SendAsync(new JsonObject { ["t"] = "cancel", ["id"] = job.Id }).ConfigureAwait(false);
        }
        if (offer is not null)
        {
            offer.Cancel($"cancelled: {why}"); // the delivery finishes it
        }
        else
        {
            // not on its way right now: it just leaves the outbox (a delivery about to start it sees it was cancelled)
            Finish(job, JobState.Cancelled, error: why);
        }
        log.LogInformation("mesh: {What} to {Peer} cancelled ({Why})", job.Name ?? "a message", job.Peer, why);
    }

    // --- sending: live messages (routes 1–3) -----------------------------------------------------

    TrustEntry EntryOf(string fp) => Trust.Get(fp) ?? throw new NoRouteException("that peer isn't trusted");

    bool HubKnows(TrustEntry entry) => host.HubId is { Length: > 0 } hubId && entry.Hub == hubId && host.HubConnected;

    /// <summary>The hub knows the peer and the peer is connected to it now: live messages can go that way.</summary>
    bool HubHasItLive(TrustEntry entry) => HubKnows(entry) && host.HubOnline(entry.Id);

    /// <summary>
    /// Why a peer can't be reached: a device with no hub isn't told about one; with a hub,
    /// it says the hub couldn't either.
    /// </summary>
    string Unreachable(TrustEntry entry) => host.HubId is null
        ? $"{entry.Name} isn't reachable right now"
        : $"{entry.Name} isn't reachable directly, and not through the hub either";

    /// <summary>Sends <c>input</c>, <c>media</c> or <c>cmd</c>: directly, else through the hub. Returns the route.</summary>
    public async Task<string> SendLiveAsync(string fp, JsonObject msg)
    {
        ArgumentNullException.ThrowIfNull(msg);
        if (!Live.Contains(msg.Str("t")))
        {
            throw new ArgumentException($"only {string.Join(", ", Live)} messages can be sent this way", nameof(msg));
        }
        var entry = EntryOf(fp);
        MaySend(fp, msg, entry);
        if (await DirectAsync(fp).ConfigureAwait(false) is { } link && await link.SendAsync(msg).ConfigureAwait(false))
        {
            return link.Kind;
        }
        if (HubHasItLive(entry))
        {
            var viaHub = (JsonObject)msg.DeepClone();
            viaHub["to"] = entry.Id;
            if (await host.HubSendAsync(viaHub).ConfigureAwait(false))
            {
                return "hub";
            }
        }
        throw new NoRouteException(Unreachable(entry));
    }

    /// <summary>Rings a peer (or stops): directly, else through the hub's ring API. Returns the route.</summary>
    public async Task<string> RingAsync(string fp, bool stopRing = false)
    {
        var entry = EntryOf(fp);
        MaySend(fp, Perms.Message("ring"), entry);
        if (await DirectAsync(fp).ConfigureAwait(false) is { } link &&
            await link.SendAsync(new JsonObject { ["t"] = stopRing ? "ring-stop" : "ring" }).ConfigureAwait(false))
        {
            return link.Kind;
        }
        if (HubKnows(entry))
        {
            await host.HubRingAsync(entry.Id, stopRing, stop.Token).ConfigureAwait(false);
            return "hub";
        }
        throw new NoRouteException(Unreachable(entry));
    }

    /// <summary>
    /// Sends clipboard text to a peer: directly, else through the hub (which has no
    /// addressed clipboard message: it reaches all your devices' clipboards). Returns the route.
    /// </summary>
    public async Task<string> ClipAsync(string fp, string text)
    {
        var entry = EntryOf(fp);
        if (string.IsNullOrEmpty(text) || Encoding.UTF8.GetByteCount(text) > MeshProtocol.MaxClip)
        {
            throw new ArgumentException("clipboard text must be 1 byte to 256 KB", nameof(text));
        }
        var msg = new JsonObject { ["t"] = "clip", ["text"] = text };
        MaySend(fp, msg, entry);
        if (entry.IsBrowser && !IphoneProtocol.Fits(msg))
        {
            throw new ArgumentException("too much text for the iPhone (256 KB in one message at most)", nameof(text));
        }
        if (await DirectAsync(fp).ConfigureAwait(false) is { } link && await link.SendAsync(msg).ConfigureAwait(false))
        {
            return link.Kind;
        }
        // the hub has no addressed clipboard message: it goes to all your devices' clipboards,
        // so not while any of them shouldn't have it
        if (HubHasItLive(entry) && HubMayShare(msg) && await host.HubSendAsync(new JsonObject { ["t"] = "clip", ["text"] = text }).ConfigureAwait(false))
        {
            return "hub";
        }
        throw new NoRouteException(Unreachable(entry));
    }

    // --- sending: chat and files (routes 1–5) ------------------------------------------------------

    /// <summary>Queues a chat message. Follow it with <see cref="WaitJobAsync"/>.</summary>
    public OutboxJob SendText(string fp, string body)
    {
        var entry = EntryOf(fp);
        if (string.IsNullOrWhiteSpace(body) || Encoding.UTF8.GetByteCount(body) > MeshProtocol.MaxText)
        {
            throw new ArgumentException("a message must be 1 byte to 64 KB of text", nameof(body));
        }
        MayQueue(fp, "text", entry);
        var job = Outbox.AddText(fp, entry.Name, body);
        Kick();
        return job;
    }

    /// <summary>Queues a file (sent from where it is, not copied).</summary>
    public OutboxJob SendFile(string fp, string path)
    {
        var entry = EntryOf(fp);
        var full = Path.GetFullPath(path);
        if (!File.Exists(full))
        {
            throw new ArgumentException($"{full} isn't a file", nameof(path));
        }
        MayQueue(fp, "offer", entry);
        var job = Outbox.AddFile(fp, entry.Name, full, SafeName.Of(Path.GetFileName(full)), MimeTypes.Of(full));
        Kick();
        return job;
    }

    /// <summary>Sends data as a file (a screenshot): written under the data folder, removed once delivered.</summary>
    public OutboxJob SendBytes(string fp, string name, byte[] data, string mime)
    {
        var entry = EntryOf(fp);
        MayQueue(fp, "offer", entry);
        var dir = Path.Combine(options.DataDir, "sending");
        AtomicFile.CreatePrivateDirectory(dir);
        var p = Path.Combine(dir, $"{Hex.Random(4)}-{SafeName.Of(name)}");
        File.WriteAllBytes(p, data);
        var job = Outbox.AddFile(fp, entry.Name, p, SafeName.Of(name), mime, cleanup: true);
        Kick();
        return job;
    }

    /// <summary>
    /// A web link for the peer to open (docs/mesh.md §9.11): it opens on your own device, and
    /// waits with an Open button on someone else's. Over an open link to a peer that
    /// understands <c>link</c>; otherwise (not reachable, an older peer, or paused) it goes as a
    /// chat message, which waits in the outbox like any other. Throws
    /// <see cref="ArgumentException"/> for a link that isn't a web link, and
    /// <see cref="RefusedException"/> when messages are switched off, here or there.
    /// </summary>
    public async Task<LinkSent> SendLinkAsync(string fp, string url)
    {
        var entry = EntryOf(fp);
        url = Links.CheckUrl(url);
        try
        {
            MaySend(fp, Perms.Message("link"), entry);
        }
        catch (RefusedException e) when (e.Why == Perms.WhyPaused)
        {
            // paused, here or there: it waits as a message, and goes on resume
            return new LinkSent("message", null, SendText(fp, url));
        }
        var link = await DirectAsync(fp).ConfigureAwait(false);
        if (link is null || !FeaturesOf(fp).Contains("link"))
        {
            return new LinkSent("message", null, SendText(fp, url));
        }
        var mid = Hex.Random(16);
        var ts = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds() / 1000.0;
        var waiter = new TaskCompletionSource<(bool Ok, string Error)>(TaskCreationOptions.RunContinuationsAsynchronously);
        acks[mid] = (waiter, link.Fp);
        (bool Ok, string Error) got;
        try
        {
            if (!await link.SendAsync(new JsonObject { ["t"] = "link", ["id"] = mid, ["url"] = url, ["ts"] = ts }).ConfigureAwait(false))
            {
                return new LinkSent("message", null, SendText(fp, url));
            }
            try
            {
                got = await waiter.Task.WaitAsync(AckTimeout, stop.Token).ConfigureAwait(false);
            }
            catch (TimeoutException)
            {
                return new LinkSent("message", null, SendText(fp, url));
            }
        }
        finally
        {
            acks.TryRemove(mid, out _);
        }
        if (!got.Ok)
        {
            if (got.Error.StartsWith("paused:", StringComparison.Ordinal))
            {
                return new LinkSent("message", null, SendText(fp, url));
            }
            var why = got.Error.StartsWith("denied:", StringComparison.Ordinal) ? got.Error["denied:".Length..].Trim() : got.Error;
            throw new RefusedException(why.Length > 0 ? why : "refused", Perms.WhyDenied, Perms.Chat, local: false);
        }
        Chat.Add(new ChatEntry { Id = mid, Dir = "out", Fp = fp, Peer = entry.Id, Name = entry.Name, Body = url, Ts = ts, Route = link.Kind, Kind = "link" });
        log.LogInformation("mesh: link to {Who} delivered ({Route})", entry.Name, link.Kind);
        return new LinkSent("link", link.Kind, null);
    }

    // --- names (docs/mesh.md §9.11) ----------------------------------------------------------------

    /// <summary>
    /// Gives this device a new name: kept by the host, announced over mDNS, and told to every
    /// linked peer at once (<c>rename</c>); peers not linked now hear it in the next hello.
    /// Throws <see cref="ArgumentException"/> for a name that isn't one. Returns how many were told.
    /// </summary>
    public async Task<int> RenameAsync(string name)
    {
        var clean = Names.Check(name);
        if (clean == Name)
        {
            return 0;
        }
        var old = Name;
        host.SetDeviceName(clean);
        var told = await AnnounceNameAsync().ConfigureAwait(false);
        log.LogInformation("mesh: this device is called {Name} now (was {Old}); told {Told} linked device(s)", clean, old, told);
        return told;
    }

    /// <summary>
    /// Tells everyone this device's name now (after the app renamed it, through the hub when it
    /// has one): mDNS, and <c>rename</c> on every open link. Returns how many links were told.
    /// </summary>
    public async Task<int> AnnounceNameAsync()
    {
        try
        {
            await RefreshAnnouncementAsync().ConfigureAwait(false);
        }
        catch (Exception e)
        {
            log.LogWarning(e, "mesh: announcing the new name");
        }
        List<string> fps;
        lock (gate)
        {
            fps = [.. links.Keys];
        }
        var told = 0;
        foreach (var fp in fps)
        {
            if (OpenLink(fp) is { } link && await link.SendAsync(new JsonObject { ["t"] = "rename", ["name"] = Name }).ConfigureAwait(false))
            {
                told++;
            }
        }
        return told;
    }

    /// <summary>What the owner calls a peer here (empty clears it). Only on this device: it's never sent.</summary>
    public TrustEntry SetNickname(string fp, string? nickname)
    {
        var e = Trust.SetNickname(fp, nickname);
        log.LogInformation("mesh: {Who} {What}", e.Name, e.Nickname.Length > 0 ? "has a nickname here now" : "has no nickname");
        SharingChanged?.Invoke(fp);
        return e;
    }

    /// <summary>
    /// The job once it's delivered, failed, or found no route (or the time is up). A
    /// transfer that stopped part-way and is being retried isn't an answer yet.
    /// </summary>
    public Task<OutboxJob?> WaitJobAsync(string id, TimeSpan timeout, CancellationToken ct = default) =>
        Outbox.WaitAsync(id, j => JobState.IsFinished(j.State) || (j.State == JobState.Queued && j.Attempts > 0 && !j.Retry),
            timeout, ct);

    async Task DeliverLoopAsync()
    {
        while (!stop.IsCancellationRequested)
        {
            try
            {
                await kick.WaitAsync(options.RetryEvery, stop.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            foreach (var fp in Outbox.Queued().Select(j => j.Fp).Distinct())
            {
                lock (workersGate)
                {
                    if (!workers.Add(fp))
                    {
                        continue;
                    }
                }
                _ = Task.Run(() => WorkPeerAsync(fp));
            }
        }
    }

    /// <summary>Delivers one peer's jobs in order, until one has to wait for a route.</summary>
    async Task WorkPeerAsync(string fp)
    {
        try
        {
            while (!stop.IsCancellationRequested)
            {
                List<OutboxJob> jobs;
                lock (workersGate)
                {
                    jobs = Outbox.ForPeer(fp);
                    if (jobs.Count == 0)
                    {
                        workers.Remove(fp);
                        return;
                    }
                }
                if (await AttemptAsync(jobs[0]).ConfigureAwait(false) == "wait")
                {
                    // the ones behind it wait too, for the same reason: say so, so whoever sent
                    // them hears "waiting" rather than nothing
                    if (Outbox.Get(jobs[0].Id) is { Error: { } why })
                    {
                        foreach (var j in Outbox.ForPeer(fp).Skip(1).Where(j => j.Attempts == 0))
                        {
                            Outbox.Update(j.Id, x => x with { Attempts = 1, Retry = false, Error = why });
                        }
                    }
                    break;
                }
            }
        }
        catch (Exception e) when (e is not OperationCanceledException)
        {
            log.LogWarning(e, "mesh: delivering to {Fp}", Fingerprint.Short(fp));
        }
        catch (OperationCanceledException)
        {
        }
        lock (workersGate)
        {
            workers.Remove(fp);
        }
    }

    void Finish(OutboxJob job, string state, string? route = null, string? error = null)
    {
        if (Outbox.Update(job.Id, j => j with { State = state, Route = route, Error = error }) is not { } done)
        {
            return; // finished already (cancelled meanwhile, say)
        }
        if (job.Kind == "file" && (Transfers.Get(job.Id) is not null || state == JobState.Cancelled))
        {
            if (Transfers.Get(job.Id) is null)
            {
                Transfers.Start(job.Id, "out", job.Fp, job.Peer, job.Name ?? "", job.Size);
            }
            Transfers.Finish(job.Id, state switch
            {
                JobState.Done => TransferState.Done,
                JobState.Failed => TransferState.Failed,
                JobState.Cancelled => TransferState.Cancelled,
                _ => TransferState.Waiting,
            }, error);
        }
        if (JobState.IsFinished(state))
        {
            cancelJobs.TryRemove(job.Id, out _);
        }
        if (JobState.IsFinished(state) && job.Cleanup && job.Path is not null)
        {
            try
            {
                File.Delete(job.Path);
            }
            catch (IOException)
            {
            }
        }
        if (state == JobState.Done && job.Kind == "text")
        {
            var entry = Trust.Get(job.Fp);
            Chat.Add(new ChatEntry
            {
                Id = job.Id, Dir = "out", Fp = job.Fp, Peer = entry?.Id, Name = entry?.Name, Body = job.Body ?? "", Ts = job.Created, Route = route,
            });
        }
        if (state == JobState.Done)
        {
            log.LogInformation("mesh: {What} to {Peer} delivered ({Route})", job.Kind == "text" ? "message" : job.Name, job.Peer, route);
        }
        else if (state == JobState.Failed)
        {
            log.LogWarning("mesh: {Kind} to {Peer} failed: {Error}", job.Kind, job.Peer, error);
        }
        JobFinished?.Invoke(done);
    }

    static string? FileChanged(OutboxJob job)
    {
        var fi = new FileInfo(job.Path ?? "");
        if (!fi.Exists)
        {
            return $"{job.Path} is gone";
        }
        if (fi.Length != job.Size || fi.LastWriteTimeUtc.Ticks != job.Mtime)
        {
            return $"{job.Path} changed after it was sent";
        }
        return null;
    }

    async Task<string> AttemptAsync(OutboxJob job)
    {
        if (Trust.Get(job.Fp) is not { } entry)
        {
            Finish(job, JobState.Failed, error: "that peer isn't trusted any more");
            return "done";
        }
        if (job.Kind == "file" && FileChanged(job) is { } why)
        {
            Finish(job, JobState.Failed, error: why);
            return "done";
        }
        try
        {
            MaySend(job.Fp, Perms.Message(job.Kind == "text" ? "text" : "offer"), entry);
        }
        catch (RefusedException e)
        {
            if (e.Why == Perms.WhyPaused)
            {
                // paused, here or there: it waits, and goes on resume (its perm, or Resume here)
                WaitJob(job, $"waiting: {e.Message}", retry: false, attempted: true);
                return "wait";
            }
            Finish(job, JobState.Failed, error: e.Message);
            return "done";
        }
        if (cancelJobs.TryGetValue(job.Id, out var cancelled) || Outbox.Get(job.Id) is not { State: JobState.Queued or JobState.Sending })
        {
            Finish(job, JobState.Cancelled, error: cancelled ?? "cancelled");
            return "done";
        }
        Outbox.Update(job.Id, j => j with { State = JobState.Sending, Attempts = j.Attempts + 1 });
        var direct = await DirectAsync(job.Fp).ConfigureAwait(false);
        if (direct is null && JustAccepted(job.Fp))
        {
            // it may not have heard our yes yet: look again soon rather than in RetryEvery
            _ = Task.Delay(PairRetry, stop.Token).ContinueWith(_ => Kick(), TaskScheduler.Default);
        }
        if (direct is { } link)
        {
            if (job.Kind == "file")
            {
                Transfers.Start(job.Id, "out", job.Fp, job.Peer, job.Name ?? "", job.Size, link.Kind);
            }
            var got = job.Kind == "text" ? await DirectTextAsync(link, job).ConfigureAwait(false) : await DirectFileAsync(link, job).ConfigureAwait(false);
            if (got.StartsWith("cancelled", StringComparison.Ordinal) || cancelJobs.ContainsKey(job.Id))
            {
                var who = got.StartsWith("cancelled: ", StringComparison.Ordinal) ? got["cancelled: ".Length..]
                    : cancelJobs.GetValueOrDefault(job.Id) ?? "cancelled";
                Finish(job, JobState.Cancelled, error: who);
                return "done";
            }
            if (got == "ok")
            {
                Finish(job, JobState.Done, route: link.Kind);
                return "done";
            }
            if (got.StartsWith("paused:", StringComparison.Ordinal))
            {
                // the peer paused sharing with this device: wait for its perm saying it resumed
                WaitJob(job, $"waiting: {got["paused:".Length..].Trim()}", retry: false);
                remotePerm.AddOrUpdate(job.Fp, _ => new RemotePerm(true, new Dictionary<string, bool>()), (_, old) => old with { Paused = true });
                SharingChanged?.Invoke(job.Fp);
                return "wait";
            }
            if (got.StartsWith("refused:", StringComparison.Ordinal))
            {
                var reason = got["refused:".Length..].Trim();
                Finish(job, JobState.Failed, error: reason.Length > 0 ? reason : "the peer refused it");
                return "done";
            }
            // the peer is there but it didn't finish: try again soon, directly
            WaitJob(job, got, retry: true);
            _ = Task.Delay(TimeSpan.FromSeconds(3), stop.Token).ContinueWith(_ => Kick(), TaskScheduler.Default);
            return "wait";
        }
        string err;
        if (HubKnows(entry))
        {
            try
            {
                if (job.Kind == "text")
                {
                    await host.HubTextAsync(entry.Id, job.Body!, stop.Token).ConfigureAwait(false);
                }
                else
                {
                    // through the hub there are no byte counts: it shows as going, then sent
                    Transfers.Start(job.Id, "out", job.Fp, job.Peer, job.Name ?? "", job.Size, "hub");
                    await host.HubUploadAsync(entry.Id, job.Path!, job.Name!, job.Mime!, stop.Token).ConfigureAwait(false);
                }
                Finish(job, JobState.Done, route: host.HubOnline(entry.Id) ? "hub" : "hub-mailbox");
                return "done";
            }
            catch (Exception e) when (e is not OperationCanceledException)
            {
                log.LogInformation("mesh: through the hub failed: {Error}", e.Message);
                err = $"the hub: {e.Message}";
            }
        }
        else
        {
            // a device with no hub never hears of one (docs/mesh.md: the hub is optional)
            err = host.HubId is null ? "not reachable right now" : "not reachable directly, and no hub knows it right now";
        }
        WaitJob(job, err, retry: false);
        return "wait";
    }

    /// <summary>The job goes back to the queue; a transfer that had started says it's waiting.</summary>
    void WaitJob(OutboxJob job, string error, bool retry, bool attempted = false)
    {
        Outbox.Update(job.Id, j => j with { State = JobState.Queued, Error = error, Retry = retry, Attempts = j.Attempts + (attempted ? 1 : 0) });
        if (job.Kind == "file" && Transfers.Get(job.Id) is not null)
        {
            Transfers.Finish(job.Id, TransferState.Waiting, error);
        }
    }

    /// <summary>"ok"; "paused: …" when the peer paused sharing with this device (it waits); "cancelled…"; else "refused: …" for good.</summary>
    static string Outcome(bool ok, string error) =>
        ok ? "ok" : error.StartsWith("paused:", StringComparison.Ordinal) || error.StartsWith("cancelled", StringComparison.Ordinal) ? error : $"refused: {error}";

    async Task<string> DirectTextAsync(MeshLink link, OutboxJob job)
    {
        var waiter = new TaskCompletionSource<(bool Ok, string Error)>(TaskCreationOptions.RunContinuationsAsynchronously);
        acks[job.Id] = (waiter, link.Fp);
        try
        {
            if (!await link.SendAsync(new JsonObject { ["t"] = "text", ["id"] = job.Id, ["body"] = job.Body, ["ts"] = job.Created }).ConfigureAwait(false))
            {
                return "the link dropped";
            }
            try
            {
                var (ok, error) = await waiter.Task.WaitAsync(AckTimeout, stop.Token).ConfigureAwait(false);
                return Outcome(ok, error);
            }
            catch (TimeoutException)
            {
                return "no answer";
            }
        }
        finally
        {
            acks.TryRemove(job.Id, out _);
        }
    }

    async Task<string> DirectFileAsync(MeshLink link, OutboxJob job)
    {
        if (link.Browser is { } conn)
        {
            return await BrowserFileAsync(link, conn, job).ConfigureAwait(false);
        }
        var offer = new Offer(job.Id, link.Fp, job.Name!, job.Size, job.Mime!,
            () => new FileStream(job.Path!, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete, 1, true),
            () => FileChanged(job))
        {
            OnProgress = n => Transfers.Progress(job.Id, n),
        };
        offers[job.Id] = offer;
        try
        {
            if (cancelJobs.ContainsKey(job.Id))
            {
                return "cancelled";
            }
            if (!await link.SendAsync(offer.Message()).ConfigureAwait(false))
            {
                return "the link dropped";
            }
            while (true)
            {
                try
                {
                    var (ok, error) = await offer.Done.WaitAsync(TimeSpan.FromSeconds(1), stop.Token).ConfigureAwait(false);
                    return Outcome(ok, error);
                }
                catch (TimeoutException)
                {
                }
                var idle = offer.Idle;
                if (idle > Stall || (link.Closed && idle > TimeSpan.FromSeconds(5)))
                {
                    // gone quiet, or the peer went away: offer it again later, and it resumes
                    return $"stopped at {offer.Sent} bytes sent";
                }
                if (Trust.Get(link.Fp) is null)
                {
                    return "refused: not trusted any more";
                }
            }
        }
        finally
        {
            offers.TryRemove(job.Id, out _);
        }
    }

    /// <inheritdoc/>
    public Offer? GetOffer(string id) => offers.GetValueOrDefault(id);

    /// <inheritdoc/>
    public long MaxRate => options.MaxRate;

    // --- pairing ---------------------------------------------------------------------------------

    /// <inheritdoc/>
    public (int Status, JsonObject Body) Pair(string method, string path, JsonObject? body, string address)
    {
        var (action, rid) = MeshServer.PairRoute(path);
        return (action, method) switch
        {
            ("open", "POST") => Incoming.Open(body, PeerId, Name),
            ("open", _) => (405, new JsonObject { ["error"] = "POST" }),
            ("hello", "POST") => Knocks.Answer(body, address, Hotspot.Me(PeerId, Identity.Fingerprint, Name, Port)),
            ("hello", _) => (405, new JsonObject { ["error"] = "POST" }),
            ("status", "GET") => Incoming.Status(rid!),
            ("confirm", "POST") => Incoming.Confirm(rid!, body),
            ("cancel", "POST") => Incoming.Cancel(rid!),
            ("", _) => (404, new JsonObject { ["error"] = "not found" }),
            _ => (405, new JsonObject { ["error"] = "method not allowed" }),
        };
    }

    void OnPairRequest(PairRequestInfo req)
    {
        log.LogWarning("mesh: {Who} ({Id}) wants to pair, code {Code}", req.Name, req.Id, req.Code);
        services.Notifications?.Show(new Notification
        {
            Title = $"{req.Name} wants to pair", Body = $"Code {req.Code}. Accept only if {req.Name} shows the same code.",
            Tag = $"pair-{req.Request}", Urgent = true,
            Buttons =
            [
                new NotificationAction("Accept", NotificationActionKind.AcceptPairing, req.Request),
                new NotificationAction("Deny", NotificationActionKind.DenyPairing, req.Request),
            ],
        });
        PairingRequested?.Invoke(req);
    }

    [GeneratedRegex(@"^\[?([0-9A-Za-z.:\-]+?)\]?(?::(\d{1,5}))?$")]
    private static partial Regex AddressPattern();

    [GeneratedRegex(@"^([0-9.]+|[0-9a-fA-F:]+:[0-9a-fA-F:]*|[A-Za-z0-9.\-]+\.[A-Za-z]+)$")]
    private static partial Regex HostPattern();

    (string Host, int Port, string? Expect) PairTarget(string target)
    {
        var t = (target ?? "").Trim();
        var q = t.ToLowerInvariant();
        var seen = Nearby;
        var matches = seen.Where(s => string.Equals(s.Name, t, StringComparison.OrdinalIgnoreCase) || s.Id == q ||
                                      (q.Length >= 8 && s.Fp.StartsWith(q, StringComparison.Ordinal))).ToList();
        var distinct = matches.Select(s => s.Fp).Distinct().Count();
        if (distinct == 1)
        {
            var s = matches[0];
            return (s.Addresses[0], s.Port, s.Fp);
        }
        if (distinct > 1)
        {
            throw new ArgumentException($"more than one peer on this network is called {t}; use its id");
        }
        var m = AddressPattern().Match(t);
        if (m.Success && (m.Groups[2].Success || HostPattern().IsMatch(m.Groups[1].Value)))
        {
            var port = m.Groups[2].Success ? int.Parse(m.Groups[2].Value, System.Globalization.CultureInfo.InvariantCulture) : MeshProtocol.DefaultPort;
            if (port is <= 0 or >= 65536)
            {
                throw new ArgumentException("bad port");
            }
            return (m.Groups[1].Value, port, null);
        }
        throw new ArgumentException($"no peer called \"{t}\" is announcing itself on this network; give its address instead");
    }

    /// <summary>
    /// Asks a peer (by name or id on the LAN, or by address[:port]) to pair. Show the code;
    /// then <see cref="PairConfirmAsync"/> once the owner has compared it.
    /// </summary>
    public async Task<PairStart> PairStartAsync(string target, CancellationToken ct = default)
    {
        var (h, port, expect) = PairTarget(target);
        var og = new OutgoingPairing(Identity, PeerId, Name, h, port, expect);
        try
        {
            await og.StartAsync(ct).ConfigureAwait(false);
        }
        catch (Exception e) when (e is HttpRequestException or TaskCanceledException)
        {
            og.Dispose();
            throw new PairException($"couldn't reach {h}:{port}: {e.Message}", e);
        }
        catch
        {
            og.Dispose();
            throw;
        }
        if (og.PeerFp == Identity.Fingerprint)
        {
            og.Dispose();
            throw new PairException("that's this device");
        }
        outgoing[og.Request!] = og;
        return new PairStart(og.Request!, og.Code!, og.PeerId, og.PeerName, og.PeerFp, Addresses.HostPort(h, port));
    }

    /// <summary>
    /// The owner here says whether the codes match, and whether the other device is theirs
    /// (<see cref="Perms.Own"/>) or someone else's (<see cref="Perms.Other"/>), which sets what
    /// it may do (docs/mesh.md §9.9). Yes: wait (in the background) for the peer's answer, and
    /// trust it only when it accepts too. No: cancel.
    /// </summary>
    public async Task<string> PairConfirmAsync(string request, bool yes, string relation = Perms.Own)
    {
        if (!outgoing.TryGetValue(request, out var og))
        {
            throw new ArgumentException("no such pairing request");
        }
        if (!yes)
        {
            await og.CancelAsync().ConfigureAwait(false);
            og.State = PairState.Cancelled;
            return og.State;
        }
        if (!Perms.Relations.Contains(relation))
        {
            throw new ArgumentException("relation must be \"own\" or \"other\"", nameof(relation));
        }
        og.Relation = relation;
        og.LocalOk = true;
        Track(Task.Run(() => PairWaitAsync(og)));
        return og.State;
    }

    /// <summary>Where a pairing this device started stands.</summary>
    public string PairStatus(string request) => outgoing.TryGetValue(request, out var og) ? og.State : PairState.Expired;

    async Task PairWaitAsync(OutgoingPairing og)
    {
        var end = DateTimeOffset.UtcNow + IncomingPairings.RequestTtl;
        while (DateTimeOffset.UtcNow < end && !stop.IsCancellationRequested)
        {
            string state;
            try
            {
                state = await og.PollAsync(stop.Token).ConfigureAwait(false);
            }
            catch (Exception e) when (e is HttpRequestException or TaskCanceledException or PairException)
            {
                log.LogDebug("mesh: polling the pairing request: {Error}", e.Message);
                state = PairState.Waiting;
            }
            if (state == PairState.Accepted && og.LocalOk)
            {
                try
                {
                    var tailnet = Addresses.IsTailnet(og.Host);
                    var entry = TrustEntry.Make(og.PeerId, og.PeerName, og.PeerCertPem, TrustSource.Paired, tailnet ? [] : [og.Host], og.Port,
                        tailnet ? og.Host : null, og.PeerOs, relation: og.Relation);
                    Trust.AddPaired(entry);
                    log.LogInformation("mesh: paired with {Who} ({Fp}), {Whose}", entry.Name, entry.Fp, entry.IsOther ? "someone else's" : "your own device");
                    og.State = PairState.Accepted;
                    Paired?.Invoke(entry);
                }
                catch (Exception e) when (e is FormatException or InvalidOperationException)
                {
                    log.LogWarning("mesh: pairing failed: {Error}", e.Message);
                    og.State = PairState.Expired;
                }
                return;
            }
            if (state is PairState.Denied or PairState.Expired or PairState.Cancelled)
            {
                og.State = state;
                return;
            }
            try
            {
                await Task.Delay(1500, stop.Token).ConfigureAwait(false);
            }
            catch (OperationCanceledException)
            {
                return;
            }
        }
        og.State = PairState.Expired;
    }

    /// <summary>Whether this device accepted the peer's pairing request less than <see cref="PairGrace"/> ago.</summary>
    internal bool JustAccepted(string fp)
    {
        if (!accepted.TryGetValue(fp, out var at))
        {
            return false;
        }
        if (DateTimeOffset.UtcNow - at <= PairGrace)
        {
            return true;
        }
        accepted.TryRemove(fp, out _);
        return false;
    }

    /// <summary>
    /// The owner's answer to a request another device made: and, accepting, whether it's
    /// theirs (<see cref="Perms.Own"/>) or someone else's (<see cref="Perms.Other"/>). Returns
    /// the peer when accepted.
    /// </summary>
    public TrustEntry? PairAnswer(string request, bool accept, string relation = Perms.Own)
    {
        if (accept && !Perms.Relations.Contains(relation))
        {
            throw new ArgumentException("relation must be \"own\" or \"other\"", nameof(relation));
        }
        var r = Incoming.Answer(request, accept) ?? throw new ArgumentException("no such pairing request waiting (it may have expired)");
        services.Notifications?.Clear($"pair-{request}");
        if (!accept)
        {
            log.LogInformation("mesh: refused to pair with {Who}", r.Info.Name);
            return null;
        }
        if (r.Info.Browser)
        {
            var browser = TrustEntry.MakeBrowser(r.Info.Name, Convert.ToBase64String(r.Der), r.Info.Os.Length > 0 ? r.Info.Os : "ios", relation: relation);
            Trust.AddBrowser(browser);
            log.LogInformation("iphone: paired with {Who} ({Fp}), {Whose}", browser.Name, browser.Fp, browser.IsOther ? "someone else's" : "your own device");
            Paired?.Invoke(browser);
            return browser;
        }
        var entry = TrustEntry.Make(r.Info.Id, r.Info.Name, Certificates.ToPem(r.Der), TrustSource.Paired, os: r.Info.Os, relation: relation);
        Trust.AddPaired(entry);
        accepted[entry.Fp] = DateTimeOffset.UtcNow;
        log.LogInformation("mesh: paired with {Who} ({Fp}), {Whose}", entry.Name, entry.Fp, entry.IsOther ? "someone else's" : "your own device");
        Paired?.Invoke(entry);
        return entry;
    }

    /// <summary>
    /// Stops trusting a directly paired peer, and tells it if it's reachable. A peer the
    /// hub vouches for can't be unpaired here: the next roster would bring it back.
    /// Returns whether the peer was told.
    /// </summary>
    public async Task<bool> UnpairAsync(string fp)
    {
        var entry = EntryOf(fp);
        if (entry.Source is not (TrustSource.Paired or TrustSource.Browser))
        {
            throw new InvalidOperationException($"{entry.Name} is trusted because your hub lists it. Remove it on the hub, and every device stops trusting it.");
        }
        var told = false;
        if (await DirectAsync(fp).ConfigureAwait(false) is { } link)
        {
            told = await link.SendAsync(new JsonObject { ["t"] = "unpair" }).ConfigureAwait(false);
        }
        Trust.Remove(fp);
        log.LogInformation("mesh: unpaired {Who}", entry.Name);
        return told;
    }

    // --- status -----------------------------------------------------------------------------------

    void OnSeen(SeenPeer s)
    {
        if (Trust.Get(s.Fp) is not null && Outbox.ForPeer(s.Fp).Count > 0)
        {
            Kick();
        }
    }

    /// <summary>Asks the outbox to try again now (the hub came back, say).</summary>
    public void Retry() => Kick();

    /// <summary>A trusted peer by name, id or fingerprint (prefix). Throws when none or several match.</summary>
    public TrustEntry Resolve(string query)
    {
        var found = Trust.Find(query);
        return found.Count switch
        {
            0 => throw new ArgumentException($"no trusted peer called \"{query}\""),
            1 => found[0],
            _ => throw new ArgumentException($"\"{query}\" matches more than one peer: " + string.Join(", ", found.Select(e => $"{e.Name} ({e.Id})"))),
        };
    }

    /// <summary>The latest state a peer published, by kind.</summary>
    public IReadOnlyDictionary<string, JsonNode?> StateOf(string fp) =>
        peerState.TryGetValue(fp, out var d) ? new Dictionary<string, JsonNode?>(d) : new Dictionary<string, JsonNode?>();

    /// <summary>A summary for the UI (and the tests): who this is, the peers, who's nearby, what waits.</summary>
    public JsonObject Status()
    {
        var seen = Nearby;
        var peers = new JsonArray();
        foreach (var e in Trust.All())
        {
            var link = OpenLink(e.Fp);
            var o = JsonSerializer.SerializeToNode(e) as JsonObject ?? [];
            o.Remove("cert_pem");
            o["link"] = link is null ? null : $"{link.Kind} {link.Address}";
            o["on_lan"] = seen.Any(s => s.Fp == e.Fp);
            // what it said about how it treats this device (a hint), and its last no
            o["remote"] = RemotePermOf(e.Fp) is { } rp ? RemoteJson(rp) : null;
            o["features"] = Json.Array(link is null ? [] : FeaturesOf(e.Fp));
            o["refused"] = LastRefusal(e.Fp) is { } r
                ? new JsonObject { ["re"] = r.Re, ["cap"] = r.Cap, ["why"] = r.Why, ["text"] = r.Text, ["ts"] = r.At.ToUnixTimeMilliseconds() / 1000.0 }
                : null;
            peers.Add(o);
        }
        var trusted = Trust.All().Select(e => e.Fp).ToHashSet();
        return new JsonObject
        {
            ["id"] = PeerId, ["name"] = Name, ["fp"] = Identity.Fingerprint, ["port"] = Port, ["paused_all"] = PausedAll,
            ["capabilities"] = Json.Array(Perms.Capabilities), ["peers"] = peers,
            ["nearby"] = new JsonArray(seen.Where(s => !trusted.Contains(s.Fp)).Select(s => (JsonNode)new JsonObject
            {
                ["id"] = s.Id, ["name"] = s.Name, ["fp"] = s.Fp, ["os"] = s.Os, ["addresses"] = Json.Array(s.Addresses), ["port"] = s.Port,
            }).ToArray()),
            ["incoming"] = JsonSerializer.SerializeToNode(Incoming.Waiting()),
            ["outbox"] = JsonSerializer.SerializeToNode(Outbox.Queued()),
            ["transfers"] = JsonSerializer.SerializeToNode(Transfers.List()),
            ["refused"] = Refused,
        };
    }

    static JsonObject RemoteJson(RemotePerm p)
    {
        var allow = new JsonObject();
        foreach (var (c, on) in p.Allow)
        {
            allow[c] = on;
        }
        return new JsonObject { ["paused"] = p.Paused, ["allow"] = allow };
    }

    /// <summary>A message's source when it came over a direct link: replies and files go back to that peer.</summary>
    sealed class PeerSource(MeshNode node, string fp) : IRemoteSource
    {
        public string Kind => "peer";

        public async Task<bool> ReplyAsync(JsonObject message)
        {
            var link = await node.DirectAsync(fp).ConfigureAwait(false);
            return link is not null && await link.SendAsync(message).ConfigureAwait(false);
        }

        // to the peer that asked, whatever `to` says
        public Task DeliverFileAsync(string name, byte[] data, string mime, string to, CancellationToken ct = default)
        {
            node.SendBytes(fp, name, data, mime);
            return Task.CompletedTask;
        }
    }
}

/// <summary>A file's type from its extension, for offers.</summary>
public static class MimeTypes
{
    static readonly Microsoft.AspNetCore.StaticFiles.FileExtensionContentTypeProvider Provider = new();

    /// <summary>The type, or application/octet-stream.</summary>
    public static string Of(string path) => Provider.TryGetContentType(path, out var t) ? t : "application/octet-stream";
}
