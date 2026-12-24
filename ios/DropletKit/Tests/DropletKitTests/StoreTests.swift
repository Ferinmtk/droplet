import XCTest
@testable import DropletKit

final class StoreTests: XCTestCase {
    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("store-\(UUID().uuidString)")
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    func make() -> Store { Store(root: dir.appendingPathComponent("db"), receivedDir: dir.appendingPathComponent("Received")) }

    func testPeersMessagesAndSettingsSurviveARestart() {
        let s = make()
        s.put(Peer(fp: "b", id: "1", name: "slim", addresses: ["10.0.0.2"], port: 1739))
        s.put(Peer(fp: "a", id: "2", name: "Redmi", nickname: "Phone", addresses: ["10.0.0.3"], port: 1740, paused: true))
        s.put(ChatMessage(id: "m2", fp: "b", dir: "in", body: "second", ts: 2))
        s.put(ChatMessage(id: "m1", fp: "b", dir: "out", body: "first", ts: 1))
        s.set("name", "Ferrin's iPhone")
        let t = make()
        XCTAssertEqual(t.peers.map(\.shown), ["Phone", "slim"])
        XCTAssertEqual(t.peer("a")?.paused, true)
        XCTAssertEqual(t.messages(for: "b").map(\.body), ["first", "second"])
        XCTAssertEqual(t.setting("name"), "Ferrin's iPhone")
        t.remove(peer: "b")
        XCTAssertNil(make().peer("b"))
        XCTAssertTrue(make().messages(for: "b").isEmpty)
    }

    func testKeepMovesTheFileUnderASafeUniqueName() throws {
        let s = make()
        func temp(_ text: String) throws -> URL {
            let u = dir.appendingPathComponent(UUID().uuidString)
            try Data(text.utf8).write(to: u)
            return u
        }
        let a = try s.keep(try temp("one"), id: "1", fp: "b", name: "../../photo.jpg", size: 3, mime: "image/jpeg")
        XCTAssertEqual(a.stored, "_.._photo.jpg")
        let b = try s.keep(try temp("two"), id: "2", fp: "b", name: "_.._photo.jpg", size: 3, mime: "image/jpeg")
        XCTAssertEqual(b.stored, "_.._photo (2).jpg")
        XCTAssertEqual(try String(contentsOf: s.url(of: b)), "two")
        // the same id again: kept once
        let again = try s.keep(try temp("one"), id: "1", fp: "b", name: "x", size: 3, mime: "")
        XCTAssertEqual(again.stored, a.stored)
        XCTAssertEqual(make().files(for: "b").count, 2)
        s.delete(file: "1")
        XCTAssertFalse(FileManager.default.fileExists(atPath: s.url(of: a).path))
    }

    func testSafeName() {
        XCTAssertEqual(Store.safeName(".hidden"), "hidden")
        XCTAssertEqual(Store.safeName("  "), "file")
        XCTAssertEqual(Store.safeName("a/b\\c:d"), "a_b_c_d")
        let long = Store.safeName(String(repeating: "x", count: 300) + ".pdf")
        XCTAssertEqual(long.count, 120)
        XCTAssertTrue(long.hasSuffix(".pdf"))
    }
}
