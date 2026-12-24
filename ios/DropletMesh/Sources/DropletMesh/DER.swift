import Foundation
import CryptoKit
import Security

/// A small DER encoder: just enough to write the mesh certificate (docs/mesh.md §9.1).
enum DER {
    static func tlv(_ tag: UInt8, _ content: Data) -> Data {
        var out = Data([tag])
        let n = content.count
        if n < 0x80 {
            out.append(UInt8(n))
        } else {
            var len = [UInt8]()
            var v = n
            while v > 0 { len.insert(UInt8(v & 0xFF), at: 0); v >>= 8 }
            out.append(0x80 | UInt8(len.count))
            out.append(contentsOf: len)
        }
        out.append(content)
        return out
    }

    static func sequence(_ items: [Data]) -> Data { tlv(0x30, items.reduce(Data(), +)) }
    static func set(_ items: [Data]) -> Data { tlv(0x31, items.reduce(Data(), +)) }
    static func octetString(_ d: Data) -> Data { tlv(0x04, d) }
    static func utf8String(_ s: String) -> Data { tlv(0x0C, Data(s.utf8)) }
    static func boolean(_ b: Bool) -> Data { tlv(0x01, Data([b ? 0xFF : 0x00])) }
    static func bitString(_ d: Data, unused: UInt8 = 0) -> Data { tlv(0x03, Data([unused]) + d) }
    static func explicit(_ n: UInt8, _ d: Data) -> Data { tlv(0xA0 | n, d) }

    /// A non-negative INTEGER from big-endian bytes.
    static func integer(_ bytes: Data) -> Data {
        var b = [UInt8](bytes)
        while b.count > 1 && b[0] == 0 && b[1] & 0x80 == 0 { b.removeFirst() }
        if b.isEmpty { b = [0] }
        if b[0] & 0x80 != 0 { b.insert(0, at: 0) }
        return tlv(0x02, Data(b))
    }

    static func integer(_ n: Int) -> Data {
        var b = [UInt8]()
        var v = n
        repeat { b.insert(UInt8(v & 0xFF), at: 0); v >>= 8 } while v > 0
        return integer(Data(b))
    }

    static func oid(_ dotted: String) -> Data {
        let parts = dotted.split(separator: ".").compactMap { UInt64($0) }
        var out = Data([UInt8(parts[0] * 40 + parts[1])])
        for p in parts.dropFirst(2) {
            var chunk = [UInt8(p & 0x7F)]
            var v = p >> 7
            while v > 0 { chunk.insert(UInt8(v & 0x7F) | 0x80, at: 0); v >>= 7 }
            out.append(contentsOf: chunk)
        }
        return tlv(0x06, out)
    }

    /// UTCTime before 2050, GeneralizedTime from then on (RFC 5280 §4.1.2.5).
    static func time(_ date: Date) -> Data {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = TimeZone(identifier: "UTC")
        let year = Calendar(identifier: .gregorian).dateComponents(in: TimeZone(identifier: "UTC")!, from: date).year ?? 2000
        if year < 2050 {
            f.dateFormat = "yyMMddHHmmss'Z'"
            return tlv(0x17, Data(f.string(from: date).utf8))
        }
        f.dateFormat = "yyyyMMddHHmmss'Z'"
        return tlv(0x18, Data(f.string(from: date).utf8))
    }
}

enum OID {
    static let ecPublicKey = "1.2.840.10045.2.1"
    static let prime256v1 = "1.2.840.10045.3.1.7"
    static let ecdsaWithSHA256 = "1.2.840.10045.4.3.2"
    static let commonName = "2.5.4.3"
    static let basicConstraints = "2.5.29.19"
    static let keyUsage = "2.5.29.15"
    static let extKeyUsage = "2.5.29.37"
    static let subjectKeyIdentifier = "2.5.29.14"
    static let serverAuth = "1.3.6.1.5.5.7.3.1"
    static let clientAuth = "1.3.6.1.5.5.7.3.2"
}

/// The mesh certificate's profile: X.509 v3, self-signed with ECDSA SHA-256, CN=droplet-peer-<id>,
/// basicConstraints CA:FALSE (critical), keyUsage digitalSignature (critical), extendedKeyUsage
/// serverAuth and clientAuth, a subject key identifier. Valid from 2020-01-01 for 30 years.
enum CertificateBuilder {
    static let notBefore = Date(timeIntervalSince1970: 1_577_836_800)   // 2020-01-01T00:00:00Z
    static let lifetime: TimeInterval = 365 * 30 * 86_400

    /// The to-be-signed part, for a P-256 public key in X9.63 form (04 || X || Y).
    static func tbs(publicKey x963: Data, localID: String, serial: Data, now: Date = Date()) -> Data {
        let sigAlg = DER.sequence([DER.oid(OID.ecdsaWithSHA256)])
        let name = DER.sequence([DER.set([DER.sequence([DER.oid(OID.commonName), DER.utf8String("droplet-peer-\(localID)")])])])
        let validity = DER.sequence([DER.time(min(notBefore, now)), DER.time(now.addingTimeInterval(lifetime))])
        let spki = DER.sequence([
            DER.sequence([DER.oid(OID.ecPublicKey), DER.oid(OID.prime256v1)]),
            DER.bitString(x963),
        ])
        let ski = Data(SHA1Digest.hash(x963))
        let extensions = DER.sequence([
            DER.sequence([DER.oid(OID.basicConstraints), DER.boolean(true), DER.octetString(DER.sequence([]))]),
            DER.sequence([DER.oid(OID.keyUsage), DER.boolean(true), DER.octetString(DER.bitString(Data([0x80]), unused: 7))]),
            DER.sequence([DER.oid(OID.extKeyUsage),
                          DER.octetString(DER.sequence([DER.oid(OID.serverAuth), DER.oid(OID.clientAuth)]))]),
            DER.sequence([DER.oid(OID.subjectKeyIdentifier), DER.octetString(DER.octetString(ski))]),
        ])
        return DER.sequence([
            DER.explicit(0, DER.integer(2)),
            DER.integer(serial),
            sigAlg,
            name,
            validity,
            name,
            spki,
            DER.explicit(3, extensions),
        ])
    }

    /// The whole certificate, given the DER ECDSA signature over `tbs`.
    static func certificate(tbs: Data, signature: Data) -> Data {
        DER.sequence([tbs, DER.sequence([DER.oid(OID.ecdsaWithSHA256)]), DER.bitString(signature)])
    }

    /// 16 random bytes, positive.
    static func newSerial() -> Data {
        var b = MeshCrypto.randomBytes(16)
        b[b.startIndex] &= 0x7F
        b[b.startIndex] |= 0x01
        return b
    }
}

enum SHA1Digest {
    static func hash(_ d: Data) -> Data { Data(Insecure.SHA1.hash(data: d)) }
}

/// PEM and DER for certificates.
public enum PEM {
    public static func fromDER(_ der: Data) -> String {
        let b64 = der.base64EncodedString()
        var lines: [String] = []
        var i = b64.startIndex
        while i < b64.endIndex {
            let j = b64.index(i, offsetBy: 64, limitedBy: b64.endIndex) ?? b64.endIndex
            lines.append(String(b64[i..<j]))
            i = j
        }
        return "-----BEGIN CERTIFICATE-----\n" + lines.joined(separator: "\n") + "\n-----END CERTIFICATE-----\n"
    }

    /// The DER of a single PEM certificate; nil if it isn't exactly one valid certificate.
    public static func toDER(_ pem: String?) -> Data? {
        guard let pem = pem, pem.components(separatedBy: "-----BEGIN CERTIFICATE-----").count == 2,
              let start = pem.range(of: "-----BEGIN CERTIFICATE-----"),
              let end = pem.range(of: "-----END CERTIFICATE-----", range: start.upperBound..<pem.endIndex) else { return nil }
        let body = pem[start.upperBound..<end.lowerBound].filter { !$0.isWhitespace }
        guard let der = Data(base64Encoded: String(body)), SecCertificateCreateWithData(nil, der as CFData) != nil else { return nil }
        return der
    }
}
