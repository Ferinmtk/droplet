import Foundation

/// Files sent directly (docs/mesh.md §9.5, files.py): offers, serving them with Range, and
/// downloading with resume. Files are streamed to and from disk in chunks, never whole in memory.
enum MeshFiles {
    static let chunk = 256 * 1024
    static let maxSize: Int64 = 1 << 40
    static let spaceMargin: Int64 = 64 * 1024 * 1024
    static let tries = 5

    /// (id, safe name, size, mime) from an offer; throws a permanent DownloadError if it's malformed.
    static func checkOffer(_ msg: JSON) throws -> (String, String, Int64, String) {
        guard let id = msg["id"] as? String, Patterns.offerID(id) else { throw DownloadError("bad offer id", permanent: true) }
        guard let n = JSONCoding.int(msg["size"]), n >= 0, Int64(n) <= maxSize else { throw DownloadError("bad size", permanent: true) }
        var mime = msg["mime"] as? String ?? ""
        if !Patterns.matches(mime, "[\\w.+-]+/[\\w.+-]+") { mime = "application/octet-stream" }
        return (id, Names.safeFileName(msg["name"]), Int64(n), mime)
    }

    static func partPaths(_ dir: URL, fp: String, id: String) -> (URL, URL) {
        let base = ".droplet-\(fp.prefix(16))-\(id)"
        return (dir.appendingPathComponent(base + ".part"), dir.appendingPathComponent(base + ".json"))
    }

    static func dropPartial(_ dir: URL, fp: String, id: String) {
        let (p, m) = partPaths(dir, fp: fp, id: id)
        try? FileManager.default.removeItem(at: p)
        try? FileManager.default.removeItem(at: m)
    }

    static func fileSize(_ url: URL) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber)?.int64Value
    }

    /// A name in `dir` that isn't taken: "photo.jpg", then "photo (1).jpg".
    static func uniqueURL(_ dir: URL, _ name: String) -> URL {
        var url = dir.appendingPathComponent(name)
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        var i = 1
        while FileManager.default.fileExists(atPath: url.path) {
            url = dir.appendingPathComponent(ext.isEmpty ? "\(stem) (\(i))" : "\(stem) (\(i)).\(ext)")
            i += 1
        }
        return url
    }
}

struct DownloadError: Error, LocalizedError {
    let message: String
    let permanent: Bool
    let cancelled: Bool
    init(_ message: String, permanent: Bool = false, cancelled: Bool = false) {
        self.message = message
        self.permanent = permanent
        self.cancelled = cancelled
    }
    var errorDescription: String? { message }
}

/// A file this device offers to one peer.
final class Offer: @unchecked Sendable {
    let id: String
    let fp: String
    let name: String
    let size: Int64
    let mime: String
    let path: URL
    let mtime: Double
    private let lock = NSLock()
    private(set) var sent: Int64 = 0
    private(set) var position: Int64 = 0
    private(set) var lastActivity = Date()
    private(set) var cancelled = false
    let done = Signal()
    private(set) var result: (ok: Bool, error: String)?
    var onProgress: ((Int64) -> Void)?
    /// Bytes a second when serving, 0 for no limit (tests).
    var maxRate: Int64 = 0

    init(id: String, fp: String, name: String, size: Int64, mime: String, path: URL, mtime: Double) {
        self.id = id
        self.fp = fp
        self.name = name
        self.size = size
        self.mime = mime
        self.path = path
        self.mtime = mtime
    }

    var message: JSON { ["t": "offer", "id": id, "name": name, "size": size, "mime": mime] }

    func finish(ok: Bool, error: String = "") {
        lock.lock()
        if result == nil { result = (ok, error) }
        lock.unlock()
        done.fire()
    }

    func cancel(_ error: String = "cancelled") {
        lock.lock(); cancelled = true; lock.unlock()
        finish(ok: false, error: error)
    }

    var isCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
    var idle: TimeInterval { lock.lock(); defer { lock.unlock() }; return Date().timeIntervalSince(lastActivity) }

    func touch() { lock.lock(); lastActivity = Date(); lock.unlock() }

    /// Why the file can't be sent any more or nil.
    func changed() -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path.path) else { return "\(path.path) is gone" }
        let s = (attrs[.size] as? NSNumber)?.int64Value ?? -1
        let m = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        if s != size || abs(m - mtime) > 0.001 { return "\(path.path) changed after it was sent" }
        return nil
    }

    /// Answers GET or HEAD /mesh/files/<id> on `conn`. The connection closes after it.
    func serve(_ conn: MeshConnection, head: HTTPHead) async throws {
        func send(_ status: Int, _ headers: [(String, String)]) async throws {
            try await conn.write(HTTPHead.response(status, headers: headers + [("Connection", "close"), ("Server", "droplet-ios")]))
        }
        if let why = changed() {
            try await send(410, [("Content-Length", "0")])
            finish(ok: false, error: why)
            return
        }
        let range = ByteRange.parse(head["range"], size: size)
        if range == .unsatisfiable {
            try await send(416, [("Content-Range", "bytes */\(size)"), ("Content-Length", "0")])
            return
        }
        var first: Int64 = 0, last = size - 1
        if case .range(let a, let b) = range { first = a; last = b }
        let length = max(0, last - first + 1)
        var headers = [("Content-Type", mime.isEmpty ? "application/octet-stream" : mime), ("Content-Length", String(length)),
                       ("Accept-Ranges", "bytes")]
        if range != .whole { headers.append(("Content-Range", "bytes \(first)-\(last)/\(size)")) }
        try await send(range == .whole ? 200 : 206, headers)
        if head.method == "HEAD" || length == 0 { return }
        touch()
        guard let fh = try? FileHandle(forReadingFrom: path) else { throw MeshError("can't open \(path.path)") }
        defer { try? fh.close() }
        try fh.seek(toOffset: UInt64(first))
        let started = Date()
        var done: Int64 = 0
        while done < length {
            if isCancelled { throw MeshError("the transfer was cancelled") }
            let want = Int(min(Int64(MeshFiles.chunk), length - done))
            let data = autoreleasepool { fh.readData(ofLength: want) }
            if data.isEmpty { throw MeshError("the file got shorter while it was being sent") }
            try await conn.write(data)
            done += Int64(data.count)
            lock.lock()
            sent += Int64(data.count)
            position = max(position, first + done)
            lastActivity = Date()
            let pos = position
            lock.unlock()
            onProgress?(pos)
            if maxRate > 0 {
                let ahead = Double(done) / Double(maxRate) - Date().timeIntervalSince(started)
                if ahead > 0 { await meshSleep(ahead) }
            }
        }
    }
}

/// Fetches an offer into `incoming`, resuming a partial one, then moves it into `downloads`.
struct Download {
    let identity: MeshIdentity
    let fp: String
    let hosts: [(String, UInt16)]
    let id: String
    let name: String
    let size: Int64
    let incoming: URL
    let downloads: URL
    var onProgress: ((Int64) -> Void)?
    var cancelled: () -> Bool = { false }
    var log: (String) -> Void = { _ in }

    func run() async throws -> URL {
        do {
            return try await attempt()
        } catch let e as DownloadError where e.cancelled {
            MeshFiles.dropPartial(incoming, fp: fp, id: id)
            throw e
        }
    }

    private func attempt() async throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: incoming, withIntermediateDirectories: true)
        try fm.createDirectory(at: downloads, withIntermediateDirectories: true)
        let (part, meta) = MeshFiles.partPaths(incoming, fp: fp, id: id)
        let prev = (try? Data(contentsOf: meta)).flatMap(JSONCoding.decode)
        let have0 = MeshFiles.fileSize(part)
        if JSONCoding.int(prev?["size"]).map(Int64.init) != size || have0 == nil || have0! > size {
            try? fm.removeItem(at: part)
            try JSONCoding.encode(["size": size, "name": name, "fp": fp]).write(to: meta)
        }
        if let free = (try? incoming.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]))?
            .volumeAvailableCapacityForImportantUsage, size - (MeshFiles.fileSize(part) ?? 0) + MeshFiles.spaceMargin > free {
            throw DownloadError("not enough space for \(name) (\(size) bytes)", permanent: true)
        }
        var lastError = "no address to fetch it from"
        var delay: TimeInterval = 1
        for attemptNo in 0..<MeshFiles.tries {
            for (host, port) in hosts {
                if cancelled() { throw DownloadError("cancelled", cancelled: true) }
                if (MeshFiles.fileSize(part) ?? 0) == size && fm.fileExists(atPath: part.path) { break }
                do {
                    try await fetch(host: host, port: port, part: part)
                    break
                } catch let e as DownloadError {
                    if e.permanent || e.cancelled { throw e }
                    lastError = e.message
                } catch {
                    lastError = "\(host): \(error.localizedDescription)"
                }
            }
            if fm.fileExists(atPath: part.path) && MeshFiles.fileSize(part) == size { break }
            if attemptNo == MeshFiles.tries - 1 { throw DownloadError(lastError) }
            log("download of \(name) stopped at \(MeshFiles.fileSize(part) ?? 0) of \(size) bytes (\(lastError)); resuming in \(Int(delay)) s")
            await meshSleep(delay)
            delay = min(delay * 2, 16)
            if cancelled() { throw DownloadError("cancelled", cancelled: true) }
        }
        if !fm.fileExists(atPath: part.path) { fm.createFile(atPath: part.path, contents: nil) }
        guard MeshFiles.fileSize(part) == size else { throw DownloadError("got \(MeshFiles.fileSize(part) ?? 0) bytes, expected \(size)") }
        // its final, unique name, never overwriting anything
        var final = MeshFiles.uniqueURL(downloads, name)
        while true {
            do {
                try fm.moveItem(at: part, to: final)
                break
            } catch {
                if fm.fileExists(atPath: final.path) { final = MeshFiles.uniqueURL(downloads, name); continue }
                throw DownloadError("couldn't save \(name): \(error.localizedDescription)", permanent: true)
            }
        }
        try? fm.removeItem(at: meta)
        return final
    }

    private func fetch(host: String, port: UInt16, part: URL) async throws {
        var have = MeshFiles.fileSize(part) ?? 0
        let conn = try await MeshConnection.dial(host: host, port: port, tls: MeshTLS.clientOptions(identity, expect: fp), timeout: 20)
        defer { conn.close() }
        var headers: [(String, String)] = [("Host", "droplet"), ("User-Agent", "droplet-ios-mesh/1"), ("Connection", "close")]
        if have > 0 { headers.append(("Range", "bytes=\(have)-")) }
        try await conn.write(HTTPHead.request("GET", "/mesh/files/\(id)", headers: headers))
        guard let raw = try await conn.readHead(), let head = HTTPHead.parseResponse(raw) else {
            throw DownloadError("no answer from \(host)")
        }
        if head.status == 404 || head.status == 410 { throw DownloadError("the sender doesn't offer it any more", permanent: true) }
        if have > 0 && head.status == 200 {
            have = 0   // it ignored the range: start again
        } else if head.status != 200 && head.status != 206 {
            throw DownloadError("the sender answered \(head.status)")
        }
        if head.status == 206 {
            guard let r = ByteRange.parseContentRange(head["content-range"]), r.0 == have, r.2 == size else {
                throw DownloadError("the sender's range doesn't match the partial file")
            }
        }
        if have > 0 { log("resuming \(part.lastPathComponent) at byte \(have) of \(size)") }
        let fm = FileManager.default
        if !fm.fileExists(atPath: part.path) || have == 0 { fm.createFile(atPath: part.path, contents: nil) }
        let fh = try FileHandle(forWritingTo: part)
        defer { try? fh.close() }
        try fh.truncate(atOffset: UInt64(have))
        try fh.seek(toOffset: UInt64(have))
        var got = have
        onProgress?(got)
        while true {
            if cancelled() { throw DownloadError("cancelled", cancelled: true) }
            guard let data = try await conn.readSome(max: MeshFiles.chunk) else { break }
            if data.isEmpty { continue }
            if got + Int64(data.count) > size { throw DownloadError("the sender sent more than it offered", permanent: true) }
            fh.write(data)
            got += Int64(data.count)
            onProgress?(got)
            if got == size { break }
        }
        try fh.synchronize()
        if got != size { throw DownloadError("the connection ended at \(got) of \(size) bytes") }
    }
}
