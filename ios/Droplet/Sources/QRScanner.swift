import SwiftUI
import AVFoundation

/// The camera, reading QR codes (AVFoundation). Reports each code once.
struct QRScanner: UIViewRepresentable {
    var onCode: (String) -> Void
    var onError: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onCode: onCode, onError: onError) }

    func makeUIView(context: Context) -> PreviewView {
        let v = PreviewView()
        context.coordinator.attach(v)
        return v
    }

    func updateUIView(_ uiView: PreviewView, context: Context) {}

    static func dismantleUIView(_ uiView: PreviewView, coordinator: Coordinator) { coordinator.stop() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let onCode: (String) -> Void
        let onError: (String) -> Void
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "droplet.camera")
        private var last: String?

        init(onCode: @escaping (String) -> Void, onError: @escaping (String) -> Void) {
            self.onCode = onCode
            self.onError = onError
        }

        func attach(_ v: PreviewView) {
            v.preview.session = session
            v.preview.videoGravity = .resizeAspectFill
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized: configure()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { ok in
                    if ok { self.configure() } else { self.fail("droplet isn't allowed to use the camera (Settings, then droplet).") }
                }
            default: fail("droplet isn't allowed to use the camera (Settings, then droplet).")
            }
        }

        private func fail(_ text: String) { DispatchQueue.main.async { self.onError(text) } }

        private func configure() {
            queue.async {
                guard let device = AVCaptureDevice.default(for: .video),
                      let input = try? AVCaptureDeviceInput(device: device),
                      self.session.canAddInput(input) else {
                    self.fail("There's no camera here.")
                    return
                }
                self.session.beginConfiguration()
                self.session.addInput(input)
                let out = AVCaptureMetadataOutput()
                if self.session.canAddOutput(out) {
                    self.session.addOutput(out)
                    out.setMetadataObjectsDelegate(self, queue: .main)
                    out.metadataObjectTypes = [.qr]
                }
                self.session.commitConfiguration()
                self.session.startRunning()
            }
        }

        func stop() { queue.async { self.session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            for case let o as AVMetadataMachineReadableCodeObject in objects {
                guard let s = o.stringValue, s != last else { continue }
                last = s
                onCode(s)
            }
        }
    }
}
