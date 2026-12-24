import Foundation

/// Your device or someone else's (docs/mesh.md §9.9).
public enum Relation: String, Codable, CaseIterable {
    case own, other
}

/// Per-device permissions and Pause (docs/mesh.md §9.9), as the reference's perms.py.
///
/// Enforcement is local and both ways: this device checks what it sends and what it
/// accepts, whatever the peer says. What a peer says about its own switches (`perm`)
/// is only a hint.
public enum Perms {
    public static let capabilities = ["files", "chat", "clipboard", "notify", "control", "ring", "access"]

    public static let labels: [String: String] = [
        "files": "Send and receive files", "chat": "Messages", "clipboard": "Shared clipboard",
        "notify": "Notifications", "control": "Remote control", "ring": "Ring",
        "access": "SMS, files on the device and commands",
    ]

    /// The words in "<name> doesn't allow <noun> from you".
    public static let nouns: [String: String] = [
        "files": "files", "chat": "messages", "clipboard": "the clipboard", "notify": "notifications",
        "control": "remote control", "ring": "ringing", "access": "SMS, files and commands",
    ]

    /// The switch says what the peer may do here; what this device may do to the peer is the peer's.
    public static let inboundOnly: Set<String> = ["control", "ring", "access"]

    /// Always allowed, even paused.
    public static let always: Set<String> = ["hello", "welcome", "ping", "pong", "perm", "unpair", "ack", "nack",
                                             "refused", "error", "rpc-result", "cancel", "rename"]

    public static func defaults(_ relation: Relation) -> [String: Bool] {
        switch relation {
        case .own:
            return Dictionary(uniqueKeysWithValues: capabilities.map { ($0, true) })
        case .other:
            return ["files": true, "chat": true, "clipboard": false, "notify": false, "control": false,
                    "ring": true, "access": false]
        }
    }

    /// Every capability, as a bool: the relation's default where `v` doesn't say.
    public static func cleanAllow(_ v: Any?, _ relation: Relation) -> [String: Bool] {
        var out = defaults(relation)
        if let d = v as? [String: Any] {
            for c in capabilities {
                if let b = JSONCoding.bool(d[c]) ?? (d[c] as? Bool) { out[c] = b }
            }
        }
        return out
    }

    /// The capability a message needs, either way; nil when it needs none.
    public static func capability(_ msg: JSON) -> String? {
        let t = msg["t"] as? String ?? ""
        switch t {
        case "text", "link": return "chat"
        case "offer", "file", "file-end": return "files"
        case "clip": return "clipboard"
        case "notify", "notify-removed": return "notify"
        case "input", "media", "cmd": return "control"
        case "ring", "ring-stop": return "ring"
        case "rpc":
            let method = msg["method"] as? String ?? ""
            return method.hasPrefix("media.") ? "control" : "access"
        case "state":
            return (msg["kind"] as? String) == "media" ? "control" : nil
        default: return nil
        }
    }

    public enum Why: String { case paused, denied }

    public struct Refusal: Equatable {
        public let why: Why
        public let cap: String
    }

    public enum Direction { case incoming, outgoing }

    /// Whether `msg` may come from (`.incoming`) or go to (`.outgoing`) a peer with these settings.
    public static func check(_ perms: PeerPerms?, _ msg: JSON, pausedAll: Bool, _ direction: Direction) -> Refusal? {
        let t = msg["t"] as? String ?? ""
        if always.contains(t) { return nil }
        let cap = capability(msg)
        if pausedAll || (perms?.paused ?? false) { return Refusal(why: .paused, cap: cap ?? "") }
        if direction == .outgoing, let c = cap, inboundOnly.contains(c), t != "state" { return nil }
        if let c = cap, !allowed(perms, c) { return Refusal(why: .denied, cap: c) }
        return nil
    }

    public static func allowed(_ perms: PeerPerms?, _ cap: String) -> Bool {
        guard let p = perms else { return false }
        return p.allow[cap] ?? defaults(p.relation)[cap] ?? true
    }

    /// What this device tells a peer about how it treats it (`perm`).
    public static func remoteView(_ perms: PeerPerms?, pausedAll: Bool) -> JSON {
        let p = perms ?? PeerPerms()
        return ["paused": pausedAll || p.paused, "allow": cleanAllow(p.allow, p.relation)]
    }

    /// A peer's `perm`, cleaned; nil when it sent none (an older peer: everything as before).
    public static func parseRemote(_ v: Any?) -> RemotePerm? {
        guard let d = v as? [String: Any] else { return nil }
        var allow: [String: Bool] = [:]
        if let a = d["allow"] as? [String: Any] {
            for c in capabilities { if let b = JSONCoding.bool(a[c]) { allow[c] = b } }
        }
        return RemotePerm(paused: JSONCoding.bool(d["paused"]) == true, allow: allow)
    }

    public static func remoteRefuses(_ remote: RemotePerm?, _ cap: String?) -> Why? {
        guard let r = remote else { return nil }
        if r.paused { return .paused }
        if let c = cap, r.allow[c] == false { return .denied }
        return nil
    }

    /// What the sender shows: "Brian's laptop doesn't allow the clipboard from you".
    public static func refusalText(_ name: String, _ why: Why, _ cap: String?) -> String {
        if why == .paused { return "\(name) paused sharing with you" }
        return "\(name) doesn't allow \(nouns[cap ?? ""] ?? (cap ?? "that")) from you"
    }

    /// Why this device itself won't send it.
    public static func localText(_ name: String, _ why: Why, _ cap: String?, pausedAll: Bool) -> String {
        if why == .paused {
            return pausedAll ? "everything is paused on this device: resume to send" : "\(name) is paused: resume it to send"
        }
        let noun = nouns[cap ?? ""] ?? (cap ?? "that")
        return noun.prefix(1).uppercased() + noun.dropFirst() + " with \(name) is switched off here"
    }
}

/// What this device's owner decided about a peer.
public struct PeerPerms: Equatable {
    public var relation: Relation
    public var allow: [String: Bool]
    public var paused: Bool

    public init(relation: Relation = .own, allow: [String: Bool]? = nil, paused: Bool = false) {
        self.relation = relation
        self.allow = Perms.cleanAllow(allow, relation)
        self.paused = paused
    }
}

/// What a linked peer said about how it treats this device: a hint for the UI.
public struct RemotePerm: Equatable {
    public var paused: Bool
    public var allow: [String: Bool]
}
