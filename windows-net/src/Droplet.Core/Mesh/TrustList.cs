using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Droplet.Core.Common;

namespace Droplet.Core.Mesh;

/// <summary>Why a peer is trusted.</summary>
public static class TrustSource
{
    /// <summary>Vouched for by the hub, through its roster. Replaced by each roster fetch.</summary>
    public const string Roster = "roster";

    /// <summary>Paired directly by the owner. Only goes when unpaired.</summary>
    public const string Paired = "paired";

    /// <summary>
    /// The iPhone web app, paired over WebRTC (docs/iphone.md): a bare public key
    /// (<see cref="TrustEntry.Key"/>) instead of a certificate. It never takes part in TLS
    /// and is never dialled; it connects while it's open. Only goes when unpaired.
    /// </summary>
    public const string Browser = "browser";
}

/// <summary>One trusted peer (docs/mesh.md §3). The certificate is kept in full.</summary>
public sealed record TrustEntry
{
    /// <summary>Its peer id.</summary>
    [JsonPropertyName("id")] public required string Id { get; init; }

    /// <summary>Its name.</summary>
    [JsonPropertyName("name")] public required string Name { get; init; }

    /// <summary>Its certificate's fingerprint.</summary>
    [JsonPropertyName("fp")] public required string Fp { get; init; }

    /// <summary>Its certificate, PEM.</summary>
    [JsonPropertyName("cert_pem")] public required string CertPem { get; init; }

    /// <summary><see cref="TrustSource"/>.</summary>
    [JsonPropertyName("source")] public required string Source { get; init; }

    /// <summary>LAN addresses it was seen at, newest first.</summary>
    [JsonPropertyName("lan")] public List<string> Lan { get; init; } = [];

    /// <summary>Its mesh port.</summary>
    [JsonPropertyName("port")] public int? Port { get; init; }

    /// <summary>Its tailnet address.</summary>
    [JsonPropertyName("tailnet_ip")] public string? TailnetIp { get; init; }

    /// <summary>android, windows or linux.</summary>
    [JsonPropertyName("os")] public string Os { get; init; } = "";

    /// <summary>What it can do.</summary>
    [JsonPropertyName("caps")] public List<string> Caps { get; init; } = [];

    /// <summary>The hub whose roster lists it: messages may go through that hub.</summary>
    [JsonPropertyName("hub")] public string Hub { get; init; } = "";

    /// <summary>When it was added, Unix seconds.</summary>
    [JsonPropertyName("added")] public long Added { get; init; }

    /// <summary>
    /// The owner's answer to "Is it your device, or someone else's?" (docs/mesh.md §9.9):
    /// <see cref="Perms.Own"/> or <see cref="Perms.Other"/>. Never sent to the peer.
    /// </summary>
    [JsonPropertyName("relation")] public string Relation { get; init; } = Perms.Own;

    /// <summary>A switch per capability (<see cref="Perms.Capabilities"/>); null only in an entry from before them (everything on).</summary>
    [JsonPropertyName("allow")] public IReadOnlyDictionary<string, bool>? Allow { get; init; }

    /// <summary>Paused: nothing is shared with it, either way, until it's resumed.</summary>
    [JsonPropertyName("paused")] public bool Paused { get; init; }

    /// <summary>
    /// What the owner calls it here ("Brian's laptop"; "" for none), shown instead of its own
    /// name (docs/mesh.md §9.11). Only on this device: never sent to anyone.
    /// </summary>
    [JsonPropertyName("nickname")] public string Nickname { get; init; } = "";

    /// <summary>A browser's public key (base64 SPKI); null for every other peer.</summary>
    [JsonPropertyName("key")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public string? Key { get; init; }

    /// <summary>The iPhone web app: never dialled, never a TLS peer.</summary>
    [JsonIgnore] public bool IsBrowser => Source == TrustSource.Browser;

    /// <summary>Someone else's device.</summary>
    [JsonIgnore] public bool IsOther => Relation == Perms.Other;

    /// <summary>What to call it here: its nickname, else its own name.</summary>
    [JsonIgnore] public string Label => Nickname.Length > 0 ? Nickname : Name;

    /// <summary>
    /// A checked entry. Throws <see cref="FormatException"/> when the id, certificate or
    /// fingerprint is wrong (a damaged or forged entry is never trusted).
    /// </summary>
    public static TrustEntry Make(string? peerId, string? name, string? certPem, string source, IEnumerable<string?>? lan = null,
        long? port = null, string? tailnetIp = null, string? os = null, IEnumerable<string>? caps = null, string? fp = null,
        string? hub = null, string? relation = null, IEnumerable<KeyValuePair<string, bool>>? allow = null, bool paused = false)
    {
        if (source is not (TrustSource.Roster or TrustSource.Paired))
        {
            throw new FormatException($"bad source {source}");
        }
        if (peerId is null || !MeshIdentity.PeerIdPattern().IsMatch(peerId))
        {
            throw new FormatException("bad peer id");
        }
        var der = Certificates.PemToDer(certPem);
        var real = Fingerprint.Of(der);
        if (fp is not null && Fingerprint.Normalize(fp) != real)
        {
            throw new FormatException("the fingerprint doesn't match the certificate");
        }
        var tip = Addresses.Clean(tailnetIp is null ? [] : [tailnetIp], 1);
        return new TrustEntry
        {
            Id = peerId,
            Name = Clean.Name(name, peerId),
            Fp = real,
            CertPem = Certificates.ToPem(der),
            Source = source,
            Lan = Addresses.Clean(lan),
            Port = Clean.Port(port),
            TailnetIp = tip.Count > 0 ? tip[0] : null,
            Os = Truncate(Clean.Name(os), 20),
            Caps = Clean.Caps(caps),
            Hub = hub is not null && MeshIdentity.PeerIdPattern().IsMatch(hub) ? hub : "",
            Added = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            // missing: your own device with everything on, as every peer was before (§9.9)
            Relation = Perms.CleanRelation(relation),
            Allow = Perms.CleanAllow(allow, Perms.CleanRelation(relation)),
            Paused = paused,
        };
    }

    /// <summary>
    /// A checked entry for a browser peer (the iPhone web app, docs/iphone.md): a bare P-256
    /// public key, no certificate. Its fingerprint is the SHA-256 of the key's
    /// SubjectPublicKeyInfo, and its id the first 16 hex of that. Throws <see cref="FormatException"/>.
    /// </summary>
    public static TrustEntry MakeBrowser(string? name, string? key, string? os = "ios", string? fp = null, string? relation = null,
        IEnumerable<KeyValuePair<string, bool>>? allow = null, bool paused = false)
    {
        var spki = P256Spki(key);
        var real = Fingerprint.Of(spki);
        if (fp is not null && Fingerprint.Normalize(fp) != real)
        {
            throw new FormatException("the fingerprint doesn't match the key");
        }
        return new TrustEntry
        {
            Id = real[..16],
            Name = Clean.Name(name, "iPhone"),
            Fp = real,
            CertPem = "",
            Source = TrustSource.Browser,
            Os = Truncate(Clean.Name(os), 20),
            Added = DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
            Relation = Perms.CleanRelation(relation),
            Allow = Perms.CleanAllow(allow, Perms.CleanRelation(relation)),
            Paused = paused,
            Key = Convert.ToBase64String(spki),
        };
    }

    /// <summary>A browser's public key (base64 of its SubjectPublicKeyInfo DER), checked to be EC P-256. Throws <see cref="FormatException"/>.</summary>
    public static byte[] P256Spki(object? key)
    {
        if (key is not string s || s.Length == 0 || s.Length > 400 || s.Length % 4 != 0 ||
            !s.All(c => char.IsAsciiLetterOrDigit(c) || c is '+' or '/' or '='))
        {
            throw new FormatException("bad key");
        }
        byte[] spki;
        try
        {
            spki = Convert.FromBase64String(s);
            using var ec = System.Security.Cryptography.ECDsa.Create();
            ec.ImportSubjectPublicKeyInfo(spki, out var read);
            if (read != spki.Length)
            {
                throw new FormatException("bad key");
            }
            var curve = ec.ExportParameters(false).Curve;
            if (curve.Oid?.Value != "1.2.840.10045.3.1.7" && curve.Oid?.FriendlyName is not ("nistP256" or "ECDSA_P256"))
            {
                throw new FormatException("not a P-256 key");
            }
        }
        catch (System.Security.Cryptography.CryptographicException)
        {
            throw new FormatException("not an EC public key");
        }
        return spki;
    }

    internal static string Truncate(string s, int n) => s.Length > n ? s[..n] : s;
}

/// <summary>
/// The trust list: the peers this device talks to (docs/mesh.md §3). Kept as JSON
/// (<c>{"v":1,"peers":{"&lt;fp&gt;": entry}}</c>, the reference's layout), keyed by
/// fingerprint. Thread-safe.
/// </summary>
public sealed class TrustList
{
    static readonly JsonSerializerOptions Options = new(Json.Indented)
    {
        DefaultIgnoreCondition = JsonIgnoreCondition.Never,
    };

    readonly string path;
    readonly string ownFp;
    readonly Lock gate = new();
    Dictionary<string, TrustEntry> peers = [];

    /// <summary>Loads the list at <paramref name="path"/>; this device's own fingerprint is never trusted.</summary>
    public TrustList(string path, string ownFp)
    {
        this.path = path;
        this.ownFp = ownFp;
        Load();
    }

    /// <summary>
    /// Raised (outside any lock) after the set of trusted certificates changes: links to a
    /// peer no longer trusted must close.
    /// </summary>
    public event Action? CertificatesChanged;

    sealed record FileForm([property: JsonPropertyName("v")] int V, [property: JsonPropertyName("peers")] Dictionary<string, JsonElement>? Peers);

    void Load()
    {
        var text = AtomicFile.TryReadText(path);
        if (text is null)
        {
            return;
        }
        FileForm? raw;
        try
        {
            raw = JsonSerializer.Deserialize<FileForm>(text);
        }
        catch (JsonException)
        {
            return;
        }
        var loaded = new Dictionary<string, TrustEntry>();
        foreach (var (fp, e) in raw?.Peers ?? [])
        {
            try
            {
                // the owner's choices are read leniently: one that makes no sense is the default, not a lost peer
                if (JsonNode.Parse(e.GetRawText()) is not JsonObject obj)
                {
                    continue;
                }
                var (relation, allow, paused) = (obj.Str("relation"), Perms.BoolsOf(obj["allow"]), obj.Bool("paused") == true);
                obj.Remove("relation");
                obj.Remove("allow");
                obj.Remove("paused");
                if (obj.Str("source") == TrustSource.Browser)
                {
                    var b = TrustEntry.MakeBrowser(obj.Str("name"), obj.Str("key"), obj.Str("os"), fp, relation, allow, paused) with
                    {
                        Added = obj.Int("added") is { } a && a > 0 ? a : DateTimeOffset.UtcNow.ToUnixTimeSeconds(),
                        Nickname = Names.CleanNickname(obj.Str("nickname")),
                    };
                    if (b.Fp != ownFp)
                    {
                        loaded[b.Fp] = b;
                    }
                    continue;
                }
                var stored = obj.Deserialize<TrustEntry>();
                if (stored is null)
                {
                    continue;
                }
                // re-checked, so a damaged entry is dropped, never trusted
                var entry = TrustEntry.Make(stored.Id, stored.Name, stored.CertPem, stored.Source, stored.Lan, stored.Port,
                    stored.TailnetIp, stored.Os, stored.Caps, fp, stored.Hub, relation, allow, paused) with
                { Added = stored.Added > 0 ? stored.Added : DateTimeOffset.UtcNow.ToUnixTimeSeconds(), Nickname = Names.CleanNickname(stored.Nickname) };
                if (entry.Fp != ownFp)
                {
                    loaded[entry.Fp] = entry;
                }
            }
            catch (Exception ex) when (ex is JsonException or FormatException or InvalidOperationException)
            {
            }
        }
        peers = loaded;
    }

    void Save()
    {
        var data = JsonSerializer.SerializeToUtf8Bytes(new { v = 1, peers }, Options);
        AtomicFile.Write(path, data);
    }

    // --- reading ---------------------------------------------------------------------

    /// <summary>The entry for a fingerprint, or null.</summary>
    public TrustEntry? Get(string? fp)
    {
        if (fp is null)
        {
            return null;
        }
        lock (gate)
        {
            return peers.GetValueOrDefault(fp);
        }
    }

    /// <summary>Trusted as a TLS peer: anything but a browser (whose fingerprint is of a key, not a certificate).</summary>
    public TrustEntry? GetTlsPeer(string? fp) => Get(fp) is { IsBrowser: false } e ? e : null;

    /// <summary>Every trusted peer, by name.</summary>
    public List<TrustEntry> All()
    {
        lock (gate)
        {
            return [.. peers.Values.OrderBy(e => e.Name.ToLowerInvariant(), StringComparer.Ordinal).ThenBy(e => e.Fp, StringComparer.Ordinal)];
        }
    }

    /// <summary>Peers matching a name (case-insensitive), an id, a fingerprint, or a fingerprint prefix of 8+ hex.</summary>
    public List<TrustEntry> Find(string? query)
    {
        var q = (query ?? "").Trim();
        var ql = q.ToLowerInvariant();
        List<TrustEntry> all;
        lock (gate)
        {
            all = [.. peers.Values];
        }
        var exact = all.Where(e => e.Id == ql || e.Fp == ql || string.Equals(e.Name, q, StringComparison.OrdinalIgnoreCase) ||
                                   (e.Nickname.Length > 0 && string.Equals(e.Nickname, q, StringComparison.OrdinalIgnoreCase))).ToList();
        if (exact.Count > 0)
        {
            return exact;
        }
        if (ql.Length >= 8)
        {
            var prefix = ql.Replace(":", "", StringComparison.Ordinal);
            return all.Where(e => e.Fp.StartsWith(prefix, StringComparison.Ordinal)).ToList();
        }
        return [];
    }

    // --- changing ----------------------------------------------------------------------

    /// <summary>Trusts a directly paired peer. A re-pair of the same peer id replaces its old certificate.</summary>
    public void AddPaired(TrustEntry entry)
    {
        ArgumentNullException.ThrowIfNull(entry);
        if (entry.Source != TrustSource.Paired)
        {
            throw new ArgumentException("not a paired entry", nameof(entry));
        }
        lock (gate)
        {
            if (entry.Fp == ownFp)
            {
                throw new InvalidOperationException("that's this device");
            }
            foreach (var (fp, e) in peers.ToList())
            {
                if (e.Id == entry.Id && e.Source == TrustSource.Paired && fp != entry.Fp)
                {
                    peers.Remove(fp);
                }
            }
            if (peers.TryGetValue(entry.Fp, out var old))
            {
                entry = entry with
                {
                    Lan = Addresses.Clean(entry.Lan.Concat(old.Lan)),
                    TailnetIp = entry.TailnetIp ?? old.TailnetIp,
                    Nickname = entry.Nickname.Length > 0 ? entry.Nickname : old.Nickname,
                };
            }
            peers[entry.Fp] = entry;
            Save();
        }
        CertificatesChanged?.Invoke();
    }

    /// <summary>Trusts a browser peer paired over WebRTC (docs/iphone.md). Not a TLS peer, so the mesh port's trust doesn't change.</summary>
    public void AddBrowser(TrustEntry entry)
    {
        ArgumentNullException.ThrowIfNull(entry);
        if (!entry.IsBrowser)
        {
            throw new ArgumentException("not a browser entry", nameof(entry));
        }
        lock (gate)
        {
            if (peers.TryGetValue(entry.Fp, out var old))
            {
                if (!old.IsBrowser)
                {
                    throw new InvalidOperationException("that key belongs to another peer");
                }
                entry = entry with { Nickname = entry.Nickname.Length > 0 ? entry.Nickname : old.Nickname };
            }
            peers[entry.Fp] = entry;
            Save();
        }
    }

    /// <summary>Stops trusting a peer. Returns what was removed.</summary>
    public TrustEntry? Remove(string fp)
    {
        TrustEntry? e;
        lock (gate)
        {
            if (!peers.Remove(fp, out e))
            {
                return null;
            }
            Save();
        }
        CertificatesChanged?.Invoke();
        return e;
    }

    /// <summary>
    /// Makes the roster peers exactly <paramref name="entries"/> (from hub
    /// <paramref name="hubId"/>). Paired peers stay, and learn fresher addresses from it.
    /// Returns (added, removed).
    /// </summary>
    public (int Added, int Removed) SyncRoster(IReadOnlyList<TrustEntry> entries, string hubId)
    {
        ArgumentNullException.ThrowIfNull(entries);
        int added = 0, removed = 0;
        bool changed;
        lock (gate)
        {
            var incoming = new Dictionary<string, TrustEntry>();
            foreach (var e in entries)
            {
                if (e.Fp != ownFp)
                {
                    incoming[e.Fp] = e;
                }
            }
            var before = peers.ToDictionary(p => p.Key, p => p.Value.CertPem);
            foreach (var (fp, e) in peers.ToList())
            {
                if (e.Source == TrustSource.Roster && !incoming.ContainsKey(fp))
                {
                    peers.Remove(fp);
                    removed++;
                }
                else if (e.Source == TrustSource.Paired && !incoming.ContainsKey(fp) && e.Hub == hubId)
                {
                    peers[fp] = e with { Hub = "" }; // still paired, but that hub no longer knows it
                }
            }
            foreach (var (fp, e) in incoming)
            {
                if (!peers.TryGetValue(fp, out var old))
                {
                    peers[fp] = e;
                    added++;
                }
                else if (old.Source == TrustSource.Paired)
                {
                    // direct pairing is the owner's own decision: it stays "paired", and
                    // learns where the peer is from the hub
                    peers[fp] = old with
                    {
                        Lan = Addresses.Clean(e.Lan.Concat(old.Lan)),
                        Port = e.Port ?? old.Port,
                        TailnetIp = e.TailnetIp ?? old.TailnetIp,
                        Os = e.Os.Length > 0 ? e.Os : old.Os,
                        Caps = e.Caps.Count > 0 ? e.Caps : old.Caps,
                        Hub = e.Hub,
                    };
                }
                else
                {
                    // the owner's switches and pause are theirs, not the hub's
                    peers[fp] = e with
                    {
                        Added = old.Added, Lan = Addresses.Clean(e.Lan.Concat(old.Lan)), Relation = old.Relation, Allow = old.Allow, Paused = old.Paused,
                        Nickname = old.Nickname,
                    };
                }
            }
            var after = peers.ToDictionary(p => p.Key, p => p.Value.CertPem);
            changed = before.Count != after.Count || before.Any(b => !after.TryGetValue(b.Key, out var pem) || pem != b.Value);
            Save();
        }
        if (changed)
        {
            CertificatesChanged?.Invoke();
        }
        return (added, removed);
    }

    /// <summary>
    /// Changes what the owner decided about a peer (docs/mesh.md §9.9). A new
    /// <paramref name="relation"/> starts from its defaults; <paramref name="allow"/> then
    /// changes only the capabilities it names. Returns the entry. Throws
    /// <see cref="ArgumentException"/> for an unknown peer, relation or capability.
    /// </summary>
    public TrustEntry SetPerms(string fp, string? relation = null, IReadOnlyDictionary<string, bool>? allow = null, bool? paused = null)
    {
        lock (gate)
        {
            if (fp is null || !peers.TryGetValue(fp, out var e))
            {
                throw new ArgumentException("that peer isn't trusted", nameof(fp));
            }
            var rel = e.Relation;
            var now = Perms.CleanAllow(e.Allow, rel);
            if (relation is not null)
            {
                if (!Perms.Relations.Contains(relation))
                {
                    throw new ArgumentException("relation must be \"own\" or \"other\"", nameof(relation));
                }
                rel = relation;
                now = Perms.Defaults(relation);
            }
            if (allow is not null)
            {
                if (allow.Keys.FirstOrDefault(c => !now.ContainsKey(c)) is { } unknown)
                {
                    throw new ArgumentException($"no capability called \"{unknown}\"; they are: {string.Join(", ", Perms.Capabilities)}", nameof(allow));
                }
                foreach (var (c, on) in allow)
                {
                    now[c] = on;
                }
            }
            e = e with { Relation = rel, Allow = now, Paused = paused ?? e.Paused };
            peers[fp] = e;
            Save();
            return e;
        }
    }

    /// <summary>
    /// What the owner calls a peer here, shown instead of its own name. Only on this device:
    /// it's never sent. Empty clears it. Throws <see cref="ArgumentException"/> for an unknown
    /// peer or a nickname that isn't one (docs/mesh.md §9.11).
    /// </summary>
    public TrustEntry SetNickname(string fp, string? nickname)
    {
        var nick = Names.Check(nickname ?? "", "a nickname", emptyOk: true);
        lock (gate)
        {
            if (fp is null || !peers.TryGetValue(fp, out var e))
            {
                throw new ArgumentException("that peer isn't trusted", nameof(fp));
            }
            e = e with { Nickname = nick };
            peers[fp] = e;
            Save();
            return e;
        }
    }

    /// <summary>
    /// A peer says it has a new name (<c>rename</c>). A peer paired directly names itself; the
    /// hub names the peers its roster brings, so those are left to the next roster. An invalid
    /// name is ignored. Returns the entry if the name changed, else null.
    /// </summary>
    public TrustEntry? Rename(string fp, string? name)
    {
        string clean;
        try
        {
            clean = Names.Check(name);
        }
        catch (ArgumentException)
        {
            return null;
        }
        lock (gate)
        {
            if (fp is null || !peers.TryGetValue(fp, out var e) || e.Source == TrustSource.Roster || e.Name == clean)
            {
                return null;
            }
            e = e with { Name = clean };
            peers[fp] = e;
            Save();
            return e;
        }
    }

    /// <summary>Records what an authenticated peer said about itself, or where it answered.</summary>
    public void Learn(string fp, string? address = null, long? port = null, string? name = null, string? peerId = null,
        string? os = null, IEnumerable<string>? caps = null, bool tailnet = false)
    {
        lock (gate)
        {
            if (!peers.TryGetValue(fp, out var e))
            {
                return;
            }
            var before = JsonSerializer.Serialize(e);
            if (!string.IsNullOrEmpty(address))
            {
                if (tailnet)
                {
                    var t = Addresses.Clean([address], 1);
                    e = e with { TailnetIp = t.Count > 0 ? t[0] : e.TailnetIp };
                }
                else
                {
                    e = e with { Lan = Addresses.Clean(new[] { address }.Concat(e.Lan)) };
                }
            }
            if (Clean.Port(port) is { } p)
            {
                e = e with { Port = p };
            }
            if (e.Source == TrustSource.Paired)
            {
                // the hub names roster peers; a paired peer names itself
                if (!string.IsNullOrEmpty(name))
                {
                    e = e with { Name = Clean.Name(name, e.Name) };
                }
                if (peerId is not null && MeshIdentity.PeerIdPattern().IsMatch(peerId))
                {
                    e = e with { Id = peerId };
                }
            }
            if (!string.IsNullOrEmpty(os))
            {
                e = e with { Os = TrustEntry.Truncate(Clean.Name(os), 20) };
            }
            if (caps is not null)
            {
                e = e with { Caps = Clean.Caps(caps) };
            }
            if (JsonSerializer.Serialize(e) != before)
            {
                peers[fp] = e;
                Save();
            }
        }
    }
}
