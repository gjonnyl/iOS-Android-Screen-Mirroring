import Foundation
import Combine
import CoreGraphics
import AVFoundation

/// Requirement ⑧: Dual-scheme Android aspect-ratio adaptation selector.
public enum DisplayAdaptationScheme: String, Codable, CaseIterable, Identifiable, Sendable {
    /// Default fallback: keeps Android display untouched and frames video proportionally without stretching.
    case standardProportional = "standardProportional"
    /// Scheme A: Temporarily overrides Android main display logical resolution (`wm size` / `wm density`)
    /// after explicit user authorization, backed up and restored cleanly on exit or next reconnect.
    case mainDisplayDynamicOverride = "mainDisplayDynamicOverride"
    /// Scheme B: Creates an independent virtual display via `scrcpy-server 4.1` `new_display` + `flex_display`
    /// (`TYPE_RESIZE_DISPLAY = 21`) without altering Android's main display, destroyed cleanly on exit.
    case independentVirtualDisplay = "independentVirtualDisplay"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .standardProportional: return "默认等比（不改安卓屏）"
        case .mainDisplayDynamicOverride: return "方案A · 原主屏动态适配"
        case .independentVirtualDisplay: return "方案B · 独立虚拟屏 (flex)"
        }
    }

    public var shortDescription: String {
        switch self {
        case .standardProportional:
            return "保持安卓原分辨率不变，在 iOS 端按完整等比 / 填满 / 自定义比例呈现，绝不拉伸。"
        case .mainDisplayDynamicOverride:
            return "经明确授权后临时调整安卓主屏逻辑分辨率匹配 iPhone 有效画幅，退出或重连自动核对恢复。"
        case .independentVirtualDisplay:
            return "基于 scrcpy 4.1 new_display/flex_display 创建独立虚拟屏并动态 resize，结束自动销毁，不改变安卓主屏。"
        }
    }
}

/// Non-stretching visual framing mode on iOS viewport.
public enum VideoFramingMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case aspectFit = "aspectFit"
    case aspectFill = "aspectFill"
    case custom16x9 = "custom16x9"
    case custom19_5x9 = "custom19_5x9"
    case custom21x9 = "custom21x9"
    case custom4x3 = "custom4x3"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .aspectFit: return "完整等比"
        case .aspectFill: return "等比填满"
        case .custom16x9: return "16:9 画幅"
        case .custom19_5x9: return "19.5:9 画幅"
        case .custom21x9: return "21:9 宽屏"
        case .custom4x3: return "4:3 画幅"
        }
    }

    /// Optional target aspect ratio (width/height in landscape, inverted automatically in portrait).
    public var customLandscapeRatio: CGFloat? {
        switch self {
        case .aspectFit, .aspectFill: return nil
        case .custom16x9: return 16.0 / 9.0
        case .custom19_5x9: return 19.5 / 9.0
        case .custom21x9: return 21.0 / 9.0
        case .custom4x3: return 4.0 / 3.0
        }
    }
}

/// Unified geometry transform shared identically by Metal renderer, DisplayLayer framing,
/// `TouchCoordinateMapper`, and Touch Visualizer overlay — guarantees 100% consistent mapping with ZERO stretching.
public struct VideoViewportTransform: Equatable, Sendable {
    /// Effective container rect inside `viewBounds` (after optional Dynamic Island / Safe Area inset).
    public let safeContainerRect: CGRect
    /// Final rendered video rect in view points (may exceed `safeContainerRect` in `aspectFill`, clipped cleanly).
    public let renderedVideoRect: CGRect
    /// Active visible clipped rect on screen (`renderedVideoRect.intersection(clipRect)`).
    public let visibleClipRect: CGRect
    /// Active Android video stream dimensions in pixels.
    public let videoSize: CGSize
    /// Normalized Metal vertex scale relative to `viewBounds` (`width/viewW`, `height/viewH`).
    public let metalScaleX: Float
    public let metalScaleY: Float
    /// Normalized Metal vertex center offset in NDC (`[-1, 1]`).
    public let metalOffsetX: Float
    public let metalOffsetY: Float
    /// Normalized UV crop rect in `[0, 1] x [0, 1]` applied when cropping (`aspectFill` / custom ratio).
    public let uvOriginX: Float
    public let uvOriginY: Float
    public let uvWidth: Float
    public let uvHeight: Float

    public static func compute(
        viewBounds: CGRect,
        safeAreaInsets: CGRect? = nil,
        videoSize: CGSize,
        framingMode: VideoFramingMode,
        respectSafeArea: Bool
    ) -> VideoViewportTransform? {
        guard viewBounds.width > 0, viewBounds.height > 0,
              videoSize.width > 0, videoSize.height > 0 else {
            return nil
        }

        let effectiveContainer: CGRect
        if respectSafeArea, let safe = safeAreaInsets, safe.width > 10, safe.height > 10 {
            effectiveContainer = safe.intersection(viewBounds)
        } else {
            effectiveContainer = viewBounds
        }
        guard effectiveContainer.width > 0, effectiveContainer.height > 0 else { return nil }

        // Optional custom aspect framing box centered inside effectiveContainer (never stretches!)
        let clipBox: CGRect
        if let landscapeRatio = framingMode.customLandscapeRatio {
            let isContainerLandscape = effectiveContainer.width >= effectiveContainer.height
            let targetRatio = isContainerLandscape ? landscapeRatio : (1.0 / landscapeRatio)
            clipBox = AVMakeRect(aspectRatio: CGSize(width: targetRatio, height: 1.0), insideRect: effectiveContainer)
        } else {
            clipBox = effectiveContainer
        }

        let videoAspect = videoSize.width / videoSize.height
        let boxAspect = clipBox.width / clipBox.height

        let renderedRect: CGRect
        switch framingMode {
        case .aspectFit:
            renderedRect = AVMakeRect(aspectRatio: videoSize, insideRect: clipBox)
        case .aspectFill, .custom16x9, .custom19_5x9, .custom21x9, .custom4x3:
            // Proportional fill inside `clipBox` without stretching (clips overflow cleanly)
            if videoAspect > boxAspect {
                let h = clipBox.height
                let w = h * videoAspect
                renderedRect = CGRect(x: clipBox.midX - w / 2, y: clipBox.minY, width: w, height: h)
            } else {
                let w = clipBox.width
                let h = w / videoAspect
                renderedRect = CGRect(x: clipBox.minX, y: clipBox.midY - h / 2, width: w, height: h)
            }
        }

        let visibleRect = renderedRect.intersection(clipBox)
        guard visibleRect.width > 0, visibleRect.height > 0 else { return nil }

        // Compute normalized UV window corresponding to `visibleRect` inside `renderedRect`
        let uvX = Float(max(0, min(1, (visibleRect.minX - renderedRect.minX) / renderedRect.width)))
        let uvY = Float(max(0, min(1, (visibleRect.minY - renderedRect.minY) / renderedRect.height)))
        let uvW = Float(max(0.01, min(1.0 - Double(uvX), visibleRect.width / renderedRect.width)))
        let uvH = Float(max(0.01, min(1.0 - Double(uvY), visibleRect.height / renderedRect.height)))

        // Metal NDC scale and center offset for drawing `visibleRect` inside `viewBounds`
        let scaleX = Float(visibleRect.width / viewBounds.width)
        let scaleY = Float(visibleRect.height / viewBounds.height)
        let ndcCenterX = Float(((visibleRect.midX - viewBounds.minX) / viewBounds.width) * 2.0 - 1.0)
        // Metal NDC Y increases upward while UIKit Y increases downward
        let ndcCenterY = Float(1.0 - ((visibleRect.midY - viewBounds.minY) / viewBounds.height) * 2.0)

        return VideoViewportTransform(
            safeContainerRect: effectiveContainer,
            renderedVideoRect: renderedRect,
            visibleClipRect: visibleRect,
            videoSize: videoSize,
            metalScaleX: scaleX,
            metalScaleY: scaleY,
            metalOffsetX: ndcCenterX,
            metalOffsetY: ndcCenterY,
            uvOriginX: uvX,
            uvOriginY: uvY,
            uvWidth: uvW,
            uvHeight: uvH
        )
    }

    /// Maps a point in `viewBounds` to Android video pixel coordinates `(x, y, width, height)`.
    public func mapViewPointToVideo(
        _ point: CGPoint,
        ignoreOutsideVisibleRect: Bool
    ) -> (x: Int32, y: Int32, width: UInt16, height: UInt16)? {
        if ignoreOutsideVisibleRect && !visibleClipRect.contains(point) {
            return nil
        }
        let clampedX = max(visibleClipRect.minX, min(visibleClipRect.maxX, point.x))
        let clampedY = max(visibleClipRect.minY, min(visibleClipRect.maxY, point.y))

        // Map against full `renderedVideoRect` so cropped edges map accurately to their true Android coordinates!
        let normX = (clampedX - renderedVideoRect.minX) / renderedVideoRect.width
        let normY = (clampedY - renderedVideoRect.minY) / renderedVideoRect.height

        let maxW = max(1, Int32(videoSize.width))
        let maxH = max(1, Int32(videoSize.height))
        let devX = max(0, min(maxW - 1, Int32((normX * Double(maxW)).rounded(.towardZero))))
        let devY = max(0, min(maxH - 1, Int32((normY * Double(maxH)).rounded(.towardZero))))
        return (devX, devY, UInt16(clamping: maxW), UInt16(clamping: maxH))
    }
}

/// Pure aligned-resolution calculator for Scheme A (main display override) & Scheme B (virtual display).
public enum DisplayResolutionCalculator {
    /// Computes an encoder-friendly (multiple of 16) Android resolution matching `viewportSize` aspect ratio
    /// and capped by `maxLongEdge` (0 = use native scaled pixels capped safely at 2560).
    public static func computeAlignedTargetSize(
        viewportSize: CGSize,
        scaleFactor: CGFloat = 2.0,
        maxLongEdge: Int = 1920,
        alignment: Int = 16
    ) -> (width: Int, height: Int, recommendedDpi: Int) {
        let safeW = max(320.0, viewportSize.width)
        let safeH = max(320.0, viewportSize.height)
        let aspect = safeW / safeH

        let rawLongEdge: CGFloat
        if maxLongEdge > 0 {
            rawLongEdge = CGFloat(max(640, min(3840, maxLongEdge)))
        } else {
            rawLongEdge = min(2560.0, max(safeW, safeH) * max(1.0, min(3.0, scaleFactor)))
        }

        let targetW: CGFloat
        let targetH: CGFloat
        if safeW >= safeH {
            targetW = rawLongEdge
            targetH = rawLongEdge / aspect
        } else {
            targetH = rawLongEdge
            targetW = rawLongEdge * aspect
        }

        let align = max(2, alignment)
        let alignedW = max(320, (Int(targetW.rounded()) / align) * align)
        let alignedH = max(320, (Int(targetH.rounded()) / align) * align)

        // Proportional DPI keeping Android UI legibility balanced on iPhone displays
        let longEdge = max(alignedW, alignedH)
        let dpi: Int
        switch longEdge {
        case ..<1300: dpi = 240
        case ..<1950: dpi = 320
        default: dpi = 420
        }
        return (alignedW, alignedH, dpi)
    }
}

/// Manages Scheme A (`wm size` / `wm density` backup + restore) and Scheme B (`new_display` + `flex_display` resize debouncing).
@MainActor
public final class DisplayAspectManager: ObservableObject {
    @Published public var scheme: DisplayAdaptationScheme = .standardProportional
    @Published public var framingMode: VideoFramingMode = .aspectFit
    @Published public var respectSafeAreaForDynamicIsland: Bool = true
    @Published public var schemeAAuthorized: Bool = false
    @Published public private(set) var activeOverrideDescription: String?
    @Published public private(set) var activeVirtualDisplaySize: CGSize?
    @Published public private(set) var lastAspectStatus: String?

    private let restoreStore: PendingDeviceRestoreStore
    private var resizeDebounceTask: Task<Void, Never>?
    private var lastRequestedFlexSize: (Int, Int) = (0, 0)

    public init(restoreStore: PendingDeviceRestoreStore = .shared) {
        self.restoreStore = restoreStore
    }

    /// Scheme A: Applies temporary Android main display `wm size` & `wm density` after explicit authorization,
    /// recording original physical + override values in `PendingDeviceRestoreStore` for guaranteed safe recovery.
    public func applySchemeAMainDisplayOverride(
        connection: AdbConnection,
        deviceKey: String,
        viewportSize: CGSize,
        maxLongEdge: Int
    ) async -> Bool {
        guard scheme == .mainDisplayDynamicOverride, schemeAAuthorized else {
            return false
        }
        guard !deviceKey.isEmpty else { return false }

        let sizeOut = (try? await connection.executeShell("wm size", timeoutSeconds: 3.0)) ?? ""
        let densityOut = (try? await connection.executeShell("wm density", timeoutSeconds: 3.0)) ?? ""
        let parsedSize = AndroidSystemStateParser.parseWmSize(sizeOut)
        let parsedDensity = AndroidSystemStateParser.parseWmDensity(densityOut)

        let target = DisplayResolutionCalculator.computeAlignedTargetSize(
            viewportSize: viewportSize,
            maxLongEdge: maxLongEdge
        )
        let sizeSpec = "\(target.width)x\(target.height)"
        let densitySpec = "\(target.recommendedDpi)"

        var record = restoreStore.record(for: deviceKey) ?? PendingDeviceRestoreRecord(deviceKey: deviceKey)
        // Preserve the very first untouched values if we haven't already saved them
        if record.originalPhysicalSize == nil {
            record.originalPhysicalSize = parsedSize.physical
            record.originalOverrideSize = parsedSize.override
        }
        if record.originalPhysicalDensity == nil {
            record.originalPhysicalDensity = parsedDensity.physical
            record.originalOverrideDensity = parsedDensity.override
        }
        record.appliedOverrideSize = sizeSpec
        record.appliedOverrideDensity = densitySpec
        record.savedAt = Date()
        restoreStore.upsert(record)

        do {
            _ = try await connection.executeShell("wm size \(sizeSpec)", timeoutSeconds: 3.0)
            _ = try await connection.executeShell("wm density \(densitySpec)", timeoutSeconds: 3.0)
            activeOverrideDescription = "\(sizeSpec) / \(densitySpec)dpi"
            lastAspectStatus = "方案A已临时适配主屏分辨率至 \(sizeSpec)（原尺寸 \(parsedSize.physical ?? "未知") 已备份，断开自动恢复）"
            return true
        } catch {
            lastAspectStatus = "方案A调整主屏分辨率失败（已保持默认等比）：\(error.localizedDescription)"
            return false
        }
    }

    /// Scheme A: Restores original main display size & density cleanly on normal close (only if still matching our applied override).
    public func restoreSchemeAMainDisplayIfNeeded(connection: AdbConnection?, deviceKey: String) async {
        guard !deviceKey.isEmpty,
              var record = restoreStore.record(for: deviceKey),
              record.appliedOverrideSize != nil || record.appliedOverrideDensity != nil else {
            activeOverrideDescription = nil
            return
        }

        guard let connection else {
            // Keep persisted in `restoreStore` so next reconnect to same device restores safely!
            activeOverrideDescription = nil
            return
        }

        if let appliedSize = record.appliedOverrideSize {
            let sizeOut = (try? await connection.executeShell("wm size", timeoutSeconds: 3.0)) ?? ""
            let parsed = AndroidSystemStateParser.parseWmSize(sizeOut)
            if AndroidSystemStateParser.shouldRestoreSetting(currentValue: parsed.override, appliedValue: appliedSize) {
                if let orig = record.originalOverrideSize, !orig.isEmpty {
                    _ = try? await connection.executeShell("wm size \(orig)", timeoutSeconds: 3.0)
                } else {
                    _ = try? await connection.executeShell("wm size reset", timeoutSeconds: 3.0)
                }
            }
            record.appliedOverrideSize = nil
        }

        if let appliedDensity = record.appliedOverrideDensity {
            let densityOut = (try? await connection.executeShell("wm density", timeoutSeconds: 3.0)) ?? ""
            let parsed = AndroidSystemStateParser.parseWmDensity(densityOut)
            if AndroidSystemStateParser.shouldRestoreSetting(currentValue: parsed.override, appliedValue: appliedDensity) {
                if let orig = record.originalOverrideDensity, !orig.isEmpty {
                    _ = try? await connection.executeShell("wm density \(orig)", timeoutSeconds: 3.0)
                } else {
                    _ = try? await connection.executeShell("wm density reset", timeoutSeconds: 3.0)
                }
            }
            record.appliedOverrideDensity = nil
        }

        restoreStore.upsert(record)
        activeOverrideDescription = nil
        lastAspectStatus = "已恢复安卓主屏原始分辨率与 DPI"
    }

    /// Scheme B: Formats scrcpy-server 4.1 `new_display` + `flex_display` CLI arguments.
    public func buildVirtualDisplayServerArgs(viewportSize: CGSize, maxLongEdge: Int) -> [String] {
        let target = DisplayResolutionCalculator.computeAlignedTargetSize(
            viewportSize: viewportSize,
            maxLongEdge: maxLongEdge
        )
        activeVirtualDisplaySize = CGSize(width: target.width, height: target.height)
        lastRequestedFlexSize = (target.width, target.height)
        return [
            "new_display=\(target.width)x\(target.height)/\(target.recommendedDpi)",
            "flex_display=true",
            "vd_destroy_content=true",
            "vd_system_decorations=true",
            "display_ime_policy=1"
        ]
    }

    /// Scheme B: Debounced dynamic `TYPE_RESIZE_DISPLAY (21)` request when iOS viewport rotates or resizes.
    public func scheduleFlexDisplayResize(
        viewportSize: CGSize,
        maxLongEdge: Int,
        onPrepareTransition: @escaping () -> Void,
        sendControl: @escaping (ScrcpyControlMessage) -> Void
    ) {
        guard scheme == .independentVirtualDisplay else { return }
        let target = DisplayResolutionCalculator.computeAlignedTargetSize(
            viewportSize: viewportSize,
            maxLongEdge: maxLongEdge
        )
        guard abs(target.width - lastRequestedFlexSize.0) >= 32 || abs(target.height - lastRequestedFlexSize.1) >= 32 else {
            return
        }

        resizeDebounceTask?.cancel()
        resizeDebounceTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 280_000_000)
            guard let self, !Task.isCancelled else { return }
            self.lastRequestedFlexSize = (target.width, target.height)
            self.activeVirtualDisplaySize = CGSize(width: target.width, height: target.height)
            onPrepareTransition()
            sendControl(.resizeDisplay(width: UInt16(clamping: target.width), height: UInt16(clamping: target.height)))
            self.lastAspectStatus = "方案B独立虚拟屏已动态调整至 \(target.width)×\(target.height)"
        }
    }

    public func cancelPendingResize() {
        resizeDebounceTask?.cancel()
        resizeDebounceTask = nil
    }
}
