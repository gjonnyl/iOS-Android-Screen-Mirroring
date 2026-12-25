import Foundation

/// Connection Profile representing a remembered trusted-LAN Android device and its streaming preferences.
/// Fully backwards-compatible with v2.0 / v2.1 saved profiles while adding v2.2 independent switches.
public struct ConnectionProfile: Identifiable, Codable, Equatable, Hashable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: UInt16
    public var videoSource: ScrcpyVideoSource
    public var cameraFacing: ScrcpyCameraFacing
    public var performanceMode: ScrcpyPerformanceMode
    public var activeDualPreset: DualPerformancePresetKind
    public var resolution: Int
    public var bitrateMbps: Double
    public var fps: Int
    public var codec: ScrcpyVideoCodec
    public var renderBackend: ScrcpyRenderBackend
    public var interpolationMode: FrameInterpolationMode
    public var audioEnabled: Bool
    public var audioBufferMs: Double

    // Requirement ①: Three independent screen/power/touch-isolation switches
    public var stayAwake: Bool
    public var turnPhysicalScreenOff: Bool
    public var localTouchIsolation: Bool

    // Requirement ⑧: Dual-scheme aspect-ratio adaptation
    public var aspectScheme: DisplayAdaptationScheme
    public var framingMode: VideoFramingMode
    public var respectSafeAreaForDynamicIsland: Bool

    public var showTouches: Bool
    public var enableLowLatencyCodecOptions: Bool
    public var enableH264SpsReorderPatch: Bool
    public var enableExperimental144Capture: Bool
    public var autoDowngradeOnShortfall: Bool
    public var isUserConfirmed: Bool
    public var deviceGuid: String
    public var customServerArgs: String
    public var lastConnected: Date?

    public init(
        id: UUID = UUID(),
        name: String = "iQOO / 安卓设备",
        host: String = "",
        port: UInt16 = 0,
        videoSource: ScrcpyVideoSource = .display,
        cameraFacing: ScrcpyCameraFacing = .back,
        performanceMode: ScrcpyPerformanceMode = .stable60,
        activeDualPreset: DualPerformancePresetKind = .esportsUltraLowLatency,
        resolution: Int = 1920,
        bitrateMbps: Double = 8.0,
        fps: Int = 60,
        codec: ScrcpyVideoCodec = .h264,
        renderBackend: ScrcpyRenderBackend = .videoToolboxMetal,
        interpolationMode: FrameInterpolationMode = .off,
        audioEnabled: Bool = true,
        audioBufferMs: Double = 40.0,
        stayAwake: Bool = true,
        turnPhysicalScreenOff: Bool = false,
        localTouchIsolation: Bool = false,
        aspectScheme: DisplayAdaptationScheme = .standardProportional,
        framingMode: VideoFramingMode = .aspectFit,
        respectSafeAreaForDynamicIsland: Bool = true,
        showTouches: Bool = false,
        enableLowLatencyCodecOptions: Bool = true,
        enableH264SpsReorderPatch: Bool = true,
        enableExperimental144Capture: Bool = false,
        autoDowngradeOnShortfall: Bool = true,
        isUserConfirmed: Bool = false,
        deviceGuid: String = "",
        customServerArgs: String = "",
        lastConnected: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.videoSource = videoSource
        self.cameraFacing = cameraFacing
        self.performanceMode = performanceMode
        self.activeDualPreset = activeDualPreset
        self.resolution = resolution
        self.bitrateMbps = bitrateMbps
        self.fps = fps
        self.codec = codec
        self.renderBackend = renderBackend
        self.interpolationMode = interpolationMode
        self.audioEnabled = audioEnabled
        self.audioBufferMs = audioBufferMs
        self.stayAwake = stayAwake
        self.turnPhysicalScreenOff = turnPhysicalScreenOff
        self.localTouchIsolation = localTouchIsolation
        self.aspectScheme = aspectScheme
        self.framingMode = framingMode
        self.respectSafeAreaForDynamicIsland = respectSafeAreaForDynamicIsland
        self.showTouches = showTouches
        self.enableLowLatencyCodecOptions = enableLowLatencyCodecOptions
        self.enableH264SpsReorderPatch = enableH264SpsReorderPatch
        self.enableExperimental144Capture = enableExperimental144Capture
        self.autoDowngradeOnShortfall = autoDowngradeOnShortfall
        self.isUserConfirmed = isUserConfirmed
        self.deviceGuid = deviceGuid
        self.customServerArgs = customServerArgs
        self.lastConnected = lastConnected
    }

    public mutating func applyPerformanceMode(_ mode: ScrcpyPerformanceMode) {
        self.performanceMode = mode
        guard mode != .custom else { return }
        self.fps = mode.recommendedFps
        self.bitrateMbps = mode.recommendedBitrateMbps
        self.resolution = mode.recommendedResolution
    }

    public mutating func applyDualPreset(_ kind: DualPerformancePresetKind, params: PerformancePresetParameters) {
        self.activeDualPreset = kind
        self.resolution = params.resolution
        self.fps = params.fps
        self.bitrateMbps = params.bitrateMbps
        self.codec = (params.codec == .h265 && !VideoToolboxDecoder.isHardwareHEVCDecodeSupported) ? .h264 : params.codec
        self.renderBackend = params.renderBackend
        self.interpolationMode = (kind == .esportsUltraLowLatency) ? .off : params.interpolationMode
        self.enableLowLatencyCodecOptions = params.enableLowLatencyCodecOptions
        self.enableH264SpsReorderPatch = params.enableH264SpsReorderPatch
        self.audioBufferMs = params.audioBufferMs
        self.performanceMode = .custom
    }

    enum CodingKeys: String, CodingKey {
        case id, name, host, port, videoSource, cameraFacing, performanceMode, activeDualPreset
        case resolution, bitrateMbps, fps, codec, renderBackend, interpolationMode
        case audioEnabled, audioBufferMs, stayAwake, turnPhysicalScreenOff, localTouchIsolation
        case aspectScheme, framingMode, respectSafeAreaForDynamicIsland
        case showTouches, enableLowLatencyCodecOptions, enableH264SpsReorderPatch
        case enableExperimental144Capture, autoDowngradeOnShortfall
        case isUserConfirmed, deviceGuid, customServerArgs, lastConnected
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.name = try c.decodeIfPresent(String.self, forKey: .name) ?? "安卓设备"
        self.host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        self.port = try c.decodeIfPresent(UInt16.self, forKey: .port) ?? 0
        self.videoSource = try c.decodeIfPresent(ScrcpyVideoSource.self, forKey: .videoSource) ?? .display
        self.cameraFacing = try c.decodeIfPresent(ScrcpyCameraFacing.self, forKey: .cameraFacing) ?? .back
        self.performanceMode = try c.decodeIfPresent(ScrcpyPerformanceMode.self, forKey: .performanceMode) ?? .stable60
        self.activeDualPreset = try c.decodeIfPresent(DualPerformancePresetKind.self, forKey: .activeDualPreset) ?? .esportsUltraLowLatency
        self.resolution = try c.decodeIfPresent(Int.self, forKey: .resolution) ?? 1920
        self.bitrateMbps = try c.decodeIfPresent(Double.self, forKey: .bitrateMbps) ?? 8.0
        self.fps = try c.decodeIfPresent(Int.self, forKey: .fps) ?? 60
        self.codec = try c.decodeIfPresent(ScrcpyVideoCodec.self, forKey: .codec) ?? .h264
        self.renderBackend = try c.decodeIfPresent(ScrcpyRenderBackend.self, forKey: .renderBackend) ?? .videoToolboxMetal
        self.interpolationMode = try c.decodeIfPresent(FrameInterpolationMode.self, forKey: .interpolationMode) ?? .off
        self.audioEnabled = try c.decodeIfPresent(Bool.self, forKey: .audioEnabled) ?? true
        self.audioBufferMs = try c.decodeIfPresent(Double.self, forKey: .audioBufferMs) ?? 40.0
        self.stayAwake = try c.decodeIfPresent(Bool.self, forKey: .stayAwake) ?? true
        self.turnPhysicalScreenOff = try c.decodeIfPresent(Bool.self, forKey: .turnPhysicalScreenOff) ?? false
        self.localTouchIsolation = try c.decodeIfPresent(Bool.self, forKey: .localTouchIsolation) ?? false
        self.aspectScheme = try c.decodeIfPresent(DisplayAdaptationScheme.self, forKey: .aspectScheme) ?? .standardProportional
        self.framingMode = try c.decodeIfPresent(VideoFramingMode.self, forKey: .framingMode) ?? .aspectFit
        self.respectSafeAreaForDynamicIsland = try c.decodeIfPresent(Bool.self, forKey: .respectSafeAreaForDynamicIsland) ?? true
        self.showTouches = try c.decodeIfPresent(Bool.self, forKey: .showTouches) ?? false
        self.enableLowLatencyCodecOptions = try c.decodeIfPresent(Bool.self, forKey: .enableLowLatencyCodecOptions) ?? true
        self.enableH264SpsReorderPatch = try c.decodeIfPresent(Bool.self, forKey: .enableH264SpsReorderPatch) ?? true
        self.enableExperimental144Capture = try c.decodeIfPresent(Bool.self, forKey: .enableExperimental144Capture) ?? false
        self.autoDowngradeOnShortfall = try c.decodeIfPresent(Bool.self, forKey: .autoDowngradeOnShortfall) ?? true
        self.isUserConfirmed = try c.decodeIfPresent(Bool.self, forKey: .isUserConfirmed) ?? false
        self.deviceGuid = try c.decodeIfPresent(String.self, forKey: .deviceGuid) ?? ""
        self.customServerArgs = try c.decodeIfPresent(String.self, forKey: .customServerArgs) ?? ""
        self.lastConnected = try c.decodeIfPresent(Date.self, forKey: .lastConnected)
    }
}
