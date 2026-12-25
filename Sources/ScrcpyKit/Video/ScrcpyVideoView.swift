import SwiftUI
import AVFoundation

/// Concurrency-safe wrapper for passing immutable `CMSampleBuffer` references across actor/queue boundaries
/// cleanly under Swift 6.3+ strict concurrency checking.
private struct UncheckedSampleBufferBox: @unchecked Sendable {
    let buffer: CMSampleBuffer
}

#if canImport(UIKit)
import UIKit

/// Direct `AVSampleBufferDisplayLayer` host with:
/// - Two-tier stall recovery (transient drop vs sustained >= 1.5s flush + rate-limited IDR reset)
/// - Unified `VideoViewportTransform` framing (non-stretching aspectFit / aspectFill / custom ratio + Dynamic Island safe area)
/// - Privacy pause masking (hides layer immediately on Android `FLAG_SECURE` / DRM detection)
/// - Lightweight `CADisplayLink` exclusively for ProMotion `preferredFrameRateRange` hint & live Hz probe.
public final class UIVideoSampleBufferView: UIView {
    public override class var layerClass: AnyClass {
        AVSampleBufferDisplayLayer.self
    }

    public var sampleBufferDisplayLayer: AVSampleBufferDisplayLayer {
        layer as! AVSampleBufferDisplayLayer
    }

    public var videoSize: CGSize = .zero
    public var framingMode: VideoFramingMode = .aspectFit {
        didSet { updateVideoGravity() }
    }
    public var isPrivacyPaused: Bool = false {
        didSet {
            sampleBufferDisplayLayer.isHidden = isPrivacyPaused
            if isPrivacyPaused {
                sampleBufferDisplayLayer.flush()
            }
        }
    }
    public weak var telemetry: StreamTelemetryCollector?
    public var onSustainedStall: (() -> Void)?

    private final class DisplayLinkHolder: @unchecked Sendable {
        var link: CADisplayLink?
        deinit { link?.invalidate() }
    }
    private let displayLinkHolder = DisplayLinkHolder()
    private var targetFps: Int = 60
    private var stallStartUptime: TimeInterval = 0
    private var lastEnqueuedSeqId: UInt64 = 0
    private var lastTickObservedSeqId: UInt64 = 0

    public override init(frame: CGRect) {
        super.init(frame: frame)
        setupLayer()
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupLayer()
    }

    private func setupLayer() {
        sampleBufferDisplayLayer.videoGravity = .resizeAspect
        backgroundColor = .black
        clipsToBounds = true
    }

    private func updateVideoGravity() {
        switch framingMode {
        case .aspectFit:
            sampleBufferDisplayLayer.videoGravity = .resizeAspect
        case .aspectFill, .custom16x9, .custom19_5x9, .custom21x9, .custom4x3:
            sampleBufferDisplayLayer.videoGravity = .resizeAspectFill
        }
    }

    public override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            startDisplayLink()
        } else {
            stopDisplayLink()
        }
    }

    public func updateTargetFps(_ fps: Int) {
        self.targetFps = max(30, fps)
        applyPreferredFrameRateRange()
    }

    private func startDisplayLink() {
        stopDisplayLink()
        let link = CADisplayLink(target: self, selector: #selector(onProMotionProbeTick(_:)))
        displayLinkHolder.link = link
        applyPreferredFrameRateRange()
        link.add(to: .main, forMode: .common)
    }

    public func stopDisplayLink() {
        displayLinkHolder.link?.invalidate()
        displayLinkHolder.link = nil
    }

    private func applyPreferredFrameRateRange() {
        guard let link = displayLinkHolder.link else { return }
        let screenMax = window?.windowScene?.screen.maximumFramesPerSecond
            ?? window?.screen.maximumFramesPerSecond
            ?? UIScreen.main.maximumFramesPerSecond
        let cappedMax = Float(min(max(30, targetFps), max(60, screenMax)))
        let minRate: Float = cappedMax >= 120 ? 80 : min(60, cappedMax)
        link.preferredFrameRateRange = CAFrameRateRange(
            minimum: minRate,
            maximum: cappedMax,
            preferred: cappedMax
        )
    }

    @objc private func onProMotionProbeTick(_ link: CADisplayLink) {
        let dt = link.targetTimestamp - link.timestamp
        if dt > 0.001 && dt < 0.25 {
            telemetry?.updateMeasuredDisplayRefreshHz(1.0 / dt)
        }
        if lastEnqueuedSeqId == lastTickObservedSeqId {
            telemetry?.recordRepeatedVsyncTick()
        } else {
            lastTickObservedSeqId = lastEnqueuedSeqId
        }
    }

    /// Enqueues a sample buffer with two-tier stall recovery.
    public func enqueue(_ sampleBuffer: CMSampleBuffer, sequenceId: UInt64) {
        guard !isPrivacyPaused else { return }
        let now = ProcessInfo.processInfo.systemUptime

        if sampleBufferDisplayLayer.status == .failed {
            sampleBufferDisplayLayer.flush()
            stallStartUptime = 0
            telemetry?.recordDecoderDrop()
            onSustainedStall?()
            return
        }

        if !sampleBufferDisplayLayer.isReadyForMoreMediaData {
            if stallStartUptime == 0 {
                stallStartUptime = now
            }
            telemetry?.recordDecoderDrop()
            if now - stallStartUptime >= 1.5 {
                sampleBufferDisplayLayer.flush()
                stallStartUptime = 0
                onSustainedStall?()
            }
            return
        }

        stallStartUptime = 0
        sampleBufferDisplayLayer.enqueue(sampleBuffer)
        lastEnqueuedSeqId = sequenceId
        telemetry?.recordUniqueFramePresented(sequenceId: sequenceId, isGenerated: false)
    }

    public func flushForBackground() {
        sampleBufferDisplayLayer.flush()
        stallStartUptime = 0
    }
}

/// Container switching cleanly between `AVSampleBufferDisplayLayer` and `MetalVideoView` (`VTDecompressionSession`).
/// Synchronizes unified `VideoViewportTransform` framing, Dynamic Island safe-area respect, and privacy masking.
public final class ScrcpyRenderContainerView: UIView {
    private var sampleBufferView: UIVideoSampleBufferView?
    #if canImport(Metal)
    private var metalView: MetalVideoView?
    #endif
    private var activeBackend: ScrcpyRenderBackend = .videoToolboxMetal
    private var currentVideoSize: CGSize = .zero
    private var currentFramingMode: VideoFramingMode = .aspectFit
    private var currentRespectSafeArea: Bool = true
    private var currentMirrorHorizontal: Bool = false

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .black
        clipsToBounds = true
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        backgroundColor = .black
        clipsToBounds = true
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        applySubViewGeometry()
    }

    private func applySubViewGeometry() {
        #if canImport(Metal)
        metalView?.frame = bounds
        #endif
        guard let sbView = sampleBufferView else { return }
        let safeRect = bounds.inset(by: safeAreaInsets)
        sbView.transform = .identity
        if let transform = VideoViewportTransform.compute(
            viewBounds: bounds,
            safeAreaInsets: safeRect,
            videoSize: currentVideoSize.width > 0 ? currentVideoSize : bounds.size,
            framingMode: currentFramingMode,
            respectSafeArea: currentRespectSafeArea
        ) {
            sbView.frame = transform.visibleClipRect
        } else {
            sbView.frame = currentRespectSafeArea ? safeRect : bounds
        }
        sbView.transform = currentMirrorHorizontal ? CGAffineTransform(scaleX: -1, y: 1) : .identity
    }

    public func configure(backend: ScrcpyRenderBackend, session: ScrcpyClient) {
        activeBackend = backend
        sampleBufferView?.stopDisplayLink()
        sampleBufferView?.removeFromSuperview()
        sampleBufferView = nil
        #if canImport(Metal)
        metalView?.stopDisplayLink()
        metalView?.removeFromSuperview()
        metalView = nil
        #endif

        switch backend {
        case .sampleBufferLayer:
            let view = UIVideoSampleBufferView(frame: bounds)
            view.telemetry = session.decoder.telemetry
            view.framingMode = session.aspectManager.framingMode
            view.isPrivacyPaused = session.privacyManager.isPreviewAndRecordingPausedForPrivacy
            view.updateTargetFps(session.effectiveTargetFps)
            view.onSustainedStall = { [weak session] in
                Task { @MainActor [weak session] in
                    session?.requestVideoReset(reason: "显示层持续背压/异常，触发自动 IDR 恢复")
                }
            }
            addSubview(view)
            self.sampleBufferView = view
            applySubViewGeometry()

            session.decoder.onPixelBufferDecoded = nil
            session.decoder.onSampleBufferDecoded = { [weak view] buffer, seqId in
                let boxed = UncheckedSampleBufferBox(buffer: buffer)
                DispatchQueue.main.async { [weak view] in
                    view?.enqueue(boxed.buffer, sequenceId: seqId)
                }
            }

        case .videoToolboxMetal:
            #if canImport(Metal)
            let view = MetalVideoView(frame: bounds)
            view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            view.telemetry = session.decoder.telemetry
            view.framingMode = session.aspectManager.framingMode
            view.respectSafeArea = session.aspectManager.respectSafeAreaForDynamicIsland
            view.isPrivacyPaused = session.privacyManager.isPreviewAndRecordingPausedForPrivacy
            view.mirrorHorizontal = currentMirrorHorizontal
            view.updateTargetFps(session.effectiveTargetFps)
            addSubview(view)
            self.metalView = view

            session.decoder.onSampleBufferDecoded = nil
            let slot = view.frameSlot
            let telemetry = session.decoder.telemetry
            session.decoder.onPixelBufferDecoded = { frame in
                let result = slot.deposit(frame)
                telemetry.updateQueueDepth(result.pendingCount)
                if result.superseded {
                    telemetry.recordSupersededDrop()
                }
            }
            #else
            configure(backend: .sampleBufferLayer, session: session)
            #endif
        }
    }

    public func updateLayoutAndRate(
        videoSize: CGSize?,
        targetFps: Int,
        framingMode: VideoFramingMode,
        respectSafeArea: Bool,
        isPrivacyPaused: Bool,
        mirrorHorizontal: Bool = false
    ) {
        if let size = videoSize {
            currentVideoSize = size
            sampleBufferView?.videoSize = size
            #if canImport(Metal)
            metalView?.videoSize = size
            #endif
        }
        currentFramingMode = framingMode
        currentRespectSafeArea = respectSafeArea
        currentMirrorHorizontal = mirrorHorizontal

        sampleBufferView?.framingMode = framingMode
        sampleBufferView?.isPrivacyPaused = isPrivacyPaused
        sampleBufferView?.updateTargetFps(targetFps)
        #if canImport(Metal)
        metalView?.framingMode = framingMode
        metalView?.respectSafeArea = respectSafeArea
        metalView?.isPrivacyPaused = isPrivacyPaused
        metalView?.mirrorHorizontal = mirrorHorizontal
        metalView?.updateTargetFps(targetFps)
        #endif
        applySubViewGeometry()
    }
}

public struct ScrcpyVideoView: UIViewRepresentable {
    @ObservedObject public var session: ScrcpyClient
    public var mirrorHorizontal: Bool
    public var overrideFramingMode: VideoFramingMode?
    public var overrideRespectSafeArea: Bool?

    public init(
        session: ScrcpyClient,
        mirrorHorizontal: Bool = false,
        overrideFramingMode: VideoFramingMode? = nil,
        overrideRespectSafeArea: Bool? = nil
    ) {
        self.session = session
        self.mirrorHorizontal = mirrorHorizontal
        self.overrideFramingMode = overrideFramingMode
        self.overrideRespectSafeArea = overrideRespectSafeArea
    }

    public func makeUIView(context: Context) -> ScrcpyRenderContainerView {
        let container = ScrcpyRenderContainerView()
        context.coordinator.configuredBackend = session.renderBackend
        context.coordinator.configuredSessionId = ObjectIdentifier(session.decoder)
        container.configure(backend: session.renderBackend, session: session)
        return container
    }

    public func updateUIView(_ uiView: ScrcpyRenderContainerView, context: Context) {
        let currentDecoderId = ObjectIdentifier(session.decoder)
        if context.coordinator.configuredBackend != session.renderBackend ||
           context.coordinator.configuredSessionId != currentDecoderId {
            context.coordinator.configuredBackend = session.renderBackend
            context.coordinator.configuredSessionId = currentDecoderId
            uiView.configure(backend: session.renderBackend, session: session)
        }
        uiView.updateLayoutAndRate(
            videoSize: session.videoDimensions,
            targetFps: session.effectiveTargetFps,
            framingMode: overrideFramingMode ?? session.aspectManager.framingMode,
            respectSafeArea: overrideRespectSafeArea ?? session.aspectManager.respectSafeAreaForDynamicIsland,
            isPrivacyPaused: session.privacyManager.isPreviewAndRecordingPausedForPrivacy,
            mirrorHorizontal: mirrorHorizontal
        )
    }

    public func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    public final class Coordinator {
        var configuredBackend: ScrcpyRenderBackend?
        var configuredSessionId: ObjectIdentifier?
    }
}
#elseif canImport(AppKit)
import AppKit

public final class NSVideoSampleBufferView: NSView {
    public let sampleBufferDisplayLayer = AVSampleBufferDisplayLayer()
    public var videoSize: CGSize = .zero
    public weak var telemetry: StreamTelemetryCollector?

    public override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer = sampleBufferDisplayLayer
        sampleBufferDisplayLayer.videoGravity = .resizeAspect
    }

    public required init?(coder: NSCoder) {
        super.init(coder: coder)
        wantsLayer = true
        layer = sampleBufferDisplayLayer
        sampleBufferDisplayLayer.videoGravity = .resizeAspect
    }

    public func enqueue(_ sampleBuffer: CMSampleBuffer, sequenceId: UInt64) {
        if sampleBufferDisplayLayer.status == .failed {
            sampleBufferDisplayLayer.flush()
        }
        sampleBufferDisplayLayer.enqueue(sampleBuffer)
        telemetry?.recordUniqueFramePresented(sequenceId: sequenceId, isGenerated: false)
    }
}

public struct ScrcpyVideoView: NSViewRepresentable {
    @ObservedObject public var session: ScrcpyClient
    public var mirrorHorizontal: Bool
    public var overrideFramingMode: VideoFramingMode?
    public var overrideRespectSafeArea: Bool?

    public init(
        session: ScrcpyClient,
        mirrorHorizontal: Bool = false,
        overrideFramingMode: VideoFramingMode? = nil,
        overrideRespectSafeArea: Bool? = nil
    ) {
        self.session = session
        self.mirrorHorizontal = mirrorHorizontal
        self.overrideFramingMode = overrideFramingMode
        self.overrideRespectSafeArea = overrideRespectSafeArea
    }

    public func makeNSView(context: Context) -> NSVideoSampleBufferView {
        let view = NSVideoSampleBufferView()
        view.telemetry = session.decoder.telemetry
        session.decoder.onSampleBufferDecoded = { [weak view] sampleBuffer, seqId in
            let boxed = UncheckedSampleBufferBox(buffer: sampleBuffer)
            DispatchQueue.main.async { [weak view] in
                view?.enqueue(boxed.buffer, sequenceId: seqId)
            }
        }
        return view
    }

    public func updateNSView(_ nsView: NSVideoSampleBufferView, context: Context) {
        if let size = session.videoDimensions {
            nsView.videoSize = size
        }
        nsView.sampleBufferDisplayLayer.setAffineTransform(
            mirrorHorizontal ? CGAffineTransform(scaleX: -1, y: 1) : .identity
        )
    }
}
#endif
