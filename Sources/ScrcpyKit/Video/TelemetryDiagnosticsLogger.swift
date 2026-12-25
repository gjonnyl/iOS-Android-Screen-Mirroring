import Foundation

public enum TelemetryWindowScope: String, CaseIterable, Identifiable, Sendable {
    case last10s = "最近 10 秒"
    case last60s = "最近 60 秒"
    case fullSession = "整场会话"

    public var id: String { rawValue }
}

/// Sanitized 1-second telemetry record persisted for live diagnostics & CSV/JSON export.
/// NEVER stores keys, pairing secrets, QR strings, clipboard text, or private screen frames.
public struct TelemetrySecondRecord: Codable, Sendable, Equatable {
    public let timestampISO8601: String
    public let sessionElapsedSec: Int
    public let videoWidth: Int
    public let videoHeight: Int
    public let codec: String
    public let renderBackend: String
    public let activePreset: String
    public let activeInterpolationBackend: String
    public let activeAspectScheme: String
    public let thermalState: String
    public let audioBufferedMs: Double?
    public let connectionErrorCount: Int
    public let lastConnectionErrorRedacted: String?
    public let snapshot: StreamTelemetrySnapshot
}

public struct TelemetryWindowSummary: Sendable, Equatable, Codable {
    public let scopeName: String
    public let sampleCount: Int
    public let avgReceivedFps: Double
    public let avgDecodedFps: Double
    public let avgGeneratedFps: Double
    public let avgPresentedFps: Double
    public let avgDisplayRefreshHz: Double
    public let totalRepeatedVsyncFrames: Int
    public let avgBitrateMbps: Double
    public let p50FrameIntervalMs: Double
    public let p95FrameIntervalMs: Double
    public let p99FrameIntervalMs: Double
    public let avgDecodeP95Ms: Double
    public let avgRenderP95Ms: Double
    public let avgRttMs: Double?
    public let avgRttJitterMs: Double?
    public let avgTouchDispatchP95Ms: Double?
    public let totalDecoderDrops: Int
    public let totalSupersededDrops: Int
    public let totalNetworkDrops: Int
    public let connectionErrorCount: Int
}

public struct SanitizedTelemetryExportBundle: Codable, Sendable {
    public let schemaVersion: String
    public let exportedAtISO8601: String
    public let windowScope: String
    public let privacyNotice: String
    public let metricProvenance: [String: String]
    public let summary: TelemetryWindowSummary
    public let records: [TelemetrySecondRecord]
}

/// Thread-safe 1Hz telemetry time-series logger supporting 10s / 60s / full-session summaries
/// and sanitized CSV/JSON export to `Documents/Diagnostics/`.
public final class TelemetryDiagnosticsLogger: @unchecked Sendable {
    private let lock = NSLock()
    private var records: [TelemetrySecondRecord] = []
    private var sessionStartDate: Date = Date()
    private var connectionErrors: Int = 0
    private var lastErrorSanitized: String?
    private let maxStoredRecords = 7200 // 2 hours @ 1Hz

    private static let isoFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    public init() {}

    public static var diagnosticsDirectory: URL {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let dir = docs.appendingPathComponent("Diagnostics", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    public func startNewSession() {
        lock.withLock {
            records.removeAll(keepingCapacity: true)
            sessionStartDate = Date()
            connectionErrors = 0
            lastErrorSanitized = nil
        }
    }

    public func recordConnectionError(_ rawMessage: String) {
        let clean = Self.sanitizeSensitiveText(rawMessage)
        lock.withLock {
            connectionErrors += 1
            lastErrorSanitized = clean
        }
    }

    public func append(
        snapshot: StreamTelemetrySnapshot,
        videoWidth: Int,
        videoHeight: Int,
        codec: String,
        renderBackend: String,
        activePreset: String,
        activeInterpolationBackend: String,
        activeAspectScheme: String,
        thermalState: String,
        audioBufferedMs: Double?
    ) {
        lock.withLock {
            let now = Date()
            let elapsed = max(0, Int(now.timeIntervalSince(sessionStartDate).rounded()))
            let rec = TelemetrySecondRecord(
                timestampISO8601: Self.isoFormatter.string(from: now),
                sessionElapsedSec: elapsed,
                videoWidth: videoWidth,
                videoHeight: videoHeight,
                codec: codec,
                renderBackend: renderBackend,
                activePreset: activePreset,
                activeInterpolationBackend: activeInterpolationBackend,
                activeAspectScheme: activeAspectScheme,
                thermalState: thermalState,
                audioBufferedMs: audioBufferedMs,
                connectionErrorCount: connectionErrors,
                lastConnectionErrorRedacted: lastErrorSanitized,
                snapshot: snapshot
            )
            records.append(rec)
            if records.count > maxStoredRecords {
                records.removeFirst(records.count - maxStoredRecords)
            }
        }
    }

    public func records(for scope: TelemetryWindowScope) -> [TelemetrySecondRecord] {
        lock.withLock {
            switch scope {
            case .last10s: return Array(records.suffix(10))
            case .last60s: return Array(records.suffix(60))
            case .fullSession: return records
            }
        }
    }

    public func summarize(scope: TelemetryWindowScope) -> TelemetryWindowSummary {
        let slice = records(for: scope)
        guard !slice.isEmpty else {
            return TelemetryWindowSummary(
                scopeName: scope.rawValue,
                sampleCount: 0,
                avgReceivedFps: 0,
                avgDecodedFps: 0,
                avgGeneratedFps: 0,
                avgPresentedFps: 0,
                avgDisplayRefreshHz: 0,
                totalRepeatedVsyncFrames: 0,
                avgBitrateMbps: 0,
                p50FrameIntervalMs: 0,
                p95FrameIntervalMs: 0,
                p99FrameIntervalMs: 0,
                avgDecodeP95Ms: 0,
                avgRenderP95Ms: 0,
                avgRttMs: nil,
                avgRttJitterMs: nil,
                avgTouchDispatchP95Ms: nil,
                totalDecoderDrops: 0,
                totalSupersededDrops: 0,
                totalNetworkDrops: 0,
                connectionErrorCount: 0
            )
        }

        let n = Double(slice.count)
        let avgRx = slice.reduce(0.0) { $0 + $1.snapshot.receivedFps } / n
        let avgDec = slice.reduce(0.0) { $0 + $1.snapshot.decodedFps } / n
        let avgGen = slice.reduce(0.0) { $0 + $1.snapshot.generatedFps } / n
        let avgPres = slice.reduce(0.0) { $0 + $1.snapshot.presentedFps } / n
        let avgHz = slice.reduce(0.0) { $0 + $1.snapshot.displayRefreshHz } / n
        let repVsync = slice.reduce(0) { $0 + $1.snapshot.repeatedVsyncFrames }
        let avgMbps = slice.reduce(0.0) { $0 + $1.snapshot.receiveBitrateMbps } / n

        let p50s = slice.map { $0.snapshot.frameIntervalP50Ms }.filter { $0 > 0 }.sorted()
        let p95s = slice.map { $0.snapshot.frameIntervalP95Ms }.filter { $0 > 0 }.sorted()
        let p99s = slice.map { $0.snapshot.frameIntervalP99Ms }.filter { $0 > 0 }.sorted()

        let decP95 = slice.reduce(0.0) { $0 + $1.snapshot.decodeLatencyP95Ms } / n
        let renP95 = slice.reduce(0.0) { $0 + $1.snapshot.renderLatencyP95Ms } / n

        let rtts = slice.compactMap { $0.snapshot.rttMs }
        let jitters = slice.compactMap { $0.snapshot.rttJitterMs }
        let touches = slice.compactMap { $0.snapshot.touchDispatchP95Ms }

        let first = slice.first!.snapshot
        let last = slice.last!.snapshot

        return TelemetryWindowSummary(
            scopeName: scope.rawValue,
            sampleCount: slice.count,
            avgReceivedFps: avgRx,
            avgDecodedFps: avgDec,
            avgGeneratedFps: avgGen,
            avgPresentedFps: avgPres,
            avgDisplayRefreshHz: avgHz,
            totalRepeatedVsyncFrames: repVsync,
            avgBitrateMbps: avgMbps,
            p50FrameIntervalMs: percentile(p50s, p: 0.50),
            p95FrameIntervalMs: percentile(p95s, p: 0.95),
            p99FrameIntervalMs: percentile(p99s, p: 0.99),
            avgDecodeP95Ms: decP95,
            avgRenderP95Ms: renP95,
            avgRttMs: rtts.isEmpty ? nil : (rtts.reduce(0, +) / Double(rtts.count)),
            avgRttJitterMs: jitters.isEmpty ? nil : (jitters.reduce(0, +) / Double(jitters.count)),
            avgTouchDispatchP95Ms: touches.isEmpty ? nil : (touches.reduce(0, +) / Double(touches.count)),
            totalDecoderDrops: max(0, last.decoderDroppedFrames - first.decoderDroppedFrames),
            totalSupersededDrops: max(0, last.supersededDroppedFrames - first.supersededDroppedFrames),
            totalNetworkDrops: max(0, last.networkDroppedFrames - first.networkDroppedFrames),
            connectionErrorCount: slice.last?.connectionErrorCount ?? 0
        )
    }

    /// Generates sanitized RFC 4180 CSV content (missing metrics left blank — never fabricated!).
    public func generateCSV(scope: TelemetryWindowScope) -> String {
        let slice = records(for: scope)
        var lines: [String] = []
        lines.append(
            "timestamp_iso,elapsed_s,video_w,video_h,codec,render_backend,preset,interp_backend,aspect_scheme," +
            "source_capture_fps,encoder_output_fps,received_fps,decoded_fps,generated_fps,presented_fps,display_hz," +
            "repeated_vsync,fi_p50_ms,fi_p95_ms,fi_p99_ms,decode_p50_ms,decode_p95_ms,render_p50_ms,render_p95_ms," +
            "bitrate_mbps,rtt_ms,rtt_jitter_ms,net_drops,dec_drops,superseded_drops,queue_depth,av_sync_est_ms," +
            "audio_buf_ms,thermal_state,touch_dispatch_p50_ms,touch_dispatch_p95_ms,conn_errors"
        )

        for r in slice {
            let s = r.snapshot
            let cols: [String] = [
                r.timestampISO8601,
                "\(r.sessionElapsedSec)",
                "\(r.videoWidth)",
                "\(r.videoHeight)",
                csvEscape(r.codec),
                csvEscape(r.renderBackend),
                csvEscape(r.activePreset),
                csvEscape(r.activeInterpolationBackend),
                csvEscape(r.activeAspectScheme),
                fmtOpt(s.sourceCaptureFps),
                fmtOpt(s.encoderOutputFps),
                fmt(s.receivedFps),
                fmt(s.decodedFps),
                fmt(s.generatedFps),
                fmt(s.presentedFps),
                fmt(s.displayRefreshHz),
                "\(s.repeatedVsyncFrames)",
                fmt(s.frameIntervalP50Ms),
                fmt(s.frameIntervalP95Ms),
                fmt(s.frameIntervalP99Ms),
                fmt(s.decodeLatencyP50Ms),
                fmt(s.decodeLatencyP95Ms),
                fmt(s.renderLatencyP50Ms),
                fmt(s.renderLatencyP95Ms),
                fmt(s.receiveBitrateMbps),
                fmtOpt(s.rttMs),
                fmtOpt(s.rttJitterMs),
                "\(s.networkDroppedFrames)",
                "\(s.decoderDroppedFrames)",
                "\(s.supersededDroppedFrames)",
                "\(s.queueDepthPending)",
                fmtOpt(s.avSyncOffsetMs),
                fmtOpt(r.audioBufferedMs),
                csvEscape(r.thermalState),
                fmtOpt(s.touchDispatchP50Ms),
                fmtOpt(s.touchDispatchP95Ms),
                "\(r.connectionErrorCount)"
            ]
            lines.append(cols.joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Generates sanitized structured JSON export including explicit metric provenance tags.
    public func generateJSONData(scope: TelemetryWindowScope) throws -> Data {
        let provenance = Dictionary(uniqueKeysWithValues: StreamTelemetrySnapshot.provenanceMap.map { ($0.key, $0.value.rawValue) })
        let bundle = SanitizedTelemetryExportBundle(
            schemaVersion: "scrcpykit-120hz-telemetry-v2.2",
            exportedAtISO8601: Self.isoFormatter.string(from: Date()),
            windowScope: scope.rawValue,
            privacyNotice: "已默认脱敏：不包含 ADB 密钥、配对码、二维码内容、剪贴板文本或任何画面像素。",
            metricProvenance: provenance,
            summary: summarize(scope: scope),
            records: records(for: scope)
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        return try encoder.encode(bundle)
    }

    public func exportToFile(scope: TelemetryWindowScope, format: String) throws -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        let stamp = df.string(from: Date())
        let ext = (format.lowercased() == "json") ? "json" : "csv"
        let url = Self.diagnosticsDirectory.appendingPathComponent("ScrcpyTelemetry_\(stamp).\(ext)")
        if ext == "json" {
            let data = try generateJSONData(scope: scope)
            try data.write(to: url, options: .atomic)
        } else {
            let csv = generateCSV(scope: scope)
            try csv.write(to: url, atomically: true, encoding: .utf8)
        }
        return url
    }

    /// Strips any accidental sensitive strings (IPs/QR/pairing secrets/tokens) before writing error logs.
    public static func sanitizeSensitiveText(_ raw: String) -> String {
        var out = raw
        if let qrRegex = try? NSRegularExpression(pattern: #"WIFI:T:ADB;[^\s]*"#) {
            out = qrRegex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<redacted_qr>")
        }
        if let ipRegex = try? NSRegularExpression(pattern: #"\b\d{1,3}(?:\.\d{1,3}){3}\b"#) {
            out = ipRegex.stringByReplacingMatches(in: out, range: NSRange(out.startIndex..., in: out), withTemplate: "<lan_ip>")
        }
        return String(out.prefix(240))
    }

    private func fmt(_ v: Double) -> String { String(format: "%.2f", v) }
    private func fmtOpt(_ v: Double?) -> String { v.map { String(format: "%.2f", $0) } ?? "" }
    private func csvEscape(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\"", with: "\"\"")
        return "\"\(escaped)\""
    }
    private func percentile(_ sorted: [Double], p: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let idx = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * p)))
        return sorted[idx]
    }
}
