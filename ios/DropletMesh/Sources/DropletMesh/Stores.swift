import Foundation

func writeProtected(_ data: Data, to url: URL) {
    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    #if os(iOS)
    try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    #else
    try? data.write(to: url, options: [.atomic])
    #endif
}

/// A chat message or file waiting for a route (docs/mesh.md §5, outbox.py).
public struct OutboxJob: Codable, Equatable {
    public enum Kind: String, Codable { case text, file }
    public enum State: String, Codable { case queued, sending, done, failed, cancelled }

    public var id: String
    public var fp: String
    public var peer: String
    public var created: Double
    public var state: State
    public var attempts: Int
    public var route: String?
    public var error: String?
    public var kind: Kind
    public var body: String?
    public var path: String?
    public var name: String?
    public var mime: String?
    public var size: Int64?
    public var mtime: Double?
    /// The peer is there but it didn't finish: try again soon.
    public var retry: Bool?
    /// Delete the file once it's delivered (data written for sending, a screenshot say).
    public var cleanup: Bool?

    public var isFinished: Bool { state == .done || state == .failed || state == .cancelled }
}

/// Every text and file this device sends becomes a job here first, so a send survives the app
/// being stopped and each peer's messages go out in order. A file waits where it is (no copy);
/// its size and modification time are recorded and a file that changed or went away fails.
public final class Outbox {
    public let url: URL
    private let lock = NSCondition()
    private var jobs: [String: OutboxJob] = [:]
    private var finished: [String: OutboxJob] = [:]
    private var finishedOrder: [String] = []

    public init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([OutboxJob].self, from: data) {
            for var j in list {
                j.state = .queued   // whatever it was doing when the app stopped, it's waiting now
                jobs[j.id] = j
            }
        }
    }

    private func save() {
        let list = jobs.values.sorted { $0.created < $1.created }
        if let data = try? JSONEncoder().encode(list) { writeProtected(data, to: url) }
    }

    func addText(fp: String, peer: String, body: String) -> OutboxJob {
        add(OutboxJob(id: MeshCrypto.randomHex(16), fp: fp, peer: peer, created: now(), state: .queued, attempts: 0,
                      kind: .text, body: body))
    }

    func addFile(fp: String, peer: String, path: URL, name: String, mime: String, cleanup: Bool = false) throws -> OutboxJob {
        let attrs = try FileManager.default.attributesOfItem(atPath: path.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return add(OutboxJob(id: MeshCrypto.randomHex(16), fp: fp, peer: peer, created: now(), state: .queued, attempts: 0,
                             kind: .file, path: path.path, name: name, mime: mime, size: size, mtime: mtime,
                             cleanup: cleanup ? true : nil))
    }

    private func add(_ job: OutboxJob) -> OutboxJob {
        lock.lock()
        jobs[job.id] = job
        save()
        lock.broadcast()
        lock.unlock()
        return job
    }

    public func get(_ id: String) -> OutboxJob? {
        lock.lock(); defer { lock.unlock() }
        return jobs[id] ?? finished[id]
    }

    public func queued() -> [OutboxJob] {
        lock.lock(); defer { lock.unlock() }
        return jobs.values.sorted { $0.created < $1.created }
    }

    public func failed() -> [OutboxJob] {
        lock.lock(); defer { lock.unlock() }
        return finishedOrder.compactMap { finished[$0] }.filter { $0.state == .failed }
    }

    public func forPeer(_ fp: String) -> [OutboxJob] { queued().filter { $0.fp == fp } }

    func update(_ id: String, _ change: (inout OutboxJob) -> Void) {
        lock.lock()
        defer { lock.unlock() }
        guard var j = jobs[id] else { return }
        change(&j)
        if j.isFinished {
            jobs[id] = nil
            finished[id] = j
            finishedOrder.append(id)
            while finishedOrder.count > 200 { finished[finishedOrder.removeFirst()] = nil }
        } else {
            jobs[id] = j
        }
        save()
        lock.broadcast()
    }

    /// Waits until `until(job)` is true or `timeout` passes. Blocking: call it off the main thread.
    func wait(_ id: String, timeout: TimeInterval, until: (OutboxJob) -> Bool) -> OutboxJob? {
        let end = Date().addingTimeInterval(timeout)
        lock.lock()
        defer { lock.unlock() }
        while true {
            guard let j = jobs[id] ?? finished[id] else { return nil }
            if until(j) || Date() >= end { return j }
            _ = lock.wait(until: end)
        }
    }
}

/// Offers already received, by sender and id, so a re-offer isn't saved twice.
final class Completed {
    let url: URL
    private let lock = NSLock()
    private var items: [[String: String]] = []

    init(url: URL) {
        self.url = url
        if let data = try? Data(contentsOf: url), let list = try? JSONDecoder().decode([[String: String]].self, from: data) {
            items = list
        }
    }

    func has(_ fp: String, _ id: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return items.first { $0["fp"] == fp && $0["id"] == id }.map { $0["path"] ?? "" }
    }

    func add(_ fp: String, _ id: String, path: String) {
        lock.lock(); defer { lock.unlock() }
        items.append(["fp": fp, "id": id, "path": path, "ts": String(Int(now()))])
        if items.count > 500 { items.removeFirst(items.count - 500) }
        if let data = try? JSONEncoder().encode(items) { writeProtected(data, to: url) }
    }
}

/// A chat message, sent or received directly.
public struct ChatMessage: Codable, Equatable {
    public enum Direction: String, Codable { case incoming = "in", outgoing = "out" }
    public var id: String
    public var dir: Direction
    public var fp: String
    public var peer: String
    public var name: String
    public var body: String
    public var ts: Double
    public var route: String?
    /// "text" or "link".
    public var kind: String?
    public var opened: Bool?
}

/// Chat history, one JSON line each. Ids make repeats harmless.
public final class ChatLog {
    public let url: URL
    private let lock = NSLock()
    private var ids = Set<String>()

    init(url: URL) {
        self.url = url
        for m in readAll() { ids.insert("\(m.dir.rawValue):\(m.id)") }
    }

    private func readAll() -> [ChatMessage] {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let dec = JSONDecoder()
        return text.split(separator: "\n").compactMap { try? dec.decode(ChatMessage.self, from: Data($0.utf8)) }
    }

    /// Stores it; false if a message with that id is already there.
    @discardableResult
    func add(_ m: ChatMessage) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let key = "\(m.dir.rawValue):\(m.id)"
        if ids.contains(key) { return false }
        ids.insert(key)
        guard var line = try? JSONEncoder().encode(m) else { return false }
        line.append(0x0A)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let h = try? FileHandle(forWritingTo: url) {
            h.seekToEndOfFile()
            h.write(line)
            h.closeFile()
        } else {
            writeProtected(line, to: url)
        }
        return true
    }

    /// The last `n` messages, oldest first; only those with peer `fp` if given.
    public func recent(_ n: Int = 50, fp: String? = nil) -> [ChatMessage] {
        lock.lock(); defer { lock.unlock() }
        let all = readAll().filter { fp == nil || $0.fp == fp }
        return Array(all.suffix(n))
    }
}

/// A file on its way, either way: real byte counts, speed and time left (transfers.py).
public struct Transfer: Equatable {
    public enum Direction: String { case outgoing = "out", incoming = "in" }
    public enum State: String { case active, done, failed, cancelled, waiting }
    public var id: String
    public var dir: Direction
    public var fp: String
    public var peer: String
    public var name: String
    public var size: Int64
    public var done: Int64
    public var state: State
    public var error: String?
    public var route: String?
    /// Bytes a second, from the last few seconds; nil when it's stalled.
    public var rate: Int64?
    /// Seconds left at that speed.
    public var eta: Int?
    public var percent: Int { size > 0 ? Int(done * 100 / size) : (state == .done ? 100 : 0) }
}

final class Transfers {
    static let keep: TimeInterval = 120
    static let window: TimeInterval = 4
    private let lock = NSLock()
    private var items: [String: (t: Transfer, started: TimeInterval, ended: TimeInterval?)] = [:]
    private var samples: [String: [(TimeInterval, Int64)]] = [:]
    var onChange: ((Transfer) -> Void)?
    private var lastNotified: [String: TimeInterval] = [:]

    private func clock() -> TimeInterval { ProcessInfo.processInfo.systemUptime }

    func start(_ id: String, dir: Transfer.Direction, fp: String, peer: String, name: String, size: Int64,
               route: String? = nil, done: Int64 = 0) {
        let now = clock()
        lock.lock()
        let old = items[id]
        let had = (old != nil && old!.t.state != .cancelled) ? old!.t.done : 0
        let t = Transfer(id: id, dir: dir, fp: fp, peer: peer, name: name, size: max(0, size), done: max(done, had),
                         state: .active, error: nil, route: route, rate: nil, eta: nil)
        items[id] = (t, old?.started ?? now, nil)
        samples[id] = [(now, t.done)]
        lock.unlock()
        notify(id, force: true)
    }

    func progress(_ id: String, _ done: Int64) {
        let now = clock()
        lock.lock()
        guard var item = items[id], item.t.state == .active else { lock.unlock(); return }
        item.t.done = item.t.size > 0 ? min(max(done, 0), item.t.size) : max(done, 0)
        items[id] = item
        var s = samples[id] ?? []
        s.append((now, item.t.done))
        while s.count > 2 && now - s[0].0 > Self.window { s.removeFirst() }
        samples[id] = s
        lock.unlock()
        notify(id, force: false)
    }

    func finish(_ id: String, _ state: Transfer.State, error: String? = nil) {
        lock.lock()
        guard var item = items[id] else { lock.unlock(); return }
        item.t.state = state
        item.t.error = error
        item.ended = clock()
        if state == .done { item.t.done = item.t.size }
        items[id] = item
        lock.unlock()
        notify(id, force: true)
    }

    /// At most 4 updates a second to whoever watches (§9.11).
    private func notify(_ id: String, force: Bool) {
        guard let cb = onChange, let t = get(id) else { return }
        let now = clock()
        lock.lock()
        let last = lastNotified[id] ?? 0
        let go = force || now - last >= 0.25
        if go { lastNotified[id] = now }
        lock.unlock()
        if go { cb(t) }
    }

    func get(_ id: String) -> Transfer? {
        lock.lock(); defer { lock.unlock() }
        guard let item = items[id] else { return nil }
        return view(item.t, clock())
    }

    /// Active ones first (oldest first), then the recently finished.
    func list() -> [Transfer] {
        let now = clock()
        lock.lock(); defer { lock.unlock() }
        for (id, item) in items where item.ended != nil && now - item.ended! > Self.keep {
            items[id] = nil
            samples[id] = nil
        }
        return items.values.sorted { a, b in
            (a.t.state != .active ? 1 : 0, a.started) < (b.t.state != .active ? 1 : 0, b.started)
        }.map { view($0.t, now) }
    }

    private func view(_ t: Transfer, _ now: TimeInterval) -> Transfer {
        var out = t
        out.rate = nil
        out.eta = nil
        if t.state == .active, let s = samples[t.id], s.count >= 2 {
            let (t0, d0) = s[0], (t1, d1) = s[s.count - 1]
            if now - t1 < 3 && t1 > t0 {
                let rate = Double(d1 - d0) / (t1 - t0)
                if rate > 0 {
                    out.rate = Int64(rate)
                    let left = t.size - t.done
                    if left > 0 { out.eta = Int(Double(left) / rate + 0.5) }
                }
            }
        }
        return out
    }
}
