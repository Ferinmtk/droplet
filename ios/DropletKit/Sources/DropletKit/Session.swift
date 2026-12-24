import Foundation

/// The device a session talks to: what the QR code said, kept in the store.
public struct PeerTarget: Sendable, Equatable {
    public var fp: String
    public var name: String
    public var addresses: [String]
    public var port: Int
    public init(fp: String, name: String, addresses: [String], port: Int) {
        self.fp = fp
        self.name = name
        self.addresses = addresses
        self.port = port
    }
}

/// A file that has fully arrived, in a temporary file, for the app to keep.
public struct IncomingFile: Sendable {
    public let id: String
    public let name: String
    public let size: Int64
    public let mime: String
    public let url: URL
}

public enum SessionEvent: Sendable {
    case ready(features: [String], remote: RemotePerm?)
    case perm(RemotePerm?)
    case text(id: String, body: String, ts: Double)
    case link(id: String, url: String, ts: Double)
    case fileStart(id: String, name: String, size: Int64)
    case fileProgress(id: String, name: String, got: Int64, size: Int64)
    case fileCancelled(id: String, name: String, here: Bool)
    /// kept by `keepFile` and acknowledged
    case fileReceived(id: String, name: String, size: Int64)
    /// a file that came while this iPhone paused the device: not taken
    case refusedFile(id: String, name: String, size: Int64)
    /// the other device didn't take something (it's paused)
    case refused(re: String, why: String?, error: String?)
    case rename(String)
    case ring
    case clip(String)
    case unpair
    case closed
}

public struct SessionError: LocalizedError, Sendable {
    public let message: String
    public var paused = false
    public var cancelled = false
    /// the other device doesn't know this iPhone any more
    public var unpaired = false
    public init(_ message: String, paused: Bool = false, cancelled: Bool = false, unpaired: Bool = false) {
        self.message = message
        self.paused = paused
        self.cancelled = cancelled
        self.unpaired = unpaired
    }
    public var errorDescription: String? { message }
}

/// One connection to a device: who we are, pairing, then messages and files.
/// A port of site/app/proto.js; the wire protocol is docs/iphone.md §3.
public actor Session {
    public static let chunk = 16 * 1024
    public static let high: UInt64 = 1024 * 1024
    public static let low: UInt64 = 256 * 1024
    /// what this app understands besides v1 (docs/mesh.md §9.11), told in its auth
    public static let features = ["cancel", "link", "rename"]
    /// the capability each message needs (docs/mesh.md §9.9)
    static let caps = ["text": "chat", "link": "chat", "file": "files", "file-end": "files", "clip": "clipboard", "ring": "ring", "ring-stop": "ring"]
    static let nouns = ["files": "files", "chat": "messages", "clipboard": "the clipboard", "ring": "ringing"]
    /// what may be waited for with `expect`: kept a moment if it comes first
    static let expectable: Set<String> = ["server-hello", "welcome", "auth-failed", "pair-nonce", "pair-failed", "pair-state"]

    public let peer: PeerTarget
    public let identity: Identity
    public private(set) var myName: String
    let connector: Connector

    public private(set) var channel: DataChannel?
    public private(set) var localFp: String?
    public private(set) var address: String?
    public private(set) var hello: Message?
    public private(set) var helloName: String?
    public private(set) var ready = false
    public private(set) var closed = false
    /// how the device treats this iPhone, as it said: a hint for the screens
    public private(set) var remote: RemotePerm?
    /// this iPhone paused sharing with the device: nothing goes, nothing is taken
    public private(set) var paused = false
    /// what the device understands besides v1 (its welcome)
    public private(set) var features: [String] = []

    /// Keeps a file that has arrived (moves it out of its temporary place). The file is
    /// acknowledged only once this returns.
    public var keepFile: (@Sendable (IncomingFile) async throws -> Void)?
    /// Free bytes for incoming files; nil if unknown.
    public var freeSpace: (@Sendable () -> Int64?)?

    public nonisolated let events: AsyncStream<SessionEvent>
    nonisolated let emitter: AsyncStream<SessionEvent>.Continuation

    private struct Expect {
        let id: Int
        let types: [String]
        let cont: CheckedContinuation<Message, Error>
    }
    private var expects: [Expect] = []
    private var backlog: [Message] = []
    private var nextId = 0

    struct AckResult: Sendable {
        var ok: Bool
        var error: String?
        var paused = false
        var cancelled = false
    }
    private var ackPending: Set<String> = []
    private var ackDone: [String: AckResult] = [:]
    private var ackWaiters: [String: CheckedContinuation<AckResult, Never>] = [:]

    private struct Incoming {
        let id: String
        let name: String
        let size: Int64
        let mime: String
        let url: URL
        let handle: FileHandle
        var got: Int64 = 0
    }
    private var incoming: [String: Incoming] = [:]   // 16-hex id prefix → file
    private var sending: String?
    private var stop: [String: String] = [:]
    private var sendBusy = false
    private var sendQueue: [CheckedContinuation<Void, Never>] = []
    private var refusedAt: [String: Date] = [:]
    private var reader: Task<Void, Never>?
    let tempDir: URL

    public init(peer: PeerTarget, identity: Identity, myName: String, connector: Connector, tempDir: URL? = nil) {
        self.peer = peer
        self.identity = identity
        self.myName = myName
        self.connector = connector
        self.tempDir = tempDir ?? FileManager.default.temporaryDirectory
        var c: AsyncStream<SessionEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        emitter = c
    }

    public func setKeepFile(_ f: (@Sendable (IncomingFile) async throws -> Void)?) { keepFile = f }
    public func setFreeSpace(_ f: (@Sendable () -> Int64?)?) { freeSpace = f }

    var otherName: String { helloName ?? "The other device" }

    // MARK: connecting

    /// Connects to the first address that answers and reads the device's hello.
    public func open() async throws {
        let opened = try await connector.connectAny(addresses: peer.addresses, port: peer.port, fp: peer.fp)
        try await attach(opened)
    }

    /// For tests and for a channel opened elsewhere.
    public func attach(_ opened: OpenedChannel) async throws {
        channel = opened.channel
        localFp = opened.localFp
        address = opened.address
        let ch = opened.channel
        reader = Task { [weak self] in
            for await e in ch.events {
                guard let self else { return }
                await self.handle(e)
            }
            await self?.close()
        }
        let h = try await expect(["server-hello"], timeout: 8)
        hello = h
        helloName = Wire.string(h["name"])
        // DTLS already pinned this; the device says it too
        if Wire.string(h["fp"]) != peer.fp {
            close()
            throw SessionError("That isn't the device you paired with.")
        }
    }

    /// A paired device: prove who we are, bound to this DTLS session.
    @discardableResult
    public func auth() async throws -> Message {
        guard let h = hello, let lfp = localFp else { throw SessionError("Not connected.") }
        let sig = try identity.sign(Pairing.authTranscript(identity.fp, peer.fp, lfp, Wire.string(h["nonce"]) ?? ""))
        try send(["t": "auth", "v": 1, "key": identity.spkiB64, "name": myName, "sig": sig, "features": Session.features])
        let m = try await expect(["welcome", "auth-failed"], timeout: 10)
        if Wire.string(m["t"]) != "welcome" {
            let pairedThere = Wire.bool(m["paired"]) == true
            close()
            throw SessionError(pairedThere ? "The other device didn't accept this iPhone's proof."
                               : "That device doesn't know this iPhone any more: pair again.", unpaired: !pairedThere)
        }
        ready = true
        backlog.removeAll()
        features = Wire.strings(m["features"])
        remote = RemotePerm.clean(m["perm"])
        emitter.yield(.ready(features: features, remote: remote))
        if paused { try? send(["t": "perm", "paused": true, "allow": [String: Bool]()]) }
        return m
    }

    /// Pairing, steps 1 and 2: returns the code to show. Then `answer()` waits for the device's owner.
    public func pair(token: String) async throws -> String {
        let nI = Enc.randomHex(32)
        try send(["t": "pair", "v": 1, "key": identity.spkiB64, "name": myName, "os": "ios", "token": token, "commit": Pairing.commitment(nI)])
        let m = try await expect(["pair-nonce", "pair-failed"], timeout: 10)
        if Wire.string(m["t"]) == "pair-failed" { throw SessionError(Wire.string(m["error"]) ?? "The other device refused.") }
        let nR = Wire.string(m["nonce"]) ?? ""
        let sig = try identity.sign(Pairing.pairTranscript(identity.fp, peer.fp, nI, nR))
        try send(["t": "pair-confirm", "nonce": nI, "sig": sig])
        let s = try await expect(["pair-state", "pair-failed"], timeout: 10)
        if Wire.string(s["t"]) == "pair-failed" { throw SessionError(Wire.string(s["error"]) ?? "The other device refused.") }
        if let state = Wire.string(s["state"]), state != "waiting" { backlog.insert(s, at: 0) }
        return Pairing.code(identity.fp, peer.fp, nI, nR)
    }

    /// The device owner's answer: "accepted", "denied", "expired" or "cancelled".
    public func answer() async throws -> String {
        while true {
            let s = try await expect(["pair-state"], timeout: 5 * 60)
            if let state = Wire.string(s["state"]), state != "waiting" { return state }
        }
    }

    public func cancelPairing() { try? send(["t": "pair-cancel"]) }

    public func sendUnpair() { try? send(["t": "unpair"]) }

    public func close() {
        if closed { return }
        closed = true
        ready = false
        for e in expects { e.cont.resume(throwing: SessionError("The connection closed.")) }
        expects.removeAll()
        for id in Array(ackPending) { resolveAck(id, AckResult(ok: false, error: "the connection closed")) }
        for (_, f) in incoming {
            try? f.handle.close()
            try? FileManager.default.removeItem(at: f.url)
        }
        incoming.removeAll()
        channel?.close()
        reader?.cancel()
        emitter.yield(.closed)
        emitter.finish()
    }

    // MARK: pause and permissions

    /// Pause on this iPhone: tell the device (so it holds what it would send), and refuse
    /// whatever comes while paused.
    public func setPaused(_ on: Bool) {
        paused = on
        try? send(["t": "perm", "paused": on, "allow": [String: Bool]()])
    }

    /// What the device said it won't take from this iPhone: "paused", "denied" or nil.
    public func refuses(_ cap: String?) -> String? {
        guard let r = remote else { return nil }
        if r.paused { return "paused" }
        if let cap, r.allow[cap] == false { return "denied" }
        return nil
    }

    func check(_ cap: String) throws {
        if paused { throw SessionError("You paused sharing with this device. Resume to send.", paused: true) }
        switch refuses(cap) {
        case "paused": throw SessionError("\(otherName) paused sharing with this iPhone.", paused: true)
        case "denied": throw SessionError("\(otherName) doesn't allow \(Session.nouns[cap] ?? cap) from this iPhone.")
        default: break
        }
    }

    func refuse(_ m: Message, cap: String) {
        let t = Wire.string(m["t"]) ?? ""
        let error = "\(myName) paused sharing with you"
        if let id = Wire.string(m["id"]), id.count <= 64 {
            try? send(["t": "refused", "re": t, "id": id, "cap": cap, "why": "paused", "error": error])
            return
        }
        let now = Date()
        if let at = refusedAt[t], now.timeIntervalSince(at) < 5 { return }
        refusedAt[t] = now
        try? send(["t": "refused", "re": t, "cap": cap, "why": "paused", "error": error])
    }

    // MARK: messages

    public func sendText(_ body: String) async throws -> String {
        try check("chat")
        let id = Enc.randomHex(12)
        ackPending.insert(id)
        try sendOrForget(id, ["t": "text", "id": id, "body": body, "ts": Wire.now()])
        let r = await waitAck(id, timeout: 10)
        if !r.ok { throw SessionError(r.error ?? "not delivered", paused: r.paused) }
        return id
    }

    /// This iPhone's clipboard text, sent on a tap: done once the device has put it on its clipboard.
    public func sendClip(_ text: String) async throws -> String {
        try check("clipboard")
        let id = Enc.randomHex(12)
        let frame = try Wire.encode(["t": "clip", "id": id, "text": text])
        if frame.utf8.count > Wire.maxFrame { throw SessionError("It's too long to send (256 KB at most).") }
        guard !closed, let ch = channel, ch.isOpen else { throw SessionError("Not connected.") }
        ackPending.insert(id)
        ch.send(text: frame)
        let r = await waitAck(id, timeout: 10)
        if !r.ok { throw SessionError(r.error ?? "not delivered") }
        return id
    }

    /// A web link: it opens on the device if it's yours (the device decides). To an older
    /// device it goes as a message. Returns "link" or "message".
    public func sendLink(_ url: String) async throws -> String {
        guard let u = Check.webUrl(url) else { throw SessionError("Only web links (http:// or https://) can be sent.") }
        if !features.contains("link") { _ = try await sendText(u); return "message" }
        try check("chat")
        let id = Enc.randomHex(12)
        ackPending.insert(id)
        try sendOrForget(id, ["t": "link", "id": id, "url": u, "ts": Wire.now()])
        let r = await waitAck(id, timeout: 10)
        if !r.ok { throw SessionError(r.error ?? "not delivered", paused: r.paused) }
        return "link"
    }

    /// This iPhone has a new name: the device shows it at once.
    public func sendRename(_ name: String) {
        myName = name
        try? send(["t": "rename", "name": name])
    }

    /// Stops a file on its way: one being sent, or one arriving.
    @discardableResult
    public func cancel(_ id: String) -> Bool {
        let key = String(id.prefix(16))
        if let f = incoming[key] {
            incoming[key] = nil
            try? f.handle.close()
            try? FileManager.default.removeItem(at: f.url)
            try? send(["t": "cancel", "id": f.id])
            emitter.yield(.fileCancelled(id: f.id, name: f.name, here: true))
            return true
        }
        if sending == id {
            stop[id] = "Cancelled"
            try? send(["t": "cancel", "id": id])
            resolveAck(id, AckResult(ok: false, error: "Cancelled", cancelled: true))
            return true
        }
        return false
    }

    // MARK: files

    /// Sends a file, streamed from disk in 16 KB frames: one at a time (others wait their turn).
    /// `onStart` gets the id (so it can be cancelled), `progress` the bytes sent.
    public func sendFile(url: URL, name: String, mime: String,
                         onStart: (@Sendable (String) -> Void)? = nil,
                         progress: (@Sendable (Int64) -> Void)? = nil) async throws -> String {
        await acquireSend()
        defer { releaseSend() }
        guard ready, !closed else { throw SessionError("Not connected.") }
        try check("files")
        let size = try Session.fileSize(url)
        let id = Enc.randomHex(16)
        let prefix = Enc.unhex(String(id.prefix(16)))!
        ackPending.insert(id)
        sending = id
        onStart?(id)
        defer {
            sending = nil
            stop[id] = nil
        }
        do {
            try send(["t": "file", "id": id, "name": name, "size": size, "mime": mime.isEmpty ? "application/octet-stream" : mime])
            let fh = try FileHandle(forReadingFrom: url)
            defer { try? fh.close() }
            var sent: Int64 = 0
            while sent < size {
                if closed { throw SessionError("The connection closed.") }
                if let why = stop[id] { throw SessionError(why, cancelled: true) }
                if let ch = channel, ch.bufferedAmount > Session.high {
                    while !closed, stop[id] == nil, let c = channel, c.bufferedAmount > Session.low {
                        try? await Task.sleep(nanoseconds: 5_000_000)
                    }
                    continue
                }
                let want = Int(min(Int64(Session.chunk), size - sent))
                let body = try fh.read(upToCount: want) ?? Data()
                if body.isEmpty { throw SessionError("The file got shorter while it was being sent.") }
                var frame = Data(capacity: 8 + body.count)
                frame.append(prefix)
                frame.append(body)
                guard let ch = channel, ch.send(binary: frame) else { throw SessionError("Not connected.") }
                sent += Int64(body.count)
                progress?(sent)
            }
            if let why = stop[id] { throw SessionError(why, cancelled: true) }
            try send(["t": "file-end", "id": id])
        } catch {
            forgetAck(id)
            throw error
        }
        let r = await waitAck(id, timeout: 60)
        if !r.ok { throw SessionError(r.error ?? "not delivered", cancelled: r.cancelled) }
        return id
    }

    static func fileSize(_ url: URL) throws -> Int64 {
        let v = try url.resourceValues(forKeys: [.fileSizeKey, .totalFileSizeKey])
        if let s = v.totalFileSize ?? v.fileSize { return Int64(s) }
        let a = try FileManager.default.attributesOfItem(atPath: url.path)
        return (a[.size] as? NSNumber)?.int64Value ?? 0
    }

    private func acquireSend() async {
        if !sendBusy { sendBusy = true; return }
        await withCheckedContinuation { sendQueue.append($0) }
    }

    private func releaseSend() {
        if sendQueue.isEmpty { sendBusy = false } else { sendQueue.removeFirst().resume() }
    }

    // MARK: the wire

    func send(_ m: Message) throws {
        guard !closed, let ch = channel, ch.isOpen else { throw SessionError("Not connected.") }
        if !ch.send(text: try Wire.encode(m)) { throw SessionError("Not connected.") }
    }

    private func sendOrForget(_ id: String, _ m: Message) throws {
        do { try send(m) } catch { forgetAck(id); throw error }
    }

    private func forgetAck(_ id: String) {
        ackPending.remove(id)
        ackDone[id] = nil
        ackWaiters.removeValue(forKey: id)?.resume(returning: AckResult(ok: false, error: "not sent"))
    }

    private func resolveAck(_ id: String, _ r: AckResult) {
        guard ackPending.contains(id) else { return }
        ackPending.remove(id)
        if let w = ackWaiters.removeValue(forKey: id) { w.resume(returning: r) } else { ackDone[id] = r }
    }

    private func waitAck(_ id: String, timeout: TimeInterval) async -> AckResult {
        if let r = ackDone.removeValue(forKey: id) { return r }
        if !ackPending.contains(id) { return AckResult(ok: false, error: "the connection closed") }
        return await withCheckedContinuation { c in
            ackWaiters[id] = c
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                await self?.resolveAck(id, AckResult(ok: false, error: "no answer"))
            }
        }
    }

    func expect(_ types: [String], timeout: TimeInterval?) async throws -> Message {
        if let i = backlog.firstIndex(where: { types.contains(Wire.string($0["t"]) ?? "") }) {
            return backlog.remove(at: i)
        }
        if closed { throw SessionError("The connection closed.") }
        nextId += 1
        let id = nextId
        return try await withCheckedThrowingContinuation { c in
            expects.append(Expect(id: id, types: types, cont: c))
            if let timeout {
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    await self?.expire(id)
                }
            }
        }
    }

    private func expire(_ id: Int) {
        guard let i = expects.firstIndex(where: { $0.id == id }) else { return }
        expects.remove(at: i).cont.resume(throwing: SessionError("The other device didn't answer."))
    }

    func handle(_ e: ChannelEvent) async {
        switch e {
        case .closed: close()
        case .binary(let d): chunk(d)
        case .text(let s):
            guard let m = Wire.decode(s) else { return }
            await message(m)
        }
    }

    func message(_ m: Message) async {
        let t = Wire.string(m["t"]) ?? ""
        if let i = expects.firstIndex(where: { $0.types.contains(t) }) {
            expects.remove(at: i).cont.resume(returning: m)
            return
        }
        // paused here: refuse what needs a capability (ring, text, files, clipboard), keep the rest
        if paused, let cap = Session.caps[t] {
            if t == "file" {
                emitter.yield(.refusedFile(id: Wire.string(m["id"]) ?? "", name: Wire.string(m["name"]) ?? "a file", size: Int64(Wire.int(m["size"]) ?? 0)))
            }
            if t != "file-end" { refuse(m, cap: cap) }
            return
        }
        switch t {
        case "ack", "nack":
            if let id = Wire.string(m["id"]) { resolveAck(id, AckResult(ok: t == "ack", error: Wire.string(m["error"]))) }
        case "refused":
            if let id = Wire.string(m["id"]) {
                resolveAck(id, AckResult(ok: false, error: Wire.string(m["error"]) ?? "paused", paused: Wire.string(m["why"]) == "paused"))
            }
            emitter.yield(.refused(re: Wire.string(m["re"]) ?? "", why: Wire.string(m["why"]), error: Wire.string(m["error"])))
        case "perm":
            remote = RemotePerm.clean(m)
            emitter.yield(.perm(remote))
        case "text":
            if let id = Wire.string(m["id"]), let body = Wire.string(m["body"]) {
                try? send(["t": "ack", "id": id])
                emitter.yield(.text(id: id, body: body, ts: Wire.number(m["ts"]) ?? Wire.now()))
            }
        case "file":
            fileStart(m)
        case "file-end":
            await fileEnd(m)
        case "cancel":
            let id = Wire.string(m["id"]) ?? ""
            let key = String(id.prefix(16))
            if let f = incoming[key], f.id == id {
                incoming[key] = nil
                try? f.handle.close()
                try? FileManager.default.removeItem(at: f.url)
                emitter.yield(.fileCancelled(id: f.id, name: f.name, here: false))
            }
            if sending == id {
                stop[id] = "\(otherName) cancelled it"
                resolveAck(id, AckResult(ok: false, error: "\(otherName) cancelled it", cancelled: true))
            }
        case "link":
            guard let id = Wire.string(m["id"]) else { break }
            guard let url = Check.webUrl(m["url"]) else {
                try? send(["t": "nack", "id": id, "error": "only web links can be opened"])
                break
            }
            try? send(["t": "ack", "id": id])
            emitter.yield(.link(id: id, url: url, ts: Wire.number(m["ts"]) ?? Wire.now()))
        case "rename":
            if let raw = Wire.string(m["name"]), let name = try? Check.name(raw) {
                helloName = name
                emitter.yield(.rename(name))
            }
        case "ping": try? send(["t": "pong"])
        case "ring": emitter.yield(.ring)
        case "clip":
            if let text = Wire.string(m["text"]), !text.isEmpty { emitter.yield(.clip(text)) }
        case "unpair": emitter.yield(.unpair)
        default:
            if Session.expectable.contains(t) && !ready {
                backlog.append(m)
                if backlog.count > 8 { backlog.removeFirst() }
            }
        }
    }

    private func fileStart(_ m: Message) {
        let name = Wire.string(m["name"]) ?? "file"
        guard let id = Wire.string(m["id"]), id.count == 32, id.allSatisfy({ "0123456789abcdef".contains($0) }),
              let size = Wire.int(m["size"]), size >= 0 else {
            emitter.yield(.fileStart(id: Wire.string(m["id"]) ?? "", name: name, size: 0))
            return
        }
        if let free = freeSpace?(), Int64(size) > free {
            try? send(["t": "nack", "id": id, "error": "not enough space on this iPhone"])
            return
        }
        let url = tempDir.appendingPathComponent("droplet-in-\(id)")
        try? FileManager.default.removeItem(at: url)
        guard FileManager.default.createFile(atPath: url.path, contents: nil),
              let fh = try? FileHandle(forWritingTo: url) else {
            try? send(["t": "nack", "id": id, "error": "couldn't keep it: no room for it"])
            return
        }
        let key = String(id.prefix(16))
        if let old = incoming[key] { try? old.handle.close(); try? FileManager.default.removeItem(at: old.url) }
        incoming[key] = Incoming(id: id, name: name.isEmpty ? "file" : name, size: Int64(size),
                                 mime: Wire.string(m["mime"]) ?? "application/octet-stream", url: url, handle: fh)
        emitter.yield(.fileStart(id: id, name: name, size: Int64(size)))
    }

    private func chunk(_ d: Data) {
        guard d.count >= 8 else { return }
        let key = Enc.hex(d.prefix(8))
        guard var f = incoming[key] else { return }
        let body = d.dropFirst(8)
        // past the size it said: stop writing (it's refused at the end)
        if f.got + Int64(body.count) <= f.size {
            do { try f.handle.write(contentsOf: body) } catch {
                incoming[key] = nil
                try? f.handle.close()
                try? FileManager.default.removeItem(at: f.url)
                try? send(["t": "cancel", "id": f.id])
                emitter.yield(.fileCancelled(id: f.id, name: f.name, here: true))
                return
            }
        }
        f.got += Int64(body.count)
        incoming[key] = f
        emitter.yield(.fileProgress(id: f.id, name: f.name, got: f.got, size: f.size))
    }

    private func fileEnd(_ m: Message) async {
        let id = Wire.string(m["id"]) ?? ""
        let key = String(id.prefix(16))
        guard let f = incoming[key], f.id == id else { return }
        incoming[key] = nil
        try? f.handle.close()
        if f.got != f.size {
            try? FileManager.default.removeItem(at: f.url)
            try? send(["t": "nack", "id": f.id, "error": "got \(f.got) of \(f.size) bytes"])
            return
        }
        // acknowledged only once it's kept: the device keeps it in its outbox until then
        let file = IncomingFile(id: f.id, name: f.name, size: f.size, mime: f.mime, url: f.url)
        do {
            if let keep = keepFile { try await keep(file) }
            try? send(["t": "ack", "id": f.id])
            emitter.yield(.fileReceived(id: f.id, name: f.name, size: f.size))
        } catch {
            try? FileManager.default.removeItem(at: f.url)
            try? send(["t": "nack", "id": f.id, "error": "couldn't keep it: \(error.localizedDescription)"])
        }
    }
}
