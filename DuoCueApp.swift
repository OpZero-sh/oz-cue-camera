import AuthenticationServices
import CryptoKit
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

private final class Camera: NSObject, AVCapturePhotoCaptureDelegate, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "sh.opzero.duocue.capture")
    private let output = AVCapturePhotoOutput()
    private var cameraDevice: AVCaptureDevice?
    private let metadata = AVCaptureMetadataOutput()
    private var trackedFace: Int?
    private var faces: [AVMetadataFaceObject] = []
    private var faceSink: (@Sendable ([AVMetadataFaceObject], Int?) -> Void)?
    private var lastFocus = Date.distantPast
    private var lastSeen = Date.distantPast
    private var frameAspect: CGFloat = 1
    private var configured = false
    private var completion: (@Sendable (String, SendablePhoto?) -> Void)?

    func start() async -> Bool {
        guard await AVCaptureDevice.requestAccess(for: .video) else { return false }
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
                    self.session.commitConfiguration()
                    self.configured = true
                }
                if !self.session.isRunning { self.session.startRunning() }
                continuation.resume(returning: self.session.isRunning)
            }
        }
    }

    func stop() {
        queue.async { if self.session.isRunning { self.session.stopRunning() } }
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
            self.trackedFace = faceID
            self.lastSeen = .now
            self.lastFocus = .now
            self.adjustFocus(at: point)
            self.faceSink?(self.faces, self.trackedFace)
        }
    }

    private func adjustFocus(at point: CGPoint) {
        guard let device = cameraDevice, (try? device.lockForConfiguration()) != nil else { return }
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

    func capture(rotation: CGFloat, aspect: CGFloat, complete: @escaping @Sendable (String, SendablePhoto?) -> Void) {
        queue.async {
            guard self.session.isRunning, self.completion == nil else {
                complete("Camera isn’t ready.", nil)
                return
            }
            self.completion = complete
            self.frameAspect = aspect
            if let connection = self.output.connection(with: .video), connection.isVideoRotationAngleSupported(rotation) {
                connection.videoRotationAngle = rotation
            }
            self.output.capturePhoto(with: AVCapturePhotoSettings(), delegate: self)
        }
    }

    private static func crop(_ data: Data, to aspect: CGFloat) -> Data? {
        guard aspect.isFinite, aspect > 0,
              let source = CIImage(data: data, options: [.applyOrientationProperty: true]) else { return nil }
        let bounds = source.extent
        var width = bounds.width
        var height = bounds.height
        if width / height > aspect { width = floor(height * aspect) }
        else { height = floor(width / aspect) }
        let rect = CGRect(x: floor(bounds.midX - width / 2), y: floor(bounds.midY - height / 2),
                          width: width, height: height)
        guard let frame = CIContext().createCGImage(source, from: rect) else { return nil }
        let result = NSMutableData()
        guard let writer = CGImageDestinationCreateWithData(result, UTType.jpeg.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(writer, frame,
            [kCGImageDestinationLossyCompressionQuality: 0.96] as CFDictionary)
        return CGImageDestinationFinalize(writer) ? result as Data : nil
    }

    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: (any Error)?) {
        let data = error == nil ? photo.fileDataRepresentation() : nil
        queue.async {
            guard let complete = self.completion else { return }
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
    private var frameLayers: [CAShapeLayer] = []
    private var visibleFaces: [(Int, CGRect)] = []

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
    override func layoutSubviews() {
        super.layoutSubviews()
        let angle: CGFloat
        switch window?.windowScene?.effectiveGeometry.interfaceOrientation {
        case .landscapeLeft: angle = 0
        case .landscapeRight: angle = 180
        case .portraitUpsideDown: angle = 270
        default: angle = 90
        }
        if let connection = video.connection, connection.isVideoRotationAngleSupported(angle) {
            connection.videoRotationAngle = angle
        }
        if bounds.height > 0 { framingChanged?(angle, bounds.width / bounds.height) }
    }
}
private struct Preview: UIViewRepresentable {
    let camera: Camera
    let framingChanged: (CGFloat, CGFloat) -> Void
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.video.videoGravity = .resizeAspectFill
        view.video.session = camera.session
        view.framingChanged = framingChanged
        view.focus = { camera.focus(at: $0, faceID: $1) }
        camera.setFaceSink { [weak view] faces, selected in
            Task { @MainActor in view?.showFaces(faces, selected: selected) }
        }
        view.addGestureRecognizer(UITapGestureRecognizer(target: view, action: #selector(PreviewView.tapped(_:))))
        return view
    }
    func updateUIView(_ uiView: PreviewView, context: Context) {
        uiView.framingChanged = framingChanged
        uiView.setNeedsLayout()
    }
}

private struct Cue: View {
    let url: URL?
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let url { CueLoop(url: url).id(url).ignoresSafeArea() }
            else {
                TimelineView(.animation) { time in
                    let pulse = sin(time.date.timeIntervalSinceReferenceDate * 5)
                    Image(systemName: "star.fill").font(.system(size: 130, weight: .bold))
                        .foregroundStyle(.yellow).scaleEffect(1 + 0.12 * pulse)
                        .rotationEffect(.degrees(8 * pulse))
                }
                .accessibilityLabel("Animated star")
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
private struct CameraScreen: View {
    @Environment(\.scenePhase) private var phase
    @State private var camera = Camera()
    @StateObject private var oz = OzPhotos()
    @State private var selection: PhotosPickerItem?
    @State private var clip: URL?
    @State private var cueEnabled = true
    @State private var outsideAvailable = false
    @State private var ready = false
    @State private var busy = false
    @State private var rotation: CGFloat = 90
    @State private var aspect: CGFloat = 1
    @State private var status = ""
    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if ready {
                Preview(camera: camera) { angle, ratio in
                    if rotation != angle || aspect != ratio {
                        Task { @MainActor in rotation = angle; aspect = ratio }
                    }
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
                            }.accessibilityLabel("Use animated star")
                        }
                        cloudMenu
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 6)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)

                    if !ready {
                        Text("Camera unavailable. Check camera access in Settings.")
                            .multilineTextAlignment(.center)
                            .padding(12)
                            .background(.black.opacity(0.7), in: .rect(cornerRadius: 12))
                            .padding()
                    }

                    if landscape {
                        VStack(spacing: 12) {
                            shutter
                            cueToggle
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
                            }
                        }
                        .padding(.bottom, 10)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
                    }
                }
                .foregroundStyle(.white)
            }
        }
        .preferredColorScheme(.dark)
        .sceneAccessory {
            CameraCaptureAccessory(isEnabled: $cueEnabled) {
                Cue(url: clip)
            }.onAvailabilityChange { outsideAvailable = $0 }
        }
        .task(id: phase) {
            if phase == .active { ready = await camera.start(); if Task.isCancelled { camera.stop() } }
            else { camera.stop() }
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
            busy = true
            status = ""
            let alsoSave = oz.enabled
            camera.capture(rotation: rotation, aspect: aspect) { result, photo in
                Task { @MainActor in
                    status = result
                    busy = false
                    if alsoSave, let photo, oz.enabled, oz.connected {
                        do { try await oz.upload(photo.bytes); status = "Saved to Apple Photos and OZ Photos" }
                        catch { status = "Saved to Apple Photos. OZ Photos copy failed." }
                    }
                }
            }
        } label: {
            Circle().fill(.white).frame(width: 58, height: 58)
                .padding(4).overlay(Circle().stroke(.white, lineWidth: 2))
                .shadow(color: .black.opacity(0.65), radius: 4)
        }.accessibilityLabel("Take photo").disabled(!ready || busy)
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
