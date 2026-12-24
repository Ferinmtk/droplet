import SwiftUI
import UIKit
import DropletKit

/// A device's connection, as the screens show it.
enum LinkState: Equatable {
    case offline
    case connecting
    case connected
    /// it doesn't know this iPhone any more or another reason in words
    case problem(String)
}

/// Clipboard text a device sent: in memory only, never stored (it may be a password).
struct Clip: Identifiable, Equatable {
    let id = UUID()
    let fp: String
    let name: String
    let text: String
    let ts: Double
    var fresh = true
}

/// One file on its way, either direction.
struct Transfer: Identifiable, Equatable {
    let id: String          // "in-<file id>" or "out-<random>"
    var fileId: String?
    let incoming: Bool
    var name: String
    var done: Int64
    var total: Int64
    /// set when it has ended: "Dropped in ✓ · 3 MB", "Cancelled", "Not sent: …"
    var ended: String?
    var rate: Double = 0
    var succeeded = false
}

/// Everything the screens need and keeping a connection to each paired device while the app
/// is open (app.js, natively). The protocol itself is DropletKit's `Session`.
@MainActor
final class AppModel: ObservableObject {
    let store: Store
    let identity: Identity?
    let startError: String?

    @Published private(set) var peers: [Peer] = []
    @Published private(set) var states: [String: LinkState] = [:]
    @Published private(set) var remotes: [String: RemotePerm] = [:]
    @Published private(set) var clips: [Clip] = []
    @Published private(set) var transfers: [String: [Transfer]] = [:]
    @Published private(set) var revision = 0
    @Published var myName: String
    @Published var toast: String?
    @Published var path: [Route] = []

    enum Route: Hashable {
        case pair(String?)
        case device(String)
    }

    private var sessions: [String: Session] = [:]
    private var retries: [String: Task<Void, Never>] = [:]
    private var active = false
    private var toastTask: Task<Void, Never>?
    private var lastProgress: [String: (Date, Int64)] = [:]
    private let finder = PeerFinder()
    static let clipsPerPeer = 5

    init() {
        store = Store.standard()
        do {
            identity = try Identity.loadOrCreate(KeychainKeyStore())
            startError = nil
        } catch {
            identity = nil
            startError = "droplet couldn't make its key: \(error.localizedDescription)"
        }
        myName = store.setting("name") ?? UIDevice.current.model
        peers = store.peers
        sharePeers()
        finder.onFound = { [weak self] fp, address in
            Task { @MainActor in self?.found(fp, at: address) }
        }
    }

    // MARK: lifecycle

    func setActive(_ on: Bool) {
        active = on
        if on {
            finder.start()
            finder.refresh()
            connectAll()
        } else {
            finder.stop()
            disconnectAll()
        }
    }

    func showToast(_ text: String, seconds: Double = 3.5) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            if !Task.isCancelled { self?.toast = nil }
        }
    }

    // MARK: devices

    func peer(_ fp: String) -> Peer? { peers.first { $0.fp == fp } }
    func state(_ fp: String) -> LinkState { states[fp] ?? .offline }
    func session(_ fp: String) -> Session? { sessions[fp] }

    private func reloadPeers() {
        peers = store.peers
        sharePeers()
    }

    /// The Share extension's list of devices (in the App Group: fingerprint, name and Pause only).
    private func sharePeers() {
        SharedBox.writePeers(peers.map { SharedPeer(fp: $0.fp, name: $0.shown, paused: $0.paused) })
    }

    func save(_ p: Peer) {
        store.put(p)
        reloadPeers()
    }

    /// Why `cap` can't be used with this device now, in words; nil if it can.
    func blocked(_ p: Peer, _ cap: String?) -> String? {
        if p.paused { return "You paused sharing with it." }
        guard state(p.fp) == .connected, let r = remotes[p.fp] else { return nil }
        if r.paused { return "\(p.name) paused sharing with this iPhone." }
        if let cap, r.allow[cap] == false {
            let noun = ["clipboard": "the clipboard", "files": "files", "chat": "messages"][cap] ?? cap
            return "\(p.name) doesn't take \(noun) from this iPhone."
        }
        return nil
    }

    func stateText(_ p: Peer) -> String {
        if p.paused { return "Paused: nothing is shared with it" }
        switch state(p.fp) {
        case .connected:
            if remotes[p.fp]?.paused == true { return "Paused by \(p.name)" }
            return "Connected"
        case .connecting: return "Connecting…"
        case .problem(let why): return why
        case .offline: return "Not reachable: is droplet open on it, on this Wi-Fi?"
        }
    }

    func setPaused(_ p: Peer, _ on: Bool) {
        var p = store.peer(p.fp) ?? p
        p.paused = on
        save(p)
        if let s = sessions[p.fp] { Task { await s.setPaused(on) } }
        showToast(on ? "Paused \(p.shown): nothing goes to it or comes from it until you resume." : "Resumed \(p.shown).")
    }

    func rename(to raw: String) throws {
        let name = try Check.name(raw)
        myName = name
        store.set("name", name)
        for s in sessions.values { Task { await s.sendRename(name) } }
        showToast("This iPhone is called \(name) now.")
    }

    func setNickname(_ p: Peer, _ raw: String) throws {
        let nick = try Check.name(raw, what: "A nickname", emptyOk: true)
        var p = store.peer(p.fp) ?? p
        p.nickname = nick.isEmpty ? nil : nick
        save(p)
        showToast(nick.isEmpty ? "\(p.name) goes by its own name again." : "\(p.name) is called \(nick) on this iPhone.")
    }

    func unpair(_ p: Peer) {
        if let s = sessions[p.fp] { Task { await s.sendUnpair() } }
        forget(p)
        showToast("Unpaired \(p.shown).")
    }

    private func forget(_ p: Peer) {
        retries.removeValue(forKey: p.fp)?.cancel()
        if let s = sessions.removeValue(forKey: p.fp) { Task { await s.close() } }
        states[p.fp] = nil
        remotes[p.fp] = nil
        clips.removeAll { $0.fp == p.fp }
        transfers[p.fp] = nil
        store.remove(peer: p.fp)
        reloadPeers()
        path.removeAll { $0 == .device(p.fp) }
    }

    // MARK: connections

    func connectAll() { for p in peers { connect(p) } }

    private func disconnectAll() {
        for t in retries.values { t.cancel() }
        retries.removeAll()
        for s in sessions.values { Task { await s.close() } }
    }

    func connect(_ p: Peer) {
        guard active, let identity, sessions[p.fp] == nil, state(p.fp) != .connecting else { return }
        retries.removeValue(forKey: p.fp)?.cancel()
        states[p.fp] = .connecting
        let s = Session(peer: p.target, identity: identity, myName: myName, connector: RTCConnector.shared)
        Task {
            do {
                try await s.open()
                try await s.auth()
            } catch {
                await s.close()
                guard store.peer(p.fp) != nil else { return }
                if let e = error as? SessionError, e.unpaired {
                    states[p.fp] = .problem("That device doesn't know this iPhone any more: pair again.")
                    return
                }
                states[p.fp] = .offline
                retry(p.fp, after: 5)
                return
            }
            guard store.peer(p.fp) != nil, active else { await s.close(); return }
            await attach(fp: p.fp, s)
        }
    }

    private func retry(_ fp: String, after seconds: Double) {
        retries[fp]?.cancel()
        guard active else { return }
        retries[fp] = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
            guard !Task.isCancelled, let self, let p = self.store.peer(fp) else { return }
            self.retries[fp] = nil
            self.connect(p)
        }
    }

    /// The network says a paired device is at `address` now: try it first.
    private func found(_ fp: String, at address: String) {
        guard var p = store.peer(fp) else { return }
        if p.prefer(address) { save(p) }
        if state(fp) == .offline {
            retries.removeValue(forKey: fp)?.cancel()
            connect(p)
        }
    }

    /// A session that has proved who we are: a link like any other.
    func attach(fp: String, _ s: Session) async {
        guard var p = store.peer(fp) else { await s.close(); return }
        sessions[fp] = s
        let store = self.store
        await s.setKeepFile { f in
            _ = try store.keep(f.url, id: f.id, fp: fp, name: f.name, size: f.size, mime: f.mime)
        }
        await s.setFreeSpace {
            let v = try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            return v?.volumeAvailableCapacityForImportantUsage
        }
        // our own Pause, kept across launches: refuse from the first message and tell the device
        if p.paused { await s.setPaused(true) }
        if let name = await s.helloName, name != p.name { p.name = name }
        if let a = await s.address { _ = p.prefer(a) }
        save(p)
        remotes[fp] = await s.remote
        states[fp] = .connected
        Task { [weak self] in
            for await e in s.events {
                guard let self else { return }
                self.handle(e, fp: fp, s)
            }
        }
    }

    private func handle(_ e: SessionEvent, fp: String, _ s: Session) {
        guard let p = store.peer(fp) else { return }
        let here = path.last == .device(fp)
        switch e {
        case .closed:
            if sessions[fp] === s { sessions[fp] = nil }
            if store.peer(fp) != nil {
                states[fp] = .offline
                retry(fp, after: 2)
            }
            for t in transfers[fp] ?? [] where t.ended == nil {
                update(fp, t.id) { $0.ended = $0.incoming ? "Didn't finish. Try again" : "Not sent: the connection closed" }
            }
        case .ready(_, let r):
            remotes[fp] = r
        case .perm(let r):
            remotes[fp] = r
        case .text(let id, let body, let ts):
            let key = "\(fp):in:\(id)"
            guard store.message(key) == nil else { return }
            store.put(ChatMessage(id: key, fp: fp, dir: "in", body: body, ts: ts))
            revision += 1
            if !here { showToast("\(p.shown): \(body.prefix(80))") }
        case .link(let id, let url, let ts):
            let key = "\(fp):in:\(id)"
            guard store.message(key) == nil else { return }
            store.put(ChatMessage(id: key, fp: fp, dir: "in", kind: "link", body: url, ts: ts))
            revision += 1
            if !here { showToast("\(p.shown) sent a link: open it from its messages") }
        case .fileStart(let id, let name, let size):
            upsert(fp, Transfer(id: "in-\(id)", fileId: id, incoming: true, name: name, done: 0, total: size))
        case .fileProgress(let id, _, let got, let size):
            progress(fp, "in-\(id)", got, size)
        case .fileCancelled(let id, _, let byUs):
            update(fp, "in-\(id)") { $0.ended = byUs ? "Cancelled" : "Cancelled by \(p.shown)" }
        case .fileReceived(let id, let name, _):
            transfers[fp]?.removeAll { $0.id == "in-\(id)" }
            revision += 1
            Haptics.success()
            if !here { showToast("\(p.shown) sent \(name)") }
        case .refusedFile(let id, let name, let size):
            upsert(fp, Transfer(id: "in-\(id)", fileId: id, incoming: true, name: name, done: 0, total: size, ended: "Not taken: you paused this device"))
        case .refused:
            break
        case .rename(let name):
            var q = p
            q.name = name
            save(q)
        case .ring:
            Haptics.tap()
            showToast("\(p.shown) is looking for this iPhone", seconds: 8)
        case .clip(let text):
            gotClip(p, text, seen: here)
        case .unpair:
            forget(p)
            showToast("\(p.shown) unpaired this iPhone.")
        }
    }

    // MARK: clipboard

    private func gotClip(_ p: Peer, _ text: String, seen: Bool) {
        clips.removeAll { $0.fp == p.fp && $0.text == text }
        clips.insert(Clip(fp: p.fp, name: p.shown, text: text, ts: Wire.now(), fresh: !seen), at: 0)
        var mine = 0
        clips = clips.filter { c in
            guard c.fp == p.fp else { return true }
            mine += 1
            return mine <= AppModel.clipsPerPeer
        }
        if !seen && !path.isEmpty { showToast("\(p.shown) sent its clipboard") }
    }

    func copy(_ c: Clip) {
        UIPasteboard.general.string = c.text
        if let i = clips.firstIndex(of: c) { clips[i].fresh = false }
        Haptics.tap()
        showToast("Copied: paste it anywhere.")
    }

    func dismiss(_ c: Clip) { clips.removeAll { $0.id == c.id } }

    func markClipsSeen(_ fp: String) {
        for i in clips.indices where clips[i].fp == fp { clips[i].fresh = false }
    }

    /// Sends this iPhone's clipboard on a tap (iOS may ask first).
    func sendClipboard(_ p: Peer) async {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            showToast("There's no text on the clipboard to send.")
            return
        }
        guard let s = sessions[p.fp] else { showToast("Not connected to \(p.shown)."); return }
        do {
            _ = try await s.sendClip(text)
            showToast("Sent to \(p.shown): it's on its clipboard.")
        } catch {
            showToast("Not sent to \(p.shown): \(error.localizedDescription)", seconds: 5)
        }
    }

    // MARK: messages, links and files

    func messages(_ fp: String) -> [ChatMessage] { store.messages(for: fp) }
    func received(_ fp: String) -> [ReceivedFile] { store.files(for: fp) }

    func sendText(_ p: Peer, _ body: String) async {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        var m = ChatMessage(id: "\(p.fp):out:\(UUID().uuidString)", fp: p.fp, dir: "out", body: text)
        do {
            guard let s = sessions[p.fp] else { throw SessionError("not connected") }
            _ = try await s.sendText(text)
        } catch {
            m.state = "failed"
            m.error = error.localizedDescription
        }
        store.put(m)
        revision += 1
    }

    /// Returns nil when sent, else why it couldn't be.
    func sendLink(_ p: Peer, _ raw: String) async -> String? {
        guard let url = Check.webUrl(raw) else { return "Only web links (http:// or https://) can be sent." }
        var m = ChatMessage(id: "\(p.fp):out:\(UUID().uuidString)", fp: p.fp, dir: "out", kind: "link", body: url)
        do {
            guard let s = sessions[p.fp] else { throw SessionError("not connected") }
            let how = try await s.sendLink(url)
            showToast(how == "link" ? "Sent to \(p.shown): it opens there if it's yours." : "Sent to \(p.shown) as a message.")
        } catch {
            m.state = "failed"
            m.error = error.localizedDescription
        }
        store.put(m)
        revision += 1
        return nil
    }

    /// Sends files, one after another, streamed from where they are. `cleanup` runs after each
    /// (to stop security-scoped access or delete a temporary copy).
    func sendFiles(_ p: Peer, _ files: [(url: URL, name: String, mime: String, cleanup: () -> Void)]) {
        for f in files {
            let key = "out-\(UUID().uuidString)"
            let size = (try? f.url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
            upsert(p.fp, Transfer(id: key, incoming: false, name: f.name, done: 0, total: size))
            guard let s = sessions[p.fp] else {
                update(p.fp, key) { $0.ended = "Not sent: not connected" }
                f.cleanup()
                continue
            }
            let fp = p.fp
            Task {
                defer { f.cleanup() }
                do {
                    _ = try await s.sendFile(url: f.url, name: f.name, mime: f.mime, onStart: { id in
                        Task { @MainActor in self.update(fp, key) { $0.fileId = id } }
                    }, progress: { n in
                        Task { @MainActor in self.progress(fp, key, n, size) }
                    })
                    update(fp, key) {
                        $0.done = size
                        $0.succeeded = true
                        $0.ended = "Dropped in ✓ · \(Format.size(size))"
                    }
                    Haptics.success()
                } catch {
                    let e = error as? SessionError
                    update(fp, key) { $0.ended = e?.cancelled == true ? error.localizedDescription : "Not sent: \(error.localizedDescription)" }
                }
            }
        }
    }

    func cancel(_ fp: String, _ t: Transfer) {
        guard let id = t.fileId, let s = sessions[fp] else { return }
        Task { await s.cancel(id) }
    }

    func clearEnded(_ fp: String) { transfers[fp]?.removeAll { $0.ended != nil } }

    func deleteReceived(_ f: ReceivedFile) {
        store.delete(file: f.id)
        revision += 1
    }

    private func upsert(_ fp: String, _ t: Transfer) {
        var list = transfers[fp] ?? []
        if let i = list.firstIndex(where: { $0.id == t.id }) { list[i] = t } else { list.append(t) }
        transfers[fp] = list
    }

    private func update(_ fp: String, _ id: String, _ f: (inout Transfer) -> Void) {
        guard var list = transfers[fp], let i = list.firstIndex(where: { $0.id == id }) else { return }
        f(&list[i])
        transfers[fp] = list
    }

    /// At most 4 redraws a second, with the speed over the last half second or so.
    private func progress(_ fp: String, _ id: String, _ done: Int64, _ total: Int64) {
        let now = Date()
        if let last = lastProgress[id], now.timeIntervalSince(last.0) < 0.25, done < total { return }
        let prev = lastProgress[id]
        lastProgress[id] = (now, done)
        update(fp, id) { t in
            if let prev {
                let (at, d0) = prev
                let dt = now.timeIntervalSince(at)
                if dt > 0 { t.rate = t.rate == 0 ? Double(done - d0) / dt : 0.7 * t.rate + 0.3 * Double(done - d0) / dt }
            }
            t.done = done
            t.total = total
        }
    }
}
