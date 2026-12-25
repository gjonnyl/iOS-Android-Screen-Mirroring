import Foundation
import AVFoundation
import os

public enum AudioEngineStatus: String, Sendable, Equatable {
    case idle = "未启用"
    case active = "运行中"
    case muted = "已静音"
    case unsupported = "设备不支持音频捕获"
    case interrupted = "音频中断"
    case error = "音频异常（已隔离，不影响画面）"
}

public struct AudioTelemetrySnapshot: Sendable, Equatable {
    public let status: AudioEngineStatus
    public let bufferedMs: Double
    public let targetBufferMs: Double
    public let underruns: Int
    public let overruns: Int
    public let isMuted: Bool

    public init(
        status: AudioEngineStatus = .idle,
        bufferedMs: Double = 0,
        targetBufferMs: Double = 40,
        underruns: Int = 0,
        overruns: Int = 0,
        isMuted: Bool = false
    ) {
        self.status = status
        self.bufferedMs = bufferedMs
        self.targetBufferMs = targetBufferMs
        self.underruns = underruns
        self.overruns = overruns
        self.isMuted = isMuted
    }
}

/// Low-latency PCM Audio Player for Scrcpy audio streaming (48 kHz, 2-channel stereo, 16-bit LE).
/// Uses a non-blocking `os_unfair_lock_trylock` in the real-time CoreAudio callback to avoid priority inversion,
/// enforces configurable target buffer trimming to prevent latency drift, and isolates errors from the video pipeline.
public final class PcmAudioPlayer: @unchecked Sendable {
    private static let sampleRate: Double = 48_000.0
    private static let channels: Int = 2
    private static let samplesPerMs: Int = 96 // 48000 * 2 / 1000

    private let engine = AVAudioEngine()
    private var sourceNode: AVAudioSourceNode?
    private let stateLock = NSLock()
    private let ringLock: UnsafeMutablePointer<os_unfair_lock>

    // Ring buffer capacity: 24,576 Int16 samples (~256 ms ceiling)
    private let capacity: Int = 24_576
    private var buffer: [Int16]
    private var readPos: Int = 0
    private var writePos: Int = 0
    private var availableSamples: Int = 0

    private var isRunning: Bool = false
    private var mutedFlag: Bool = false
    private var targetBufferMsValue: Double = 40.0
    private var underrunCounter: Int = 0
    private var overrunCounter: Int = 0
    private var currentStatus: AudioEngineStatus = .idle

    #if canImport(UIKit) && !os(macOS)
    private var interruptionObserver: NSObjectProtocol?
    private var routeObserver: NSObjectProtocol?
    #endif

    public var isMuted: Bool {
        get {
            os_unfair_lock_lock(ringLock)
            let v = mutedFlag
            os_unfair_lock_unlock(ringLock)
            return v
        }
        set {
            os_unfair_lock_lock(ringLock)
            mutedFlag = newValue
            if isRunning {
                currentStatus = newValue ? .muted : .active
            }
            os_unfair_lock_unlock(ringLock)
        }
    }

    /// Target audio jitter buffer in milliseconds (clamped 20...150 ms).
    public var targetBufferMs: Double {
        get {
            os_unfair_lock_lock(ringLock)
            let v = targetBufferMsValue
            os_unfair_lock_unlock(ringLock)
            return v
        }
        set {
            let clamped = max(20.0, min(150.0, newValue))
            os_unfair_lock_lock(ringLock)
            targetBufferMsValue = clamped
            os_unfair_lock_unlock(ringLock)
        }
    }

    public init(targetBufferMs: Double = 40.0) {
        self.ringLock = UnsafeMutablePointer<os_unfair_lock>.allocate(capacity: 1)
        self.ringLock.initialize(to: os_unfair_lock())
        self.buffer = [Int16](repeating: 0, count: capacity)
        self.targetBufferMsValue = max(20.0, min(150.0, targetBufferMs))
        setupEngine()
        registerNotifications()
    }

    deinit {
        stop()
        #if canImport(UIKit) && !os(macOS)
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = routeObserver { NotificationCenter.default.removeObserver(obs) }
        #endif
        ringLock.deinitialize(count: 1)
        ringLock.deallocate()
    }

    public func markUnsupportedByDevice() {
        os_unfair_lock_lock(ringLock)
        currentStatus = .unsupported
        os_unfair_lock_unlock(ringLock)
        stop(preserveStatus: true)
    }

    public func snapshotTelemetry() -> AudioTelemetrySnapshot {
        os_unfair_lock_lock(ringLock)
        let snap = AudioTelemetrySnapshot(
            status: currentStatus,
            bufferedMs: Double(availableSamples) / Double(Self.samplesPerMs),
            targetBufferMs: targetBufferMsValue,
            underruns: underrunCounter,
            overruns: overrunCounter,
            isMuted: mutedFlag
        )
        os_unfair_lock_unlock(ringLock)
        return snap
    }

    private func setupAudioSession() {
        #if canImport(UIKit) && !os(macOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(
                .playback,
                mode: .default,
                options: [.mixWithOthers, .allowBluetooth, .allowBluetoothA2DP]
            )
            try session.setPreferredSampleRate(Self.sampleRate)
            try session.setPreferredIOBufferDuration(0.005) // 5 ms low-latency hardware IO slice
            try session.setActive(true)
        } catch {
            os_unfair_lock_lock(ringLock)
            currentStatus = .error
            os_unfair_lock_unlock(ringLock)
        }
        #endif
    }

    private func registerNotifications() {
        #if canImport(UIKit) && !os(macOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let info = note.userInfo,
                  let typeRaw = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeRaw) else { return }

            switch type {
            case .began:
                os_unfair_lock_lock(self.ringLock)
                self.currentStatus = .interrupted
                os_unfair_lock_unlock(self.ringLock)
            case .ended:
                if self.isRunning {
                    self.setupAudioSession()
                    try? self.engine.start()
                    os_unfair_lock_lock(self.ringLock)
                    self.currentStatus = self.mutedFlag ? .muted : .active
                    os_unfair_lock_unlock(self.ringLock)
                }
            @unknown default:
                break
            }
        }

        routeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.isRunning else { return }
            if !self.engine.isRunning {
                try? self.engine.start()
            }
        }
        #endif
    }

    private func setupEngine() {
        guard let outputFormat = AVAudioFormat(standardFormatWithSampleRate: Self.sampleRate, channels: AVAudioChannelCount(Self.channels)) else {
            return
        }

        let node = AVAudioSourceNode { [weak self] isSilence, _, frameCount, outputData -> OSStatus in
            guard let self else {
                isSilence.pointee = true
                return noErr
            }

            let abl = UnsafeMutableAudioBufferListPointer(outputData)
            guard abl.count >= 2,
                  let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                isSilence.pointee = true
                return noErr
            }

            let frames = Int(frameCount)
            let samplesNeeded = frames * 2

            // Real-time thread: NEVER block! Try-lock only.
            guard os_unfair_lock_trylock(self.ringLock) else {
                for i in 0..<frames {
                    leftPtr[i] = 0.0
                    rightPtr[i] = 0.0
                }
                isSilence.pointee = true
                return noErr
            }

            let muted = self.mutedFlag
            let available = self.availableSamples
            let toRead = min(available, samplesNeeded)
            let pairsToRead = toRead / 2

            var frameIdx = 0
            while frameIdx < pairsToRead {
                let leftInt = self.buffer[self.readPos]
                let rightInt = self.buffer[(self.readPos + 1) % self.capacity]
                self.readPos = (self.readPos + 2) % self.capacity

                if muted {
                    leftPtr[frameIdx] = 0.0
                    rightPtr[frameIdx] = 0.0
                } else {
                    leftPtr[frameIdx] = Float(leftInt) / 32768.0
                    rightPtr[frameIdx] = Float(rightInt) / 32768.0
                }
                frameIdx += 1
            }

            self.availableSamples -= pairsToRead * 2
            if frameIdx < frames && available > 0 {
                self.underrunCounter += 1
            }
            os_unfair_lock_unlock(self.ringLock)

            if frameIdx < frames {
                for i in frameIdx..<frames {
                    leftPtr[i] = 0.0
                    rightPtr[i] = 0.0
                }
            }

            isSilence.pointee = ObjCBool(muted || pairsToRead == 0)
            return noErr
        }

        self.sourceNode = node
        engine.attach(node)
        engine.connect(node, to: engine.mainMixerNode, format: outputFormat)
    }

    public func start() {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !isRunning else { return }

        setupAudioSession()
        do {
            try engine.start()
            isRunning = true
            os_unfair_lock_lock(ringLock)
            currentStatus = mutedFlag ? .muted : .active
            os_unfair_lock_unlock(ringLock)
        } catch {
            os_unfair_lock_lock(ringLock)
            currentStatus = .error
            os_unfair_lock_unlock(ringLock)
        }
    }

    public func stop(preserveStatus: Bool = false) {
        stateLock.lock()
        defer { stateLock.unlock() }

        if isRunning {
            engine.stop()
            isRunning = false
        }

        os_unfair_lock_lock(ringLock)
        readPos = 0
        writePos = 0
        availableSamples = 0
        underrunCounter = 0
        overrunCounter = 0
        if !preserveStatus {
            currentStatus = .idle
        }
        os_unfair_lock_unlock(ringLock)
    }

    /// Enqueue raw Little-Endian 16-bit stereo PCM data from Scrcpy server.
    /// Automatically trims excess latency beyond 2x targetBufferMs so audio never lags behind video.
    public func enqueue(data: Data) {
        guard !data.isEmpty else { return }
        if !isRunning {
            start()
        }

        let sampleCount = data.count / MemoryLayout<Int16>.size
        let evenSamples = sampleCount - (sampleCount % 2)
        guard evenSamples > 0 else { return }

        os_unfair_lock_lock(ringLock)
        defer { os_unfair_lock_unlock(ringLock) }

        let maxAllowedSamples = min(capacity, max(Self.samplesPerMs * 40, Int(targetBufferMsValue * 2.0) * Self.samplesPerMs))
        let targetTrimSamples = max(Self.samplesPerMs * 20, Int(targetBufferMsValue) * Self.samplesPerMs)

        data.withUnsafeBytes { rawBuffer in
            let byteCount = evenSamples * 2
            var offset = 0
            while offset < byteCount {
                let sample = rawBuffer.loadUnaligned(fromByteOffset: offset, as: Int16.self).littleEndian
                buffer[writePos] = sample
                writePos = (writePos + 1) % capacity
                if availableSamples < capacity {
                    availableSamples += 1
                } else {
                    readPos = (readPos + 1) % capacity
                    overrunCounter += 1
                }
                offset += 2
            }
        }

        // Latency ceiling guard: trim oldest pairs back to targetBufferMs
        if availableSamples > maxAllowedSamples {
            let excess = availableSamples - targetTrimSamples
            let evenExcess = excess - (excess % 2)
            if evenExcess > 0 {
                readPos = (readPos + evenExcess) % capacity
                availableSamples -= evenExcess
                overrunCounter += 1
            }
        }
    }
}
