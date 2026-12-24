import Foundation

/// Names, file names and links, checked as the reference checks them (trust.py, files.py, links.py).
public enum Names {
    public static let maxName = 40
    public static let maxURL = 2048

    /// Formatting characters that could hide or reorder text.
    static let hidden: Set<UInt32> = {
        var s = Set<UInt32>()
        for c in 0x200B...0x200F { s.insert(UInt32(c)) }
        for c in 0x202A...0x202E { s.insert(UInt32(c)) }
        for c in 0x2066...0x2069 { s.insert(UInt32(c)) }
        s.insert(0xFEFF)
        s.insert(0x00AD)
        return s
    }()

    /// Python's str.isprintable for one character.
    static func isPrintable(_ u: Unicode.Scalar) -> Bool {
        if u == " " { return true }
        switch u.properties.generalCategory {
        case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator,
             .spaceSeparator:
            return false
        default:
            return true
        }
    }

    /// Python's str.isspace for one character.
    static func isSpace(_ u: Unicode.Scalar) -> Bool {
        u.properties.isWhitespace || (0x1C...0x1F).contains(u.value)
    }

    /// Python's " ".join(s.split()).
    static func collapse(_ s: String) -> String {
        var words: [String] = []
        var cur = String.UnicodeScalarView()
        for u in s.unicodeScalars {
            if isSpace(u) {
                if !cur.isEmpty { words.append(String(cur)); cur = String.UnicodeScalarView() }
            } else {
                cur.append(u)
            }
        }
        if !cur.isEmpty { words.append(String(cur)) }
        return words.joined(separator: " ")
    }

    static func prefixScalars(_ s: String, _ n: Int) -> String {
        var v = String.UnicodeScalarView()
        for (i, u) in s.unicodeScalars.enumerated() where i < n { v.append(u) }
        return String(v)
    }

    public struct Invalid: Error, LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// A name someone typed (this device's, or a nickname): runs of white space become one,
    /// 1 to `limit` characters, no control characters.
    public static func check(_ v: String, what: String = "a name", limit: Int = maxName, emptyOK: Bool = false) throws -> String {
        for u in v.unicodeScalars {
            if (!isPrintable(u) && !" \t\n".unicodeScalars.contains(u)) || hidden.contains(u.value) {
                throw Invalid(message: "\(what) can't hold control characters")
            }
        }
        let name = collapse(v)
        if name.isEmpty && !emptyOK { throw Invalid(message: "\(what) can't be empty") }
        if name.unicodeScalars.count > limit { throw Invalid(message: "\(what) can be \(limit) characters at most") }
        return name
    }

    /// A name a peer sent, made safe to show: at most 64 printable characters.
    public static func clean(_ v: Any?, fallback: String = "") -> String {
        var s = ""
        if let str = v as? String { s = str } else if let v = v, !(v is NSNull) { s = "\(v)" }
        let collapsed = collapse(s)
        var out = String.UnicodeScalarView()
        for u in collapsed.unicodeScalars where isPrintable(u) { out.append(u) }
        let name = prefixScalars(String(out), 64)
        return name.isEmpty ? fallback : name
    }

    /// Capabilities: a sorted set of short ASCII words.
    public static func cleanCaps(_ v: Any?) -> [String] {
        var items: [Any] = []
        if let s = v as? String { items = s.split(separator: ",", omittingEmptySubsequences: false).map(String.init) }
        else if let a = v as? [Any] { items = a }
        var out = Set<String>()
        for case let c as String in items {
            let t = c.trimmingCharacters(in: .whitespaces)
            guard !t.isEmpty, t.count <= 20, t.allSatisfy({ $0.isASCII }) else { continue }
            let core = t.replacingOccurrences(of: "-", with: "")
            guard !core.isEmpty, core.allSatisfy({ $0.isLetter || $0.isNumber }) else { continue }
            out.insert(t)
        }
        return out.sorted()
    }

    /// A file name that can't escape the downloads folder or hide itself.
    public static func safeFileName(_ raw: Any?) -> String {
        let s = (raw as? String) ?? ""
        let last = s.replacingOccurrences(of: "\\", with: "/").components(separatedBy: "/").last ?? ""
        var kept = String.UnicodeScalarView()
        for u in last.unicodeScalars where isPrintable(u) && !"<>:\"|?*".unicodeScalars.contains(u) { kept.append(u) }
        var name = String(kept).trimmingCharacters(in: .whitespaces)
        while name.hasPrefix(".") { name.removeFirst() }
        name = name.trimmingCharacters(in: .whitespaces)
        if name.utf8.count > 200 {
            var stem = name, ext = ""
            if let dot = name.lastIndex(of: "."), name.distance(from: dot, to: name.endIndex) - 1 <= 16 {
                stem = String(name[..<dot])
                ext = String(name[name.index(after: dot)...])
            }
            let room = 200 - (ext.isEmpty ? 0 : ext.utf8.count + 1)
            var base = ""
            for ch in stem {
                if base.utf8.count + String(ch).utf8.count > room { break }
                base.append(ch)
            }
            name = ext.isEmpty ? base : base + "." + ext
        }
        return name.isEmpty ? "file" : name
    }

    /// The URL, trimmed, if it may be sent and opened: http or https with a host, no spaces or
    /// control characters, at most 2048 characters.
    public static func checkURL(_ v: Any?) throws -> String {
        guard let s = v as? String else { throw Invalid(message: "a link must be text") }
        let url = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if url.isEmpty { throw Invalid(message: "the link is empty") }
        if url.unicodeScalars.count > maxURL { throw Invalid(message: "that link is too long (\(maxURL) characters at most)") }
        if url.unicodeScalars.contains(where: { isSpace($0) || !isPrintable($0) }) {
            throw Invalid(message: "a link can't hold spaces or control characters")
        }
        guard let colon = url.firstIndex(of: ":") else {
            throw Invalid(message: "only web links (http:// or https://) can be sent and opened")
        }
        let scheme = url[..<colon].lowercased()
        guard scheme == "http" || scheme == "https" else {
            throw Invalid(message: "only web links (http:// or https://) can be sent and opened")
        }
        guard let comps = URLComponents(string: url), let host = comps.host, !host.isEmpty else {
            throw Invalid(message: "that link has no address in it")
        }
        return url
    }

    public static func isURL(_ v: Any?) -> Bool { (try? checkURL(v)) != nil }

    /// A chat message that's nothing but a web link: the link (for an Open button), else nil.
    public static func onlyURL(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard t.range(of: "^https?://", options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        return isURL(t) ? t : nil
    }
}
