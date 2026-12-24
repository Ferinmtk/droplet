import XCTest
@testable import DropletKit

final class CoreTests: XCTestCase {
    func testHex() {
        XCTAssertEqual(Enc.hex([0, 15, 255]), "000fff")
        XCTAssertEqual(Enc.unhex("000fff"), Data([0, 15, 255]))
        XCTAssertNil(Enc.unhex("abc"))
        XCTAssertNil(Enc.unhex("zz"))
        XCTAssertEqual(Enc.randomHex(16).count, 32)
    }

    func testWireKeepsUtf8AndSlashes() throws {
        let s = try Wire.encode(["t": "text", "body": "é / ✓"])
        XCTAssertTrue(s.contains("é / ✓"))
        let m = try XCTUnwrap(Wire.decode(s))
        XCTAssertEqual(m["body"] as? String, "é / ✓")
        XCTAssertNil(Wire.decode("not json"))
        XCTAssertNil(Wire.decode("[1]"))
    }

    func testWireNumbersAreNotBooleans() throws {
        let m = try XCTUnwrap(Wire.decode(#"{"a":true,"b":1,"c":1.5,"d":"1"}"#))
        XCTAssertNil(Wire.int(m["a"]))
        XCTAssertEqual(Wire.bool(m["a"]), true)
        XCTAssertNil(Wire.bool(m["b"]))
        XCTAssertEqual(Wire.int(m["b"]), 1)
        XCTAssertNil(Wire.int(m["c"]))
        XCTAssertNil(Wire.int(m["d"]))
    }

    func testIdentityKeptInTheKeyStore() throws {
        let store = MemoryKeyStore()
        let a = try Identity.loadOrCreate(store)
        let b = try Identity.loadOrCreate(store)
        XCTAssertEqual(a.fp, b.fp)
        XCTAssertEqual(a.fp.count, 64)
        XCTAssertNotEqual(try Identity.loadOrCreate(MemoryKeyStore()).fp, a.fp)
    }

    func testAnnouncement() {
        let fp = String(repeating: "ab", count: 32)
        let a = Announcement.parse(["id": "9b1617aa", "fp": fp, "name": "slim", "os": "linux", "v": "1"])
        XCTAssertEqual(a?.fp, fp)
        XCTAssertEqual(a?.name, "slim")
        XCTAssertNotNil(Announcement.parse(["id": "9b1617aa", "fp": SDP.fingerprint(fp), "v": "1"]))
        XCTAssertNil(Announcement.parse(["id": "9b1617aa", "fp": "abcd", "v": "1"]))
        XCTAssertNil(Announcement.parse(["id": "xyz", "fp": fp, "v": "1"]))
        XCTAssertNil(Announcement.parse(["id": "9b1617aa", "fp": fp]))
    }

    func testPreferAddress() {
        var p = Peer(fp: "f", id: "i", name: "slim", addresses: ["10.0.0.2", "100.64.0.1"], port: 1739)
        XCTAssertFalse(p.prefer("10.0.0.2"))
        XCTAssertTrue(p.prefer("10.0.0.9"))
        XCTAssertEqual(p.addresses, ["10.0.0.9", "10.0.0.2", "100.64.0.1"])
        XCTAssertTrue(p.prefer("100.64.0.1"))
        XCTAssertEqual(p.addresses, ["100.64.0.1", "10.0.0.9", "10.0.0.2"])
        for i in 0..<10 { _ = p.prefer("10.1.0.\(i)") }
        XCTAssertEqual(p.addresses.count, 6)
    }
}
