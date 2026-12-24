import Foundation

/// What the app and its Share extension both see: the App Group container.
///
/// The app writes a short list of its paired devices there (fingerprint, name, paused: never
/// the key or addresses). The Share extension reads it to show the devices and leaves each
/// share there as a job: a folder in `Outbox/` with the files and a `job.json`. The app sends
/// the jobs when it's open and connected, then deletes them.
///
/// The group's id is `group.dev.droplet.app` in `project.yml`, but SideStore and AltStore
/// sign with a free Apple ID by giving the app a new id (`dev.droplet.app.<TEAMID>`) and the
/// group too (`group.dev.droplet.app.<TEAMID>`). So the group is looked up at run time:
/// first in the provisioning profile the app was signed with, then from the bundle id.
enum SharedBox {
    static let baseGroup = "group.dev.droplet.app"

    /// The container, or nil when there's no App Group (a build that wasn't signed with one).
    static let container: URL? = {
        let fm = FileManager.default
        for id in groupCandidates() {
            guard let url = fm.containerURL(forSecurityApplicationGroupIdentifier: id) else { continue }
            // make sure it's really ours: some iOS versions hand back a path for any id
            let probe = url.appendingPathComponent(".droplet")
            if (try? fm.createDirectory(at: probe, withIntermediateDirectories: true)) != nil,
               fm.isWritableFile(atPath: probe.path) {
                return url
            }
        }
        return nil
    }()

    static var outbox: URL? { container?.appendingPathComponent("Outbox", isDirectory: true) }
    static var peersFile: URL? { container?.appendingPathComponent("peers.json") }

    /// Group ids to try, most likely first.
    static func groupCandidates() -> [String] {
        var ids = profileGroups()
        // the app's own bundle id: `dev.droplet.app` or `dev.droplet.app.<TEAMID>`; in the
        // extension, the same with `.share` at the end
        if var bid = Bundle.main.bundleIdentifier {
            if Bundle.main.bundleURL.pathExtension == "appex", let dot = bid.lastIndex(of: ".") {
                bid = String(bid[..<dot])
            }
            ids.append("group." + bid)
        }
        ids.append(baseGroup)
        var seen = Set<String>()
        return ids.filter { seen.insert($0).inserted }
    }

    /// The App Groups in `embedded.mobileprovision` (the profile the app was signed with).
    /// It's a signed plist: the XML sits as it is inside the signature.
    static func profileGroups() -> [String] {
        guard let url = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let data = try? Data(contentsOf: url),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.lowerBound..<data.endIndex),
              let plist = try? PropertyListSerialization.propertyList(from: data[start.lowerBound..<end.upperBound], format: nil) as? [String: Any],
              let ent = plist["Entitlements"] as? [String: Any],
              let groups = ent["com.apple.security.application-groups"] as? [String] else { return [] }
        // ours first
        return groups.sorted { a, b in a.hasPrefix(baseGroup) && !b.hasPrefix(baseGroup) }
    }
}

/// A paired device as the Share extension sees it.
struct SharedPeer: Codable, Identifiable, Equatable {
    var fp: String
    var name: String
    var paused: Bool
    var id: String { fp }
}

/// One thing shared: a file in the job's folder, a web link or text.
struct SharedItem: Codable, Equatable {
    enum Kind: String, Codable { case file, link, text }
    var kind: Kind
    /// file: its name in the job's folder (also the name it's sent with)
    var name: String?
    var mime: String?
    var size: Int64?
    /// link: the URL; text: the text
    var body: String?
}

/// A share waiting to be sent: what and to which devices. `targets` loses each device once
/// everything has gone to it; the job's folder goes when none are left.
struct SharedJob: Codable, Identifiable, Equatable {
    var id: String
    var created: Double
    var targets: [String]
    var items: [SharedItem]
    /// how many of `items` each device has had (set by the app as it sends)
    var sent: [String: Int]? = nil
}

extension SharedBox {
    static func writePeers(_ peers: [SharedPeer]) {
        guard let url = peersFile, let d = try? JSONEncoder().encode(peers) else { return }
        try? d.write(to: url, options: .atomic)
    }

    static func readPeers() -> [SharedPeer] {
        guard let url = peersFile, let d = try? Data(contentsOf: url) else { return [] }
        return (try? JSONDecoder().decode([SharedPeer].self, from: d)) ?? []
    }

    /// A new job's folder, to copy files into before `commit` makes it a job.
    static func stage() throws -> URL {
        guard let outbox else { throw CocoaError(.fileNoSuchFile) }
        let dir = outbox.appendingPathComponent(".staging-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Makes a staged folder a job the app will see: job.json written, folder renamed.
    static func commit(_ staged: URL, _ job: SharedJob) throws {
        guard let outbox else { throw CocoaError(.fileNoSuchFile) }
        try JSONEncoder().encode(job).write(to: staged.appendingPathComponent("job.json"), options: .atomic)
        try FileManager.default.moveItem(at: staged, to: outbox.appendingPathComponent(job.id, isDirectory: true))
    }

    /// Jobs waiting, oldest first. Staging folders left behind for more than a day are cleared.
    static func jobs() -> [(job: SharedJob, dir: URL)] {
        guard let outbox else { return [] }
        let fm = FileManager.default
        let dirs = (try? fm.contentsOfDirectory(at: outbox, includingPropertiesForKeys: [.creationDateKey])) ?? []
        var out: [(SharedJob, URL)] = []
        for dir in dirs {
            if dir.lastPathComponent.hasPrefix(".staging-") {
                let made = (try? dir.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? Date()
                if made.timeIntervalSinceNow < -86_400 { try? fm.removeItem(at: dir) }
                continue
            }
            guard let d = try? Data(contentsOf: dir.appendingPathComponent("job.json")),
                  let job = try? JSONDecoder().decode(SharedJob.self, from: d) else { continue }
            out.append((job, dir))
        }
        return out.sorted { $0.0.created < $1.0.created }
    }

    static func save(_ job: SharedJob, in dir: URL) {
        try? JSONEncoder().encode(job).write(to: dir.appendingPathComponent("job.json"), options: .atomic)
    }

    static func remove(_ dir: URL) { try? FileManager.default.removeItem(at: dir) }
}
