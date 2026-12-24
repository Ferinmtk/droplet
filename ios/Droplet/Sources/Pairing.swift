import SwiftUI
import DropletKit

/// Pairing with a device from its QR code or link (docs/iphone.md §3.2): connect, show the
/// 4-digit code and keep the device only when the owner said the codes match here **and**
/// the device's owner accepted there.
@MainActor
final class PairingFlow: ObservableObject {
    enum Phase: Equatable {
        case scanning
        case connecting(String)
        case code(String, String)       // code, device name
        case waiting(String)
        case failed(String)
    }

    @Published var phase: Phase = .scanning
    @Published var error: String?

    private var task: Task<Void, Never>?
    private var decision: CheckedContinuation<Bool, Never>?
    private var session: Session?
    private var endedReason: String?

    var busy: Bool {
        switch phase {
        case .scanning, .failed: return false
        default: return true
        }
    }

    func start(_ text: String, model: AppModel) {
        guard !busy else { return }
        error = nil
        let link: PairingLink
        do { link = try PairingLink.parse(text) } catch {
            self.error = error.localizedDescription
            return
        }
        guard let identity = model.identity else { error = model.startError; return }
        phase = .connecting(link.name)
        task = Task { await run(link, identity: identity, model: model) }
    }

    private func run(_ link: PairingLink, identity: Identity, model: AppModel) async {
        let target = PeerTarget(fp: link.fp, name: link.name, addresses: link.addresses, port: link.port)
        let s = Session(peer: target, identity: identity, myName: model.myName, connector: RTCConnector.shared)
        session = s
        var userSaid: Bool?
        do {
            try await s.open()
            let code = try await s.pair(token: link.token)
            let name = await s.helloName ?? link.name
            phase = .code(code, name)
            let answer = Task { try await s.answer() }
            // the device may say no (or go away) while the code is still on screen
            endedReason = nil
            Task { [weak self] in
                let state: String
                do { state = try await answer.value } catch { state = "" }
                guard state != "accepted", let self, let d = self.decision else { return }
                self.endedReason = state == "denied" ? "The other device refused." : state.isEmpty ? "The connection closed." : "Not paired: the request was \(state)."
                self.decision = nil
                d.resume(returning: false)
            }
            let ok = await withCheckedContinuation { decision = $0 }
            userSaid = ok
            if !ok {
                answer.cancel()
                await s.cancelPairing()
                await s.close()
                if let ended = endedReason { fail(ended) } else { phase = .scanning }
                return
            }
            Haptics.success()
            phase = .waiting(name)
            let state = try await answer.value
            guard state == "accepted" else {
                await s.close()
                fail(state == "denied" ? "The other device refused." : "Not paired: the request was \(state).")
                return
            }
            let peer = Peer(fp: link.fp, id: link.id, name: name, addresses: link.addresses, port: link.port)
            model.save(peer)
            try await s.auth()
            await model.attach(fp: peer.fp, s)
            model.showToast("Paired with \(name)")
            phase = .scanning
            model.path = [.device(peer.fp)]
        } catch {
            await s.close()
            if userSaid == false { return }
            fail(error.localizedDescription)
        }
    }

    private func fail(_ text: String) {
        phase = .scanning
        error = text
    }

    /// "They match"
    func match() {
        decision?.resume(returning: true)
        decision = nil
    }

    func cancel() {
        if let d = decision {
            decision = nil
            d.resume(returning: false)
            return
        }
        task?.cancel()
        if let s = session { Task { await s.cancelPairing(); await s.close() } }
        phase = .scanning
    }
}
