import AVFoundation
#if targetEnvironment(simulator)
import CoreML
#endif
import SwiftUI
import Vision

@MainActor
struct QRScanner: View {
    let onCode: (String) -> Void
    #if os(macOS)
    @State private var cameraWindowVisible = false
    #else
    @Environment(\.scenePhase) private var scenePhase
    private var cameraWindowVisible: Bool { scenePhase != .background }
    #endif
    @Environment(\.openURL) private var openURL
    @State private var camera: QRCamera?
    @State private var status = CameraStatus.starting
    @State private var retryCount = 0

    /// A restricted camera cannot be allowed by the user, so only a denial leads to Settings.
    static func offersCameraSettings(for authorization: AVAuthorizationStatus) -> Bool {
        authorization == .denied
    }

    #if os(macOS)
    private static var cameraSettingsTitle: LocalizedStringKey { "settings.system.open" }
    static var cameraSettingsURL: URL? {
        URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")
    }
    #else
    private static var cameraSettingsTitle: LocalizedStringKey { "settings.open" }
    static var cameraSettingsURL: URL? { URL(string: UIApplication.openSettingsURLString) }
    #endif

    private func failure(_ reason: String) -> some View {
        VStack(spacing: 12) {
            Text(reason)
                .fixedSize(horizontal: false, vertical: true)
            if Self.offersCameraSettings(for: AVCaptureDevice.authorizationStatus(for: .video)),
               let url = Self.cameraSettingsURL {
                Button(Self.cameraSettingsTitle) { openURL(url) }
                    .buttonStyle(JIKAPrimaryButtonStyle())
            }
            // Returning from System Settings on macOS does not restart the camera by itself.
            Button("camera.retry") { retryCount += 1 }
                .buttonStyle(.bordered)
        }
        .padding()
    }

    var body: some View {
        ZStack {
            Color.black
            switch status {
            case .ready:
                if let camera {
                    CameraPreview(camera: camera)
                        #if os(iOS)
                        .overlay {
                            ScannerGuide()
                                .accessibilityHidden(true)
                                .allowsHitTesting(false)
                        }
                        #endif
                }
            case .starting:
                ProgressView("camera.starting")
                    .tint(.white)
            case .requestingPermission:
                Text("camera.permission.waiting").padding()
            case .interrupted:
                Text("camera.paused")
                    .padding()
            case .failed(let reason):
                // The scanner is a small fixed square; at large text sizes the message scrolls.
                ViewThatFits(in: .vertical) {
                    failure(reason)
                    ScrollView { failure(reason) }
                }
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .clipped()
        #if os(macOS)
        // The menu-bar app presents an AppKit window outside any SwiftUI WindowGroup.
        .background(CameraWindowVisibility { cameraWindowVisible = $0 })
        #endif
        .task(id: cameraWindowVisible ? retryCount : nil) {
            stop()
            guard cameraWindowVisible else { return }
            status = .starting
            let authorized: Bool
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .notDetermined:
                status = .requestingPermission
                authorized = await AVCaptureDevice.requestAccess(for: .video)
            case .authorized:
                authorized = true
            default:
                authorized = false
            }
            guard !Task.isCancelled else { return }
            guard authorized else {
                #if os(macOS)
                status = .failed(L(.permissionCameraSystemSettingsHint(JIKABrand.name)))
                #else
                status = .failed(L(.permissionCameraAppSettingsHint(JIKABrand.name)))
                #endif
                return
            }
            status = .starting
            let reader = QRCamera { source, event in
                guard source === camera else { return }
                switch event {
                case .code(let value): onCode(value)
                case .state(let next):
                    status = next
                    if case .failed = next { stop() }
                }
            }
            camera = reader
            reader.start()
            do { try await Task.sleep(for: .seconds(12)) }
            catch { return }
            if camera === reader, case .starting = status {
                status = .failed(L("camera.start.retry"))
                stop()
            }
        }
        .onDisappear { stop() }
    }

    private func stop() {
        camera?.stop()
        camera = nil
    }
}

#if os(iOS)
private struct ScannerGuide: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lower = false

    var body: some View {
        GeometryReader { bounds in
            let inset = min(24, bounds.size.width * 0.08)
            ScannerCorners()
                .stroke(JIKAStyle.brandGreen, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                .shadow(color: .black.opacity(0.25), radius: 1)
                .padding(inset)
            if !reduceMotion {
                LinearGradient(colors: [.clear, JIKAStyle.brandGreen, .clear], startPoint: .leading, endPoint: .trailing)
                    .frame(height: 2)
                    .padding(.horizontal, inset + 4)
                    .offset(y: bounds.size.height * (lower ? 0.74 : 0.24))
                    .animation(.easeInOut(duration: 2.4).repeatForever(autoreverses: true), value: lower)
                    .onAppear { lower = true }
                    .onDisappear { lower = false }
            }
        }
    }
}

private struct ScannerCorners: Shape {
    func path(in rect: CGRect) -> Path {
        let length = min(36, min(rect.width, rect.height) * 0.16)
        let radius = min(14, length * 0.4)
        var path = Path()
        for corner in [CGPoint(x: rect.minX, y: rect.minY), CGPoint(x: rect.maxX, y: rect.minY),
                       CGPoint(x: rect.minX, y: rect.maxY), CGPoint(x: rect.maxX, y: rect.maxY)] {
            let dx: CGFloat = corner.x == rect.minX ? 1 : -1
            let dy: CGFloat = corner.y == rect.minY ? 1 : -1
            path.move(to: CGPoint(x: corner.x + dx * length, y: corner.y))
            path.addLine(to: CGPoint(x: corner.x + dx * radius, y: corner.y))
            path.addQuadCurve(to: CGPoint(x: corner.x, y: corner.y + dy * radius), control: corner)
            path.addLine(to: CGPoint(x: corner.x, y: corner.y + dy * length))
        }
        return path
    }
}
#endif

private enum CameraStatus {
    case starting, requestingPermission, ready, interrupted, failed(String)
}

func makeQRBarcodeRequest() -> VNDetectBarcodesRequest {
    let request = VNDetectBarcodesRequest()
    #if targetEnvironment(simulator)
    // The simulator's default revision can fail to create its inference context.
    request.revision = VNDetectBarcodesRequestRevision2
    #endif
    request.symbologies = [.qr]
    #if targetEnvironment(simulator)
    if let stages = try? request.supportedComputeStageDevices {
        for (stage, devices) in stages {
            for case let .cpu(device) in devices {
                request.setComputeDevice(.cpu(device), for: stage)
            }
        }
    }
    #endif
    return request
}

private final class QRCamera: NSObject, AVCaptureMetadataOutputObjectsDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Event {
        case state(CameraStatus), code(String)
    }

    let session = AVCaptureSession()
    private let configuration = DispatchQueue(label: "JIKA.QR.camera")
    private let frames = DispatchQueue(label: "JIKA.QR.decode")
    private let metadata = AVCaptureMetadataOutput()
    private let output = AVCaptureVideoDataOutput()
    private let request = makeQRBarcodeRequest()
    private let handler: @MainActor (QRCamera, Event) -> Void
    private var lastFrameTime = -Double.infinity
    private var consecutiveDecodeErrors = 0
    #if os(iOS)
    // Accessed on the metadata and video delegate queue.
    private var visibleRegion = CGRect.null

    func setVisibleRegion(_ region: CGRect) {
        let clipped = region.intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
        guard !clipped.isEmpty else { return }
        frames.async { self.visibleRegion = clipped }
    }

    func focus(at point: CGPoint) {
        guard (0...1).contains(point.x), (0...1).contains(point.y) else { return }
        configuration.async { [self] in
            guard session.isRunning,
                  let device = (session.inputs.first as? AVCaptureDeviceInput)?.device,
                  device.isFocusPointOfInterestSupported else { return }
            let mode: AVCaptureDevice.FocusMode = device.isFocusModeSupported(.continuousAutoFocus)
                ? .continuousAutoFocus : .autoFocus
            guard device.isFocusModeSupported(mode) else { return }
            do {
                try device.lockForConfiguration()
                defer { device.unlockForConfiguration() }
                device.focusPointOfInterest = point
                device.focusMode = mode
            } catch {
                // Scanning can continue at the current focus when the device is unavailable.
            }
        }
    }
    #endif

    init(handler: @escaping @MainActor (QRCamera, Event) -> Void) {
        self.handler = handler
        super.init()
    }

    func start() {
        configuration.async { [self] in
            let notifications: [Notification.Name] = [
                AVCaptureSession.didStartRunningNotification, AVCaptureSession.wasInterruptedNotification,
                AVCaptureSession.interruptionEndedNotification, AVCaptureSession.runtimeErrorNotification
            ]
            for name in notifications {
                NotificationCenter.default.addObserver(self, selector: #selector(sessionChanged), name: name, object: session)
            }
            do {
                if let error = try configure() {
                    deliver(.state(.failed(error)))
                    return
                }
                session.startRunning()
                if session.isRunning {
                    deliver(.state(.ready))
                }
            } catch {
                deliver(.state(.failed(L(.cameraStartError(error.localizedDescription)))))
            }
        }
    }

    private func configure() throws -> String? {
        #if os(iOS)
        let position = AVCaptureDevice.Position.back
        #else
        let position = AVCaptureDevice.Position.unspecified
        #endif
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
                ?? AVCaptureDevice.default(for: .video) else {
            return L("camera.none.available")
        }
        let input = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        guard session.canAddInput(input) else { return L("camera.unavailable") }
        session.addInput(input)
        if let preset = [AVCaptureSession.Preset.hd1920x1080, .hd1280x720].first(where: session.canSetSessionPreset) {
            session.sessionPreset = preset
        }
        if session.canAddOutput(metadata) {
            session.addOutput(metadata)
            if metadata.availableMetadataObjectTypes.contains(.qr) {
                metadata.metadataObjectTypes = [.qr]
                metadata.setMetadataObjectsDelegate(self, queue: frames)
                return nil
            }
            session.removeOutput(metadata)
        }
        // Some USB webcams supply only video frames. Use Vision to read those.
        guard session.canAddOutput(output) else { return L("camera.capture.failed") }
        session.addOutput(output)
        output.alwaysDiscardsLateVideoFrames = true
        if output.availableVideoPixelFormatTypes.contains(kCVPixelFormatType_32BGRA) {
            output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        }
        output.setSampleBufferDelegate(self, queue: frames)
        return nil
    }

    func stop() {
        configuration.async { [self] in
            NotificationCenter.default.removeObserver(self)
            metadata.setMetadataObjectsDelegate(nil, queue: nil)
            output.setSampleBufferDelegate(nil, queue: nil)
            session.stopRunning()
        }
    }

    @objc private func sessionChanged(_ update: Notification) {
        switch update.name {
        case AVCaptureSession.didStartRunningNotification:
            deliver(.state(.ready))
        case AVCaptureSession.wasInterruptedNotification:
            deliver(.state(.interrupted))
        case AVCaptureSession.interruptionEndedNotification:
            deliver(.state(session.isRunning ? .ready : .starting))
        case AVCaptureSession.runtimeErrorNotification:
            let detail = (update.userInfo?[AVCaptureSessionErrorKey] as? NSError)?.localizedDescription ?? ""
            deliver(.state(.failed(L(.cameraUnavailableReason(detail)))))
        default: break
        }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
        for case let code as AVMetadataMachineReadableCodeObject in objects {
            #if os(iOS)
            guard visibleRegion.contains(code.bounds) else { continue }
            #endif
            if let value = code.stringValue { deliver(.code(value)) }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let time = CMSampleBufferGetPresentationTimeStamp(sampleBuffer).seconds
        guard time < lastFrameTime || time - lastFrameTime >= 0.08,
              let image = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        lastFrameTime = time
        do {
            #if os(iOS)
            guard !visibleRegion.isEmpty else { return }
            // The fallback video buffer can be rotated relative to metadata coordinates.
            let width = CGFloat(CVPixelBufferGetWidth(image))
            let height = CGFloat(CVPixelBufferGetHeight(image))
            let side = min(width, height)
            request.regionOfInterest = CGRect(x: (width - side) / (2 * width), y: (height - side) / (2 * height),
                                              width: side / width, height: side / height)
            #endif
            try VNImageRequestHandler(cvPixelBuffer: image).perform([request])
            consecutiveDecodeErrors = 0
            for result in request.results ?? [] {
                if let value = result.payloadStringValue { deliver(.code(value)) }
            }
        } catch {
            consecutiveDecodeErrors += 1
            if consecutiveDecodeErrors == 10 {
                deliver(.state(.failed(L("camera.image.unreadable"))))
            }
        }
    }

    private func deliver(_ event: Event) {
        DispatchQueue.main.async { [weak self] in
            if let self { self.handler(self, event) }
        }
    }
}

#if os(macOS)
struct CameraWindowVisibility: NSViewRepresentable {
    let changed: (Bool) -> Void

    final class Probe: NSView {
        var changed: ((Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            if let window {
                for name in [NSWindow.didChangeOcclusionStateNotification, NSWindow.didMiniaturizeNotification,
                             NSWindow.didDeminiaturizeNotification] {
                    center.addObserver(self, selector: #selector(refresh), name: name, object: window)
                }
                for name in [NSApplication.didHideNotification, NSApplication.didUnhideNotification] {
                    center.addObserver(self, selector: #selector(refresh), name: name, object: NSApp)
                }
            }
            refresh()
        }

        @objc private func refresh() {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                let visible = window.map { $0.isVisible && !$0.isMiniaturized && $0.occlusionState.contains(.visible) } ?? false
                changed?(visible && !NSApp.isHidden)
            }
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.changed = changed
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) { nsView.changed = changed }

    static func dismantleNSView(_ nsView: Probe, coordinator: ()) {
        nsView.changed = nil
        NotificationCenter.default.removeObserver(nsView)
    }
}

private struct CameraPreview: NSViewRepresentable {
    let camera: QRCamera

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        let preview = AVCaptureVideoPreviewLayer(session: camera.session)
        preview.videoGravity = .resizeAspect
        view.layer = preview
        view.wantsLayer = true
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}
}
#else
private struct CameraPreview: UIViewRepresentable {
    let camera: QRCamera

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var preview: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var rotation: AVCaptureDevice.RotationCoordinator?
        private var rotationObservation: NSKeyValueObservation?
        private weak var camera: QRCamera?

        @objc private func focusAtTap(_ tap: UITapGestureRecognizer) {
            guard preview.connection != nil, !bounds.isEmpty else { return }
            let point = preview.captureDevicePointConverted(fromLayerPoint: tap.location(in: self))
            camera?.focus(at: point)
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            updateVisibleRegion()
        }

        private func updateVisibleRegion() {
            guard !bounds.isEmpty, preview.connection != nil else { return }
            camera?.setVisibleRegion(preview.metadataOutputRectConverted(fromLayerRect: bounds))
        }

        func attach(_ camera: QRCamera) {
            self.camera = camera
            preview.session = camera.session
            preview.videoGravity = .resizeAspectFill
            addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(focusAtTap(_:))))
            guard let device = (camera.session.inputs.first as? AVCaptureDeviceInput)?.device else { return }
            let rotation = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: preview)
            self.rotation = rotation
            rotationObservation = rotation.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.initial, .new]) { [weak self] _, change in
                guard let angle = change.newValue else { return }
                DispatchQueue.main.async {
                    guard let connection = self?.preview.connection, connection.isVideoRotationAngleSupported(angle) else { return }
                    connection.videoRotationAngle = angle
                    self?.updateVisibleRegion()
                }
            }
        }
    }

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.attach(camera)
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}
}
#endif
