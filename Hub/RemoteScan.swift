import AVFoundation
import SwiftUI
import UIKit

// PC Remote: the scanner for the pairing code on the PC's screen. This is the only way to pair, so a
// link, a text or a web page can never do it.

struct RemoteScan: View {
    let found: (PairLink) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var allowed: Bool?
    @State private var note = ""

    var body: some View {
        VStack(spacing: 18) {
            HStack {
                Text("Scan the code").font(.title3.weight(.semibold))
                Spacer()
                Button("Cancel") { dismiss() }.foregroundStyle(.secondary)
            }
            if allowed == false {
                Spacer()
                Text("The camera is off for Hub. Turn it on in Settings, then come back.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button("Open Settings") {
                    if let u = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(u) }
                }
                Spacer()
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 22).fill(Color(white: 0.11))
                    if allowed == true {
                        RemoteCamera { text in
                            if let link = PairLink(text) { found(link); return true }
                            note = "That isn't the pairing code from your PC."
                            return false
                        }
                        .clipShape(RoundedRectangle(cornerRadius: 22))
                    }
                }
                .aspectRatio(1, contentMode: .fit)
                Text(note.isEmpty ? "Point it at the code on your PC's screen." : note)
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Spacer()
            }
        }
        .padding(22)
        .preferredColorScheme(.dark)
        .presentationDetents([.large])
        .task { allowed = await AVCaptureDevice.requestAccess(for: .video) }
    }
}

private struct RemoteCamera: UIViewRepresentable {
    /// True: that was the code, so stop looking.
    let read: (String) -> Bool

    func makeCoordinator() -> Reader { Reader(read) }

    func makeUIView(context: Context) -> Preview {
        let v = Preview()
        let s = context.coordinator.session
        v.layer.masksToBounds = true
        v.preview?.session = s
        v.preview?.videoGravity = .resizeAspectFill
        guard let camera = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: camera),
              s.canAddInput(input) else { return v }
        s.addInput(input)
        let out = AVCaptureMetadataOutput()
        guard s.canAddOutput(out) else { return v }
        s.addOutput(out)
        out.setMetadataObjectsDelegate(context.coordinator, queue: .main)
        if out.availableMetadataObjectTypes.contains(.qr) { out.metadataObjectTypes = [.qr] }
        context.coordinator.run(true)
        return v
    }

    func updateUIView(_ uiView: Preview, context: Context) {}

    static func dismantleUIView(_ uiView: Preview, coordinator: Reader) { coordinator.run(false) }

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer? { layer as? AVCaptureVideoPreviewLayer }
    }

    final class Reader: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "remote-scan")     // starting a camera blocks for a moment
        private let read: (String) -> Bool
        private var done = false

        init(_ read: @escaping (String) -> Bool) { self.read = read }

        func run(_ on: Bool) {
            let s = session
            queue.async { on ? s.startRunning() : s.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                            from connection: AVCaptureConnection) {
            guard !done, let code = objects.first as? AVMetadataMachineReadableCodeObject, let text = code.stringValue else { return }
            if read(text) { done = true; run(false) }
        }
    }
}
