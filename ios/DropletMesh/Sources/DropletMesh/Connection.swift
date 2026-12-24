import Foundation
import Network
import Security

/// An error on the wire.
public struct MeshError: Error, LocalizedError, CustomStringConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
    public var description: String { message }
}

/// One TLS connection as an async byte stream: reads are buffered (one reader at a time),
/// writes go out in the order they're made.
final class MeshConnection: @unchecked Sendable {
    let nw: NWConnection
    let queue: DispatchQueue
    private var buffer = Data()
    private let lock = NSLock()
    private var closed = false

    init(_ nw: NWConnection) {
        self.nw = nw
        self.queue = DispatchQueue(label: "dev.droplet.mesh.conn")
    }

    /// Dials `host:port` with these TLS options.
    static func dial(host: String, port: UInt16, tls: NWProtocolTLS.Options, timeout: TimeInterval) async throws -> MeshConnection {
        let c = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!,
                             using: MeshTLS.parameters(tls, connectTimeout: max(1, Int(timeout.rounded(.up)))))
        let conn = MeshConnection(c)
        try await conn.start(timeout: timeout)
        return conn
    }

    /// Dials an endpoint (a Bonjour service, say).
    static func dial(endpoint: NWEndpoint, tls: NWProtocolTLS.Options, timeout: TimeInterval) async throws -> MeshConnection {
        let c = NWConnection(to: endpoint, using: MeshTLS.parameters(tls, connectTimeout: max(1, Int(timeout.rounded(.up)))))
        let conn = MeshConnection(c)
        try await conn.start(timeout: timeout)
        return conn
    }

    /// Starts the connection and waits for the TLS handshake.
    func start(timeout: TimeInterval) async throws {
        let once = Once()
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            nw.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    once.run { k.resume() }
                case .failed(let e):
                    once.run { k.resume(throwing: MeshError(Self.describe(e))) }
                case .waiting(let e):
                    // refused, or no route: for the mesh that's a failure, not something to wait out
                    once.run { k.resume(throwing: MeshError(Self.describe(e))) }
                    self?.nw.cancel()
                case .cancelled:
                    once.run { k.resume(throwing: MeshError("cancelled")) }
                default:
                    break
                }
            }
            nw.start(queue: queue)
            queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                once.run { k.resume(throwing: MeshError("timed out")) }
                if self?.nw.state != .ready { self?.nw.cancel() }
            }
        }
    }

    static func describe(_ e: NWError) -> String {
        switch e {
        case .tls(let status): return "TLS refused it (\(status))"
        case .posix(let code): return String(cString: strerror(code.rawValue))
        case .dns(let code): return "no such host (\(code))"
        @unknown default: return "\(e)"
        }
    }

    /// Where the other end is: its IP address, as text.
    var remoteHost: String? {
        let ep: NWEndpoint = nw.currentPath?.remoteEndpoint ?? nw.endpoint
        guard case .hostPort(let host, _) = ep else { return nil }
        var s: String
        switch host {
        case .ipv4(let a): s = "\(a)"
        case .ipv6(let a): s = "\(a)"
        case .name(let n, _): s = n
        @unknown default: s = "\(host)"
        }
        if let pct = s.firstIndex(of: "%") { s = String(s[..<pct]) }
        if s.hasPrefix("::ffff:") { s = String(s.dropFirst(7)) }
        return s
    }

    /// The DER of the certificate the other end presented, if it presented one.
    var peerCertificate: Data? {
        guard let meta = nw.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata else { return nil }
        var der: Data?
        _ = sec_protocol_metadata_access_peer_certificate_chain(meta.securityProtocolMetadata) { cert in
            if der == nil { der = SecCertificateCopyData(sec_certificate_copy_ref(cert).takeRetainedValue()) as Data }
        }
        return der
    }

    var peerFingerprint: String? { peerCertificate.map { MeshCrypto.sha256Hex($0) } }

    // MARK: reading

    /// Some bytes: what's buffered, else the next chunk from the network. nil at the end.
    func readSome(max: Int = 65536) async throws -> Data? {
        if !buffer.isEmpty {
            let n = Swift.min(max, buffer.count)
            let out = buffer.prefix(n)
            buffer.removeFirst(n)
            return Data(out)
        }
        return try await receive(max: max)
    }

    private func receive(max: Int) async throws -> Data? {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Data?, Error>) in
            nw.receive(minimumIncompleteLength: 1, maximumLength: max) { data, _, complete, error in
                if let d = data, !d.isEmpty {
                    k.resume(returning: d)
                } else if let e = error {
                    k.resume(throwing: MeshError(Self.describe(e)))
                } else if complete {
                    k.resume(returning: nil)
                } else {
                    k.resume(returning: Data())
                }
            }
        }
    }

    /// Up to and including the blank line that ends an HTTP head. nil if the connection ended
    /// first, or the head is longer than `limit`.
    func readHead(limit: Int = Mesh.maxHead) async throws -> Data? {
        let marker = Data("\r\n\r\n".utf8)
        while true {
            if let r = buffer.range(of: marker) {
                let end = r.upperBound - buffer.startIndex
                let head = Data(buffer.prefix(end))
                buffer.removeFirst(end)
                return head
            }
            if buffer.count > limit { return nil }
            guard let d = try await receive(max: 65536) else { return nil }
            buffer.append(d)
        }
    }

    /// Exactly `n` bytes, or an error if the connection ends first.
    func readExactly(_ n: Int) async throws -> Data {
        while buffer.count < n {
            guard let d = try await receive(max: Swift.max(65536, n - buffer.count)) else {
                throw MeshError("the connection ended early")
            }
            buffer.append(d)
        }
        let out = Data(buffer.prefix(n))
        buffer.removeFirst(n)
        return out
    }

    /// Bytes read ahead of what was asked for: handed to whoever takes the connection over.
    func takeBuffered() -> Data {
        let d = buffer
        buffer = Data()
        return d
    }

    // MARK: writing

    func write(_ data: Data) async throws {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            nw.send(content: data, completion: .contentProcessed { error in
                if let e = error { k.resume(throwing: MeshError(Self.describe(e))) } else { k.resume() }
            })
        }
    }

    /// Fire and forget, in order with the others.
    func send(_ data: Data) {
        nw.send(content: data, completion: .idempotent)
    }

    func close() {
        lock.lock()
        let was = closed
        closed = true
        lock.unlock()
        if !was { nw.cancel() }
    }

    var isClosed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }
}

/// Runs its block once, whoever calls first.
final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ block: () -> Void) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        block()
    }
}

extension MeshConnection {
    /// One HTTP request on this connection: the status, the response head and its body (read
    /// up to `Content-Length`, at most `limit` bytes).
    func request(_ method: String, _ path: String, json: JSON? = nil, headers extra: [(String, String)] = [],
                 limit: Int = Mesh.maxBody, keepAlive: Bool = true) async throws -> (Int, HTTPHead, Data) {
        var body = Data()
        var headers: [(String, String)] = [("Host", "droplet"), ("User-Agent", "droplet-ios-mesh/1")]
        if let j = json {
            body = JSONCoding.encode(j)
            headers.append(("Content-Type", "application/json"))
        }
        // the reference refuses chunked bodies: always say how long it is
        headers.append(("Content-Length", String(body.count)))
        headers.append(("Connection", keepAlive ? "keep-alive" : "close"))
        headers += extra
        var out = HTTPHead.request(method, path, headers: headers)
        out.append(body)
        try await write(out)
        guard let raw = try await readHead(), let head = HTTPHead.parseResponse(raw) else {
            throw MeshError("no answer")
        }
        var data = Data()
        if let n = head["content-length"].flatMap({ Int($0) }) {
            guard n <= limit else { throw MeshError("the answer is too long") }
            data = try await readExactly(n)
        }
        return (head.status, head, data)
    }
}
