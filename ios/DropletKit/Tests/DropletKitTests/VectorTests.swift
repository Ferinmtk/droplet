import XCTest
import CryptoKit
@testable import DropletKit

/// Checks against vectors.json, written by make-vectors.mjs from the web app's own code.
final class VectorTests: XCTestCase {
    var v: [String: Any] = [:]

    override func setUpWithError() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "vectors", withExtension: "json"))
        v = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    func testIdentityMatchesWebCrypto() throws {
        let id = try XCTUnwrap(v["identity"] as? [String: String])
        let d = try XCTUnwrap(Enc.b64urlDecode(id["d"]!))
        let me = Identity(privateKey: try P256.Signing.PrivateKey(rawRepresentation: d))
        XCTAssertEqual(me.spkiB64, id["spki"])
        XCTAssertEqual(me.fp, id["fp"])
        XCTAssertEqual(me.peerId, String(id["fp"]!.prefix(16)))
        // the same transcript, and a WebCrypto signature (raw r‖s) verifies here
        XCTAssertEqual(Pairing.authTranscript(me.fp, String(repeating: "ab", count: 32), String(repeating: "cd", count: 32), String(repeating: "0f", count: 16)), id["authText"])
        let sig = try P256.Signing.ECDSASignature(rawRepresentation: Enc.b64urlDecode(id["authSig"]!)!)
        XCTAssertTrue(me.privateKey.publicKey.isValidSignature(sig, for: Data(id["authText"]!.utf8)))
        // ours is raw r‖s too: 64 bytes
        let mine = try XCTUnwrap(Data(base64Encoded: try me.sign("x")))
        XCTAssertEqual(mine.count, 64)
        XCTAssertTrue(me.privateKey.publicKey.isValidSignature(try P256.Signing.ECDSASignature(rawRepresentation: mine), for: Data("x".utf8)))
    }

    func testPairingCodeAndCommitment() throws {
        let list = try XCTUnwrap(v["pairing"] as? [[String: String]])
        XCTAssertEqual(list.count, 3)
        for p in list {
            XCTAssertEqual(Pairing.pairTranscript(p["fpI"]!, p["fpR"]!, p["nI"]!, p["nR"]!), p["transcript"])
            XCTAssertEqual(Pairing.commitment(p["nI"]!), p["commit"])
            XCTAssertEqual(Pairing.code(p["fpI"]!, p["fpR"]!, p["nI"]!, p["nR"]!), p["code"])
        }
    }

    func testPairingLinks() throws {
        let list = try XCTUnwrap(v["links"] as? [[String: Any]])
        for l in list {
            let text = l["text"] as! String
            if let ok = l["ok"] as? [String: Any] {
                let p = try PairingLink.parse(text)
                XCTAssertEqual(p.name, ok["name"] as? String)
                XCTAssertEqual(p.id, ok["id"] as? String)
                XCTAssertEqual(p.fp, ok["fp"] as? String)
                XCTAssertEqual(p.addresses, ok["addresses"] as? [String])
                XCTAssertEqual(p.port, ok["port"] as? Int)
                XCTAssertEqual(p.token, ok["token"] as? String)
            } else {
                XCTAssertThrowsError(try PairingLink.parse(text), text) { e in
                    XCTAssertEqual(e.localizedDescription, l["error"] as? String)
                }
            }
        }
    }

    func testSdp() throws {
        let s = try XCTUnwrap(v["sdp"] as? [String: String])
        XCTAssertEqual(SDP.fingerprint(s["fpHex"]!), s["sdpFingerprint"])
        XCTAssertEqual(SDP.answer(address: "192.168.1.20", port: 1739, fp: String(repeating: "ab", count: 32), mid: "0", ufrag: "droplet+v1/ABCDEFGHIJKLMNOPQRSTUVWX"), s["answer4"])
        XCTAssertEqual(SDP.answer(address: "fe80::1", port: 1740, fp: String(repeating: "cd", count: 32), mid: "data", ufrag: "droplet+v1/abcdefghijklmnopqrstuv+/"), s["answer6"])
        XCTAssertEqual(SDP.fingerprint(fromSdp: "v=0\r\na=fingerprint:sha-256 " + SDP.fingerprint(String(repeating: "12", count: 32)) + "\r\n"), s["offerFp"])
        XCTAssertEqual(SDP.mid(fromSdp: "v=0\r\nm=application 9\r\na=mid:1\r\n"), "1")
        XCTAssertEqual(SDP.mid(fromSdp: "v=0\r\n"), "0")
        let u = SDP.randomUfrag()
        XCTAssertTrue(u.hasPrefix("droplet+v1/"))
        XCTAssertEqual(u.count, 35)
    }

    func testWebUrls() throws {
        for c in try XCTUnwrap(v["urls"] as? [[String: Any]]) {
            XCTAssertEqual(Check.webUrl(c["v"]), c["out"] as? String, "\(c["v"] ?? "nil")")
        }
    }

    func testNames() throws {
        for c in try XCTUnwrap(v["names"] as? [[String: Any]]) {
            let input = c["v"] as! String, emptyOk = c["emptyOk"] as! Bool
            if let out = c["out"] as? String {
                XCTAssertEqual(try Check.name(input, emptyOk: emptyOk), out)
            } else {
                XCTAssertThrowsError(try Check.name(input, emptyOk: emptyOk)) { e in
                    XCTAssertEqual(e.localizedDescription, c["error"] as? String)
                }
            }
        }
    }

    func testPerms() throws {
        for c in try XCTUnwrap(v["perms"] as? [[String: Any]]) {
            let got = RemotePerm.clean(c["v"])
            if let want = c["out"] as? [String: Any] {
                XCTAssertEqual(got?.paused, want["paused"] as? Bool)
                XCTAssertEqual(got?.allow, want["allow"] as? [String: Bool])
            } else {
                XCTAssertNil(got)
            }
        }
    }
}
