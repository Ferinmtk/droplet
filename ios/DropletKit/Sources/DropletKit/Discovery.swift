import Foundation

/// What a device announces on the LAN as `_droplet-peer._tcp` (docs/mesh.md §2). A hint
/// only: anyone on the Wi-Fi can announce anything, and DTLS pins the real device anyway.
public struct Announcement: Equatable, Sendable {
    public var id: String
    public var fp: String
    public var name: String
    public var os: String

    /// Its TXT records, or nil if it isn't a usable peer (as the agent's discovery.parse_txt).
    public static func parse(_ txt: [String: String]) -> Announcement? {
        let id = (txt["id"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let fp = (txt["fp"] ?? "").replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces).lowercased()
        let v = (txt["v"] ?? "").trimmingCharacters(in: .whitespaces)
        let hex = { (s: String) in s.allSatisfy { "0123456789abcdef".contains($0) } }
        guard (8...64).contains(id.count), hex(id), fp.count == 64, hex(fp), !v.isEmpty, v.allSatisfy(\.isNumber) else { return nil }
        return Announcement(id: id, fp: fp, name: txt["name"] ?? id, os: txt["os"] ?? "")
    }
}
