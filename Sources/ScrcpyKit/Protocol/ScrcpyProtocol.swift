import Foundation
import CryptoKit

public enum ScrcpyVideoCodec: UInt32, Sendable, Codable, CaseIterable {
    case h264 = 0x68323634 // "h264"
    case h265 = 0x68323635 // "h265"
    case av1  = 0x00617631 // "av1"
    case vp8  = 0x00767038 // "vp8"
    case vp9  = 0x00767039 // "vp9"

    public var name: String {
        switch self {
        case .h264: return "H.264（优先延迟）"
        case .h265: return "H.265 / HEVC（高画质低带宽）"
        case .av1:  return "AV1"
        case .vp8:  return "VP8"
        case .vp9:  return "VP9"
        }
    }

    public var serverArgumentValue: String {
        switch self {
        case .h264: return "h264"
        case .h265: return "h265"
        case .av1:  return "av1"
        case .vp8:  return "vp8"
        case .vp9:  return "vp9"
        }
    }
}

public enum ScrcpyAudioCodec: UInt32, Sendable, Codable, CaseIterable {
    case opus = 0x6F707573 // "opus"
    case aac  = 0x00616163 // "aac"
    case flac = 0x666C6163 // "flac"
    case raw  = 0x00726177 // "raw"
}

/// Video decoding & presentation backend selector
public enum ScrcpyRenderBackend: String, Sendable, Codable, CaseIterable {
    case sampleBufferLayer = "sampleBufferLayer"
    case videoToolboxMetal = "videoToolboxMetal"

    public var displayName: String {
        switch self {
        case .sampleBufferLayer: return "AVSampleBuffer 直出（低功耗）"
        case .videoToolboxMetal: return "VideoToolbox + Metal（独立帧统计/最新帧）"
        }
    }
}

/// Curated performance presets aligned with staged verification (start at 60 stable -> 90 -> 120)
public enum ScrcpyPerformanceMode: String, Sendable, Codable, CaseIterable {
    case stable60 = "stable60"
    case balanced90 = "balanced90"
    case highRefresh120 = "highRefresh120"
    case custom = "custom"

    public var displayName: String {
        switch self {
        case .stable60: return "60 稳定"
        case .balanced90: return "90 平衡"
        case .highRefresh120: return "120 高刷"
        case .custom: return "自定义"
        }
    }

    public var recommendedFps: Int {
        switch self {
        case .stable60: return 60
        case .balanced90: return 90
        case .highRefresh120: return 120
        case .custom: return 60
        }
    }

    public var recommendedBitrateMbps: Double {
        switch self {
        case .stable60: return 8.0
        case .balanced90: return 12.0
        case .highRefresh120: return 16.0
        case .custom: return 8.0
        }
    }

    public var recommendedResolution: Int {
        switch self {
        case .stable60: return 1920
        case .balanced90: return 1920
        case .highRefresh120: return 1920
        case .custom: return 1920
        }
    }
}

/// Verified scrcpy-server asset registry preventing protocol/version mismatches.
/// Official scrcpy enforces strict `args[0] == BuildConfig.VERSION_NAME` (`Options.java:327-336`).
public struct ScrcpyServerAsset: Sendable, Equatable {
    public let version: String
    public let sha256: String
    public let protocolFamily: String
    public let data: Data

    public init(version: String, sha256: String, protocolFamily: String, data: Data) {
        self.version = version
        self.sha256 = sha256
        self.protocolFamily = protocolFamily
        self.data = data
    }
}

public enum ScrcpyServerCatalog {
    /// Bundled scrcpy-server.jar verified from 01_ScrcpyKit (scrcpy v4.1, v4.0+ wire protocol, Apache-2.0)
    public static let v4_1_SHA256 = "deacb991ed2509715160ffdc7907e47b4160eb30d1566217e9047fd5b8850cae"
    /// Official upstream scrcpy-server v5.2 prebuilt SHA-256 from 03_scrcpy_Official/doc/build.md (Android 17 API 37.2, Apache-2.0)
    public static let v5_2_SHA256 = "24c077cb675b72adfa759e9d46a561585201a999fba172e196de85c71aae7e56"

    public static func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Identifies a scrcpy-server binary by SHA-256 and guarantees matching CLI version string.
    /// Rejects incompatible legacy v3.1 binaries (`958f0944...`) automatically.
    public static func identify(data: Data, explicitVersionOverride: String? = nil) -> ScrcpyServerAsset? {
        let digest = sha256Hex(of: data)

        // Explicitly reject incompatible legacy v3.1 (old 12-byte codec meta / bit63 config wire protocol)
        if digest.hasPrefix("958f0944a62f23b1") {
            return nil
        }

        if digest == v5_2_SHA256 {
            return ScrcpyServerAsset(version: "5.2", sha256: digest, protocolFamily: "v4.0+/v5.2", data: data)
        }
        if digest == v4_1_SHA256 {
            return ScrcpyServerAsset(version: "4.1", sha256: digest, protocolFamily: "v4.0+", data: data)
        }

        // Allow locally built official v5.2 / v4.x server JARs when version is explicitly declared
        if let override = explicitVersionOverride,
           (override.hasPrefix("4.") || override.hasPrefix("5.")) {
            return ScrcpyServerAsset(version: override, sha256: digest, protocolFamily: "v4.0+ (custom-built)", data: data)
        }
        return nil
    }
}

/// Represents the video stream session metadata sent on start, rotation, resize, or TYPE_RESET_VIDEO.
/// Wire format (scrcpy v4.0+ / v5.2, 12 bytes big-endian):
///   u32 flags (bit 31 = 1 session flag, bit 0 = isClientResize)
///   u32 width
///   u32 height
public struct ScrcpySessionMeta: Sendable, Equatable {
    public let width: Int
    public let height: Int
    public let isClientResize: Bool

    public static let packetSize = 12

    public init?(data: Data) {
        guard data.count >= ScrcpySessionMeta.packetSize else { return nil }

        let (flags, w, h) = data.withUnsafeBytes { raw -> (UInt32, Int, Int) in
            let f = raw.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian
            let width = Int(raw.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian)
            let height = Int(raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).bigEndian)
            return (f, width, height)
        }

        // Bit 31 must be set (0x80000000) for session packet
        guard (flags & 0x80000000) != 0, w > 0, h > 0 else { return nil }

        self.width = w
        self.height = h
        self.isClientResize = (flags & 1) != 0
    }
}

/// Represents a media packet header preceding a video or audio frame (scrcpy v4.0+ / v5.2, 12 bytes big-endian):
///   bit 63 = 0 (media packet)
///   bit 62 = PACKET_FLAG_CONFIG
///   bit 61 = PACKET_FLAG_KEY_FRAME
///   bits 60..0 = u61 PTS (microseconds)
///   u32 packetSize
public struct ScrcpyMediaPacketHeader: Sendable, Equatable {
    public static let headerSize = 12
    public static let maxPacketSize = 64 * 1024 * 1024 // 64 MiB official safety cap

    public let pts: UInt64
    public let isConfig: Bool
    public let isKeyFrame: Bool
    public let packetSize: Int

    public init?(data: Data) {
        guard data.count >= ScrcpyMediaPacketHeader.headerSize else { return nil }

        let (ptsAndFlags, sizeRaw) = data.withUnsafeBytes { raw -> (UInt64, UInt32) in
            let pf = raw.loadUnaligned(fromByteOffset: 0, as: UInt64.self).bigEndian
            let sz = raw.loadUnaligned(fromByteOffset: 8, as: UInt32.self).bigEndian
            return (pf, sz)
        }

        // Bit 63 must be 0 for media packet (1 indicates session packet)
        guard (ptsAndFlags & 0x8000000000000000) == 0 else { return nil }
        let size = Int(sizeRaw)
        guard size >= 0 && size <= Self.maxPacketSize else { return nil }

        self.isConfig = (ptsAndFlags & 0x4000000000000000) != 0
        self.isKeyFrame = (ptsAndFlags & 0x2000000000000000) != 0
        self.pts = ptsAndFlags & 0x1FFFFFFFFFFFFFFF
        self.packetSize = size
    }
}
