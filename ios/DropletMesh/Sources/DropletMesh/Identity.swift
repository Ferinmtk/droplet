import Foundation
import Security

/// This device's mesh identity (docs/mesh.md §1 and §9.1): an EC P-256 key and a long-lived
/// self-signed certificate, both kept in the Keychain. The fingerprint, the SHA-256 of the
/// certificate's DER as 64 lowercase hex characters, *is* the peer.
///
/// The private key is made in the Keychain and only used through it: TLS signs with it
/// through the `SecIdentity` and so does the pairing proof.
public final class MeshIdentity {
    public let certificateDER: Data
    public let fingerprint: String
    /// The random 16-hex id, used when the device isn't linked to a hub.
    public let localID: String
    public let certificate: SecCertificate
    public let secIdentity: SecIdentity
    let privateKey: SecKey
    public let label: String

    public var certificatePEM: String { PEM.fromDER(certificateDER) }

    /// The peer id: the hub's device id when there is one, else the local id.
    public func peerID(hubDeviceID: String? = nil) -> String {
        if let h = hubDeviceID, Patterns.peerID(h) { return h }
        return localID
    }

    init(der: Data, localID: String, certificate: SecCertificate, identity: SecIdentity, key: SecKey, label: String) {
        self.certificateDER = der
        self.fingerprint = MeshCrypto.sha256Hex(der)
        self.localID = localID
        self.certificate = certificate
        self.secIdentity = identity
        self.privateKey = key
        self.label = label
    }

    public struct Failure: Error, LocalizedError {
        public let message: String
        public var errorDescription: String? { message }
    }

    /// ECDSA with SHA-256 over `data`, DER-encoded (X9.62), as the reference's sign().
    public func sign(_ data: Data) throws -> Data {
        var err: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(privateKey, .ecdsaSignatureMessageX962SHA256, data as CFData, &err) else {
            throw Failure(message: "couldn't sign: \(err?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        return sig as Data
    }

    // MARK: - the Keychain

    /// This device's identity, made on first use. `label` names its Keychain items, so tests
    /// (or two nodes in one process) can each have their own.
    public static func loadOrCreate(label: String = "dev.droplet.mesh") throws -> MeshIdentity {
        do {
            return try load(label: label)
        } catch {
            lastLoadError = error.localizedDescription
        }
        delete(label: label)
        return try create(label: label)
    }

    /// Why the last load made a new identity (for tests and logs).
    public static var lastLoadError = ""

    /// Forgets the identity: a new one (a new fingerprint) is made next time. Every peer has to
    /// pair again.
    public static func delete(label: String) {
        var queries = [keyQuery(label), metaQuery(label)]
        if let der = readMeta(label)?.1, let cert = SecCertificateCreateWithData(nil, der as CFData) {
            queries.append([kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert])
        }
        for q in queries {
            var q = q
            #if os(macOS)
            q[kSecMatchLimit as String] = kSecMatchLimitAll
            #endif
            SecItemDelete(q as CFDictionary)
        }
    }

    static func keyTag(_ label: String) -> Data { Data("\(label).key".utf8) }

    static func keyQuery(_ label: String) -> [String: Any] {
        [kSecClass as String: kSecClassKey, kSecAttrApplicationTag as String: keyTag(label),
         kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
    }

    /// The local id and the certificate's DER, kept together as one small item.
    static func metaQuery(_ label: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: label, kSecAttrAccount as String: "identity"]
    }

    static func readMeta(_ label: String) -> (String, Data)? {
        var q = metaQuery(label)
        q[kSecReturnData as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? Data,
              let j = JSONCoding.decode(d), let id = j["id"] as? String, Patterns.matches(id, "[0-9a-f]{16}"),
              let b64 = j["cert"] as? String, let der = Data(base64Encoded: b64) else { return nil }
        return (id, der)
    }

    static func load(label: String) throws -> MeshIdentity {
        guard let meta = readMeta(label) else { throw Failure(message: "no identity yet") }
        let (localID, der) = meta
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else { throw Failure(message: "the kept certificate is damaged") }
        var q = keyQuery(label)
        q[kSecReturnRef as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &out)
        guard status == errSecSuccess, let ref = out, CFGetTypeID(ref) == SecKeyGetTypeID() else {
            throw Failure(message: "no key (\(status))")
        }
        let key = ref as! SecKey
        // the key and the certificate must belong together
        guard let pub = SecKeyCopyPublicKey(key), let certPub = SecCertificateCopyKey(cert),
              let a = SecKeyCopyExternalRepresentation(pub, nil) as Data?,
              let b = SecKeyCopyExternalRepresentation(certPub, nil) as Data?, a == b else {
            throw Failure(message: "the key and the certificate don't match")
        }
        try addCertificate(cert)
        let identity = try findIdentity(cert)
        return MeshIdentity(der: der, localID: localID, certificate: cert, identity: identity, key: key, label: label)
    }

    static func addCertificate(_ cert: SecCertificate) throws {
        var add: [String: Any] = [kSecClass as String: kSecClassCertificate, kSecValueRef as String: cert]
        #if os(iOS)
        add[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        let status = SecItemAdd(add as CFDictionary, nil)
        guard status == errSecSuccess || status == errSecDuplicateItem else {
            throw Failure(message: "couldn't keep the certificate (\(status))")
        }
    }

    static func create(label: String) throws -> MeshIdentity {
        let localID = MeshCrypto.randomHex(8)
        var keyAttrs: [String: Any] = [
            kSecAttrIsPermanent as String: true,
            kSecAttrApplicationTag as String: keyTag(label),
            kSecAttrLabel as String: "\(label).key",
        ]
        #if os(iOS)
        // usable while the phone is locked after its first unlock, never copied to another device
        keyAttrs[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        let attrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeECSECPrimeRandom,
            kSecAttrKeySizeInBits as String: 256,
            kSecPrivateKeyAttrs as String: keyAttrs,
        ]
        var err: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attrs as CFDictionary, &err) else {
            throw Failure(message: "couldn't make a key: \(err?.takeRetainedValue().localizedDescription ?? "unknown")")
        }
        guard let pub = SecKeyCopyPublicKey(key), let x963 = SecKeyCopyExternalRepresentation(pub, &err) as Data? else {
            throw Failure(message: "couldn't read the public key")
        }
        let tbs = CertificateBuilder.tbs(publicKey: x963, localID: localID, serial: CertificateBuilder.newSerial())
        guard let sig = SecKeyCreateSignature(key, .ecdsaSignatureMessageX962SHA256, tbs as CFData, &err) as Data? else {
            throw Failure(message: "couldn't sign the certificate")
        }
        let der = CertificateBuilder.certificate(tbs: tbs, signature: sig)
        guard let cert = SecCertificateCreateWithData(nil, der as CFData) else {
            throw Failure(message: "the certificate didn't parse")
        }
        try addCertificate(cert)
        var item = metaQuery(label)
        item[kSecValueData as String] = JSONCoding.encode(["id": localID, "cert": der.base64EncodedString()])
        #if os(iOS)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        #endif
        SecItemDelete(metaQuery(label) as CFDictionary)
        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else { throw Failure(message: "couldn't keep the identity (\(status))") }
        let identity = try findIdentity(cert)
        return MeshIdentity(der: der, localID: localID, certificate: cert, identity: identity, key: key, label: label)
    }

    /// The Keychain pairs a certificate with its private key as an identity.
    static func findIdentity(_ cert: SecCertificate) throws -> SecIdentity {
        #if os(macOS)
        var identity: SecIdentity?
        if SecIdentityCreateWithCertificate(nil, cert, &identity) == errSecSuccess, let id = identity { return id }
        #endif
        let want = SecCertificateCopyData(cert) as Data
        let q: [String: Any] = [kSecClass as String: kSecClassIdentity, kSecReturnRef as String: true,
                                kSecMatchLimit as String: kSecMatchLimitAll]
        var out: CFTypeRef?
        if SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let items = out as? [Any] {
            for item in items {
                let id = item as! SecIdentity
                var c: SecCertificate?
                if SecIdentityCopyCertificate(id, &c) == errSecSuccess, let c = c, SecCertificateCopyData(c) as Data == want {
                    return id
                }
            }
        }
        throw Failure(message: "the Keychain has no identity for the mesh certificate")
    }
}

/// Checks made with someone else's certificate.
public enum CertificateCheck {
    /// Whether `signature` over `data` was made by the key in `certificateDER`: ECDSA SHA-256
    /// (DER signature) for EC keys, PKCS#1 v1.5 SHA-256 for RSA (accepted for leniency).
    public static func verify(certificateDER: Data, signature: Data, data: Data) -> Bool {
        guard let cert = SecCertificateCreateWithData(nil, certificateDER as CFData), let key = SecCertificateCopyKey(cert),
              let attrs = SecKeyCopyAttributes(key) as? [String: Any] else { return false }
        let type = attrs[kSecAttrKeyType as String] as? String
        let alg: SecKeyAlgorithm
        if type == (kSecAttrKeyTypeECSECPrimeRandom as String) {
            alg = .ecdsaSignatureMessageX962SHA256
        } else if type == (kSecAttrKeyTypeRSA as String) {
            alg = .rsaSignatureMessagePKCS1v15SHA256
        } else {
            return false
        }
        return SecKeyVerifySignature(key, alg, data as CFData, signature as CFData, nil)
    }
}
