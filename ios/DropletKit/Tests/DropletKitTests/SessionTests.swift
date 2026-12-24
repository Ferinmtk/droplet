import XCTest
import CryptoKit
@testable import DropletKit

/// A data channel whose other end is `FakeDevice`, in the same process.
final class FakeChannel: DataChannel, @unchecked Sendable {
    let events: AsyncStream<ChannelEvent>
    let cont: AsyncStream<ChannelEvent>.Continuation
    var onSend: ((ChannelEvent) -> Void)?
    private(set) var isOpen = true
    var bufferedAmount: UInt64 = 0

    init() {
        var c: AsyncStream<ChannelEvent>.Continuation!
        events = AsyncStream { c = $0 }
        cont = c
    }

    func send(text: String) -> Bool { guard isOpen else { return false }; onSend?(.text(text)); return true }
    func send(binary: Data) -> Bool { guard isOpen else { return false }; onSend?(.binary(binary)); return true }
    func close() {
        guard isOpen else { return }
        isOpen = false
        cont.yield(.closed)
        cont.finish()
    }
}

/// The other device's side of docs/iphone.md §3, enough to test the app against: it checks
/// the auth proof and the pairing commitment and signature as the agent does.
final class FakeDevice: @unchecked Sendable {
    let fp = String(repeating: "ab", count: 32)
    let name = "slim"
    let nonce = Enc.randomHex(16)
    let browserDtlsFp = String(repeating: "cd", count: 32)
    let channel = FakeChannel()
    let lock = NSLock()
    var knows = true
    var perm: Message = ["paused": false, "allow": ["clipboard": true]]
    var features = ["cancel", "link", "rename"]
    var helloFp: String?
    var answerAcks = true
    var received: [Message] = []
    var binary: [Data] = []
    var commit = ""
    var nR = Enc.randomHex(32)
    var code: String?
    var authOk = false

    init() {
        channel.onSend = { [unowned self] e in self.got(e) }
    }

    func push(_ m: Message) { channel.cont.yield(.text(try! Wire.encode(m))) }
    func push(binary d: Data) { channel.cont.yield(.binary(d)) }

    var opened: OpenedChannel { OpenedChannel(channel: channel, localFp: browserDtlsFp, address: "192.168.1.20") }

    func hello() {
        push(["t": "server-hello", "v": 1, "id": "9b1617", "name": name, "os": "linux", "fp": helloFp ?? fp, "nonce": nonce])
    }

    func all(_ t: String) -> [Message] { lock.lock(); defer { lock.unlock() }; return received.filter { $0["t"] as? String == t } }

    private func got(_ e: ChannelEvent) {
        switch e {
        case .binary(let d): lock.lock(); binary.append(d); lock.unlock()
        case .closed: break
        case .text(let s):
            let m = Wire.decode(s)!
            lock.lock(); received.append(m); lock.unlock()
            reply(m)
        }
    }

    private func verify(_ keyB64: String, _ sigB64: String, _ text: String) -> (Bool, String) {
        guard let der = Data(base64Encoded: keyB64), let key = try? P256.Signing.PublicKey(derRepresentation: der),
              let raw = Data(base64Encoded: sigB64), let sig = try? P256.Signing.ECDSASignature(rawRepresentation: raw) else { return (false, "") }
        return (key.isValidSignature(sig, for: Data(text.utf8)), Enc.hex(Enc.sha256(der)))
    }

    private var pairKey = ""

    private func reply(_ m: Message) {
        switch m["t"] as? String {
        case "auth":
            let key = m["key"] as! String
            let fpK = Enc.hex(Enc.sha256(Data(base64Encoded: key)!))
            let (ok, _) = verify(key, m["sig"] as! String, Pairing.authTranscript(fpK, fp, browserDtlsFp, nonce))
            if !knows { push(["t": "auth-failed", "error": "not paired", "paired": false]); return }
            if !ok { push(["t": "auth-failed", "error": "bad proof", "paired": true]); return }
            authOk = true
            push(["t": "welcome", "v": 1, "id": "9b1617", "name": name, "os": "linux", "caps": [String](), "perm": perm, "features": features])
        case "pair":
            pairKey = m["key"] as! String
            commit = m["commit"] as! String
            push(["t": "pair-nonce", "request": "r1", "nonce": nR])
        case "pair-confirm":
            let nC = m["nonce"] as! String
            guard Pairing.commitment(nC) == commit else { push(["t": "pair-failed", "error": "commitment"]); return }
            let fpK = Enc.hex(Enc.sha256(Data(base64Encoded: pairKey)!))
            let (ok, _) = verify(pairKey, m["sig"] as! String, Pairing.pairTranscript(fpK, fp, nC, nR))
            guard ok else { push(["t": "pair-failed", "error": "signature"]); return }
            code = Pairing.code(fpK, fp, nC, nR)
            push(["t": "pair-state", "state": "waiting"])
        case "text", "clip", "link":
            if answerAcks { push(["t": "ack", "id": m["id"] as! String]) }
        case "file-end":
            if answerAcks { push(["t": "ack", "id": m["id"] as! String]) }
        default: break
        }
    }
}

final class SessionTests: XCTestCase {
    let me = try! Identity.loadOrCreate(MemoryKeyStore())
    var dir: URL!

    override func setUp() {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("session-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDown() { try? FileManager.default.removeItem(at: dir) }

    struct NoConnector: Connector {
        func connect(address: String, port: Int, fp: String, timeout: TimeInterval) async throws -> OpenedChannel { throw ConnectError("no") }
    }

    func session(_ dev: FakeDevice) -> Session {
        Session(peer: PeerTarget(fp: dev.fp, name: "slim", addresses: ["192.168.1.20"], port: 1739), identity: me, myName: "iPhone", connector: NoConnector(), tempDir: dir)
    }

    func connected(_ dev: FakeDevice) async throws -> Session {
        let s = session(dev)
        dev.hello()
        try await s.attach(dev.opened)
        return s
    }

    func next(_ s: Session, _ match: (SessionEvent) -> Bool) async -> SessionEvent? {
        for await e in s.events where match(e) { return e }
        return nil
    }

    func testAuthIsBoundToTheDtlsSession() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        XCTAssertTrue(dev.authOk)
        let ready = await s.ready
        XCTAssertTrue(ready)
        let features = await s.features
        XCTAssertEqual(features, ["cancel", "link", "rename"])
        let remote = await s.remote
        XCTAssertEqual(remote, RemotePerm(paused: false, allow: ["clipboard": true]))
        let auth = dev.all("auth")[0]
        XCTAssertEqual(auth["key"] as? String, me.spkiB64)
        XCTAssertEqual(auth["features"] as? [String], Session.features)
    }

    func testADeviceThatForgotUsSaysPairAgain() async throws {
        let dev = FakeDevice()
        dev.knows = false
        let s = try await connected(dev)
        do { try await s.auth(); XCTFail() } catch let e as SessionError {
            XCTAssertTrue(e.unpaired)
            XCTAssertEqual(e.message, "That device doesn't know this iPhone any more: pair again.")
        }
        let closed = await s.closed
        XCTAssertTrue(closed)
    }

    func testAnotherDeviceIsRefused() async throws {
        let dev = FakeDevice()
        dev.helloFp = String(repeating: "ee", count: 32)
        let s = session(dev)
        dev.hello()
        do { try await s.attach(dev.opened); XCTFail() } catch {
            XCTAssertEqual(error.localizedDescription, "That isn't the device you paired with.")
        }
    }

    func testPairingShowsTheSameCodeAsTheDevice() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        let code = try await s.pair(token: "tok")
        XCTAssertEqual(code, dev.code)
        XCTAssertEqual(code.count, 4)
        let pair = dev.all("pair")[0]
        XCTAssertEqual(pair["os"] as? String, "ios")
        XCTAssertEqual(pair["token"] as? String, "tok")
        dev.push(["t": "pair-state", "state": "waiting"])
        dev.push(["t": "pair-state", "state": "accepted"])
        let state = try await s.answer()
        XCTAssertEqual(state, "accepted")
        try await s.auth()
        XCTAssertTrue(dev.authOk)
    }

    func testMessagesBothWays() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        _ = try await s.sendText("hello ✓")
        XCTAssertEqual(dev.all("text")[0]["body"] as? String, "hello ✓")
        dev.push(["t": "text", "id": "m1", "body": "hi there", "ts": 1700000000.5])
        guard case .text(let id, let body, let ts)? = await next(s, { if case .text = $0 { return true }; return false }) else { return XCTFail() }
        XCTAssertEqual(id, "m1")
        XCTAssertEqual(body, "hi there")
        XCTAssertEqual(ts, 1700000000.5)
        XCTAssertEqual(dev.all("ack").last?["id"] as? String, "m1")
        // a link: sent as one; a bad one from the device is refused
        let how = try await s.sendLink(" https://example.com/x ")
        XCTAssertEqual(how, "link")
        XCTAssertEqual(dev.all("link")[0]["url"] as? String, "https://example.com/x")
        dev.push(["t": "link", "id": "l1", "url": "javascript:alert(1)"])
        dev.push(["t": "ping"])
        dev.push(["t": "text", "id": "m2", "body": "after"])
        _ = await next(s, { if case .text = $0 { return true }; return false })
        XCTAssertEqual(dev.all("nack").last?["id"] as? String, "l1")
        XCTAssertEqual(dev.all("pong").count, 1)
    }

    func testLinkToAnOlderDeviceGoesAsAMessage() async throws {
        let dev = FakeDevice()
        dev.features = []
        let s = try await connected(dev)
        try await s.auth()
        let how = try await s.sendLink("https://example.com")
        XCTAssertEqual(how, "message")
        XCTAssertEqual(dev.all("text")[0]["body"] as? String, "https://example.com")
    }

    func testAnUnansweredMessageFails() async throws {
        let dev = FakeDevice()
        dev.answerAcks = false
        let s = try await connected(dev)
        try await s.auth()
        dev.push(["t": "nack", "id": "nobody"])
        let t = Task { try await s.sendText("x") }
        try await Task.sleep(nanoseconds: 200_000_000)
        let id = dev.all("text")[0]["id"] as! String
        dev.push(["t": "nack", "id": id, "error": "disk full"])
        do { _ = try await t.value; XCTFail() } catch { XCTAssertEqual(error.localizedDescription, "disk full") }
    }

    func testSendingAFileIsFramedAndStreamed() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        var bytes = Data(count: 40_000)
        for i in 0..<bytes.count { bytes[i] = UInt8(i % 251) }
        let url = dir.appendingPathComponent("a.bin")
        try bytes.write(to: url)
        let id = try await s.sendFile(url: url, name: "a.bin", mime: "")
        let head = dev.all("file")[0]
        XCTAssertEqual(head["id"] as? String, id)
        XCTAssertEqual(head["size"] as? Int, 40_000)
        XCTAssertEqual(head["mime"] as? String, "application/octet-stream")
        XCTAssertEqual(dev.binary.count, 3)                 // 16 KB, 16 KB, the rest
        XCTAssertTrue(dev.binary.allSatisfy { Enc.hex($0.prefix(8)) == String(id.prefix(16)) })
        XCTAssertTrue(dev.binary.allSatisfy { $0.count <= 8 + 16 * 1024 })
        XCTAssertEqual(Data(dev.binary.map { $0.dropFirst(8) }.joined()), bytes)
        XCTAssertEqual(dev.all("file-end")[0]["id"] as? String, id)
    }

    func testReceivingAFileIsKeptThenAcknowledged() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        let keptDir = dir.appendingPathComponent("kept")
        try FileManager.default.createDirectory(at: keptDir, withIntermediateDirectories: true)
        await s.setKeepFile { f in
            try FileManager.default.moveItem(at: f.url, to: keptDir.appendingPathComponent(f.name))
        }
        let id = Enc.randomHex(16)
        let prefix = Enc.unhex(String(id.prefix(16)))!
        dev.push(["t": "file", "id": id, "name": "photo.jpg", "size": 20_000, "mime": "image/jpeg"])
        dev.push(binary: prefix + Data(repeating: 1, count: 16_384))
        dev.push(binary: prefix + Data(repeating: 2, count: 20_000 - 16_384))
        dev.push(["t": "file-end", "id": id])
        guard case .fileReceived(let rid, let name, let size)? = await next(s, { if case .fileReceived = $0 { return true }; return false }) else { return XCTFail() }
        XCTAssertEqual(rid, id)
        XCTAssertEqual(name, "photo.jpg")
        XCTAssertEqual(size, 20_000)
        let kept = try Data(contentsOf: keptDir.appendingPathComponent("photo.jpg"))
        XCTAssertEqual(kept.count, 20_000)
        XCTAssertEqual(kept.last, 2)
        XCTAssertEqual(dev.all("ack").last?["id"] as? String, id)

        // fewer bytes than it said: refused
        let id2 = Enc.randomHex(16)
        dev.push(["t": "file", "id": id2, "name": "b", "size": 10, "mime": "x"])
        dev.push(binary: Enc.unhex(String(id2.prefix(16)))! + Data(repeating: 1, count: 4))
        dev.push(["t": "file-end", "id": id2])
        dev.push(["t": "text", "id": "after", "body": "x"])
        _ = await next(s, { if case .text = $0 { return true }; return false })
        XCTAssertEqual(dev.all("nack").last?["error"] as? String, "got 4 of 10 bytes")
    }

    func testAFileTooBigForTheFreeSpaceIsRefused() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        await s.setFreeSpace { 100 }
        let id = Enc.randomHex(16)
        dev.push(["t": "file", "id": id, "name": "big", "size": 1000, "mime": "x"])
        dev.push(["t": "text", "id": "after", "body": "x"])
        _ = await next(s, { if case .text = $0 { return true }; return false })
        XCTAssertEqual(dev.all("nack").last?["id"] as? String, id)
    }

    func testCancellingAnIncomingFile() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        let id = Enc.randomHex(16)
        dev.push(["t": "file", "id": id, "name": "c", "size": 100, "mime": "x"])
        _ = await next(s, { if case .fileStart = $0 { return true }; return false })
        let done = await s.cancel(id)
        XCTAssertTrue(done)
        XCTAssertEqual(dev.all("cancel").last?["id"] as? String, id)
    }

    func testPauseHereRefusesAndTellsTheDevice() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        await s.setPaused(true)
        let perm = dev.all("perm").last
        XCTAssertEqual(perm?["paused"] as? Bool, true)
        dev.push(["t": "text", "id": "m9", "body": "while paused"])
        dev.push(["t": "file", "id": Enc.randomHex(16), "name": "f", "size": 3])
        _ = await next(s, { if case .refusedFile = $0 { return true }; return false })
        let refused = dev.all("refused")
        XCTAssertEqual(refused.first?["re"] as? String, "text")
        XCTAssertEqual(refused.first?["id"] as? String, "m9")
        XCTAssertEqual(refused.first?["why"] as? String, "paused")
        XCTAssertEqual(refused.first?["error"] as? String, "iPhone paused sharing with you")
        do { _ = try await s.sendText("x"); XCTFail() } catch let e as SessionError { XCTAssertTrue(e.paused) }
        await s.setPaused(false)
        XCTAssertEqual(dev.all("perm").last?["paused"] as? Bool, false)
        _ = try await s.sendText("back")
    }

    func testTheDevicesOwnSettingsGreyThingsOut() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        dev.push(["t": "perm", "paused": false, "allow": ["clipboard": false]])
        _ = await next(s, { if case .perm = $0 { return true }; return false })
        let why = await s.refuses("clipboard")
        XCTAssertEqual(why, "denied")
        do { _ = try await s.sendClip("secret"); XCTFail() } catch {
            XCTAssertEqual(error.localizedDescription, "slim doesn't allow the clipboard from this iPhone.")
        }
        dev.push(["t": "perm", "paused": true, "allow": [String: Bool]()])
        _ = await next(s, { if case .perm = $0 { return true }; return false })
        do { _ = try await s.sendText("x"); XCTFail() } catch let e as SessionError {
            XCTAssertTrue(e.paused)
            XCTAssertEqual(e.message, "slim paused sharing with this iPhone.")
        }
    }

    func testAClipTooBigForAFrameIsRefusedBeforeSending() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        do { _ = try await s.sendClip(String(repeating: "x", count: 300_000)); XCTFail() } catch {
            XCTAssertEqual(error.localizedDescription, "It's too long to send (256 KB at most).")
        }
        _ = try await s.sendClip("fine")
        XCTAssertEqual(dev.all("clip").count, 1)
    }

    func testRenameRingClipAndUnpairFromTheDevice() async throws {
        let dev = FakeDevice()
        let s = try await connected(dev)
        try await s.auth()
        dev.push(["t": "rename", "name": "  new   name "])
        dev.push(["t": "ring"])
        dev.push(["t": "clip", "text": "copied"])
        dev.push(["t": "unpair"])
        var seen: [String] = []
        for await e in s.events {
            switch e {
            case .rename(let n): seen.append("rename:\(n)")
            case .ring: seen.append("ring")
            case .clip(let t): seen.append("clip:\(t)")
            case .unpair: seen.append("unpair")
            default: break
            }
            if seen.count == 4 { break }
        }
        XCTAssertEqual(seen, ["rename:new name", "ring", "clip:copied", "unpair"])
        await s.sendRename("Mine")
        XCTAssertEqual(dev.all("rename").last?["name"] as? String, "Mine")
    }

    func testClosingEndsEverythingWaiting() async throws {
        let dev = FakeDevice()
        dev.answerAcks = false
        let s = try await connected(dev)
        try await s.auth()
        let t = Task { try await s.sendText("x") }
        try await Task.sleep(nanoseconds: 100_000_000)
        dev.channel.close()
        do { _ = try await t.value; XCTFail() } catch { XCTAssertEqual(error.localizedDescription, "the connection closed") }
        let closed = await s.closed
        XCTAssertTrue(closed)
    }
}
