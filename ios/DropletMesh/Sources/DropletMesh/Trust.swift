import Foundation

/// One trusted peer (docs/mesh.md §3, trust.py).
public struct TrustEntry: Codable, Equatable {
    public enum Source: String, Codable {
        /// Vouched for by the hub's roster: replaced by each roster fetch.
        case roster
        /// Paired directly by the owner: only goes when unpaired.
        case paired
    }

    public var id: String
    public var name: String
    public var fp: String
    public var certPEM: String
    public var source: Source
    public var lan: [String]
    public var port: UInt16?
    public var tailnetIP: String?
    public var os: String
    public var caps: [String]
    public var hub: String
    public var added: Int
    public var relation: Relation
    public var allow: [String: Bool]
    public var paused: Bool
    /// What the owner here calls it. Never sent.
    public var nickname: String

    enum CodingKeys: String, CodingKey {
        case id, name, fp, source, lan, port, os, caps, hub, added, relation, allow, paused, nickname
        case certPEM = "cert_pem"
        case tailnetIP = "tailnet_ip"
    }

    public var perms: PeerPerms { PeerPerms(relation: relation, allow: allow, paused: paused) }
    /// The nickname, else its own name.
    public var label: String { nickname.isEmpty ? name : nickname }

    /// A checked entry; throws when the id, certificate or fingerprint is wrong.
    public static func make(id: String, name: String?, certPEM: String?, source: Source, lan: [String] = [],
                            port: Int? = nil, tailnetIP: String? = nil, os: String? = nil, caps: Any? = nil,
                            fp: String? = nil, hub: String? = nil, relation: Relation = .own,
                            allow: [String: Bool]? = nil, paused: Bool = false) throws -> TrustEntry {
        guard Patterns.peerID(id) else { throw MeshError("bad peer id") }
        guard let der = PEM.toDER(certPEM) else { throw MeshError("bad certificate") }
        let real = MeshCrypto.sha256Hex(der)
        if let fp = fp, normalizeFingerprint(fp) != real { throw MeshError("the fingerprint doesn't match the certificate") }
        let tip = TrustEntry.cleanAddresses(tailnetIP.map { [$0] } ?? [], limit: 1).first
        return TrustEntry(id: id, name: Names.clean(name, fallback: id), fp: real, certPEM: PEM.fromDER(der), source: source,
                          lan: cleanAddresses(lan), port: cleanPort(port), tailnetIP: tip,
                          os: String(Names.clean(os).prefix(20)), caps: Names.cleanCaps(caps),
                          hub: (hub.map { Patterns.peerID($0) } ?? false) ? hub! : "", added: Int(now()),
                          relation: relation, allow: Perms.cleanAllow(allow, relation), paused: paused, nickname: "")
    }

    static func cleanPort(_ v: Int?) -> UInt16? {
        guard let v = v, v > 0, v < 65536 else { return nil }
        return UInt16(v)
    }

    /// IP addresses only, no unspecified, multicast or IPv6 link-local ones; at most `limit`.
    static func cleanAddresses(_ items: [String], limit: Int = 6) -> [String] {
        var out: [String] = []
        for a in items {
            let s = String(a.split(separator: "%", maxSplits: 1, omittingEmptySubsequences: false).first ?? "")
            var v4 = in_addr(), v6 = in6_addr()
            var norm: String?
            if inet_pton(AF_INET, s, &v4) == 1 {
                let bytes = withUnsafeBytes(of: v4) { Array($0) }
                if bytes == [0, 0, 0, 0] || (224...239).contains(bytes[0]) { continue }
                norm = bytes.map(String.init).joined(separator: ".")
            } else if inet_pton(AF_INET6, s, &v6) == 1 {
                let bytes = withUnsafeBytes(of: v6) { Array($0) }
                if bytes.allSatisfy({ $0 == 0 }) || bytes[0] == 0xFF || (bytes[0] == 0xFE && bytes[1] & 0xC0 == 0x80) { continue }
                var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
                inet_ntop(AF_INET6, &v6, &buf, socklen_t(buf.count))
                norm = String(cString: buf)
            }
            if let n = norm, !out.contains(n) { out.append(n) }
        }
        return Array(out.prefix(limit))
    }
}

/// The trust list: the peers this device talks to, kept as JSON in the app's own storage.
public final class TrustList {
    public let url: URL
    public let ownFingerprint: String
    private let lock = NSRecursiveLock()
    private var peers: [String: TrustEntry] = [:]
    /// Called after the set of trusted certificates changes (outside the lock).
    var onChange: (() -> Void)?

    public init(url: URL, ownFingerprint: String) {
        self.url = url
        self.ownFingerprint = ownFingerprint
        load()
    }

    private struct File: Codable {
        var v: Int
        var peers: [String: TrustEntry]
    }

    private func load() {
        guard let data = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(File.self, from: data) else { return }
        var out: [String: TrustEntry] = [:]
        for (fp, e) in f.peers {
            // a damaged entry is dropped, never trusted
            guard var checked = try? TrustEntry.make(id: e.id, name: e.name, certPEM: e.certPEM, source: e.source, lan: e.lan,
                                                     port: e.port.map { Int($0) }, tailnetIP: e.tailnetIP, os: e.os, caps: e.caps,
                                                     fp: fp, hub: e.hub, relation: e.relation, allow: e.allow, paused: e.paused)
            else { continue }
            checked.added = e.added
            checked.nickname = (try? Names.check(e.nickname, emptyOK: true)) ?? ""
            if checked.fp != ownFingerprint { out[checked.fp] = checked }
        }
        peers = out
    }

    private func save() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        guard let data = try? enc.encode(File(v: 1, peers: peers)) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? data.write(to: url, options: [.atomic])
        #endif
    }

    private func changed(_ certs: Bool) {
        save()
        if certs { DispatchQueue.global().async { [weak self] in self?.onChange?() } }
    }

    // MARK: reading

    public func get(_ fp: String?) -> TrustEntry? {
        lock.lock(); defer { lock.unlock() }
        return peers[fp ?? ""]
    }

    public func isTrusted(_ fp: String) -> Bool { get(fp) != nil }

    public func all() -> [TrustEntry] {
        lock.lock(); defer { lock.unlock() }
        return peers.values.sorted { ($0.name.lowercased(), $0.fp) < ($1.name.lowercased(), $1.fp) }
    }

    /// Peers matching a name or nickname (case-insensitive), an id or a fingerprint prefix of 8+ hex.
    public func find(_ query: String) -> [TrustEntry] {
        let q = query.trimmingCharacters(in: .whitespaces)
        let ql = q.lowercased()
        let list = all()
        let exact = list.filter { $0.id == ql || $0.fp == ql || $0.name.lowercased() == ql || (!$0.nickname.isEmpty && $0.nickname.lowercased() == ql) }
        if !exact.isEmpty { return exact }
        if ql.count >= 8 { return list.filter { $0.fp.hasPrefix(ql.replacingOccurrences(of: ":", with: "")) } }
        return []
    }

    // MARK: changing

    /// Trusts a directly paired peer. A re-pair of the same device id replaces its old certificate.
    public func addPaired(_ entry: TrustEntry) throws {
        var entry = entry
        lock.lock()
        guard entry.fp != ownFingerprint else { lock.unlock(); throw MeshError("that's this device") }
        for (fp, e) in peers where e.id == entry.id && e.source == .paired && fp != entry.fp { peers[fp] = nil }
        if let old = peers[entry.fp] {
            entry.lan = TrustEntry.cleanAddresses(entry.lan + old.lan)
            if entry.nickname.isEmpty { entry.nickname = old.nickname }
            entry.tailnetIP = entry.tailnetIP ?? old.tailnetIP
        }
        peers[entry.fp] = entry
        lock.unlock()
        changed(true)
    }

    /// Changes what the owner decided. A new relation starts from its defaults; `allow` then
    /// changes only the capabilities it names.
    @discardableResult
    public func setPerms(_ fp: String, relation: Relation? = nil, allow: [String: Bool]? = nil, paused: Bool? = nil) throws -> TrustEntry {
        lock.lock(); defer { lock.unlock() }
        guard var e = peers[fp] else { throw MeshError("that peer isn't trusted") }
        if let r = relation {
            e.relation = r
            e.allow = Perms.defaults(r)
        }
        if let a = allow {
            if let bad = a.keys.first(where: { !Perms.capabilities.contains($0) }) {
                throw MeshError("no capability called \(bad); they are: \(Perms.capabilities.joined(separator: ", "))")
            }
            for (c, on) in a { e.allow[c] = on }
        }
        if let p = paused { e.paused = p }
        peers[fp] = e
        save()
        return e
    }

    @discardableResult
    public func setNickname(_ fp: String, _ nickname: String) throws -> TrustEntry {
        let nick = try Names.check(nickname, what: "a nickname", emptyOK: true)
        lock.lock(); defer { lock.unlock() }
        guard var e = peers[fp] else { throw MeshError("that peer isn't trusted") }
        e.nickname = nick
        peers[fp] = e
        save()
        return e
    }

    /// A peer says it has a new name. A paired peer names itself; the hub names roster peers.
    /// Returns the entry if the name changed.
    @discardableResult
    public func rename(_ fp: String, _ name: Any?) -> TrustEntry? {
        guard let s = name as? String, let n = try? Names.check(s) else { return nil }
        lock.lock(); defer { lock.unlock() }
        guard var e = peers[fp], e.source == .paired, e.name != n else { return nil }
        e.name = n
        peers[fp] = e
        save()
        return e
    }

    @discardableResult
    public func remove(_ fp: String) -> TrustEntry? {
        lock.lock()
        let e = peers.removeValue(forKey: fp)
        lock.unlock()
        if e != nil { changed(true) }
        return e
    }

    /// Makes the roster peers exactly `entries` (from hub `hubID`). Paired peers stay and learn
    /// fresher addresses from it; the owner's switches, pause and nicknames are kept.
    @discardableResult
    public func syncRoster(_ entries: [TrustEntry], hubID: String) -> (added: Int, removed: Int) {
        lock.lock()
        var new: [String: TrustEntry] = [:]
        for e in entries where e.fp != ownFingerprint { new[e.fp] = e }
        let before = Set(peers.keys)
        var removed = 0, added = 0
        for (fp, e) in peers {
            if e.source == .roster && new[fp] == nil {
                peers[fp] = nil
                removed += 1
            } else if e.source == .paired && new[fp] == nil && e.hub == hubID {
                peers[fp]?.hub = ""
            }
        }
        for (fp, e) in new {
            if var old = peers[fp] {
                if old.source == .paired {
                    old.lan = TrustEntry.cleanAddresses(e.lan + old.lan)
                    old.port = e.port ?? old.port
                    old.tailnetIP = e.tailnetIP ?? old.tailnetIP
                    old.os = e.os.isEmpty ? old.os : e.os
                    old.caps = e.caps.isEmpty ? old.caps : e.caps
                    old.hub = e.hub
                    peers[fp] = old
                } else {
                    var n = e
                    n.added = old.added
                    n.lan = TrustEntry.cleanAddresses(e.lan + old.lan)
                    n.relation = old.relation
                    n.allow = old.allow
                    n.paused = old.paused
                    n.nickname = old.nickname
                    peers[fp] = n
                }
            } else {
                peers[fp] = e
                added += 1
            }
        }
        let certs = Set(peers.keys) != before
        lock.unlock()
        changed(certs)
        return (added, removed)
    }

    /// Records what an authenticated peer said about itself or where it answered.
    func learn(_ fp: String, address: String? = nil, port: Int? = nil, name: Any? = nil, peerID: Any? = nil,
               os: Any? = nil, caps: Any? = nil, tailnet: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        guard var e = peers[fp] else { return }
        let before = e
        if let a = address {
            if tailnet {
                e.tailnetIP = TrustEntry.cleanAddresses([a], limit: 1).first ?? e.tailnetIP
            } else {
                e.lan = TrustEntry.cleanAddresses([a] + e.lan)
            }
        }
        if let p = TrustEntry.cleanPort(port) { e.port = p }
        if e.source == .paired {
            if let n = name, !(n is NSNull) { e.name = Names.clean(n, fallback: e.name) }
            if let id = peerID as? String, Patterns.peerID(id) { e.id = id }
        }
        if let o = os as? String, !o.isEmpty { e.os = String(Names.clean(o).prefix(20)) }
        if let c = caps, c is [Any] { e.caps = Names.cleanCaps(c) }
        if e != before {
            peers[fp] = e
            save()
        }
    }
}
