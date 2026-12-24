import Foundation
import Network

/// How a node is set up.
public struct MeshConfig {
    /// Where the trust list, outbox, chat and partial downloads are kept (Application Support).
    public var directory: URL
    /// Where received files go (Documents/Droplet, say).
    public var downloads: URL
    public var deviceName: String
    /// Names this device's Keychain items.
    public var keychainLabel = "dev.droplet.mesh"
    /// nil: 1739 or the next free port up to 1749. 0: any free port (tests).
    public var port: UInt16? = nil
    /// What this device offers (docs/remote.md names), announced in hello and mDNS.
    public var caps: [String] = []
    /// Announce `_droplet-peer._tcp` on the LAN.
    public var announce = true
    /// Look for other peers on the LAN.
    public var browse = true
    /// The outbox looks for routes this often (and at once when a peer appears or links in).
    public var retryEvery: TimeInterval = 15
    /// Lets other devices start pairing with this one. Uses a Security function that has no
    /// public header (see README): off, this device can still start pairing itself.
    public var acceptIncomingPairing = true
    /// The hub's device id for this device, when it has joined one (its peer id then).
    public var hubDeviceID: String? = nil
    /// The id of the hub it belongs to (the TXT `hub`).
    public var hubID: String? = nil
    /// Serve files no faster than this (bytes a second), 0 for no limit. For tests.
    public var maxRate: Int64 = 0

    public init(directory: URL, downloads: URL, deviceName: String) {
        self.directory = directory
        self.downloads = downloads
        self.deviceName = deviceName
    }
}

/// What happens on the mesh, for the app to show. Delivered on `MeshNode.eventQueue`.
public enum MeshEvent {
    case started(port: UInt16)
    case stopped
    case pairingRequest(IncomingPairRequest)
    case pairingFinished(request: String, state: PairState, fp: String?)
    case message(ChatMessage, from: TrustEntry)
    /// A web link. `open` is true when it came from your own device (open it); otherwise show an Open button.
    case link(ChatMessage, from: TrustEntry, open: Bool)
    case fileReceived(URL, from: TrustEntry)
    case ring(from: TrustEntry)
    case ringStop(from: TrustEntry)
    case clipboard(String, from: TrustEntry)
    /// `input`, `media`, `cmd`, `rpc`, `state` or `notify`: for the app's bridges. Answer an rpc with `reply(to:_:)`.
    case remote(JSON, from: TrustEntry)
    case linked(TrustEntry)
    case unlinked(fp: String)
    case trustChanged
    case transfer(Transfer)
    case job(OutboxJob)
    case refused(fp: String, text: String)
    case nearby([NearbyPeer])
    case log(String)
}

/// The result of sending a link.
public enum LinkResult {
    case link(route: String)
    /// Sent as a chat message instead (no link open, an older peer or paused): the job.
    case message(OutboxJob)
}

/// The mesh peer: the listener, links to other devices, what arrives over them and how messages
/// leave (docs/mesh.md §5 and §9). Thread-safe; long calls are async.
///
/// On iOS, `start()` when the app comes to the foreground and `stop()` when it goes to the
/// background: the outbox, trust list and partial downloads are kept on disk and everything
/// carries on at the next start.
public final class MeshNode: @unchecked Sendable {
    public let config: MeshConfig
    public let identity: MeshIdentity
    public let trust: TrustList
    public let outbox: Outbox
    public let chat: ChatLog
    let completed: Completed
    let incomingPairs: IncomingPairs
    let transfers = Transfers()

    public var onEvent: ((MeshEvent) -> Void)?
    public var eventQueue = DispatchQueue.main

    static let lanTimeout: TimeInterval = 1.5
    static let tailnetTimeout: TimeInterval = 4
    static let ackTimeout: TimeInterval = 10
    static let stall: TimeInterval = 60
    static let idleClose: TimeInterval = 300
    static let pairGrace: TimeInterval = 120
    static let pairRetry: TimeInterval = 2
    static let openLinks = 5

    private let lock = NSRecursiveLock()
    private var listener: NWListener?
    private var browserObj: PeerBrowser?
    public private(set) var port: UInt16 = 0
    private var running = false
    private var links: [String: [MeshLink]] = [:]
    private var acks: [String: AckWaiter] = [:]
    private var offers: [String: Offer] = [:]
    private var downloading: Set<String> = []          // "fp/id"
    private var dlCancel: [String: String] = [:]       // "fp/id" → "here" | "sender"
    private var cancelledIn: Set<String> = []          // offers cancelled here
    private var cancelJobs: Set<String> = []
    private var workers: Set<String> = []
    private var accepted: [String: Date] = [:]
    private var opened: [String: [Date]] = [:]
    private var refusedAt: [String: Date] = [:]
    private var outgoing: [String: OutgoingPair] = [:]
    private var remotePerm: [String: RemotePerm] = [:]
    public private(set) var refusals: [String: (why: String, text: String, at: Date)] = [:]
    private var pausedAll = false
    private var name: String
    private let kick = Signal()
    private var tasks: [Task<Void, Never>] = []

    public init(config: MeshConfig) throws {
        self.config = config
        identity = try MeshIdentity.loadOrCreate(label: config.keychainLabel)
        trust = TrustList(url: config.directory.appendingPathComponent("trust.json"), ownFingerprint: identity.fingerprint)
        outbox = Outbox(url: config.directory.appendingPathComponent("outbox.json"))
        chat = ChatLog(url: config.directory.appendingPathComponent("chat.jsonl"))
        completed = Completed(url: config.directory.appendingPathComponent("received.json"))
        incomingPairs = IncomingPairs(ownFP: identity.fingerprint)
        name = (try? Names.check(config.deviceName)) ?? "iPhone"
        pausedAll = UserDefaults.standard.bool(forKey: "\(config.keychainLabel).pausedAll")
        incomingPairs.onReady = { [weak self] r in
            self?.log("\(r.name) (\(r.id)) wants to pair, code \(r.code)")
            self?.emit(.pairingRequest(r))
        }
        trust.onChange = { [weak self] in self?.trustChanged() }
        transfers.onChange = { [weak self] t in self?.emit(.transfer(t)) }
    }

    // MARK: who we are

    public var peerID: String { identity.peerID(hubDeviceID: config.hubDeviceID) }
    public var fingerprint: String { identity.fingerprint }
    public var deviceName: String { lock.lock(); defer { lock.unlock() }; return name }
    public var pausedEverything: Bool { lock.lock(); defer { lock.unlock() }; return pausedAll }
    var incomingDir: URL { config.directory.appendingPathComponent("incoming") }

    func emit(_ e: MeshEvent) {
        guard let cb = onEvent else { return }
        eventQueue.async { cb(e) }
    }

    func log(_ s: String) { emit(.log(s)) }

    static let capNeeds = ["input": "control", "media": "control", "lock": "control", "screenshot": "control",
                           "clipboard": "clipboard", "notify": "notify"]

    /// The caps a peer is told about: only what it may use here.
    func capsFor(_ fp: String) -> [String] {
        guard let e = trust.get(fp), !e.paused, !pausedEverything else { return [] }
        return config.caps.filter { c in Self.capNeeds[c].map { Perms.allowed(e.perms, $0) } ?? true }
    }

    func permFor(_ fp: String) -> JSON { Perms.remoteView(trust.get(fp)?.perms, pausedAll: pausedEverything) }

    func hello(_ t: String, fp: String) -> JSON {
        ["t": t, "id": peerID, "name": deviceName, "caps": capsFor(fp), "os": Mesh.osName, "v": Mesh.protocolVersion,
         "port": Int(port), "features": Mesh.features, "perm": permFor(fp)]
    }

    // MARK: lifecycle

    /// Opens the mesh port, announces and browses and starts delivering the outbox.
    public func start() async throws {
        lock.lock()
        if running { lock.unlock(); return }
        running = true
        lock.unlock()
        do {
            try await listen()
        } catch {
            lock.lock(); running = false; lock.unlock()
            throw error
        }
        if config.browse {
            let b = PeerBrowser(ownFP: fingerprint)
            b.onChange = { [weak self] peers in
                guard let self = self else { return }
                self.emit(.nearby(peers))
                if peers.contains(where: { self.trust.get($0.fp) != nil && !self.outbox.forPeer($0.fp).isEmpty }) { self.kick.fire() }
            }
            b.start()
            lock.lock(); browserObj = b; lock.unlock()
        }
        let deliver = Task.detached { [weak self] in
            guard let self = self else { return }
            await self.deliverLoop()
        }
        let house = Task.detached { [weak self] in
            guard let self = self else { return }
            await self.housekeeping()
        }
        lock.lock(); tasks = [deliver, house]; lock.unlock()
        log("listening on port \(port) as \(peerID) (fingerprint \(fingerprint))")
        emit(.started(port: port))
        kick.fire()
    }

    /// Closes everything. What's queued stays in the outbox for the next start.
    public func stop() {
        lock.lock()
        guard running else { lock.unlock(); return }
        running = false
        let l = listener, b = browserObj, ts = tasks
        listener = nil
        browserObj = nil
        tasks = []
        let all = links.values.flatMap { $0 }
        let offs = Array(offers.values)
        lock.unlock()
        l?.cancel()
        b?.stop()
        ts.forEach { $0.cancel() }
        kick.fire()
        for link in all { link.close(1001, "going away") }
        for o in offs { o.finish(ok: false, error: "stopping") }
        emit(.stopped)
    }

    public var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func listen() async throws {
        let ports: [UInt16] = config.port.map { [$0] } ?? Array(Mesh.portRange)
        var last: Error = MeshError("no free mesh port")
        for p in ports {
            let tls = MeshTLS.serverOptions(identity, optionalClientAuth: config.acceptIncomingPairing) { [weak self] fp in
                self?.trust.isTrusted(fp) ?? false
            }
            let params = MeshTLS.parameters(tls)
            do {
                let nwPort: NWEndpoint.Port = p == 0 ? .any : NWEndpoint.Port(rawValue: p)!
                let l = try NWListener(using: params, on: nwPort)
                if config.announce {
                    let txt = TXT.records(peerID: peerID, fp: fingerprint, name: deviceName, caps: config.caps, hubID: config.hubID)
                    l.service = NWListener.Service(name: "\(deviceName)-\(peerID.prefix(6))", type: Mesh.serviceType, domain: nil,
                                                   txtRecord: NWTXTRecord(txt).data)
                }
                l.newConnectionHandler = { [weak self] nw in
                    guard let self = self else { nw.cancel(); return }
                    let conn = MeshConnection(nw)
                    Task.detached { await self.serve(conn) }
                }
                let once = Once()
                try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                    l.stateUpdateHandler = { state in
                        switch state {
                        case .ready: once.run { k.resume() }
                        case .failed(let e), .waiting(let e): once.run { k.resume(throwing: e) }
                        case .cancelled: once.run { k.resume(throwing: MeshError("cancelled")) }
                        default: break
                        }
                    }
                    l.start(queue: DispatchQueue(label: "dev.droplet.mesh.listener"))
                }
                lock.lock()
                listener = l
                port = l.port?.rawValue ?? p
                lock.unlock()
                return
            } catch {
                last = error
            }
        }
        throw last
    }

    /// Announces the current name again.
    func refreshAnnouncement() {
        guard config.announce else { return }
        lock.lock(); let l = listener; lock.unlock()
        let txt = TXT.records(peerID: peerID, fp: fingerprint, name: deviceName, caps: config.caps, hubID: config.hubID)
        l?.service = NWListener.Service(name: "\(deviceName)-\(peerID.prefix(6))", type: Mesh.serviceType, domain: nil,
                                        txtRecord: NWTXTRecord(txt).data)
    }

    private func housekeeping() async {
        while isRunning && !Task.isCancelled {
            await meshSleep(30)
            lock.lock()
            let all = links.values.flatMap { $0 }
            lock.unlock()
            for link in all where link.outbound && !link.keep && Date().timeIntervalSince(link.lastUsed) > Self.idleClose {
                link.close(1000, "idle")
            }
        }
    }

    // MARK: the mesh port (server)

    private func respond(_ conn: MeshConnection, _ status: Int, _ body: JSON, close: Bool) async {
        try? await conn.write(HTTPHead.jsonResponse(status, body, close: close))
    }

    private func serve(_ conn: MeshConnection) async {
        do {
            try await conn.start(timeout: 10)
        } catch {
            conn.close()
            return
        }
        let address = conn.remoteHost ?? ""
        let fp = conn.peerFingerprint
        let entry = fp.flatMap { trust.get($0) }
        if fp != nil && entry == nil {
            await respond(conn, 403, ["error": "not trusted"], close: true)
            conn.close()
            return
        }
        var handedOver = false
        defer { if !handedOver { conn.close() } }
        do {
            for _ in 0..<8 {
                guard let raw = try await conn.readHead() else { return }
                guard let head = HTTPHead.parseRequest(raw) else {
                    await respond(conn, 400, ["error": "bad request"], close: true)
                    return
                }
                let path = head.path
                if path == "/mesh/pair" || path.hasPrefix("/mesh/pair/") {
                    var body: JSON?
                    if head.method == "POST" {
                        let n = Int(head["content-length"] ?? "0") ?? -1
                        if n < 0 || n > Mesh.maxBody || head["transfer-encoding"] != nil {
                            await respond(conn, 413, ["error": "body too large"], close: true)
                            return
                        }
                        let data = try await conn.readExactly(n)
                        let parsed: JSON? = n == 0 ? [:] : JSONCoding.decode(data)
                        guard let obj = parsed else {
                            await respond(conn, 400, ["error": "bad JSON"], close: true)
                            return
                        }
                        body = obj
                    } else if head.method != "GET" {
                        await respond(conn, 405, ["error": "method not allowed"], close: true)
                        return
                    }
                    let (status, out) = pairEndpoint(head.method, path, body, address: address)
                    let close = head["connection"]?.lowercased() == "close"
                    await respond(conn, status, out, close: close)
                    if close { return }
                    continue
                }
                guard let entry = entry else {
                    await respond(conn, 403, ["error": "pair with this device first"], close: true)
                    return
                }
                if path == "/mesh" && head.method == "GET" && head["upgrade"]?.lowercased().contains("websocket") == true {
                    let leftover = try await MeshLink.serverHandshake(conn, head)
                    handedOver = true
                    acceptLink(conn, entry: entry, address: address, leftover: leftover)
                    return
                }
                if path.hasPrefix("/mesh/files/") && (head.method == "GET" || head.method == "HEAD") {
                    await serveFile(conn, id: String(path.dropFirst("/mesh/files/".count)), fp: entry.fp, head: head)
                    return
                }
                await respond(conn, 404, ["error": "not found"], close: true)
                return
            }
        } catch {
            return
        }
    }

    private func serveFile(_ conn: MeshConnection, id: String, fp: String, head: HTTPHead) async {
        func plain(_ status: Int) async {
            try? await conn.write(HTTPHead.response(status, headers: [("Content-Length", "0"), ("Connection", "close")]))
        }
        if let no = Perms.check(trust.get(fp)?.perms, ["t": "offer"], pausedAll: pausedEverything, .outgoing), no.why == .paused || no.why == .denied {
            await plain(403)   // paused (or switched off) since it was offered
            return
        }
        lock.lock()
        let o = Patterns.offerID(id) ? offers[id] : nil
        lock.unlock()
        guard let offer = o, offer.fp == fp, !offer.isCancelled else {
            await plain(404)   // the same answer whether it doesn't exist or isn't for you
            return
        }
        do { try await offer.serve(conn, head: head) } catch {}
    }

    private func pairEndpoint(_ method: String, _ path: String, _ body: JSON?, address: String) -> (Int, JSON) {
        if path == "/mesh/pair" {
            return method == "POST" ? incomingPairs.open(body, myID: peerID, myName: deviceName) : (405, ["error": "POST"])
        }
        if path == "/mesh/pair/hello" {
            guard method == "POST" else { return (405, ["error": "POST"]) }
            return (200, ["v": Mesh.protocolVersion, "id": peerID, "name": deviceName, "os": Mesh.osName, "fp": fingerprint,
                          "port": Int(port)])
        }
        let parts = path.split(separator: "/").map(String.init)   // mesh, pair, <rid>, [confirm|cancel]
        guard parts.count >= 3, parts.count <= 4, Patterns.requestID(parts[2]) else { return (404, ["error": "not found"]) }
        let rid = parts[2]
        let action = parts.count == 4 ? parts[3] : nil
        switch (action, method) {
        case (nil, "GET"): return incomingPairs.status(rid)
        case ("confirm"?, "POST"): return incomingPairs.confirm(rid, body)
        case ("cancel"?, "POST"): return incomingPairs.cancel(rid)
        case (nil, _), ("confirm"?, _), ("cancel"?, _): return (405, ["error": "method not allowed"])
        default: return (404, ["error": "not found"])
        }
    }

    // MARK: links

    private func addLink(_ link: MeshLink) {
        link.onMessage = { [weak self] l, msg in self?.onMessage(l, msg) }
        link.onClose = { [weak self] l in self?.linkClosed(l) }
        lock.lock()
        links[link.fp, default: []].append(link)
        lock.unlock()
    }

    private func linkClosed(_ link: MeshLink) {
        lock.lock()
        links[link.fp]?.removeAll { $0 === link }
        let none = links[link.fp]?.isEmpty ?? true
        if none { links[link.fp] = nil }
        lock.unlock()
        if link.ready.isFired && none { emit(.unlinked(fp: link.fp)) }
    }

    private func acceptLink(_ conn: MeshConnection, entry: TrustEntry, address: String, leftover: Data) {
        let link = MeshLink(conn: conn, fp: entry.fp, address: address, outbound: false, pending: leftover)
        link.kind = isTailnet(address) ? "tailnet" : "lan"
        addLink(link)
        link.start()
        Task.detached {
            if !(await link.ready.wait(timeout: MeshLink.helloTimeout)) { link.close(1008, "expected hello") }
        }
    }

    /// The open link with a peer, the newest if there are several.
    func openLink(_ fp: String) -> MeshLink? {
        lock.lock(); defer { lock.unlock() }
        return links[fp]?.filter { $0.isReady }.max { $0.opened < $1.opened }
    }

    /// Whether a link with the peer is open now.
    public func isLinked(_ fp: String) -> Bool { openLink(fp) != nil }

    private func dial(_ entry: TrustEntry, host: String?, endpoint: NWEndpoint?, port: UInt16, kind: String) async -> MeshLink? {
        let timeout = kind == "tailnet" ? Self.tailnetTimeout : Self.lanTimeout
        let conn: MeshConnection
        do {
            let tls = MeshTLS.clientOptions(identity, expect: entry.fp)
            if let ep = endpoint {
                conn = try await MeshConnection.dial(endpoint: ep, tls: tls, timeout: timeout * 3)
            } else {
                conn = try await MeshConnection.dial(host: host!, port: port, tls: tls, timeout: timeout * 3)
            }
        } catch {
            return nil
        }
        let address = conn.remoteHost ?? host ?? ""
        let leftover: Data
        do {
            leftover = try await MeshLink.clientHandshake(conn, host: address, port: port)
        } catch {
            if !justAccepted(entry.fp) { log("couldn't open a link to \(entry.name) at \(address): \(error.localizedDescription)") }
            conn.close()
            return nil
        }
        let link = MeshLink(conn: conn, fp: entry.fp, address: address, outbound: true, pending: leftover)
        link.kind = kind
        link.port = port
        addLink(link)
        link.start()
        link.send(hello("hello", fp: entry.fp))
        guard await link.ready.wait(timeout: MeshLink.helloTimeout), !link.isClosed else {
            link.close(1008, "no welcome")
            return nil
        }
        if endpoint == nil || !address.isEmpty {
            trust.learn(entry.fp, address: address.isEmpty ? nil : address, port: Int(port), tailnet: kind == "tailnet")
        }
        lock.lock(); accepted[entry.fp] = nil; lock.unlock()
        return link
    }

    private struct Candidate {
        let host: String?
        let endpoint: NWEndpoint?
        let port: UInt16
        let kind: String
    }

    private func candidates(_ entry: TrustEntry) -> [Candidate] {
        var out: [Candidate] = []
        let port = entry.port ?? Mesh.defaultPort
        lock.lock(); let b = browserObj; lock.unlock()
        if let seen = b?.byFP(entry.fp) { out.append(Candidate(host: nil, endpoint: seen.endpoint, port: port, kind: "lan")) }
        for a in entry.lan { out.append(Candidate(host: a, endpoint: nil, port: port, kind: isTailnet(a) ? "tailnet" : "lan")) }
        if let t = entry.tailnetIP { out.append(Candidate(host: t, endpoint: nil, port: port, kind: "tailnet")) }
        var seen = Set<String>()
        return out.sorted { ($0.kind == "tailnet" ? 1 : 0) < ($1.kind == "tailnet" ? 1 : 0) }.filter {
            let key = "\($0.host ?? "svc"):\($0.port)"
            return seen.insert(key).inserted
        }
    }

    /// An open link with the peer (routes 1 and 2), dialling one if need be.
    func direct(_ fp: String, dial: Bool = true) async -> MeshLink? {
        if let l = openLink(fp) { return l }
        guard dial, isRunning, let entry = trust.get(fp) else { return nil }
        for c in candidates(entry) {
            if let l = openLink(fp) { return l }
            if let link = await self.dial(entry, host: c.host, endpoint: c.endpoint, port: c.port, kind: c.kind) {
                log("link open with \(entry.name) over \(c.kind) (\(link.address):\(c.port))")
                return link
            }
        }
        return nil
    }

    // MARK: what arrives

    private func onMessage(_ link: MeshLink, _ msg: JSON) {
        guard let entry = trust.get(link.fp) else {
            link.close(1008, "not trusted")
            return
        }
        let t = msg["t"] as? String ?? ""
        if !link.ready.isFired {
            if (t == "hello" && !link.outbound) || (t == "welcome" && link.outbound) {
                link.hello = msg
                trust.learn(link.fp, address: link.outbound ? nil : link.address, port: JSONCoding.int(msg["port"]),
                            name: msg["name"], peerID: msg["id"], os: msg["os"], caps: msg["caps"] as? [Any],
                            tailnet: link.kind == "tailnet")
                setRemotePerm(link.fp, msg["perm"])
                if t == "hello" {
                    link.send(hello("welcome", fp: link.fp))
                    log("\(entry.name) connected from \(link.address)")
                }
                link.ready.fire()
                emit(.linked(trust.get(link.fp) ?? entry))
                kick.fire()
            }
            return
        }
        if t == "perm" {
            setRemotePerm(link.fp, msg)
            if msg["caps"] is [Any] { trust.learn(link.fp, caps: msg["caps"]) }
            kick.fire()
            return
        }
        if t == "refused" {
            gotRefused(link, entry, msg)
            return
        }
        if let no = Perms.check(entry.perms, msg, pausedAll: pausedEverything, .incoming) {
            refuse(link, entry, msg, no)
            return
        }
        switch t {
        case "ping":
            link.send(["t": "pong"])
        case "text":
            recvText(link, entry, msg)
        case "link":
            recvLink(link, entry, msg)
        case "cancel":
            gotCancel(link, entry, msg)
        case "rename":
            if let e = trust.rename(link.fp, msg["name"]) {
                var h = link.hello
                h["name"] = e.name
                link.hello = h
                log("\(entry.name) is called \(e.name) now")
                emit(.trustChanged)
            }
        case "ack", "nack":
            if let id = msg["id"] as? String {
                let err = String((msg["error"] as? String ?? "").prefix(200))
                lock.lock()
                let w = acks[id]
                let o = offers[id]
                lock.unlock()
                if let w = w, w.fp == link.fp { w.resolve(ok: t == "ack", error: err) }
                if let o = o, o.fp == link.fp { o.finish(ok: t == "ack", error: err) }
            }
        case "offer":
            recvOffer(link, entry, msg)
        case "ring":
            emit(.ring(from: entry))
        case "ring-stop":
            emit(.ringStop(from: entry))
        case "clip":
            if let text = msg["text"] as? String { emit(.clipboard(text, from: entry)) }
        case "unpair":
            if entry.source == .paired {
                log("\(entry.name) unpaired from this device")
                trust.remove(link.fp)
            }
        case "input", "media", "cmd", "rpc", "state", "notify", "notify-removed":
            var out = msg
            out["to"] = nil
            out["from"] = ["id": entry.id, "name": entry.name]   // the authenticated peer, whatever the message says
            emit(.remote(out, from: entry))
        default:
            break   // pong, welcome, rpc-result, error and anything newer: nothing to do
        }
    }

    private func setRemotePerm(_ fp: String, _ v: Any?) {
        lock.lock(); defer { lock.unlock() }
        if let got = Perms.parseRemote(v) {
            remotePerm[fp] = got
            if !got.paused, refusals[fp]?.why == "paused" { refusals[fp] = nil }
        } else {
            remotePerm[fp] = nil
        }
    }

    /// What a linked peer said about how it treats this device (a hint), while a link is open.
    public func remotePermission(_ fp: String) -> RemotePerm? {
        guard openLink(fp) != nil else { return nil }
        lock.lock(); defer { lock.unlock() }
        return remotePerm[fp]
    }

    private func refuse(_ link: MeshLink, _ entry: TrustEntry, _ msg: JSON, _ no: Perms.Refusal) {
        let t = msg["t"] as? String ?? ""
        let text = Perms.refusalText(deviceName, no.why, no.cap)
        log("refused \(t) from \(entry.name): \(no.why == .paused ? "paused" : "\(no.cap) is off")")
        if let id = msg["id"] as? String, id.count <= 64, ["text", "offer", "clip", "file", "link"].contains(t) {
            if no.why == .denied {
                link.send(["t": "nack", "id": id, "error": text, "cap": no.cap, "why": "denied"])
            } else {
                link.send(["t": "refused", "re": t, "id": id, "cap": no.cap, "why": "paused", "error": text])
            }
            return
        }
        let key = "\(link.fp)/\(t)"
        lock.lock()
        if let last = refusedAt[key], Date().timeIntervalSince(last) < 5 { lock.unlock(); return }
        refusedAt[key] = Date()
        lock.unlock()
        link.send(["t": "refused", "re": t, "cap": no.cap, "why": no.why.rawValue, "error": text])
    }

    private func gotRefused(_ link: MeshLink, _ entry: TrustEntry, _ msg: JSON) {
        let why = (msg["why"] as? String) == "paused" ? Perms.Why.paused : .denied
        let cap = (msg["cap"] as? String).flatMap { Perms.capabilities.contains($0) ? $0 : nil }
        let text = String((msg["error"] as? String ?? Perms.refusalText(entry.name, why, cap)).prefix(200))
        lock.lock()
        refusals[link.fp] = (why.rawValue, text, Date())
        let id = msg["id"] as? String
        let w = id.flatMap { acks[$0] }
        let o = id.flatMap { offers[$0] }
        lock.unlock()
        log("\(entry.name) refused: \(text)")
        emit(.refused(fp: link.fp, text: text))
        if let w = w, w.fp == link.fp { w.resolve(ok: false, error: "\(why.rawValue): \(text)") }
        if let o = o, o.fp == link.fp { o.finish(ok: false, error: "\(why.rawValue): \(text)") }
    }

    private func recvText(_ link: MeshLink, _ entry: TrustEntry, _ msg: JSON) {
        guard let id = msg["id"] as? String, Patterns.messageID(id) else { return }
        guard let body = msg["body"] as? String, !body.isEmpty, body.utf8.count <= Mesh.maxText else {
            link.send(["t": "nack", "id": id, "error": "empty or too long"])
            return
        }
        let ts = JSONCoding.double(msg["ts"]) ?? now()
        let m = ChatMessage(id: "\(link.fp.prefix(16)):\(id)", dir: .incoming, fp: link.fp, peer: entry.id, name: entry.name,
                            body: body, ts: ts, route: link.kind, kind: "text", opened: nil)
        let new = chat.add(m)
        link.send(["t": "ack", "id": id])
        if new { emit(.message(m, from: entry)) }
    }

    private func recvLink(_ link: MeshLink, _ entry: TrustEntry, _ msg: JSON) {
        guard let id = msg["id"] as? String, Patterns.messageID(id) else { return }
        let url: String
        do { url = try Names.checkURL(msg["url"]) } catch {
            link.send(["t": "nack", "id": id, "error": error.localizedDescription])
            return
        }
        let ts = JSONCoding.double(msg["ts"]) ?? now()
        let open = entry.relation == .own && mayOpen(link.fp)
        let m = ChatMessage(id: "\(link.fp.prefix(16)):\(id)", dir: .incoming, fp: link.fp, peer: entry.id, name: entry.name,
                            body: url, ts: ts, route: link.kind, kind: "link", opened: open ? true : nil)
        let new = chat.add(m)
        link.send(["t": "ack", "id": id])
        if new { emit(.link(m, from: entry, open: open)) }
    }

    private func mayOpen(_ fp: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let recent = (opened[fp] ?? []).filter { Date().timeIntervalSince($0) < 60 }
        if recent.count >= Self.openLinks { opened[fp] = recent; return false }
        opened[fp] = recent + [Date()]
        return true
    }

    private func recvOffer(_ link: MeshLink, _ entry: TrustEntry, _ msg: JSON) {
        let parsed: (String, String, Int64, String)
        do {
            parsed = try MeshFiles.checkOffer(msg)
        } catch {
            link.send(["t": "nack", "id": msg["id"] as? String ?? "", "error": error.localizedDescription])
            return
        }
        let (id, name, size, _) = parsed
        if completed.has(link.fp, id) != nil {
            link.send(["t": "ack", "id": id])   // already here: the last ack must have been lost
            return
        }
        let key = "\(link.fp)/\(id)"
        lock.lock()
        if cancelledIn.contains(key) {
            lock.unlock()
            link.send(["t": "nack", "id": id, "error": "\(deviceName) cancelled it", "why": "cancelled"])
            return
        }
        if downloading.contains(key) { lock.unlock(); return }
        downloading.insert(key)
        lock.unlock()
        let helloPort = JSONCoding.int(link.hello["port"]).flatMap { TrustEntry.cleanPort($0) }
        var hosts: [(String, UInt16)] = [(link.address, link.outbound ? (link.port ?? Mesh.defaultPort) : (helloPort ?? Mesh.defaultPort))]
        for c in candidates(entry) {
            if let h = c.host, !hosts.contains(where: { $0.0 == h && $0.1 == c.port }) { hosts.append((h, c.port)) }
        }
        Task.detached { [weak self] in await self?.download(entry, id: id, name: name, size: size, hosts: hosts) }
    }

    private func download(_ entry: TrustEntry, id: String, name: String, size: Int64, hosts: [(String, UInt16)]) async {
        let fp = entry.fp
        let key = "\(fp)/\(id)"
        transfers.start(id, dir: .incoming, fp: fp, peer: entry.name, name: name, size: size)
        var dl = Download(identity: identity, fp: fp, hosts: hosts, id: id, name: name, size: size, incoming: incomingDir,
                          downloads: config.downloads)
        dl.onProgress = { [weak self] got in self?.transfers.progress(id, got) }
        dl.cancelled = { [weak self] in
            guard let self = self else { return true }
            self.lock.lock(); defer { self.lock.unlock() }
            return self.dlCancel[key] != nil || !self.running
        }
        dl.log = { [weak self] s in self?.log(s) }
        log("receiving \(name) (\(size) bytes) from \(entry.name)")
        var reply: JSON?
        do {
            let url = try await dl.run()
            completed.add(fp, id, path: url.path)
            transfers.finish(id, .done)
            log("saved \(url.lastPathComponent) from \(entry.name)")
            emit(.fileReceived(url, from: entry))
            reply = ["t": "ack", "id": id]
        } catch let e as DownloadError where e.cancelled {
            lock.lock()
            let here = dlCancel[key] == "here"
            let stopping = dlCancel[key] == nil
            if here { cancelledIn.insert(key) }
            lock.unlock()
            if stopping {
                // the node stopped: keep the partial file, it resumes when the sender offers it again
                transfers.finish(id, .waiting, error: "stopped")
            } else {
                transfers.finish(id, .cancelled, error: here ? "cancelled here" : "\(entry.label) cancelled it")
                reply = here ? ["t": "cancel", "id": id] : nil
            }
        } catch let e as DownloadError {
            transfers.finish(id, e.permanent ? .failed : .waiting, error: e.message)
            log("receiving \(name) from \(entry.name) failed: \(e.message)")
            reply = e.permanent ? ["t": "nack", "id": id, "error": e.message] : nil
        } catch {
            transfers.finish(id, .failed, error: error.localizedDescription)
        }
        lock.lock()
        downloading.remove(key)
        dlCancel[key] = nil
        lock.unlock()
        if let r = reply {
            let link = await direct(fp)
            if link?.send(r) != true { log("couldn't tell \(entry.name) about \(name); it will offer it again") }
        }
    }

    private func gotCancel(_ link: MeshLink, _ entry: TrustEntry, _ msg: JSON) {
        guard let id = msg["id"] as? String, id.count <= 64 else { return }
        let key = "\(link.fp)/\(id)"
        lock.lock()
        if downloading.contains(key) {
            if dlCancel[key] == nil { dlCancel[key] = "sender" }
            lock.unlock()
            return
        }
        lock.unlock()
        if let job = outbox.get(id), job.fp == link.fp, !job.isFinished {
            cancelOut(job, why: "\(entry.label) cancelled it", tell: false)
        }
    }

    /// Stops a transfer or a send still waiting in the outbox, by its id (or its first 6+
    /// characters). The other device is told.
    @discardableResult
    public func cancel(_ tid: String) throws -> String {
        let t = tid.trimmingCharacters(in: .whitespaces).lowercased()
        guard !t.isEmpty else { throw MeshError("say which transfer") }
        func match(_ i: String) -> Bool { i == t || (t.count >= 6 && i.hasPrefix(t)) }
        lock.lock()
        let dls = downloading.filter { match(String($0.split(separator: "/").last ?? "")) }
        lock.unlock()
        let jobs = outbox.queued().filter { match($0.id) }
        if dls.count + jobs.count > 1 { throw MeshError("\(tid) matches more than one transfer: give more of its id") }
        if let key = dls.first {
            lock.lock(); dlCancel[key] = "here"; lock.unlock()
            return String(key.split(separator: "/").last ?? "")
        }
        if let job = jobs.first {
            cancelOut(job, why: "cancelled here", tell: true)
            return job.id
        }
        throw MeshError("no transfer with that id is going on (it may have finished already)")
    }

    private func cancelOut(_ job: OutboxJob, why: String, tell: Bool) {
        lock.lock()
        cancelJobs.insert(job.id)
        let offer = offers[job.id]
        lock.unlock()
        offer?.cancel("cancelled: \(why)")
        let link = openLink(job.fp)
        if tell, let l = link, offer != nil || job.attempts > 0 { l.send(["t": "cancel", "id": job.id]) }
        if offer == nil { finishJob(job, .cancelled, error: why) }
        log("\(job.name ?? "a message") to \(job.peer) cancelled (\(why))")
    }

    // MARK: sending: live messages (direct only)

    /// Raises unless `msg` may go to the peer: by this device's settings, then by what the peer
    /// said it would take.
    func maySend(_ fp: String, _ msg: JSON, _ entry: TrustEntry? = nil) throws {
        let e = entry ?? trust.get(fp)
        let name = e?.name ?? "that device"
        if let no = Perms.check(e?.perms, msg, pausedAll: pausedEverything, .outgoing) {
            throw Refused(text: Perms.localText(name, no.why, no.cap, pausedAll: pausedEverything), why: no.why, cap: no.cap, local: true)
        }
        let t = msg["t"] as? String ?? ""
        if let why = Perms.remoteRefuses(remotePermission(fp), Perms.capability(msg)), !Perms.always.contains(t) {
            let cap = Perms.capability(msg)
            throw Refused(text: Perms.refusalText(name, why, cap), why: why, cap: cap, local: false)
        }
    }

    private func entry(_ fp: String) throws -> TrustEntry {
        guard let e = trust.get(fp) else { throw MeshError("that peer isn't trusted") }
        return e
    }

    private func unreachable(_ e: TrustEntry) -> MeshError { MeshError("\(e.name) isn't reachable right now") }

    /// `input`, `media` or `cmd`, directly. Returns the route.
    @discardableResult
    public func sendLive(_ fp: String, _ msg: JSON) async throws -> String {
        let e = try entry(fp)
        try maySend(fp, msg, e)
        if let l = await direct(fp), l.send(msg) { return l.kind }
        throw unreachable(e)
    }

    /// Rings the peer (or stops the ring).
    @discardableResult
    public func ring(_ fp: String, stop: Bool = false) async throws -> String {
        let e = try entry(fp)
        try maySend(fp, ["t": "ring"], e)
        if let l = await direct(fp), l.send(["t": stop ? "ring-stop" : "ring"]) { return l.kind }
        throw unreachable(e)
    }

    /// Sends clipboard text, 1 byte to 256 KB.
    @discardableResult
    public func clip(_ fp: String, _ text: String) async throws -> String {
        let e = try entry(fp)
        guard !text.isEmpty, text.utf8.count <= 256 * 1024 else { throw MeshError("clipboard text must be 1 byte to 256 KB") }
        let msg: JSON = ["t": "clip", "text": text]
        try maySend(fp, msg, e)
        if let l = await direct(fp), l.send(msg) { return l.kind }
        throw unreachable(e)
    }

    /// Answers a message that came in (an `rpc` with an `rpc-result`, say) over the peer's link.
    @discardableResult
    public func reply(to fp: String, _ msg: JSON) async -> Bool {
        guard let l = await direct(fp) else { return false }
        return l.send(msg)
    }

    /// A web link for the peer to open (§9.11).
    public func sendLink(_ fp: String, _ url: String) async throws -> LinkResult {
        let e = try entry(fp)
        let url = try Names.checkURL(url)
        do {
            try maySend(fp, ["t": "link"], e)
        } catch let r as Refused where r.why == .paused {
            return .message(try sendText(fp, url))
        }
        guard let l = await direct(fp), l.features.contains("link") else { return .message(try sendText(fp, url)) }
        let id = MeshCrypto.randomHex(16)
        let ts = now()
        let w = AckWaiter(fp: l.fp)
        lock.lock(); acks[id] = w; lock.unlock()
        defer { lock.lock(); acks[id] = nil; lock.unlock() }
        guard l.send(["t": "link", "id": id, "url": url, "ts": ts]), await w.signal.wait(timeout: Self.ackTimeout) else {
            return .message(try sendText(fp, url))
        }
        if !w.ok {
            let paused = w.error.hasPrefix("paused:")
            let text = w.error.hasPrefix("paused: ") || w.error.hasPrefix("denied: ") ? String(w.error.split(separator: " ", maxSplits: 1)[1]) : w.error
            throw Refused(text: text.isEmpty ? "refused" : text, why: paused ? .paused : .denied, cap: "chat", local: false)
        }
        chat.add(ChatMessage(id: id, dir: .outgoing, fp: fp, peer: e.id, name: e.name, body: url, ts: ts, route: l.kind, kind: "link", opened: nil))
        return .link(route: l.kind)
    }

    // MARK: sending: chat and files (direct, else the outbox)

    private func mayQueue(_ fp: String, _ msg: JSON, _ e: TrustEntry) throws {
        do { try maySend(fp, msg, e) } catch let r as Refused where r.why == .paused {}
    }

    /// Queues a chat message; it goes as soon as there's a route.
    @discardableResult
    public func sendText(_ fp: String, _ body: String) throws -> OutboxJob {
        let e = try entry(fp)
        guard !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, body.utf8.count <= Mesh.maxText else {
            throw MeshError("a message must be 1 byte to 64 KB of text")
        }
        try mayQueue(fp, ["t": "text"], e)
        let job = outbox.addText(fp: fp, peer: e.name, body: body)
        kick.fire()
        emit(.job(job))
        return job
    }

    /// Queues a file. It's sent from where it is (not copied), so keep it there until the job
    /// is done: copy picked or shared files into the app's own storage first. `cleanup` deletes
    /// it once it has been delivered.
    @discardableResult
    public func sendFile(_ fp: String, _ url: URL, name: String? = nil, mime: String? = nil, cleanup: Bool = false) throws -> OutboxJob {
        let e = try entry(fp)
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir), !isDir.boolValue else {
            throw MeshError("\(url.path) isn't a file")
        }
        try mayQueue(fp, ["t": "offer"], e)
        let job = try outbox.addFile(fp: fp, peer: e.name, path: url, name: Names.safeFileName(name ?? url.lastPathComponent),
                                     mime: mime ?? "application/octet-stream", cleanup: cleanup)
        kick.fire()
        emit(.job(job))
        return job
    }

    /// Waits until the job is delivered, fails or has to wait for a route.
    public func awaitJob(_ id: String, timeout: TimeInterval) async -> OutboxJob? {
        let end = Date().addingTimeInterval(timeout)
        while true {
            guard let j = outbox.get(id) else { return nil }
            if j.isFinished || (j.state == .queued && j.attempts > 0 && j.retry != true) || Date() >= end { return j }
            await meshSleep(0.1)
        }
    }

    private func deliverLoop() async {
        while isRunning && !Task.isCancelled {
            _ = await kick.wait(timeout: config.retryEvery)
            kick.reset()
            guard isRunning else { return }
            var fps: [String] = []
            for j in outbox.queued() where !fps.contains(j.fp) { fps.append(j.fp) }
            for fp in fps {
                lock.lock()
                if workers.contains(fp) { lock.unlock(); continue }
                workers.insert(fp)
                lock.unlock()
                Task.detached { [weak self] in await self?.workPeer(fp) }
            }
        }
    }

    /// Delivers one peer's jobs in order, until one has to wait.
    private func workPeer(_ fp: String) async {
        defer { lock.lock(); workers.remove(fp); lock.unlock() }
        while isRunning {
            guard let job = outbox.forPeer(fp).first else { return }
            if await attempt(job) == "wait" {
                let headErr = outbox.get(job.id)?.error
                for j in outbox.forPeer(fp).dropFirst() where j.attempts == 0 && headErr != nil {
                    outbox.update(j.id) { $0.attempts = 1; $0.retry = false; $0.error = headErr }
                }
                return
            }
        }
    }

    private func finishJob(_ job: OutboxJob, _ state: OutboxJob.State, route: String? = nil, error: String? = nil) {
        outbox.update(job.id) { $0.state = state; $0.route = route ?? $0.route; $0.error = error }
        if job.kind == .file {
            if transfers.get(job.id) == nil && state == .cancelled {
                transfers.start(job.id, dir: .outgoing, fp: job.fp, peer: job.peer, name: job.name ?? "", size: job.size ?? 0)
            }
            if transfers.get(job.id) != nil {
                let ts: Transfer.State = state == .done ? .done : state == .failed ? .failed : state == .cancelled ? .cancelled : .waiting
                transfers.finish(job.id, ts, error: error)
            }
        }
        if state == .done || state == .failed || state == .cancelled {
            lock.lock(); cancelJobs.remove(job.id); lock.unlock()
            if job.cleanup == true, let p = job.path { try? FileManager.default.removeItem(atPath: p) }
        }
        if state == .done && job.kind == .text {
            let e = trust.get(job.fp)
            chat.add(ChatMessage(id: job.id, dir: .outgoing, fp: job.fp, peer: e?.id ?? "", name: e?.name ?? job.peer,
                                 body: job.body ?? "", ts: job.created, route: route, kind: "text", opened: nil))
        }
        if let j = outbox.get(job.id) { emit(.job(j)) }
        if state == .done { log("\(job.kind == .text ? "message" : job.name ?? "file") to \(job.peer) delivered (\(route ?? ""))") }
    }

    private func waitJob(_ job: OutboxJob, error: String, retry: Bool) {
        outbox.update(job.id) { $0.state = .queued; $0.error = error; $0.retry = retry }
        if job.kind == .file && transfers.get(job.id) != nil { transfers.finish(job.id, .waiting, error: error) }
        if let j = outbox.get(job.id) { emit(.job(j)) }
    }

    private func fileChanged(_ job: OutboxJob) -> String? {
        guard let p = job.path, let attrs = try? FileManager.default.attributesOfItem(atPath: p) else { return "\(job.path ?? "the file") is gone" }
        let s = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        let m = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if s != job.size || abs(m - (job.mtime ?? 0)) > 0.001 { return "\(p) changed after it was sent" }
        return nil
    }

    private func justAccepted(_ fp: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let at = accepted[fp] else { return false }
        if Date().timeIntervalSince(at) > Self.pairGrace { accepted[fp] = nil; return false }
        return true
    }

    private func attempt(_ job: OutboxJob) async -> String {
        guard let e = trust.get(job.fp) else {
            finishJob(job, .failed, error: "that peer isn't trusted any more")
            return "done"
        }
        if job.kind == .file, let why = fileChanged(job) {
            finishJob(job, .failed, error: why)
            return "done"
        }
        do {
            try maySend(job.fp, ["t": job.kind == .text ? "text" : "offer"], e)
        } catch let r as Refused {
            if r.why == .paused {
                outbox.update(job.id) { $0.state = .queued; $0.attempts += 1; $0.retry = false; $0.error = "waiting: \(r.text)" }
                if let j = outbox.get(job.id) { emit(.job(j)) }
                return "wait"
            }
            finishJob(job, .failed, error: r.text)
            return "done"
        } catch {}
        lock.lock(); let wasCancelled = cancelJobs.contains(job.id); lock.unlock()
        if wasCancelled {
            finishJob(job, .cancelled, error: job.error ?? "cancelled")
            return "done"
        }
        outbox.update(job.id) { $0.state = .sending; $0.attempts += 1 }
        let link = await direct(job.fp)
        guard let l = link else {
            if justAccepted(job.fp) {
                DispatchQueue.global().asyncAfter(deadline: .now() + Self.pairRetry) { [weak self] in self?.kick.fire() }
            }
            waitJob(job, error: "not reachable right now", retry: false)
            return "wait"
        }
        if job.kind == .file {
            transfers.start(job.id, dir: .outgoing, fp: job.fp, peer: job.peer, name: job.name ?? "", size: job.size ?? 0, route: l.kind)
        }
        let got = job.kind == .text ? await directText(l, job) : await directFile(l, job)
        lock.lock(); let cancelledNow = cancelJobs.contains(job.id); lock.unlock()
        if got.hasPrefix("cancelled") || cancelledNow {
            finishJob(job, .cancelled, error: got.hasPrefix("cancelled: ") ? String(got.dropFirst("cancelled: ".count)) : "cancelled")
            return "done"
        }
        if got == "ok" {
            finishJob(job, .done, route: l.kind)
            return "done"
        }
        if got.hasPrefix("paused:") {
            waitJob(job, error: "waiting: \(got.dropFirst("paused:".count).trimmingCharacters(in: .whitespaces))", retry: false)
            lock.lock()
            var rp = remotePerm[job.fp] ?? RemotePerm(paused: true, allow: [:])
            rp.paused = true
            remotePerm[job.fp] = rp
            lock.unlock()
            return "wait"
        }
        if got.hasPrefix("refused:") {
            let why = got.dropFirst("refused:".count).trimmingCharacters(in: .whitespaces)
            finishJob(job, .failed, error: why.isEmpty ? "the peer refused it" : why)
            return "done"
        }
        // the peer is there but it didn't finish: try again soon, directly
        waitJob(job, error: got, retry: true)
        DispatchQueue.global().asyncAfter(deadline: .now() + 3) { [weak self] in self?.kick.fire() }
        return "wait"
    }

    private func directText(_ link: MeshLink, _ job: OutboxJob) async -> String {
        let w = AckWaiter(fp: link.fp)
        lock.lock(); acks[job.id] = w; lock.unlock()
        defer { lock.lock(); acks[job.id] = nil; lock.unlock() }
        guard link.send(["t": "text", "id": job.id, "body": job.body ?? "", "ts": job.created]) else { return "the link dropped" }
        guard await w.signal.wait(timeout: Self.ackTimeout) else { return "no answer" }
        if !w.ok && w.error.hasPrefix("paused:") { return w.error }
        return w.ok ? "ok" : "refused: \(w.error)"
    }

    private func directFile(_ link: MeshLink, _ job: OutboxJob) async -> String {
        let offer = Offer(id: job.id, fp: link.fp, name: job.name ?? "file", size: job.size ?? 0,
                          mime: job.mime ?? "application/octet-stream", path: URL(fileURLWithPath: job.path ?? ""), mtime: job.mtime ?? 0)
        offer.maxRate = config.maxRate
        offer.onProgress = { [weak self] n in self?.transfers.progress(job.id, n) }
        lock.lock()
        offers[job.id] = offer
        let c = cancelJobs.contains(job.id)
        lock.unlock()
        defer { lock.lock(); offers[job.id] = nil; lock.unlock() }
        if c { return "cancelled" }
        guard link.send(offer.message) else { return "the link dropped" }
        while !(await offer.done.wait(timeout: 1)) {
            if !isRunning { return "stopping" }
            let idle = offer.idle
            if idle > Self.stall || (link.isClosed && idle > 5) { return "stopped at \(offer.sent) bytes sent" }
            if trust.get(link.fp) == nil { return "refused: not trusted any more" }
        }
        let r = offer.result ?? (false, "")
        if !r.ok && (r.error.hasPrefix("paused:") || r.error.hasPrefix("cancelled")) { return r.error }
        return r.ok ? "ok" : "refused: \(r.error)"
    }

    // MARK: permissions

    /// Changes what a peer may do and tells it (`perm`).
    @discardableResult
    public func setPerms(_ fp: String, relation: Relation? = nil, allow: [String: Bool]? = nil, paused: Bool? = nil) throws -> TrustEntry {
        let e = try trust.setPerms(fp, relation: relation, allow: allow, paused: paused)
        tellPerms([fp])
        return e
    }

    /// Pause everything: every peer at once. Kept across restarts.
    public func pauseEverything(_ on: Bool) {
        lock.lock()
        pausedAll = on
        let fps = Array(links.keys)
        lock.unlock()
        UserDefaults.standard.set(on, forKey: "\(config.keychainLabel).pausedAll")
        tellPerms(fps)
    }

    private func tellPerms(_ fps: [String]) {
        for fp in fps {
            var m = permFor(fp)
            m["t"] = "perm"
            m["caps"] = capsFor(fp)
            openLink(fp)?.send(m)
        }
        kick.fire()
    }

    // MARK: names

    /// Renames this device: announced and told to every linked peer at once.
    @discardableResult
    public func rename(_ newName: String) throws -> Int {
        let n = try Names.check(newName)
        lock.lock()
        if n == name { lock.unlock(); return 0 }
        name = n
        let fps = Array(links.keys)
        lock.unlock()
        refreshAnnouncement()
        var told = 0
        for fp in fps where openLink(fp)?.send(["t": "rename", "name": n]) == true { told += 1 }
        return told
    }

    @discardableResult
    public func setNickname(_ fp: String, _ nickname: String) throws -> TrustEntry { try trust.setNickname(fp, nickname) }

    // MARK: trust

    private func trustChanged() {
        lock.lock()
        let gone = links.keys.filter { trust.get($0) == nil }
        let doomed = gone.flatMap { links[$0] ?? [] }
        lock.unlock()
        for l in doomed { l.close(1008, "not trusted any more") }
        for j in outbox.queued() where trust.get(j.fp) == nil {
            finishJob(j, .failed, error: "that peer isn't trusted any more")
        }
        emit(.trustChanged)
    }

    /// Unpairs a directly paired peer, telling it when it's reachable. Returns whether it was told.
    @discardableResult
    public func unpair(_ fp: String) async throws -> Bool {
        let e = try entry(fp)
        guard e.source == .paired else {
            throw MeshError("\(e.name) is trusted because your hub lists it. Remove it on the hub and every device stops trusting it.")
        }
        var told = false
        if let l = await direct(fp) { told = l.send(["t": "unpair"]) }
        if told { await meshSleep(0.2) }
        trust.remove(fp)
        log("unpaired \(e.name)")
        return told
    }

    /// Trusts exactly the hub's roster (`GET /api/mesh/roster`) and whoever was paired directly.
    @discardableResult
    public func applyRoster(_ data: JSON, hubID: String) throws -> (added: Int, removed: Int) {
        guard let peers = data["peers"] as? [JSON] else { throw MeshError("the hub's roster wasn't a list of peers") }
        var entries: [TrustEntry] = []
        for p in peers where p["fp"] as? String != fingerprint {
            if let e = try? TrustEntry.make(id: p["id"] as? String ?? "", name: p["name"] as? String, certPEM: p["cert_pem"] as? String,
                                            source: .roster, lan: p["lan"] as? [String] ?? [], port: JSONCoding.int(p["port"]),
                                            tailnetIP: p["tailnet_ip"] as? String, os: p["os"] as? String, caps: p["caps"],
                                            fp: p["fp"] as? String, hub: hubID) {
                entries.append(e)
            }
        }
        let r = trust.syncRoster(entries, hubID: hubID)
        kick.fire()
        return r
    }

    /// What the hub's roster needs from this device (`POST /api/mesh/announce`).
    public func announceBody(lan: [String]) -> JSON {
        ["fp": fingerprint, "cert_pem": identity.certificatePEM, "port": Int(port),
         "lan": TrustEntry.cleanAddresses(lan.filter { !isTailnet($0) }), "os": Mesh.osName, "caps": config.caps,
         "v": Mesh.protocolVersion]
    }

    // MARK: pairing

    /// Asks the device at `host:port` to pair. `expect` is its fingerprint when known (from
    /// mDNS); the pairing then fails in TLS if another device answers. Returns the request:
    /// show its `code` and ask the owner whether it matches, then call `pairConfirm`.
    public func pairStart(host: String, port: UInt16 = Mesh.defaultPort, expect: String? = nil) async throws -> OutgoingPair {
        let og = OutgoingPair(identity: identity, host: host, port: port, expect: expect)
        try await og.start(myID: peerID, myName: deviceName)
        if og.peerFP == fingerprint { throw MeshError("that's this device") }
        lock.lock(); outgoing[og.request] = og; lock.unlock()
        return og
    }

    /// Pairs with a device found nearby.
    public func pairStart(_ peer: NearbyPeer) async throws -> OutgoingPair {
        // resolve the service to an address and port first: pairing talks HTTPS to it
        let conn = try await MeshConnection.dial(endpoint: peer.endpoint, tls: MeshTLS.clientOptions(nil, expect: peer.fp), timeout: 8)
        let host = conn.remoteHost
        var port = Mesh.defaultPort
        if case .hostPort(_, let p)? = conn.nw.currentPath?.remoteEndpoint { port = p.rawValue }
        conn.close()
        guard let h = host else { throw MeshError("couldn't find \(peer.name)'s address") }
        return try await pairStart(host: h, port: port, expect: peer.fp)
    }

    /// The owner here says the codes match (or not) and whether the other device is theirs.
    /// Trust is added once the other side has accepted too; `pairingFinished` says how it went.
    public func pairConfirm(_ request: String, _ yes: Bool, relation: Relation = .own) {
        lock.lock(); let og = outgoing[request]; lock.unlock()
        guard let og = og else { return }
        if !yes {
            og.state = .cancelled
            Task.detached { await og.cancel() }
            emit(.pairingFinished(request: request, state: .cancelled, fp: og.peerFP))
            return
        }
        og.relation = relation
        Task.detached { [weak self] in await self?.pairWait(og) }
    }

    /// Waits for the outcome of `pairConfirm`.
    public func pairResult(_ request: String, timeout: TimeInterval = 300) async -> PairState {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            lock.lock(); let og = outgoing[request]; lock.unlock()
            guard let o = og else { return .expired }
            if o.state != .waiting { return o.state }
            await meshSleep(0.2)
        }
        return .expired
    }

    private func pairWait(_ og: OutgoingPair) async {
        let end = Date().addingTimeInterval(300)
        while Date() < end {
            let state = (try? await og.poll()) ?? .waiting
            switch state {
            case .accepted:
                do {
                    let tail = isTailnet(og.host)
                    let e = try TrustEntry.make(id: og.peerID, name: og.peerName, certPEM: PEM.fromDER(og.der), source: .paired,
                                                lan: tail ? [] : [og.host], port: Int(og.port), tailnetIP: tail ? og.host : nil,
                                                os: og.peerOS, relation: og.relation)
                    try trust.addPaired(e)
                    og.state = .accepted
                    log("paired with \(e.name) (\(e.fp))")
                } catch {
                    og.state = .expired
                }
                emit(.pairingFinished(request: og.request, state: og.state, fp: og.peerFP))
                kick.fire()
                return
            case .denied, .expired, .cancelled:
                og.state = state
                emit(.pairingFinished(request: og.request, state: state, fp: og.peerFP))
                return
            case .waiting:
                await meshSleep(1.5)
            }
        }
        og.state = .expired
        emit(.pairingFinished(request: og.request, state: .expired, fp: og.peerFP))
    }

    /// Requests from other devices, waiting for the owner.
    public var incomingRequests: [IncomingPairRequest] { incomingPairs.waiting() }

    /// The owner's answer to a device asking to pair and whether it's theirs or someone else's.
    @discardableResult
    public func pairAnswer(_ request: String, accept: Bool, relation: Relation = .own) throws -> TrustEntry? {
        guard let got = incomingPairs.answer(request, accept: accept) else {
            throw MeshError("no such pairing request waiting (it may have expired)")
        }
        let (r, der) = got
        guard accept else {
            emit(.pairingFinished(request: request, state: .denied, fp: r.fp))
            return nil
        }
        let e = try TrustEntry.make(id: r.id, name: r.name, certPEM: PEM.fromDER(der), source: .paired, os: r.os, relation: relation)
        try trust.addPaired(e)
        lock.lock(); accepted[e.fp] = Date(); lock.unlock()
        log("paired with \(r.name) (\(r.fp)), \(relation == .own ? "your own device" : "someone else's")")
        emit(.pairingFinished(request: request, state: .accepted, fp: e.fp))
        return e
    }

    // MARK: status

    /// Devices announcing themselves nearby, not yet trusted ones included.
    public var nearby: [NearbyPeer] { lock.lock(); let b = browserObj; lock.unlock(); return b?.peers ?? [] }

    /// Files on their way, either way.
    public var currentTransfers: [Transfer] { transfers.list() }
}

/// Not sent: this device's own settings say no (`local`) or the peer said it would refuse.
public struct Refused: Error, LocalizedError {
    public let text: String
    public let why: Perms.Why
    public let cap: String?
    public let local: Bool
    public var errorDescription: String? { text }
}

/// Tailscale's ranges: 100.64.0.0/10 and fd7a:115c:a1e0::/48.
func isTailnet(_ address: String) -> Bool {
    var v4 = in_addr()
    if inet_pton(AF_INET, address, &v4) == 1 {
        let b = withUnsafeBytes(of: v4) { Array($0) }
        return b[0] == 100 && (b[1] & 0xC0) == 64
    }
    let a = address.lowercased()
    return a.hasPrefix("fd7a:115c:a1e0:")
}
