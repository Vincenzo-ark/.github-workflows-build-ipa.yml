import Foundation
import Combine
import UIKit
import MWDATCore
import MWDATCamera

/// Owns the Meta Wearables registration and camera session lifecycle.
///
/// DAT 0.9 and newer expose the camera as a capability attached to a
/// `DeviceSession`; the video stream is `camera.stream`.
@MainActor
final class RayBanManager: NSObject, ObservableObject, FrameSource {
    @Published var latestFrame: Data?
    @Published var latestImage: UIImage?
    @Published private(set) var isRunning = false
    @Published private(set) var connectionStatus: FrameSourceStatus = .disconnected
    @Published var frameCount = 0

    let sourceType: FrameSourceType = .rayBan

    @Published var glassesName = "Not Connected"
    @Published var hasActiveDevice = false
    @Published var hasEligibleDevice = false
    @Published private(set) var sessionPhase = "Idle"
    @Published private(set) var videoPhase = "Idle"
    @Published private(set) var lastIssue: String?
    private var streamID = UUID()

    func retryVideo() {
        stop()
        do { try start() } catch { lastIssue = error.localizedDescription }
    }
    @Published var registrationState = "unregistered"
    @Published private(set) var isRegistered = false
    @Published private(set) var isUnregistering = false

    private let wearables = Wearables.shared
    private var deviceSelector: AutoDeviceSelector?
    private var deviceSession: DeviceSession?
    private var camera: MWDATCamera.Camera?

    // Listener tokens keep SDK callbacks registered for the object's lifetime.
    private var sessionStateToken: AnyListenerToken?
    private var sessionErrorToken: AnyListenerToken?
    private var streamStateToken: AnyListenerToken?
    private var frameToken: AnyListenerToken?
    private var streamErrorToken: AnyListenerToken?

    private var registrationTask: Task<Void, Never>?
    private var deviceMonitorTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var wantsStreaming = false
    private var stoppingByRequest = false
    private var reconnectAttempt = 0

    private var frameInterval: TimeInterval = 1.0
    private var jpegQuality: CGFloat = 0.5
    private var lastCaptureTime = Date.distantPast

    func configure(frameInterval: TimeInterval = 1.0, jpegQuality: CGFloat = 0.5) {
        self.frameInterval = max(0.1, frameInterval)
        self.jpegQuality = min(max(jpegQuality, 0.1), 1.0)
    }

    // MARK: Registration and device discovery

    func startMonitoringRegistration() {
        guard registrationTask == nil else { return }
        updateRegistrationState(wearables.registrationState)

        registrationTask = Task { @MainActor [weak self, wearables] in
            for await state in wearables.registrationStateStream() {
                guard let self, !Task.isCancelled else { return }
                self.updateRegistrationState(state)
            }
        }

        deviceMonitorTask = Task { @MainActor [weak self, wearables] in
            for await devices in wearables.devicesStream() {
                guard let self, !Task.isCancelled else { return }
                self.hasActiveDevice = !devices.isEmpty
                self.glassesName = devices.isEmpty ? "No Device" : "Ray-Ban Meta"
                if devices.isEmpty { self.hasEligibleDevice = false }
                if !devices.isEmpty, self.wantsStreaming, self.deviceSession == nil {
                    self.scheduleReconnect()
                }
            }
        }
    }

    private func updateRegistrationState(_ state: RegistrationState) {
        registrationState = String(describing: state)
        isRegistered = state == .registered
        if isRegistered {
            print("[RayBan] Registration complete")
        }
    }

    func register() async {
        guard !isRegistered else { return }
        do {
            connectionStatus = .connecting
            try await wearables.startRegistration()
        } catch {
            connectionStatus = .error("Meta AI registration failed: \(error.localizedDescription)")
            print("[RayBan] Registration error: \(error)")
        }
    }

    func unregister() async {
        guard isRegistered, !isUnregistering else { return }
        stop()
        isUnregistering = true
        defer { isUnregistering = false }
        do {
            try await wearables.startUnregistration()
        } catch {
            connectionStatus = .error("Meta AI disconnection failed: \(error.localizedDescription)")
            print("[RayBan] Unregistration error: \(error)")
        }
    }

    // MARK: FrameSource

    func start() throws {
        guard !wantsStreaming else { return }
        startMonitoringRegistration()

        guard isRegistered else {
            connectionStatus = .error("Connect the glasses with Meta AI first, then try again.")
            return
        }

        lastIssue = nil
        frameCount = 0
        wantsStreaming = true
        stoppingByRequest = false
        reconnectAttempt = 0
        connectionStatus = .connecting
        launchStartAttempt()
    }

    private func launchStartAttempt() {
        guard startTask == nil, wantsStreaming else { return }
        startTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.startSessionAndCamera()
            guard !Task.isCancelled else { return }
            self.startTask = nil
            if self.wantsStreaming, self.deviceSession == nil {
                self.scheduleReconnect()
            }
        }
    }

    private func startSessionAndCamera() async {
        guard wantsStreaming, deviceSession == nil else { return }
        guard isRegistered else {
            wantsStreaming = false
            connectionStatus = .error("Reconnect the glasses with Meta AI, then try again.")
            return
        }

        do {
            sessionPhase = "Camera permission"
            let permission = try await wearables.checkPermissionStatus(.camera)
            guard !Task.isCancelled else { return }
            if permission != .granted {
                let requestedPermission = try await wearables.requestPermission(.camera)
                guard requestedPermission == .granted else {
                    throw RayBanError.cameraPermissionDenied
                }
            }

            guard wantsStreaming, !Task.isCancelled else { return }

            sessionPhase = "Finding glasses"
            let selector = AutoDeviceSelector(wearables: wearables)
            deviceSelector = selector
            try await waitForEligibleDevice(using: selector)
            guard wantsStreaming, !Task.isCancelled else { return }

            sessionPhase = "Opening session"
            let session = try wearables.createSession(deviceSelector: selector)
            deviceSession = session
            observe(session: session)

            // DAT's DeviceSession.start() is synchronous. Camera creation must wait
            // until the session publishes `.started`.
            try session.start()
        } catch {
            guard !Task.isCancelled else { return }
            lastIssue = "Session: " + error.localizedDescription
            hasEligibleDevice = false
            connectionStatus = .error(error.localizedDescription)
            print("[RayBan] Session setup error: \(error)")
            deviceSession?.stop()
            detachCamera()
            deviceSession = nil
            deviceSelector = nil
            if error is RayBanError {
                // A user-denied permission needs an explicit retry after changing it
                // in Meta AI; do not reopen the permission handoff on a timer.
                wantsStreaming = false
            }
        }
    }

    private func waitForEligibleDevice(using selector: AutoDeviceSelector) async throws {
        connectionStatus = .connecting
        hasEligibleDevice = false

        let isEligible = try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask { @MainActor in
                for await deviceIdentifier in selector.activeDeviceStream() {
                    try Task.checkCancellation()
                    if deviceIdentifier != nil {
                        self.hasEligibleDevice = true
                        return true
                    }
                }
                return false
            }
            group.addTask {
                try await Task.sleep(for: .seconds(20))
                return false
            }

            let result = try await group.next() ?? false
            group.cancelAll()
            return result
        }

        guard isEligible else {
            hasEligibleDevice = false
            throw RayBanError.noEligibleDevice
        }
    }

    private func observe(session: DeviceSession) {
        sessionStateToken = session.statePublisher.listen { [weak self, weak session] state in
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, self.deviceSession === session else { return }
                self.handle(sessionState: state, session: session)
            }
        }

        sessionErrorToken = session.errorPublisher.listen { [weak self, weak session] error in
            Task { @MainActor [weak self, weak session] in
                guard let self, let session, self.deviceSession === session else { return }
                self.lastIssue = "Session: " + error.localizedDescription
                let message = error.localizedDescription
                self.connectionStatus = .error(message)
                print("[RayBan] Device session error: \(message)")
            }
        }
    }

    private func handle(sessionState state: DeviceSessionState, session: DeviceSession) {
        sessionPhase = switch state {
        case .idle: "Idle"
        case .starting: "Starting"
        case .started: "Started"
        case .paused: "Paused"
        case .stopping: "Stopping"
        case .stopped: "Stopped"
        @unknown default: "Unknown"
        }
        switch state {
        case .idle, .starting, .stopping:
            connectionStatus = .connecting
        case .started:
            connectionStatus = .connecting
            if camera == nil { attachCamera(to: session) }
        case .paused:
            isRunning = false
            connectionStatus = .connecting
        case .stopped:
            isRunning = false
            hasEligibleDevice = false
            detachCamera()
            deviceSession = nil
            deviceSelector = nil
            sessionStateToken = nil
            sessionErrorToken = nil
            if wantsStreaming && !stoppingByRequest {
                connectionStatus = .connecting
                scheduleReconnect()
            } else {
                connectionStatus = .disconnected
            }
        @unknown default:
            connectionStatus = .error("Meta Wearables returned an unknown session state.")
        }
    }

    private func attachCamera(to session: DeviceSession) {
        guard wantsStreaming, camera == nil else { return }
        do {
            let config = StreamConfiguration(
                videoCodec: VideoCodec.raw,
                resolution: StreamingResolution.low,
                frameRate: 7 // Reduce bandwidth on Bluetooth Classic.
            )
            guard let camera = try session.addCamera(config: config) else {
                throw RayBanError.cameraUnavailable
            }

            videoPhase = "Starting camera"
            self.camera = camera
            observe(stream: camera.stream)
            camera.stream.start()
        } catch {
            connectionStatus = .error(error.localizedDescription)
            lastIssue = "Camera: " + error.localizedDescription
            print("[RayBan] Camera setup error: \(error)")
            session.stop()
        }
    }

    private func observe(stream: MWDATCamera.Stream) {
        let id = UUID()
        streamID = id
        streamStateToken = stream.statePublisher.listen { [weak self] (state: StreamState) in
            Task { @MainActor [weak self] in
                guard let self, self.streamID == id else { return }
                self.videoPhase = switch state {
                case .starting: "Starting"
                case .waitingForDevice: "Waiting for device"
                case .streaming: "Streaming"
                case .paused: "Paused"
                case .stopping: "Stopping"
                case .stopped: "Stopped"
                @unknown default: "Unknown"
                }
                switch state {
                case .streaming:
                    self.isRunning = true
                    self.connectionStatus = .connected
                    self.reconnectAttempt = 0
                case .starting, .waitingForDevice, .stopping:
                    self.isRunning = false
                    self.connectionStatus = .connecting
                case .paused:
                    self.isRunning = false
                    self.connectionStatus = .connecting
                case .stopped:
                    self.camera?.stop()
                    self.detachCamera()
                    self.isRunning = false
                    if self.wantsStreaming {
                        self.connectionStatus = .connecting
                        self.deviceSession?.stop()
                    }
                @unknown default:
                    self.connectionStatus = .error("Meta Wearables returned an unknown camera state.")
                }
            }
        }

        frameToken = stream.videoFramePublisher.listen { [weak self] (frame: VideoFrame) in
            Task { @MainActor [weak self] in
                guard let self, self.streamID == id, self.wantsStreaming, let image = frame.makeUIImage() else { return }
                self.latestImage = image
                self.frameCount += 1
                let now = Date()
                guard now.timeIntervalSince(self.lastCaptureTime) >= self.frameInterval else { return }
                self.lastCaptureTime = now
                self.latestFrame = image.jpegData(compressionQuality: self.jpegQuality)
            }
        }

        streamErrorToken = stream.errorPublisher.listen { [weak self] (error: StreamError) in
            Task { @MainActor [weak self] in
                guard let self, self.streamID == id else { return }
                self.lastIssue = "Video: " + error.localizedDescription
                let message = error.localizedDescription
                self.connectionStatus = .error(message)
                self.isRunning = false
                print("[RayBan] Stream error: \(message)")
            }
        }
    }

    private func scheduleReconnect() {
        guard wantsStreaming, reconnectTask == nil, startTask == nil else { return }
        let delay = min(pow(2.0, Double(reconnectAttempt)), 30.0)
        reconnectAttempt = min(reconnectAttempt + 1, 5)
        reconnectTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard let self, !Task.isCancelled else { return }
            self.reconnectTask = nil
            guard self.wantsStreaming, self.deviceSession == nil else { return }
            self.launchStartAttempt()
        }
    }

    func stop() {
        wantsStreaming = false
        hasEligibleDevice = false
        sessionPhase = "Idle"
        videoPhase = "Idle"
        stoppingByRequest = true
        startTask?.cancel()
        startTask = nil
        reconnectTask?.cancel()
        reconnectTask = nil

        camera?.stop()
        deviceSession?.stop()
        detachCamera()
        deviceSession = nil
        deviceSelector = nil
        sessionStateToken = nil
        sessionErrorToken = nil

        isRunning = false
        connectionStatus = .disconnected
        latestFrame = nil
        latestImage = nil
        lastCaptureTime = .distantPast
        glassesName = hasActiveDevice ? "Ray-Ban Meta" : "Not Connected"
    }

    private func detachCamera() {
        streamID = UUID()
        latestFrame = nil
        latestImage = nil
        lastCaptureTime = .distantPast
        streamStateToken = nil
        frameToken = nil
        streamErrorToken = nil
        camera = nil
    }

    func consumeFrame() -> Data? { latestFrame }

    func cleanup() {
        stop()
        registrationTask?.cancel()
        registrationTask = nil
        deviceMonitorTask?.cancel()
        deviceMonitorTask = nil
    }
}

private enum RayBanError: LocalizedError {
    case cameraPermissionDenied
    case cameraUnavailable
    case noEligibleDevice

    var errorDescription: String? {
        switch self {
        case .cameraPermissionDenied:
            return "Camera permission was denied in Meta AI."
        case .cameraUnavailable:
            return "Meta Wearables could not create a camera for this session."
        case .noEligibleDevice:
            return "Meta AI has registered VisionClaude, but DAT has not found an eligible glasses connection yet. Keep the glasses awake with the arms open, keep Bluetooth enabled, and retry."
        }
    }
}
