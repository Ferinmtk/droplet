import Foundation

/// The SDP answer this app writes for the other device (docs/iphone.md §1, rtc.js): it runs
/// an ICE-lite responder on a known UDP port with a stable DTLS certificate, so its answer
/// can be written from the QR code. Our own offer is never changed.
public enum SDP {
    public static let ufragPrefix = "droplet+v1/"
    static let iceChars = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/")

    /// "droplet+v1/" and 24 random ice-chars: the other side's ufrag and password.
    public static func randomUfrag() -> String {
        ufragPrefix + String(Enc.randomBytes(24).map { iceChars[Int($0 & 63)] })
    }

    /// "ab12…" (64 hex) → "AB:12:…"
    public static func fingerprint(_ hex: String) -> String {
        let up = Array(hex.uppercased())
        return stride(from: 0, to: up.count, by: 2).map { String(up[$0..<min($0 + 2, up.count)]) }.joined(separator: ":")
    }

    /// The SHA-256 fingerprint in an SDP, as 64 lowercase hex.
    public static func fingerprint(fromSdp sdp: String) -> String? {
        guard let r = sdp.range(of: #"a=fingerprint:sha-256 ([0-9A-Fa-f:]{95})"#, options: [.regularExpression, .caseInsensitive]) else { return nil }
        let line = sdp[r]
        let value = line.split(separator: " ").last.map(String.init) ?? ""
        return value.replacingOccurrences(of: ":", with: "").lowercased()
    }

    /// The first `a=mid:` in an SDP, "0" if none.
    public static func mid(fromSdp sdp: String) -> String {
        // by lines: "\r\n" is one Character in Swift, so split on the scalars
        for line in sdp.components(separatedBy: .newlines) where line.hasPrefix("a=mid:") {
            let v = line.dropFirst(6).split(separator: " ").first.map(String.init) ?? ""
            if !v.isEmpty { return v }
        }
        return "0"
    }

    public static func answer(address: String, port: Int, fp: String, mid: String, ufrag: String) -> String {
        let ipv = address.contains(":") ? "IP6" : "IP4"
        return [
            "v=0",
            "o=- 0 0 IN \(ipv) \(address)",
            "s=-",
            "t=0 0",
            "a=ice-lite",
            "a=group:BUNDLE \(mid)",
            "m=application \(port) UDP/DTLS/SCTP webrtc-datachannel",
            "c=IN \(ipv) \(address)",
            "a=mid:\(mid)",
            "a=ice-ufrag:\(ufrag)",
            "a=ice-pwd:\(ufrag)",
            "a=ice-options:ice2",
            "a=fingerprint:sha-256 \(fingerprint(fp))",
            "a=setup:passive",
            "a=sctp-port:5000",
            "a=max-message-size:262144",
            "a=candidate:1 1 udp 2130706431 \(address) \(port) typ host",
            "a=end-of-candidates",
            "",
        ].joined(separator: "\r\n")
    }
}
