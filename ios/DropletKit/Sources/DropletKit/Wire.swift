import Foundation

/// One JSON object per text frame (docs/iphone.md §3). Messages are open-ended dictionaries,
/// as in proto.js: unknown fields are kept and ignored.
public typealias Message = [String: Any]

public enum Wire {
    /// The most bytes in one frame on the channel (the max-message-size both ends announce).
    public static let maxFrame = 256 * 1024

    /// UTF-8 JSON, not \u escapes, so nearly all of a 256 KB frame is text.
    public static func encode(_ m: Message) throws -> String {
        let d = try JSONSerialization.data(withJSONObject: m, options: [.withoutEscapingSlashes])
        return String(decoding: d, as: UTF8.self)
    }

    public static func decode(_ text: String) -> Message? {
        guard let d = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) else { return nil }
        return obj as? Message
    }

    static func isBool(_ n: NSNumber) -> Bool { CFGetTypeID(n) == CFBooleanGetTypeID() }

    public static func string(_ v: Any?) -> String? { v as? String }

    public static func bool(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, isBool(n) else { return nil }
        return n.boolValue
    }

    /// a JSON number (not true or false)
    public static func number(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !isBool(n) else { return nil }
        return n.doubleValue
    }

    /// a JSON number that's a whole number (JavaScript's Number.isInteger)
    public static func int(_ v: Any?) -> Int? {
        guard let d = number(v), d.rounded() == d, abs(d) < 9.007199254740992e15 else { return nil }
        return Int(d)
    }

    public static func strings(_ v: Any?) -> [String] {
        (v as? [Any])?.compactMap { $0 as? String } ?? []
    }

    /// now, in seconds since 1970, as the other devices write `ts`
    public static func now() -> Double { Date().timeIntervalSince1970 }
}
