import Foundation
import Network
import DropletKit

/// Finds paired devices on the Wi-Fi by their `_droplet-peer._tcp` announcement (docs/mesh.md §2)
/// and learns each one's current IPv4 address, so a device whose address changed is still
/// reached (the web app can't do this: it needs the QR code scanned again).
///
/// An announcement is only a hint: DTLS pins the device's certificate when we connect, so a
/// false one just fails. To learn the address, Network.framework resolves the service by
/// opening a TCP connection to its mesh port, which is closed as soon as it's ready.
final class PeerFinder {
    /// fp → the address it's at now
    var onFound: ((String, String) -> Void)?

    private var browser: NWBrowser?
    private var resolving: [String: NWConnection] = [:]
    private var lastTried: [String: Date] = [:]
    private let queue = DispatchQueue(label: "droplet.finder")

    func start() {
        guard browser == nil else { return }
        let params = NWParameters()
        params.includePeerToPeer = false
        let b = NWBrowser(for: .bonjourWithTXTRecord(type: "_droplet-peer._tcp", domain: nil), using: params)
        b.browseResultsChangedHandler = { [weak self] results, _ in
            for r in results { self?.consider(r) }
        }
        b.stateUpdateHandler = { state in
            if case .failed = state { b.cancel() }
        }
        b.start(queue: queue)
        browser = b
    }

    func stop() {
        browser?.cancel()
        browser = nil
        queue.async { [weak self] in
            self?.resolving.values.forEach { $0.cancel() }
            self?.resolving.removeAll()
        }
    }

    private func consider(_ r: NWBrowser.Result) {
        guard case .bonjour(let txt) = r.metadata, let a = Announcement.parse(txt.dictionary) else { return }
        resolve(r.endpoint, fp: a.fp)
    }

    /// Looks again now (the app came back or a device stopped answering).
    func refresh() {
        queue.async { [weak self] in
            self?.lastTried.removeAll()
            guard let b = self?.browser else { return }
            for r in b.browseResults { self?.consider(r) }
        }
    }

    private func resolve(_ endpoint: NWEndpoint, fp: String) {
        if resolving[fp] != nil { return }
        if let t = lastTried[fp], Date().timeIntervalSince(t) < 30 { return }
        lastTried[fp] = Date()
        let params = NWParameters.tcp
        if let ip = params.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options { ip.version = .v4 }
        params.prohibitedInterfaceTypes = [.cellular]
        let c = NWConnection(to: endpoint, using: params)
        resolving[fp] = c
        c.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                if case .hostPort(let host, _)? = c.currentPath?.remoteEndpoint, case .ipv4(let v4) = host {
                    let addr = "\(v4)".split(separator: "%").first.map(String.init) ?? "\(v4)"
                    self.onFound?(fp, addr)
                }
                c.cancel()
            case .failed, .cancelled:
                self.resolving[fp] = nil
            case .waiting:
                c.cancel()
            default: break
            }
        }
        c.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 5) { c.cancel() }
    }
}
