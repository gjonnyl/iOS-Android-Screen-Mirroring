import Foundation

/// Explicit provenance tag for every telemetry metric (Requirement ④: NEVER fabricate missing metrics!).
public enum MetricSourceKind: String, Codable, Sendable {
    case directMeasured = "直接测量"
    case deviceReported = "设备端上报"
    case estimated = "估算"
    case unavailable = "未提供"
}

/// Immutable 1-second performance snapshot strictly separating:
/// - Source / Receive real FPS
/// - Hardware decoded FPS
/// - Generated / Interpolated FPS (0 when interpolation disabled)
/// - Independent presented FPS (unique real + unique generated, NEVER counting repeated VSync ticks)
/// - Measured physical screen refresh Hz
/// - Repeated VSync ticks, P50/P95/P99 frame intervals, decode & render latency, RTT/jitter, drops, queue depth, A/V sync & touch dispatch.
public struct StreamTelemetrySnapshot: Sendable, Equatable, Codable {
    public let timestampUnixSec: Double
    public let sourceCaptureFps: Double?
    public let encoderOutputFps: Double?
    public let receivedFps: Double
    public let decodedFps: Double
    public let generatedFps: Double
    public let presentedFps: Double
    public let displayRefreshHz: Double
    public let repeatedVsyncFrames: Int
    public let receiveBitrateMbps: Double
    public let frameIntervalP50Ms: Double
    public let frameIntervalP95Ms: Double
    public let frameIntervalP99Ms: Double
    public let decodeLatencyP50Ms: Double
    public let decodeLatencyP95Ms: Double
    public let renderLatencyP50Ms: Double
    public let renderLatencyP95Ms: Double
    public let interFrameJitterMs: Double
    public let rttMs: Double?
    public let rttJitterMs: Double?
    public let networkDroppedFrames: Int
    public let decoderDroppedFrames: Int
    public let supersededDroppedFrames: Int
    public let queueDepthPending: Int
    public let avSyncOffsetMs: Double?
    public let touchDispatchP50Ms: Double?
    public let touchDispatchP95Ms: Double?
    public let idrResetCount: Int
    /// Cumulative non-configuration video packets received in this collector session.
    public let totalReceivedFrames: UInt64
    public let totalPresentedFrames: UInt64
    public let totalGeneratedFrames: UInt64
    public let isDirectLayerMode: Bool
    public let isLikelyStaticScreen: Bool

    public init(
        timestampUnixSec: Double = Date().timeIntervalSince1970,
        sourceCaptureFps: Double? = nil,
        encoderOutputFps: Double? = nil,
        receivedFps: Double = 0,
        decodedFps: Double = 0,
        generatedFps: Double = 0,
        presentedFps: Double = 0,
        displayRefreshHz: Double = 60,
        repeatedVsyncFrames: Int = 0,
        receiveBitrateMbps: Double = 0,
        frameIntervalP50Ms: Double = 0,
        frameIntervalP95Ms: Double = 0,
        frameIntervalP99Ms: Double = 0,
        decodeLatencyP50Ms: Double = 0,
        decodeLatencyP95Ms: Double = 0,
        renderLatencyP50Ms: Double = 0,
        renderLatencyP95Ms: Double = 0,
        interFrameJitterMs: Double = 0,
        rttMs: Double? = nil,
        rttJitterMs: Double? = nil,
        networkDroppedFrames: Int = 0,
        decoderDroppedFrames: Int = 0,
        supersededDroppedFrames: Int = 0,
        queueDepthPending: Int = 0,
        avSyncOffsetMs: Double? = nil,
        touchDispatchP50Ms: Double? = nil,
        touchDispatchP95Ms: Double? = nil,
        idrResetCount: Int = 0,
        totalReceivedFrames: UInt64 = 0,
        totalPresentedFrames: UInt64 = 0,
        totalGeneratedFrames: UInt64 = 0,
        isDirectLayerMode: Bool = false,
        isLikelyStaticScreen: Bool = false
    ) {
        self.timestampUnixSec = timestampUnixSec
        self.sourceCaptureFps = sourceCaptureFps
        self.encoderOutputFps = encoderOutputFps
        self.receivedFps = receivedFps
        self.decodedFps = decodedFps
        self.generatedFps = generatedFps
        self.presentedFps = presentedFps
        self.displayRefreshHz = displayRefreshHz
        self.repeatedVsyncFrames = repeatedVsyncFrames
        self.receiveBitrateMbps = receiveBitrateMbps
        self.frameIntervalP50Ms = frameIntervalP50Ms
        self.frameIntervalP95Ms = frameIntervalP95Ms
        self.frameIntervalP99Ms = frameIntervalP99Ms
        self.decodeLatencyP50Ms = decodeLatencyP50Ms
        self.decodeLatencyP95Ms = decodeLatencyP95Ms
        self.renderLatencyP50Ms = renderLatencyP50Ms
        self.renderLatencyP95Ms = renderLatencyP95Ms
        self.interFrameJitterMs = interFrameJitterMs
        self.rttMs = rttMs
        self.rttJitterMs = rttJitterMs
        self.networkDroppedFrames = networkDroppedFrames
        self.decoderDroppedFrames = decoderDroppedFrames
        self.supersededDroppedFrames = supersededDroppedFrames
        self.queueDepthPending = queueDepthPending
        self.avSyncOffsetMs = avSyncOffsetMs
        self.touchDispatchP50Ms = touchDispatchP50Ms
        self.touchDispatchP95Ms = touchDispatchP95Ms
        self.idrResetCount = idrResetCount
        self.totalReceivedFrames = totalReceivedFrames
        self.totalPresentedFrames = totalPresentedFrames
        self.totalGeneratedFrames = totalGeneratedFrames
        self.isDirectLayerMode = isDirectLayerMode
        self.isLikelyStaticScreen = isLikelyStaticScreen
    }

    /// Indicates whether a 120 FPS request is clearly not delivering true 120 independent frames during active motion.
    /// Requirement ②: Static UI low FPS is NEVER flagged as an anomaly!
    public func isNotTrue120(requestedFps: Int) -> Bool {
        guard requestedFps >= 120 else { return false }
        if isLikelyStaticScreen {
            return false
        }
        if displayRefreshHz > 1.0 && displayRefreshHz < 110.0 {
            return true
        }
        // Only judge frame delivery shortfall when content is actively changing (not static Android UI)
        if receivedFps >= 30.0 && presentedFps < 105.0 {
            return true
        }
        return false
    }

    /// Explicit provenance mapping declaring which fields are directly measured, device-reported, estimated, or unavailable.
    public static var provenanceMap: [String: MetricSourceKind] {
        [
            "sourceCaptureFps": .unavailable,
            "encoderOutputFps": .unavailable,
            "receivedFps": .directMeasured,
            "totalReceivedFrames": .directMeasured,
            "decodedFps": .directMeasured,
            "generatedFps": .directMeasured,
            "presentedFps": .directMeasured,
            "displayRefreshHz": .directMeasured,
            "repeatedVsyncFrames": .directMeasured,
            "frameIntervalP50/95/99Ms": .directMeasured,
            "decodeLatencyP50/95Ms": .directMeasured,
            "renderLatencyP50/95Ms": .directMeasured,
            "receiveBitrateMbps": .directMeasured,
            "rttMs/rttJitterMs": .directMeasured,
            "drops/queueDepth": .directMeasured,
            "avSyncOffsetMs": .estimated,
            "touchDispatchLatencyMs": .directMeasured
        ]
    }
}

/// Thread-safe rolling telemetry collector used by decoder, interpolator, renderer, audio, and touch dispatch
/// without double-counting duplicate VSync frames or fabricating unavailable Android-side counters.
public final class StreamTelemetryCollector: @unchecked Sendable {
    private let lock = NSLock()

    private var windowStartUptime: TimeInterval = 0
    private var receivedInWindow: Int = 0
    private var decodedInWindow: Int = 0
    private var generatedInWindow: Int = 0
    private var presentedInWindow: Int = 0
    private var repeatedVsyncInWindow: Int = 0
    private var bytesInWindow: Int = 0

    private var totalReceived: UInt64 = 0
    private var totalPresented: UInt64 = 0
    private var totalGenerated: UInt64 = 0
    private var lastPresentedSequenceId: UInt64 = 0
    private var lastDisplayHz: Double = 0.0

    private var frameIntervalsMs: [Double] = []
    private var lastPresentUptime: TimeInterval = 0
    private var decodeLatenciesMs: [Double] = []
    private var renderLatenciesMs: [Double] = []
    private var touchDispatchLatenciesMs: [Double] = []

    private var lastArrivalTime: TimeInterval = 0
    private var jitterAccumulatorMs: Double = 0
    private var jitterSamples: Int = 0

    private var latestRttMs: Double?
    private var latestRttJitterMs: Double?
    private var previousRttMs: Double?

    private var latestVideoPtsUs: UInt64 = 0
    private var latestAudioPtsUs: UInt64 = 0
    private var latestAudioBufferedMs: Double = 0
    private var hasAudioPts: Bool = false

    private var currentQueueDepth: Int = 0
    private var networkDrops: Int = 0
    private var decoderDrops: Int = 0
    private var supersededDrops: Int = 0
    private var idrResets: Int = 0
    private var directLayerMode: Bool = false

    private var latestSnapshot = StreamTelemetrySnapshot()

    public init() {}

    public func setDirectLayerMode(_ isDirect: Bool) {
        lock.withLock { directLayerMode = isDirect }
    }

    public func recordPacketReceived(byteCount: Int, ptsUs: UInt64 = 0, now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        lock.withLock {
            if windowStartUptime == 0 { windowStartUptime = now }
            receivedInWindow += 1
            totalReceived &+= 1
            bytesInWindow += byteCount
            if ptsUs > 0 { latestVideoPtsUs = ptsUs }

            if lastArrivalTime > 0 {
                let dtMs = (now - lastArrivalTime) * 1000.0
                if dtMs > 0 && dtMs < 500 {
                    jitterAccumulatorMs += dtMs
                    jitterSamples += 1
                }
            }
            lastArrivalTime = now
        }
    }

    /// Live, lock-protected total; independent of the 1 Hz HUD snapshot.
    public var totalReceivedFrames: UInt64 {
        lock.withLock { totalReceived }
    }

    public func recordFrameDecoded(decodeLatencyMs: Double) {
        lock.withLock {
            decodedInWindow += 1
            if decodeLatencyMs >= 0 && decodeLatencyMs < 1000 {
                decodeLatenciesMs.append(decodeLatencyMs)
            }
        }
    }

    /// Counts a uniquely presented frame (real OR generated).
    /// Idle VSync ticks or repeated displays of the same `sequenceId` NEVER increment `presentedFps`.
    public func recordUniqueFramePresented(
        sequenceId: UInt64,
        isGenerated: Bool = false,
        renderLatencyMs: Double? = nil,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) {
        lock.withLock {
            guard sequenceId > lastPresentedSequenceId else { return }
            lastPresentedSequenceId = sequenceId
            presentedInWindow += 1
            totalPresented &+= 1
            if isGenerated {
                generatedInWindow += 1
                totalGenerated &+= 1
            }
            if lastPresentUptime > 0 {
                let dtMs = (now - lastPresentUptime) * 1000.0
                if dtMs > 0.5 && dtMs < 1000.0 {
                    frameIntervalsMs.append(dtMs)
                }
            }
            lastPresentUptime = now
            if let rMs = renderLatencyMs, rMs >= 0 && rMs < 500 {
                renderLatenciesMs.append(rMs)
            }
        }
    }

    /// Records a VSync tick where no newer unique frame was available (keeps duplicate display count transparent).
    public func recordRepeatedVsyncTick() {
        lock.withLock {
            repeatedVsyncInWindow += 1
        }
    }

    public func updateQueueDepth(_ pending: Int) {
        lock.withLock {
            currentQueueDepth = max(0, pending)
        }
    }

    public func recordRttSampleMs(_ rttMs: Double) {
        guard rttMs >= 0 && rttMs < 5000 else { return }
        lock.withLock {
            if let prev = previousRttMs {
                let delta = abs(rttMs - prev)
                if let existingJitter = latestRttJitterMs {
                    latestRttJitterMs = existingJitter * 0.75 + delta * 0.25
                } else {
                    latestRttJitterMs = delta
                }
            }
            previousRttMs = rttMs
            latestRttMs = rttMs
        }
    }

    public func recordAudioSyncSample(audioPtsUs: UInt64, bufferedMs: Double) {
        lock.withLock {
            latestAudioPtsUs = audioPtsUs
            latestAudioBufferedMs = bufferedMs
            hasAudioPts = true
        }
    }

    public func recordTouchDispatchLatencyMs(_ ms: Double) {
        guard ms >= 0 && ms < 500 else { return }
        lock.withLock {
            touchDispatchLatenciesMs.append(ms)
            if touchDispatchLatenciesMs.count > 256 {
                touchDispatchLatenciesMs.removeFirst(touchDispatchLatenciesMs.count - 256)
            }
        }
    }

    public func updateMeasuredDisplayRefreshHz(_ hz: Double) {
        guard hz >= 10.0 && hz <= 240.0 else { return }
        lock.withLock {
            if lastDisplayHz <= 1.0 {
                lastDisplayHz = hz
            } else {
                lastDisplayHz = lastDisplayHz * 0.7 + hz * 0.3
            }
        }
    }

    public func recordNetworkDrop(count: Int = 1) {
        lock.withLock { networkDrops += count }
    }

    public func recordDecoderDrop(count: Int = 1) {
        lock.withLock { decoderDrops += count }
    }

    public func recordSupersededDrop(count: Int = 1) {
        lock.withLock { supersededDrops += count }
    }

    public func recordIdrReset() {
        lock.withLock { idrResets += 1 }
    }

    /// Rolls the 1-second window and returns the updated immutable snapshot.
    public func flushWindow(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> StreamTelemetrySnapshot {
        lock.withLock {
            if windowStartUptime == 0 {
                windowStartUptime = now
                // Report the actual measured refresh even before the first full receive window.
                latestSnapshot = StreamTelemetrySnapshot(displayRefreshHz: lastDisplayHz, totalReceivedFrames: totalReceived)
                return latestSnapshot
            }
            let elapsed = now - windowStartUptime
            guard elapsed >= 0.5 else {
                return latestSnapshot
            }

            let rxFps = Double(receivedInWindow) / elapsed
            let decFps = Double(decodedInWindow) / elapsed
            let genFps = Double(generatedInWindow) / elapsed
            let presFps = Double(presentedInWindow) / elapsed
            let mbps = (Double(bytesInWindow) * 8.0) / (elapsed * 1_000_000.0)

            let sortedIntervals = frameIntervalsMs.sorted()
            let fiP50 = percentile(sortedIntervals, p: 0.50)
            let fiP95 = percentile(sortedIntervals, p: 0.95)
            let fiP99 = percentile(sortedIntervals, p: 0.99)

            let sortedDec = decodeLatenciesMs.sorted()
            let decP50 = percentile(sortedDec, p: 0.50)
            let decP95 = percentile(sortedDec, p: 0.95)

            let sortedRen = renderLatenciesMs.sorted()
            let renP50 = percentile(sortedRen, p: 0.50)
            let renP95 = percentile(sortedRen, p: 0.95)

            let sortedTouch = touchDispatchLatenciesMs.sorted()
            let touchP50: Double? = sortedTouch.isEmpty ? nil : percentile(sortedTouch, p: 0.50)
            let touchP95: Double? = sortedTouch.isEmpty ? nil : percentile(sortedTouch, p: 0.95)

            let avgInterval = jitterSamples > 0 ? (jitterAccumulatorMs / Double(jitterSamples)) : 0
            let isStatic = rxFps < 15.0 && decoderDrops == 0 && networkDrops == 0

            let avSyncEst: Double?
            if hasAudioPts && latestVideoPtsUs > 0 && latestAudioPtsUs > 0 {
                let rawDiffMs = (Double(Int64(latestVideoPtsUs) - Int64(latestAudioPtsUs)) / 1000.0) + latestAudioBufferedMs
                avSyncEst = abs(rawDiffMs) < 5000 ? rawDiffMs : nil
            } else {
                avSyncEst = nil
            }

            latestSnapshot = StreamTelemetrySnapshot(
                timestampUnixSec: Date().timeIntervalSince1970,
                sourceCaptureFps: nil, // Android scrcpy 4.1 does not transmit capture FPS separately; never fabricated!
                encoderOutputFps: nil, // Never fabricated!
                receivedFps: rxFps,
                decodedFps: decFps,
                generatedFps: genFps,
                presentedFps: presFps,
                displayRefreshHz: lastDisplayHz,
                repeatedVsyncFrames: repeatedVsyncInWindow,
                receiveBitrateMbps: mbps,
                frameIntervalP50Ms: fiP50,
                frameIntervalP95Ms: fiP95,
                frameIntervalP99Ms: fiP99,
                decodeLatencyP50Ms: decP50,
                decodeLatencyP95Ms: decP95,
                renderLatencyP50Ms: renP50,
                renderLatencyP95Ms: renP95,
                interFrameJitterMs: avgInterval,
                rttMs: latestRttMs,
                rttJitterMs: latestRttJitterMs,
                networkDroppedFrames: networkDrops,
                decoderDroppedFrames: decoderDrops,
                supersededDroppedFrames: supersededDrops,
                queueDepthPending: currentQueueDepth,
                avSyncOffsetMs: avSyncEst,
                touchDispatchP50Ms: touchP50,
                touchDispatchP95Ms: touchP95,
                idrResetCount: idrResets,
                totalReceivedFrames: totalReceived,
                totalPresentedFrames: totalPresented,
                totalGeneratedFrames: totalGenerated,
                isDirectLayerMode: directLayerMode,
                isLikelyStaticScreen: isStatic
            )

            windowStartUptime = now
            receivedInWindow = 0
            decodedInWindow = 0
            generatedInWindow = 0
            presentedInWindow = 0
            repeatedVsyncInWindow = 0
            bytesInWindow = 0
            frameIntervalsMs.removeAll(keepingCapacity: true)
            decodeLatenciesMs.removeAll(keepingCapacity: true)
            renderLatenciesMs.removeAll(keepingCapacity: true)
            touchDispatchLatenciesMs.removeAll(keepingCapacity: true)
            jitterAccumulatorMs = 0
            jitterSamples = 0

            return latestSnapshot
        }
    }

    public func reset() {
        lock.withLock {
            windowStartUptime = 0
            receivedInWindow = 0
            decodedInWindow = 0
            generatedInWindow = 0
            presentedInWindow = 0
            repeatedVsyncInWindow = 0
            bytesInWindow = 0
            totalReceived = 0
            totalPresented = 0
            totalGenerated = 0
            lastPresentedSequenceId = 0
            lastDisplayHz = 0.0
            frameIntervalsMs.removeAll()
            lastPresentUptime = 0
            decodeLatenciesMs.removeAll()
            renderLatenciesMs.removeAll()
            touchDispatchLatenciesMs.removeAll()
            lastArrivalTime = 0
            jitterAccumulatorMs = 0
            jitterSamples = 0
            latestRttMs = nil
            latestRttJitterMs = nil
            previousRttMs = nil
            latestVideoPtsUs = 0
            latestAudioPtsUs = 0
            latestAudioBufferedMs = 0
            hasAudioPts = false
            currentQueueDepth = 0
            networkDrops = 0
            decoderDrops = 0
            supersededDrops = 0
            idrResets = 0
            latestSnapshot = StreamTelemetrySnapshot()
        }
    }

    private func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }
}
