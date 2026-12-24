import Foundation
import CryptoKit
import Security

/// A JSON object, as the mesh's messages are.
public typealias JSON = [String: Any]

/// The protocol's constants (docs/mesh.md §9).
public enum Mesh {
    public static let protocolVersion = 1
    /// What this peer says it runs, in hello, pairing and mDNS.
    public static let osName = "ios"
    public static let serviceType = "_droplet-peer._tcp"
    public static let defaultPort: UInt16 = 1739
    public static let portRange: ClosedRange<UInt16> = 1739...1749
    /// What this peer understands besides v1 (§9.11).
    public static let features = ["cancel", "link", "rename"]
    public static let maxText = 64 * 1024
    public static let maxFrame = 1024 * 1024
    public static let maxBody = 64 * 1024
    public static let maxHead = 16 * 1024
}

extension Data {
    /// Lowercase hex.
    public var hex: String {
        var s = ""
        s.reserveCapacity(count * 2)
        for b in self { s += String(format: "%02x", b) }
        return s
    }

    /// Bytes from hex (either case); nil if it isn't hex.
    public init?(hex: String) {
        let chars = Array(hex.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = Data.nibble(chars[i]), let lo = Data.nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        self = out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 97...102: return c - 87
        case 65...70: return c - 55
        default: return nil
        }
    }
}

enum MeshCrypto {
    static func sha256(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }
    static func sha256Hex(_ d: Data) -> String { sha256(d).hex }

    static func randomBytes(_ n: Int) -> Data {
        var d = Data(count: n)
        let ok = d.withUnsafeMutableBytes { SecRandomCopyBytes(kSecRandomDefault, n, $0.baseAddress!) }
        precondition(ok == errSecSuccess, "no random bytes")
        return d
    }

    static func randomHex(_ bytes: Int) -> String { randomBytes(bytes).hex }

    /// Compares two strings in time that doesn't depend on where they differ.
    static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}

enum Patterns {
    static func matches(_ s: String, _ pattern: String) -> Bool {
        s.range(of: "^(?:" + pattern + ")$", options: .regularExpression) != nil
    }

    static func peerID(_ s: String) -> Bool { matches(s, "[0-9a-f]{8,64}") }
    static func fingerprint(_ s: String) -> Bool { matches(s, "[0-9a-f]{64}") }
    static func nonce(_ s: String) -> Bool { matches(s, "[0-9a-f]{64}") }
    static func messageID(_ s: String) -> Bool { matches(s, "[0-9A-Za-z_-]{8,64}") }
    static func offerID(_ s: String) -> Bool { matches(s, "[0-9a-f]{16,64}") }
    static func requestID(_ s: String) -> Bool { matches(s, "[0-9a-f]{32}") }
}

/// A fingerprint as the user may paste it: colons and case are ignored.
public func normalizeFingerprint(_ v: String?) -> String? {
    guard let v = v else { return nil }
    let fp = v.replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces).lowercased()
    return Patterns.fingerprint(fp) ? fp : nil
}

enum JSONCoding {
    static func encode(_ obj: JSON) -> Data {
        (try? JSONSerialization.data(withJSONObject: obj, options: [])) ?? Data("{}".utf8)
    }

    static func decode(_ data: Data) -> JSON? {
        (try? JSONSerialization.jsonObject(with: data, options: [])) as? JSON
    }

    /// A JSON integer, never a bool or a fraction.
    static func int(_ v: Any?) -> Int? {
        guard let n = v as? NSNumber, !isBool(n) else { return nil }
        let d = n.doubleValue
        guard d == d.rounded(), abs(d) < 9e15 else { return nil }
        return n.intValue
    }

    static func double(_ v: Any?) -> Double? {
        guard let n = v as? NSNumber, !isBool(n) else { return nil }
        return n.doubleValue
    }

    static func bool(_ v: Any?) -> Bool? {
        guard let n = v as? NSNumber, isBool(n) else { return nil }
        return n.boolValue
    }

    static func isBool(_ n: NSNumber) -> Bool {
        CFGetTypeID(n) == CFBooleanGetTypeID()
    }
}

/// The current time, as the mesh's `ts` fields carry it (seconds since 1970).
func now() -> Double { Date().timeIntervalSince1970 }
