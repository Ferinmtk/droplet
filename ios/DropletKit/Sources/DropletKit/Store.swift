import Foundation

/// A paired device, as this iPhone keeps it (store.js `peers`).
public struct Peer: Codable, Identifiable, Equatable, Sendable {
    public var fp: String
    public var id: String
    /// its own name (it tells us when it changes)
    public var name: String
    /// what this iPhone calls it: only here, never sent
    public var nickname: String?
    /// where it was reached: the one that worked last goes first
    public var addresses: [String]
    /// its UDP port for iPhones (from the QR code)
    public var port: Int
    /// this iPhone's own Pause for it (enforced here, and told to it)
    public var paused: Bool
    public var pairedAt: Double

    public init(fp: String, id: String, name: String, nickname: String? = nil, addresses: [String], port: Int, paused: Bool = false, pairedAt: Double = Wire.now()) {
        self.fp = fp
        self.id = id
        self.name = name
        self.nickname = nickname
        self.addresses = addresses
        self.port = port
        self.paused = paused
        self.pairedAt = pairedAt
    }

    public var shown: String { (nickname?.isEmpty == false ? nickname : nil) ?? name }
    public var target: PeerTarget { PeerTarget(fp: fp, name: name, addresses: addresses, port: port) }

    /// Puts `address` first (it just worked, or the network says it's there now), keeping the
    /// others after it, at most 6.
    public mutating func prefer(_ address: String) -> Bool {
        if addresses.first == address { return false }
        addresses = Array(([address] + addresses.filter { $0 != address }).prefix(6))
        return true
    }
}

public struct ChatMessage: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var fp: String
    /// "in" or "out"
    public var dir: String
    /// "text" or "link"
    public var kind: String
    public var body: String
    public var ts: Double
    /// "failed", or nil
    public var state: String?
    public var error: String?

    public init(id: String, fp: String, dir: String, kind: String = "text", body: String, ts: Double = Wire.now(), state: String? = nil, error: String? = nil) {
        self.id = id
        self.fp = fp
        self.dir = dir
        self.kind = kind
        self.body = body
        self.ts = ts
        self.state = state
        self.error = error
    }
}

public struct ReceivedFile: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var fp: String
    public var name: String
    public var size: Int64
    public var mime: String
    /// its file name in the received folder
    public var stored: String
    public var ts: Double
}

/// Everything this app keeps, on this iPhone only: the devices it's paired with, messages
/// and received files (store.js, as JSON files). Received files go in Documents/Received, which
/// the Files app shows under On My iPhone → droplet. Clipboard text is never stored.
public final class Store: @unchecked Sendable {
    public let root: URL
    public let receivedDir: URL
    private let lock = NSLock()
    private var settings: [String: String]
    private var peersById: [String: Peer]
    private var messages: [ChatMessage]
    private var files: [ReceivedFile]

    /// `root` holds the JSON; `receivedDir` the files.
    public init(root: URL, receivedDir: URL) {
        self.root = root
        self.receivedDir = receivedDir
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: receivedDir, withIntermediateDirectories: true)
        settings = Store.read(root.appendingPathComponent("settings.json")) ?? [:]
        let ps: [Peer] = Store.read(root.appendingPathComponent("peers.json")) ?? []
        peersById = Dictionary(ps.map { ($0.fp, $0) }, uniquingKeysWith: { a, _ in a })
        messages = Store.read(root.appendingPathComponent("messages.json")) ?? []
        files = Store.read(root.appendingPathComponent("files.json")) ?? []
    }

    /// Application Support/droplet and Documents/Received.
    public static func standard() -> Store {
        let fm = FileManager.default
        let support = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("droplet")
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Received")
        return Store(root: support, receivedDir: docs)
    }

    static func read<T: Decodable>(_ url: URL) -> T? {
        guard let d = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(T.self, from: d)
    }

    private func write<T: Encodable>(_ value: T, _ name: String) {
        guard let d = try? JSONEncoder().encode(value) else { return }
        try? d.write(to: root.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    private func locked<T>(_ f: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try f()
    }

    // MARK: settings

    public func setting(_ key: String) -> String? { locked { settings[key] } }

    public func set(_ key: String, _ value: String?) {
        locked {
            settings[key] = value
            write(settings, "settings.json")
        }
    }

    // MARK: peers

    public var peers: [Peer] {
        locked { peersById.values.sorted { $0.shown.localizedCaseInsensitiveCompare($1.shown) == .orderedAscending } }
    }

    public func peer(_ fp: String) -> Peer? { locked { peersById[fp] } }

    public func put(_ p: Peer) {
        locked {
            peersById[p.fp] = p
            write(Array(peersById.values), "peers.json")
        }
    }

    /// Forgets a device. Its messages go too; files already received stay in Files.
    public func remove(peer fp: String) {
        locked {
            peersById[fp] = nil
            messages.removeAll { $0.fp == fp }
            files.removeAll { $0.fp == fp }
            write(Array(peersById.values), "peers.json")
            write(messages, "messages.json")
            write(files, "files.json")
        }
    }

    // MARK: messages

    public func messages(for fp: String) -> [ChatMessage] {
        locked { messages.filter { $0.fp == fp }.sorted { $0.ts < $1.ts } }
    }

    public func message(_ id: String) -> ChatMessage? { locked { messages.first { $0.id == id } } }

    public func put(_ m: ChatMessage) {
        locked {
            if let i = messages.firstIndex(where: { $0.id == m.id }) { messages[i] = m } else { messages.append(m) }
            write(messages, "messages.json")
        }
    }

    // MARK: received files

    public func files(for fp: String) -> [ReceivedFile] {
        locked { files.filter { $0.fp == fp }.sorted { $0.ts > $1.ts } }
    }

    public func file(_ id: String) -> ReceivedFile? { locked { files.first { $0.id == id } } }

    public func url(of f: ReceivedFile) -> URL { receivedDir.appendingPathComponent(f.stored) }

    /// Keeps a file that has arrived: moved from `temp` into the received folder under a safe,
    /// unique name. Already kept (the same id again, after a reconnect): nothing to do.
    @discardableResult
    public func keep(_ temp: URL, id: String, fp: String, name: String, size: Int64, mime: String) throws -> ReceivedFile {
        if let have = file(id) {
            try? FileManager.default.removeItem(at: temp)
            return have
        }
        let stored = try locked { () throws -> String in
            let n = Store.uniqueName(Store.safeName(name), in: receivedDir)
            try FileManager.default.moveItem(at: temp, to: receivedDir.appendingPathComponent(n))
            return n
        }
        let f = ReceivedFile(id: id, fp: fp, name: name, size: size, mime: mime, stored: stored, ts: Wire.now())
        locked {
            files.append(f)
            write(files, "files.json")
        }
        return f
    }

    public func delete(file id: String) {
        locked {
            if let f = files.first(where: { $0.id == id }) {
                try? FileManager.default.removeItem(at: receivedDir.appendingPathComponent(f.stored))
            }
            files.removeAll { $0.id == id }
            write(files, "files.json")
        }
    }

    /// A file name that can't leave the folder or hide: no path separators, control characters
    /// or leading dots, at most 120 characters (keeping the extension).
    public static func safeName(_ name: String) -> String {
        var s = String(name.unicodeScalars.map { c -> Character in
            if c == "/" || c == "\\" || c == ":" || c.value < 0x20 || c.value == 0x7F { return "_" }
            return Character(c)
        })
        s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        if s.isEmpty { s = "file" }
        if s.count > 120 {
            let ext = (s as NSString).pathExtension
            let keep = ext.isEmpty || ext.count > 10 ? "" : "." + ext
            s = String(s.prefix(120 - keep.count)) + keep
        }
        return s
    }

    /// "photo.jpg", "photo (2).jpg", "photo (3).jpg", …
    public static func uniqueName(_ name: String, in dir: URL) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.appendingPathComponent(name).path) { return name }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var n = 2
        while true {
            let candidate = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            if !fm.fileExists(atPath: dir.appendingPathComponent(candidate).path) { return candidate }
            n += 1
        }
    }
}
