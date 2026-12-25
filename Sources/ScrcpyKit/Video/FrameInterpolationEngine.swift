import Foundation
import CoreVideo
import CoreMedia
#if canImport(VideoToolbox)
import VideoToolbox
#endif
#if canImport(Metal)
import Metal
#endif

/// Runtime active interpolation backend status (honest reporting — never claims VT interpolation if fallen back!).
public enum ActiveInterpolationBackend: String, Sendable, Equatable {
    case off = "原生直通"
    case appleVTLowLatency = "Apple VT 低延迟补帧"
    case metalOpticalFlow = "Metal 光流补帧（回退）"
    case passthroughFallback = "直通回退（硬件/系统不支持或超预算）"
}

/// Requirement ⑤: Real-time low-latency frame interpolation engine supporting:
/// 1) Apple `VTFrameProcessor` + `VTLowLatencyFrameInterpolationConfiguration` (iOS 26.0+ / Xcode 26+ Apple Silicon)
/// 2) Metal GPU motion-compensated block-matching optical-flow compute shader fallback (iOS 16+ Metal devices)
/// 3) Automatic clean fallback to native passthrough when GPU/VT fails, scene cuts occur, or frame budget is exceeded.
/// Every generated frame is strictly marked so telemetry separates `generatedFps` from `decodedFps` and `receivedFps`.
public final class FrameInterpolationEngine: @unchecked Sendable {
    private let lock = NSLock()
    private var requestedMode: FrameInterpolationMode = .off
    private var activeBackendValue: ActiveInterpolationBackend = .off
    private var lastFallbackReasonValue: String?

    private var previousFrame: DecodedVideoFrame?
    private var lastWidth: Int = 0
    private var lastHeight: Int = 0
    private var consecutiveSlowFrames: Int = 0
    private var pixelBufferPool: CVPixelBufferPool?

    #if canImport(Metal)
    private let metalDevice: MTLDevice?
    private let metalQueue: MTLCommandQueue?
    private var metalTextureCache: CVMetalTextureCache?
    private var yFlowPipeline: MTLComputePipelineState?
    private var uvFlowPipeline: MTLComputePipelineState?
    #endif

    // Optional Apple iOS 26.0+ VTFrameProcessor handle stored type-erased so Xcode 16 / iOS 16–25 builds cleanly!
    private var vtProcessorBox: AnyObject?
    private var vtConfiguredWidth: Int = 0
    private var vtConfiguredHeight: Int = 0

    public var activeBackend: ActiveInterpolationBackend {
        lock.withLock { activeBackendValue }
    }

    public var lastFallbackReason: String? {
        lock.withLock { lastFallbackReasonValue }
    }

    public static var isAppleVTLowLatencyAvailableOnThisRuntime: Bool {
        #if canImport(VideoToolbox) && compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            return VTLowLatencyFrameInterpolationConfiguration.isSupported
        }
        #endif
        return false
    }

    public init() {
        #if canImport(Metal)
        let dev = MTLCreateSystemDefaultDevice()
        self.metalDevice = dev
        self.metalQueue = dev?.makeCommandQueue()
        if let dev {
            var cache: CVMetalTextureCache?
            CVMetalTextureCacheCreate(kCFAllocatorDefault, nil, dev, nil, &cache)
            self.metalTextureCache = cache
            setupMetalOpticalFlowShaders(device: dev)
        }
        #endif
    }

    public func configure(mode: FrameInterpolationMode) {
        lock.withLock {
            if requestedMode != mode {
                requestedMode = mode
                previousFrame = nil
                consecutiveSlowFrames = 0
                lastFallbackReasonValue = nil
                updateActiveBackendLocked()
            }
        }
    }

    /// Clears temporal frame history immediately on resolution change, orientation switch, aspect switch, or IDR reset.
    public func resetHistory() {
        lock.withLock {
            previousFrame = nil
            consecutiveSlowFrames = 0
        }
    }

    /// Evaluates whether an intermediate frame at phase `0.5` should be synthesized between `previousFrame` and `currentFrame`.
    /// Returns `nil` in passthrough mode, on first frame, on resolution change, or on scene cut (preventing ghosting!).
    public func produceIntermediateFrame(
        before currentFrame: DecodedVideoFrame,
        assignedSequenceId: UInt64
    ) -> DecodedVideoFrame? {
        let (mode, prev): (FrameInterpolationMode, DecodedVideoFrame?) = lock.withLock {
            let m = requestedMode
            let p = previousFrame
            if currentFrame.width != lastWidth || currentFrame.height != lastHeight {
                lastWidth = currentFrame.width
                lastHeight = currentFrame.height
                previousFrame = currentFrame
                pixelBufferPool = nil
                vtProcessorBox = nil
                vtConfiguredWidth = 0
                vtConfiguredHeight = 0
                return (m, nil)
            }
            previousFrame = currentFrame
            return (m, p)
        }

        guard mode != .off, let prev else {
            return nil
        }

        // Only interpolate when source frame interval is in the 24–75 FPS band (e.g. 60->120 FPS).
        // Skip static screens (>80 ms gap) and already-native-120 streams (<11 ms gap)!
        let dtSec = currentFrame.decodedUptime - prev.decodedUptime
        guard dtSec >= 0.011 && dtSec <= 0.080 else {
            return nil
        }

        let startTime = ProcessInfo.processInfo.systemUptime
        var outputBuffer: CVPixelBuffer?

        if mode == .appleVTLowLatency {
            if let vtBuf = synthesizeWithAppleVTIfAvailable(previous: prev, current: currentFrame) {
                outputBuffer = vtBuf
                lock.withLock { activeBackendValue = .appleVTLowLatency }
            } else {
                // Automatic graceful fallback to Metal Optical Flow
                outputBuffer = synthesizeWithMetalOpticalFlow(previous: prev, current: currentFrame)
                lock.withLock {
                    if outputBuffer != nil {
                        activeBackendValue = .metalOpticalFlow
                        if lastFallbackReasonValue == nil {
                            lastFallbackReasonValue = "当前系统/芯片不支持 Apple VT 低延迟补帧，已自动回退 Metal 光流补帧"
                        }
                    } else {
                        activeBackendValue = .passthroughFallback
                        lastFallbackReasonValue = "补帧管线不可用，已自动回退原生直通"
                    }
                }
            }
        } else if mode == .metalOpticalFlow {
            outputBuffer = synthesizeWithMetalOpticalFlow(previous: prev, current: currentFrame)
            lock.withLock {
                if outputBuffer != nil {
                    activeBackendValue = .metalOpticalFlow
                } else {
                    activeBackendValue = .passthroughFallback
                    lastFallbackReasonValue = "Metal 光流补帧失败，已自动回退原生直通"
                }
            }
        }

        let elapsedMs = (ProcessInfo.processInfo.systemUptime - startTime) * 1000.0
        if elapsedMs > 5.5 {
            let shouldDropToPassthrough: Bool = lock.withLock {
                consecutiveSlowFrames += 1
                if consecutiveSlowFrames >= 6 {
                    requestedMode = .off
                    activeBackendValue = .passthroughFallback
                    lastFallbackReasonValue = String(format: "补帧单帧耗时 %.1fms 超出高刷预算，已自动回退原生直通", elapsedMs)
                    return true
                }
                return false
            }
            if shouldDropToPassthrough {
                return nil
            }
        } else {
            lock.withLock { consecutiveSlowFrames = 0 }
        }

        guard let outBuf = outputBuffer else { return nil }
        let midPts = prev.ptsUs &+ ((currentFrame.ptsUs >= prev.ptsUs ? (currentFrame.ptsUs - prev.ptsUs) : 0) / 2)
        return DecodedVideoFrame(
            sequenceId: assignedSequenceId,
            pixelBuffer: outBuf,
            ptsUs: midPts,
            decodedUptime: ProcessInfo.processInfo.systemUptime,
            width: currentFrame.width,
            height: currentFrame.height,
            isGenerated: true
        )
    }

    private func updateActiveBackendLocked() {
        switch requestedMode {
        case .off:
            activeBackendValue = .off
        case .appleVTLowLatency:
            if Self.isAppleVTLowLatencyAvailableOnThisRuntime {
                activeBackendValue = .appleVTLowLatency
            } else {
                #if canImport(Metal)
                activeBackendValue = (yFlowPipeline != nil) ? .metalOpticalFlow : .passthroughFallback
                lastFallbackReasonValue = (yFlowPipeline != nil)
                    ? "当前 iOS 版本/芯片不支持 Apple VT 低延迟补帧（需 iOS 26+），已回退 Metal 光流"
                    : "当前设备不支持硬件补帧，已回退原生直通"
                #else
                activeBackendValue = .passthroughFallback
                #endif
            }
        case .metalOpticalFlow:
            #if canImport(Metal)
            activeBackendValue = (yFlowPipeline != nil) ? .metalOpticalFlow : .passthroughFallback
            #else
            activeBackendValue = .passthroughFallback
            #endif
        }
    }

    // MARK: - Path 1: Apple VideoToolbox VTLowLatencyFrameInterpolationConfiguration (iOS 26.0+ SDK)

    private func synthesizeWithAppleVTIfAvailable(previous: DecodedVideoFrame, current: DecodedVideoFrame) -> CVPixelBuffer? {
        #if canImport(VideoToolbox) && compiler(>=6.2)
        if #available(iOS 26.0, macOS 26.0, *) {
            guard VTLowLatencyFrameInterpolationConfiguration.isSupported else { return nil }
            guard let destBuf = allocateOutputPixelBuffer(width: current.width, height: current.height) else { return nil }

            let processor: VTFrameProcessor? = lock.withLock {
                if let existing = vtProcessorBox as? VTFrameProcessor,
                   vtConfiguredWidth == current.width,
                   vtConfiguredHeight == current.height {
                    return existing
                }
                guard let cfg = VTLowLatencyFrameInterpolationConfiguration(
                    frameWidth: current.width,
                    frameHeight: current.height,
                    numberOfInterpolatedFrames: 1
                ) else {
                    return nil
                }
                let proc = VTFrameProcessor()
                do {
                    try proc.startSession(configuration: cfg)
                    vtProcessorBox = proc
                    vtConfiguredWidth = current.width
                    vtConfiguredHeight = current.height
                    return proc
                } catch {
                    lastFallbackReasonValue = "Apple VT 低延迟补帧启动失败（\(error.localizedDescription)）"
                    return nil
                }
            }

            guard let processor else { return nil }

            let prevTime = CMTime(value: Int64(previous.ptsUs), timescale: 1_000_000)
            let currTime = CMTime(value: Int64(current.ptsUs), timescale: 1_000_000)
            let midTime = CMTime(value: Int64((previous.ptsUs + current.ptsUs) / 2), timescale: 1_000_000)

            guard let srcFrame = VTFrameProcessorFrame(buffer: current.pixelBuffer, presentationTimeStamp: currTime),
                  let prevFrame = VTFrameProcessorFrame(buffer: previous.pixelBuffer, presentationTimeStamp: prevTime),
                  let dstFrame = VTFrameProcessorFrame(buffer: destBuf, presentationTimeStamp: midTime),
                  let params = VTLowLatencyFrameInterpolationParameters(
                      sourceFrame: srcFrame,
                      previousFrame: prevFrame,
                      interpolationPhase: [0.5],
                      destinationFrames: [dstFrame]
                  ) else {
                return nil
            }

            do {
                try processor.process(parameters: params)
                return destBuf
            } catch {
                lock.withLock {
                    lastFallbackReasonValue = "Apple VT 补帧单帧异常，已降级回退"
                }
                return nil
            }
        }
        #endif
        return nil
    }

    // MARK: - Path 2: Metal GPU Motion-Compensated Optical Flow Compute Shader (iOS 16+ Fallback)

    #if canImport(Metal)
    private static let opticalFlowMetalSource = """
    #include <metal_stdlib>
    using namespace metal;

    // Lightweight local block-matching optical-flow interpolation for NV12 luma plane (phase = 0.5).
    // Includes scene-cut SAD guard: large dissimilarity falls back cleanly to latest real frame to prevent ghosting.
    kernel void interpolateNV12Luma(
        texture2d<float, access::sample> prevY [[texture(0)]],
        texture2d<float, access::sample> currY [[texture(1)]],
        texture2d<float, access::write> outY [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = outY.get_width();
        uint h = outY.get_height();
        if (gid.x >= w || gid.y >= h) return;

        constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
        float2 p = float2(gid) + 0.5;

        float bestSad = 1e9;
        float2 bestShift = float2(0.0);

        // Coarse diamond search (+/- 4 px step 2) minimizing bidirectional block SAD
        const float2 offsets[9] = {
            float2(0, 0),
            float2(-2, 0), float2(2, 0), float2(0, -2), float2(0, 2),
            float2(-4, 0), float2(4, 0), float2(0, -4), float2(0, 4)
        };

        for (int i = 0; i < 9; ++i) {
            float2 mv = offsets[i];
            float a = prevY.sample(s, p - mv * 0.5).r;
            float b = currY.sample(s, p + mv * 0.5).r;
            float a2 = prevY.sample(s, p + float2(1.0, 1.0) - mv * 0.5).r;
            float b2 = currY.sample(s, p + float2(1.0, 1.0) + mv * 0.5).r;
            float sad = abs(a - b) + abs(a2 - b2);
            if (sad < bestSad) {
                bestSad = sad;
                bestShift = mv;
            }
        }

        float prevSample = prevY.sample(s, p - bestShift * 0.5).r;
        float currSample = currY.sample(s, p + bestShift * 0.5).r;
        // Scene-cut / occlusion guard: prefer crisp current real pixel if SAD is high
        float blended = (bestSad > 0.35) ? currY.sample(s, p).r : mix(prevSample, currSample, 0.5);
        outY.write(float4(blended, 0.0, 0.0, 1.0), gid);
    }

    kernel void interpolateNV12Chroma(
        texture2d<float, access::sample> prevUV [[texture(0)]],
        texture2d<float, access::sample> currUV [[texture(1)]],
        texture2d<float, access::write> outUV [[texture(2)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        uint w = outUV.get_width();
        uint h = outUV.get_height();
        if (gid.x >= w || gid.y >= h) return;

        constexpr sampler s(coord::pixel, filter::linear, address::clamp_to_edge);
        float2 p = float2(gid) + 0.5;
        float2 a = prevUV.sample(s, p).rg;
        float2 b = currUV.sample(s, p).rg;
        float diff = abs(a.x - b.x) + abs(a.y - b.y);
        float2 blended = (diff > 0.28) ? b : mix(a, b, 0.5);
        outUV.write(float4(blended.x, blended.y, 0.0, 1.0), gid);
    }
    """

    private func setupMetalOpticalFlowShaders(device: MTLDevice) {
        do {
            let lib = try device.makeLibrary(source: Self.opticalFlowMetalSource, options: nil)
            if let fnY = lib.makeFunction(name: "interpolateNV12Luma") {
                yFlowPipeline = try device.makeComputePipelineState(function: fnY)
            }
            if let fnUV = lib.makeFunction(name: "interpolateNV12Chroma") {
                uvFlowPipeline = try device.makeComputePipelineState(function: fnUV)
            }
        } catch {
            yFlowPipeline = nil
            uvFlowPipeline = nil
        }
    }
    #endif

    private func synthesizeWithMetalOpticalFlow(previous: DecodedVideoFrame, current: DecodedVideoFrame) -> CVPixelBuffer? {
        #if canImport(Metal)
        guard let queue = metalQueue,
              let cache = metalTextureCache,
              let yPipe = yFlowPipeline,
              let uvPipe = uvFlowPipeline,
              let destBuf = allocateOutputPixelBuffer(width: current.width, height: current.height) else {
            return nil
        }

        guard let prevY = makeTexture(cache: cache, pixelBuffer: previous.pixelBuffer, format: .r8Unorm, plane: 0),
              let currY = makeTexture(cache: cache, pixelBuffer: current.pixelBuffer, format: .r8Unorm, plane: 0),
              let outY = makeTexture(cache: cache, pixelBuffer: destBuf, format: .r8Unorm, plane: 0),
              let prevUV = makeTexture(cache: cache, pixelBuffer: previous.pixelBuffer, format: .rg8Unorm, plane: 1),
              let currUV = makeTexture(cache: cache, pixelBuffer: current.pixelBuffer, format: .rg8Unorm, plane: 1),
              let outUV = makeTexture(cache: cache, pixelBuffer: destBuf, format: .rg8Unorm, plane: 1),
              let cmd = queue.makeCommandBuffer(),
              let enc = cmd.makeComputeCommandEncoder() else {
            return nil
        }

        let tgSize = MTLSize(width: 16, height: 16, depth: 1)

        enc.setComputePipelineState(yPipe)
        enc.setTexture(prevY.tex, index: 0)
        enc.setTexture(currY.tex, index: 1)
        enc.setTexture(outY.tex, index: 2)
        let yGrid = MTLSize(
            width: (outY.tex.width + 15) / 16,
            height: (outY.tex.height + 15) / 16,
            depth: 1
        )
        enc.dispatchThreadgroups(yGrid, threadsPerThreadgroup: tgSize)

        enc.setComputePipelineState(uvPipe)
        enc.setTexture(prevUV.tex, index: 0)
        enc.setTexture(currUV.tex, index: 1)
        enc.setTexture(outUV.tex, index: 2)
        let uvGrid = MTLSize(
            width: (outUV.tex.width + 15) / 16,
            height: (outUV.tex.height + 15) / 16,
            depth: 1
        )
        enc.dispatchThreadgroups(uvGrid, threadsPerThreadgroup: tgSize)

        enc.endEncoding()
        cmd.commit()
        cmd.waitUntilCompleted()

        _ = prevY.cv; _ = currY.cv; _ = outY.cv
        _ = prevUV.cv; _ = currUV.cv; _ = outUV.cv
        return (cmd.status == .completed) ? destBuf : nil
        #else
        return nil
        #endif
    }

    #if canImport(Metal)
    private func makeTexture(
        cache: CVMetalTextureCache,
        pixelBuffer: CVPixelBuffer,
        format: MTLPixelFormat,
        plane: Int
    ) -> (cv: CVMetalTexture, tex: MTLTexture)? {
        let w = CVPixelBufferGetWidthOfPlane(pixelBuffer, plane)
        let h = CVPixelBufferGetHeightOfPlane(pixelBuffer, plane)
        var cvTex: CVMetalTexture?
        let status = CVMetalTextureCacheCreateTextureFromImage(
            kCFAllocatorDefault, cache, pixelBuffer, nil, format, w, h, plane, &cvTex
        )
        guard status == kCVReturnSuccess, let cv = cvTex, let tex = CVMetalTextureGetTexture(cv) else {
            return nil
        }
        return (cv, tex)
    }
    #endif

    private func allocateOutputPixelBuffer(width: Int, height: Int) -> CVPixelBuffer? {
        let pool: CVPixelBufferPool? = lock.withLock {
            if let existing = pixelBufferPool, lastWidth == width, lastHeight == height {
                return existing
            }
            let attrs: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferMetalCompatibilityKey as String: true,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var newPool: CVPixelBufferPool?
            CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool)
            pixelBufferPool = newPool
            return newPool
        }
        guard let pool else { return nil }
        var pb: CVPixelBuffer?
        let status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pb)
        return (status == kCVReturnSuccess) ? pb : nil
    }
}
