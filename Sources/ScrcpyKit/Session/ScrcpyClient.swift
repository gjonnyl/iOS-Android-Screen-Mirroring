import Foundation
import SwiftUI
import CoreMedia
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum ScrcpyClientState: Equatable, Sendable {
    case disconnected
    case connecting(step: String)
    case mirroring
    case reconnecting(attempt: Int, maxAttempts: Int, reason: String)
    case error(String)
}

public enum ScrcpyVideoSource: String, Sendable, CaseIterable, Codable {
    case display = "display"
    case camera = "camera"

    public var displayName: String {
        switch self {
        case .display: return "屏幕画面"
        case .camera: return "设备相机"
        }
    }
}

public enum ScrcpyCameraFacing: String, Sendable, CaseIterable, Codable {
    case back = "back"
    case front = "front"
    case external = "external"

    public var displayName: String {
        switch self {
        case .back: return "后置镜头"
        case .front: return "前置镜头"
        case .external: return "外接 USB 镜头"
        }
    }
}

@MainActor
public final class ScrcpyClient: ObservableObject {
    @Published public private(set) var state: ScrcpyClientState = .disconnected
    @Published public private(set) var isAdbAuthenticated: Bool = false
    @Published public private(set) var isServerStarted: Bool = false
    @Published public private(set) var isFirstFrameRendered: Bool = false
    @Published public private(set) var verifiedPeerCertFingerprint: String?
    @Published public private(set) var deviceName: String = ""
    @Published public private(set) var videoDimensions: CGSize?
    @Published public private(set) var currentFps: Double = 0.0
    @Published public private(set) var telemetrySnapshot: StreamTelemetrySnapshot = StreamTelemetrySnapshot()
    @Published public private(set) var audioTelemetry: AudioTelemetrySnapshot = AudioTelemetrySnapshot()
    @Published public private(set) var clipboardText: String = ""
    @Published public private(set) var activeServerVersion: String = "4.1"
    @Published public private(set) var activeServerSha256: String = ""
    @Published public private(set) var capabilityWarning: String?
    @Published public private(set) var emergencyProtectionBanner: String?
    @Published public private(set) var statusBanner: String?
    @Published public private(set) var lastServerOutput: String = ""
    @Published public var isTorchOn: Bool = false
    @Published public var isAudioMuted: Bool = false {
        didSet {
            audioPlayer.isMuted = isAudioMuted
            audioTelemetry = audioPlayer.snapshotTelemetry()
        }
    }

    // Isolated Camera Streaming runtime state (v2.3.0)
    @Published public var activeCameraProfile: CameraStreamProfile?
    @Published public var isCameraPreviewMirrored: Bool = false
    @Published public var isCameraHistogramEnabled: Bool = false {
        didSet {
            cameraAnalyzer.isHistogramEnabled = isCameraHistogramEnabled
        }
    }
    @Published public private(set) var cameraHistogram: CameraLuminanceHistogram = CameraLuminanceHistogram()
    @Published public private(set) var screenOffPhotographyState: ScreenOffPhotographyState = .inactive
    public let cameraAnalyzer = CameraFrameAnalyzer()

    // Sub-managers for v2.2.0 modular features (①④⑤⑦⑧⑨)
    public let deviceStateManager = AndroidDeviceStateManager()
    public let aspectManager = DisplayAspectManager()
    public let privacyManager = PrivacyAndAuthorizationManager.shared
    public let telemetryLogger = TelemetryDiagnosticsLogger()
    public let benchmarkRunner = PerformanceBenchmarkRunner()

    // Connection & stream configuration
    public var host: String
    public var port: UInt16
    public var expectedDeviceGuid: String?
    public var isUserConfirmedDevice: Bool = true
    public var activeDualPreset: DualPerformancePresetKind = .esportsUltraLowLatency
    public var videoCodec: ScrcpyVideoCodec
    public var renderBackend: ScrcpyRenderBackend
    public var interpolationMode: FrameInterpolationMode = .off {
        didSet {
            decoder.setInterpolationMode(interpolationMode)
        }
    }
    public var maxSize: Int
    public var bitRate: Int
    public var maxFps: Int
    public var audioEnabled: Bool
    public var audioBufferMs: Double
    public var serverVersion: String
    public var serverJarData: Data?

    // Requirement ①: Three independent switches (live-toggleable during session!)
    @Published public var stayAwake: Bool = true
    @Published public var turnPhysicalScreenOff: Bool = false
    @Published public var localTouchIsolation: Bool = false

    // High-refresh & low-latency tuning
    public var enableLowLatencyCodecOptions: Bool = true
    public var enableH264SpsReorderPatch: Bool = true
    public var autoDowngradeOnShortfall: Bool = true
    public var isAutoReconnectEnabled: Bool = true
    public var isClipboardAutoSyncEnabled: Bool = true

    // Camera & advanced flags
    public var videoSource: ScrcpyVideoSource = .display
    public var cameraFacing: ScrcpyCameraFacing = .back
    public var cameraId: String?
    public var cameraSize: String?
    public var cameraAspectRatio: CameraAspectRatioOption = .auto
    public var cameraFps: Int?
    public var cameraHighSpeed: Bool = false
    public var cameraInitialTorchOn: Bool = false
    public var cameraInitialZoom: Double = 1.0
    public var cameraCaptureOrientation: CameraCaptureOrientationOption = .natural
    public var showTouches: Bool = false
    public var customServerArgs: String = ""

    /// Latest effective iOS viewport size (used for Scheme A/B aligned resolution & flex_display resize).
    public var currentViewportSize: CGSize = CGSize(width: 393, height: 852)

    /// Active decoder instance (recreated on `start()` so codec & renderBackend changes always apply cleanly).
    public private(set) var decoder: VideoToolboxDecoder
    public let audioPlayer: PcmAudioPlayer
    public let recorder = StreamRecorder()

    /// Hook registered by `TouchOverlayView` to guarantee all pointers are released on disconnect/background/rotation/aspect switch.
    public var onReleaseAllTouches: (() -> Void)?

    public var effectiveTargetFps: Int {
        let hwMax = DisplayCapabilities.shared.hardwareMaxRefreshHz
        // When interpolation is active on 60FPS source, request full screen Hz (up to 120Hz) from CADisplayLink!
        let requestedPresentation = (interpolationMode != .off && maxFps < 120) ? min(120, maxFps * 2) : maxFps
        if requestedPresentation > 120 {
            return hwMax
        }
        return min(max(30, requestedPresentation), max(60, hwMax))
    }

    public var activeInterpolationBackendLabel: String {
        decoder.interpolationEngine.activeBackend.rawValue
    }

    private var adbConnection: AdbConnection?
    private var serverProcessStream: AdbStream?
    private var videoStream: AdbStream?
    private var audioStream: AdbStream?
    private var controlStream: AdbStream?

    private var sessionTask: Task<Void, Never>?
    private var serverLogTask: Task<Void, Never>?
    private var videoTask: Task<Void, Never>?
    private var audioTask: Task<Void, Never>?
    private var controlTask: Task<Void, Never>?
    private var rttProbeTask: Task<Void, Never>?
    private var screenOffWatchdogTask: Task<Void, Never>?
    private var statsTimer: Timer?

    private var isStoppingManually: Bool = false
    private var didReceiveAnyVideoFrame: Bool = false
    private var clipboardSequence: UInt64 = 0
    private var lastRemoteClipboardText: String = ""
    private var shortfallConsecutiveSeconds: Int = 0
    private var severeCongestionConsecutiveSeconds: Int = 0
    private final class LifecycleObserverBag: @unchecked Sendable {
        var tokens: [NSObjectProtocol] = []
        deinit {
            for token in tokens {
                NotificationCenter.default.removeObserver(token)
            }
        }
    }
    private let lifecycleObserverBag = LifecycleObserverBag()

    public init(
        host: String = "",
        port: UInt16 = 0,
        videoCodec: ScrcpyVideoCodec = .h264,
        renderBackend: ScrcpyRenderBackend = .videoToolboxMetal,
        maxSize: Int = 1920,
        bitRate: Int = 8_000_000,
        maxFps: Int = 60,
        audioEnabled: Bool = true,
        audioBufferMs: Double = 40.0,
        videoSource: ScrcpyVideoSource = .display,
        cameraFacing: ScrcpyCameraFacing = .back,
        serverVersion: String = "4.1",
        serverJarData: Data? = nil
    ) {
        self.host = host
        self.port = port
        self.videoCodec = videoCodec
        self.renderBackend = renderBackend
        self.maxSize = maxSize
        self.bitRate = bitRate
        self.maxFps = maxFps
        self.audioEnabled = audioEnabled
        self.audioBufferMs = audioBufferMs
        self.videoSource = videoSource
        self.cameraFacing = cameraFacing
        self.serverVersion = serverVersion
        self.serverJarData = serverJarData
        self.audioPlayer = PcmAudioPlayer(targetBufferMs: audioBufferMs)
        self.decoder = VideoToolboxDecoder(
            codec: videoCodec,
            renderBackend: renderBackend,
            enableH264SpsReorderPatch: true,
            interpolationMode: .off
        )
        setupDecoderCallbacks()
        registerAppLifecycleObservers()
    }

    private func rebuildDecoder() {
        decoder.reset()
        let effectiveCodec: ScrcpyVideoCodec
        if videoCodec == .h265 && !VideoToolboxDecoder.isHardwareHEVCDecodeSupported {
            effectiveCodec = .h264
            emergencyProtectionBanner = "本机不支持 HEVC 硬解，已自动安全回退 H.264。"
        } else {
            effectiveCodec = videoCodec
        }
        decoder = VideoToolboxDecoder(
            codec: effectiveCodec,
            renderBackend: renderBackend,
            enableH264SpsReorderPatch: enableH264SpsReorderPatch,
            interpolationMode: (activeDualPreset == .esportsUltraLowLatency) ? .off : interpolationMode
        )
        setupDecoderCallbacks()
    }

    private func setupDecoderCallbacks() {
        decoder.onDimensionsChanged = { [weak self] width, height in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onReleaseAllTouches?()
                self.videoDimensions = CGSize(width: width, height: height)
            }
        }
        decoder.onRequestVideoReset = { [weak self] reason in
            Task { @MainActor [weak self] in
                self?.requestVideoReset(reason: reason)
            }
        }
        decoder.addSampleBufferListener { [weak self] buffer in
            guard let self else { return }
            self.recorder.appendVideoSample(buffer)
        }
        decoder.onRealFrameForAnalysis = { [weak self] frame in
            self?.cameraAnalyzer.ingestRealFrame(frame)
        }
        cameraAnalyzer.onHistogramUpdated = { [weak self] hist in
            Task { @MainActor [weak self] in
                self?.cameraHistogram = hist
            }
        }
    }

    private func registerAppLifecycleObservers() {
        #if canImport(UIKit) && !os(macOS)
        let bgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.onReleaseAllTouches?()
                self.decoder.suspendForBackground()
            }
        }

        let fgObs = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                DisplayCapabilities.shared.refreshDisplayCapability()
                if self.state == .mirroring {
                    self.decoder.resumeFromBackground()
                    if self.isClipboardAutoSyncEnabled {
                        self.pushLocalClipboardToAndroid(paste: false, silent: true)
                    }
                }
            }
        }
        lifecycleObserverBag.tokens.append(contentsOf: [bgObs, fgObs])
        #endif
    }

    // MARK: - Requirement ① Live Independent Screen / Power / Touch Isolation Controls

    public func toggleKeepDeviceAwake(_ enabled: Bool) {
        self.stayAwake = enabled
        Task { [weak self] in
            guard let self else { return }
            await self.deviceStateManager.setKeepDeviceAwake(enabled, connection: self.adbConnection)
            self.statusBanner = self.deviceStateManager.lastStateMessage
        }
    }

    public func togglePhysicalScreenOff(_ turnOff: Bool) {
        self.turnPhysicalScreenOff = turnOff
        if !turnOff {
            self.localTouchIsolation = false
        }
        Task { [weak self] in
            guard let self else { return }
            await self.deviceStateManager.setPhysicalScreenOff(
                turnOff,
                connection: self.adbConnection,
                sendControl: { [weak self] msg in self?.send(controlMessage: msg) }
            )
            self.statusBanner = self.deviceStateManager.lastStateMessage
        }
    }

    public func toggleLocalTouchIsolation(_ enabled: Bool) {
        self.localTouchIsolation = enabled
        Task { [weak self] in
            guard let self else { return }
            await self.deviceStateManager.setLocalTouchIsolation(
                enabled,
                connection: self.adbConnection,
                sendControl: { [weak self] msg in self?.send(controlMessage: msg) }
            )
            if !self.deviceStateManager.isLocalTouchIsolationActive {
                self.localTouchIsolation = false
            } else {
                self.turnPhysicalScreenOff = self.deviceStateManager.isPhysicalScreenOffActive
            }
            self.statusBanner = self.deviceStateManager.lastStateMessage
        }
    }

    public func emergencyRecoverAndroidScreen() {
        self.turnPhysicalScreenOff = false
        self.localTouchIsolation = false
        self.stayAwake = false
        Task { [weak self] in
            guard let self else { return }
            await self.deviceStateManager.emergencyRecoverScreenAndTouch(
                connection: self.adbConnection,
                sendControl: { [weak self] msg in self?.send(controlMessage: msg) }
            )
            self.statusBanner = self.deviceStateManager.lastStateMessage
        }
    }

    // MARK: - Requirement ⑤ & ⑧ Live Switching & Viewport Resize

    public func applyDualPreset(_ kind: DualPerformancePresetKind, params: PerformancePresetParameters, reconnectIfMirroring: Bool = true) {
        self.activeDualPreset = kind
        self.maxSize = params.resolution
        self.maxFps = params.fps
        self.bitRate = Int(params.bitrateMbps * 1_000_000)
        self.videoCodec = params.codec
        self.renderBackend = params.renderBackend
        self.interpolationMode = (kind == .esportsUltraLowLatency) ? .off : params.interpolationMode
        self.enableLowLatencyCodecOptions = params.enableLowLatencyCodecOptions
        self.enableH264SpsReorderPatch = params.enableH264SpsReorderPatch
        self.audioBufferMs = params.audioBufferMs
        self.audioPlayer.targetBufferMs = params.audioBufferMs
        self.decoder.setInterpolationMode(self.interpolationMode)

        if reconnectIfMirroring && state == .mirroring {
            reconnectWithUpdatedParameters(reason: "切换至「\(kind.displayName)」配置")
        }
    }

    public func notifyViewportChanged(size: CGSize) {
        guard size.width > 50, size.height > 50 else { return }
        self.currentViewportSize = size
        guard state == .mirroring, videoSource == .display else { return }

        if aspectManager.scheme == .independentVirtualDisplay {
            aspectManager.scheduleFlexDisplayResize(
                viewportSize: size,
                maxLongEdge: maxSize,
                onPrepareTransition: { [weak self] in
                    self?.prepareForGeometryTransition(reason: "独立虚拟屏动态调整画幅")
                },
                sendControl: { [weak self] msg in
                    self?.send(controlMessage: msg)
                }
            )
        }
    }

    public func switchAspectScheme(_ newScheme: DisplayAdaptationScheme, authorizedSchemeA: Bool = false) {
        prepareForGeometryTransition(reason: "切换投屏比例适配方案")
        aspectManager.scheme = newScheme
        if newScheme == .mainDisplayDynamicOverride {
            aspectManager.schemeAAuthorized = authorizedSchemeA
        }
        if state == .mirroring && videoSource == .display {
            reconnectWithUpdatedParameters(reason: "应用「\(newScheme.displayName)」")
        }
    }

    public func prepareForGeometryTransition(reason: String) {
        onReleaseAllTouches?()
        decoder.interpolationEngine.resetHistory()
        decoder.markAwaitingKeyFrame(requestReset: false, reason: reason)
    }

    /// Re-launches scrcpy-server cleanly when codec/FPS/resolution/aspect-scheme changes live.
    public func reconnectWithUpdatedParameters(reason: String) {
        onReleaseAllTouches?()
        statusBanner = "正在\(reason)..."
        sessionTask?.cancel()
        sessionTask = Task { [weak self] in
            guard let self else { return }
            await self.teardownStreamsOnly(restoreAndroidState: true)
            await self.connectAndRun(attempt: 1, includeCodecOptions: self.enableLowLatencyCodecOptions)
        }
    }

    /// Launches a user-initiated Requirement ⑨ benchmark case (applies case settings and starts recording real telemetry).
    public func runUserInitiatedBenchmark(_ config: BenchmarkCaseConfiguration, duration: BenchmarkDurationPreset) {
        let needsReconnect = (
            maxSize != config.resolution ||
            maxFps != config.targetFps ||
            videoCodec != config.codec ||
            renderBackend != config.renderBackend
        )
        maxSize = config.resolution
        maxFps = config.targetFps
        videoCodec = config.codec
        renderBackend = config.renderBackend
        interpolationMode = config.interpolationMode
        decoder.setInterpolationMode(config.interpolationMode)

        if needsReconnect && state == .mirroring {
            reconnectWithUpdatedParameters(reason: "切换诊断配置：\(config.label)")
            Task { [weak self] in
                try? await Task.sleep(nanoseconds: 2_200_000_000)
                guard let self, self.state == .mirroring else { return }
                self.benchmarkRunner.startCase(
                    config,
                    duration: duration,
                    activeInterpolationBackend: self.activeInterpolationBackendLabel
                )
            }
        } else if state == .mirroring {
            benchmarkRunner.startCase(
                config,
                duration: duration,
                activeInterpolationBackend: activeInterpolationBackendLabel
            )
        }
    }

    // MARK: - Isolated Camera Streaming Entrypoint, Lens Switching, Snapshot & Authorized Screen-Off Photography (v2.3.0)

    /// Starts a completely isolated Camera Streaming session using `CameraStreamProfile`.
    /// Never inherits screen-mirroring options (virtual display, 3-button nav, main-screen resize, stay_awake, interpolation).
    public func startCameraSession(with profile: CameraStreamProfile) {
        self.activeCameraProfile = profile
        self.videoSource = .camera
        self.host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = profile.port
        self.expectedDeviceGuid = profile.deviceGuid.isEmpty ? nil : profile.deviceGuid
        self.isUserConfirmedDevice = profile.isUserConfirmed

        self.cameraId = profile.cameraId
        self.cameraFacing = profile.cameraFacing
        self.cameraSize = profile.cameraSize
        self.cameraAspectRatio = profile.cameraAspectRatio
        self.maxSize = profile.fallbackMaxSize
        self.cameraFps = profile.cameraFps
        self.maxFps = profile.cameraFps
        self.cameraHighSpeed = profile.cameraHighSpeed
        self.cameraInitialTorchOn = profile.initialTorchOn
        self.cameraInitialZoom = profile.initialZoom
        self.cameraCaptureOrientation = profile.captureOrientation

        self.videoCodec = profile.codec
        self.bitRate = Int(profile.bitrateMbps * 1_000_000)
        self.audioEnabled = profile.micEnabled
        self.audioBufferMs = profile.audioBufferMs

        // Camera viewfinder ALWAYS uses VideoToolbox + Metal native passthrough (zero fake frames, live NV12 histogram & snapshot)
        self.renderBackend = .videoToolboxMetal
        self.interpolationMode = .off
        self.activeDualPreset = .esportsUltraLowLatency
        self.enableLowLatencyCodecOptions = true
        self.enableH264SpsReorderPatch = true
        self.isCameraPreviewMirrored = profile.mirrorHorizontal
        self.isTorchOn = profile.initialTorchOn
        self.isCameraHistogramEnabled = profile.showHistogram
        self.screenOffPhotographyState = .inactive

        // Strictly isolate screen-mirroring flags so they never affect camera mode
        self.stayAwake = false
        self.turnPhysicalScreenOff = false
        self.localTouchIsolation = false
        self.showTouches = false
        self.customServerArgs = ""
        self.start()
    }

    /// Switches camera lens live during an active camera session while reconciling lens-specific capabilities.
    public func switchCameraLens(to capability: AndroidCameraCapability) {
        guard videoSource == .camera else { return }
        var updated = activeCameraProfile ?? buildSyntheticCameraProfile()
        updated.cameraId = capability.id
        updated.cameraFacing = capability.facing

        // Ensure high-speed / size / FPS remain valid for the newly chosen lens
        if updated.cameraHighSpeed && !capability.supportsAnyHighSpeed {
            updated.cameraHighSpeed = false
            updated.cameraSize = nil
            updated.cameraFps = capability.standardFpsOptions.contains(60) ? 60 : (capability.standardFpsOptions.max() ?? 30)
        } else if let curSize = updated.cameraSize {
            let validSizes = capability.supportedSizes(highSpeed: updated.cameraHighSpeed)
            if !validSizes.isEmpty && !validSizes.contains(curSize) {
                updated.cameraSize = validSizes.first
            }
        }
        let validFps = capability.supportedFpsOptions(forSize: updated.cameraSize, highSpeed: updated.cameraHighSpeed)
        if !validFps.isEmpty && !validFps.contains(updated.cameraFps) {
            updated.cameraFps = validFps.contains(60) ? 60 : (validFps.max() ?? 30)
        }
        if capability.hasFlash == false {
            updated.initialTorchOn = false
            self.isTorchOn = false
        }

        self.activeCameraProfile = updated
        self.cameraId = updated.cameraId
        self.cameraFacing = updated.cameraFacing
        self.cameraSize = updated.cameraSize
        self.cameraFps = updated.cameraFps
        self.maxFps = updated.cameraFps
        self.cameraHighSpeed = updated.cameraHighSpeed
        self.cameraInitialTorchOn = updated.initialTorchOn

        if state == .mirroring {
            reconnectWithUpdatedParameters(reason: "切换至\(capability.displayTitle)")
        }
    }

    /// Captures a preview JPEG snapshot from the latest decoded NV12 camera frame.
    public func captureCameraPreviewSnapshot(saveToPhotos: Bool) async throws -> CameraSnapshotResult {
        try await cameraAnalyzer.captureSnapshot(
            mirrorHorizontal: isCameraPreviewMirrored,
            saveToPhotos: saveToPhotos
        )
    }

    /// Explicitly authorized Screen-Off Photography Mode (v2.3.0):
    /// - Strictly requires explicit local authorization before powering off Android physical display 0.
    /// - Preserves Android system camera/mic privacy indicators and physical power-button local exit.
    /// - Monitors live camera frame delivery after display power-off; automatically restores display and degrades
    ///   gracefully if Android ROM pauses camera capture while screen is off.
    public func setCameraScreenOffPhotography(_ enabled: Bool, explicitlyAuthorized: Bool) {
        screenOffWatchdogTask?.cancel()
        screenOffWatchdogTask = nil

        guard videoSource == .camera else { return }

        if !enabled {
            Task { [weak self] in
                await self?.restoreCameraScreenOffDisplay(reason: "已手动恢复实体屏幕亮屏取景")
            }
            return
        }

        guard explicitlyAuthorized else {
            screenOffPhotographyState = .degradedUnsupported(reason: "未完成本机明确授权，禁止启用息屏摄影模式。")
            statusBanner = screenOffPhotographyState.statusText
            return
        }

        guard state == .mirroring, let conn = adbConnection else {
            screenOffPhotographyState = .degradedUnsupported(reason: "需在相机串流建立连接后再启用息屏摄影。")
            return
        }

        screenOffPhotographyState = .enabling
        Task { [weak self] in
            guard let self else { return }
            let sdk = self.deviceStateManager.androidSdkInt
            guard sdk >= 35 else {
                self.screenOffPhotographyState = .degradedUnsupported(
                    reason: "当前安卓版本（API \(sdk)）不支持独立关闭显示 0 电源（cmd display power-off 0 需 Android 15+），已保持亮屏取景。"
                )
                self.statusBanner = self.screenOffPhotographyState.statusText
                return
            }

            let helpOut = (try? await conn.executeShell("cmd display help 2>&1", timeoutSeconds: 3.0)) ?? ""
            guard helpOut.contains("power-off") else {
                self.screenOffPhotographyState = .degradedUnsupported(
                    reason: "当前设备未开放 cmd display power-off 能力，已自动降级为正常亮屏取景。"
                )
                self.statusBanner = self.screenOffPhotographyState.statusText
                return
            }

            // Record pending display-on recovery BEFORE turning off display 0 (survives abrupt Wi-Fi loss)
            let devKey = self.deviceStateManager.deviceSerialKey
            if !devKey.isEmpty {
                var rec = PendingDeviceRestoreStore.shared.record(for: devKey) ?? PendingDeviceRestoreRecord(deviceKey: devKey)
                rec.pendingRestorePhysicalScreenOn = true
                rec.savedAt = Date()
                PendingDeviceRestoreStore.shared.upsert(rec)
            }

            let continuityTelemetry = self.decoder.telemetry
            let framesBeforeOff = continuityTelemetry.totalReceivedFrames
            _ = try? await conn.executeShell("cmd display power-off 0", timeoutSeconds: 3.0)
            try? await Task.sleep(nanoseconds: 300_000_000)
            await self.deviceStateManager.refreshRealScreenState(connection: conn)

            self.screenOffPhotographyState = .active(
                note: "息屏摄影中（已授权）：保留安卓系统相机/麦克风隐私提示，按安卓电源键或点「恢复亮屏」可随时退出"
            )
            self.statusBanner = self.screenOffPhotographyState.statusText

            // Frame-continuity watchdog: verify Android ROM actually continues delivering camera frames while screen is off!
            self.screenOffWatchdogTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self, !Task.isCancelled, self.state == .mirroring,
                      self.videoSource == .camera, self.decoder.telemetry === continuityTelemetry,
                      self.screenOffPhotographyState.isActive else {
                    return
                }
                let framesAfterOff = continuityTelemetry.totalReceivedFrames
                if framesAfterOff <= framesBeforeOff {
                    await self.restoreCameraScreenOffDisplay(
                        reason: "检测到安卓系统在息屏后暂停了相机采集，已自动恢复亮屏并降级为常规取景。"
                    )
                    self.screenOffPhotographyState = .degradedUnsupported(
                        reason: "该安卓 ROM/策略禁止息屏持续采集相机画面，已自动恢复实体屏幕并降级。"
                    )
                }
            }
        }
    }

    private func restoreCameraScreenOffDisplay(reason: String?) async {
        screenOffWatchdogTask?.cancel()
        screenOffWatchdogTask = nil

        let wasActiveOrEnabling: Bool
        switch screenOffPhotographyState {
        case .active, .enabling:
            wasActiveOrEnabling = true
        default:
            wasActiveOrEnabling = false
        }

        if wasActiveOrEnabling {
            screenOffPhotographyState = .restoring
            if let conn = adbConnection, deviceStateManager.androidSdkInt >= 35 {
                _ = try? await conn.executeShell("cmd display power-on 0", timeoutSeconds: 2.5)
                await deviceStateManager.refreshRealScreenState(connection: conn)
                let devKey = deviceStateManager.deviceSerialKey
                if !devKey.isEmpty, var rec = PendingDeviceRestoreStore.shared.record(for: devKey) {
                    rec.pendingRestorePhysicalScreenOn = false
                    PendingDeviceRestoreStore.shared.upsert(rec)
                }
            }
            screenOffPhotographyState = .inactive
            if let reason {
                statusBanner = reason
            }
        }
    }

    private func buildSyntheticCameraProfile() -> CameraStreamProfile {
        CameraStreamProfile(
            host: host,
            port: port,
            deviceGuid: expectedDeviceGuid ?? "",
            isUserConfirmed: isUserConfirmedDevice,
            cameraId: cameraId,
            cameraFacing: cameraFacing,
            cameraSize: cameraSize,
            cameraAspectRatio: cameraAspectRatio,
            fallbackMaxSize: maxSize,
            cameraFps: cameraFps ?? maxFps,
            cameraHighSpeed: cameraHighSpeed,
            codec: videoCodec,
            bitrateMbps: Double(bitRate) / 1_000_000.0,
            micEnabled: audioEnabled,
            audioBufferMs: audioBufferMs,
            mirrorHorizontal: isCameraPreviewMirrored,
            initialTorchOn: cameraInitialTorchOn,
            initialZoom: cameraInitialZoom,
            captureOrientation: cameraCaptureOrientation
        )
    }

    // MARK: - Official scrcpy v4.1 / v5.2 Server Command Line Builder

    /// Builds official scrcpy v4.1 / v5.2 server command line arguments.
    /// - When `videoSource == .camera`: delegates strictly to `CameraServerCommandBuilder` enforcing all scrcpy 4.1
    ///   camera mutual-exclusion rules and excluding screen-mirroring-only flags!
    /// - When `videoSource == .display`: preserves all Screen Mirroring features (①–⑨).
    public func buildServerCommandLine(
        scidHex: String,
        resolvedVersion: String? = nil,
        includeLowLatencyCodecOptions: Bool? = nil,
        includeVirtualDisplayArgs: Bool? = nil
    ) -> String {
        let ver = resolvedVersion ?? serverVersion
        let useCodecOpts = includeLowLatencyCodecOptions ?? enableLowLatencyCodecOptions

        if videoSource == .camera {
            let profile = activeCameraProfile ?? buildSyntheticCameraProfile()
            return CameraServerCommandBuilder.buildCommandLine(
                profile: profile,
                scidHex: scidHex,
                serverVersion: ver,
                includeLowLatencyCodecOptions: useCodecOpts
            )
        }

        let codecParam = videoCodec.serverArgumentValue
        var args = [
            "CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server \(ver)",
            "scid=\(scidHex)",
            "log_level=info",
            "tunnel_forward=true",
            "send_device_meta=true",
            "send_frame_meta=true",
            "send_dummy_byte=true",
            "video_codec=\(codecParam)",
            "video_bit_rate=\(bitRate)",
            "control=true",
            "cleanup=true"
        ]

        if ver.hasPrefix("5.") {
            args.append("send_stream_meta=true")
        }

        if maxFps > 0 {
            args.append("max_fps=\(maxFps)")
        }

        let useVirtualDisplay = (includeVirtualDisplayArgs ?? (aspectManager.scheme == .independentVirtualDisplay))
        if useVirtualDisplay {
            // Scheme B: Independent virtual display (never alters main Android display; resized dynamically via TYPE_RESIZE_DISPLAY)
            args.append(contentsOf: aspectManager.buildVirtualDisplayServerArgs(
                viewportSize: currentViewportSize,
                maxLongEdge: maxSize
            ))
        } else if maxSize > 0 {
            args.append("max_size=\(maxSize)")
        }

        if useCodecOpts {
            var opts = ["low-latency=1"]
            if maxFps > 0 {
                opts.append("operating-rate=\(maxFps)")
                opts.append("frame-rate=\(maxFps)")
            }
            args.append("video_codec_options=\(opts.joined(separator: ","))")
        }

        args.append("video_source=display")
        if audioEnabled {
            args.append("audio=true")
            args.append("audio_codec=raw")
        } else {
            args.append("audio=false")
        }

        // Only pass stay_awake=true when explicitly requested; live OFF toggling & wireless timeout restore are enforced by AndroidDeviceStateManager!
        if stayAwake {
            args.append("stay_awake=true")
        } else {
            args.append("stay_awake=false")
        }
        if showTouches { args.append("show_touches=true") }

        let trimmedCustom = customServerArgs.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedCustom.isEmpty {
            args.append(trimmedCustom)
        }

        return args.joined(separator: " ")
    }

    // MARK: - Connect & Run

    public func start() {
        guard state == .disconnected || isErrorState else { return }

        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else {
            state = .error("请先从局域网发现选择设备或输入安卓设备的局域网 IP 地址。")
            return
        }
        guard port > 0 else {
            state = .error("请先输入无线调试连接端口（可在安卓“无线调试”页面查看，或通过局域网自动发现获取）。")
            return
        }

        isStoppingManually = false
        shortfallConsecutiveSeconds = 0
        severeCongestionConsecutiveSeconds = 0
        statusBanner = nil
        emergencyProtectionBanner = nil
        lastServerOutput = ""
        telemetryLogger.startNewSession()
        DisplayCapabilities.shared.refreshDisplayCapability()
        capabilityWarning = DisplayCapabilities.shared.degradationWarning(forRequestedFps: maxFps)

        sessionTask?.cancel()
        sessionTask = Task {
            await connectAndRun(attempt: 1, includeCodecOptions: enableLowLatencyCodecOptions)
        }
    }

    private func connectAndRun(attempt: Int, includeCodecOptions: Bool) async {
        do {
            rebuildDecoder()
            audioPlayer.targetBufferMs = audioBufferMs
            audioPlayer.isMuted = isAudioMuted
            didReceiveAnyVideoFrame = false

            state = .connecting(step: "正在连接局域网 ADB (\(host):\(port))...")
            isAdbAuthenticated = false
            isServerStarted = false
            isFirstFrameRendered = false
            verifiedPeerCertFingerprint = nil

            let conn = AdbConnection(
                host: host,
                port: port,
                expectedDeviceGuid: expectedDeviceGuid,
                isUserConfirmedDevice: isUserConfirmedDevice
            )
            conn.onHandshakeStep = { [weak self] step in
                Task { @MainActor [weak self] in
                    self?.state = .connecting(step: step)
                }
            }
            conn.onDisconnected = { [weak self] reason in
                Task { @MainActor [weak self] in
                    self?.handleUnexpectedDisconnect(reason: reason)
                }
            }
            self.adbConnection = conn
            try await conn.connect()
            self.isAdbAuthenticated = true
            self.verifiedPeerCertFingerprint = conn.verifiedPeerCertSha256Hex

            // Step 1 (Requirement ① & ⑧): Recover any pending restores from prior abrupt disconnect & probe capabilities
            let fallbackKey = expectedDeviceGuid ?? host
            await deviceStateManager.initializeForConnectedDevice(
                connection: conn,
                fallbackDeviceKey: fallbackKey,
                sendControl: { [weak self] msg in self?.send(controlMessage: msg) }
            )
            if let recoveryMsg = deviceStateManager.lastStateMessage {
                statusBanner = recoveryMsg
            }

            // Apply Requirement ① Keep-Awake policy & Requirement ⑧ Scheme A ONLY for Screen Mirroring (NEVER in Camera mode!)
            if videoSource == .display {
                await deviceStateManager.setKeepDeviceAwake(stayAwake, connection: conn)

                if aspectManager.scheme == .mainDisplayDynamicOverride {
                    let appliedA = await aspectManager.applySchemeAMainDisplayOverride(
                        connection: conn,
                        deviceKey: deviceStateManager.deviceSerialKey,
                        viewportSize: currentViewportSize,
                        maxLongEdge: maxSize
                    )
                    if appliedA {
                        statusBanner = aspectManager.lastAspectStatus
                    }
                }
            }

            guard let asset = resolveVerifiedServerAsset() else {
                throw AdbError.connectionFailed("未找到经 SHA-256 核验的兼容版 scrcpy-server.jar（仅支持 v4.0+/v5.2 协议，禁止加载旧版 v3.1）。")
            }
            self.activeServerVersion = asset.version
            self.activeServerSha256 = asset.sha256

            state = .connecting(step: "正在推送 scrcpy-server v\(asset.version)...")
            let sync = AdbSyncService(connection: conn)
            try await sync.pushFile(data: asset.data, remotePath: "/data/local/tmp/scrcpy-server.jar")

            let scid = UInt32.random(in: 0x10000000...0x7FFFFFFF)
            let scidHex = String(format: "%08x", scid)

            state = .connecting(step: "正在启动安卓端编码服务 (\(videoSource.displayName), 目标 \(maxFps) FPS)...")
            let cmd = buildServerCommandLine(
                scidHex: scidHex,
                resolvedVersion: asset.version,
                includeLowLatencyCodecOptions: includeCodecOptions
            )
            let procStream = try await conn.openStream(destination: "shell:\(cmd)")
            self.serverProcessStream = procStream
            startServerLogMonitoring(stream: procStream)

            state = .connecting(step: "正在建立独立视频通道...")
            var vStream: AdbStream?
            var lastErr: Error?
            for retry in 1...12 {
                try await Task.sleep(nanoseconds: 250_000_000)
                do {
                    vStream = try await conn.openStream(destination: "localabstract:scrcpy_\(scidHex)")
                    break
                } catch {
                    lastErr = error
                    if retry == 12 {
                        if videoSource == .display && aspectManager.scheme == .independentVirtualDisplay {
                            // Safe fallback if ROM refuses virtual display creation
                            await teardownStreamsOnly(restoreAndroidState: false)
                            aspectManager.scheme = .standardProportional
                            statusBanner = "当前安卓系统未允许创建独立虚拟屏，已自动回退「默认等比」继续连接。"
                            await connectAndRun(attempt: attempt, includeCodecOptions: includeCodecOptions)
                            return
                        }
                        if includeCodecOptions {
                            await teardownStreamsOnly(restoreAndroidState: false)
                            statusBanner = "安卓编码器不接受部分低延迟扩展参数，已自动回退标准编码配置重连。"
                            await connectAndRun(attempt: attempt, includeCodecOptions: false)
                            return
                        }
                        throw error
                    }
                }
            }
            guard let videoStream = vStream else {
                throw lastErr ?? AdbError.connectionFailed("无法连接安卓视频流通道。")
            }
            self.videoStream = videoStream

            var aStream: AdbStream?
            if audioEnabled {
                state = .connecting(step: "正在建立低延迟音频通道...")
                do {
                    aStream = try await conn.openStream(destination: "localabstract:scrcpy_\(scidHex)")
                    self.audioStream = aStream
                } catch {
                    statusBanner = "音频通道未能建立，已隔离并以纯视频模式继续运行。"
                }
            }

            state = .connecting(step: "正在建立触控与控制通道...")
            let cStream = try await conn.openStream(destination: "localabstract:scrcpy_\(scidHex)")
            self.controlStream = cStream
            self.isServerStarted = true

            setIdleTimerDisabled(true)
            state = .mirroring
            startStatsTimer()
            startRttProbeLoop(connection: conn)
            deviceStateManager.startStatePolling(connection: conn)
            if videoSource == .display {
                privacyManager.startMonitoring(connection: conn)
            }

            startVideoProcessing(stream: videoStream)
            if let aStream {
                startAudioProcessing(stream: aStream)
            }
            startControlProcessing(stream: cStream)

            if videoSource == .display {
                // Apply initial Requirement ① switches if enabled before connecting
                if localTouchIsolation {
                    await deviceStateManager.setLocalTouchIsolation(
                        true,
                        connection: conn,
                        sendControl: { [weak self] msg in self?.send(controlMessage: msg) }
                    )
                } else if turnPhysicalScreenOff {
                    await deviceStateManager.setPhysicalScreenOff(
                        true,
                        connection: conn,
                        sendControl: { [weak self] msg in self?.send(controlMessage: msg) }
                    )
                }
            } else if let camProfile = activeCameraProfile,
                      camProfile.screenOffPhotographyEnabled && camProfile.screenOffPhotographyAuthorized {
                // Explicitly authorized Screen-Off Photography: wait briefly for initial frames before powering off display 0
                Task { [weak self] in
                    try? await Task.sleep(nanoseconds: 1_200_000_000)
                    guard let self, self.state == .mirroring, self.videoSource == .camera else { return }
                    self.setCameraScreenOffPhotography(true, explicitlyAuthorized: true)
                }
            }

        } catch {
            if isStoppingManually {
                await cleanupAfterStop()
                return
            }
            telemetryLogger.recordConnectionError(error.localizedDescription)
            let detail = lastServerOutput.isEmpty
                ? error.localizedDescription
                : "\(error.localizedDescription)\n服务端输出：\(lastServerOutput.prefix(600))"
            state = .error(detail)
            await teardownStreamsOnly(restoreAndroidState: true)
            setIdleTimerDisabled(false)
        }
    }

    private func handleUnexpectedDisconnect(reason: String?) {
        guard !isStoppingManually else { return }
        onReleaseAllTouches?()
        let desc = reason ?? "连接中断"
        telemetryLogger.recordConnectionError(desc)

        // Camera disconnect safety: stop active recording immediately on unexpected disconnect!
        if videoSource == .camera && recorder.isRecording {
            Task { _ = try? await self.recorder.stopRecording() }
        }
        screenOffWatchdogTask?.cancel()
        screenOffWatchdogTask = nil

        guard isAutoReconnectEnabled, state == .mirroring else {
            if state == .mirroring {
                state = .error("远控连接已断开：\(desc)")
            }
            Task { await teardownStreamsOnly(restoreAndroidState: false) }
            setIdleTimerDisabled(false)
            return
        }

        sessionTask?.cancel()
        sessionTask = Task { [weak self] in
            guard let self else { return }
            await self.teardownStreamsOnly(restoreAndroidState: false)
            let maxAttempts = 3
            for attempt in 1...maxAttempts {
                guard !self.isStoppingManually else { return }
                self.state = .reconnecting(attempt: attempt, maxAttempts: maxAttempts, reason: desc)
                let delayNs = UInt64(attempt) * 1_200_000_000
                try? await Task.sleep(nanoseconds: delayNs)
                guard !self.isStoppingManually else { return }
                await self.connectAndRun(attempt: attempt, includeCodecOptions: self.enableLowLatencyCodecOptions)
                if self.state == .mirroring {
                    return
                }
            }
            if !self.isStoppingManually && self.state != .mirroring {
                self.state = .error("断线自动重连（\(maxAttempts) 次）均未成功：\(desc)")
                self.setIdleTimerDisabled(false)
            }
        }
    }

    private var isErrorState: Bool {
        if case .error = state { return true }
        return false
    }

    private func startServerLogMonitoring(stream: AdbStream) {
        serverLogTask?.cancel()
        serverLogTask = Task.detached(priority: .utility) { [weak self] in
            var logText = ""
            for await chunk in stream.incomingData {
                if let str = String(data: chunk, encoding: .utf8) {
                    logText.append(str)
                    if logText.count > 4096 {
                        logText = String(logText.suffix(4096))
                    }
                    let snapshot = logText.trimmingCharacters(in: .whitespacesAndNewlines)
                    Task { @MainActor [weak self] in
                        self?.lastServerOutput = snapshot
                    }
                }
            }
        }
    }

    private func startRttProbeLoop(connection: AdbConnection) {
        rttProbeTask?.cancel()
        rttProbeTask = Task.detached(priority: .utility) { [weak self, weak connection] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 2_500_000_000)
                guard let self, let connection, !Task.isCancelled else { break }
                if let rtt = await connection.measureShellRttMs(timeoutSeconds: 1.8) {
                    await MainActor.run {
                        self.decoder.telemetry.recordRttSampleMs(rtt)
                    }
                }
            }
        }
    }

    private func startVideoProcessing(stream: AdbStream) {
        let activeDecoder = self.decoder
        videoTask?.cancel()
        videoTask = Task.detached(priority: .userInitiated) { [weak self] in
            var acc = ByteAccumulator(initialCapacity: 512 * 1024)
            var dummyByteHandled = false
            var deviceNameHandled = false
            var codecHandled = false

            for await chunk in stream.incomingData {
                if Task.isCancelled { break }
                acc.append(chunk)

                if !dummyByteHandled {
                    guard acc.count >= 1 else { continue }
                    acc.consume(1)
                    dummyByteHandled = true
                }

                if !deviceNameHandled {
                    guard let nameData = acc.readData(length: 64) else { continue }
                    let name = String(data: nameData, encoding: .utf8)?
                        .trimmingCharacters(in: .controlCharacters) ?? "安卓设备"
                    Task { @MainActor [weak self] in
                        self?.deviceName = name
                    }
                    deviceNameHandled = true
                }

                if !codecHandled {
                    guard acc.count >= 4 else { continue }
                    acc.consume(4)
                    codecHandled = true
                }

                while acc.count >= 12 {
                    guard let firstByte = acc.peekByte(at: 0) else { break }
                    let isSession = (firstByte & 0x80) != 0

                    if isSession {
                        guard let metaData = acc.peekData(length: 12) else { break }
                        if let sessionMeta = ScrcpySessionMeta(data: metaData) {
                            acc.consume(12)
                            let w = sessionMeta.width
                            let h = sessionMeta.height
                            activeDecoder.markAwaitingKeyFrame(requestReset: false, reason: "收到新会话分辨率")
                            Task { @MainActor [weak self] in
                                self?.onReleaseAllTouches?()
                                self?.videoDimensions = CGSize(width: w, height: h)
                            }
                        } else {
                            acc.consume(1)
                        }
                    } else {
                        guard let headerData = acc.peekData(length: 12) else { break }
                        guard let header = ScrcpyMediaPacketHeader(data: headerData) else {
                            acc.consume(1)
                            continue
                        }

                        let totalLen = 12 + header.packetSize
                        guard acc.count >= totalLen else { break }

                        acc.consume(12)
                        guard let payload = acc.readData(length: header.packetSize) else { break }

                        activeDecoder.decodePacket(
                            data: payload,
                            pts: header.pts,
                            isConfig: header.isConfig,
                            isKeyFrame: header.isKeyFrame
                        )

                        if !header.isConfig {
                            Task { @MainActor [weak self] in
                                self?.didReceiveAnyVideoFrame = true
                            }
                        }
                    }
                }
            }
        }
    }

    private func startAudioProcessing(stream: AdbStream) {
        let player = self.audioPlayer
        let rec = self.recorder
        let telemetry = self.decoder.telemetry
        let activeDecoder = self.decoder
        player.start()
        audioTask?.cancel()
        audioTask = Task.detached(priority: .utility) { [weak self] in
            var acc = ByteAccumulator(initialCapacity: 64 * 1024)
            var codecHandled = false

            for await chunk in stream.incomingData {
                if Task.isCancelled { break }
                acc.append(chunk)

                if !codecHandled {
                    guard let codecData = acc.readData(length: 4) else { continue }
                    let codecId = codecData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian }
                    if codecId == 0 || codecId == 1 {
                        player.markUnsupportedByDevice()
                        Task { @MainActor [weak self] in
                            self?.statusBanner = "安卓端未启用音频捕获（可能受权限或系统限制），视频继续正常运行。"
                        }
                        return
                    }
                    codecHandled = true
                }

                while acc.count >= 12 {
                    guard let headerData = acc.peekData(length: 12),
                          let header = ScrcpyMediaPacketHeader(data: headerData) else {
                        acc.consume(1)
                        continue
                    }

                    let totalLen = 12 + header.packetSize
                    guard acc.count >= totalLen else { break }

                    acc.consume(12)
                    guard let audioData = acc.readData(length: header.packetSize) else { break }

                    if !header.isConfig {
                        player.enqueue(data: audioData)
                        let audioSnap = player.snapshotTelemetry()
                        telemetry.recordAudioSyncSample(audioPtsUs: header.pts, bufferedMs: audioSnap.bufferedMs)
                        if !activeDecoder.isRecordingPausedForPrivacy {
                            let ptsTime = CMTime(value: Int64(header.pts), timescale: 1_000_000)
                            rec.appendAudioData(audioData, pts: ptsTime)
                        }
                    }
                }
            }
        }
    }

    private func startControlProcessing(stream: AdbStream) {
        controlTask?.cancel()
        controlTask = Task.detached(priority: .userInitiated) { [weak self] in
            var acc = ByteAccumulator(initialCapacity: 16 * 1024)
            for await chunk in stream.incomingData {
                if Task.isCancelled { break }
                acc.append(chunk)

                while !acc.isEmpty {
                    guard let viewData = acc.peekData(length: acc.count) else { break }
                    if let result = ScrcpyDeviceMessage.deserialize(from: viewData) {
                        acc.consume(result.bytesConsumed)
                        await self?.handleDeviceMessage(result.message)
                    } else {
                        break
                    }
                }
            }
        }
    }

    private func handleDeviceMessage(_ msg: ScrcpyDeviceMessage) {
        switch msg {
        case .clipboard(let text):
            guard text != lastRemoteClipboardText else { return }
            lastRemoteClipboardText = text
            self.clipboardText = text
            guard isClipboardAutoSyncEnabled else { return }
            #if canImport(UIKit)
            UIPasteboard.general.string = text
            #elseif canImport(AppKit)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            #endif
        case .ackClipboard, .uhidOutput:
            break
        }
    }

    // MARK: - Control Messages (High-Priority Isolated Path)

    public func send(controlMessage: ScrcpyControlMessage) {
        guard let stream = controlStream, stream.isOpen else { return }
        let data = controlMessage.serialize()
        Task.detached(priority: .high) {
            try? await stream.write(data)
        }
    }

    public func requestVideoReset(reason: String) {
        guard state == .mirroring else { return }
        decoder.markAwaitingKeyFrame(requestReset: false, reason: reason)
        send(controlMessage: .resetVideo)
    }

    public func injectSmartText(_ text: String) {
        guard !text.isEmpty else { return }
        let isPureAscii = text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value <= 0x7E }
        if isPureAscii {
            send(controlMessage: .injectText(text))
        } else {
            clipboardSequence &+= 1
            lastRemoteClipboardText = text
            send(controlMessage: .setClipboard(sequence: clipboardSequence, text: text, paste: true))
        }
    }

    public func injectText(_ text: String) {
        injectSmartText(text)
    }

    @discardableResult
    public func pushLocalClipboardToAndroid(paste: Bool = false, silent: Bool = false) -> Bool {
        #if canImport(UIKit)
        guard let text = UIPasteboard.general.string, !text.isEmpty else { return false }
        #elseif canImport(AppKit)
        guard let text = NSPasteboard.general.string(forType: .string), !text.isEmpty else { return false }
        #else
        return false
        #endif
        if silent && text == lastRemoteClipboardText { return false }
        clipboardSequence &+= 1
        lastRemoteClipboardText = text
        send(controlMessage: .setClipboard(sequence: clipboardSequence, text: text, paste: paste))
        return true
    }

    public func pressKey(_ keycode: AndroidKeycode) {
        send(controlMessage: .injectKeycode(action: .down, keycode: keycode))
        send(controlMessage: .injectKeycode(action: .up, keycode: keycode))
    }

    public func pressBack() { pressKey(.back) }
    public func pressHome() { pressKey(.home) }
    public func pressAppSwitch() { pressKey(.appSwitch) }
    public func pressPower() { pressKey(.power) }
    public func pressVolumeUp() { pressKey(.volumeUp) }
    public func pressVolumeDown() { pressKey(.volumeDown) }
    public func rotate() { send(controlMessage: .rotateDevice) }
    public func toggleTorch() {
        isTorchOn.toggle()
        send(controlMessage: .cameraSetTorch(isTorchOn))
    }
    public func cameraZoomIn() { send(controlMessage: .cameraZoomIn) }
    public func cameraZoomOut() { send(controlMessage: .cameraZoomOut) }

    // MARK: - 1Hz Telemetry, Emergency Protection & Benchmark Ingestion

    private func startStatsTimer() {
        statsTimer?.invalidate()
        statsTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // Sync privacy pause flag into decoder/recorder (Screen Mirroring only)
                self.decoder.isRecordingPausedForPrivacy = (self.videoSource == .display)
                    ? self.privacyManager.isPreviewAndRecordingPausedForPrivacy
                    : false

                let snap = self.decoder.telemetry.flushWindow()
                self.telemetrySnapshot = snap
                self.currentFps = snap.presentedFps
                if snap.totalPresentedFrames > 0 && !self.isFirstFrameRendered {
                    self.isFirstFrameRendered = true
                }
                self.audioTelemetry = self.audioPlayer.snapshotTelemetry()

                // Append sanitized 1Hz record for Diagnostics & Benchmark Runner
                let dims = self.videoDimensions ?? .zero
                let thermalDesc = DisplayCapabilities.shared.thermalStateDescription
                let presetLabel = (self.videoSource == .camera)
                    ? "相机串流·\(self.activeCameraProfile?.preset.displayName ?? "自定义")"
                    : self.activeDualPreset.displayName
                let aspectLabel = (self.videoSource == .camera)
                    ? "相机画幅(\(self.cameraSize ?? self.cameraAspectRatio.displayName))"
                    : self.aspectManager.scheme.displayName
                self.telemetryLogger.append(
                    snapshot: snap,
                    videoWidth: Int(dims.width),
                    videoHeight: Int(dims.height),
                    codec: self.videoCodec.serverArgumentValue,
                    renderBackend: self.renderBackend.rawValue,
                    activePreset: presetLabel,
                    activeInterpolationBackend: self.activeInterpolationBackendLabel,
                    activeAspectScheme: aspectLabel,
                    thermalState: thermalDesc,
                    audioBufferedMs: self.audioEnabled ? self.audioTelemetry.bufferedMs : nil
                )
                if self.benchmarkRunner.isRunning, let latestRec = self.telemetryLogger.records(for: .last10s).last {
                    self.benchmarkRunner.ingestSecondSample(latestRec)
                }

                // Requirement ② & ⑤: Honest capability hint (static screens NEVER flagged as <120FPS anomaly!)
                var warning = DisplayCapabilities.shared.degradationWarning(forRequestedFps: self.maxFps)
                if warning == nil && !snap.isLikelyStaticScreen && snap.isNotTrue120(requestedFps: self.maxFps) {
                    self.shortfallConsecutiveSeconds += 1
                    if self.shortfallConsecutiveSeconds >= 3 {
                        warning = String(
                            format: "非真实 120：当前动态呈现 %.1f FPS（源收 %.1f / 补帧 %.1f / 屏 %.0fHz）",
                            snap.presentedFps,
                            snap.receivedFps,
                            snap.generatedFps,
                            snap.displayRefreshHz
                        )
                    }
                } else {
                    self.shortfallConsecutiveSeconds = 0
                }
                self.capabilityWarning = warning

                // Requirement ⑤ Emergency-Only Protection (NEVER degrades in nominal thermal or static idle!)
                self.evaluateEmergencyProtection(snapshot: snap)
            }
        }
    }

    private func evaluateEmergencyProtection(snapshot: StreamTelemetrySnapshot) {
        let caps = DisplayCapabilities.shared
        if caps.thermalState == .critical {
            if interpolationMode != .off {
                interpolationMode = .off
                emergencyProtectionBanner = "应急温控保护：机身严重过热（critical），已自动关闭补帧回退原生直通。"
            } else {
                emergencyProtectionBanner = "应急温控保护：机身严重过热，系统可能硬件限频，建议手动降档至 60 稳定。"
            }
            return
        }

        if let fallbackReason = decoder.interpolationEngine.lastFallbackReason,
           decoder.interpolationEngine.activeBackend == .passthroughFallback {
            emergencyProtectionBanner = fallbackReason
            return
        }

        // Severe sustained network congestion detection (RTT > 120ms + active drops)
        if let rtt = snapshot.rttMs, rtt > 120.0 && (snapshot.decoderDroppedFrames > 0 || snapshot.interFrameJitterMs > 45.0) {
            severeCongestionConsecutiveSeconds += 1
            if severeCongestionConsecutiveSeconds >= 4 {
                emergencyProtectionBanner = String(format: "网络严重拥堵提示（RTT %.0fms），建议降低码率或切换至 5GHz Wi-Fi 近距频段。", rtt)
            }
        } else {
            severeCongestionConsecutiveSeconds = 0
            if caps.thermalState == .nominal {
                emergencyProtectionBanner = nil
            }
        }
    }

    // MARK: - Teardown

    public func stop() {
        isStoppingManually = true
        onReleaseAllTouches?()
        benchmarkRunner.stopAndFinalizeIfNeeded()
        aspectManager.cancelPendingResize()
        sessionTask?.cancel()
        sessionTask = nil

        Task {
            await cleanupAfterStop()
        }
    }

    private func teardownStreamsOnly(restoreAndroidState: Bool) async {
        statsTimer?.invalidate()
        statsTimer = nil
        rttProbeTask?.cancel()
        rttProbeTask = nil
        screenOffWatchdogTask?.cancel()
        screenOffWatchdogTask = nil
        serverLogTask?.cancel()
        serverLogTask = nil
        videoTask?.cancel()
        videoTask = nil
        audioTask?.cancel()
        audioTask = nil
        controlTask?.cancel()
        controlTask = nil
        privacyManager.stopMonitoring()
        aspectManager.cancelPendingResize()
        audioPlayer.stop()

        if recorder.isRecording && videoSource == .camera {
            _ = try? await recorder.stopRecording()
        }

        if restoreAndroidState {
            await restoreCameraScreenOffDisplay(reason: nil)
            await deviceStateManager.restoreOnDisconnect(
                connection: adbConnection,
                sendControl: { [weak self] msg in self?.send(controlMessage: msg) }
            )
            if videoSource == .display {
                await aspectManager.restoreSchemeAMainDisplayIfNeeded(
                    connection: adbConnection,
                    deviceKey: deviceStateManager.deviceSerialKey
                )
            }
        } else {
            deviceStateManager.stopStatePolling()
        }

        await videoStream?.close()
        await audioStream?.close()
        await controlStream?.close()
        await serverProcessStream?.close()
        videoStream = nil
        audioStream = nil
        controlStream = nil
        serverProcessStream = nil
        adbConnection?.disconnect()
        adbConnection = nil
    }

    private func cleanupAfterStop() async {
        await teardownStreamsOnly(restoreAndroidState: true)
        decoder.reset()
        cameraAnalyzer.reset()
        cameraHistogram = CameraLuminanceHistogram()
        screenOffPhotographyState = .inactive
        telemetrySnapshot = StreamTelemetrySnapshot()
        audioTelemetry = AudioTelemetrySnapshot()
        currentFps = 0
        isAdbAuthenticated = false
        isServerStarted = false
        isFirstFrameRendered = false
        verifiedPeerCertFingerprint = nil
        capabilityWarning = nil
        emergencyProtectionBanner = nil
        setIdleTimerDisabled(false)
        state = .disconnected

        if recorder.isRecording {
            _ = try? await recorder.stopRecording()
        }
    }

    private func setIdleTimerDisabled(_ disabled: Bool) {
        #if canImport(UIKit) && !os(macOS)
        UIApplication.shared.isIdleTimerDisabled = disabled
        #endif
    }

    // MARK: - Stream Recording
    public func startRecording(customFileName: String? = nil) {
        recorder.startRecording(source: videoSource, includeAudio: audioEnabled, customFileName: customFileName)
    }

    @discardableResult
    public func stopRecording() async throws -> URL? {
        try await recorder.stopRecording()
    }

    // MARK: - Verified Server Asset Resolution

    public func resolveVerifiedServerAsset() -> ScrcpyServerAsset? {
        if let customData = serverJarData {
            return ScrcpyServerCatalog.identify(data: customData, explicitVersionOverride: serverVersion)
        }

        let candidates: [(name: String, ext: String?, hintVersion: String?)] = [
            ("scrcpy-server-v5.2", "jar", "5.2"),
            ("scrcpy-server-v5.2", nil, "5.2"),
            ("scrcpy-server", "jar", "4.1")
        ]

        var bundles: [Bundle] = [Bundle.main, Bundle(for: ScrcpyClient.self)]
        #if SWIFT_PACKAGE
        bundles.append(Bundle.module)
        #endif

        for bundle in bundles {
            for cand in candidates {
                if let url = bundle.url(forResource: cand.name, withExtension: cand.ext),
                   let data = try? Data(contentsOf: url),
                   let verified = ScrcpyServerCatalog.identify(data: data, explicitVersionOverride: cand.hintVersion) {
                    return verified
                }
            }
        }
        return nil
    }
}
