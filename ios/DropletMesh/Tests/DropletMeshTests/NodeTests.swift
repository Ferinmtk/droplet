import XCTest
import CryptoKit
@testable import DropletMesh

/// Collects a node's events for a test to look at.
final class EventLog {
    private let lock = NSLock()
    private var events: [MeshEvent] = []

    func add(_ e: MeshEvent) {
        lock.lock(); events.append(e); lock.unlock()
        if case .log(let s) = e { print("node: \(s)") }
    }

    var all: [MeshEvent] { lock.lock(); defer { lock.unlock() }; return events }
}

func waitFor(_ what: String, timeout: TimeInterval = 20, _ cond: () -> Bool) async throws {
    let end = Date().addingTimeInterval(timeout)
    while Date() < end {
        if cond() { return }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    throw MeshError("timed out waiting for \(what)")
}

func sha256(of url: URL) -> String {
    var h = SHA256()
    let fh = try! FileHandle(forReadingFrom: url)
    defer { try? fh.close() }
    while true {
        let d = fh.readData(ofLength: 1 << 20)
        if d.isEmpty { break }
        h.update(data: d)
    }
    return Data(h.finalize()).hex
}

func randomFile(_ url: URL, megabytes: Int) {
    FileManager.default.createFile(atPath: url.path, contents: nil)
    let fh = try! FileHandle(forWritingTo: url)
    for _ in 0..<megabytes { fh.write(MeshCrypto.randomBytes(1 << 20)) }
    try? fh.close()
}

class NodeTestCase: KeychainTestCase {
    var tmp: URL!
    var nodes: [MeshNode] = []

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("dm-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDown() {
        nodes.forEach { $0.stop() }
        nodes = []
        try? FileManager.default.removeItem(at: tmp)
        super.tearDown()
    }

    func node(_ name: String, port: UInt16 = 0, maxRate: Int64 = 0) throws -> (MeshNode, EventLog) {
        let label = "dev.droplet.mesh.test.\(name).\(UUID().uuidString.prefix(8))"
        labels.append(label)
        var c = MeshConfig(directory: tmp.appendingPathComponent(name), downloads: tmp.appendingPathComponent("\(name)-downloads"),
                           deviceName: name)
        c.keychainLabel = label
        c.port = port
        c.announce = false
        c.browse = false
        c.retryEvery = 2
        c.maxRate = maxRate
        let n = try MeshNode(config: c)
        let log = EventLog()
        n.eventQueue = DispatchQueue(label: "events-\(name)")
        n.onEvent = { log.add($0) }
        nodes.append(n)
        return (n, log)
    }

    /// `b` asks `a` to pair; both show the same code and say yes.
    func pair(_ b: MeshNode, with a: MeshNode, relationAtA: Relation = .own, relationAtB: Relation = .own) async throws {
        let og = try await b.pairStart(host: "127.0.0.1", port: a.port, expect: a.fingerprint)
        let waiting = a.incomingRequests
        XCTAssertEqual(waiting.count, 1)
        XCTAssertEqual(waiting.first?.code, og.code, "both sides show the same code")
        XCTAssertEqual(waiting.first?.fp, b.fingerprint)
        b.pairConfirm(og.request, true, relation: relationAtB)
        try a.pairAnswer(waiting[0].request, accept: true, relation: relationAtA)
        let state = await b.pairResult(og.request, timeout: 20)
        XCTAssertEqual(state, .accepted)
        XCTAssertEqual(a.trust.get(b.fingerprint)?.source, .paired)
        XCTAssertEqual(b.trust.get(a.fingerprint)?.source, .paired)
    }
}

final class NodeTests: NodeTestCase {
    func testTwoPhonesPairTalkAndSendFiles() async throws {
        let (a, aLog) = try node("phone-a")
        let (b, bLog) = try node("phone-b")
        try await a.start()
        try await b.start()
        try await pair(b, with: a)

        // text, both ways
        let j1 = try b.sendText(a.fingerprint, "hello from b")
        let d1 = await b.awaitJob(j1.id, timeout: 20)
        XCTAssertEqual(d1?.state, .done, d1?.error ?? "")
        XCTAssertEqual(d1?.route, "lan")
        try await waitFor("a gets it") { a.chat.recent().contains { $0.body == "hello from b" && $0.dir == .incoming } }
        let j2 = try a.sendText(b.fingerprint, "hello from a")
        let d2 = await a.awaitJob(j2.id, timeout: 20)
        XCTAssertEqual(d2?.state, .done, d2?.error ?? "")
        XCTAssertTrue(bLog.all.contains { if case .message(let m, _) = $0 { return m.body == "hello from a" }; return false })

        // ring and clipboard
        _ = try await b.ring(a.fingerprint)
        try await waitFor("a rings") { aLog.all.contains { if case .ring = $0 { return true }; return false } }
        _ = try await a.clip(b.fingerprint, "copied on a")
        try await waitFor("b's clipboard") { bLog.all.contains { if case .clipboard(let t, _) = $0 { return t == "copied on a" }; return false } }

        // a 5 MB file each way, streamed from disk
        let f1 = tmp.appendingPathComponent("out-b.bin")
        randomFile(f1, megabytes: 5)
        let fj = try b.sendFile(a.fingerprint, f1)
        let fd = await b.awaitJob(fj.id, timeout: 60)
        XCTAssertEqual(fd?.state, .done, fd?.error ?? "")
        let saved = a.config.downloads.appendingPathComponent("out-b.bin")
        try await waitFor("a saved it") { FileManager.default.fileExists(atPath: saved.path) }
        XCTAssertEqual(sha256(of: saved), sha256(of: f1))
        let f2 = tmp.appendingPathComponent("out-a.bin")
        randomFile(f2, megabytes: 2)
        let fj2 = try a.sendFile(b.fingerprint, f2, name: "../evil/name.bin")
        let fd2 = await a.awaitJob(fj2.id, timeout: 60)
        XCTAssertEqual(fd2?.state, .done, fd2?.error ?? "")
        let saved2 = b.config.downloads.appendingPathComponent("name.bin")
        try await waitFor("b saved it") { FileManager.default.fileExists(atPath: saved2.path) }
        XCTAssertEqual(sha256(of: saved2), sha256(of: f2))

        // rename and nicknames
        XCTAssertEqual(try a.rename("phone a2"), 1)
        try await waitFor("b hears the new name") { b.trust.get(a.fingerprint)?.name == "phone a2" }
        try b.setNickname(a.fingerprint, "Brian's phone")
        XCTAssertEqual(b.trust.get(a.fingerprint)?.label, "Brian's phone")

        // unpair: both forget
        let told = try await b.unpair(a.fingerprint)
        XCTAssertTrue(told)
        try await waitFor("a forgets b") { a.trust.get(b.fingerprint) == nil }
        XCTAssertNil(b.trust.get(a.fingerprint))
    }

    func testPermissionsAndPause() async throws {
        let (a, _) = try node("own-a")
        let (b, bLog) = try node("other-b")
        try await a.start()
        try await b.start()
        // a treats b as someone else's: no clipboard either way
        try await pair(b, with: a, relationAtA: .other)
        XCTAssertEqual(a.trust.get(b.fingerprint)?.allow["clipboard"], false)
        // a's own switch stops it sending
        do {
            _ = try await a.clip(b.fingerprint, "nope")
            XCTFail("a sent the clipboard to someone else's device")
        } catch let r as Refused {
            XCTAssertTrue(r.local)
        }
        // b links to a and hears a's perm: its clipboard is refused before it's sent
        let j = try b.sendText(a.fingerprint, "hi")
        _ = await b.awaitJob(j.id, timeout: 20)
        try await waitFor("b heard a's perm") { b.remotePermission(a.fingerprint)?.allow["clipboard"] == false }
        do {
            _ = try await b.clip(a.fingerprint, "nope")
            XCTFail("sent what a said it refuses")
        } catch let r as Refused {
            XCTAssertFalse(r.local)
            XCTAssertEqual(r.text, "own-a doesn't allow the clipboard from you")
        }

        // a pauses b: b's message waits and goes on resume
        try a.setPerms(b.fingerprint, paused: true)
        try await waitFor("b heard the pause") { b.remotePermission(a.fingerprint)?.paused == true }
        let w = try b.sendText(a.fingerprint, "after the pause")
        let waiting = await b.awaitJob(w.id, timeout: 10)
        XCTAssertEqual(waiting?.state, .queued)
        XCTAssertTrue(waiting?.error?.hasPrefix("waiting:") == true, waiting?.error ?? "")
        try a.setPerms(b.fingerprint, paused: false)
        try await waitFor("delivered on resume", timeout: 30) { b.outbox.get(w.id)?.state == .done }
        XCTAssertTrue(a.chat.recent().contains { $0.body == "after the pause" })
        _ = bLog
    }

    func testCancelAFileFromTheReceiver() async throws {
        // the one that asked to pair knows where the other is, so it sends
        let (a, _) = try node("recv-a")
        let (b, _) = try node("send-b", maxRate: 1 << 20)   // slow enough to cancel part-way
        try await a.start()
        try await b.start()
        try await pair(b, with: a)
        let f = tmp.appendingPathComponent("slow.bin")
        randomFile(f, megabytes: 8)
        let job = try b.sendFile(a.fingerprint, f)
        try await waitFor("the transfer starts", timeout: 30) { a.currentTransfers.contains { $0.id == job.id && $0.state == .active && $0.done > 0 } }
        XCTAssertEqual(try a.cancel(job.id), job.id)
        try await waitFor("the sender hears", timeout: 30) { b.outbox.get(job.id)?.state == .cancelled }
        XCTAssertEqual(b.outbox.get(job.id)?.error, "recv-a cancelled it")
        try await waitFor("cancelled here", timeout: 10) { a.currentTransfers.contains { $0.id == job.id && $0.state == .cancelled } }
        let parts = (try? FileManager.default.contentsOfDirectory(atPath: a.incomingDir.path)) ?? []
        XCTAssertFalse(parts.contains { $0.contains(job.id) }, "the partial file is gone")
        XCTAssertFalse(FileManager.default.fileExists(atPath: a.config.downloads.appendingPathComponent("slow.bin").path))
    }
}
