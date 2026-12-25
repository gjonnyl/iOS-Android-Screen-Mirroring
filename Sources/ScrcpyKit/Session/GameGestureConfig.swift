import Foundation
import Combine
import CoreGraphics

/// Requirement ③: Dedicated Game Mode & Gesture configuration (independently toggled, persisted in UserDefaults).
public struct GameGestureConfig: Codable, Equatable, Sendable {
    public var isGameModeEnabled: Bool
    /// Active left/right edge zone width in points (12...48 pt) for swipe-back / edge gestures.
    public var edgeGestureZoneWidthPt: Double
    /// Vertical active band minimum/maximum fraction (0.12...0.88) to avoid iOS Control Center & Home Indicator.
    public var edgeTriggerBandMinRatio: Double
    public var edgeTriggerBandMaxRatio: Double
    /// Minimum horizontal/vertical swipe displacement in points (24...120 pt) to recognize a gesture.
    public var swipeDisplacementThresholdPt: Double
    /// Touch move sensitivity multiplier (0.5...2.0; 1.0 = exact 1:1 native Android coordinate mapping).
    public var touchSensitivity: Double
    /// Enables full 10-finger multi-touch (`true`) or restricts to single-finger precision (`false`).
    public var multiTouchEnabled: Bool
    /// Enables swipe-down from top-left / two-finger swipe-down to trigger Android Back.
    public var swipeDownBackEnabled: Bool
    /// Enables explicit long-press drag assist with configurable hold threshold.
    public var longPressDragEnabled: Bool
    public var longPressThresholdMs: Double
    /// Accidental edge/palm rejection inset margin in points (0...28 pt).
    public var palmRejectionMarginPt: Double

    // Touch Visualization Overlay switches (accessible directly from the floating control capsule!)
    public var showTouchVisualizer: Bool
    public var showTouchStartPoint: Bool
    public var showLiveTouchCoordinates: Bool
    public var showTouchTrail: Bool
    public var showTouchEndPoint: Bool

    public init(
        isGameModeEnabled: Bool = false,
        edgeGestureZoneWidthPt: Double = 24.0,
        edgeTriggerBandMinRatio: Double = 0.15,
        edgeTriggerBandMaxRatio: Double = 0.85,
        swipeDisplacementThresholdPt: Double = 48.0,
        touchSensitivity: Double = 1.0,
        multiTouchEnabled: Bool = true,
        swipeDownBackEnabled: Bool = false,
        longPressDragEnabled: Bool = true,
        longPressThresholdMs: Double = 280.0,
        palmRejectionMarginPt: Double = 6.0,
        showTouchVisualizer: Bool = false,
        showTouchStartPoint: Bool = true,
        showLiveTouchCoordinates: Bool = true,
        showTouchTrail: Bool = true,
        showTouchEndPoint: Bool = true
    ) {
        self.isGameModeEnabled = isGameModeEnabled
        self.edgeGestureZoneWidthPt = edgeGestureZoneWidthPt
        self.edgeTriggerBandMinRatio = edgeTriggerBandMinRatio
        self.edgeTriggerBandMaxRatio = edgeTriggerBandMaxRatio
        self.swipeDisplacementThresholdPt = swipeDisplacementThresholdPt
        self.touchSensitivity = touchSensitivity
        self.multiTouchEnabled = multiTouchEnabled
        self.swipeDownBackEnabled = swipeDownBackEnabled
        self.longPressDragEnabled = longPressDragEnabled
        self.longPressThresholdMs = longPressThresholdMs
        self.palmRejectionMarginPt = palmRejectionMarginPt
        self.showTouchVisualizer = showTouchVisualizer
        self.showTouchStartPoint = showTouchStartPoint
        self.showLiveTouchCoordinates = showLiveTouchCoordinates
        self.showTouchTrail = showTouchTrail
        self.showTouchEndPoint = showTouchEndPoint
    }

    /// Evaluates whether an incoming `touchesBegan` point falls inside the accidental palm-rejection border.
    public func shouldRejectAsAccidentalEdgeTouch(_ point: CGPoint, in visibleRect: CGRect) -> Bool {
        guard isGameModeEnabled, palmRejectionMarginPt > 0.5 else { return false }
        let m = CGFloat(palmRejectionMarginPt)
        // Reject only extreme top/bottom corner touches when palm rejection is explicitly active
        let nearTopCorner = (point.y < visibleRect.minY + m) && (point.x < visibleRect.minX + m * 2 || point.x > visibleRect.maxX - m * 2)
        let nearBottomCorner = (point.y > visibleRect.maxY - m) && (point.x < visibleRect.minX + m * 2 || point.x > visibleRect.maxX - m * 2)
        return nearTopCorner || nearBottomCorner
    }

    /// Evaluates whether a swipe-down gesture starting inside the configured safe top band qualifies as "Swipe-Down Back".
    public func qualifiesAsSwipeDownBack(startPoint: CGPoint, currentPoint: CGPoint, in visibleRect: CGRect) -> Bool {
        guard swipeDownBackEnabled else { return false }
        let edgeW = CGFloat(max(12, min(60, edgeGestureZoneWidthPt)))
        let threshold = CGFloat(max(24, min(140, swipeDisplacementThresholdPt)))
        let inLeftEdgeBand = startPoint.x <= visibleRect.minX + edgeW * 2.0
        let inVerticalBand = startPoint.y >= visibleRect.minY + visibleRect.height * CGFloat(edgeTriggerBandMinRatio)
            && startPoint.y <= visibleRect.minY + visibleRect.height * CGFloat(edgeTriggerBandMaxRatio)
        let dy = currentPoint.y - startPoint.y
        let dx = abs(currentPoint.x - startPoint.x)
        return inLeftEdgeBand && inVerticalBand && dy >= threshold && dy > dx * 1.4
    }
}

/// Requirement ⑥: Android 3-button Navigation Bar (Back / Home / Recents) visibility & layout configuration.
public enum AndroidNavBarVisibilityMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case pinned = "pinned"
    case autoHide = "autoHide"
    case hidden = "hidden"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .pinned: return "常驻显示"
        case .autoHide: return "自动隐藏"
        case .hidden: return "完全隐藏"
        }
    }
}

public enum AndroidNavBarPosition: String, Codable, CaseIterable, Identifiable, Sendable {
    case bottom = "bottom"
    case left = "left"
    case right = "right"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .bottom: return "底部"
        case .left: return "左侧"
        case .right: return "右侧"
        }
    }
}

public struct AndroidNavBarConfig: Codable, Equatable, Sendable {
    public var visibilityMode: AndroidNavBarVisibilityMode
    public var position: AndroidNavBarPosition
    public var opacity: Double
    public var buttonSizePt: Double
    public var buttonSpacingPt: Double
    public var autoHideDelaySeconds: Double

    public init(
        visibilityMode: AndroidNavBarVisibilityMode = .autoHide,
        position: AndroidNavBarPosition = .bottom,
        opacity: Double = 0.88,
        buttonSizePt: Double = 44.0,
        buttonSpacingPt: Double = 36.0,
        autoHideDelaySeconds: Double = 4.0
    ) {
        self.visibilityMode = visibilityMode
        self.position = position
        self.opacity = opacity
        self.buttonSizePt = buttonSizePt
        self.buttonSpacingPt = buttonSpacingPt
        self.autoHideDelaySeconds = autoHideDelaySeconds
    }
}

/// Requirement ⑤: Frame interpolation mode selector.
public enum FrameInterpolationMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case off = "off"
    case appleVTLowLatency = "appleVTLowLatency"
    case metalOpticalFlow = "metalOpticalFlow"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .off: return "关闭（原生直通）"
        case .appleVTLowLatency: return "Apple VT 低延迟补帧（自动回退）"
        case .metalOpticalFlow: return "Metal 光流补帧（兼容回退）"
        }
    }
}

/// Requirement ⑤: Independently-saved dual high-performance presets (Esports Ultra-Low Latency vs Cinema Quality Smooth).
public enum DualPerformancePresetKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case esportsUltraLowLatency = "esportsUltraLowLatency"
    case cinemaQualitySmooth = "cinemaQualitySmooth"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .esportsUltraLowLatency: return "电竞超低延迟"
        case .cinemaQualitySmooth: return "极致画质流畅"
        }
    }

    public var subtitle: String {
        switch self {
        case .esportsUltraLowLatency:
            return "原生高刷直通 · H.264 · 低缓存零补帧 · 正常温度绝不主动降目标"
        case .cinemaQualitySmooth:
            return "高分高码率 · HEVC 优先 · 支持原生直通或 60→120 智能低延迟补帧"
        }
    }
}

public struct PerformancePresetParameters: Codable, Equatable, Sendable {
    public var resolution: Int
    public var fps: Int
    public var bitrateMbps: Double
    public var codec: ScrcpyVideoCodec
    public var renderBackend: ScrcpyRenderBackend
    public var interpolationMode: FrameInterpolationMode
    public var enableLowLatencyCodecOptions: Bool
    public var enableH264SpsReorderPatch: Bool
    public var audioBufferMs: Double

    /// Explicit public initializer for clients importing ScrcpyKit as a separate module.
    public init(
        resolution: Int,
        fps: Int,
        bitrateMbps: Double,
        codec: ScrcpyVideoCodec,
        renderBackend: ScrcpyRenderBackend,
        interpolationMode: FrameInterpolationMode,
        enableLowLatencyCodecOptions: Bool,
        enableH264SpsReorderPatch: Bool,
        audioBufferMs: Double
    ) {
        self.resolution = resolution
        self.fps = fps
        self.bitrateMbps = bitrateMbps
        self.codec = codec
        self.renderBackend = renderBackend
        self.interpolationMode = interpolationMode
        self.enableLowLatencyCodecOptions = enableLowLatencyCodecOptions
        self.enableH264SpsReorderPatch = enableH264SpsReorderPatch
        self.audioBufferMs = audioBufferMs
    }

    public static var defaultEsports: PerformancePresetParameters {
        PerformancePresetParameters(
            resolution: 1920,
            fps: 120,
            bitrateMbps: 14.0,
            codec: .h264,
            renderBackend: .videoToolboxMetal,
            interpolationMode: .off,
            enableLowLatencyCodecOptions: true,
            enableH264SpsReorderPatch: true,
            audioBufferMs: 20.0
        )
    }

    public static var defaultCinemaSmooth: PerformancePresetParameters {
        PerformancePresetParameters(
            resolution: 0, // Native full resolution
            fps: 60,       // Clean 60->120 source baseline when interpolation enabled (or 120 native if user selects)
            bitrateMbps: 22.0,
            codec: .h265,
            renderBackend: .videoToolboxMetal,
            interpolationMode: .appleVTLowLatency,
            enableLowLatencyCodecOptions: true,
            enableH264SpsReorderPatch: true,
            audioBufferMs: 40.0
        )
    }
}

/// Persists Game Mode, Android Nav Bar, and Dual Performance Presets independently in UserDefaults.
@MainActor
public final class ScrcpyUserExperienceStore: ObservableObject {
    public static let shared = ScrcpyUserExperienceStore()

    private let gameKey = "scrcpy_game_gesture_config_v22"
    private let navKey = "scrcpy_android_nav_bar_config_v22"
    private let esportsKey = "scrcpy_preset_esports_v22"
    private let cinemaKey = "scrcpy_preset_cinema_v22"
    private let activePresetKey = "scrcpy_active_dual_preset_v22"

    @Published public var gameConfig: GameGestureConfig {
        didSet { save(gameConfig, key: gameKey) }
    }
    @Published public var navBarConfig: AndroidNavBarConfig {
        didSet { save(navBarConfig, key: navKey) }
    }
    @Published public var esportsPreset: PerformancePresetParameters {
        didSet { save(esportsPreset, key: esportsKey) }
    }
    @Published public var cinemaPreset: PerformancePresetParameters {
        didSet { save(cinemaPreset, key: cinemaKey) }
    }
    @Published public var activeDualPreset: DualPerformancePresetKind {
        didSet { UserDefaults.standard.set(activeDualPreset.rawValue, forKey: activePresetKey) }
    }

    public init() {
        self.gameConfig = Self.load(key: gameKey) ?? GameGestureConfig()
        self.navBarConfig = Self.load(key: navKey) ?? AndroidNavBarConfig()
        self.esportsPreset = Self.load(key: esportsKey) ?? .defaultEsports
        self.cinemaPreset = Self.load(key: cinemaKey) ?? .defaultCinemaSmooth
        if let raw = UserDefaults.standard.string(forKey: activePresetKey),
           let kind = DualPerformancePresetKind(rawValue: raw) {
            self.activeDualPreset = kind
        } else {
            self.activeDualPreset = .esportsUltraLowLatency
        }
    }

    public func parameters(for preset: DualPerformancePresetKind) -> PerformancePresetParameters {
        switch preset {
        case .esportsUltraLowLatency: return esportsPreset
        case .cinemaQualitySmooth: return cinemaPreset
        }
    }

    public func updateParameters(_ params: PerformancePresetParameters, for preset: DualPerformancePresetKind) {
        switch preset {
        case .esportsUltraLowLatency:
            // Esports mode ALWAYS keeps interpolation OFF to preserve minimum real-frame latency
            var clean = params
            clean.interpolationMode = .off
            esportsPreset = clean
        case .cinemaQualitySmooth:
            cinemaPreset = params
        }
    }

    private func save<T: Encodable>(_ value: T, key: String) {
        if let data = try? JSONEncoder().encode(value) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    private static func load<T: Decodable>(key: String) -> T? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
