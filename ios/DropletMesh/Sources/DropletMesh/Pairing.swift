import Foundation

/// A device asking this one to pair, once its proof checked out and it waits for the owner.
public struct IncomingPairRequest: Equatable {
    public let request: String
    public let id: String
    public let name: String
    public let os: String
    public let fp: String
    /// The 4-digit code both screens show.
    public let code: String
    public let created: Date
}

/// Pairing requests other devices made to this one: the responder (docs/mesh.md §9.3, pairing.py).
final class IncomingPairs {
    private struct Req {
        var request: String
        var state: String          // "new" until confirmed, then a PairState
        var created: Date
        var id: String
        var name: String
        var os: String
        var fp: String
        var der: Data
        var commit: String
        var nonceR: String
        var code: String?
    }

    let ownFP: String
    private let lock = NSLock()
    private var reqs: [String: Req] = [:]
    private var posts: [Date] = []
    var onReady: ((IncomingPairRequest) -> Void)?
    var clock: () -> Date = { Date() }

    init(ownFP: String) { self.ownFP = ownFP }

    private func prune() {
        let now = clock()
        for (rid, r) in reqs {
            let age = now.timeIntervalSince(r.created)
            if (r.state == "new" || r.state == "waiting") && age > PairingMath.requestTTL { reqs[rid]?.state = "expired" }
            if age > PairingMath.requestTTL * 2 { reqs[rid] = nil }
        }
    }

    private func pub(_ r: Req) -> IncomingPairRequest {
        IncomingPairRequest(request: r.request, id: r.id, name: r.name, os: r.os, fp: r.fp, code: r.code ?? "", created: r.created)
    }

    /// Step 1: `POST /mesh/pair`.
    func open(_ body: JSON?, myID: String, myName: String) -> (Int, JSON) {
        guard let body = body else { return (400, ["error": "expected a JSON object"]) }
        guard let commit = body["commit"] as? String, Patterns.nonce(commit) else { return (400, ["error": "bad commit"]) }
        guard let peerID = body["id"] as? String, Patterns.peerID(peerID) else { return (400, ["error": "bad id"]) }
        guard let der = PEM.toDER(body["cert"] as? String) else { return (400, ["error": "bad certificate"]) }
        let fp = MeshCrypto.sha256Hex(der)
        if fp == ownFP { return (409, ["error": "that's this device"]) }
        lock.lock(); defer { lock.unlock() }
        let now = clock()
        posts = posts.filter { now.timeIntervalSince($0) < 60 }
        if posts.count >= PairingMath.maxPerMinute { return (429, ["error": "too many pairing requests; wait a minute"]) }
        posts.append(now)
        prune()
        if reqs.values.filter({ $0.state == "new" || $0.state == "waiting" }).count >= PairingMath.maxOpen {
            return (429, ["error": "too many pairing requests are waiting; answer those first"])
        }
        let rid = MeshCrypto.randomHex(16)
        let nonceR = PairingMath.newNonce()
        let os = String((body["os"] as? String ?? "").filter { $0.isLetter || $0.isNumber }.prefix(20))
        reqs[rid] = Req(request: rid, state: "new", created: now, id: peerID, name: Names.clean(body["name"], fallback: peerID),
                        os: os, fp: fp, der: der, commit: commit, nonceR: nonceR, code: nil)
        return (200, ["v": Mesh.protocolVersion, "request": rid, "nonce": nonceR, "id": myID, "name": myName,
                      "os": Mesh.osName, "fp": ownFP])
    }

    /// Step 2: the reveal and the signature.
    func confirm(_ rid: String, _ body: JSON?) -> (Int, JSON) {
        lock.lock()
        prune()
        guard let r = reqs[rid], r.state == "new" else { lock.unlock(); return (404, ["error": "no such request"]) }
        var ok = false
        if let nonceI = body?["nonce"] as? String, Patterns.nonce(nonceI),
           MeshCrypto.constantTimeEqual(PairingMath.commitment(nonceI), r.commit),
           let sigB64 = body?["sig"] as? String, let sig = Data(base64Encoded: sigB64) {
            let t = PairingMath.transcript(initiator: r.fp, responder: ownFP, nonceI: nonceI, nonceR: r.nonceR)
            ok = CertificateCheck.verify(certificateDER: r.der, signature: sig, data: t)
            if ok {
                reqs[rid]?.code = PairingMath.code(initiator: r.fp, responder: ownFP, nonceI: nonceI, nonceR: r.nonceR)
                reqs[rid]?.state = "waiting"
            }
        }
        if !ok {
            reqs[rid] = nil
            lock.unlock()
            return (403, ["error": "the pairing proof didn't check out"])
        }
        let ready = pub(reqs[rid]!)
        lock.unlock()
        onReady?(ready)
        return (200, ["state": "waiting"])
    }

    func status(_ rid: String) -> (Int, JSON) {
        lock.lock(); defer { lock.unlock() }
        prune()
        guard let r = reqs[rid] else { return (404, ["state": "expired"]) }
        return (200, ["state": r.state == "new" ? "waiting" : r.state])
    }

    func cancel(_ rid: String) -> (Int, JSON) {
        lock.lock(); defer { lock.unlock() }
        guard let r = reqs[rid] else { return (404, ["state": "expired"]) }
        if r.state == "new" || r.state == "waiting" { reqs[rid]?.state = "cancelled" }
        return (200, ["state": reqs[rid]!.state])
    }

    func waiting() -> [IncomingPairRequest] {
        lock.lock(); defer { lock.unlock() }
        prune()
        return reqs.values.filter { $0.state == "waiting" }.sorted { $0.created < $1.created }.map(pub)
    }

    /// The owner's answer. Returns the request and its certificate if it was waiting.
    func answer(_ rid: String, accept: Bool) -> (IncomingPairRequest, Data)? {
        lock.lock(); defer { lock.unlock() }
        prune()
        guard let r = reqs[rid], r.state == "waiting" else { return nil }
        reqs[rid]?.state = accept ? "accepted" : "denied"
        return (pub(r), r.der)
    }
}

/// This device asking another to pair: the initiator.
public final class OutgoingPair: @unchecked Sendable {
    public let host: String
    public let port: UInt16
    public internal(set) var request = ""
    public internal(set) var code = ""
    /// The responder as it described itself; its `fp` is the certificate it presented in TLS.
    public internal(set) var peerID = ""
    public internal(set) var peerName = ""
    public internal(set) var peerOS = ""
    public internal(set) var peerFP = ""
    public internal(set) var state: PairState = .waiting
    var der = Data()
    var relation: Relation = .own
    let expect: String?
    let identity: MeshIdentity

    init(identity: MeshIdentity, host: String, port: UInt16, expect: String?) {
        self.identity = identity
        self.host = host
        self.port = port
        self.expect = expect
    }

    private func connect() async throws -> MeshConnection {
        // no client certificate: the responder doesn't trust us yet
        try await MeshConnection.dial(host: host, port: port,
                                      tls: MeshTLS.clientOptions(nil, expect: expect ?? (peerFP.isEmpty ? nil : peerFP)),
                                      timeout: 8)
    }

    /// Steps 1 and 2.
    func start(myID: String, myName: String) async throws {
        let nonceI = PairingMath.newNonce()
        let conn = try await connect()
        defer { conn.close() }
        guard let der = conn.peerCertificate else { throw MeshError("the peer presented no certificate") }
        let tlsFP = MeshCrypto.sha256Hex(der)
        let (s1, b1, d1) = try await conn.request("POST", "/mesh/pair", json: [
            "v": Mesh.protocolVersion, "id": myID, "name": myName, "os": Mesh.osName,
            "cert": identity.certificatePEM, "commit": PairingMath.commitment(nonceI)])
        let out = JSONCoding.decode(d1) ?? [:]
        _ = b1
        guard s1 == 200 else { throw MeshError(out["error"] as? String ?? "the peer answered \(s1)") }
        guard out["fp"] as? String == tlsFP else { throw MeshError("the peer's answer doesn't match the certificate it presented") }
        guard let nonceR = out["nonce"] as? String, Patterns.nonce(nonceR), let rid = out["request"] as? String,
              Patterns.requestID(rid) else { throw MeshError("the peer's answer was malformed") }
        guard let pid = out["id"] as? String, Patterns.peerID(pid) else { throw MeshError("the peer sent a bad id") }
        let sig = try identity.sign(PairingMath.transcript(initiator: identity.fingerprint, responder: tlsFP, nonceI: nonceI, nonceR: nonceR))
        let (s2, _, d2) = try await conn.request("POST", "/mesh/pair/\(rid)/confirm",
                                                 json: ["nonce": nonceI, "sig": sig.base64EncodedString()], keepAlive: false)
        guard s2 == 200 else {
            throw MeshError((JSONCoding.decode(d2)?["error"] as? String) ?? "the peer answered \(s2)")
        }
        request = rid
        self.der = der
        peerID = pid
        peerName = String(Names.clean(out["name"], fallback: pid).prefix(64))
        peerOS = String((out["os"] as? String ?? "").prefix(20))
        peerFP = tlsFP
        code = PairingMath.code(initiator: identity.fingerprint, responder: tlsFP, nonceI: nonceI, nonceR: nonceR)
        state = .waiting
    }

    func poll() async throws -> PairState {
        let conn = try await connect()
        defer { conn.close() }
        let (_, _, d) = try await conn.request("GET", "/mesh/pair/\(request)", keepAlive: false)
        return PairState(rawValue: JSONCoding.decode(d)?["state"] as? String ?? "") ?? .expired
    }

    func cancel() async {
        guard let conn = try? await connect() else { return }
        _ = try? await conn.request("POST", "/mesh/pair/\(request)/cancel", json: [:], keepAlive: false)
        conn.close()
    }
}
