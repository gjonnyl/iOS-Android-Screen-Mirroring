import Foundation

/// Aspect ratio preference for `scrcpy-server 4.1` camera streaming (`camera_ar`).
/// Only passed when explicit `camera_size` is NOT set (scrcpy-server rejects specifying both).
public enum CameraAspectRatioOption: String, Codable, CaseIterable, Identifiable, Sendable {
    case auto = "auto"
    case sensor = "sensor"
    case ratio16x9 = "16:9"
    case ratio4x3 = "4:3"
    case ratio1x1 = "1:1"
    case ratio21x9 = "21:9"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: return "自动（默认）"
        case .sensor: return "传感器原生比例 (sensor)"
        case .ratio16x9: return "16:9 宽屏"
        case .ratio4x3: return "4:3 传统"
        case .ratio1x1: return "1:1 方形"
        case .ratio21x9: return "21:9 电影"
        }
    }

    public var serverArgValue: String? {
        switch self {
        case .auto: return nil
        case .sensor: return "sensor"
        case .ratio16x9: return "16:9"
        case .ratio4x3: return "4:3"
        case .ratio1x1: return "1:1"
        case .ratio21x9: return "21:9"
        }
    }
}

/// Capture orientation lock for camera streaming (`capture_orientation` in scrcpy-server 4.1).
public enum CameraCaptureOrientationOption: String, Codable, CaseIterable, Identifiable, Sendable {
    case natural = "natural"
    case rot0 = "0"
    case rot90 = "90"
    case rot180 = "180"
    case rot270 = "270"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .natural: return "自动跟随镜头方向"
        case .rot0: return "锁定 0°"
        case .rot90: return "锁定 90°"
        case .rot180: return "锁定 180°"
        case .rot270: return "锁定 270°"
        }
    }

    public var serverArgValue: String? {
        switch self {
        case .natural: return nil
        case .rot0: return "0"
        case .rot90: return "90"
        case .rot180: return "180"
        case .rot270: return "270"
        }
    }
}

/// Dedicated Camera Streaming presets (completely separate from Screen Mirroring presets!).
public enum CameraStreamPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case smooth1080p60 = "smooth1080p60"
    case highQuality4k30 = "highQuality4k30"
    case highSpeed120 = "highSpeed120"
    case custom = "custom"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .smooth1080p60: return "1080p 60"
        case .highQuality4k30: return "高画质 4K 30"
        case .highSpeed120: return "120 高速"
        case .custom: return "自定义"
        }
    }

    public var subtitle: String {
        switch self {
        case .smooth1080p60: return "1080p / 60FPS / H.264 / 16Mbps（稳态首选）"
        case .highQuality4k30: return "最高 4K / 30FPS / HEVC / 28Mbps（细节优先）"
        case .highSpeed120: return "仅限镜头支持的高速 120FPS 组合（camera_high_speed）"
        case .custom: return "按实机枚举能力自由组合分辨率、帧率与码率"
        }
    }
}

/// Single Camera2 constrained high-speed size + FPS group parsed from `list_camera_sizes=true`.
public struct CameraHighSpeedEntry: Codable, Equatable, Hashable, Sendable, Identifiable {
    public var id: String { "\(size)_\(fpsOptions.map(String.init).joined(separator: ","))" }
    public let size: String
    public let width: Int
    public let height: Int
    public let fpsOptions: [Int]

    public init(size: String, width: Int, height: Int, fpsOptions: [Int]) {
        self.size = size
        self.width = width
        self.height = height
        self.fpsOptions = fpsOptions
    }

    public var summaryLabel: String {
        let fpsText = fpsOptions.map { "\($0)" }.joined(separator: "/")
        return "\(size) (\(fpsText) FPS)"
    }
}

/// Dynamically enumerated Android camera hardware descriptor from `scrcpy-server 4.1` `list_camera_sizes=true`
/// plus best-effort read-only `dumpsys media.camera` flash capability probe.
public struct AndroidCameraCapability: Identifiable, Codable, Equatable, Hashable, Sendable {
    public let id: String
    public let facing: ScrcpyCameraFacing
    public let sensorWidth: Int
    public let sensorHeight: Int
    public let standardFpsOptions: [Int]
    public let zoomMin: Double?
    public let zoomMax: Double?
    public let standardSizes: [String]
    public let highSpeedEntries: [CameraHighSpeedEntry]
    /// `true`/`false` if reported by Android `dumpsys media.camera`; `nil` if ROM did not expose flash metadata.
    public var hasFlash: Bool?

    public init(
        id: String,
        facing: ScrcpyCameraFacing,
        sensorWidth: Int,
        sensorHeight: Int,
        standardFpsOptions: [Int],
        zoomMin: Double? = nil,
        zoomMax: Double? = nil,
        standardSizes: [String] = [],
        highSpeedEntries: [CameraHighSpeedEntry] = [],
        hasFlash: Bool? = nil
    ) {
        self.id = id
        self.facing = facing
        self.sensorWidth = sensorWidth
        self.sensorHeight = sensorHeight
        self.standardFpsOptions = standardFpsOptions
        self.zoomMin = zoomMin
        self.zoomMax = zoomMax
        self.standardSizes = standardSizes
        self.highSpeedEntries = highSpeedEntries
        self.hasFlash = hasFlash
    }

    public var sensorAspectRatioString: String {
        guard sensorWidth > 0, sensorHeight > 0 else { return "未知" }
        let g = Self.gcd(sensorWidth, sensorHeight)
        let rw = sensorWidth / max(1, g)
        let rh = sensorHeight / max(1, g)
        if rw <= 32 && rh <= 32 {
            return "\(rw):\(rh) (\(sensorWidth)×\(sensorHeight))"
        }
        let ratio = Double(sensorWidth) / Double(sensorHeight)
        return String(format: "%.2f:1 (%d×%d)", ratio, sensorWidth, sensorHeight)
    }

    public var zoomRangeDescription: String {
        guard let lo = zoomMin, let hi = zoomMax else { return "未上报" }
        return String(format: "%.1f×–%.1f×", lo, hi)
    }

    public var flashCapabilityDescription: String {
        switch hasFlash {
        case .some(true): return "支持补光灯"
        case .some(false): return "无补光灯"
        case .none: return "补光灯未上报"
        }
    }

    public var supportsAnyHighSpeed: Bool {
        !highSpeedEntries.isEmpty
    }

    public var supportsHighSpeed120: Bool {
        highSpeedEntries.contains { $0.fpsOptions.contains(where: { $0 >= 120 }) }
    }

    public var displayTitle: String {
        "镜头 \(id) · \(facing.displayName)"
    }

    public var conciseBadgeSummary: String {
        var parts: [String] = [sensorAspectRatioString]
        if !standardFpsOptions.isEmpty {
            parts.append("标准 \(standardFpsOptions.map(String.init).joined(separator: "/")) FPS")
        }
        if supportsAnyHighSpeed {
            let hsFps = Array(Set(highSpeedEntries.flatMap(\.fpsOptions))).sorted()
            parts.append("高速 \(hsFps.map(String.init).joined(separator: "/")) FPS")
        }
        if let lo = zoomMin, let hi = zoomMax {
            parts.append(String(format: "变焦 %.1f×-%.1f×", lo, hi))
        }
        parts.append(flashCapabilityDescription)
        return parts.joined(separator: " · ")
    }

    /// Returns available FPS options for the selected resolution and mode (standard vs high-speed).
    public func supportedFpsOptions(forSize size: String?, highSpeed: Bool) -> [Int] {
        if highSpeed {
            if let size, let entry = highSpeedEntries.first(where: { $0.size == size }) {
                return entry.fpsOptions.sorted()
            }
            return Array(Set(highSpeedEntries.flatMap(\.fpsOptions))).sorted()
        }
        return standardFpsOptions.isEmpty ? [30, 60] : standardFpsOptions.sorted()
    }

    /// Returns candidate sizes for the selected mode (standard sizes or high-speed constrained sizes).
    public func supportedSizes(highSpeed: Bool) -> [String] {
        if highSpeed {
            return highSpeedEntries.map(\.size)
        }
        return standardSizes
    }

    private static func gcd(_ a: Int, _ b: Int) -> Int {
        var x = abs(a)
        var y = abs(b)
        while y != 0 {
            let r = x % y
            x = y
            y = r
        }
        return x
    }
}

/// Cached camera enumeration result for an Android device.
public struct CameraDeviceDiscoveryCache: Codable, Equatable, Sendable {
    public let deviceKey: String
    public let probedAt: Date
    public let cameras: [AndroidCameraCapability]
    public let flashProbedFromDumpsys: Bool
    public let serverVersionUsed: String

    public init(
        deviceKey: String,
        probedAt: Date = Date(),
        cameras: [AndroidCameraCapability],
        flashProbedFromDumpsys: Bool,
        serverVersionUsed: String
    ) {
        self.deviceKey = deviceKey
        self.probedAt = probedAt
        self.cameras = cameras
        self.flashProbedFromDumpsys = flashProbedFromDumpsys
        self.serverVersionUsed = serverVersionUsed
    }
}

/// Completely isolated Camera Streaming configuration model (ZERO shared screen-mirroring options!).
public struct CameraStreamProfile: Identifiable, Codable, Equatable, Sendable {
    public var id: UUID
    public var name: String
    public var host: String
    public var port: UInt16
    public var deviceGuid: String
    public var isUserConfirmed: Bool

    // Camera source selection (when cameraId != nil, cameraFacing MUST NOT be passed to scrcpy-server!)
    public var preset: CameraStreamPreset
    public var cameraId: String?
    public var cameraFacing: ScrcpyCameraFacing

    // Resolution / Aspect Ratio (when cameraSize != nil, cameraAspectRatio & fallbackMaxSize MUST NOT be passed!)
    public var cameraSize: String?
    public var cameraAspectRatio: CameraAspectRatioOption
    public var fallbackMaxSize: Int

    // FPS & High-Speed mode
    public var cameraFps: Int
    public var cameraHighSpeed: Bool

    // Codec / Bitrate / Mic
    public var codec: ScrcpyVideoCodec
    public var bitrateMbps: Double
    public var micEnabled: Bool
    public var audioBufferMs: Double

    // Camera-specific capture & viewfinder tools
    public var mirrorHorizontal: Bool
    public var initialTorchOn: Bool
    public var initialZoom: Double
    public var captureOrientation: CameraCaptureOrientationOption

    // Explicitly authorized Screen-Off Photography mode
    public var screenOffPhotographyEnabled: Bool
    public var screenOffPhotographyAuthorized: Bool

    // Viewfinder overlay toggles
    public var showGridOverlay: Bool
    public var showHorizonLevel: Bool
    public var showHistogram: Bool
    public var showFpsHud: Bool
    public var autoSaveSnapshotsToPhotos: Bool

    public var lastConnected: Date?

    public init(
        id: UUID = UUID(),
        name: String = "安卓相机串流",
        host: String = "",
        port: UInt16 = 0,
        deviceGuid: String = "",
        isUserConfirmed: Bool = false,
        preset: CameraStreamPreset = .smooth1080p60,
        cameraId: String? = nil,
        cameraFacing: ScrcpyCameraFacing = .back,
        cameraSize: String? = nil,
        cameraAspectRatio: CameraAspectRatioOption = .auto,
        fallbackMaxSize: Int = 1920,
        cameraFps: Int = 60,
        cameraHighSpeed: Bool = false,
        codec: ScrcpyVideoCodec = .h264,
        bitrateMbps: Double = 16.0,
        micEnabled: Bool = true,
        audioBufferMs: Double = 40.0,
        mirrorHorizontal: Bool = false,
        initialTorchOn: Bool = false,
        initialZoom: Double = 1.0,
        captureOrientation: CameraCaptureOrientationOption = .natural,
        screenOffPhotographyEnabled: Bool = false,
        screenOffPhotographyAuthorized: Bool = false,
        showGridOverlay: Bool = true,
        showHorizonLevel: Bool = true,
        showHistogram: Bool = false,
        showFpsHud: Bool = true,
        autoSaveSnapshotsToPhotos: Bool = true,
        lastConnected: Date? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.deviceGuid = deviceGuid
        self.isUserConfirmed = isUserConfirmed
        self.preset = preset
        self.cameraId = cameraId
        self.cameraFacing = cameraFacing
        self.cameraSize = cameraSize
        self.cameraAspectRatio = cameraAspectRatio
        self.fallbackMaxSize = fallbackMaxSize
        self.cameraFps = cameraFps
        self.cameraHighSpeed = cameraHighSpeed
        self.codec = codec
        self.bitrateMbps = bitrateMbps
        self.micEnabled = micEnabled
        self.audioBufferMs = audioBufferMs
        self.mirrorHorizontal = mirrorHorizontal
        self.initialTorchOn = initialTorchOn
        self.initialZoom = initialZoom
        self.captureOrientation = captureOrientation
        self.screenOffPhotographyEnabled = screenOffPhotographyEnabled
        self.screenOffPhotographyAuthorized = screenOffPhotographyAuthorized
        self.showGridOverlay = showGridOverlay
        self.showHorizonLevel = showHorizonLevel
        self.showHistogram = showHistogram
        self.showFpsHud = showFpsHud
        self.autoSaveSnapshotsToPhotos = autoSaveSnapshotsToPhotos
        self.lastConnected = lastConnected
    }

    /// Applies one of the isolated camera presets, adapting cleanly to the currently discovered lens capability when known.
    public mutating func applyCameraPreset(_ newPreset: CameraStreamPreset, selectedCamera: AndroidCameraCapability?) {
        self.preset = newPreset
        switch newPreset {
        case .smooth1080p60:
            self.cameraHighSpeed = false
            self.codec = .h264
            self.bitrateMbps = 16.0
            self.cameraFps = 60
            if let cam = selectedCamera {
                if cam.standardSizes.contains("1920x1080") {
                    self.cameraSize = "1920x1080"
                } else {
                    self.cameraSize = nil
                    self.fallbackMaxSize = 1920
                }
                if !cam.standardFpsOptions.isEmpty && !cam.standardFpsOptions.contains(60) {
                    self.cameraFps = cam.standardFpsOptions.max() ?? 30
                }
            } else {
                self.cameraSize = nil
                self.fallbackMaxSize = 1920
            }

        case .highQuality4k30:
            self.cameraHighSpeed = false
            self.codec = .h265
            self.bitrateMbps = 28.0
            self.cameraFps = 30
            if let cam = selectedCamera {
                if cam.standardSizes.contains("3840x2160") {
                    self.cameraSize = "3840x2160"
                } else if let largest = cam.standardSizes.first {
                    self.cameraSize = largest
                } else {
                    self.cameraSize = nil
                    self.fallbackMaxSize = 0
                }
            } else {
                self.cameraSize = nil
                self.fallbackMaxSize = 3840
            }

        case .highSpeed120:
            self.codec = .h264
            self.bitrateMbps = 24.0
            if let cam = selectedCamera, let hs120 = cam.highSpeedEntries.first(where: { $0.fpsOptions.contains(120) }) {
                self.cameraHighSpeed = true
                self.cameraSize = hs120.size
                self.cameraFps = 120
            } else if let cam = selectedCamera, let anyHs = cam.highSpeedEntries.first {
                self.cameraHighSpeed = true
                self.cameraSize = anyHs.size
                self.cameraFps = anyHs.fpsOptions.min() ?? 120
            } else {
                // Unknown device before probe: configure 120FPS high-speed cleanly; user should probe lens first
                self.cameraHighSpeed = true
                self.cameraSize = "1920x1080"
                self.cameraFps = 120
            }

        case .custom:
            break
        }
    }
}

/// Live state machine for explicitly authorized Screen-Off Photography mode.
public enum ScreenOffPhotographyState: Equatable, Sendable {
    case inactive
    case enabling
    case active(note: String)
    case degradedUnsupported(reason: String)
    case restoring

    public var isActive: Bool {
        if case .active = self { return true }
        return false
    }

    public var statusText: String {
        switch self {
        case .inactive:
            return "实体屏常亮取景"
        case .enabling:
            return "正在验证息屏摄影支持能力..."
        case .active(let note):
            return note
        case .degradedUnsupported(let reason):
            return reason
        case .restoring:
            return "正在恢复实体屏幕显示..."
        }
    }
}

/// Honest capability matrix for `scrcpy-server 4.1` Camera2 protocol support.
/// Features requiring a custom Android Camera2 server extension are strictly marked unsupported and hidden/disabled!
public struct CameraFeatureSupportItem: Identifiable, Sendable, Equatable {
    public let id: String
    public let name: String
    public let isSupportedInScrcpy41: Bool
    public let technicalNote: String

    public init(id: String, name: String, isSupportedInScrcpy41: Bool, technicalNote: String) {
        self.id = id
        self.name = name
        self.isSupportedInScrcpy41 = isSupportedInScrcpy41
        self.technicalNote = technicalNote
    }
}

public enum CameraProtocolCapabilityMatrix {
    public static let scrcpy41Items: [CameraFeatureSupportItem] = [
        CameraFeatureSupportItem(
            id: "enum",
            name: "镜头 ID / 朝向 / 分辨率 / 传感器比例 / FPS / 变焦范围枚举",
            isSupportedInScrcpy41: true,
            technicalNote: "通过 scrcpy-server 4.1 list_camera_sizes=true 动态探测"
        ),
        CameraFeatureSupportItem(
            id: "high_speed",
            name: "30 / 60 / 120 FPS 与受支持高速模式",
            isSupportedInScrcpy41: true,
            technicalNote: "通过 camera_fps 与 camera_high_speed=true 启用（仅对实机支持的组合开放）"
        ),
        CameraFeatureSupportItem(
            id: "torch_zoom",
            name: "补光灯实时开关与变焦步进",
            isSupportedInScrcpy41: true,
            technicalNote: "通过 scrcpy 4.1 控制通道 TYPE_CAMERA_SET_TORCH / ZOOM_IN / ZOOM_OUT 下发"
        ),
        CameraFeatureSupportItem(
            id: "mic_record_snap",
            name: "麦克风采集、水平镜像、无损 MP4 录制与预览截图",
            isSupportedInScrcpy41: true,
            technicalNote: "audio_source=mic 独立采集；iOS 端 Metal 零开销镜像、直通 MP4 封装与 NV12 快照导出"
        ),
        CameraFeatureSupportItem(
            id: "screen_off_photo",
            name: "本机明确授权的息屏摄影模式",
            isSupportedInScrcpy41: true,
            technicalNote: "仅在本机明确授权后，于 Android 15+ 使用 cmd display power-off 0 息屏并持续监测出帧，保留系统相机/麦克风隐私指示与本机停止入口，若系统禁止息屏采集则自动恢复亮屏并降级"
        ),
        CameraFeatureSupportItem(
            id: "tap_focus",
            name: "点击对焦 (AF) 与测光区域",
            isSupportedInScrcpy41: false,
            technicalNote: "官方 scrcpy-server 4.1 CameraCapture 未暴露 Camera2 AF/AE 区域控制协议，已隐藏以避免虚假功能"
        ),
        CameraFeatureSupportItem(
            id: "exposure_iso_shutter",
            name: "手动曝光补偿 / ISO / 快门速度",
            isSupportedInScrcpy41: false,
            technicalNote: "需扩展安卓端 Camera2 CaptureRequest.Builder 协议并真机验证后方可启用"
        ),
        CameraFeatureSupportItem(
            id: "wb_raw",
            name: "手动白平衡 (AWB) / 原始 DNG (RAW) 拍照",
            isSupportedInScrcpy41: false,
            technicalNote: "官方 scrcpy 4.1 仅编码视频 Surface，无 RAW ImageReader 通道；已明确标为不支持并隐藏"
        )
    ]
}

/// Pure command-line builder for `scrcpy-server 4.1` camera mode enforcing ALL upstream mutual-exclusion rules:
/// 1) When `cameraId` is set -> NEVER pass `camera_facing`.
/// 2) When `cameraSize` is set -> NEVER pass `camera_ar` or `max_size`.
/// 3) NEVER pass screen-mirroring-only options (`stay_awake`, `new_display`, `flex_display`, `show_touches`).
public enum CameraServerCommandBuilder {
    public static func buildCommandLine(
        profile: CameraStreamProfile,
        scidHex: String,
        serverVersion: String,
        includeLowLatencyCodecOptions: Bool = true
    ) -> String {
        var args: [String] = [
            "CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server \(serverVersion)",
            "scid=\(scidHex)",
            "log_level=info",
            "tunnel_forward=true",
            "send_device_meta=true",
            "send_frame_meta=true",
            "send_dummy_byte=true",
            "video_source=camera",
            "video_codec=\(profile.codec.serverArgumentValue)",
            "video_bit_rate=\(Int(profile.bitrateMbps * 1_000_000))",
            "control=true",
            "cleanup=true"
        ]

        if serverVersion.hasPrefix("5.") {
            args.append("send_stream_meta=true")
        }

        // Rule 1: `camera_id` and `camera_facing` are mutually exclusive in scrcpy-server!
        let trimmedId = profile.cameraId?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedId.isEmpty {
            args.append("camera_id=\(trimmedId)")
        } else {
            args.append("camera_facing=\(profile.cameraFacing.rawValue)")
        }

        // Rule 2: `camera_size` is mutually exclusive with BOTH `max_size` AND `camera_ar`!
        let trimmedSize = profile.cameraSize?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !trimmedSize.isEmpty {
            args.append("camera_size=\(trimmedSize)")
        } else {
            if let arVal = profile.cameraAspectRatio.serverArgValue {
                args.append("camera_ar=\(arVal)")
            }
            if profile.fallbackMaxSize > 0 {
                args.append("max_size=\(profile.fallbackMaxSize)")
            }
        }

        // FPS & High-Speed capture
        if profile.cameraFps > 0 {
            args.append("camera_fps=\(profile.cameraFps)")
        }
        if profile.cameraHighSpeed {
            args.append("camera_high_speed=true")
        }

        // Initial torch & zoom
        if profile.initialTorchOn {
            args.append("camera_torch=true")
        }
        if abs(profile.initialZoom - 1.0) > 0.01 && profile.initialZoom > 0.1 {
            args.append(String(format: "camera_zoom=%.2f", profile.initialZoom))
        }

        // Orientation lock
        if let ori = profile.captureOrientation.serverArgValue {
            args.append("capture_orientation=\(ori)")
        }

        // Low-latency encoder hints (safe fallback if omitted)
        if includeLowLatencyCodecOptions {
            var opts = ["low-latency=1"]
            if profile.cameraFps > 0 {
                opts.append("operating-rate=\(profile.cameraFps)")
                opts.append("frame-rate=\(profile.cameraFps)")
            }
            args.append("video_codec_options=\(opts.joined(separator: ","))")
        }

        // Microphone audio source (isolated from display audio)
        if profile.micEnabled {
            args.append("audio=true")
            args.append("audio_codec=raw")
            args.append("audio_source=mic")
        } else {
            args.append("audio=false")
        }

        return args.joined(separator: " ")
    }
}
