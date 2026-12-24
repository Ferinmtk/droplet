import Foundation

/// What a pairing QR code says (docs/iphone.md §2):
/// `https://…/app/#pair=<base64url JSON>`, or just the base64url.
public struct PairingLink: Equatable, Sendable {
    public var name: String
    public var id: String
    /// the device's fingerprint, 64 lowercase hex
    public var fp: String
    public var addresses: [String]
    /// its UDP port for iPhones
    public var port: Int
    public var token: String

    public struct Invalid: LocalizedError, Equatable {
        public let message: String
        public var errorDescription: String? { message }
    }

    static let notOurs = Invalid(message: "That isn't a droplet pairing code.")
    static let damaged = Invalid(message: "That pairing code is damaged.")

    /// As crypto.js parsePairing: same checks, same words.
    public static func parse(_ text: String) throws -> PairingLink {
        var s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let r = s.range(of: "#pair=") { s = String(s[r.upperBound...]) }
        guard let raw = Enc.b64urlDecode(s),
              let obj = try? JSONSerialization.jsonObject(with: raw),
              let d = obj as? [String: Any] else { throw notOurs }
        guard Wire.int(d["v"]) == 1,
              let f = d["f"] as? String, !f.isEmpty,
              let a = d["a"] as? [Any],
              let p = Wire.number(d["p"]), p != 0 else { throw notOurs }
        guard let fpBytes = Enc.b64urlDecode(f), fpBytes.count == 32 else { throw damaged }
        return PairingLink(
            name: Wire.string(d["n"]).flatMap { $0.isEmpty ? nil : $0 } ?? "device",
            id: Wire.string(d["i"]) ?? "",
            fp: Enc.hex(fpBytes),
            addresses: a.map { Wire.string($0) ?? "\($0)" },
            port: Int(p),
            token: Wire.string(d["t"]) ?? "")
    }
}
