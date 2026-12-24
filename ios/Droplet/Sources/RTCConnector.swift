import Foundation
import WebRTC
import DropletKit

/// WebRTC Direct to a droplet device, with no signalling server (docs/iphone.md §1, rtc.js).
///
/// The device runs an ICE-lite responder on a known UDP port with a stable DTLS certificate.
/// We know its address, port and certificate fingerprint from the QR code, so we write its
/// SDP answer ourselves (DropletKit's `SDP.answer`): DTLS pins its certificate and our own
/// offer is never changed. One data channel, negotiated out of band (id 0).
final class RTCConnector: Connector, @unchecked Sendable {
    static let shared = RTCConnector()

    private let factory: RTCPeerConnectionFactory

    private init() {
        RTCInitializeSSL()
        factory = RTCPeerConnectionFactory()
    }

    func connect(address: String, port: Int, fp: String, timeout: TimeInterval) async throws -> OpenedChannel {
        let link = try RTCLink(factory: factory)
        do {
            let localFp = try await link.start(address: address, port: port, fp: fp, timeout: timeout)
            return OpenedChannel(channel: link, localFp: localFp, address: address)
        } catch {
            link.close()
            throw error
        }
    }
}

/// One peer connection and its data channel, as a DropletKit `DataChannel`.
final class RTCLink: NSObject, DataChannel, @unchecked Sendable {
    let events: AsyncStream<ChannelEvent>
    private let cont: AsyncStream<ChannelEvent>.Continuation
    private let pc: RTCPeerConnection
    private let dc: RTCDataChannel
    private let lock = NSLock()
    private var openWaiter: CheckedContinuation<Void, Error>?
    private var opened = false
    private var finished = false

    init(factory: RTCPeerConnectionFactory) throws {
        var c: AsyncStream<ChannelEvent>.Continuation!
        events = AsyncStream(bufferingPolicy: .unbounded) { c = $0 }
        cont = c

        let config = RTCConfiguration()
        config.iceServers = []
        config.sdpSemantics = .unifiedPlan
        config.bundlePolicy = .maxBundle
        config.rtcpMuxPolicy = .require
        config.continualGatheringPolicy = .gatherOnce
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        guard let pc = factory.peerConnection(with: config, constraints: constraints, delegate: nil) else {
            throw ConnectError("couldn't start WebRTC")
        }
        self.pc = pc
        let dcc = RTCDataChannelConfiguration()
        dcc.isNegotiated = true
        dcc.channelId = 0
        dcc.isOrdered = true
        guard let dc = pc.dataChannel(forLabel: "droplet", configuration: dcc) else {
            pc.close()
            throw ConnectError("couldn't open a data channel")
        }
        self.dc = dc
        super.init()
        pc.delegate = self
        dc.delegate = self
    }

    /// Offer, the written answer, then wait for the channel to open. Returns our DTLS fingerprint.
    func start(address: String, port: Int, fp: String, timeout: TimeInterval) async throws -> String {
        let constraints = RTCMediaConstraints(mandatoryConstraints: nil, optionalConstraints: nil)
        let offer: RTCSessionDescription = try await withCheckedThrowingContinuation { c in
            pc.offer(for: constraints) { sdp, error in
                if let sdp { c.resume(returning: sdp) } else { c.resume(throwing: error ?? ConnectError("no offer")) }
            }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pc.setLocalDescription(offer) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
        let local = pc.localDescription?.sdp ?? offer.sdp
        guard let localFp = SDP.fingerprint(fromSdp: local) else { throw ConnectError("this offer has no SHA-256 fingerprint") }
        let answer = RTCSessionDescription(type: .answer, sdp: SDP.answer(address: address, port: port, fp: fp, mid: SDP.mid(fromSdp: local), ufrag: SDP.randomUfrag()))
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            pc.setRemoteDescription(answer) { error in
                if let error { c.resume(throwing: error) } else { c.resume() }
            }
        }
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            lock.lock()
            if opened || dc.readyState == .open {
                opened = true
                lock.unlock()
                c.resume()
                return
            }
            openWaiter = c
            lock.unlock()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { [weak self] in
                self?.failOpen(ConnectError("no answer from \(address):\(port)"))
            }
        }
        return localFp
    }

    private func failOpen(_ e: Error) {
        lock.lock()
        let w = openWaiter
        openWaiter = nil
        lock.unlock()
        w?.resume(throwing: e)
    }

    private func didOpen() {
        lock.lock()
        opened = true
        let w = openWaiter
        openWaiter = nil
        lock.unlock()
        w?.resume()
    }

    private func finish() {
        lock.lock()
        let was = finished
        finished = true
        lock.unlock()
        if was { return }
        failOpen(ConnectError("couldn't connect"))
        cont.yield(.closed)
        cont.finish()
    }

    var bufferedAmount: UInt64 { dc.bufferedAmount }
    var isOpen: Bool { dc.readyState == .open }

    func send(text: String) -> Bool {
        dc.sendData(RTCDataBuffer(data: Data(text.utf8), isBinary: false))
    }

    func send(binary: Data) -> Bool {
        dc.sendData(RTCDataBuffer(data: binary, isBinary: true))
    }

    func close() {
        dc.close()
        pc.close()
        finish()
    }
}

extension RTCLink: RTCDataChannelDelegate {
    func dataChannelDidChangeState(_ dataChannel: RTCDataChannel) {
        switch dataChannel.readyState {
        case .open: didOpen()
        case .closed: finish()
        default: break
        }
    }

    func dataChannel(_ dataChannel: RTCDataChannel, didReceiveMessageWith buffer: RTCDataBuffer) {
        if buffer.isBinary {
            cont.yield(.binary(buffer.data))
        } else {
            cont.yield(.text(String(decoding: buffer.data, as: UTF8.self)))
        }
    }
}

extension RTCLink: RTCPeerConnectionDelegate {
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange stateChanged: RTCSignalingState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didAdd stream: RTCMediaStream) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove stream: RTCMediaStream) {}
    func peerConnectionShouldNegotiate(_ peerConnection: RTCPeerConnection) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceConnectionState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCIceGatheringState) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didGenerate candidate: RTCIceCandidate) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didRemove candidates: [RTCIceCandidate]) {}
    func peerConnection(_ peerConnection: RTCPeerConnection, didOpen dataChannel: RTCDataChannel) {}

    func peerConnection(_ peerConnection: RTCPeerConnection, didChange newState: RTCPeerConnectionState) {
        switch newState {
        case .failed, .closed, .disconnected: finish()
        default: break
        }
    }
}
