import XCTest
import Network
import Security
@testable import DropletMesh

/// Labels for throwaway identities, removed after each test.
class KeychainTestCase: XCTestCase {
    var labels: [String] = []

    func identity(_ name: String = "t") throws -> MeshIdentity {
        let label = "dev.droplet.mesh.test.\(name).\(UUID().uuidString.prefix(8))"
        labels.append(label)
        return try MeshIdentity.loadOrCreate(label: label)
    }

    override func tearDown() {
        for l in labels { MeshIdentity.delete(label: l) }
        labels = []
        super.tearDown()
    }
}

final class IdentityTests: KeychainTestCase {
    func testTheCertificateProfile() throws {
        let id = try identity()
        XCTAssertEqual(id.fingerprint.count, 64)
        XCTAssertEqual(id.fingerprint, MeshCrypto.sha256Hex(id.certificateDER))
        XCTAssertTrue(Patterns.matches(id.localID, "[0-9a-f]{16}"))
        XCTAssertEqual(SecCertificateCopySubjectSummary(id.certificate) as String?, "droplet-peer-\(id.localID)")
        // the key in the certificate is P-256
        let key = SecCertificateCopyKey(id.certificate)!
        let attrs = SecKeyCopyAttributes(key) as! [String: Any]
        XCTAssertEqual(attrs[kSecAttrKeyType as String] as? String, kSecAttrKeyTypeECSECPrimeRandom as String)
        XCTAssertEqual((attrs[kSecAttrKeySizeInBits as String] as? NSNumber)?.intValue, 256)
        // the PEM round-trips and garbage in a PEM wrapper doesn't
        XCTAssertEqual(PEM.toDER(id.certificatePEM), id.certificateDER)
        XCTAssertNil(PEM.toDER("-----BEGIN CERTIFICATE-----\nAAAA\n-----END CERTIFICATE-----\n"))
        XCTAssertNil(PEM.toDER(id.certificatePEM + id.certificatePEM))
    }

    func testItIsKeptAndReloaded() throws {
        let a = try identity("keep")
        let again = try MeshIdentity.loadOrCreate(label: a.label)
        XCTAssertEqual(again.fingerprint, a.fingerprint, MeshIdentity.lastLoadError)
        XCTAssertEqual(again.localID, a.localID)
        MeshIdentity.delete(label: a.label)
        let fresh = try MeshIdentity.loadOrCreate(label: a.label)
        XCTAssertNotEqual(fresh.fingerprint, a.fingerprint)
    }

    func testSignaturesCheckOut() throws {
        let id = try identity()
        let data = Data("droplet-pair-v1\na\nb\nc\nd".utf8)
        let sig = try id.sign(data)
        XCTAssertEqual(sig.first, 0x30, "DER, not raw r||s")
        XCTAssertTrue(CertificateCheck.verify(certificateDER: id.certificateDER, signature: sig, data: data))
        XCTAssertFalse(CertificateCheck.verify(certificateDER: id.certificateDER, signature: sig, data: data + Data([1])))
        let other = try identity("other")
        XCTAssertFalse(CertificateCheck.verify(certificateDER: other.certificateDER, signature: sig, data: data))
    }

    func testDEREncoding() {
        XCTAssertEqual(DER.integer(Data([0x80])), Data([0x02, 0x02, 0x00, 0x80]))
        XCTAssertEqual(DER.integer(Data([0x00, 0x00, 0x05])), Data([0x02, 0x01, 0x05]))
        XCTAssertEqual(DER.oid("1.2.840.10045.2.1"), Data([0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01]))
        XCTAssertEqual(DER.tlv(0x04, Data(count: 200)).prefix(3), Data([0x04, 0x81, 200]))
        XCTAssertEqual(DER.time(Date(timeIntervalSince1970: 1_577_836_800)), DER.tlv(0x17, Data("200101000000Z".utf8)))
        XCTAssertEqual(DER.time(Date(timeIntervalSince1970: 2_556_057_600)), DER.tlv(0x18, Data("20501231000000Z".utf8)))
    }
}

/// A bare TLS listener with the server options, for testing the handshake rules.
final class TestListener {
    let listener: NWListener
    var port: UInt16 = 0
    var seen: [String?] = []
    private let lock = NSLock()

    init(_ identity: MeshIdentity, trusted: Set<String>) throws {
        let tls = MeshTLS.serverOptions(identity, optionalClientAuth: true) { trusted.contains($0) }
        listener = try NWListener(using: MeshTLS.parameters(tls), on: .any)
    }

    func start() async throws {
        let once = Once()
        listener.newConnectionHandler = { [weak self] nw in
            let c = MeshConnection(nw)
            Task {
                do {
                    try await c.start(timeout: 5)
                    self?.lock.lock()
                    self?.seen.append(c.peerFingerprint)
                    self?.lock.unlock()
                    try await c.write(Data("ok".utf8))
                } catch {}
            }
        }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            listener.stateUpdateHandler = { state in
                switch state {
                case .ready: once.run { k.resume() }
                case .failed(let e): once.run { k.resume(throwing: e) }
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "test-listener"))
        }
        port = listener.port!.rawValue
    }

    var seenNow: [String?] {
        lock.lock()
        defer { lock.unlock() }
        return seen
    }
}

final class TLSTests: KeychainTestCase {
    func testFingerprintsBothWaysAndStrangersRefused() async throws {
        let server = try identity("server")
        let client = try identity("client")
        let stranger = try identity("stranger")
        let l = try TestListener(server, trusted: [client.fingerprint])
        try await l.start()
        defer { l.listener.cancel() }

        // a trusted client, pinning the right server: both see each other's certificate
        var seenByClient: String?
        let c = try await MeshConnection.dial(host: "127.0.0.1", port: l.port,
                                              tls: MeshTLS.clientOptions(client, expect: server.fingerprint) { seenByClient = $0 },
                                              timeout: 5)
        XCTAssertEqual(c.peerFingerprint, server.fingerprint)
        XCTAssertEqual(seenByClient, server.fingerprint)
        let got = try await c.readExactly(2)
        XCTAssertEqual(got, Data("ok".utf8))
        c.close()
        XCTAssertEqual(l.seenNow.last ?? nil, client.fingerprint)

        // pinning another fingerprint: refused before anything is sent
        do {
            let bad = try await MeshConnection.dial(host: "127.0.0.1", port: l.port,
                                                    tls: MeshTLS.clientOptions(client, expect: String(repeating: "ab", count: 32)),
                                                    timeout: 5)
            bad.close()
            XCTFail("a server with another certificate was accepted")
        } catch {}

        // an untrusted client certificate fails the server's handshake (with TLS 1.3 the client
        // may only see that on its first read)
        do {
            let s = try await MeshConnection.dial(host: "127.0.0.1", port: l.port,
                                                  tls: MeshTLS.clientOptions(stranger, expect: server.fingerprint), timeout: 5)
            let d = try await s.readSome()
            XCTAssertTrue(d == nil || d!.isEmpty, "a stranger got an answer")
            s.close()
        } catch {}

        // no certificate at all (pairing): let through, seen as nil
        let anon = try await MeshConnection.dial(host: "127.0.0.1", port: l.port,
                                                 tls: MeshTLS.clientOptions(nil, expect: nil), timeout: 5)
        let ok = try await anon.readExactly(2)
        XCTAssertEqual(ok, Data("ok".utf8))
        XCTAssertNil(l.seenNow.last ?? "x")
        anon.close()
    }
}
