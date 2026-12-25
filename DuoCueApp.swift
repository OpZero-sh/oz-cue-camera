import AuthenticationServices
import CryptoKit
import Combine
import AVFoundation
import AVKit
import ImageIO
import CoreImage
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

private struct CueMovie: Transferable {
    let url: URL
    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { file in
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString).appendingPathExtension(file.file.pathExtension)
            try FileManager.default.copyItem(at: file.file, to: url)
            return Self(url: url)
        }
    }
}

private enum CameraLens: String, Hashable, CaseIterable, Identifiable, Sendable {
    case scene = "Scene"
    case ultraWide = "Ultra wide"
    case telephoto = "Telephoto"
    case selfie = "Selfie"
    var id: String { rawValue }
}

private struct LensStatus: @unchecked Sendable {
    var options: [CameraLens] = [.scene]
    var selected: CameraLens = .scene
    var available = true
    var flash = false
    var exposureValues: [Float] = [0]
    var exposure: Float = 0
    var mirrorsPreview = false
    var lockAvailable = false
    var focusExposureLocked = false
    var device: AVCaptureDevice?
}

private final class Camera: NSObject, AVCapturePhotoCaptureDelegate, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "sh.opzero.duocue.capture")
    private let output = AVCapturePhotoOutput()
    private var cameraDevice: AVCaptureDevice?
    private var directionMap: AVCaptureDeviceDirectionMap?
    private var selectedLens: CameraLens = .scene
    private var lensSink: (@Sendable (LensStatus) -> Void)?
    private var directionAvailable = true
    private let metadata = AVCaptureMetadataOutput()
    private var trackedFace: Int?
    private var faces: [AVMetadataFaceObject] = []
    private var faceSink: (@Sendable ([AVMetadataFaceObject], Int?) -> Void)?
    private var lastFocus = Date.distantPast
    private var lastSeen = Date.distantPast
    private var frameAspect: CGFloat = 1
    private static let cropContext = CIContext()
    private var configured = false
    private var completion: (@Sendable (String, SendablePhoto?) -> Void)?
    private var captureInFlight = false
    private var captureID: Int64?
    private var focusExposureLocked = false

    func start() async -> Bool {
        guard await AVCaptureDevice.requestAccess(for: .video), !Task.isCancelled else { return false }
        return await withCheckedContinuation { continuation in
            queue.async {
                if !self.configured {
                    self.session.beginConfiguration()
                    self.session.sessionPreset = .photo
                    guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back),
                          let input = try? AVCaptureDeviceInput(device: device),
                          self.session.canAddInput(input), self.session.canAddOutput(self.output) else {
                        self.session.commitConfiguration()
                        continuation.resume(returning: false)
                        return
                    }
                    self.session.addInput(input)
                    self.session.addOutput(self.output)
                    self.cameraDevice = device
                    if self.session.canAddOutput(self.metadata) {
                        self.session.addOutput(self.metadata)
                        self.metadata.setMetadataObjectsDelegate(self, queue: self.queue)
                        if self.metadata.availableMetadataObjectTypes.contains(.face) {
                            self.metadata.metadataObjectTypes = [.face]
                        }
                    }
                    if (try? device.lockForConfiguration()) != nil {
                        if device.isFocusModeSupported(.continuousAutoFocus) { device.focusMode = .continuousAutoFocus }
                        if device.isExposureModeSupported(.continuousAutoExposure) { device.exposureMode = .continuousAutoExposure }
                        device.isSubjectAreaChangeMonitoringEnabled = true
                        device.unlockForConfiguration()
                    }
                    // Request the largest encoded still the active capture format supports.
                    if let resolution = device.activeFormat.supportedMaxPhotoDimensions.max(by: {
                        Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
                    }) {
                        self.output.maxPhotoDimensions = resolution
                    }
                    self.output.maxPhotoQualityPrioritization = .quality
                    self.session.commitConfiguration()
                    self.configured = true
                }
                if !self.session.isRunning && !self.session.isInterrupted { self.session.startRunning() }
                self.applyLens()
                continuation.resume(returning: self.session.isRunning && !self.session.isInterrupted)
            }
        }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
    }

    func setLensSink(_ sink: @escaping @Sendable (LensStatus) -> Void) {
        queue.async {
            self.lensSink = sink
            self.sendLensStatus()
        }
    }

    // AVKit's map describes direction relative to the actual preview view,
    // not the hardware's fixed front/back position. All session operations
    // remain serialized on the capture queue.
    func updateDirections(_ map: AVCaptureDeviceDirectionMap) {
        queue.async {
            self.directionMap = map
            self.applyLens()
        }
    }

    func chooseLens(_ lens: CameraLens) {
        queue.async {
            self.selectedLens = lens
            self.applyLens()
        }
    }

    private func lensOptions(in map: AVCaptureDeviceDirectionMap) -> [CameraLens] {
        let away = map.backwardFacingDeviceDescriptors
        var options: [CameraLens] = []
        if !away.isEmpty { options.append(.scene) }
        if away.contains(where: { $0.deviceType == .builtInUltraWideCamera }) { options.append(.ultraWide) }
        if away.contains(where: { $0.deviceType == .builtInTelephotoCamera }) { options.append(.telephoto) }
        if !map.forwardFacingDeviceDescriptors.isEmpty { options.append(.selfie) }
        return options
    }

    private func target(for choice: CameraLens, in map: AVCaptureDeviceDirectionMap) -> AVCaptureDeviceDescriptor? {
        let away = map.backwardFacingDeviceDescriptors
        switch choice {
        case .scene:
            return away.first(where: { $0.deviceType == .builtInWideAngleCamera }) ?? away.first
        case .ultraWide:
            return away.first(where: { $0.deviceType == .builtInUltraWideCamera })
        case .telephoto:
            return away.first(where: { $0.deviceType == .builtInTelephotoCamera })
        case .selfie:
            let toward = map.forwardFacingDeviceDescriptors
            return toward.first(where: { $0.position == .front }) ?? toward.first
        }
    }

    private func applyLens() {
        // A fold or picker change during still capture must not replace the
        // input until the current photo's data is delivered.
        guard configured, !captureInFlight, let map = directionMap else { sendLensStatus(); return }
        let options = lensOptions(in: map)
        if !options.contains(selectedLens), selectedLens != .selfie, options.contains(.scene) {
            selectedLens = .scene
        }
        guard let descriptor = target(for: selectedLens, in: map),
              let replacement = AVCaptureDevice(uniqueID: descriptor.uniqueID) else {
            directionAvailable = false
            sendLensStatus()
            return
        }
        if replacement.uniqueID == cameraDevice?.uniqueID {
            directionAvailable = true
            sendLensStatus()
            return
        }
        guard let newInput = try? AVCaptureDeviceInput(device: replacement),
              let oldInput = session.inputs.compactMap({ $0 as? AVCaptureDeviceInput })
                .first(where: { $0.device.hasMediaType(.video) }) else {
            directionAvailable = false
            sendLensStatus()
            return
        }
        directionAvailable = false
        sendLensStatus()
        session.beginConfiguration()
        session.removeInput(oldInput)
        guard session.canAddInput(newInput) else {
            if session.canAddInput(oldInput) { session.addInput(oldInput) }
            session.commitConfiguration()
            sendLensStatus()
            return
        }
        session.addInput(newInput)
        cameraDevice = replacement
        focusExposureLocked = false
        if let dimensions = replacement.activeFormat.supportedMaxPhotoDimensions.max(by: {
            Int64($0.width) * Int64($0.height) < Int64($1.width) * Int64($1.height)
        }) {
            output.maxPhotoDimensions = dimensions
        }
        if session.outputs.contains(where: { $0 === metadata }) {
            metadata.metadataObjectTypes = metadata.availableMetadataObjectTypes.contains(.face) ? [.face] : []
        }
        if (try? replacement.lockForConfiguration()) != nil {
            if replacement.isFocusModeSupported(.continuousAutoFocus) { replacement.focusMode = .continuousAutoFocus }
            if replacement.isExposureModeSupported(.continuousAutoExposure) { replacement.exposureMode = .continuousAutoExposure }
            replacement.isSubjectAreaChangeMonitoringEnabled = true
            replacement.unlockForConfiguration()
        }
        session.commitConfiguration()
        trackedFace = nil
        faces = []
        faceSink?([], nil)
        directionAvailable = true
        sendLensStatus()
    }

    private func sendLensStatus() {
        let options = directionMap.map(lensOptions(in:)) ?? [.scene]
        let device = cameraDevice
        let biasChoices: [Float] = [-2, -1, 0, 1, 2]
        let bias = device?.exposureTargetBias ?? 0
        let supported = device.map { device in biasChoices.filter {
            $0 >= device.minExposureTargetBias && $0 <= device.maxExposureTargetBias
        }} ?? [0]
        let closest = supported.min(by: { abs($0 - bias) < abs($1 - bias) }) ?? 0
        let mirrored = directionMap?.forwardFacingDeviceDescriptors.contains(where: {
            $0.uniqueID == device?.uniqueID
        }) ?? (device?.position == .front)
        lensSink?(LensStatus(options: options, selected: selectedLens, available: directionAvailable,
                            flash: output.supportedFlashModes.contains(.on), exposureValues: supported,
                            exposure: closest, mirrorsPreview: mirrored,
                            lockAvailable: device.map { $0.isFocusModeSupported(.locked) && $0.isExposureModeSupported(.locked) && $0.isFocusModeSupported(.continuousAutoFocus) && $0.isExposureModeSupported(.continuousAutoExposure) } ?? false,
                            focusExposureLocked: focusExposureLocked, device: device))
    }

    // Freeze the device's current focus/exposure, not an arbitrary lens position.
    // Face tracking stops while locked. A new tap or lens change restores auto.
    func setFocusExposureLock(_ enabled: Bool) {
        queue.async { self.applyFocusExposureLock(enabled) }
    }

    private func applyFocusExposureLock(_ enabled: Bool) {
        guard !captureInFlight, let device = cameraDevice,
              device.isFocusModeSupported(.locked), device.isExposureModeSupported(.locked),
              device.isFocusModeSupported(.continuousAutoFocus), device.isExposureModeSupported(.continuousAutoExposure),
              (try? device.lockForConfiguration()) != nil else { return }
        device.focusMode = enabled ? .locked : .continuousAutoFocus
        device.exposureMode = enabled ? .locked : .continuousAutoExposure
        device.isSubjectAreaChangeMonitoringEnabled = !enabled
        device.unlockForConfiguration()
        focusExposureLocked = enabled
        trackedFace = nil
        faceSink?(faces, nil)
        sendLensStatus()
    }

    func setExposure(_ bias: Float) {
        guard bias.isFinite else { return }
        queue.async {
            guard !self.captureInFlight, !self.focusExposureLocked, let device = self.cameraDevice,
                  (try? device.lockForConfiguration()) != nil else { return }
            let value = min(device.maxExposureTargetBias, max(device.minExposureTargetBias, bias))
            device.setExposureTargetBias(value, completionHandler: nil)
            device.unlockForConfiguration()
            self.sendLensStatus()
        }
    }

    func flashSupported() async -> Bool {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: self.output.supportedFlashModes.contains(.on))
            }
        }
    }

    func zoom(by scale: CGFloat) {
        guard scale.isFinite, scale > 0 else { return }
        queue.async {
            guard !self.captureInFlight, let device = self.cameraDevice,
                  (try? device.lockForConfiguration()) != nil else { return }
            defer { device.unlockForConfiguration() }
            let upper = min(8, device.maxAvailableVideoZoomFactor)
            let lower = device.minAvailableVideoZoomFactor
            guard upper >= lower else { return }
            device.videoZoomFactor = min(upper, max(lower, device.videoZoomFactor * scale))
        }
    }

    func setFaceSink(_ sink: @escaping @Sendable ([AVMetadataFaceObject], Int?) -> Void) {
        queue.async { self.faceSink = sink }
    }

    func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject],
                        from connection: AVCaptureConnection) {
        faces = objects.compactMap { $0 as? AVMetadataFaceObject }
        if let face = faces.first(where: { $0.faceID == trackedFace }) {
            lastSeen = .now
            let now = Date.now
            if now.timeIntervalSince(lastFocus) >= 0.28 {
                adjustFocus(at: CGPoint(x: face.bounds.midX, y: face.bounds.midY))
                lastFocus = now
            }
        } else if trackedFace != nil, Date.now.timeIntervalSince(lastSeen) >= 0.8 {
            trackedFace = nil
        }
        faceSink?(faces, trackedFace)
    }

    func focus(at point: CGPoint, faceID: Int?) {
        queue.async {
            guard !self.captureInFlight else { return }
            if self.focusExposureLocked { self.applyFocusExposureLock(false) }
            guard !self.focusExposureLocked else { return }
            self.trackedFace = faceID
            self.lastSeen = .now
            self.lastFocus = .now
            self.adjustFocus(at: point)
            self.faceSink?(self.faces, self.trackedFace)
        }
    }

    private func adjustFocus(at point: CGPoint) {
        guard !focusExposureLocked, !captureInFlight, let device = cameraDevice, (try? device.lockForConfiguration()) != nil else { return }
        defer { device.unlockForConfiguration() }
        if device.isFocusPointOfInterestSupported && device.isFocusModeSupported(.continuousAutoFocus) {
            device.focusPointOfInterest = point
            device.focusMode = .continuousAutoFocus
        }
        if device.isExposurePointOfInterestSupported && device.isExposureModeSupported(.continuousAutoExposure) {
            device.exposurePointOfInterest = point
            device.exposureMode = .continuousAutoExposure
        }
    }

    func capture(rotation: CGFloat, aspect: CGFloat, flash: AVCaptureDevice.FlashMode, complete: @escaping @Sendable (String, SendablePhoto?) -> Void) {
        queue.async {
            guard self.session.isRunning, !self.session.isInterrupted, self.directionAvailable, !self.captureInFlight else {
                complete("Camera isn’t ready.", nil)
                return
            }
            self.captureInFlight = true
            self.completion = complete
            self.frameAspect = aspect
            if let connection = self.output.connection(with: .video), connection.isVideoRotationAngleSupported(rotation) {
                connection.videoRotationAngle = rotation
            }
            let settings = self.output.availablePhotoCodecTypes.contains(.jpeg)
                ? AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
                : AVCapturePhotoSettings()
            let dimensions = self.output.maxPhotoDimensions
            if dimensions.width > 0 && dimensions.height > 0 {
                settings.maxPhotoDimensions = dimensions
            }
            settings.photoQualityPrioritization = .quality
            if self.output.supportedFlashModes.contains(flash) { settings.flashMode = flash }
            self.captureID = settings.uniqueID
            self.output.capturePhoto(with: settings, delegate: self)
        }
    }

    private static func crop(_ data: Data, to aspect: CGFloat) -> Data? {
        guard aspect.isFinite, aspect > 0,
              let source = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let bounds = source.extent
        guard let rect = CameraFraming.cropRect(in: bounds, aspect: aspect) else { return nil }
        // Preserve the camera's complete original JPEG (including orientation/EXIF)
        // when framing already matches; don't decode/re-encode unnecessarily.
        if rect == bounds,
           let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
           let type = CGImageSourceGetType(imageSource), type as String == UTType.jpeg.identifier {
            return data
        }
        guard let frame = cropContext.createCGImage(source, from: rect) else { return nil }
        let result = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, frame,
            [kCGImageDestinationLossyCompressionQuality: 0.96] as CFDictionary)
        return CGImageDestinationFinalize(writer) ? result as Data : nil
    }

    // Ignore abandoned callbacks from a previous capture after a media-services reset.
    func recoverFromRuntimeError() {
        queue.async {
            let abandoned = self.completion
            self.completion = nil
            self.captureID = nil
            self.captureInFlight = false
            abandoned?("Camera paused before the photo was captured. Try again.", nil)
            if self.focusExposureLocked { self.applyFocusExposureLock(false) }
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishCaptureFor resolvedSettings: AVCaptureResolvedPhotoSettings, error: (any Error)?) {
        let id = resolvedSettings.uniqueID
        queue.async {
            guard self.captureID == id else { return }
            self.captureID = nil
            self.captureInFlight = false
            if let complete = self.completion {
                self.completion = nil
                complete("Couldn’t capture the photo.", nil)
            }
            // The terminal capture delegate, not the processing callback, is
            // the point where replacing the input is safe.
            self.applyLens()
        }
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        let id = photo.resolvedSettings.uniqueID
        queue.async {
            guard self.captureID == id, let complete = self.completion else { return }
            self.completion = nil
            guard let data, let framed = Self.crop(data, to: self.frameAspect) else {
                complete("Couldn’t process the photo.", nil)
                return
            }
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                guard status == .authorized || status == .limited else {
                    complete("Allow photo saving in Settings.", nil)
                    return
                }
                PHPhotoLibrary.shared().performChanges {
                    PHAssetCreationRequest.forAsset().addResource(with: .photo, data: framed, options: nil)
                } completionHandler: { success, _ in
                    complete(success ? "Saved to Photos" : "Couldn’t save the photo.", success ? SendablePhoto(bytes: framed) : nil)
                }
            }
        }
    }
}

private final class PreviewView: UIView {
    override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    var video: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    var framingChanged: ((CGFloat, CGFloat) -> Void)?
    var focus: ((CGPoint, Int?) -> Void)?
    var zoom: ((CGFloat) -> Void)?
    private var frameLayers: [CAShapeLayer] = []
    private var visibleFaces: [(Int, CGRect)] = []
    private var directionCoordinator: AVCaptureDeviceDirectionCoordinator?
    private var rotationCoordinator: AVCaptureDevice.RotationCoordinator?
    private var rotationObservations: [NSKeyValueObservation] = []
    private var observedDeviceID: String?
    private var mirror = false
    private var directionAvailable = true

    func observeDirections(camera: Camera) {
        directionCoordinator = AVCaptureDeviceDirectionCoordinator(view: self, deviceTypes: [
            .builtInWideAngleCamera, .builtInUltraWideCamera, .builtInTelephotoCamera,
            .builtInInnerUltraWideCamera, .builtInOuterUltraWideCamera
        ]) { directions in
            camera.updateDirections(directions)
        }
    }

    func updateLens(_ status: LensStatus) {
        mirror = status.mirrorsPreview
        directionAvailable = status.available
        if let device = status.device, device.uniqueID != observedDeviceID {
            observedDeviceID = device.uniqueID
            let coordinator = AVCaptureDevice.RotationCoordinator(device: device, previewLayer: video)
            rotationCoordinator = coordinator
            rotationObservations = [
                coordinator.observe(\.videoRotationAngleForHorizonLevelPreview) { [weak self] _, _ in
                    Task { @MainActor in self?.setNeedsLayout() }
                },
                coordinator.observe(\.videoRotationAngleForHorizonLevelCapture) { [weak self] _, _ in
                    Task { @MainActor in self?.setNeedsLayout() }
                }
            ]
        }
        setNeedsLayout()
    }

    func showFaces(_ faces: [AVMetadataFaceObject], selected: Int?) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        frameLayers.forEach { $0.removeFromSuperlayer() }
        frameLayers = []
        visibleFaces = []
        for face in faces {
            guard let projected = video.transformedMetadataObject(for: face) else { continue }
            let frame = projected.bounds
            guard frame.intersects(bounds) else { continue }
            visibleFaces.append((face.faceID, frame))
            let overlay = CAShapeLayer()
            overlay.path = UIBezierPath(roundedRect: frame, cornerRadius: 10).cgPath
            overlay.fillColor = UIColor.clear.cgColor
            overlay.strokeColor = (face.faceID == selected ? UIColor.systemYellow : UIColor.white.withAlphaComponent(0.8)).cgColor
            overlay.lineWidth = face.faceID == selected ? 3 : 1.5
            layer.addSublayer(overlay)
            frameLayers.append(overlay)
        }
    }
    @objc func tapped(_ recognizer: UITapGestureRecognizer) {
        let point = recognizer.location(in: self)
        let target = visibleFaces.first { $0.1.insetBy(dx: -10, dy: -10).contains(point) }
        let focusPoint = target.map { CGPoint(x: $0.1.midX, y: $0.1.midY) } ?? point
        focus?(video.captureDevicePointConverted(fromLayerPoint: focusPoint), target?.0)
    }
    @objc func pinched(_ recognizer: UIPinchGestureRecognizer) {
        if recognizer.state == .changed {
            zoom?(recognizer.scale)
            recognizer.scale = 1
        }
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let angle: CGFloat
        switch window?.windowScene?.effectiveGeometry.interfaceOrientation {
        case .landscapeLeft: angle = 0
        case .landscapeRight: angle = 180
        case .portraitUpsideDown: angle = 270
        default: angle = 90
        }
        let previewAngle = rotationCoordinator?.videoRotationAngleForHorizonLevelPreview ?? angle
        let captureAngle = rotationCoordinator?.videoRotationAngleForHorizonLevelCapture ?? angle
        if let connection = video.connection {
            if connection.isVideoRotationAngleSupported(previewAngle) { connection.videoRotationAngle = previewAngle }
            if connection.isVideoMirroringSupported {
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = mirror
            }
        }
        if bounds.height > 0, directionAvailable { framingChanged?(captureAngle, bounds.width / bounds.height) }
    }
}
private struct Preview: UIViewRepresentable {
    let camera: Camera
    let framingChanged: (CGFloat, CGFloat) -> Void
    let lensChanged: (LensStatus) -> Void
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.video.videoGravity = .resizeAspectFill
        view.video.session = camera.session
        view.framingChanged = framingChanged
        view.focus = { camera.focus(at: $0, faceID: $1) }
        view.zoom = { camera.zoom(by: $0) }
        let report = lensChanged
        camera.setLensSink { [weak view] status in
            Task { @MainActor in
                view?.updateLens(status)
                report(status)
            }
        }
        view.observeDirections(camera: camera)
        camera.setFaceSink { [weak view] faces, selected in
            Task { @MainActor in view?.showFaces(faces, selected: selected) }
        }
        view.addGestureRecognizer(UITapGestureRecognizer(target: view, action: #selector(PreviewView.tapped(_:))))
        view.addGestureRecognizer(UIPinchGestureRecognizer(target: view, action: #selector(PreviewView.pinched(_:))))
        return view
    }
    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.framingChanged = framingChanged
        uiView.setNeedsLayout()
    }
}

private enum CueStyle: String, CaseIterable, Identifiable {
    case star = "Dancing star"
    case smile = "Hello smile"
    case ball = "Bouncing ball"
    case rainbow = "Rainbow"
    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .star: "star.fill"
        case .smile: "face.smiling.fill"
        case .ball: "circle.fill"
        case .rainbow: "rainbow"
        }
    }
    var color: Color {
        switch self {
        case .star: .yellow
        case .smile: .orange
        case .ball: .mint
        case .rainbow: .pink
        }
    }
}

private struct Cue: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let url: URL?
    let countdown: Int
    let style: CueStyle
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let url { CueLoop(url: url).id(url).ignoresSafeArea() }
            else {
                TimelineView(.animation) { time in
                    let pulse = reduceMotion ? 0 : sin(time.date.timeIntervalSinceReferenceDate * 5)
                    Image(systemName: style.symbol).font(.system(size: 130, weight: .bold))
                        .foregroundStyle(style.color).scaleEffect(1 + 0.12 * pulse)
                        .rotationEffect(.degrees(style == .ball ? 0 : 8 * pulse))
                        .offset(y: style == .ball ? CGFloat(28 * pulse) : 0)
                }
                .accessibilityLabel(style.rawValue)
            }
            if countdown > 0 {
                Text("\(countdown)").font(.system(size: 128, weight: .heavy, design: .rounded))
                    .foregroundStyle(.white).shadow(color: .black, radius: 12)
                    .accessibilityLabel("Photo in \(countdown) seconds")
            }
        }
    }
}
private struct CueLoop: UIViewRepresentable {
    let url: URL
    final class Playback: UIView {
        override class var layerClass: AnyClass { AVPlayerLayer.self }
        let player = AVQueuePlayer()
        var looper: AVPlayerLooper?
        func start(_ url: URL) {
            player.isMuted = true
            let layer = self.layer as! AVPlayerLayer
            layer.player = player
            layer.videoGravity = .resizeAspect
            looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: url))
            player.play()
        }
        func stop() { player.pause(); looper?.disableLooping(); looper = nil; player.removeAllItems() }
    }
    func makeUIView(context: Context) -> Playback { let view = Playback(); view.start(url); return view }
    func updateUIView(_ uiView: Playback, context: Context) {}
    static func dismantleUIView(_ uiView: Playback, coordinator: ()) { uiView.stop() }
}

@main struct DuoCueApp: App {
    var body: some Scene { WindowGroup { CameraScreen() } }
}
private struct CameraStartKey: Hashable {
    var active: Bool
    var attempt: Int
}

private struct CameraScreen: View {
    @Environment(\.scenePhase) private var phase
    @State private var camera = Camera()
    @StateObject private var oz = OzPhotos()
    @State private var selection: PhotosPickerItem?
    @State private var clip: URL?
    @State private var cueEnabled = true
    @State private var cueStyle: CueStyle = .star
    @State private var outsideAvailable = false
    @State private var ready = false
    @State private var busy = false
    @State private var rotation: CGFloat = 90
    @State private var aspect: CGFloat = 1
    @State private var status = ""
    @State private var framing = CameraFraming.screen
    @State private var flashAvailable = false
    @State private var flash: AVCaptureDevice.FlashMode = .off
    @State private var timerSeconds = 0
    @State private var countdown = 0
    @State private var countdownTask: Task<Void, Never>?
    @State private var lastShot: UIImage?
    @State private var showLastShot = false
    @State private var shotSequence = 0
    @State private var lensStatus = LensStatus()
    @State private var showGrid = false
    @State private var sessionInterrupted = false
    @State private var recovery = 0
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if ready {
                GeometryReader { canvas in
                    let size = framing.previewSize(in: canvas.size)
                    ZStack {
                        Preview(camera: camera, framingChanged: { angle, ratio in
                            if rotation != angle || aspect != ratio {
                                Task { @MainActor in rotation = angle; aspect = ratio }
                            }
                        }, lensChanged: { updated in
                            lensStatus = updated
                            flashAvailable = updated.flash
                            if !updated.flash { flash = .off }
                        })
                        if !lensStatus.available {
                            Color.black
                            Text("Camera changing…").foregroundStyle(.white)
                        } else if showGrid {
                            GeometryReader { grid in
                                Path { path in
                                    for n in [CGFloat(1.0 / 3.0), CGFloat(2.0 / 3.0)] {
                                        path.move(to: CGPoint(x: grid.size.width * n, y: 0))
                                        path.addLine(to: CGPoint(x: grid.size.width * n, y: grid.size.height))
                                        path.move(to: CGPoint(x: 0, y: grid.size.height * n))
                                        path.addLine(to: CGPoint(x: grid.size.width, y: grid.size.height * n))
                                    }
                                }.stroke(.white.opacity(0.6), lineWidth: 1)
                            }.allowsHitTesting(false)
                        }
                    }
                    .frame(width: size.width, height: size.height)
                    .clipped()
                    .position(x: canvas.size.width / 2, y: canvas.size.height / 2)
                }.ignoresSafeArea()
            }
            GeometryReader { geometry in
                let landscape = geometry.size.width > geometry.size.height
                ZStack {
                    HStack(alignment: .top, spacing: 8) {
                        clipPicker
                        Spacer(minLength: 8)
                        if clip != nil {
                            Button { clearClip(); selection = nil } label: {
                                Image(systemName: "star").frame(width: 44, height: 44)
                                    .background(.black.opacity(0.55), in: .circle)
                            }.accessibilityLabel("Use built-in cue")
                        }
                        cameraMenu
                        cloudMenu
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                    if !ready || sessionInterrupted {
                        VStack(spacing: 10) {
                            Text(sessionInterrupted ? "Camera paused" : "Camera unavailable")
                            Button("Retry camera") { recovery += 1 }.buttonStyle(.borderedProminent)
                            if AVCaptureDevice.authorizationStatus(for: .video) == .denied,
                               let settings = URL(string: UIApplication.openSettingsURLString) {
                                Link("Open Settings", destination: settings)
                            }
                        }.multilineTextAlignment(.center).padding(14)
                            .background(.black.opacity(0.75), in: .rect(cornerRadius: 12)).padding()
                    } else if lensStatus.focusExposureLocked {
                        Text("AE / AF locked").font(.caption.bold()).foregroundStyle(.yellow)
                            .padding(6).background(.black.opacity(0.6), in: .capsule)
                            .frame(maxHeight: .infinity, alignment: .center).allowsHitTesting(false)
                    }

                    if landscape {
                        VStack(spacing: 12) {
                            shutter
                            cueToggle
                            shotThumbnail
                        }
                        .padding(.trailing, 12)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                        if !status.isEmpty {
                            statusPill
                                .padding(.bottom, 10)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                        }
                    } else {
                        VStack(spacing: 8) {
                            if !status.isEmpty { statusPill }
                            ZStack(alignment: .leading) {
                                shutter.frame(maxWidth: .infinity)
                                cueToggle.padding(.leading, 18)
                                HStack { Spacer(); shotThumbnail }.padding(.trailing, 18)
                            }
                        }
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }
                    if countdown > 0 {
                        Text("\(countdown)").font(.system(size: 80, weight: .bold, design: .rounded))
                            .shadow(color: .black, radius: 6).allowsHitTesting(false)
                    }
                }
                .foregroundStyle(.white)
            }
        }
        .preferredColorScheme(.dark)
        .sceneAccessory {
            CameraCaptureAccessory(isEnabled: $cueEnabled) {
                Cue(url: clip, countdown: countdown, style: cueStyle)
            }.onAvailabilityChange { outsideAvailable = $0 }
        }
        .task(id: CameraStartKey(active: phase == .active, attempt: recovery)) {
            if phase == .active {
                let running = await camera.start()
                guard !Task.isCancelled else { return }
                ready = running
                sessionInterrupted = !running && camera.session.isInterrupted
                if running { flashAvailable = await camera.flashSupported() }
                else { flashAvailable = false }
            } else {
                cancelCountdown()
                camera.stop()
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.wasInterruptedNotification, object: camera.session).receive(on: RunLoop.main)) { _ in
            sessionInterrupted = true
            cancelCountdown()
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.interruptionEndedNotification, object: camera.session).receive(on: RunLoop.main)) { _ in
            if phase == .active { recovery += 1 }
        }
        .onReceive(NotificationCenter.default.publisher(for: AVCaptureSession.runtimeErrorNotification, object: camera.session).receive(on: RunLoop.main)) { note in
            sessionInterrupted = true
            cancelCountdown()
            camera.recoverFromRuntimeError()
            // Media services reset can be recovered by restarting the configured session.
            // Other errors remain visible with an explicit retry, rather than a retry loop.
            if let error = note.userInfo?[AVCaptureSessionErrorKey] as? AVError,
               error.code == .mediaServicesWereReset, phase == .active { recovery += 1 }
        }
        .sheet(isPresented: $showLastShot) {
            NavigationStack {
                ZStack {
                    Color.black.ignoresSafeArea()
                    if let lastShot { Image(uiImage: lastShot).resizable().scaledToFit() }
                }
                .navigationTitle("Last photo")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { showLastShot = false } } }
            }.preferredColorScheme(.dark)
        }
        .task(id: selection) {
            guard let selection else { return }
            status = "Loading clip…"
            do {
                guard let imported = try await selection.loadTransferable(type: CueMovie.self) else {
                    if !Task.isCancelled { status = "Couldn’t open that clip." }; return
                }
                if Task.isCancelled { try? FileManager.default.removeItem(at: imported.url); return }
                clearClip()
                clip = imported.url
                status = ""
            } catch {
                if !Task.isCancelled { status = "Couldn’t open that clip." }
            }
        }
    }
    private var clipPicker: some View {
        PhotosPicker(selection: $selection, matching: .videos) {
            Label(clip == nil ? "Choose clip" : "Change clip", systemImage: "film")
                .font(.subheadline.weight(.medium))
                .padding(.horizontal, 12)
                .frame(minHeight: 44)
                .background(.black.opacity(0.55), in: .capsule)
        }
    }

    private var cameraMenu: some View {
        Menu {
            Picker("Lens", selection: Binding(get: { lensStatus.selected }, set: { camera.chooseLens($0) })) {
                ForEach(lensStatus.options) { lens in Text(lens.rawValue).tag(lens) }
            }
            if lensStatus.lockAvailable {
                Toggle("Lock focus & exposure", isOn: Binding(get: { lensStatus.focusExposureLocked }, set: { camera.setFocusExposureLock($0) }))
            }
            if lensStatus.exposureValues.count > 1 && !lensStatus.focusExposureLocked {
                Picker("Exposure", selection: Binding(get: { lensStatus.exposure }, set: { camera.setExposure($0) })) {
                    ForEach(lensStatus.exposureValues, id: \.self) { value in
                        Text(value == 0 ? "0 EV" : String(format: "%+.0f EV", value)).tag(value)
                    }
                }
            }
            Toggle("Composition grid", isOn: $showGrid)
            Picker("Built-in outer cue", selection: Binding(get: { cueStyle }, set: { cueStyle = $0; clearClip(); selection = nil })) {
                ForEach(CueStyle.allCases) { cue in Text(cue.rawValue).tag(cue) }
            }
            Picker("Framing", selection: $framing) {
                ForEach(CameraFraming.allCases) { option in Text(option.rawValue).tag(option) }
            }
            if flashAvailable {
                Picker("Flash", selection: $flash) {
                    Text("Off").tag(AVCaptureDevice.FlashMode.off)
                    Text("Auto").tag(AVCaptureDevice.FlashMode.auto)
                    Text("On").tag(AVCaptureDevice.FlashMode.on)
                }
            }
            Picker("Timer", selection: $timerSeconds) {
                Text("Off").tag(0)
                Text("3 seconds").tag(3)
                Text("10 seconds").tag(10)
            }
        } label: {
            Image(systemName: "slider.horizontal.3").frame(width: 44, height: 44)
                .background(.black.opacity(0.55), in: .circle)
        }
        .accessibilityLabel("Camera settings")
        .accessibilityValue(framing.rawValue)
        .disabled(busy || countdown > 0 || sessionInterrupted)
    }

    @ViewBuilder private var shotThumbnail: some View {
        if let lastShot {
            Button { showLastShot = true } label: {
                Image(uiImage: lastShot).resizable().scaledToFill().frame(width: 44, height: 44)
                    .clipShape(.rect(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.8), lineWidth: 1))
            }.accessibilityLabel("View last saved photo")
        } else { Color.clear.frame(width: 44, height: 44).allowsHitTesting(false) }
    }

    private static func thumbnail(_ bytes: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 1200
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: cgImage)
    }

    private var cloudMenu: some View {
        Menu {
            if oz.connected {
                Toggle("Also save to OZ Photos", isOn: $oz.enabled)
                Button("Disconnect OZ Photos", role: .destructive) { oz.disconnect() }
            } else {
                Button("Connect OZ Photos") {
                    Task {
                        do {
                            try await oz.connect()
                            status = "OZ Photos connected. Turn on additional saves in the menu."
                        } catch { status = "Couldn’t connect to OZ Photos." }
                    }
                }
            }
            Divider()
            Link("Camera privacy", destination: URL(string: "https://github.com/OpZero-sh/oz-cue-camera/blob/main/PRIVACY.md")!)
            Link("OpZero privacy policy", destination: URL(string: "https://opzero.sh/privacy")!)
            Link("Support", destination: URL(string: "https://opzero.sh/support")!)
        } label: {
            Image(systemName: oz.enabled ? "icloud.fill" : "icloud")
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.55), in: .circle)
        }.accessibilityLabel("OZ Photos")
    }

    private var statusPill: some View {
        Text(status).font(.footnote).multilineTextAlignment(.center)
            .padding(.horizontal, 12).padding(.vertical, 7)
            .background(.black.opacity(0.65), in: .capsule)
            .frame(maxWidth: 300)
            .allowsHitTesting(false)
    }

    private var cueToggle: some View {
        Button { cueEnabled.toggle() } label: {
            Image(systemName: cueEnabled ? "eyes" : "eye.slash")
                .foregroundStyle(cueEnabled && outsideAvailable ? Color.yellow : Color.white)
                .frame(width: 44, height: 44)
                .background(.black.opacity(0.55), in: .circle)
        }
        .accessibilityLabel(cueEnabled ? "Turn cue off" : "Turn cue on")
        .accessibilityValue(outsideAvailable && cueEnabled ? "Outer cue ready" : "")
    }

    private var shutter: some View {
        Button {
            if countdown > 0 { cancelCountdown(); return }
            guard timerSeconds > 0 else { takePhoto(); return }
            countdown = timerSeconds
            countdownTask = Task { @MainActor in
                while countdown > 0 {
                    do { try await Task.sleep(for: .seconds(1)) }
                    catch { return }
                    guard !Task.isCancelled, phase == .active else { return }
                    countdown -= 1
                }
                countdownTask = nil
                takePhoto()
            }
        } label: {
            ZStack {
                Circle().fill(.white)
                if countdown > 0 { Image(systemName: "xmark").font(.title2.bold()).foregroundStyle(.black) }
            }
            .frame(width: 58, height: 58)
            .padding(4).overlay(Circle().stroke(.white, lineWidth: 2))
            .shadow(color: .black.opacity(0.65), radius: 4)
        }.accessibilityLabel(countdown > 0 ? "Cancel timer" : "Take photo").disabled(!ready || sessionInterrupted || busy || (!lensStatus.available && countdown == 0))
    }

    private func cancelCountdown() {
        countdownTask?.cancel()
        countdownTask = nil
        countdown = 0
    }

    private func takePhoto() {
        guard ready, !sessionInterrupted, lensStatus.available, !busy, phase == .active else { return }
        busy = true
        status = ""
        shotSequence += 1
        let shot = shotSequence
        let alsoSave = oz.enabled
        camera.capture(rotation: rotation, aspect: aspect, flash: flashAvailable ? flash : .off) { result, photo in
            Task { @MainActor in
                status = result
                busy = false
                if let photo { lastShot = Self.thumbnail(photo.bytes) }
                if alsoSave, let photo, oz.enabled, oz.connected {
                    do {
                        try await oz.upload(photo.bytes)
                        if shot == shotSequence { status = "Saved to Apple Photos and OZ Photos" }
                    } catch {
                        if shot == shotSequence { status = "Saved to Apple Photos. OZ Photos copy failed." }
                    }
                }
            }
        }
    }

    private func clearClip() {
        if let clip { try? FileManager.default.removeItem(at: clip) }
        clip = nil
    }
}

private struct SendablePhoto: Sendable { let bytes: Data }

@MainActor
private final class OzPhotos: NSObject, ObservableObject, ASWebAuthenticationPresentationContextProviding {
    @Published var enabled = false
    @Published private(set) var connected = false
    private var accessToken: String?
    private var registrationID: String?
    private var authSession: ASWebAuthenticationSession?
    private let origin = URL(string: "https://photos.mcp.opzero.sh")!
    private let resource = "https://photos.mcp.opzero.sh/mcp"
    private let redirectURI = "sh.opzero.duocue:/oauth/callback"
    private enum Failure: Error { case response, signIn, upload }
    private let transport = NoRedirect()

    private final class NoRedirect: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private lazy var http = URLSession(configuration: .ephemeral, delegate: transport, delegateQueue: nil)

    func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
        UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.keyWindow ?? ASPresentationAnchor()
    }

    func disconnect() {
        enabled = false
        connected = false
        accessToken = nil
    }

    private func opaque() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let ok = bytes.withUnsafeMutableBytes { raw in
            SecRandomCopyBytes(kSecRandomDefault, raw.count, raw.baseAddress!)
        }
        guard ok == errSecSuccess else { throw Failure.signIn }
        return base64URL(Data(bytes))
    }

    private func base64URL(_ data: Data) -> String {
        data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    private func endpoint(_ path: String) -> URL { origin.appendingPathComponent(path) }

    private func request(_ path: String, json: [String: Any]) throws -> URLRequest {
        var request = URLRequest(url: endpoint(path))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: json)
        request.timeoutInterval = 30
        return request
    }

    private func perform(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await http.data(for: request)
        guard let response = response as? HTTPURLResponse, (200..<300).contains(response.statusCode) else {
            throw Failure.response
        }
        return (data, response)
    }

    private func jsonObject(_ data: Data) throws -> [String: Any] {
        if let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] { return json }
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") where line.hasPrefix("data:") {
            if let json = try? JSONSerialization.jsonObject(with: Data(line.dropFirst(5).utf8)) as? [String: Any],
               json["id"] != nil { return json }
        }
        throw Failure.response
    }

    func connect() async throws {
        guard authSession == nil else { return }
        let client: String
        if let existing = registrationID { client = existing }
        else {
            let registration = try request("oauth/register", json: [
                "client_name": "OZ Cue Camera", "redirect_uris": [redirectURI],
                "grant_types": ["authorization_code"], "response_types": ["code"],
                "token_endpoint_auth_method": "none", "scope": "mcp:tools"
            ])
            let (result, _) = try await perform(registration)
            guard let value = try jsonObject(result)["client_id"] as? String, !value.isEmpty else {
                throw Failure.signIn
            }
            registrationID = value
            client = value
        }
        let verifier = try opaque()
        let state = try opaque()
        let challenge = base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
        let items = ["client_id": client, "redirect_uri": redirectURI, "response_type": "code",
                     "scope": "mcp:tools", "resource": resource, "state": state,
                     "code_challenge": challenge, "code_challenge_method": "S256"]
        var authorize = URLComponents(url: endpoint("oauth/authorize"), resolvingAgainstBaseURL: false)!
        authorize.queryItems = items.map { URLQueryItem(name: $0.key, value: $0.value) }
        defer { authSession = nil }
        let callback: URL = try await withCheckedThrowingContinuation { continuation in
            let session = ASWebAuthenticationSession(url: authorize.url!, callbackURLScheme: "sh.opzero.duocue") { url, error in
                if let url { continuation.resume(returning: url) }
                else { continuation.resume(throwing: error ?? Failure.signIn) }
            }
            session.presentationContextProvider = self
            authSession = session
            if !session.start() { continuation.resume(throwing: Failure.signIn) }
        }
        guard callback.scheme == "sh.opzero.duocue", callback.host == nil, callback.path == "/oauth/callback",
              let params = URLComponents(url: callback, resolvingAgainstBaseURL: false)?.queryItems,
              params.filter({ $0.name == "state" }).count == 1,
              params.first(where: { $0.name == "state" })?.value == state,
              params.filter({ $0.name == "code" }).count == 1,
              let code = params.first(where: { $0.name == "code" })?.value,
              params.first(where: { $0.name == "iss" }).map({ $0.value == origin.absoluteString }) ?? true else {
            throw Failure.signIn
        }
        var request = URLRequest(url: endpoint("oauth/token"))
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        let form = ["grant_type": "authorization_code", "client_id": client, "redirect_uri": redirectURI,
                    "code": code, "code_verifier": verifier, "resource": resource]
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
        request.httpBody = Data(form.map { $0.key + "=" + ($0.value.addingPercentEncoding(withAllowedCharacters: safe) ?? "") }.joined(separator: "&").utf8)
        let (data, _) = try await perform(request)
        guard let token = try jsonObject(data)["access_token"] as? String, !token.isEmpty else { throw Failure.signIn }
        accessToken = token
        connected = true
    }

    func upload(_ jpeg: Data) async throws {
        guard enabled, let token = accessToken else { throw Failure.signIn }
        var sessionID: String?
        var version = "2025-11-25"
        func rpc(_ method: String, _ params: [String: Any]? = nil, notification: Bool = false) async throws -> [String: Any] {
            var payload: [String: Any] = ["jsonrpc": "2.0", "method": method]
            if let params { payload["params"] = params }
            let id = UUID().uuidString
            if !notification { payload["id"] = id }
            var request = try self.request("mcp", json: payload)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            if let sessionID { request.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            if method != "initialize" { request.setValue(version, forHTTPHeaderField: "MCP-Protocol-Version") }
            let (data, response) = try await perform(request)
            if method == "initialize" { sessionID = response.value(forHTTPHeaderField: "Mcp-Session-Id") }
            if notification { return [:] }
            let result = try jsonObject(data)
            guard result["id"] as? String == id, result["error"] == nil,
                  let body = result["result"] as? [String: Any], body["isError"] as? Bool != true else { throw Failure.response }
            return body
        }

        let opened = try await rpc("initialize", ["protocolVersion": version, "capabilities": [:],
                                             "clientInfo": ["name": "OZ Cue Camera", "version": "1.0"]])
        guard let negotiated = opened["protocolVersion"] as? String,
              ["2025-03-26", "2025-06-18", "2025-11-25"].contains(negotiated) else { throw Failure.response }
        version = negotiated
        _ = try await rpc("notifications/initialized", notification: true)
        guard enabled, accessToken == token else { throw Failure.signIn }
        let digest = SHA256.hash(data: jpeg).map { String(format: "%02x", $0) }.joined()
        let prepared = try await rpc("tools/call", ["name": "prepare_photo", "arguments": [
            "name": "OZ Cue \(UUID().uuidString.prefix(8)).jpg", "type": "image/jpeg",
            "size": jpeg.count, "sha256": digest, "album": "OZ Camera"
        ]])
        guard let ownMeta = prepared["_meta"] as? [String: Any],
              let upload = ownMeta["photos"] as? [String: Any],
              let urlText = upload["url"] as? String, let url = URL(string: urlText),
              url.scheme == "https", let host = url.host, host.hasSuffix(".r2.cloudflarestorage.com"),
              url.user == nil, url.password == nil, url.port == nil,
              let uploadID = upload["uploadId"] as? String,
              enabled, accessToken == token else { throw Failure.upload }
        var put = URLRequest(url: url)
        put.httpMethod = "PUT"
        put.timeoutInterval = 60
        for (key, value) in upload["headers"] as? [String: String] ?? [:] {
            guard !["authorization", "cookie", "host"].contains(key.lowercased()) else { throw Failure.upload }
            put.setValue(value, forHTTPHeaderField: key)
        }
        put.httpBody = jpeg
        _ = try await perform(put)
        guard enabled, accessToken == token else { throw Failure.signIn }
        _ = try await rpc("tools/call", ["name": "finish_photo", "arguments": ["uploadId": uploadID]])
    }
}
