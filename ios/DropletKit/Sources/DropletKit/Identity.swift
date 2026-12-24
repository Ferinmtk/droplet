import Foundation
import CryptoKit
import Security

/// This iPhone's identity: an ECDSA P-256 key kept in the Keychain (docs/iphone.md §3.1).
/// Its fingerprint is the SHA-256 of its SubjectPublicKeyInfo (DER), in lowercase hex, and
/// its peer id the first 16 hex of that: the same rules as crypto.js.
public struct Identity: Sendable {
    public let privateKey: P256.Signing.PrivateKey
    /// SubjectPublicKeyInfo, DER
    public let spki: Data
    /// base64 of the SPKI, as sent in `auth` and `pair`
    public var spkiB64: String { Enc.b64(spki) }
    /// SHA-256 of the SPKI, 64 lowercase hex
    public let fp: String
    public var peerId: String { String(fp.prefix(16)) }

    public init(privateKey: P256.Signing.PrivateKey) {
        self.privateKey = privateKey
        spki = privateKey.publicKey.derRepresentation
        fp = Enc.hex(Enc.sha256(spki))
    }

    /// ECDSA P-256 over SHA-256 of the text's UTF-8; the raw r‖s (64 bytes) in base64, as
    /// WebCrypto gives it and the other devices take it.
    public func sign(_ text: String) throws -> String {
        Enc.b64(try privateKey.signature(for: Data(text.utf8)).rawRepresentation)
    }

    /// The key in `store`, or a new one kept there.
    public static func loadOrCreate(_ store: KeyStore) throws -> Identity {
        if let raw = try store.load(), let key = try? P256.Signing.PrivateKey(rawRepresentation: raw) {
            return Identity(privateKey: key)
        }
        let key = P256.Signing.PrivateKey()
        try store.save(key.rawRepresentation)
        return Identity(privateKey: key)
    }
}

/// Where the private key is kept.
public protocol KeyStore {
    func load() throws -> Data?
    func save(_ raw: Data) throws
}

/// For tests.
public final class MemoryKeyStore: KeyStore {
    public var raw: Data?
    public init(_ raw: Data? = nil) { self.raw = raw }
    public func load() throws -> Data? { raw }
    public func save(_ raw: Data) throws { self.raw = raw }
}

/// The Keychain: this device only, readable after the first unlock (so a reconnect works
/// while the phone is locked), never in a backup that could move to another phone.
public struct KeychainKeyStore: KeyStore {
    public let service: String
    public let account: String
    public init(service: String = "dev.droplet.app.identity", account: String = "p256") {
        self.service = service
        self.account = account
    }

    private var query: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: service,
         kSecAttrAccount as String: account]
    }

    public func load() throws -> Data? {
        var q = query
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess else { throw KeychainError(status: status) }
        return out as? Data
    }

    public func save(_ raw: Data) throws {
        SecItemDelete(query as CFDictionary)
        var q = query
        q[kSecValueData as String] = raw
        q[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        let status = SecItemAdd(q as CFDictionary, nil)
        guard status == errSecSuccess else { throw KeychainError(status: status) }
    }
}

public struct KeychainError: Error, CustomStringConvertible {
    public let status: OSStatus
    public var description: String { "Keychain error \(status)" }
}

/// The pairing maths (docs/mesh.md §9.3, docs/iphone.md §3.2), as crypto.js.
public enum Pairing {
    public static func pairTranscript(_ fpI: String, _ fpR: String, _ nI: String, _ nR: String) -> String {
        ["droplet-pair-v1", fpI, fpR, nI, nR].joined(separator: "\n")
    }

    public static func authTranscript(_ fpKey: String, _ fpServer: String, _ fpDtls: String, _ nonce: String) -> String {
        ["droplet-webrtc-auth-v1", fpKey, fpServer, fpDtls, nonce].joined(separator: "\n")
    }

    /// hex(SHA-256(the nonce's bytes))
    public static func commitment(_ nonceHex: String) -> String {
        Enc.hex(Enc.sha256(Enc.unhex(nonceHex) ?? Data()))
    }

    /// The 4-digit code both screens show: the first 8 bytes of
    /// SHA-256("droplet-pair-code-v1\n" + transcript), big-endian, mod 10000.
    public static func code(_ fpI: String, _ fpR: String, _ nI: String, _ nR: String) -> String {
        let h = Enc.sha256("droplet-pair-code-v1\n" + pairTranscript(fpI, fpR, nI, nR))
        var n: UInt64 = 0
        for b in h.prefix(8) { n = n << 8 | UInt64(b) }
        let s = String(n % 10000)
        return String(repeating: "0", count: 4 - s.count) + s
    }
}
