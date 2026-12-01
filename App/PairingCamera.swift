// The camera's classes are made to be used from more than one queue, and say so only in their documentation.
@preconcurrency import AVFoundation
import SwiftUI
import UIKit

/// Reads the Mac's pairing QR code with the camera (`docs/110 §3.1`). Each distinct code the camera
/// sees is handed over once, and the camera stops with the view.
struct PairingCamera: UIViewControllerRepresentable {
    typealias UIViewControllerType = ScannerViewController

    /// Changed by the caller when the person says to try again: the code that failed is then read
    /// once more, where between ordinary frames a code is handed over only the first time.
    var attempt = 0

    enum Event: Equatable {
        case code(String)
        /// No camera can be used here.
        case unavailable(Unavailable)
        /// The person did not let the app use the camera.
        case denied

        enum Unavailable: Equatable {
            /// A simulator, or a phone without a camera.
            case none
            /// A camera that cannot read QR codes.
            case cannotRead
        }
    }

    let onEvent: @MainActor @Sendable (Event) -> Void

    func makeUIViewController(context: Context) -> ScannerViewController {
        ScannerViewController(onEvent: onEvent)
    }

    func updateUIViewController(_ controller: ScannerViewController, context: Context) {
        controller.onEvent = onEvent
        if controller.attempt != attempt {
            controller.attempt = attempt
            controller.readAgain()
        }
    }

    final class ScannerViewController: UIViewController, AVCaptureMetadataOutputObjectsDelegate {
        var onEvent: @MainActor @Sendable (Event) -> Void
        var attempt = 0

        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "com.lumenopen.lumenbox.pairing-camera")
        private var previewLayer: AVCaptureVideoPreviewLayer!
        /// The last code the camera read, kept off the main actor as the camera's queue writes it.
        private let lastCode = LastCode()
        private var configured = false

        init(onEvent: @escaping @MainActor @Sendable (Event) -> Void) {
            self.onEvent = onEvent
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            fatalError("init(coder:) is not supported")
        }

        override func viewDidLoad() {
            super.viewDidLoad()
            view.backgroundColor = .black
            // The layer shows the same session the codes are read from.
            let layer = AVCaptureVideoPreviewLayer(session: session)
            layer.videoGravity = .resizeAspectFill
            view.layer.addSublayer(layer)
            previewLayer = layer
        }

        override func viewDidLayoutSubviews() {
            super.viewDidLayoutSubviews()
            previewLayer?.frame = view.bounds
        }

        override func viewDidAppear(_ animated: Bool) {
            super.viewDidAppear(animated)
            authorizeAndConfigure()
        }

        override func viewWillDisappear(_ animated: Bool) {
            super.viewWillDisappear(animated)
            stop()
        }

        private func authorizeAndConfigure() {
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .authorized:
                configure()
            case .notDetermined:
                AVCaptureDevice.requestAccess(for: .video) { granted in
                    Task { @MainActor in
                        if granted { self.configure() } else { self.onEvent(.denied) }
                    }
                }
            default:
                onEvent(.denied)
            }
        }

        private func configure() {
            guard !configured else { return start(); }
            let session = self.session
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else {
                onEvent(.unavailable(.none))
                return
            }
            let output = AVCaptureMetadataOutput()
            guard session.canAddOutput(output) else {
                onEvent(.unavailable(.cannotRead))
                return
            }
            session.beginConfiguration()
            session.addInput(input)
            session.addOutput(output)
            output.setMetadataObjectsDelegate(self, queue: queue)
            output.metadataObjectTypes = [.qr]
            session.commitConfiguration()
            configured = true
            start()
        }

        private func start() {
            let session = self.session
            // Starting the camera blocks until it is running, so not on the main thread.
            queue.async {
                if !session.isRunning { session.startRunning() }
            }
        }

        private func stop() {
            let session = self.session
            queue.async {
                if session.isRunning { session.stopRunning() }
            }
        }

        /// Lets the last code the camera read be handed over again.
        func readAgain() {
            lastCode.forget()
        }

        nonisolated func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  let code = object.stringValue,
                  lastCode.take(code) else { return }
            let event = Event.code(code)
            Task { @MainActor in
                self.onEvent(event)
            }
        }

        private final class LastCode: @unchecked Sendable {
            private let lock = NSLock()
            private var value: String?

            /// True when `code` is not the one read just before.
            func take(_ code: String) -> Bool {
                lock.withLock {
                    guard value != code else { return false }
                    value = code
                    return true
                }
            }

            func forget() {
                lock.withLock { value = nil }
            }
        }
    }
}
