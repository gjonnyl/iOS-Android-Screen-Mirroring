import SwiftUI
import AVFoundation

/// Pure coordinate mapper unified with `VideoViewportTransform` so renderer, touch injection,
/// and touch visualizer ALWAYS share identical geometry (supports fit, fill, custom ratios & safe areas).
public enum TouchCoordinateMapper {
    /// Maps a point inside `viewBounds` onto Android video pixel coordinates `(0..<videoWidth, 0..<videoHeight)`.
    public static func mapPoint(
        _ point: CGPoint,
        in viewBounds: CGRect,
        safeAreaRect: CGRect? = nil,
        videoSize: CGSize,
        framingMode: VideoFramingMode = .aspectFit,
        respectSafeArea: Bool = false,
        ignoreOutsideLetterbox: Bool
    ) -> (x: Int32, y: Int32, width: UInt16, height: UInt16)? {
        guard let transform = VideoViewportTransform.compute(
            viewBounds: viewBounds,
            safeAreaInsets: safeAreaRect,
            videoSize: videoSize,
            framingMode: framingMode,
            respectSafeArea: respectSafeArea
        ) else {
            return nil
        }
        return transform.mapViewPointToVideo(point, ignoreOutsideVisibleRect: ignoreOutsideLetterbox)
    }

    /// Backwards-compatible overload used by existing unit tests.
    public static func mapPoint(
        _ point: CGPoint,
        in viewBounds: CGRect,
        videoSize: CGSize,
        ignoreOutsideLetterbox: Bool
    ) -> (x: Int32, y: Int32, width: UInt16, height: UInt16)? {
        mapPoint(
            point,
            in: viewBounds,
            safeAreaRect: nil,
            videoSize: videoSize,
            framingMode: .aspectFit,
            respectSafeArea: false,
            ignoreOutsideLetterbox: ignoreOutsideLetterbox
        )
    }
}

/// Collision-free pool allocating Android pointer IDs in `0..<10` (matching scrcpy `PointersState.MAX_POINTERS = 10`).
public struct TouchPointerPool: Sendable {
    public static let maxPointers = 10
    private var inUse: Set<UInt64> = []

    public init() {}

    public mutating func acquire() -> UInt64? {
        for candidate in UInt64(0)..<UInt64(Self.maxPointers) {
            if !inUse.contains(candidate) {
                inUse.insert(candidate)
                return candidate
            }
        }
        return nil
    }

    public mutating func release(_ id: UInt64) {
        inUse.remove(id)
    }

    public mutating func releaseAll() -> [UInt64] {
        let all = Array(inUse).sorted()
        inUse.removeAll()
        return all
    }

    public var activeCount: Int { inUse.count }
}

#if canImport(UIKit)
import UIKit

/// Visualizes touch start point, live drag coordinates, path trail, and fading end point.
/// Strictly `isUserInteractionEnabled = false` so the overlay NEVER swallows any user touch!
public final class TouchVisualizerOverlayView: UIView {
    struct TrailSnapshot {
        let pointerId: UInt64
        let startPoint: CGPoint
        var currentPoint: CGPoint
        var androidCoords: (Int32, Int32)
        var points: [CGPoint]
        var isLongPressActive: Bool
    }

    struct EndedMarker {
        let point: CGPoint
        let androidCoords: (Int32, Int32)
        let endedAt: TimeInterval
    }

    public var config: GameGestureConfig = GameGestureConfig() {
        didSet { setNeedsDisplay() }
    }

    var activeTrails: [UInt64: TrailSnapshot] = [:] {
        didSet { setNeedsDisplay() }
    }
    var endedMarkers: [EndedMarker] = [] {
        didSet { setNeedsDisplay() }
    }

    public override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        isOpaque = false
    }

    public override func draw(_ rect: CGRect) {
        guard config.showTouchVisualizer, let ctx = UIGraphicsGetCurrentContext() else { return }

        let now = ProcessInfo.processInfo.systemUptime
        endedMarkers.removeAll { now - $0.endedAt > 0.9 }

        // 1. Ended touch markers (fading orange ring)
        if config.showTouchEndPoint {
            for marker in endedMarkers {
                let alpha = CGFloat(max(0.0, 1.0 - (now - marker.endedAt) / 0.9))
                ctx.setStrokeColor(UIColor.systemOrange.withAlphaComponent(alpha).cgColor)
                ctx.setLineWidth(2.0)
                let r: CGFloat = 13.0
                ctx.strokeEllipse(in: CGRect(x: marker.point.x - r, y: marker.point.y - r, width: r * 2, height: r * 2))
            }
        }

        // 2. Active touch trails, start points & live coordinate pills
        for trail in activeTrails.values {
            if config.showTouchTrail && trail.points.count >= 2 {
                ctx.setStrokeColor(UIColor.systemCyan.withAlphaComponent(0.75).cgColor)
                ctx.setLineWidth(2.5)
                ctx.setLineCap(.round)
                ctx.setLineJoin(.round)
                ctx.beginPath()
                ctx.move(to: trail.points[0])
                for pt in trail.points.dropFirst() {
                    ctx.addLine(to: pt)
                }
                ctx.strokePath()
            }

            if config.showTouchStartPoint {
                ctx.setFillColor(UIColor.systemGreen.withAlphaComponent(0.85).cgColor)
                let sr: CGFloat = 6.0
                ctx.fillEllipse(in: CGRect(x: trail.startPoint.x - sr, y: trail.startPoint.y - sr, width: sr * 2, height: sr * 2))
            }

            // Live current finger ring
            let ringColor = trail.isLongPressActive ? UIColor.systemYellow : UIColor.white
            ctx.setStrokeColor(ringColor.withAlphaComponent(0.95).cgColor)
            ctx.setLineWidth(2.2)
            let cr: CGFloat = 15.0
            ctx.strokeEllipse(in: CGRect(x: trail.currentPoint.x - cr, y: trail.currentPoint.y - cr, width: cr * 2, height: cr * 2))

            if config.showLiveTouchCoordinates {
                let label = "P\(trail.pointerId) (\(trail.androidCoords.0),\(trail.androidCoords.1))" as NSString
                let attrs: [NSAttributedString.Key: Any] = [
                    .font: UIFont.monospacedSystemFont(ofSize: 10, weight: .bold),
                    .foregroundColor: UIColor.white
                ]
                let textSize = label.size(withAttributes: attrs)
                let boxX = max(4, min(bounds.width - textSize.width - 14, trail.currentPoint.x - textSize.width / 2 - 4))
                let boxY = max(4, trail.currentPoint.y - 34)
                let bgRect = CGRect(x: boxX, y: boxY, width: textSize.width + 8, height: textSize.height + 4)
                let path = UIBezierPath(roundedRect: bgRect, cornerRadius: 5)
                UIColor.black.withAlphaComponent(0.72).setFill()
                path.fill()
                label.draw(at: CGPoint(x: boxX + 4, y: boxY + 2), withAttributes: attrs)
            }
        }
    }
}

/// Native multi-touch overlay for Android remote control (Requirement ③ & ⑧):
/// - Unified `VideoViewportTransform` shared identically with Metal renderer & DisplayLayer
/// - Supports Game Mode adjustable edge zone, sensitivity, single/multi-touch, swipe-down Back, long-press drag & palm rejection
/// - Optional non-blocking `TouchVisualizerOverlayView` (start, live coords, trail, end)
/// - Releases ALL active pointers cleanly on disconnect, background, rotation, aspect change, or `touchesCancelled`.
public final class TouchOverlayView: UIView {
    public weak var session: ScrcpyClient?
    public var onLetterboxTap: (() -> Void)?
    public var gameConfig: GameGestureConfig = GameGestureConfig() {
        didSet {
            isMultipleTouchEnabled = gameConfig.multiTouchEnabled
            visualizerView.config = gameConfig
        }
    }
    public var framingMode: VideoFramingMode = .aspectFit
    public var respectSafeArea: Bool = true

    private struct ActiveTouchState {
        let pointerId: UInt64
        let startViewPoint: CGPoint
        let beganUptime: TimeInterval
        var lastX: Int32
        var lastY: Int32
        var lastWidth: UInt16
        var lastHeight: UInt16
        var triggeredBackGesture: Bool
    }

    private var activeTouches = [ObjectIdentifier: ActiveTouchState]()
    private var pointerPool = TouchPointerPool()
    private var lastKnownVideoSize: CGSize = .zero
    private var lastKnownBoundsSize: CGSize = .zero
    private let visualizerView = TouchVisualizerOverlayView()

    public override init(frame: CGRect) {
        super.init(frame: frame)
        commonInit()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        commonInit()
    }

    private func commonInit() {
        isMultipleTouchEnabled = true
        isExclusiveTouch = false
        backgroundColor = .clear
        visualizerView.frame = bounds
        visualizerView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(visualizerView)
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        visualizerView.frame = bounds
        if lastKnownBoundsSize != .zero && lastKnownBoundsSize != bounds.size {
            // Orientation or viewport resize -> release all active pointers cleanly!
            releaseAllActivePointers()
        }
        lastKnownBoundsSize = bounds.size
    }

    public override func willMove(toWindow newWindow: UIWindow?) {
        if newWindow == nil {
            releaseAllActivePointers()
        }
        super.willMove(toWindow: newWindow)
    }

    /// Detects Android orientation / resolution changes and cleanly releases any stale fingers.
    public func syncVideoDimensions(_ newSize: CGSize?) {
        let resolved = newSize ?? .zero
        if lastKnownVideoSize != .zero && resolved != lastKnownVideoSize {
            releaseAllActivePointers()
        }
        lastKnownVideoSize = resolved
    }

    /// Explicitly releases all currently held pointers on Android (called on disconnect, background, rotation, or aspect switch).
    public func releaseAllActivePointers() {
        guard !activeTouches.isEmpty else {
            visualizerView.activeTrails.removeAll()
            return
        }
        let snapshot = Array(activeTouches.values)
        activeTouches.removeAll()
        _ = pointerPool.releaseAll()
        visualizerView.activeTrails.removeAll()

        guard let session else { return }
        for state in snapshot {
            session.send(controlMessage: .injectTouchEvent(
                action: .up,
                pointerId: state.pointerId,
                x: state.lastX,
                y: state.lastY,
                screenWidth: state.lastWidth,
                screenHeight: state.lastHeight,
                pressure: 0.0,
                actionButton: 0,
                buttons: 0
            ))
        }
    }

    private func activeTransform(videoSize: CGSize) -> VideoViewportTransform? {
        let safeRect = bounds.inset(by: safeAreaInsets)
        return VideoViewportTransform.compute(
            viewBounds: bounds,
            safeAreaInsets: safeRect,
            videoSize: videoSize,
            framingMode: framingMode,
            respectSafeArea: respectSafeArea
        )
    }

    private func sendTouchEvent(for touch: UITouch, action: AndroidMotionEventAction) {
        guard let session,
              !session.privacyManager.isPreviewAndRecordingPausedForPrivacy,
              let videoSize = session.videoDimensions,
              let transform = activeTransform(videoSize: videoSize) else {
            return
        }

        let dispatchStart = ProcessInfo.processInfo.systemUptime
        let key = ObjectIdentifier(touch)
        let rawPoint = touch.location(in: self)

        let mapped: (x: Int32, y: Int32, width: UInt16, height: UInt16)
        let pointerId: UInt64

        if action == .down {
            if !gameConfig.multiTouchEnabled && !activeTouches.isEmpty {
                return
            }
            if !transform.visibleClipRect.contains(rawPoint) {
                onLetterboxTap?()
                return
            }
            if gameConfig.shouldRejectAsAccidentalEdgeTouch(rawPoint, in: transform.visibleClipRect) {
                return
            }
            guard let m = transform.mapViewPointToVideo(rawPoint, ignoreOutsideVisibleRect: true),
                  let acquired = pointerPool.acquire() else {
                return
            }
            pointerId = acquired
            mapped = m
            activeTouches[key] = ActiveTouchState(
                pointerId: pointerId,
                startViewPoint: rawPoint,
                beganUptime: dispatchStart,
                lastX: m.x,
                lastY: m.y,
                lastWidth: m.width,
                lastHeight: m.height,
                triggeredBackGesture: false
            )
            if gameConfig.showTouchVisualizer {
                visualizerView.activeTrails[pointerId] = TouchVisualizerOverlayView.TrailSnapshot(
                    pointerId: pointerId,
                    startPoint: rawPoint,
                    currentPoint: rawPoint,
                    androidCoords: (m.x, m.y),
                    points: [rawPoint],
                    isLongPressActive: false
                )
            }
        } else {
            guard var existing = activeTouches[key] else { return }
            pointerId = existing.pointerId

            // Check optional Swipe-Down Back gesture (Requirement ③)
            if action == .move, !existing.triggeredBackGesture,
               gameConfig.qualifiesAsSwipeDownBack(startPoint: existing.startViewPoint, currentPoint: rawPoint, in: transform.visibleClipRect) {
                existing.triggeredBackGesture = true
                activeTouches[key] = existing
                // Cancel ongoing pointer cleanly and trigger Android Back
                session.send(controlMessage: .injectTouchEvent(
                    action: .up,
                    pointerId: pointerId,
                    x: existing.lastX,
                    y: existing.lastY,
                    screenWidth: existing.lastWidth,
                    screenHeight: existing.lastHeight,
                    pressure: 0.0
                ))
                session.pressBack()
                activeTouches.removeValue(forKey: key)
                pointerPool.release(pointerId)
                visualizerView.activeTrails.removeValue(forKey: pointerId)
                return
            }

            // Apply configurable sensitivity scaling around touch start in Game Mode
            var effectivePoint = rawPoint
            if gameConfig.isGameModeEnabled && abs(gameConfig.touchSensitivity - 1.0) > 0.01 {
                let sens = CGFloat(max(0.5, min(2.0, gameConfig.touchSensitivity)))
                effectivePoint = CGPoint(
                    x: existing.startViewPoint.x + (rawPoint.x - existing.startViewPoint.x) * sens,
                    y: existing.startViewPoint.y + (rawPoint.y - existing.startViewPoint.y) * sens
                )
            }

            if let m = transform.mapViewPointToVideo(effectivePoint, ignoreOutsideVisibleRect: false) {
                mapped = m
                existing.lastX = m.x
                existing.lastY = m.y
                existing.lastWidth = m.width
                existing.lastHeight = m.height
                activeTouches[key] = existing
            } else {
                mapped = (existing.lastX, existing.lastY, existing.lastWidth, existing.lastHeight)
            }

            if gameConfig.showTouchVisualizer, var trail = visualizerView.activeTrails[pointerId] {
                trail.currentPoint = rawPoint
                trail.androidCoords = (mapped.x, mapped.y)
                trail.points.append(rawPoint)
                if trail.points.count > 64 {
                    trail.points.removeFirst(trail.points.count - 64)
                }
                let heldMs = (dispatchStart - existing.beganUptime) * 1000.0
                trail.isLongPressActive = gameConfig.longPressDragEnabled && heldMs >= gameConfig.longPressThresholdMs
                visualizerView.activeTrails[pointerId] = trail
            }
        }

        // Convert iOS cancelled touches to ACTION_UP so Android never leaves a stuck pointer
        let effectiveAction: AndroidMotionEventAction = (action == .cancel) ? .up : action
        let isReleasing = (effectiveAction == .up)
        let pressure: Float
        if isReleasing {
            pressure = 0.0
        } else if touch.maximumPossibleForce > 0 && touch.force > 0 {
            pressure = Float(min(1.0, touch.force / touch.maximumPossibleForce))
        } else {
            pressure = 1.0
        }

        session.send(controlMessage: .injectTouchEvent(
            action: effectiveAction,
            pointerId: pointerId,
            x: mapped.x,
            y: mapped.y,
            screenWidth: mapped.width,
            screenHeight: mapped.height,
            pressure: pressure,
            actionButton: 0,
            buttons: 0
        ))

        let dispatchMs = (ProcessInfo.processInfo.systemUptime - dispatchStart) * 1000.0
        session.decoder.telemetry.recordTouchDispatchLatencyMs(dispatchMs)

        if isReleasing {
            activeTouches.removeValue(forKey: key)
            pointerPool.release(pointerId)
            visualizerView.activeTrails.removeValue(forKey: pointerId)
            if gameConfig.showTouchVisualizer && gameConfig.showTouchEndPoint {
                visualizerView.endedMarkers.append(
                    TouchVisualizerOverlayView.EndedMarker(
                        point: rawPoint,
                        androidCoords: (mapped.x, mapped.y),
                        endedAt: ProcessInfo.processInfo.systemUptime
                    )
                )
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.95) { [weak visualizerView] in
                    visualizerView?.setNeedsDisplay()
                }
            }
        }
    }

    public override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { sendTouchEvent(for: touch, action: .down) }
    }

    public override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { sendTouchEvent(for: touch, action: .move) }
    }

    public override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { sendTouchEvent(for: touch, action: .up) }
    }

    public override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        for touch in touches { sendTouchEvent(for: touch, action: .cancel) }
    }
}

public struct TouchOverlayRepresentable: UIViewRepresentable {
    @ObservedObject public var session: ScrcpyClient
    public var gameConfig: GameGestureConfig
    public var onLetterboxTap: (() -> Void)?

    public init(
        session: ScrcpyClient,
        gameConfig: GameGestureConfig = GameGestureConfig(),
        onLetterboxTap: (() -> Void)? = nil
    ) {
        self.session = session
        self.gameConfig = gameConfig
        self.onLetterboxTap = onLetterboxTap
    }

    public func makeUIView(context: Context) -> TouchOverlayView {
        let view = TouchOverlayView()
        view.session = session
        view.gameConfig = gameConfig
        view.framingMode = session.aspectManager.framingMode
        view.respectSafeArea = session.aspectManager.respectSafeAreaForDynamicIsland
        view.onLetterboxTap = onLetterboxTap
        session.onReleaseAllTouches = { [weak view] in
            view?.releaseAllActivePointers()
        }
        return view
    }

    public func updateUIView(_ uiView: TouchOverlayView, context: Context) {
        uiView.session = session
        uiView.gameConfig = gameConfig
        uiView.framingMode = session.aspectManager.framingMode
        uiView.respectSafeArea = session.aspectManager.respectSafeAreaForDynamicIsland
        uiView.onLetterboxTap = onLetterboxTap
        uiView.syncVideoDimensions(session.videoDimensions)
    }

    public static func dismantleUIView(_ uiView: TouchOverlayView, coordinator: ()) {
        uiView.releaseAllActivePointers()
    }
}

/// Defers iOS screen-edge gestures selectively (respects essential iOS Home/Control Center escape gestures).
public struct SystemEdgeGestureDeferralView: UIViewControllerRepresentable {
    public var deferAllEdges: Bool

    public init(deferAllEdges: Bool = false) {
        self.deferAllEdges = deferAllEdges
    }

    public func makeUIViewController(context: Context) -> EdgeDeferringViewController {
        let vc = EdgeDeferringViewController()
        vc.deferAllEdges = deferAllEdges
        return vc
    }

    public func updateUIViewController(_ uiViewController: EdgeDeferringViewController, context: Context) {
        uiViewController.deferAllEdges = deferAllEdges
        uiViewController.setNeedsUpdateOfScreenEdgesDeferringSystemGestures()
    }

    public final class EdgeDeferringViewController: UIViewController {
        var deferAllEdges: Bool = false
        public override var preferredScreenEdgesDeferringSystemGestures: UIRectEdge {
            // Game mode defers left/right/bottom first swipe so quick flicks don't exit app;
            // top edge stays natural so iOS Notification/Control Center remains cleanly reachable!
            deferAllEdges ? [.left, .right, .bottom] : [.bottom]
        }
    }
}
#endif
