import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// What's being shared and to which devices. Files are copied into a staging folder in the
/// App Group as soon as the sheet opens (a copy on the same disk is a clone: quick and no
/// extra space), so Send only has to write the job.
@MainActor
final class ShareModel: ObservableObject {
    enum Phase: Equatable {
        case preparing
        case ready
        case done(String)
        case failed(String)
    }

    @Published var phase: Phase = .preparing
    @Published var peers: [SharedPeer] = []
    @Published var chosen: Set<String> = []
    @Published private(set) var items: [SharedItem] = []
    @Published private(set) var skipped = 0

    private let context: NSExtensionContext?
    private let open: (URL) -> Bool
    private var staged: URL?

    init(context: NSExtensionContext?, open: @escaping (URL) -> Bool) {
        self.context = context
        self.open = open
    }

    var summary: String {
        let files = items.filter { $0.kind == .file }
        let photos = files.filter { ($0.mime ?? "").hasPrefix("image/") }.count
        let videos = files.filter { ($0.mime ?? "").hasPrefix("video/") }.count
        let others = files.count - photos - videos
        var parts: [String] = []
        if photos > 0 { parts.append(photos == 1 ? "1 photo" : "\(photos) photos") }
        if videos > 0 { parts.append(videos == 1 ? "1 video" : "\(videos) videos") }
        if others > 0 { parts.append(others == 1 ? "1 file" : "\(others) files") }
        let links = items.filter { $0.kind == .link }.count
        if links > 0 { parts.append(links == 1 ? "1 link" : "\(links) links") }
        let texts = items.filter { $0.kind == .text }.count
        if texts > 0 { parts.append(texts == 1 ? "some text" : "\(texts) texts") }
        let size = files.reduce(Int64(0)) { $0 + ($1.size ?? 0) }
        var s = ListFormatter.localizedString(byJoining: parts)
        if size > 0 { s += " · " + Format.size(size) }
        return s
    }

    func load() {
        guard SharedBox.container != nil else {
            phase = .failed("droplet can't pass things from the Share sheet to the app on this install. Open droplet and send from there.")
            return
        }
        peers = SharedBox.readPeers()
        guard !peers.isEmpty else {
            phase = .failed("Pair a device in droplet first. Then it shows here.")
            return
        }
        let usable = peers.filter { !$0.paused }
        if usable.count == 1 { chosen = [usable[0].fp] }
        let providers = (context?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        Task {
            do {
                let dir = try SharedBox.stage()
                staged = dir
                var got: [SharedItem] = []
                for p in providers {
                    if let item = try? await Self.take(p, into: dir) { got.append(item) } else { skipped += 1 }
                }
                items = got
                phase = got.isEmpty ? .failed("There's nothing here droplet can send.") : .ready
            } catch {
                phase = .failed("droplet couldn't keep this to send: \(error.localizedDescription)")
            }
        }
    }

    func toggle(_ p: SharedPeer) {
        guard !p.paused else { return }
        if chosen.contains(p.fp) { chosen.remove(p.fp) } else { chosen.insert(p.fp) }
    }

    func send() {
        guard let staged, !chosen.isEmpty, !items.isEmpty else { return }
        let job = SharedJob(id: UUID().uuidString, created: Date().timeIntervalSince1970,
                            targets: peers.map(\.fp).filter { chosen.contains($0) }, items: items)
        do {
            try SharedBox.commit(staged, job)
            self.staged = nil
        } catch {
            phase = .failed("droplet couldn't keep this to send: \(error.localizedDescription)")
            return
        }
        if open(URL(string: "droplet://send")!) {
            finish()
        } else {
            phase = .done("Ready to go. Open droplet and it sends it.")
        }
    }

    func cancel() {
        if let staged { SharedBox.remove(staged) }
        staged = nil
        context?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    func finish() {
        context?.completeRequest(returningItems: nil)
    }

    // MARK: taking what's shared

    /// One attachment: a file (the original, in the best type it offers), a web link or text.
    nonisolated static func take(_ p: NSItemProvider, into dir: URL) async throws -> SharedItem {
        if let type = fileType(p) {
            return try await copyFile(p, type: type, into: dir)
        }
        if p.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            let obj = try await p.loadItem(forTypeIdentifier: UTType.url.identifier)
            let url = (obj as? URL) ?? (obj as? Data).flatMap { URL(dataRepresentation: $0, relativeTo: nil) }
            if let url, url.isFileURL {
                return try copyLocal(url, into: dir)
            }
            if let url, ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                return SharedItem(kind: .link, body: url.absoluteString)
            }
        }
        if p.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            let obj = try await p.loadItem(forTypeIdentifier: UTType.plainText.identifier)
            let text = (obj as? String) ?? (obj as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? ""
            let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !t.isEmpty {
                if let u = URL(string: t), ["http", "https"].contains(u.scheme?.lowercased() ?? ""), !t.contains(" ") {
                    return SharedItem(kind: .link, body: t)
                }
                return SharedItem(kind: .text, body: text)
            }
        }
        throw CocoaError(.fileReadUnknown)
    }

    /// The type to load the file as, or nil when it isn't a file. The provider lists its types
    /// best first: Photos offers the original (HEIC, RAW, the video) before a converted JPEG,
    /// so the first image or video type wins.
    nonisolated static func fileType(_ p: NSItemProvider) -> UTType? {
        let types = p.registeredTypeIdentifiers.compactMap { UTType($0) }.filter { t in
            !t.identifier.hasPrefix("dyn.") && !t.identifier.contains(".private.")
                && !t.conforms(to: .url) && t.conforms(to: .data)
        }
        let isFile = p.registeredTypeIdentifiers.contains(UTType.fileURL.identifier)
        if let t = types.first(where: { $0.conforms(to: .movie) }) { return t }
        if let t = types.first(where: { $0.conforms(to: .image) }) { return t }
        if let t = types.first(where: { isFile || !$0.conforms(to: .text) }) { return t }
        if isFile { return types.first ?? .data }
        return nil
    }

    nonisolated static func copyFile(_ p: NSItemProvider, type: UTType, into dir: URL) async throws -> SharedItem {
        let suggested = p.suggestedName
        return try await withCheckedThrowingContinuation { cont in
            _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { url, error in
                // the file only lasts until this returns: copy it now
                guard let url else {
                    cont.resume(throwing: error ?? CocoaError(.fileReadUnknown))
                    return
                }
                do {
                    var name = url.lastPathComponent
                    if let s = suggested, !s.isEmpty {
                        let ext = url.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "") : url.pathExtension
                        name = (s as NSString).pathExtension.isEmpty && !ext.isEmpty ? "\(s).\(ext)" : s
                    }
                    cont.resume(returning: try copyLocal(url, into: dir, name: name, type: type))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }

    /// Copies a file into the job's folder under a safe, unique name.
    nonisolated static func copyLocal(_ url: URL, into dir: URL, name: String? = nil, type: UTType? = nil) throws -> SharedItem {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let safe = uniqueName(safeName(name ?? url.lastPathComponent), in: dir)
        let dest = dir.appendingPathComponent(safe)
        try FileManager.default.copyItem(at: url, to: dest)
        let size = (try? dest.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        let t = UTType(filenameExtension: dest.pathExtension) ?? type
        return SharedItem(kind: .file, name: safe, mime: t?.preferredMIMEType ?? "application/octet-stream", size: size)
    }

    nonisolated static func safeName(_ name: String) -> String {
        var s = String(name.unicodeScalars.map { c -> Character in
            c == "/" || c == "\\" || c == ":" || c.value < 0x20 || c.value == 0x7F ? "_" : Character(c)
        }).trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix(".") { s.removeFirst() }
        if s.isEmpty { s = "file" }
        if s == "job.json" { s = "job (2).json" }
        return String(s.suffix(120))
    }

    nonisolated static func uniqueName(_ name: String, in dir: URL) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.appendingPathComponent(name).path) { return name }
        let ext = (name as NSString).pathExtension
        let base = ext.isEmpty ? name : String(name.dropLast(ext.count + 1))
        var n = 2
        while true {
            let c = ext.isEmpty ? "\(base) (\(n))" : "\(base) (\(n)).\(ext)"
            if !fm.fileExists(atPath: dir.appendingPathComponent(c).path) { return c }
            n += 1
        }
    }
}
