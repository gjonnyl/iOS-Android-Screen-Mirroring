import Foundation
import CoreMedia
import VideoToolbox
import AVFoundation

/// Decoded (or interpolated) hardware video frame carrying a monotonic sequence ID so presentation layers
/// never double-count duplicate VSync ticks as new independent frames.
public struct DecodedVideoFrame: @unchecked Sendable {
    public let sequenceId: UInt64
    public let pixelBuffer: CVPixelBuffer
    public let ptsUs: UInt64
    public let decodedUptime: TimeInterval
    public let width: Int
    public let height: Int
    public let isGenerated: Bool

    public init(
        sequenceId: UInt64,
        pixelBuffer: CVPixelBuffer,
        ptsUs: UInt64,
        decodedUptime: TimeInterval,
        width: Int,
        height: Int,
        isGenerated: Bool = false
    ) {
        self.sequenceId = sequenceId
        self.pixelBuffer = pixelBuffer
        self.ptsUs = ptsUs
        self.decodedUptime = decodedUptime
        self.width = width
        self.height = height
        self.isGenerated = isGenerated
    }
}

/// Hardware video decoder supporting BOTH:
/// 1. Direct `AVSampleBufferDisplayLayer` zero-copy submission (lowest power)
/// 2. Explicit `VTDecompressionSession` -> NV12 `CVPixelBuffer` -> optional `FrameInterpolationEngine` -> Metal presentation
/// Implements dependency-aware keyframe gating, background VT invalidation survival, H.264 SPS zero-reorder VUI patching
/// with raw-SPS safety fallback, privacy recording pause guard, and rate-limited `TYPE_RESET_VIDEO` recovery.
public final class VideoToolboxDecoder: @unchecked Sendable {
    public let codec: ScrcpyVideoCodec
    public let renderBackend: ScrcpyRenderBackend
    public let enableH264SpsReorderPatch: Bool
    public let telemetry: StreamTelemetryCollector
    public let interpolationEngine = FrameInterpolationEngine()

    public private(set) var formatDescription: CMFormatDescription?

    private let lock = NSLock()
    private var spsData: Data?
    private var rawSpsData: Data?
    private var ppsData: Data?
    private var vpsData: Data?
    private var decompressionSession: VTDecompressionSession?

    private var isBackgroundSuspended: Bool = false
    private var isRecordingPausedForPrivacyFlag: Bool = false
    private var awaitingKeyFrame: Bool = true
    private var consecutiveDecodeErrors: Int = 0
    private var lastResetRequestUptime: TimeInterval = 0
    private var nextSequenceId: UInt64 = 0

    // Backwards-compatible summary counters
    public var frameCount: Int { Int(telemetry.flushWindow().totalPresentedFrames) }
    public var currentFps: Double { telemetry.flushWindow().presentedFps }

    public var isRecordingPausedForPrivacy: Bool {
        get { lock.withLock { isRecordingPausedForPrivacyFlag } }
        set { lock.withLock { isRecordingPausedForPrivacyFlag = newValue } }
    }

    public static var isHardwareHEVCDecodeSupported: Bool {
        #if canImport(VideoToolbox)
        return VTIsHardwareDecodeSupported(kCMVideoCodecType_HEVC)
        #else
        return false
        #endif
    }

    public var onSampleBufferDecoded: (@Sendable (CMSampleBuffer, UInt64) -> Void)?
    public var onPixelBufferDecoded: (@Sendable (DecodedVideoFrame) -> Void)?
    /// Lightweight callback receiving real (non-interpolated) decoded NV12 frames for camera histogram & snapshot tools.
    public var onRealFrameForAnalysis: (@Sendable (DecodedVideoFrame) -> Void)?
    public var onDimensionsChanged: (@Sendable (Int, Int) -> Void)?
    public var onRequestVideoReset: (@Sendable (String) -> Void)?
    private var sampleBufferListeners: [@Sendable (CMSampleBuffer) -> Void] = []

    public func addSampleBufferListener(_ listener: @escaping @Sendable (CMSampleBuffer) -> Void) {
        lock.withLock {
            sampleBufferListeners.append(listener)
        }
    }

    public init(
        codec: ScrcpyVideoCodec = .h264,
        renderBackend: ScrcpyRenderBackend = .videoToolboxMetal,
        enableH264SpsReorderPatch: Bool = true,
        interpolationMode: FrameInterpolationMode = .off,
        telemetry: StreamTelemetryCollector = StreamTelemetryCollector()
    ) {
        self.codec = codec
        self.renderBackend = renderBackend
        self.enableH264SpsReorderPatch = enableH264SpsReorderPatch
        self.telemetry = telemetry
        self.telemetry.setDirectLayerMode(renderBackend == .sampleBufferLayer)
        self.interpolationEngine.configure(mode: renderBackend == .videoToolboxMetal ? interpolationMode : .off)
    }

    deinit {
        invalidateSessionLocked()
    }

    public func setInterpolationMode(_ mode: FrameInterpolationMode) {
        interpolationEngine.configure(mode: renderBackend == .videoToolboxMetal ? mode : .off)
    }

    /// Marks the decoder suspended when iOS enters background so expected `-12903` invalidations do not flood errors.
    public func suspendForBackground() {
        lock.withLock {
            isBackgroundSuspended = true
            awaitingKeyFrame = true
            invalidateSessionLocked()
        }
        interpolationEngine.resetHistory()
    }

    /// Resumes after returning to foreground and triggers a clean `TYPE_RESET_VIDEO` IDR refresh.
    public func resumeFromBackground() {
        lock.withLock {
            isBackgroundSuspended = false
            awaitingKeyFrame = true
            consecutiveDecodeErrors = 0
            invalidateSessionLocked()
        }
        interpolationEngine.resetHistory()
        requestResetIfAllowed(reason: "应用返回前台，请求新 IDR 关键帧")
    }

    /// Marks decoder to safely wait for the next IDR keyframe and clears temporal interpolation history.
    public func markAwaitingKeyFrame(requestReset: Bool, reason: String) {
        lock.withLock {
            awaitingKeyFrame = true
        }
        interpolationEngine.resetHistory()
        if requestReset {
            requestResetIfAllowed(reason: reason)
        }
    }

    /// Feeds raw Annex-B packet data from scrcpy video stream.
    public func decodePacket(data: Data, pts: UInt64, isConfig: Bool, isKeyFrame: Bool) {
        let arrivalTime = ProcessInfo.processInfo.systemUptime
        if !isConfig {
            telemetry.recordPacketReceived(byteCount: data.count, ptsUs: pts, now: arrivalTime)
        }

        let suspended = lock.withLock { isBackgroundSuspended }
        if suspended {
            if isConfig {
                let units = NaluParser.parseAnnexB(data: data)
                extractParameters(from: units)
            }
            return
        }

        let naluUnits = NaluParser.parseAnnexB(data: data)
        if isConfig || formatDescription == nil {
            extractParameters(from: naluUnits)
        }

        let sliceUnits = naluUnits.filter { unit in
            if codec == .h264 {
                return !unit.isH264SPS && !unit.isH264PPS
            } else {
                return !unit.isH265VPS && !unit.isH265SPS && !unit.isH265PPS
            }
        }

        guard !sliceUnits.isEmpty else { return }

        let detectedIdr = isKeyFrame || sliceUnits.contains { unit in
            codec == .h264 ? unit.isH264IDR : unit.isH265IDR
        }

        let (format, shouldDropForKeyframeWait, reservedSeqId) = lock.withLock { () -> (CMFormatDescription?, Bool, UInt64) in
            guard let fmt = self.formatDescription else { return (nil, true, 0) }
            if self.awaitingKeyFrame {
                if detectedIdr {
                    self.awaitingKeyFrame = false
                    self.consecutiveDecodeErrors = 0
                } else {
                    return (fmt, true, 0)
                }
            }
            // Reserve 2 monotonic IDs per decoded real frame: (seq - 1) for optional intermediate frame, seq for real frame
            self.nextSequenceId &+= 2
            return (fmt, false, self.nextSequenceId)
        }

        guard let format else {
            telemetry.recordDecoderDrop()
            return
        }

        if shouldDropForKeyframeWait {
            telemetry.recordDecoderDrop()
            return
        }

        let avccData = NaluParser.convertToAvcc(nalUnits: sliceUnits)
        guard let sampleBuffer = createSampleBuffer(
            from: avccData,
            formatDescription: format,
            ptsUs: pts,
            isKeyFrame: detectedIdr
        ) else {
            telemetry.recordDecoderDrop()
            return
        }

        // Notify recording listeners ONLY when not paused for FLAG_SECURE / DRM privacy protection
        let (listeners, pausedPrivacy) = lock.withLock { (sampleBufferListeners, isRecordingPausedForPrivacyFlag) }
        if !pausedPrivacy {
            for listener in listeners {
                listener(sampleBuffer)
            }
        }

        switch renderBackend {
        case .sampleBufferLayer:
            telemetry.recordFrameDecoded(decodeLatencyMs: 0)
            onSampleBufferDecoded?(sampleBuffer, reservedSeqId)

        case .videoToolboxMetal:
            decodeWithVideoToolbox(
                sampleBuffer: sampleBuffer,
                formatDescription: format,
                realSequenceId: reservedSeqId,
                ptsUs: pts,
                arrivalTime: arrivalTime
            )
        }
    }

    private func decodeWithVideoToolbox(
        sampleBuffer: CMSampleBuffer,
        formatDescription: CMFormatDescription,
        realSequenceId: UInt64,
        ptsUs: UInt64,
        arrivalTime: TimeInterval
    ) {
        let session: VTDecompressionSession? = lock.withLock {
            if let existing = decompressionSession,
               VTDecompressionSessionCanAcceptFormatDescription(existing, formatDescription: formatDescription) {
                return existing
            }
            invalidateSessionLocked()
            let created = createDecompressionSession(formatDescription: formatDescription)
            decompressionSession = created
            return created
        }

        guard let session else {
            telemetry.recordDecoderDrop()
            markAwaitingKeyFrame(requestReset: true, reason: "创建 VTDecompressionSession 失败")
            return
        }

        var infoFlags = VTDecodeInfoFlags()
        let decodeFlags: VTDecodeFrameFlags = [._EnableAsynchronousDecompression, ._1xRealTimePlayback]

        let status = VTDecompressionSessionDecodeFrame(
            session,
            sampleBuffer: sampleBuffer,
            flags: decodeFlags,
            infoFlagsOut: &infoFlags
        ) { [weak self] callbackStatus, _, imageBuffer, _, _ in
            guard let self else { return }
            let doneTime = ProcessInfo.processInfo.systemUptime

            guard callbackStatus == noErr, let pixelBuffer = imageBuffer else {
                self.handleDecodeFailure(status: callbackStatus)
                return
            }

            let decodeMs = max(0.0, (doneTime - arrivalTime) * 1000.0)
            self.telemetry.recordFrameDecoded(decodeLatencyMs: decodeMs)
            self.lock.withLock {
                self.consecutiveDecodeErrors = 0
            }

            let width = CVPixelBufferGetWidth(pixelBuffer)
            let height = CVPixelBufferGetHeight(pixelBuffer)
            let realFrame = DecodedVideoFrame(
                sequenceId: realSequenceId,
                pixelBuffer: pixelBuffer,
                ptsUs: ptsUs,
                decodedUptime: doneTime,
                width: width,
                height: height,
                isGenerated: false
            )

            // Optional low-latency interpolation (Cinema Quality Smooth mode ONLY; OFF in Esports mode!)
            if realSequenceId > 1,
               let generatedMidFrame = self.interpolationEngine.produceIntermediateFrame(
                    before: realFrame,
                    assignedSequenceId: realSequenceId - 1
               ) {
                self.onPixelBufferDecoded?(generatedMidFrame)
            }
            self.onPixelBufferDecoded?(realFrame)
            self.onRealFrameForAnalysis?(realFrame)
        }

        if status != noErr {
            handleDecodeFailure(status: status)
        }
    }

    private func handleDecodeFailure(status: OSStatus) {
        let (suspended, shouldReset) = lock.withLock { () -> (Bool, Bool) in
            if isBackgroundSuspended { return (true, false) }
            consecutiveDecodeErrors += 1
            if status == kVTInvalidSessionErr || consecutiveDecodeErrors >= 3 {
                invalidateSessionLocked()
                awaitingKeyFrame = true
                consecutiveDecodeErrors = 0
                return (false, true)
            }
            awaitingKeyFrame = true
            return (false, false)
        }

        guard !suspended else { return }
        interpolationEngine.resetHistory()
        telemetry.recordDecoderDrop()
        if shouldReset {
            requestResetIfAllowed(reason: "VideoToolbox 解码状态异常（OSStatus \(status)），重建硬解并请求新 IDR")
        }
    }

    private func requestResetIfAllowed(reason: String) {
        let now = ProcessInfo.processInfo.systemUptime
        let shouldFire = lock.withLock { () -> Bool in
            guard now - lastResetRequestUptime >= 2.5 else { return false }
            lastResetRequestUptime = now
            return true
        }
        if shouldFire {
            telemetry.recordIdrReset()
            onRequestVideoReset?(reason)
        }
    }

    private func createDecompressionSession(formatDescription: CMFormatDescription) -> VTDecompressionSession? {
        #if os(macOS)
        let decoderSpec: CFDictionary? = [
            kVTVideoDecoderSpecification_EnableHardwareAcceleratedVideoDecoder as String: true
        ] as CFDictionary
        #else
        let decoderSpec: CFDictionary? = nil
        #endif

        let destinationAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]

        var session: VTDecompressionSession?
        let status = VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault,
            formatDescription: formatDescription,
            decoderSpecification: decoderSpec,
            imageBufferAttributes: destinationAttrs as CFDictionary,
            outputCallback: nil,
            decompressionSessionOut: &session
        )
        guard status == noErr, let created = session else {
            return nil
        }

        VTSessionSetProperty(created, key: kVTDecompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        return created
    }

    private func invalidateSessionLocked() {
        if let session = decompressionSession {
            VTDecompressionSessionInvalidate(session)
            decompressionSession = nil
        }
    }

    private func extractParameters(from units: [NaluUnit]) {
        if codec == .h264 {
            var newSps: Data?
            var newRawSps: Data?
            var newPps: Data?
            for unit in units {
                if unit.isH264SPS {
                    newRawSps = unit.data
                    newSps = enableH264SpsReorderPatch
                        ? H264SpsLowLatencyPatcher.ensureZeroReorderFrames(spsNalu: unit.data)
                        : unit.data
                } else if unit.isH264PPS {
                    newPps = unit.data
                }
            }

            let (sps, rawSps, pps) = lock.withLock { () -> (Data?, Data?, Data?) in
                if let s = newSps { self.spsData = s }
                if let r = newRawSps { self.rawSpsData = r }
                if let p = newPps { self.ppsData = p }
                return (self.spsData, self.rawSpsData, self.ppsData)
            }

            guard let sps, let pps else { return }
            if !buildH264FormatDescription(sps: sps, pps: pps),
               let rawSps, rawSps != sps {
                _ = buildH264FormatDescription(sps: rawSps, pps: pps)
            }

        } else if codec == .h265 {
            var newVps: Data?
            var newSps: Data?
            var newPps: Data?
            for unit in units {
                if unit.isH265VPS { newVps = unit.data }
                else if unit.isH265SPS { newSps = unit.data }
                else if unit.isH265PPS { newPps = unit.data }
            }

            let (vps, sps, pps) = lock.withLock { () -> (Data?, Data?, Data?) in
                if let v = newVps { self.vpsData = v }
                if let s = newSps { self.spsData = s }
                if let p = newPps { self.ppsData = p }
                return (self.vpsData, self.spsData, self.ppsData)
            }

            guard let vps, let sps, let pps else { return }
            buildH265FormatDescription(vps: vps, sps: sps, pps: pps)
        }
    }

    @discardableResult
    private func buildH264FormatDescription(sps: Data, pps: Data) -> Bool {
        sps.withUnsafeBytes { spsBuffer in
            pps.withUnsafeBytes { ppsBuffer in
                guard let spsPtr = spsBuffer.bindMemory(to: UInt8.self).baseAddress,
                      let ppsPtr = ppsBuffer.bindMemory(to: UInt8.self).baseAddress else { return false }

                let parameterSets = [spsPtr, ppsPtr]
                let parameterSetSizes = [sps.count, pps.count]
                var newFormat: CMFormatDescription?

                let status = CMVideoFormatDescriptionCreateFromH264ParameterSets(
                    allocator: kCFAllocatorDefault,
                    parameterSetCount: 2,
                    parameterSetPointers: parameterSets,
                    parameterSetSizes: parameterSetSizes,
                    nalUnitHeaderLength: 4,
                    formatDescriptionOut: &newFormat
                )

                if status == noErr, let format = newFormat {
                    let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                    lock.withLock {
                        self.formatDescription = format
                    }
                    interpolationEngine.resetHistory()
                    onDimensionsChanged?(Int(dimensions.width), Int(dimensions.height))
                    return true
                }
                return false
            }
        }
    }

    private func buildH265FormatDescription(vps: Data, sps: Data, pps: Data) {
        vps.withUnsafeBytes { vpsBuf in
            sps.withUnsafeBytes { spsBuf in
                pps.withUnsafeBytes { ppsBuf in
                    guard let vpsPtr = vpsBuf.bindMemory(to: UInt8.self).baseAddress,
                          let spsPtr = spsBuf.bindMemory(to: UInt8.self).baseAddress,
                          let ppsPtr = ppsBuf.bindMemory(to: UInt8.self).baseAddress else { return }

                    let pointers = [vpsPtr, spsPtr, ppsPtr]
                    let sizes = [vps.count, sps.count, pps.count]
                    var newFormat: CMFormatDescription?

                    let status = CMVideoFormatDescriptionCreateFromHEVCParameterSets(
                        allocator: kCFAllocatorDefault,
                        parameterSetCount: 3,
                        parameterSetPointers: pointers,
                        parameterSetSizes: sizes,
                        nalUnitHeaderLength: 4,
                        extensions: nil,
                        formatDescriptionOut: &newFormat
                    )

                    if status == noErr, let format = newFormat {
                        let dimensions = CMVideoFormatDescriptionGetDimensions(format)
                        lock.withLock {
                            self.formatDescription = format
                        }
                        interpolationEngine.resetHistory()
                        onDimensionsChanged?(Int(dimensions.width), Int(dimensions.height))
                    }
                }
            }
        }
    }

    private func createSampleBuffer(
        from avccData: Data,
        formatDescription: CMFormatDescription,
        ptsUs: UInt64,
        isKeyFrame: Bool
    ) -> CMSampleBuffer? {
        var blockBuffer: CMBlockBuffer?
        let dataLen = avccData.count
        var status = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: dataLen,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: dataLen,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard status == kCMBlockBufferNoErr, let buffer = blockBuffer else { return nil }

        avccData.withUnsafeBytes { rawBuffer in
            guard let baseAddress = rawBuffer.baseAddress else { return }
            status = CMBlockBufferReplaceDataBytes(
                with: baseAddress,
                blockBuffer: buffer,
                offsetIntoDestination: 0,
                dataLength: dataLen
            )
        }
        guard status == kCMBlockBufferNoErr else { return nil }

        var timingInfo = CMSampleTimingInfo(
            duration: CMTime.invalid,
            presentationTimeStamp: CMTime(value: Int64(ptsUs), timescale: 1_000_000),
            decodeTimeStamp: CMTime.invalid
        )

        var sampleBuffer: CMSampleBuffer?
        var sampleSizeArray = [dataLen]
        status = CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault,
            dataBuffer: buffer,
            formatDescription: formatDescription,
            sampleCount: 1,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timingInfo,
            sampleSizeEntryCount: 1,
            sampleSizeArray: &sampleSizeArray,
            sampleBufferOut: &sampleBuffer
        )
        guard status == noErr, let sample = sampleBuffer else { return nil }

        let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true)
        if let array = attachments as? [NSMutableDictionary], let dict = array.first {
            dict[kCMSampleAttachmentKey_DependsOnOthers] = isKeyFrame ? kCFBooleanFalse : kCFBooleanTrue
            dict[kCMSampleAttachmentKey_DisplayImmediately] = kCFBooleanTrue
        }

        return sample
    }

    public func reset() {
        lock.withLock {
            invalidateSessionLocked()
            formatDescription = nil
            spsData = nil
            rawSpsData = nil
            ppsData = nil
            vpsData = nil
            awaitingKeyFrame = true
            consecutiveDecodeErrors = 0
            nextSequenceId = 0
        }
        interpolationEngine.resetHistory()
        telemetry.reset()
    }
}
