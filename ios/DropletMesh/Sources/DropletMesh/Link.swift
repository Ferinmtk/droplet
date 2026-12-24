import Foundation

/// One open WebSocket with a peer whose certificate is already checked (docs/mesh.md §9.4).
/// Either side pings after 20 s of silence and closes after 60 s without hearing anything.
final class MeshLink: @unchecked Sendable {
    static let idlePing: TimeInterval = 20
    static let deadAfter: TimeInterval = 60
    static let helloTimeout: TimeInterval = 15

    let conn: MeshConnection
    let fp: String
    let address: String
    let outbound: Bool
    /// "lan" or "tailnet": the route, for reporting.
    var kind = "lan"
    /// The peer's mesh port, when this device dialled it.
    var port: UInt16?
    /// Hotspot gateway links are kept open.
    var keep = false
    let opened = Date()

    private let lock = NSLock()
    private var _hello: JSON = [:]
    private var _closed = false
    private var lastRx = Date()
    private var _lastUsed = Date()
    let ready = Signal()
    private var parser: WebSocket.Parser
    private var assembler = WebSocket.Assembler()
    private let pending: Data

    var onMessage: ((MeshLink, JSON) -> Void)?
    var onClose: ((MeshLink) -> Void)?

    init(conn: MeshConnection, fp: String, address: String, outbound: Bool, pending: Data) {
        self.conn = conn
        self.fp = fp
        self.address = address
        self.outbound = outbound
        self.pending = pending
        self.parser = WebSocket.Parser(expectMasked: !outbound)
    }

    var hello: JSON {
        get { lock.lock(); defer { lock.unlock() }; return _hello }
        set { lock.lock(); _hello = newValue; lock.unlock() }
    }

    var isClosed: Bool { lock.lock(); defer { lock.unlock() }; return _closed }
    var isReady: Bool { ready.isFired && !isClosed }
    var lastUsed: Date { lock.lock(); defer { lock.unlock() }; return _lastUsed }

    /// What the peer said it understands besides v1 (§9.11).
    var features: [String] { (hello["features"] as? [Any])?.compactMap { $0 as? String } ?? [] }

    func start() {
        Task.detached { [self] in await self.readLoop() }
        Task.detached { [self] in await self.keepAlive() }
    }

    /// Sends one JSON message. False if the link is closed or the message is too big.
    @discardableResult
    func send(_ msg: JSON) -> Bool {
        guard !isClosed else { return false }
        guard let data = try? JSONSerialization.data(withJSONObject: msg), data.count <= Mesh.maxFrame,
              let text = String(data: data, encoding: .utf8) else { return false }
        lock.lock(); _lastUsed = Date(); lock.unlock()
        conn.send(WebSocket.text(text, mask: outbound))
        return true
    }

    func close(_ code: UInt16 = 1000, _ reason: String = "") {
        lock.lock()
        if _closed { lock.unlock(); return }
        _closed = true
        lock.unlock()
        conn.send(WebSocket.close(code: code, reason: reason, mask: outbound))
        // let the close frame go before the connection does
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { [conn] in conn.close() }
        onClose?(self)
    }

    private func readLoop() async {
        if !pending.isEmpty { parser.append(pending) }
        do {
            while !isClosed {
                while let frame = try parser.next() {
                    lock.lock(); lastRx = Date(); lock.unlock()
                    guard let ev = try assembler.take(frame) else { continue }
                    switch ev {
                    case .text(let s):
                        if let msg = JSONCoding.decode(Data(s.utf8)) { onMessage?(self, msg) }
                    case .binary:
                        break
                    case .ping(let p):
                        conn.send(WebSocket.encode(.init(opcode: .pong, payload: p), mask: outbound))
                    case .pong:
                        break
                    case .close(let code, _):
                        close(code ?? 1000, "")
                        return
                    }
                }
                guard let data = try await conn.readSome() else { break }
                if !data.isEmpty { parser.append(data) }
            }
        } catch let e as WebSocket.ProtocolError {
            close(e.code, e.message)
            return
        } catch {}
        close(1006, "")
    }

    private func keepAlive() async {
        while !isClosed {
            await meshSleep(5)
            lock.lock()
            let quiet = Date().timeIntervalSince(lastRx)
            let used = Date().timeIntervalSince(_lastUsed)
            lock.unlock()
            if quiet > Self.deadAfter {
                close(1001, "no answer")
                return
            }
            if quiet > Self.idlePing && used > 5 {
                conn.send(WebSocket.encode(.init(opcode: .ping, payload: Data("droplet".utf8)), mask: outbound))
                lock.lock(); _lastUsed = Date(); lock.unlock()
            }
        }
    }

    // MARK: the opening handshake

    /// Upgrades a dialled connection to the link at /mesh. Returns bytes read past the answer.
    static func clientHandshake(_ conn: MeshConnection, host: String, port: UInt16) async throws -> Data {
        let key = WebSocket.newKey()
        let h = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
        try await conn.write(HTTPHead.request("GET", "/mesh", headers: [
            ("Host", "\(h):\(port)"), ("Upgrade", "websocket"), ("Connection", "Upgrade"),
            ("Sec-WebSocket-Key", key), ("Sec-WebSocket-Version", "13"), ("User-Agent", "droplet-ios-mesh/1"),
        ]))
        guard let raw = try await conn.readHead(), let head = HTTPHead.parseResponse(raw) else {
            throw MeshError("closed during the WebSocket handshake")
        }
        guard head.status == 101, head["upgrade"]?.lowercased() == "websocket",
              head["sec-websocket-accept"] == WebSocket.acceptKey(key) else {
            throw MeshError("WebSocket refused: \(head.status)")
        }
        return conn.takeBuffered()
    }

    /// Accepts a WebSocket request whose head has been read. Returns bytes read past it.
    static func serverHandshake(_ conn: MeshConnection, _ head: HTTPHead) async throws -> Data {
        guard let key = head["sec-websocket-key"], Data(base64Encoded: key)?.count == 16,
              head["sec-websocket-version"] == "13",
              head["connection"]?.lowercased().contains("upgrade") == true else {
            try? await conn.write(HTTPHead.jsonResponse(400, ["error": "bad WebSocket request"], close: true))
            throw MeshError("bad WebSocket request")
        }
        try await conn.write(HTTPHead.response(101, headers: [
            ("Upgrade", "websocket"), ("Connection", "Upgrade"), ("Sec-WebSocket-Accept", WebSocket.acceptKey(key)),
            ("Server", "droplet-ios"),
        ]))
        return conn.takeBuffered()
    }
}
