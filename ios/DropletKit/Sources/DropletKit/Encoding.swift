import Foundation
import CryptoKit

/// The protocol version this app speaks (docs/iphone.md).
public enum Droplet {
    public static let protocolVersion = 1
}

/// Hex and base64 the way site/app/crypto.js writes them: lowercase hex, standard base64
/// with padding, and base64url (no padding) read leniently.
public enum Enc {
    public static func hex<D: Sequence>(_ bytes: D) -> String where D.Element == UInt8 {
        bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// "0aff…" → bytes; nil if it isn't an even number of hex digits.
    public static func unhex(_ s: String) -> Data? {
        let chars = Array(s.utf8)
        guard chars.count % 2 == 0 else { return nil }
        var out = Data(capacity: chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let hi = nibble(chars[i]), let lo = nibble(chars[i + 1]) else { return nil }
            out.append(hi << 4 | lo)
            i += 2
        }
        return out
    }

    private static func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 97...102: return c - 87
        case 65...70: return c - 55
        default: return nil
        }
    }

    public static func b64(_ d: Data) -> String { d.base64EncodedString() }

    /// base64url or plain base64, with or without padding.
    public static func b64urlDecode(_ s: String) -> Data? {
        var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        t = t.filter { !$0.isWhitespace }
        while t.count % 4 != 0 { t += "=" }
        return Data(base64Encoded: t)
    }

    public static func sha256(_ d: Data) -> Data { Data(SHA256.hash(data: d)) }
    public static func sha256(_ s: String) -> Data { sha256(Data(s.utf8)) }

    public static func randomBytes(_ n: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<n).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    /// n random bytes as 2n hex characters (crypto.js randomHex).
    public static func randomHex(_ n: Int) -> String { hex(randomBytes(n)) }
}
