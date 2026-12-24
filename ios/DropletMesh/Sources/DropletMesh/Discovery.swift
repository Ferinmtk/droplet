import Foundation
import Network

/// A device announcing itself on this network (`_droplet-peer._tcp`, docs/mesh.md §2). A hint
/// where a peer is, nothing more: trust comes from the fingerprint and pairing.
public struct NearbyPeer: Equatable {
    public let id: String
    public let fp: String
    public let name: String
    public let os: String
    public let caps: [String]
    public let hub: String
    public let v: Int
    /// The Bonjour service, to dial (or pair with) it.
    public let endpoint: NWEndpoint
}

enum TXT {
    static let oses: Set<String> = ["android", "windows", "linux", "macos", "ios"]

    /// The TXT records this device announces: id, fp, name, os, caps, hub, v.
    static func records(peerID: String, fp: String, name: String, caps: [String], hubID: String?) -> [String: String] {
        ["id": peerID, "fp": fp, "name": String(Names.clean(name).prefix(63)), "os": Mesh.osName,
         "caps": Names.cleanCaps(caps).joined(separator: ","), "hub": hubID ?? "", "v": String(Mesh.protocolVersion)]
    }

    /// TXT records back to a peer or nil if it isn't a usable one.
    static func parse(_ txt: [String: String]) -> (id: String, fp: String, name: String, os: String, caps: [String], hub: String, v: Int)? {
        let id = (txt["id"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        guard Patterns.peerID(id), let fp = normalizeFingerprint(txt["fp"]),
              let v = Int((txt["v"] ?? "").trimmingCharacters(in: .whitespaces)) else { return nil }
        let os = (txt["os"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let hub = (txt["hub"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        return (id, fp, Names.clean(txt["name"], fallback: id), oses.contains(os) ? os : "", Names.cleanCaps(txt["caps"] ?? ""),
                Patterns.peerID(hub) ? hub : "", v)
    }
}

/// Browses for `_droplet-peer._tcp` with NWBrowser.
final class PeerBrowser {
    private var browser: NWBrowser?
    private let lock = NSLock()
    private var found: [String: NearbyPeer] = [:]     // by fingerprint
    let ownFP: String
    var onChange: (([NearbyPeer]) -> Void)?

    init(ownFP: String) { self.ownFP = ownFP }

    func start() {
        let params = NWParameters.tcp
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: Mesh.serviceType, domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in self?.update(results) }
        b.start(queue: DispatchQueue(label: "dev.droplet.mesh.browse"))
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
        lock.lock(); found = [:]; lock.unlock()
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var out: [String: NearbyPeer] = [:]
        for r in results {
            guard case .bonjour(let record) = r.metadata else { continue }
            guard let p = TXT.parse(record.dictionary), p.fp != ownFP else { continue }
            out[p.fp] = NearbyPeer(id: p.id, fp: p.fp, name: p.name, os: p.os, caps: p.caps, hub: p.hub, v: p.v, endpoint: r.endpoint)
        }
        lock.lock(); found = out; lock.unlock()
        onChange?(Array(out.values))
    }

    var peers: [NearbyPeer] { lock.lock(); defer { lock.unlock() }; return Array(found.values) }

    func byFP(_ fp: String) -> NearbyPeer? { lock.lock(); defer { lock.unlock() }; return found[fp] }
}
