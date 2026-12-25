import Foundation
import CoreVideo
import CoreGraphics
import CoreImage
import ImageIO
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Photos)
import Photos
#endif

/// Real NV12 Y-plane luminance histogram snapshot (64 bins normalized 0...1, zero fabricated bars!).
public struct CameraLuminanceHistogram: Sendable, Equatable {
    public let bins: [Float]
    public let meanLuma: Float
    public let clippedHighlightRatio: Float
    public let clippedShadowRatio: Float
    public let sampleTimestamp: TimeInterval

    public init(
        bins: [Float] = Array(repeating: 0, count: 64),
        meanLuma: Float = 0,
        clippedHighlightRatio: Float = 0,
        clippedShadowRatio: Float = 0,
        sampleTimestamp: TimeInterval = 0
    ) {
        self.bins = bins
        self.meanLuma = meanLuma
        self.clippedHighlightRatio = clippedHighlightRatio
        self.clippedShadowRatio = clippedShadowRatio
        self.sampleTimestamp = sampleTimestamp
    }
}

/// Result of a 1-tap camera preview snapshot captured directly from the live decoded NV12 frame.
public struct CameraSnapshotResult: Sendable, Equatable {
    public let fileURL: URL
    public let width: Int
    public let height: Int
    public let savedToPhotos: Bool
    public let photoSaveError: String?

    public init(fileURL: URL, width: Int, height: Int, savedToPhotos: Bool, photoSaveError: String? = nil) {
        self.fileURL = fileURL
        self.width = width
        self.height = height
        self.savedToPhotos = savedToPhotos
        self.photoSaveError = photoSaveError
    }
}

/// Thread-safe, lightweight real-time camera frame analyzer:
/// - Computes genuine 64-bin Y-plane luminance histogram directly from decoded NV12 `CVPixelBuffer` (throttled ~8 Hz, only when enabled).
/// - Retains the single latest real `CVPixelBuffer` for instant 1-tap JPEG preview snapshot export (matching horizontal mirror state).
public final class CameraFrameAnalyzer: @unchecked Sendable {
    private let lock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var latestWidth: Int = 0
    private var latestHeight: Int = 0
    private var histogramEnabledFlag: Bool = false
    private var lastHistogramUptime: TimeInterval = 0
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    public var onHistogramUpdated: (@Sendable (CameraLuminanceHistogram) -> Void)?

    public var isHistogramEnabled: Bool {
        get { lock.withLock { histogramEnabledFlag } }
        set { lock.withLock { histogramEnabledFlag = newValue } }
    }

    public static var snapshotsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dir = docs.appendingPathComponent("Snapshots", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    public init() {}

    public func reset() {
        lock.withLock {
            latestPixelBuffer = nil
            latestWidth = 0
            latestHeight = 0
            lastHistogramUptime = 0
        }
    }

    /// Ingests a real (non-interpolated) decoded NV12 frame from `VideoToolboxDecoder`.
    /// Must stay ultra-fast so it never blocks the hardware decode callback.
    public func ingestRealFrame(_ frame: DecodedVideoFrame) {
        let now = frame.decodedUptime
        let shouldComputeHist: Bool = lock.withLock {
            latestPixelBuffer = frame.pixelBuffer
            latestWidth = frame.width
            latestHeight = frame.height
            guard histogramEnabledFlag, (now - lastHistogramUptime) >= 0.12 else {
                return false
            }
            lastHistogramUptime = now
            return true
        }

        guard shouldComputeHist else { return }
        if let hist = Self.computeNV12LumaHistogram(from: frame.pixelBuffer, timestamp: now) {
            onHistogramUpdated?(hist)
        }
    }

    /// Computes a genuine 64-bin video-range luminance histogram from NV12 plane 0 (Y plane) using strided sampling.
    public static func computeNV12LumaHistogram(
        from pixelBuffer: CVPixelBuffer,
        timestamp: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> CameraLuminanceHistogram? {
        guard CVPixelBufferGetPlaneCount(pixelBuffer) >= 1 else { return nil }
        guard CVPixelBufferLockBaseAddress(pixelBuffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, .readOnly) }

        guard let baseAddr = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0) else { return nil }
        let width = CVPixelBufferGetWidthOfPlane(pixelBuffer, 0)
        let height = CVPixelBufferGetHeightOfPlane(pixelBuffer, 0)
        let bytesPerRow = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        guard width > 0, height > 0, bytesPerRow >= width else { return nil }

        let ptr = baseAddr.assumingMemoryBound(to: UInt8.self)
        let strideX = max(2, width / 160)
        let strideY = max(2, height / 90)

        var counts = [Int](repeating: 0, count: 64)
        var totalSamples = 0
        var lumaSum: Double = 0
        var shadowClips = 0
        var highlightClips = 0

        var y = 0
        while y < height {
            let row = ptr.advanced(by: y * bytesPerRow)
            var x = 0
            while x < width {
                let rawY = row[x]
                // Video-range BT.709 Y (16..235) normalized smoothly into 0..255
                let norm: Int
                if rawY <= 16 {
                    norm = 0
                    shadowClips += 1
                } else if rawY >= 235 {
                    norm = 255
                    highlightClips += 1
                } else {
                    norm = Int(rawY - 16) * 255 / 219
                }
                let bin = min(63, max(0, norm >> 2))
                counts[bin] += 1
                lumaSum += Double(norm)
                totalSamples += 1
                x += strideX
            }
            y += strideY
        }

        guard totalSamples > 0 else { return nil }
        let maxCount = max(1, counts.max() ?? 1)
        let normalizedBins = counts.map { Float($0) / Float(maxCount) }

        return CameraLuminanceHistogram(
            bins: normalizedBins,
            meanLuma: Float(lumaSum / (Double(totalSamples) * 255.0)),
            clippedHighlightRatio: Float(highlightClips) / Float(totalSamples),
            clippedShadowRatio: Float(shadowClips) / Float(totalSamples),
            sampleTimestamp: timestamp
        )
    }

    /// Captures a preview snapshot JPEG from the latest decoded NV12 video frame and saves to `Documents/Snapshots/`.
    public func captureSnapshot(mirrorHorizontal: Bool, saveToPhotos: Bool) async throws -> CameraSnapshotResult {
        let (pixelBuffer, width, height): (CVPixelBuffer?, Int, Int) = lock.withLock {
            (latestPixelBuffer, latestWidth, latestHeight)
        }
        guard let pixelBuffer else {
            throw NSError(
                domain: "CameraFrameAnalyzer",
                code: -1,
                userInfo: [NSLocalizedDescriptionKey: "尚未收到相机画面帧，无法生成预览截图。"]
            )
        }

        var ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        if mirrorHorizontal {
            ciImage = ciImage.transformed(
                by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -ciImage.extent.width, y: 0)
            )
        }

        let extent = ciImage.extent
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let qualityKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let jpegData = ciContext.jpegRepresentation(
            of: ciImage,
            colorSpace: colorSpace,
            options: [qualityKey: 0.94]
        ) else {
            throw NSError(
                domain: "CameraFrameAnalyzer",
                code: -2,
                userInfo: [NSLocalizedDescriptionKey: "JPEG 快照编码失败。"]
            )
        }

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let fileName = "camera_snapshot_\(formatter.string(from: Date())).jpg"
        let fileURL = Self.snapshotsDirectory.appendingPathComponent(fileName)
        try jpegData.write(to: fileURL, options: .atomic)

        var savedPhotos = false
        var photoErr: String?
        if saveToPhotos {
            #if canImport(Photos)
            do {
                try await Self.saveImageToPhotos(fileURL: fileURL)
                savedPhotos = true
            } catch {
                photoErr = error.localizedDescription
            }
            #endif
        }

        return CameraSnapshotResult(
            fileURL: fileURL,
            width: max(width, Int(extent.width)),
            height: max(height, Int(extent.height)),
            savedToPhotos: savedPhotos,
            photoSaveError: photoErr
        )
    }

    #if canImport(Photos)
    private static func saveImageToPhotos(fileURL: URL) async throws {
        let status = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard status == .authorized || status == .limited else {
            throw NSError(
                domain: "CameraFrameAnalyzer",
                code: -3,
                userInfo: [NSLocalizedDescriptionKey: "未获得系统相册写入权限，快照已保留在“文件 App > Scrcpy > Snapshots”。"]
            )
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetChangeRequest.creationRequestForAssetFromImage(atFileURL: fileURL)
        }
    }
    #endif
}
