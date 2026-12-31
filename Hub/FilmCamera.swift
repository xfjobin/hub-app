@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// The camera behind Film for Claude: it films as soon as it's ready, 1080p with sound, into the app's own folder
/// (never the Photos library).
@MainActor
final class FilmCamera: NSObject, ObservableObject {
    enum State: Equatable { case starting, filming(Date), stopping, denied, failed(String) }

    @Published private(set) var state: State = .starting
    @Published private(set) var light = false
    private(set) var id = FilmStore.newID()
    private(set) var started = Date()

    let session = AVCaptureSession()
    private let output = AVCaptureMovieFileOutput()
    private let queue = DispatchQueue(label: "film-camera")
    private var camera: AVCaptureDevice?
    private var turn: AVCaptureDevice.RotationCoordinator?
    private var zoomAtPinch: CGFloat = 1
    private var ended: CheckedContinuation<Bool, Never>?
    /// The recording ended by itself (a call, the app left, no space): the screen moves on with what was filmed.
    var cutShort: (() -> Void)?

    func start() async {
        guard await AVCaptureDevice.requestAccess(for: .video) else { state = .denied; return }
        _ = await AVCaptureDevice.requestAccess(for: .audio)      // refused: it films without sound
        do {
            try setUp()
            let url = try FilmStore.prepare(id)
            let session = session
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                queue.async { session.startRunning(); c.resume() }
            }
            guard session.isRunning, state == .starting else { throw CocoaError(.featureUnsupported) }
            if let link = output.connection(with: .video) {
                if let a = turn?.videoRotationAngleForHorizonLevelCapture, link.isVideoRotationAngleSupported(a) { link.videoRotationAngle = a }
                if link.isVideoStabilizationSupported { link.preferredVideoStabilizationMode = .auto }
            }
            output.maxRecordedDuration = CMTime(seconds: 20 * 60, preferredTimescale: 600)
            output.minFreeDiskSpaceLimit = 500_000_000
            output.startRecording(to: url, recordingDelegate: self)
        } catch {
            state = .failed(filmText("The camera didn't start. Close other apps that use it, then try again.",
                                     "La caméra n'a pas démarré. Ferme les autres apps qui l'utilisent, puis réessaie."))
            close()
        }
    }

    private func setUp() throws {
        let device = AVCaptureDevice.default(.builtInTripleCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInDualWideCamera, for: .video, position: .back)
            ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        guard let device else { throw CocoaError(.featureUnsupported) }
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .hd1920x1080
        let eye = try AVCaptureDeviceInput(device: device)
        guard session.canAddInput(eye), session.canAddOutput(output) else { throw CocoaError(.featureUnsupported) }
        session.addInput(eye)
        if AVCaptureDevice.authorizationStatus(for: .audio) == .authorized, let mic = AVCaptureDevice.default(for: .audio),
           let ear = try? AVCaptureDeviceInput(device: mic), session.canAddInput(ear) { session.addInput(ear) }
        session.addOutput(output)
        camera = device
        turn = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: nil)
        // The three-lens camera starts at 0.5×; its first switch-over is the normal 1× lens. It still goes to the
        // close-up lens by itself for labels.
        if let one = device.virtualDeviceSwitchOverVideoZoomFactors.first { zoom(to: CGFloat(truncating: one)) }
    }

    // MARK: controls

    func toggleLight() {
        guard let camera, camera.hasTorch, camera.isTorchAvailable, (try? camera.lockForConfiguration()) != nil else { return }
        camera.torchMode = light ? .off : .on
        camera.unlockForConfiguration()
        light.toggle()
    }

    var hasLight: Bool { camera?.hasTorch ?? false }

    func pinchBegan() { zoomAtPinch = camera?.videoZoomFactor ?? 1 }
    func pinch(_ by: CGFloat) { zoom(to: zoomAtPinch * by) }

    private func zoom(to z: CGFloat) {
        guard let camera, (try? camera.lockForConfiguration()) != nil else { return }
        camera.videoZoomFactor = min(max(z, camera.minAvailableVideoZoomFactor), min(20, camera.maxAvailableVideoZoomFactor))
        camera.unlockForConfiguration()
    }

    /// True when there is a video.
    func stop() async -> Bool {
        guard case .filming = state else { return false }
        state = .stopping
        let ok = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            ended = c
            output.stopRecording()
        }
        close()
        return ok
    }

    func close() {
        let session = session
        light = false
        queue.async {
            if session.isRunning { session.stopRunning() }
            // Back to plain playback, so the brief plays as before (HubApp.swift).
            try? AVAudioSession.sharedInstance().setCategory(.playback)
        }
    }

    private func finished(_ ok: Bool) {
        if let c = ended { ended = nil; c.resume(returning: ok); return }
        guard case .filming = state else { return }
        state = .stopping
        close()
        if ok { cutShort?() } else {
            state = .failed(filmText("The video stopped and couldn't be kept.", "La vidéo s'est arrêtée et n'a pas pu être gardée."))
        }
    }
}

extension FilmCamera: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL, from connections: [AVCaptureConnection]) {
        Task { @MainActor in
            guard self.state == .starting else { return }
            self.started = Date()
            self.state = .filming(self.started)
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        }
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo url: URL, from connections: [AVCaptureConnection], error: Error?) {
        // An early end (20 minutes, a call, low space) can still leave a good file.
        let ok = error == nil || ((error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool ?? false)
        Task { @MainActor in self.finished(ok) }
    }
}

struct FilmPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> Layer {
        let v = Layer()
        v.backgroundColor = .black
        (v.layer as? AVCaptureVideoPreviewLayer)?.session = session
        (v.layer as? AVCaptureVideoPreviewLayer)?.videoGravity = .resizeAspectFill
        return v
    }

    func updateUIView(_ v: Layer, context: Context) {}

    final class Layer: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
}
