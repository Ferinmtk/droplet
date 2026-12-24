import Foundation

/// Checks ported from proto.js: web links, names and the other device's permissions.
public enum Check {
    /// JavaScript's \s
    static func isJSSpace(_ v: UInt32) -> Bool {
        switch v {
        case 0x09...0x0D, 0x20, 0xA0, 0x1680, 0x2000...0x200A, 0x2028, 0x2029, 0x202F, 0x205F, 0x3000, 0xFEFF: return true
        default: return false
        }
    }

    /// control and invisible characters a name or link may not hold (proto.js); `allowTabNewline`
    /// for names, which allow \t and \n (they're collapsed as spaces)
    static func isHidden(_ v: UInt32, allowTabNewline: Bool) -> Bool {
        if allowTabNewline && (v == 0x09 || v == 0x0A) { return false }
        switch v {
        case 0x00...0x1F, 0x7F...0x9F, 0xAD, 0x200B...0x200F, 0x202A...0x202E, 0x2066...0x2069, 0xFEFF: return true
        default: return false
        }
    }

    /// A web link that may be sent and opened: http or https, with a host, no spaces or control
    /// characters, at most 2048 characters. Anything else never is.
    public static func webUrl(_ value: Any?) -> String? {
        guard let v = value as? String else { return nil }
        let t = trimJS(v)
        let lower = t.lowercased()
        guard lower.hasPrefix("http://") || lower.hasPrefix("https://"), t.utf16.count <= 2048 else { return nil }
        if t.unicodeScalars.contains(where: { isJSSpace($0.value) || isHidden($0.value, allowTabNewline: false) }) { return nil }
        guard let u = URLComponents(string: t), let scheme = u.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = u.host, !host.isEmpty else { return nil }
        return t
    }

    static func trimJS(_ s: String) -> String {
        var scalars = Array(s.unicodeScalars)
        while let f = scalars.first, isJSSpace(f.value) || f.value == 0x0A { scalars.removeFirst() }
        while let l = scalars.last, isJSSpace(l.value) || l.value == 0x0A { scalars.removeLast() }
        var out = String.UnicodeScalarView()
        out.append(contentsOf: scalars)
        return String(out)
    }

    public struct NameError: LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// A name typed here (this iPhone's, or a nickname): spaces collapsed, 1 to 40 characters,
    /// no control characters. Throws with the reason.
    public static func name(_ v: String, what: String = "The name", emptyOk: Bool = false) throws -> String {
        if v.unicodeScalars.contains(where: { isHidden($0.value, allowTabNewline: true) }) {
            throw NameError(message: "\(what) can't hold control characters.")
        }
        var words: [String] = []
        var cur = String.UnicodeScalarView()
        for s in v.unicodeScalars {
            if isJSSpace(s.value) {
                if !cur.isEmpty { words.append(String(cur)); cur = String.UnicodeScalarView() }
            } else { cur.append(s) }
        }
        if !cur.isEmpty { words.append(String(cur)) }
        let t = words.joined(separator: " ")
        if t.isEmpty && !emptyOk { throw NameError(message: "\(what) can't be empty.") }
        if t.unicodeScalars.count > 40 { throw NameError(message: "\(what) can be 40 characters at most.") }
        return t
    }
}

/// How the other device treats this iPhone (docs/mesh.md §9.9): what it said, a hint for the
/// screens. It enforces it itself.
public struct RemotePerm: Equatable, Sendable {
    public var paused: Bool
    public var allow: [String: Bool]
    public init(paused: Bool = false, allow: [String: Bool] = [:]) {
        self.paused = paused
        self.allow = allow
    }

    /// proto.js cleanPerm: nil unless it's an object; paused only if exactly true; allow keeps
    /// the boolean entries.
    public static func clean(_ v: Any?) -> RemotePerm? {
        guard let d = v as? [String: Any] else { return nil }
        var allow: [String: Bool] = [:]
        if let a = d["allow"] as? [String: Any] {
            for (k, x) in a { if let b = Wire.bool(x) { allow[k] = b } }
        }
        return RemotePerm(paused: Wire.bool(d["paused"]) == true, allow: allow)
    }
}
