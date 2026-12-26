import AVFoundation
import Combine
import SwiftUI
import UIKit

// MARK: - Orientation Helpers

private func videoOrientation(for deviceOrientation: UIDeviceOrientation) -> AVCaptureVideoOrientation? {
    switch deviceOrientation {
    case .portrait:
        return .portrait
    case .portraitUpsideDown:
        return .portraitUpsideDown
    case .landscapeLeft:
        return .landscapeRight
    case .landscapeRight:
        return .landscapeLeft
    default:
        return nil
    }
}

// MARK: - Thread-safe Capture Delegate

private final class PhotoCaptureHelper: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (Result<Data, Error>) -> Void

    init(completion: @escaping (Result<Data, Error>) -> Void) {
        self.completion = completion
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        if let error {
            completion(.failure(error))
            return
        }
        guard let data = photo.fileDataRepresentation() else {
            completion(.failure(MayError(.file, "Không lấy được dữ liệu ảnh từ máy ảnh.")))
            return
        }
        completion(.success(data))
    }
}

// MARK: - Isolated AVFoundation Session Controller

private final class CameraSessionController: NSObject, @unchecked Sendable {
    let session = AVCaptureSession()

    private let queue = DispatchQueue(label: "com.may.camera.session", qos: .userInitiated)
    private let photoOutput = AVCapturePhotoOutput()
    private var videoInput: AVCaptureDeviceInput?
    private var delegates: [Int64: PhotoCaptureHelper] = [:]
    private var isConfigured = false
    private var position: AVCaptureDevice.Position = .back

    struct DeviceCapabilities: Sendable {
        let maxZoom: CGFloat
        let hasFlash: Bool
        let position: AVCaptureDevice.Position
    }

    func configureAndStart(completion: @escaping @Sendable (Result<DeviceCapabilities, Error>) -> Void) {
        queue.async {
            if !self.isConfigured {
                do {
                    try self.configureLocked(position: self.position)
                    self.isConfigured = true
                } catch {
                    completion(.failure(error))
                    return
                }
            }
            if !self.session.isRunning {
                self.session.startRunning()
            }
            let caps = self.currentCapabilitiesLocked()
            completion(.success(caps))
        }
    }

    func stop() {
        queue.async {
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func switchCamera(completion: @escaping @Sendable (Result<DeviceCapabilities, Error>) -> Void) {
        queue.async {
            let next: AVCaptureDevice.Position = (self.position == .back) ? .front : .back
            do {
                try self.configureLocked(position: next)
                self.position = next
                let caps = self.currentCapabilitiesLocked()
                completion(.success(caps))
            } catch {
                completion(.failure(error))
            }
        }
    }

    func setZoom(_ factor: CGFloat, completion: @escaping @Sendable (CGFloat) -> Void) {
        queue.async {
            guard let device = self.videoInput?.device else {
                completion(1.0)
                return
            }
            let upper = min(6.0, device.activeFormat.videoMaxZoomFactor)
            let clamped = max(1.0, min(upper, factor))
            do {
                try device.lockForConfiguration()
                device.videoZoomFactor = clamped
                device.unlockForConfiguration()
                completion(clamped)
            } catch {
                completion(device.videoZoomFactor)
            }
        }
    }

    func focus(at devicePoint: CGPoint) {
        queue.async {
            guard let device = self.videoInput?.device else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                    if device.isFocusModeSupported(.continuousAutoFocus) {
                        device.focusMode = .continuousAutoFocus
                    } else if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    }
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                    if device.isExposureModeSupported(.continuousAutoExposure) {
                        device.exposureMode = .continuousAutoExposure
                    }
                }
                device.unlockForConfiguration()
            } catch {
                // Non-fatal focus failure.
            }
        }
    }

    func capturePhoto(
        flashMode: AVCaptureDevice.FlashMode,
        orientation: AVCaptureVideoOrientation,
        completion: @escaping @Sendable (Result<Data, Error>) -> Void
    ) {
        queue.async {
            guard self.session.isRunning else {
                completion(.failure(MayError(.file, "Máy ảnh chưa sẵn sàng.")))
                return
            }

            if let connection = self.photoOutput.connection(with: .video) {
                if connection.isVideoOrientationSupported {
                    connection.videoOrientation = orientation
                }
                if connection.isVideoMirroringSupported {
                    connection.isVideoMirrored = (self.position == .front)
                }
            }

            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            if let device = self.videoInput?.device,
               device.hasFlash,
               self.photoOutput.supportedFlashModes.contains(flashMode) {
                settings.flashMode = flashMode
            } else {
                settings.flashMode = .off
            }

            let uniqueId = settings.uniqueID
            let helper = PhotoCaptureHelper { [weak self] result in
                self?.queue.async {
                    self?.delegates.removeValue(forKey: uniqueId)
                }
                completion(result)
            }
            self.delegates[uniqueId] = helper
            self.photoOutput.capturePhoto(with: settings, delegate: helper)
        }
    }

    private func pickDevice(for pos: AVCaptureDevice.Position) -> AVCaptureDevice? {
        if pos == .back {
            return AVCaptureDevice.default(.builtInDualCamera, for: .video, position: .back)
                ?? AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        }
        return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
    }

    private func configureLocked(position targetPos: AVCaptureDevice.Position) throws {
        guard let device = pickDevice(for: targetPos) else {
            throw MayError(.file, "Không tìm thấy ống kính máy ảnh.")
        }

        let newInput = try AVCaptureDeviceInput(device: device)
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.photo) {
            session.sessionPreset = .photo
        }

        if let existing = videoInput {
            session.removeInput(existing)
        }

        guard session.canAddInput(newInput) else {
            throw MayError(.file, "Không thể kết nối luồng máy ảnh.")
        }
        session.addInput(newInput)
        videoInput = newInput

        if !session.outputs.contains(photoOutput), session.canAddOutput(photoOutput) {
            session.addOutput(photoOutput)
        }

        try? device.lockForConfiguration()
        if device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposureMode = .continuousAutoExposure
        }
        device.videoZoomFactor = 1.0
        device.unlockForConfiguration()
    }

    private func currentCapabilitiesLocked() -> DeviceCapabilities {
        let device = videoInput?.device
        let maxZoom = min(6.0, max(1.0, device?.activeFormat.videoMaxZoomFactor ?? 1.0))
        let hasFlash = device?.hasFlash ?? false
        return DeviceCapabilities(maxZoom: maxZoom, hasFlash: hasFlash, position: position)
    }
}

// MARK: - MainActor Camera Engine

@MainActor
final class CameraEngine: ObservableObject {
    @Published var isAuthorized = false
    @Published var permissionDenied = false
    @Published var flashMode: AVCaptureDevice.FlashMode = .auto
    @Published var hasFlash = true
    @Published var cameraPosition: AVCaptureDevice.Position = .back
    @Published var zoomFactor: CGFloat = 1.0
    @Published var maxZoomFactor: CGFloat = 5.0
    @Published var isCapturing = false
    @Published var focusPoint: CGPoint? = nil
    @Published var errorMessage: String = ""

    private let controller = CameraSessionController()
    private var lastValidOrientation: AVCaptureVideoOrientation = .portrait
    private var orientationObserver: NSObjectProtocol?
    private var focusResetTask: Task<Void, Never>?

    var session: AVCaptureSession { controller.session }

    func start() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
        if let mapped = videoOrientation(for: UIDevice.current.orientation) {
            lastValidOrientation = mapped
        }
        orientationObserver = NotificationCenter.default.addObserver(
            forName: UIDevice.orientationDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                if let mapped = videoOrientation(for: UIDevice.current.orientation) {
                    self?.lastValidOrientation = mapped
                }
            }
        }

        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            isAuthorized = true
            permissionDenied = false
            startSession()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { [weak self] granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isAuthorized = granted
                    self.permissionDenied = !granted
                    if granted {
                        self.startSession()
                    }
                }
            }
        default:
            isAuthorized = false
            permissionDenied = true
        }
    }

    func stop() {
        focusResetTask?.cancel()
        if let obs = orientationObserver {
            NotificationCenter.default.removeObserver(obs)
            orientationObserver = nil
        }
        UIDevice.current.endGeneratingDeviceOrientationNotifications()
        controller.stop()
    }

    func cycleFlash() {
        switch flashMode {
        case .auto: flashMode = .on
        case .on: flashMode = .off
        case .off: flashMode = .auto
        @unknown default: flashMode = .auto
        }
    }

    func switchCamera() {
        controller.switchCamera { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success(let caps):
                    self.cameraPosition = caps.position
                    self.hasFlash = caps.hasFlash
                    self.maxZoomFactor = caps.maxZoom
                    self.zoomFactor = 1.0
                case .failure(let err):
                    self.errorMessage = err.localizedDescription
                }
            }
        }
    }

    func setZoom(_ target: CGFloat) {
        controller.setZoom(target) { [weak self] applied in
            Task { @MainActor [weak self] in
                self?.zoomFactor = applied
            }
        }
    }

    func focus(at devicePoint: CGPoint, viewPoint: CGPoint) {
        controller.focus(at: devicePoint)
        focusPoint = viewPoint
        focusResetTask?.cancel()
        focusResetTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_100_000_000)
            guard !Task.isCancelled else { return }
            withAnimation(.easeOut(duration: 0.25)) {
                self?.focusPoint = nil
            }
        }
    }

    func captureJPEGData() async throws -> Data {
        guard !isCapturing else { throw MayError(.cancelled) }
        isCapturing = true
        defer { isCapturing = false }

        let chosenFlash = flashMode
        let chosenOrientation = lastValidOrientation
        return try await withCheckedThrowingContinuation { continuation in
            controller.capturePhoto(flashMode: chosenFlash, orientation: chosenOrientation) { result in
                continuation.resume(with: result)
            }
        }
    }

    private func startSession() {
        controller.configureAndStart { [weak self] result in
            Task { @MainActor [weak self] in
                guard let self else { return }
                switch result {
                case .success(let caps):
                    self.cameraPosition = caps.position
                    self.hasFlash = caps.hasFlash
                    self.maxZoomFactor = caps.maxZoom
                    self.zoomFactor = 1.0
                    self.errorMessage = ""
                case .failure(let err):
                    self.errorMessage = err.localizedDescription
                }
            }
        }
    }
}

// MARK: - Live Preview UIView

private final class CameraPreviewUIView: UIView {
    override class var layerClass: AnyClass {
        AVCaptureVideoPreviewLayer.self
    }

    var previewLayer: AVCaptureVideoPreviewLayer {
        layer as! AVCaptureVideoPreviewLayer
    }

    var onFocusTap: (@MainActor (CGPoint, CGPoint) -> Void)?
    var onZoomChange: (@MainActor (CGFloat) -> Void)?
    var currentZoomProvider: (@MainActor () -> CGFloat)?
    private var pinchBaseZoom: CGFloat = 1.0

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        previewLayer.videoGravity = .resizeAspectFill

        let tap = UITapGestureRecognizer(target: self, action: #selector(handleTap(_:)))
        let pinch = UIPinchGestureRecognizer(target: self, action: #selector(handlePinch(_:)))
        addGestureRecognizer(tap)
        addGestureRecognizer(pinch)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func handleTap(_ recognizer: UITapGestureRecognizer) {
        let viewPt = recognizer.location(in: self)
        let devicePt = previewLayer.captureDevicePointConverted(fromLayerPoint: viewPt)
        onFocusTap?(devicePt, viewPt)
    }

    @objc private func handlePinch(_ recognizer: UIPinchGestureRecognizer) {
        if recognizer.state == .began {
            pinchBaseZoom = currentZoomProvider?() ?? 1.0
        } else if recognizer.state == .changed {
            onZoomChange?(pinchBaseZoom * recognizer.scale)
        }
    }
}

private struct CameraPreviewRepresentable: UIViewRepresentable {
    @ObservedObject var engine: CameraEngine

    func makeUIView(context: Context) -> CameraPreviewUIView {
        let view = CameraPreviewUIView()
        view.previewLayer.session = engine.session
        view.onFocusTap = { devicePt, viewPt in
            engine.focus(at: devicePt, viewPoint: viewPt)
        }
        view.currentZoomProvider = { [weak engine] in
            engine?.zoomFactor ?? 1.0
        }
        view.onZoomChange = { factor in
            engine.setZoom(factor)
        }
        return view
    }

    func updateUIView(_ uiView: CameraPreviewUIView, context: Context) {
        if uiView.previewLayer.session !== engine.session {
            uiView.previewLayer.session = engine.session
        }
    }
}

// MARK: - Live Viewfinder Timemark Overlay

private struct LiveCameraTimemarkStamp: View {
    let config: AppConfig
    @ObservedObject var location: LocationService
    @State private var now = Date()
    private let clock = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    private static let timeFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.dateFormat = "HH:mm"
        return f
    }()

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.dateFormat = "dd/MM/yyyy"
        return f
    }()

    private static let weekdayFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "vi_VN")
        f.dateFormat = "EEEE"
        return f
    }()

    private let accentYellow = Color(red: 1.0, green: 204 / 255, blue: 0)

    private var floorText: String {
        config.timemarkFloor.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var resolvedLocation: String? {
        location.resolvedAddress(for: config)
    }

    private var hasAnyContent: Bool {
        config.timemarkShowDateTime || !floorText.isEmpty || resolvedLocation != nil
    }

    var body: some View {
        if config.timemarkEnabled && hasAnyContent {
            VStack(alignment: .leading, spacing: 6) {
                if config.timemarkShowDateTime {
                    HStack(spacing: 8) {
                        Text(Self.timeFmt.string(from: now))
                            .font(.system(size: 29, weight: .bold).monospacedDigit())
                            .foregroundColor(.white)

                        RoundedRectangle(cornerRadius: 2)
                            .fill(accentYellow)
                            .frame(width: 3, height: 27)

                        VStack(alignment: .leading, spacing: 1) {
                            Text(Self.dateFmt.string(from: now))
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundColor(.white)
                            Text(Self.weekdayFmt.string(from: now).capitalized)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundColor(.white.opacity(0.9))
                        }
                    }
                }

                if !floorText.isEmpty {
                    HStack(spacing: 5) {
                        Image(systemName: "building.2.fill")
                            .font(.system(size: 11, weight: .bold))
                            .foregroundColor(accentYellow)
                        Text(floorText)
                            .font(.system(size: 12.5, weight: .bold))
                            .foregroundColor(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(accentYellow.opacity(0.8), lineWidth: 1)
                    )
                }

                if let loc = resolvedLocation {
                    HStack(alignment: .top, spacing: 5) {
                        Image(systemName: "mappin.and.ellipse")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundColor(accentYellow)
                            .padding(.top, 1)
                        Text(loc)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundColor(.white.opacity(0.95))
                            .lineLimit(2)
                    }
                }
            }
            .shadow(color: .black.opacity(0.75), radius: 3, y: 1)
            .onReceive(clock) { date in
                now = date
            }
        }
    }
}

// MARK: - Main Timemark Camera View

struct TimemarkCameraView: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    @StateObject private var engine = CameraEngine()
    @ObservedObject private var location = LocationService.shared

    @State private var showTimemarkSheet = false
    @State private var showShutterFlash = false
    @State private var lastThumbnail: UIImage? = nil
    @State private var capturedCount: Int = 0

    private let accentYellow = Color(red: 1.0, green: 204 / 255, blue: 0)

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                    .padding(.horizontal, 16)
                    .padding(.top, 6)
                    .padding(.bottom, 10)

                Spacer(minLength: 4)

                viewfinder
                    .aspectRatio(3.0 / 4.0, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipped()

                Spacer(minLength: 8)

                constructionQuickBar
                    .padding(.horizontal, 14)
                    .padding(.bottom, 16)

                shutterBar
                    .padding(.horizontal, 26)
                    .padding(.bottom, 20)
            }
        }
        .preferredColorScheme(.dark)
        .statusBarHidden(true)
        .onAppear {
            engine.start()
            if store.config.timemarkEnabled && store.config.timemarkShowLocation {
                location.prepareForCamera()
            }
        }
        .onDisappear {
            engine.stop()
            location.stopUpdates()
        }
        .onChange(of: store.config.timemarkEnabled) { enabled in
            if enabled && store.config.timemarkShowLocation {
                location.prepareForCamera()
            } else if !enabled {
                location.stopUpdates()
            }
        }
        .onChange(of: store.config.timemarkShowLocation) { showLoc in
            if store.config.timemarkEnabled && showLoc {
                location.prepareForCamera()
            }
        }
        .sheet(isPresented: $showTimemarkSheet) {
            TimemarkConfigSheet()
        }
    }

    // MARK: Top Bar

    private var topBar: some View {
        HStack(spacing: 10) {
            Button {
                dismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(.white)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.14), in: Circle())
            }

            Spacer()

            // Quick 1-tap Timemark mode switch right on the camera screen.
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                store.setTimemarkEnabled(!store.config.timemarkEnabled, silent: true)
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: store.config.timemarkEnabled ? "clock.badge.checkmark.fill" : "clock")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundColor(store.config.timemarkEnabled ? accentYellow : .white.opacity(0.6))

                    Text("Ngày giờ · Vị trí")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(store.config.timemarkEnabled ? .white : .white.opacity(0.65))

                    Capsule()
                        .fill(store.config.timemarkEnabled ? accentYellow : Color.white.opacity(0.24))
                        .frame(width: 28, height: 16)
                        .overlay(alignment: store.config.timemarkEnabled ? .trailing : .leading) {
                            Circle()
                                .fill(store.config.timemarkEnabled ? Color.black : Color.white)
                                .frame(width: 12, height: 12)
                                .padding(2)
                        }
                        .animation(.easeInOut(duration: 0.16), value: store.config.timemarkEnabled)
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)

            Spacer()

            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                engine.cycleFlash()
            } label: {
                Image(systemName: flashSymbol)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundColor(engine.flashMode == .on ? accentYellow : .white)
                    .frame(width: 36, height: 36)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .opacity(engine.hasFlash ? 1 : 0.35)
            .disabled(!engine.hasFlash)
        }
    }

    private var flashSymbol: String {
        switch engine.flashMode {
        case .auto: return "bolt.badge.a"
        case .on: return "bolt.fill"
        case .off: return "bolt.slash"
        @unknown default: return "bolt.badge.a"
        }
    }

    // MARK: 4:3 Live Viewfinder

    private var viewfinder: some View {
        ZStack {
            if engine.permissionDenied {
                VStack(spacing: 12) {
                    Image(systemName: "camera.fill")
                        .font(.system(size: 36, weight: .light))
                        .foregroundColor(.secondary)
                    Text("Cần quyền máy ảnh")
                        .font(.headline)
                        .foregroundColor(.white)
                    Button("Mở Cài đặt") {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            } else {
                CameraPreviewRepresentable(engine: engine)
            }

            // Subtle bottom gradient inside viewfinder when Timemark is active so stamp is always crisp.
            if store.config.timemarkEnabled {
                VStack {
                    Spacer()
                    LinearGradient(
                        colors: [.clear, Color.black.opacity(0.58)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 150)
                }
                .allowsHitTesting(false)
            }

            // Focus indicator square.
            if let pt = engine.focusPoint {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .stroke(accentYellow, lineWidth: 1.5)
                    .frame(width: 68, height: 68)
                    .position(pt)
                    .allowsHitTesting(false)
            }

            // Live WYSIWYG Timemark stamp (tappable to edit floor or site address).
            VStack {
                Spacer()
                HStack(alignment: .bottom, spacing: 10) {
                    Button {
                        showTimemarkSheet = true
                    } label: {
                        LiveCameraTimemarkStamp(config: store.config, location: location)
                    }
                    .buttonStyle(.plain)

                    Spacer(minLength: 4)

                    if engine.cameraPosition == .back && engine.maxZoomFactor >= 2.0 {
                        zoomControls
                    }
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 12)
            }

            if showShutterFlash {
                Color.white.opacity(0.65)
                    .allowsHitTesting(false)
            }
        }
        .background(Color.black)
    }

    private var zoomControls: some View {
        HStack(spacing: 6) {
            zoomPill(label: "1×", target: 1.0, active: engine.zoomFactor < 1.6)
            zoomPill(label: "2×", target: 2.0, active: engine.zoomFactor >= 1.6)
        }
        .padding(3)
        .background(Color.black.opacity(0.45), in: Capsule())
    }

    private func zoomPill(label: String, target: CGFloat, active: Bool) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            engine.setZoom(target)
        } label: {
            Text(label)
                .font(.system(size: 11, weight: .bold).monospacedDigit())
                .foregroundColor(active ? accentYellow : .white)
                .frame(width: 28, height: 24)
                .background(active ? Color.white.opacity(0.18) : Color.clear, in: Circle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Construction Floor & Site Address Bar

    private var constructionQuickBar: some View {
        let floor = store.config.timemarkFloor.trimmingCharacters(in: .whitespacesAndNewlines)
        let activeAddress = location.resolvedAddress(for: store.config) ?? ""

        return HStack(spacing: 8) {
            // 1-tap Floor Stepper: [-] [Tầng X] [+]
            HStack(spacing: 0) {
                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if !store.config.timemarkEnabled {
                        store.setTimemarkEnabled(true, silent: true)
                    }
                    store.stepTimemarkFloor(delta: -1)
                } label: {
                    Image(systemName: "minus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 34)
                }

                Button {
                    showTimemarkSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "building.2.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(floor.isEmpty ? .white.opacity(0.6) : accentYellow)
                        Text(floor.isEmpty ? "Số tầng" : floor)
                            .font(.caption.weight(.semibold))
                            .foregroundColor(floor.isEmpty ? .white.opacity(0.75) : .white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 6)
                    .frame(height: 34)
                }

                Button {
                    UIImpactFeedbackGenerator(style: .light).impactOccurred()
                    if !store.config.timemarkEnabled {
                        store.setTimemarkEnabled(true, silent: true)
                    }
                    store.stepTimemarkFloor(delta: 1)
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 12, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 32, height: 34)
                }
            }
            .background(Color.white.opacity(0.14), in: Capsule())

            // Specific Address / Site Picker Button
            Button {
                showTimemarkSheet = true
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "mappin.and.ellipse")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundColor(store.config.timemarkShowLocation ? accentYellow : .white.opacity(0.5))

                    Text(addressChipTitle(activeAddress: activeAddress))
                        .font(.caption.weight(.medium))
                        .foregroundColor(.white)
                        .lineLimit(1)

                    Image(systemName: "chevron.up.chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundColor(.white.opacity(0.6))
                }
                .padding(.horizontal, 11)
                .frame(height: 34)
                .frame(maxWidth: .infinity)
                .background(Color.white.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .opacity(store.config.timemarkEnabled ? 1.0 : 0.45)
    }

    private func addressChipTitle(activeAddress: String) -> String {
        if !store.config.timemarkShowLocation {
            return "Ẩn địa chỉ"
        }
        if store.config.timemarkUseCustomAddress {
            let custom = store.config.timemarkCustomAddress.trimmingCharacters(in: .whitespacesAndNewlines)
            return custom.isEmpty ? "Chọn địa chỉ" : custom
        }
        return activeAddress.isEmpty ? "GPS tự động" : activeAddress
    }

    // MARK: Shutter Row

    private var shutterBar: some View {
        HStack {
            // Left: Last captured thumbnail + counter (tap to close and see Library)
            Button {
                dismiss()
            } label: {
                ZStack(alignment: .topTrailing) {
                    Group {
                        if let thumb = lastThumbnail {
                            Image(uiImage: thumb)
                                .resizable()
                                .scaledToFill()
                        } else {
                            Color.white.opacity(0.12)
                                .overlay {
                                    Image(systemName: "photo")
                                        .font(.system(size: 18))
                                        .foregroundColor(.white.opacity(0.55))
                                }
                        }
                    }
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(Color.white.opacity(0.28), lineWidth: 1)
                    )

                    if capturedCount > 0 {
                        Text("\(capturedCount)")
                            .font(.system(size: 11, weight: .bold).monospacedDigit())
                            .foregroundColor(.white)
                            .padding(.horizontal, 5)
                            .frame(minWidth: 19, minHeight: 19)
                            .background(MayTheme.accent, in: Capsule())
                            .offset(x: 6, y: -6)
                    }
                }
            }
            .buttonStyle(.plain)

            Spacer()

            // Center: Classic Apple Shutter Button
            Button {
                captureShot()
            } label: {
                ZStack {
                    Circle()
                        .stroke(Color.white, lineWidth: 4)
                        .frame(width: 72, height: 72)

                    Circle()
                        .fill(Color.white)
                        .frame(width: 58, height: 58)
                        .scaleEffect(engine.isCapturing ? 0.88 : 1.0)
                        .animation(.easeOut(duration: 0.12), value: engine.isCapturing)
                }
            }
            .buttonStyle(.plain)
            .disabled(!engine.isAuthorized || engine.isCapturing)

            Spacer()

            // Right: Flip Camera
            Button {
                UIImpactFeedbackGenerator(style: .light).impactOccurred()
                engine.switchCamera()
            } label: {
                Image(systemName: "arrow.triangle.2.circlepath.camera")
                    .font(.system(size: 19, weight: .medium))
                    .foregroundColor(.white)
                    .frame(width: 48, height: 48)
                    .background(Color.white.opacity(0.14), in: Circle())
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: Capture & Stamp Pipeline

    private func captureShot() {
        guard !engine.isCapturing else { return }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()

        withAnimation(.easeOut(duration: 0.06)) {
            showShutterFlash = true
        }
        Task {
            try? await Task.sleep(nanoseconds: 95_000_000)
            withAnimation(.easeIn(duration: 0.12)) {
                showShutterFlash = false
            }
        }

        let stamp = location.currentStamp(for: store.config)
        let targetAlbum = store.config.album

        Task {
            do {
                let rawJPEG = try await engine.captureJPEGData()
                let processed: (PickedMediaFile, UIImage?) = try await Task.detached(priority: .userInitiated) {
                    let file = try MediaService.writeCameraJPEGData(rawJPEG, timemark: stamp)
                    let thumb = MediaService.makeThumbnailData(from: file.tempURL, maxPixelSize: 180)
                        .flatMap { MediaService.decodeForDisplay(data: $0) }
                    return (file, thumb)
                }.value

                lastThumbnail = processed.1
                capturedCount += 1
                store.enqueueCapturedFile(processed.0, album: targetAlbum)
            } catch let err as MayError where err.code == .cancelled {
                // Ignore rapid duplicate trigger.
            } catch {
                store.notify(error.localizedDescription)
            }
        }
    }
}

// MARK: - Construction Floor & Address Configuration Sheet

struct TimemarkConfigSheet: View {
    @EnvironmentObject private var store: MayStore
    @Environment(\.dismiss) private var dismiss

    @ObservedObject private var location = LocationService.shared
    @StateObject private var addressSearch = AddressSearchService()

    @State private var customFloorInput: String = ""
    @State private var customAddressInput: String = ""

    private let floorColumns = Array(repeating: GridItem(.flexible(), spacing: 8), count: 4)

    var body: some View {
        NavigationStack {
            List {
                Section("Hiển thị trên ảnh") {
                    Toggle("Bật dấu Timemark", isOn: Binding(
                        get: { store.config.timemarkEnabled },
                        set: { store.setTimemarkEnabled($0, silent: true) }
                    ))

                    if store.config.timemarkEnabled {
                        Toggle("Ngày & giờ", isOn: Binding(
                            get: { store.config.timemarkShowDateTime },
                            set: { store.setTimemarkShowDateTime($0) }
                        ))

                        Toggle("Vị trí & địa chỉ", isOn: Binding(
                            get: { store.config.timemarkShowLocation },
                            set: { store.setTimemarkShowLocation($0) }
                        ))
                    }
                }

                Section("Số tầng công trình") {
                    HStack(spacing: 10) {
                        Text(store.config.timemarkFloor.isEmpty ? "Chưa chọn tầng" : store.config.timemarkFloor)
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(store.config.timemarkFloor.isEmpty ? .secondary : .primary)

                        Spacer()

                        if !store.config.timemarkFloor.isEmpty {
                            Button("Bỏ") {
                                store.setTimemarkFloor("")
                                customFloorInput = ""
                            }
                            .font(.caption.weight(.medium))
                            .foregroundColor(MayTheme.danger)
                            .buttonStyle(.borderless)
                        }

                        HStack(spacing: 4) {
                            Button {
                                store.stepTimemarkFloor(delta: -1)
                                customFloorInput = store.config.timemarkFloor
                            } label: {
                                Image(systemName: "minus")
                                    .frame(width: 30, height: 28)
                            }
                            .buttonStyle(.bordered)

                            Button {
                                store.stepTimemarkFloor(delta: 1)
                                customFloorInput = store.config.timemarkFloor
                            } label: {
                                Image(systemName: "plus")
                                    .frame(width: 30, height: 28)
                            }
                            .buttonStyle(.bordered)
                        }
                    }

                    HStack(spacing: 8) {
                        TextField("Nhập tầng / khu vực (vd: Tầng 5 - Khu A)", text: $customFloorInput)
                            .submitLabel(.done)
                            .onSubmit {
                                store.setTimemarkFloor(customFloorInput)
                            }

                        if customFloorInput.trimmingCharacters(in: .whitespacesAndNewlines) != store.config.timemarkFloor {
                            Button("Đặt") {
                                store.setTimemarkFloor(customFloorInput)
                            }
                            .font(.subheadline.weight(.semibold))
                            .buttonStyle(.borderless)
                        }
                    }

                    LazyVGrid(columns: floorColumns, spacing: 8) {
                        floorChip(title: "Không", value: "")
                        ForEach(FloorPresets.quickPicks, id: \.self) { label in
                            floorChip(title: label, value: label)
                        }
                    }
                    .padding(.vertical, 4)
                }

                Section("Địa chỉ công trình") {
                    Picker("Nguồn địa chỉ", selection: Binding(
                        get: { store.config.timemarkUseCustomAddress },
                        set: { store.setTimemarkUseCustomAddress($0) }
                    )) {
                        Text("GPS tự động").tag(false)
                        Text("Địa chỉ cụ thể").tag(true)
                    }
                    .pickerStyle(.segmented)

                    if !store.config.timemarkUseCustomAddress {
                        HStack(spacing: 8) {
                            Image(systemName: "location.fill")
                                .foregroundColor(MayTheme.accent)
                            Text(location.addressText.isEmpty ? (location.coordinateText.isEmpty ? "Đang lấy vị trí GPS…" : location.coordinateText) : location.addressText)
                                .font(.subheadline)
                                .foregroundColor(location.addressText.isEmpty ? .secondary : .primary)
                        }

                        if !location.addressText.isEmpty {
                            Button("Chỉnh sửa từ GPS hiện tại") {
                                customAddressInput = location.addressText
                                store.setTimemarkCustomAddress(location.addressText, remember: false)
                            }
                            .font(.subheadline)
                        }
                    } else {
                        HStack(spacing: 8) {
                            TextField("Nhập tên công trình hoặc tìm địa chỉ…", text: $customAddressInput)
                                .submitLabel(.done)
                                .onSubmit {
                                    saveCustomAddress(customAddressInput)
                                }
                                .onChange(of: customAddressInput) { newVal in
                                    addressSearch.updateQuery(newVal, near: location.lastCoordinate)
                                }

                            if !customAddressInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                Button("Lưu") {
                                    saveCustomAddress(customAddressInput)
                                }
                                .font(.subheadline.weight(.semibold))
                                .buttonStyle(.borderless)
                            }
                        }

                        if !addressSearch.suggestions.isEmpty {
                            ForEach(addressSearch.suggestions) { suggestion in
                                Button {
                                    let chosen = suggestion.fullText
                                    customAddressInput = chosen
                                    saveCustomAddress(chosen)
                                } label: {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(suggestion.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundColor(.primary)
                                        if !suggestion.subtitle.isEmpty {
                                            Text(suggestion.subtitle)
                                                .font(.caption)
                                                .foregroundColor(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                }

                if !store.config.timemarkSavedAddresses.isEmpty {
                    Section("Địa chỉ đã lưu") {
                        ForEach(store.config.timemarkSavedAddresses, id: \.self) { saved in
                            let isSelected = store.config.timemarkUseCustomAddress && store.config.timemarkCustomAddress == saved
                            Button {
                                customAddressInput = saved
                                store.setTimemarkCustomAddress(saved, remember: true)
                                addressSearch.clear()
                            } label: {
                                HStack {
                                    Text(saved)
                                        .font(.subheadline)
                                        .foregroundColor(.primary)
                                        .lineLimit(2)
                                    Spacer()
                                    if isSelected {
                                        Image(systemName: "checkmark")
                                            .foregroundColor(MayTheme.accent)
                                            .fontWeight(.semibold)
                                    }
                                }
                            }
                            .swipeActions(edge: .trailing) {
                                Button("Xóa", role: .destructive) {
                                    store.removeSavedAddress(saved)
                                }
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Ngày giờ · Vị trí · Tầng")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Xong") {
                        let trimmedAddr = customAddressInput.trimmingCharacters(in: .whitespacesAndNewlines)
                        if store.config.timemarkUseCustomAddress && !trimmedAddr.isEmpty && trimmedAddr != store.config.timemarkCustomAddress {
                            store.setTimemarkCustomAddress(trimmedAddr, remember: true)
                        }
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .onAppear {
                customFloorInput = store.config.timemarkFloor
                customAddressInput = store.config.timemarkCustomAddress
                if !store.config.timemarkUseCustomAddress {
                    location.prepareForCamera()
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func floorChip(title: String, value: String) -> some View {
        let selected = store.config.timemarkFloor == value
        return Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            store.setTimemarkFloor(value)
            customFloorInput = value
        } label: {
            Text(title)
                .font(.caption.weight(selected ? .semibold : .medium))
                .foregroundColor(selected ? .white : .primary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 7)
                .padding(.horizontal, 4)
                .background(
                    selected ? MayTheme.accent : Color(.secondarySystemFill),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
        }
        .buttonStyle(.plain)
    }

    private func saveCustomAddress(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        store.setTimemarkCustomAddress(trimmed, remember: true)
        addressSearch.clear()
    }
}
