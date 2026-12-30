import AVFoundation
import SwiftUI

/// Reads the QR code that the Mac shows, or takes the copied code.
struct LinkView: View {
    @ObservedObject var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""
    @State private var wrong: String?
    @State private var camera = AVCaptureDevice.authorizationStatus(for: .video)

    var body: some View {
        NavigationStack {
            LookForm {
                Section {
                    if camera == .authorized {
                        CodeScanner { save($0) }.frame(height: 280).clipShape(.rect(cornerRadius: 12)).listRowInsets(EdgeInsets())
                            .accessibilityLabel("Camera. Hold it at the code on the Mac.")
                    } else if camera == .notDetermined {
                        Button("Scan the code with the camera") {
                            Task {
                                _ = await AVCaptureDevice.requestAccess(for: .video)
                                camera = AVCaptureDevice.authorizationStatus(for: .video)
                            }
                        }
                    } else {
                        Text("The camera is not allowed. You can allow it in Settings > Pendant, or paste the code.")
                    }
                } footer: {
                    Text("On the Mac, open the Pendant app, then Settings > iPhone. Both devices must use Tailscale.")
                }
                Section("Or paste the code") {
                    // Not a SecureField: iOS would offer to store the key in Passwords, which other devices can read too.
                    TextField("pendant-link:…", text: $text, axis: .vertical).lineLimit(1...4).autocorrectionDisabled().textInputAutocapitalization(.never).privacySensitive()
                    Button("Link") { save(text) }.disabled(text.isEmpty)
                }
                if CloudPhone.isAvailable {
                    Section {
                        Button("Use iCloud instead") { if model.setWay(iCloud: true) { dismiss() } }
                    } footer: {
                        Text("Without Tailscale and without a code. The two find each other when both have the same Apple Account. Text can come later than with Tailscale.")
                    }
                }
                if let wrong { Section { Problem(text: wrong) } }
            }
            .navigationTitle("Link with the Mac")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .liveBar(model.live)
        .glassesBar(model.glasses)
    }

    private func save(_ code: String) {
        wrong = model.saveLink(code)
        if wrong == nil { dismiss() }
    }
}

/// The picture of the camera. It gives each QR code one time.
private struct CodeScanner: UIViewRepresentable {
    let found: @MainActor (String) -> Void

    func makeUIView(context: Context) -> ScannerView { ScannerView(found: found) }
    func updateUIView(_ view: ScannerView, context: Context) {}
    static func dismantleUIView(_ view: ScannerView, coordinator: ()) { view.stop() }

    final class ScannerView: UIView, AVCaptureMetadataOutputObjectsDelegate {
        override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        nonisolated(unsafe) private let session = AVCaptureSession()
        private let work = DispatchQueue(label: "Phone.camera")
        private let found: @MainActor (String) -> Void
        private var last: String?

        init(found: @escaping @MainActor (String) -> Void) {
            self.found = found
            super.init(frame: .zero)
            backgroundColor = .black
            (layer as? AVCaptureVideoPreviewLayer)?.session = session
            (layer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
            let output = AVCaptureMetadataOutput()
            guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input), session.canAddOutput(output) else { return }
            session.addInput(input)
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: .main)
            output.metadataObjectTypes = [.qr]
            work.async { [session] in session.startRunning() }
        }

        required init?(coder: NSCoder) { nil }
        func stop() { work.async { [session] in session.stopRunning() } }

        nonisolated func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard let text = (objects.first as? AVMetadataMachineReadableCodeObject)?.stringValue else { return }
            MainActor.assumeIsolated {
                guard text != last else { return }
                last = text
                found(text)
            }
        }
    }
}
