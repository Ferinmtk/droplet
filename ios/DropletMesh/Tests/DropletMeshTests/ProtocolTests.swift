import XCTest
@testable import DropletMesh

final class PairingMathTests: XCTestCase {
    func testCodesMatchTheReference() {
        // the same vectors as the Android tests, made with the Linux agent's pairing.py
        XCTAssertEqual(PairingMath.code(initiator: String(repeating: "11", count: 32), responder: String(repeating: "22", count: 32),
                                        nonceI: String(repeating: "33", count: 32), nonceR: String(repeating: "44", count: 32)), "1916")
        XCTAssertEqual(PairingMath.code(initiator: String(repeating: "a1", count: 32), responder: String(repeating: "b2", count: 32),
                                        nonceI: String(repeating: "c3", count: 32), nonceR: String(repeating: "d4", count: 32)), "1669")
    }

    func testCommitmentIsTheHashOfTheNonceBytes() {
        XCTAssertEqual(PairingMath.commitment(String(repeating: "33", count: 32)),
                       "deb0e38ced1e41de6f92e70e80c418d2d356afaaa99e26f5939dbc7d3ef4772a")
    }

    func testTranscriptHasNoTrailingNewline() {
        let t = PairingMath.transcript(initiator: "a", responder: "b", nonceI: "c", nonceR: "d")
        XCTAssertEqual(String(data: t, encoding: .utf8), "droplet-pair-v1\na\nb\nc\nd")
    }

    func testCodeIsOrderSensitiveAndFourDigits() {
        let n1 = PairingMath.newNonce(), n2 = PairingMath.newNonce()
        XCTAssertEqual(n1.count, 64)
        let a = PairingMath.code(initiator: String(repeating: "aa", count: 32), responder: String(repeating: "bb", count: 32), nonceI: n1, nonceR: n2)
        XCTAssertEqual(a.count, 4)
        XCTAssertTrue(a.allSatisfy { $0.isNumber })
        XCTAssertEqual(a, PairingMath.code(initiator: String(repeating: "aa", count: 32), responder: String(repeating: "bb", count: 32), nonceI: n1, nonceR: n2))
    }

    func testHex() {
        XCTAssertEqual(Data([0, 1, 0xab, 0xff]).hex, "0001abff")
        XCTAssertEqual(Data(hex: "0001ABff"), Data([0, 1, 0xab, 0xff]))
        XCTAssertNil(Data(hex: "abc"))
        XCTAssertNil(Data(hex: "zz"))
        XCTAssertEqual(normalizeFingerprint(String(repeating: "AB:", count: 31) + "AB"), String(repeating: "ab", count: 32))
        XCTAssertNil(normalizeFingerprint("abcd"))
    }
}

final class PermsTests: XCTestCase {
    func testDefaults() {
        XCTAssertTrue(Perms.defaults(.own).values.allSatisfy { $0 })
        let other = Perms.defaults(.other)
        XCTAssertEqual(other["files"], true)
        XCTAssertEqual(other["chat"], true)
        XCTAssertEqual(other["ring"], true)
        XCTAssertEqual(other["clipboard"], false)
        XCTAssertEqual(other["notify"], false)
        XCTAssertEqual(other["control"], false)
        XCTAssertEqual(other["access"], false)
    }

    func testCapabilities() {
        XCTAssertEqual(Perms.capability(["t": "text"]), "chat")
        XCTAssertEqual(Perms.capability(["t": "link"]), "chat")
        XCTAssertEqual(Perms.capability(["t": "offer"]), "files")
        XCTAssertEqual(Perms.capability(["t": "clip"]), "clipboard")
        XCTAssertEqual(Perms.capability(["t": "ring-stop"]), "ring")
        XCTAssertEqual(Perms.capability(["t": "rpc", "method": "media.play"]), "control")
        XCTAssertEqual(Perms.capability(["t": "rpc", "method": "files.list"]), "access")
        XCTAssertEqual(Perms.capability(["t": "state", "kind": "media"]), "control")
        XCTAssertNil(Perms.capability(["t": "state", "kind": "battery"]))
        XCTAssertNil(Perms.capability(["t": "ping"]))
    }

    func testTheMatrix() {
        let own = PeerPerms(relation: .own)
        let other = PeerPerms(relation: .other)
        let paused = PeerPerms(relation: .own, paused: true)
        XCTAssertNil(Perms.check(own, ["t": "clip"], pausedAll: false, .incoming))
        XCTAssertEqual(Perms.check(other, ["t": "clip"], pausedAll: false, .incoming), .init(why: .denied, cap: "clipboard"))
        XCTAssertEqual(Perms.check(other, ["t": "clip"], pausedAll: false, .outgoing), .init(why: .denied, cap: "clipboard"))
        // ring is about this device only: going out, the peer decides
        var noRing = PeerPerms(relation: .own)
        noRing.allow["ring"] = false
        XCTAssertEqual(Perms.check(noRing, ["t": "ring"], pausedAll: false, .incoming), .init(why: .denied, cap: "ring"))
        XCTAssertNil(Perms.check(noRing, ["t": "ring"], pausedAll: false, .outgoing))
        XCTAssertEqual(Perms.check(paused, ["t": "text"], pausedAll: false, .incoming), .init(why: .paused, cap: "chat"))
        XCTAssertEqual(Perms.check(own, ["t": "text"], pausedAll: true, .outgoing), .init(why: .paused, cap: "chat"))
        for t in ["hello", "ack", "nack", "cancel", "rename", "unpair", "perm", "ping"] {
            XCTAssertNil(Perms.check(paused, ["t": t], pausedAll: true, .incoming), t)
        }
        XCTAssertEqual(Perms.check(nil, ["t": "text"], pausedAll: false, .incoming), .init(why: .denied, cap: "chat"))
    }

    func testRemoteHints() {
        let r = Perms.parseRemote(["paused": false, "allow": ["clipboard": false, "files": true, "bogus": true]])
        XCTAssertEqual(r, RemotePerm(paused: false, allow: ["clipboard": false, "files": true]))
        XCTAssertEqual(Perms.remoteRefuses(r, "clipboard"), .denied)
        XCTAssertNil(Perms.remoteRefuses(r, "files"))
        XCTAssertNil(Perms.parseRemote(nil))
        XCTAssertEqual(Perms.remoteRefuses(RemotePerm(paused: true, allow: [:]), "files"), .paused)
        let view = Perms.remoteView(PeerPerms(relation: .other), pausedAll: true)
        XCTAssertEqual(view["paused"] as? Bool, true)
        XCTAssertEqual((view["allow"] as? [String: Bool])?["clipboard"], false)
    }

    func testTexts() {
        XCTAssertEqual(Perms.refusalText("t15", .denied, "clipboard"), "t15 doesn't allow the clipboard from you")
        XCTAssertEqual(Perms.refusalText("t15", .paused, "chat"), "t15 paused sharing with you")
        XCTAssertEqual(Perms.localText("t15", .denied, "chat", pausedAll: false), "Messages with t15 is switched off here")
    }
}

final class NamesTests: XCTestCase {
    func testNames() throws {
        XCTAssertEqual(try Names.check("  my   iPhone \n"), "my iPhone")
        XCTAssertThrowsError(try Names.check(""))
        XCTAssertThrowsError(try Names.check("a\u{200B}b"))
        XCTAssertThrowsError(try Names.check("a\u{0007}b"))
        XCTAssertThrowsError(try Names.check(String(repeating: "x", count: 41)))
        XCTAssertEqual(try Names.check("", emptyOK: true), "")
        XCTAssertEqual(Names.clean("  a\u{0007}b  c "), "ab c")
        XCTAssertEqual(Names.clean(nil, fallback: "x"), "x")
        XCTAssertEqual(Names.cleanCaps("media, input,bad cap,,notify"), ["input", "media", "notify"])
    }

    func testFileNames() {
        XCTAssertEqual(Names.safeFileName("../../etc/passwd"), "passwd")
        XCTAssertEqual(Names.safeFileName("C:\\x\\..\\.hidden"), "hidden")
        XCTAssertEqual(Names.safeFileName("a<b>c?.txt"), "abc.txt")
        XCTAssertEqual(Names.safeFileName(""), "file")
        XCTAssertEqual(Names.safeFileName("..."), "file")
        let long = Names.safeFileName(String(repeating: "é", count: 150) + ".jpeg")
        XCTAssertLessThanOrEqual(long.utf8.count, 200)
        XCTAssertTrue(long.hasSuffix(".jpeg"))
    }

    func testLinks() {
        XCTAssertEqual(try Names.checkURL(" https://example.com/a?b=1 "), "https://example.com/a?b=1")
        XCTAssertNoThrow(try Names.checkURL("HTTP://example.com"))
        for bad in ["javascript:alert(1)", "file:///etc/passwd", "data:text/html,x", "https://", "https://a b.com",
                    "https://ex\u{202E}ample.com", "intent://x", ""] {
            XCTAssertThrowsError(try Names.checkURL(bad), bad)
        }
        XCTAssertThrowsError(try Names.checkURL("https://e.com/" + String(repeating: "a", count: 2048)))
        XCTAssertEqual(Names.onlyURL(" https://example.com "), "https://example.com")
        XCTAssertNil(Names.onlyURL("see https://example.com"))
    }
}

final class HTTPTests: XCTestCase {
    func testRequestHead() {
        let h = HTTPHead.parseRequest(Data("POST /mesh/pair?x=1 HTTP/1.1\r\nContent-Length: 12\r\nHost: x\r\n\r\n".utf8))
        XCTAssertEqual(h?.method, "POST")
        XCTAssertEqual(h?.path, "/mesh/pair")
        XCTAssertEqual(h?["content-length"], "12")
        XCTAssertEqual(h?["host"], "x", "the last header keeps its value")
        XCTAssertNil(HTTPHead.parseRequest(Data("GET /\r\n\r\n".utf8)))
        XCTAssertNil(HTTPHead.parseRequest(Data("GET / HTTP/1.1\r\nBad header\r\n\r\n".utf8)))
        XCTAssertNil(HTTPHead.parseRequest(Data("GET / HTTP/1.1\r\n Folded: x\r\n\r\n".utf8)))
    }

    func testResponseHead() {
        let h = HTTPHead.parseResponse(Data("HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 5-9/10\r\n\r\n".utf8))
        XCTAssertEqual(h?.status, 206)
        let r = ByteRange.parseContentRange(h?["Content-Range"])
        XCTAssertEqual(r?.0, 5)
        XCTAssertEqual(r?.1, 9)
        XCTAssertEqual(r?.2, 10)
        let out = HTTPHead.jsonResponse(404, ["error": "not found"], close: true)
        XCTAssertTrue(String(data: out, encoding: .utf8)!.hasPrefix("HTTP/1.1 404 Not Found\r\n"))
    }

    func testRanges() {
        XCTAssertEqual(ByteRange.parse(nil, size: 10), .whole)
        XCTAssertEqual(ByteRange.parse("bytes=5-", size: 10), .range(5, 9))
        XCTAssertEqual(ByteRange.parse("bytes=2-4", size: 10), .range(2, 4))
        XCTAssertEqual(ByteRange.parse("bytes=2-400", size: 10), .range(2, 9))
        XCTAssertEqual(ByteRange.parse("bytes=-3", size: 10), .range(7, 9))
        XCTAssertEqual(ByteRange.parse("bytes=-30", size: 10), .range(0, 9))
        XCTAssertEqual(ByteRange.parse("bytes=10-", size: 10), .unsatisfiable)
        XCTAssertEqual(ByteRange.parse("bytes=5-2", size: 10), .unsatisfiable)
        XCTAssertEqual(ByteRange.parse("bytes=-0", size: 10), .unsatisfiable)
        XCTAssertEqual(ByteRange.parse("bytes=1-2,4-5", size: 10), .whole)
        XCTAssertEqual(ByteRange.parse("items=1-2", size: 10), .whole)
    }
}

final class WebSocketTests: XCTestCase {
    func testAcceptKey() {
        XCTAssertEqual(WebSocket.acceptKey("dGhlIHNhbXBsZSBub25jZQ=="), "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
    }

    func testRoundTripsEverySize() throws {
        for n in [0, 1, 125, 126, 1000, 65535, 65536, 200_000] {
            let payload = MeshCrypto.randomBytes(n)
            for mask in [true, false] {
                var p = WebSocket.Parser(expectMasked: mask)
                let wire = WebSocket.encode(.init(opcode: .binary, payload: payload), mask: mask)
                // a byte at a time at the edges, the rest at once
                p.append(wire.prefix(1))
                XCTAssertNil(try p.next())
                p.append(wire.dropFirst())
                let f = try p.next()
                XCTAssertEqual(f?.payload, payload, "\(n) \(mask)")
                XCTAssertEqual(f?.opcode, WebSocket.Opcode.binary.rawValue)
                XCTAssertNil(try p.next())
            }
        }
    }

    func testMaskingRules() {
        var server = WebSocket.Parser(expectMasked: true)
        server.append(WebSocket.text("hi", mask: false))
        XCTAssertThrowsError(try server.next())
        var client = WebSocket.Parser(expectMasked: false)
        client.append(WebSocket.text("hi", mask: true))
        XCTAssertThrowsError(try client.next())
    }

    func testTooLarge() {
        var p = WebSocket.Parser(expectMasked: false, maxPayload: 100)
        p.append(WebSocket.encode(.init(opcode: .text, payload: Data(count: 101)), mask: false))
        XCTAssertThrowsError(try p.next())
    }

    func testFragmentsAndControl() throws {
        var a = WebSocket.Assembler()
        XCTAssertNil(try a.take(.init(fin: false, opcode: .text, payload: Data("{\"t\":".utf8))))
        XCTAssertEqual(try a.take(.init(fin: true, opcode: .ping, payload: Data("x".utf8))), .ping(Data("x".utf8)))
        XCTAssertEqual(try a.take(.init(fin: true, opcode: .continuation, payload: Data("1}".utf8))), .text("{\"t\":1}"))
        var p = WebSocket.Parser(expectMasked: true)
        p.append(WebSocket.close(code: 1000, reason: "bye", mask: true))
        let f = try p.next()!
        XCTAssertEqual(try a.take(f), .close(1000, "bye"))
    }
}
