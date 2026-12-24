import Foundation

/// The arithmetic of direct pairing (docs/mesh.md §9.3), exactly as the reference does it.
///
///     transcript = "droplet-pair-v1" LF fpI LF fpR LF nA LF nB        (ASCII, lowercase hex)
///     code       = SHA-256("droplet-pair-code-v1" LF transcript), first 8 bytes big-endian, mod 10000
public enum PairingMath {
    public static let requestTTL: TimeInterval = 300
    public static let maxOpen = 3
    public static let maxPerMinute = 20

    /// 32 random bytes, as 64 lowercase hex characters.
    public static func newNonce() -> String { MeshCrypto.randomHex(32) }

    /// The commitment to a nonce: hex SHA-256 of its 32 bytes.
    public static func commitment(_ nonceHex: String) -> String {
        MeshCrypto.sha256Hex(Data(hex: nonceHex) ?? Data())
    }

    public static func transcript(initiator fpI: String, responder fpR: String, nonceI: String, nonceR: String) -> Data {
        Data(["droplet-pair-v1", fpI, fpR, nonceI, nonceR].joined(separator: "\n").utf8)
    }

    public static func code(initiator fpI: String, responder fpR: String, nonceI: String, nonceR: String) -> String {
        var input = Data("droplet-pair-code-v1\n".utf8)
        input.append(transcript(initiator: fpI, responder: fpR, nonceI: nonceI, nonceR: nonceR))
        let h = MeshCrypto.sha256(input)
        var n: UInt64 = 0
        for b in h.prefix(8) { n = n << 8 | UInt64(b) }
        return String(format: "%04d", Int(n % 10000))
    }
}

/// The states of a pairing request.
public enum PairState: String {
    case waiting, accepted, denied, expired, cancelled
}
