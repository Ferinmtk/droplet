import Foundation
import Network
import Security

/// Mutual TLS between peers, with self-signed certificates and no CA (docs/mesh.md §9.2).
///
/// - **Server:** presents this device's certificate and asks for the client's. A client
///   certificate that isn't in the trust list fails the handshake; a client with none gets
///   through and may only use `/mesh/pair*` (MeshServer enforces that).
/// - **Client:** presents this device's certificate (except when pairing), accepts any server
///   certificate in the TLS layer and checks its fingerprint against the expected one in the
///   handshake itself, before a byte is sent.
enum MeshTLS {
    /// The fingerprint of the leaf of a chain the TLS layer hands us.
    static func leafFingerprint(_ trust: sec_trust_t) -> String? {
        let t = sec_trust_copy_ref(trust).takeRetainedValue()
        guard let chain = SecTrustCopyCertificateChain(t) as? [SecCertificate], let leaf = chain.first else { return nil }
        return MeshCrypto.sha256Hex(SecCertificateCopyData(leaf) as Data)
    }

    static let verifyQueue = DispatchQueue(label: "dev.droplet.mesh.tls-verify")

    static func base(_ identity: MeshIdentity?) -> NWProtocolTLS.Options {
        let tls = NWProtocolTLS.Options()
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_min_tls_protocol_version(sec, .TLSv12)
        if let identity = identity, let id = sec_identity_create(identity.secIdentity) {
            sec_protocol_options_set_local_identity(sec, id)
        }
        return tls
    }

    /// Server options. `isTrusted` is asked, on a private queue, about each client certificate.
    static func serverOptions(_ identity: MeshIdentity, optionalClientAuth: Bool,
                              isTrusted: @escaping (String) -> Bool) -> NWProtocolTLS.Options {
        let tls = base(identity)
        let sec = tls.securityProtocolOptions
        if optionalClientAuth && setPeerAuthenticationOptional(sec) {
            // asks for a certificate but takes a client with none (pairing)
        } else {
            sec_protocol_options_set_peer_authentication_required(sec, true)
        }
        sec_protocol_options_set_verify_block(sec, { _, trust, complete in
            guard let fp = leafFingerprint(trust) else { complete(false); return }
            complete(isTrusted(fp))
        }, verifyQueue)
        return tls
    }

    /// Client options. `expect` nil accepts any server (first contact when pairing by address:
    /// the code then confirms it). `seen` is told the server's fingerprint.
    static func clientOptions(_ identity: MeshIdentity?, expect: String?, seen: ((String) -> Void)? = nil) -> NWProtocolTLS.Options {
        let tls = base(identity)
        let sec = tls.securityProtocolOptions
        sec_protocol_options_set_verify_block(sec, { _, trust, complete in
            guard let fp = leafFingerprint(trust) else { complete(false); return }
            seen?(fp)
            if let want = expect {
                complete(MeshCrypto.constantTimeEqual(fp, want))
            } else {
                complete(true)
            }
        }, verifyQueue)
        if let identity = identity, let id = sec_identity_create(identity.secIdentity) {
            // present the certificate whatever CAs the server names (§9.2)
            sec_protocol_options_set_challenge_block(sec, { _, complete in complete(id) }, verifyQueue)
        }
        return tls
    }

    static func parameters(_ tls: NWProtocolTLS.Options, connectTimeout: Int? = nil) -> NWParameters {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        if let t = connectTimeout { tcp.connectionTimeout = t }
        let p = NWParameters(tls: tls, tcp: tcp)
        p.allowLocalEndpointReuse = true
        return p
    }

    /// Network.framework has no public switch for "request a client certificate, but don't
    /// require one", which a responder needs so a pairing client (with no certificate yet) can
    /// connect. Security exports it (`sec_protocol_options_set_peer_authentication_optional`,
    /// SPI since iOS 14), so it's looked up at run time. When it's missing, the server requires
    /// a certificate and this device can't answer pairing requests (it can still start them).
    static func setPeerAuthenticationOptional(_ sec: sec_protocol_options_t) -> Bool {
        typealias Fn = @convention(c) (UnsafeMutableRawPointer, Bool) -> Void
        guard let handle = dlopen(nil, RTLD_NOW),
              let sym = dlsym(handle, "sec_protocol_options_set_peer_authentication_optional") else { return false }
        let fn = unsafeBitCast(sym, to: Fn.self)
        fn(Unmanaged.passUnretained(sec as AnyObject).toOpaque(), true)
        return true
    }
}
