#if canImport(UIKit) && canImport(Metal)
import UIKit
import Metal
import QuartzCore
import CoreVideo
import AVFoundation
import os

/// Thread-safe ultra-low-latency frame slot:
/// - In native passthrough mode (`isGenerated == false`), behaves strictly as a depth-1 latest-real-frame slot (0 extra frame delay).
/// - When low-latency interpolation emits a `(generatedMid, real)` pair, holds 1 pending intermediate + 1 pending real frame
///   so consecutive 120Hz ProMotion VSync ticks present `[generatedMid -> real]` smoothly; any newer real frame supersedes stale slots immediately.
public final class LatestFrameSlot: @unchecked Sendable {
    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var pendingGeneratedFrame: DecodedVideoFrame?
    private var pendingRealFrame: DecodedVideoFrame?
    private var lastPresentedSequenceId: UInt64 = 0

    public init() {
        self.lock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.lock.initialize(to: os_unfair_lock())
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    /// Deposits a decoded or interpolated frame; returns `(superseded: Bool, pendingCount: Int)`.
    @discardableResult
    public func deposit(_ frame: DecodedVideoFrame) -> (superseded: Bool, pendingCount: Int) {
        var superseded = false
        var depth = 0
        os_unfair_lock_lock(lock)
        if frame.isGenerated {
            if pendingGeneratedFrame != nil {
                superseded = true
            }
            pendingGeneratedFrame = frame
        } else {
            if pendingRealFrame != nil {
                superseded = true
                // A newer real frame supersedes any unshown older intermediate frame too
                if let oldGen = pendingGeneratedFrame, oldGen.sequenceId < frame.sequenceId - 1 {
                    pendingGeneratedFrame = nil
                }
            }
            pendingRealFrame = frame
        }
        depth = (pendingGeneratedFrame != nil ? 1 : 0) + (pendingRealFrame != nil ? 1 : 0)
        os_unfair_lock_unlock(lock)
        return (superseded, depth)
    }

    /// Pops the next strictly newer frame (presenting the intermediate frame first if paired with the latest real frame).
    public func takeNewerFrame() -> (frame: DecodedVideoFrame?, remainingDepth: Int) {
        var result: DecodedVideoFrame?
        var remaining = 0
        os_unfair_lock_lock(lock)
        if let gen = pendingGeneratedFrame, gen.sequenceId > lastPresentedSequenceId {
            result = gen
            pendingGeneratedFrame = nil
            lastPresentedSequenceId = gen.sequenceId
        } else if let real = pendingRealFrame, real.sequenceId > lastPresentedSequenceId {
            result = real
            pendingRealFrame = nil
            lastPresentedSequenceId = real.sequenceId
        }
        remaining = (pendingGeneratedFrame != nil ? 1 : 0) + (pendingRealFrame != nil ? 1 : 0)
        os_unfair_lock_unlock(lock)
        return (result, remaining)
    }

    public func reset() {
        os_unfair_lock_lock(lock)
        pendingGeneratedFrame = nil
        pendingRealFrame = nil
        lastPresentedSequenceId = 0
        os_unfair_lock_unlock(lock)
    }
}

/// Ultra-low-latency ProMotion-aware Metal NV12 renderer unified with `VideoViewportTransform`.
/// - Drives `CADisplayLink` with `preferredFrameRateRange` matching screen hardware max (never pads static screens).
/// - Uses the EXACT same `VideoViewportTransform` (scale, NDC center offset, UV crop) as `TouchCoordinateMapper` — ZERO stretching!
/// - Measures real GPU render latency, real effective display refresh Hz, and separates repeated VSync ticks from unique presented frames.
public final class MetalVideoView: UIView {
    public override class var layerClass: AnyClass {
        CAMetalLayer.self
    }

    public var metalLayer: CAMetalLayer {
        layer as! CAMetalLayer
    }

    public nonisolated let frameSlot = LatestFrameSlot()

    private let device: MTLDevice?
    private let commandQueue: MTLCommandQueue?
    private var pipelineState: MTLRenderPipelineState?
    private var textureCache: CVMetalTextureCache?

    private final class DisplayLinkHolder: @unchecked Sendable {
        var link: CADisplayLink?
        deinit { link?.invalidate() }
    }
    private let displayLinkHolder = DisplayLinkHolder()
    private var targetFps: Int = 60
    public var videoSize: CGSize = .zero
    public var framingMode: VideoFramingMode = .aspectFit
    public var respectSafeArea: Bool = true
    public var isPrivacyPaused: Bool = false
    public var mirrorHorizontal: Bool = false
    public weak var telemetry: StreamTelemetryCollector?

    private struct ViewportUniforms {
        var scale: SIMD2<Float>
        var offset: SIMD2<Float>
        var uvOrigin: SIMD2<Float>
        var uvSize: SIMD2<Float>
    }

    private static let shaderSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct VertexOut {
        float4 position [[position]];
        float2 texCoord;
    };

    struct ViewportUniforms {
        float2 scale;
        float2 offset;
        float2 uvOrigin;
        float2 uvSize;
    };

    vertex VertexOut scrcpyVertex(uint vid [[vertex_id]], constant ViewportUniforms &u [[buffer(0)]]) {
        const float2 positions[4] = {
            float2(-1.0, -1.0),
            float2( 1.0, -1.0),
            float2(-1.0,  1.0),
            float2( 1.0,  1.0)
        };
        const float2 baseUV[4] = {
            float2(0.0, 1.0),
            float2(1.0, 1.0),
            float2(0.0, 0.0),
            float2(1.0, 0.0)
        };
        VertexOut out;
        out.position = float4(positions[vid] * u.scale + u.offset, 0.0, 1.0);
        out.texCoord = u.uvOrigin + baseUV[vid] * u.uvSize;
        return out;
    }

    fragment float4 scrcpyNV12Fragment(
        VertexOut in [[stage_in]],
        texture2d<float> yTex [[texture(0)]],
        texture2d<float> uvTex [[texture(1)]]
    ) {
        constexpr sampler s(mag_filter::linear, min_filter::linear, address::clamp_to_edge);
        float y = yTex.sample(s, in.texCoord).r;
        float2 cbcr = uvTex.sample(s, in.texCoord).rg - float2(0.5, 0.5);

        // BT.709 video-range NV12 -> RGB conversion
        float yScaled = (y - (16.0 / 255.0)) * (255.0 / 219.0);
        float r = yScaled + 1.5748 * cbcr.y;
        float g = yScaled - 0.1873 * cbcr.x - 0.4681 * cbcr.y;
        float b = yScaled + 1.8556 * cbcr.x;
        return float4(saturate(float3(r, g, b)), 1.0);
    }
    """

    public override init(frame: CGRect) {
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = device?.makeCommandQueue()
        super.init(frame: frame)
        setupMetal()
    }

    public required init?(coder: NSCoder) {
        self.device = MTLCreateSystemDefaultDevice()
        self.commandQueue = device?.makeCommandQueue()
        super.init(coder: coder)
        setupMetal()
    }

    private func setupMetal() {
        backgroundColor = .black
        guard let device else { return }

        metalLayer.device = device
        metalLayer.pixelFormat = .bgra8Unorm
        metalLayer.framebufferOnly = true
        metalLayer.presentsWithTransaction = false
        metalLayer.maximumDrawableCount = 3

        var cache: CVMetalTextureCache?
        CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, device, nil, &cache)
        self.textureCache = cache

        do {
            let library = try device.makeLibrary(source: Self.shaderSource, options: nil)
            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = library.makeFunction(name: "scrcpyVertex")
            desc.fragmentFunction = library.makeFunction(name: "scrcpyNV12Fragment")
            desc.colorAttachments[0].pixelFormat = .bgra8Unorm
            self.pipelineState = try device.makeRenderPipelineState(descriptor: desc)
        } catch {
            print("[MetalVideoView] Pipeline creation failed: \(error)")
        }
    }

    public override func layoutSubviews() {
        super.layoutSubviews()
        let scale = window?.screen.nativeScale ?? UIScreen.main.nativeScale
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(
            width: max(1, bounds.width * scale),
            height: max(1, bounds.height * scale)
        )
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
        let link = CADisplayLink(target: self, selector: #selector(onDisplayLinkTick(_:)))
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

    @objc private func onDisplayLinkTick(_ link: CADisplayLink) {
        let dt = link.targetTimestamp - link.timestamp
        if dt > 0.001 && dt < 0.25 {
            telemetry?.updateMeasuredDisplayRefreshHz(1.0 / dt)
        }

        if isPrivacyPaused {
            renderSolidBlack()
            return
        }

        let popped = frameSlot.takeNewerFrame()
        telemetry?.updateQueueDepth(popped.remainingDepth)
        guard let frame = popped.frame else {
            // Static frame / no newer frame yet: record repeated VSync honestly without inflating presentedFps!
            telemetry?.recordRepeatedVsyncTick()
            return
        }

        render(frame: frame)
    }

    private func renderSolidBlack() {
        guard let commandQueue, let drawable = metalLayer.nextDrawable() else { return }
        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)
        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else { return }
        encoder.endEncoding()
        cmdBuf.present(drawable)
        cmdBuf.commit()
    }

    private func render(frame: DecodedVideoFrame) {
        guard let commandQueue,
              let pipelineState,
              let textureCache,
              bounds.width > 0,
              bounds.height > 0,
              let drawable = metalLayer.nextDrawable() else {
            return
        }

        let renderStart = ProcessInfo.processInfo.systemUptime
        let pixelBuffer = frame.pixelBuffer
        let yWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let yHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let uvPlaneWidth = CVPixelBufferGetWidthOfPlane(pixelBuffer, 1)
        let uvHeight = CVPixelBufferGetHeightOfPlane(pixelBuffer, 1)

        var yCVTex: CVMetalTexture?
        var uvCVTex: CVMetalTexture?

        let yStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .r8Unorm, yWidth, yHeight, 0, &yCVTex
        )
        let uvStatus = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, textureCache, pixelBuffer, nil,
            .rg8Unorm, uvPlaneWidth, uvHeight, 1, &uvCVTex
        )

        guard yStatus == kCVReturnSuccess, uvStatus == kCVReturnSuccess,
              let yCV = yCVTex, let uvCV = uvCVTex,
              let yTex = CVMetalTextureGetTexture(yCV),
              let uvTex = CVMetalTextureGetTexture(uvCV) else {
            return
        }

        let contentSize = CGSize(width: frame.width, height: frame.height)
        let safeRect = bounds.inset(by: safeAreaInsets)
        guard let transform = VideoViewportTransform.compute(
            viewBounds: bounds,
            safeAreaInsets: safeRect,
            videoSize: contentSize,
            framingMode: framingMode,
            respectSafeArea: respectSafeArea
        ) else {
            return
        }

        let uvOriginX = mirrorHorizontal ? (transform.uvOriginX + transform.uvWidth) : transform.uvOriginX
        let uvWidth = mirrorHorizontal ? -transform.uvWidth : transform.uvWidth
        var uniforms = ViewportUniforms(
            scale: SIMD2<Float>(transform.metalScaleX, transform.metalScaleY),
            offset: SIMD2<Float>(transform.metalOffsetX, transform.metalOffsetY),
            uvOrigin: SIMD2<Float>(uvOriginX, transform.uvOriginY),
            uvSize: SIMD2<Float>(uvWidth, transform.uvHeight)
        )

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].storeAction = .store
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0, green: 0, blue: 0, alpha: 1)

        guard let cmdBuf = commandQueue.makeCommandBuffer(),
              let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) else {
            return
        }

        encoder.setRenderPipelineState(pipelineState)
        encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewportUniforms>.size, index: 0)
        encoder.setFragmentTexture(yTex, index: 0)
        encoder.setFragmentTexture(uvTex, index: 1)
        encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
        encoder.endEncoding()

        let retainedY = yCV
        let retainedUV = uvCV
        let seqId = frame.sequenceId
        let isGen = frame.isGenerated
        let telemetryRef = self.telemetry

        cmdBuf.addCompletedHandler { _ in
            _ = retainedY
            _ = retainedUV
            let renderMs = max(0.0, (ProcessInfo.processInfo.systemUptime - renderStart) * 1000.0)
            telemetryRef?.recordUniqueFramePresented(
                sequenceId: seqId,
                isGenerated: isGen,
                renderLatencyMs: renderMs
            )
        }

        cmdBuf.present(drawable)
        cmdBuf.commit()
    }
}
#endif
