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
    /// things shared from other apps (the Share sheet) still to send, by device
    @Published private(set) var waiting: [String: Int] = [:]
    /// save received photos and videos to Photos as they arrive (off unless turned on)
    @Published private(set) var autoSave = false

    enum Route: Hashable {
        case pair(String?)
        case device(String)
    }

    private var sessions: [String: Session] = [:]
    private var retries: [String: Task<Void, Never>] = [:]
    private var active = false
    private var toastTask: Task<Void, Never>?
    private var lastProgress: [String: (Date, Int64)] = [:]
    private var draining: Set<String> = []
    /// the time iOS gives to finish after droplet leaves the screen
    private var background: UIBackgroundTaskIdentifier = .invalid
    private var backgroundWatch: Task<Void, Never>?
    /// files from this iPhone that stopped when droplet left the screen: sent again on return
    private var held: [String: [(key: String, url: URL, name: String, mime: String, cleanup: () -> Void)]] = [:]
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
        autoSave = store.setting("autoSavePhotos") == "1"
        peers = store.peers
        sharePeers()
        finder.onFound = { [weak self] fp, address in
            Task { @MainActor in self?.found(fp, at: address) }
        }
    }

    // MARK: lifecycle

    func setActive(_ on: Bool) {
        guard on != active else { return }
        active = on
        if on {
            endBackground()
            finder.start()
            finder.refresh()
            connectAll()
            sendShared()
            for fp in held.keys where state(fp) == .connected { resendHeld(fp) }
        } else {
            finder.stop()
            if busy { keepGoingInBackground() } else { disconnectAll() }
        }
    }

    /// A file on its way in or out, or shared things still being sent.
    private var busy: Bool {
        !draining.isEmpty || transfers.values.contains { $0.contains { $0.ended == nil } }
    }

    /// droplet has left the screen in the middle of a transfer: iOS gives it about 30 seconds
    /// more. It finishes in that time if it can; else it stops cleanly and starts the file
    /// again when droplet is back (the protocol has no resume within a file).
    private func keepGoingInBackground() {
        guard background == .invalid else { return }
        background = UIApplication.shared.beginBackgroundTask(withName: "droplet transfer") { [weak self] in
            // iOS calls this on the main thread and wants the task ended before it returns
            MainActor.assumeIsolated { self?.stopInBackground() }
        }
        backgroundWatch = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                if !self.busy { self.stopInBackground(); return }
            }
        }
    }

    /// Time's up or everything finished: close the connections while droplet is away.
    private func stopInBackground() {
        guard !active else { return }
        disconnectAll()
        endBackground()
    }

    private func endBackground() {
        backgroundWatch?.cancel()
        backgroundWatch = nil
        if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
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
        if !on { sendShared(p.fp) }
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
        for h in held.removeValue(forKey: p.fp) ?? [] { h.cleanup() }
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
        await s.setKeepFile { [weak self] f in
            let kept = try store.keep(f.url, id: f.id, fp: fp, name: f.name, size: f.size, mime: f.mime)
            Task { @MainActor in self?.autoSaved(kept) }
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
        resendHeld(fp)
        sendShared(fp)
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

    @discardableResult
    func sendText(_ p: Peer, _ body: String) async -> Bool {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return true }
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
        return m.state == nil
    }

    /// Returns nil when sent, else why it couldn't be.
    func sendLink(_ p: Peer, _ raw: String) async -> String? {
        guard let url = Check.webUrl(raw) else { return "Only web links (http:// or https://) can be sent." }
        await deliverLink(p, url)
        return nil
    }

    @discardableResult
    private func deliverLink(_ p: Peer, _ url: String) async -> Bool {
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
        return m.state == nil
    }

    /// Sends files, one after another, streamed from where they are. `cleanup` runs after each
    /// (to stop security-scoped access or delete a temporary copy).
    func sendFiles(_ p: Peer, _ files: [(url: URL, name: String, mime: String, cleanup: () -> Void)]) {
        for f in files { send(p.fp, f) }
    }

    private func send(_ fp: String, _ f: (url: URL, name: String, mime: String, cleanup: () -> Void)) {
        let key = "out-\(UUID().uuidString)"
        Task {
            let ok = await sendFile(fp, url: f.url, name: f.name, mime: f.mime, key: key)
            if !ok, !active, store.peer(fp) != nil, transfers[fp]?.first(where: { $0.id == key })?.ended?.hasPrefix("Not sent") == true {
                // stopped because droplet left the screen: keep it for when it's back
                update(fp, key) { $0.ended = "Paused while droplet is away. It starts again when you're back." }
                held[fp, default: []].append((key, f.url, f.name, f.mime, f.cleanup))
                return
            }
            f.cleanup()
        }
    }

    private func resendHeld(_ fp: String) {
        guard active, let list = held.removeValue(forKey: fp) else { return }
        for h in list {
            transfers[fp]?.removeAll { $0.id == h.key }
            send(fp, (h.url, h.name, h.mime, h.cleanup))
        }
    }

    /// One file, with its row in the transfers list. True once the device has it.
    @discardableResult
    private func sendFile(_ fp: String, url: URL, name: String, mime: String, key: String = "out-\(UUID().uuidString)") async -> Bool {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { Int64($0) } ?? 0
        upsert(fp, Transfer(id: key, incoming: false, name: name, done: 0, total: size))
        guard let s = sessions[fp] else {
            update(fp, key) { $0.ended = "Not sent: not connected" }
            return false
        }
        do {
            _ = try await s.sendFile(url: url, name: name, mime: mime, onStart: { id in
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
            return true
        } catch {
            let e = error as? SessionError
            update(fp, key) { $0.ended = e?.cancelled == true ? error.localizedDescription : "Not sent: \(error.localizedDescription)" }
            return false
        }
    }

    // MARK: things shared from other apps

    /// Counts what the Share sheet left for each device.
    func refreshWaiting() {
        var w: [String: Int] = [:]
        for (job, _) in SharedBox.jobs() {
            for fp in job.targets {
                w[fp, default: 0] += job.items.count - (job.sent?[fp] ?? 0)
            }
        }
        waiting = w
    }

    /// Sends what was shared to every connected device (after the Share sheet opened the app).
    func sendShared() {
        refreshWaiting()
        for p in peers where state(p.fp) == .connected { sendShared(p.fp) }
    }

    /// Sends a device what the Share sheet left for it, oldest first. Each item sent is noted in
    /// the job, so a broken connection carries on from the next one when it's back.
    private func sendShared(_ fp: String) {
        guard !draining.contains(fp), let s = sessions[fp], let p = store.peer(fp), !p.paused,
              SharedBox.jobs().contains(where: { $0.job.targets.contains(fp) }) else { return }
        draining.insert(fp)
        Task {
            defer {
                draining.remove(fp)
                refreshWaiting()
            }
            var sentAny = false
            jobs: for (first, dir) in SharedBox.jobs() where first.targets.contains(fp) {
                // read it afresh: sending to another device may have changed it meanwhile
                guard var job = SharedBox.jobs().first(where: { $0.job.id == first.id })?.job else { continue }
                while (job.sent?[fp] ?? 0) < job.items.count {
                    guard sessions[fp] === s, store.peer(fp)?.paused == false else { break jobs }
                    let item = job.items[job.sent?[fp] ?? 0]
                    let ok: Bool
                    switch item.kind {
                    case .file:
                        let name = item.name ?? "file"
                        ok = await sendFile(fp, url: dir.appendingPathComponent(name), name: name, mime: item.mime ?? "application/octet-stream")
                    case .link:
                        ok = await deliverLink(p, item.body ?? "")
                    case .text:
                        ok = await sendText(p, item.body ?? "")
                    }
                    guard ok else { break jobs }
                    sentAny = true
                    guard let now = SharedBox.jobs().first(where: { $0.job.id == job.id })?.job else { break jobs }
                    job = now
                    var sent = job.sent ?? [:]
                    sent[fp] = (sent[fp] ?? 0) + 1
                    job.sent = sent
                    SharedBox.save(job, in: dir)
                    refreshWaiting()
                }
                // everything has gone to this device
                job.targets.removeAll { $0 == fp }
                job.sent?[fp] = nil
                if job.targets.isEmpty { SharedBox.remove(dir) } else { SharedBox.save(job, in: dir) }
            }
            if sentAny && path.last != .device(fp) { showToast("Sent what you shared to \(p.shown).") }
        }
    }

    func cancel(_ fp: String, _ t: Transfer) {
        guard let id = t.fileId, let s = sessions[fp] else { return }
        Task { await s.cancel(id) }
    }

    func clearEnded(_ fp: String) { transfers[fp]?.removeAll { $0.ended != nil } }

    // MARK: Photos

    func setAutoSave(_ on: Bool) async {
        if on, !(await PhotoSaver.allowed()) {
            autoSave = false
            showToast(PhotoSaver.Refused().errorDescription ?? "", seconds: 6)
            return
        }
        autoSave = on
        store.set("autoSavePhotos", on ? "1" : nil)
    }

    func saveToPhotos(_ f: ReceivedFile, quiet: Bool = false) async {
        guard let kind = PhotoSaver.kind(name: f.name, mime: f.mime) else { return }
        do {
            try await PhotoSaver.save(store.url(of: f), name: f.name, kind: kind)
            if !quiet { showToast("Saved to Photos.") }
        } catch {
            showToast("Not saved to Photos: \(error.localizedDescription)", seconds: 6)
        }
    }

    private func autoSaved(_ f: ReceivedFile) {
        guard autoSave, PhotoSaver.kind(name: f.name, mime: f.mime) != nil else { return }
        Task { await saveToPhotos(f, quiet: true) }
    }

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
