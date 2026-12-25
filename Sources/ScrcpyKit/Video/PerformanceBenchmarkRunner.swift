import Foundation
import Combine

/// Requirement ⑨: User-initiated controlled benchmark test plan and honest diagnostic report generator.
/// Never runs automatically in background and never simulates private-app operations.
public enum BenchmarkDurationPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case quick10sSwipe = "10秒滑动对照"
    case sustained10mDynamic = "10分钟持续动态稳态"

    public var id: String { rawValue }

    public var durationSeconds: Int {
        switch self {
        case .quick10sSwipe: return 10
        case .sustained10mDynamic: return 600
        }
    }
}

public struct BenchmarkCaseConfiguration: Identifiable, Codable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let resolution: Int
    public let targetFps: Int
    public let codec: ScrcpyVideoCodec
    public let renderBackend: ScrcpyRenderBackend
    public let interpolationMode: FrameInterpolationMode

    public init(
        id: String? = nil,
        label: String,
        resolution: Int,
        targetFps: Int,
        codec: ScrcpyVideoCodec,
        renderBackend: ScrcpyRenderBackend,
        interpolationMode: FrameInterpolationMode = .off
    ) {
        self.id = id ?? "\(resolution)_\(targetFps)_\(codec.serverArgumentValue)_\(renderBackend.rawValue)_\(interpolationMode.rawValue)"
        self.label = label
        self.resolution = resolution
        self.targetFps = targetFps
        self.codec = codec
        self.renderBackend = renderBackend
        self.interpolationMode = interpolationMode
    }

    /// Standard staged matrix starting from 60FPS native baseline before evaluating high-refresh / resolution / interpolation impact.
    public static var standardComparisonMatrix: [BenchmarkCaseConfiguration] {
        [
            BenchmarkCaseConfiguration(label: "基线 · 1080p / 60FPS / H.264 / VT+Metal / 直通", resolution: 1920, targetFps: 60, codec: .h264, renderBackend: .videoToolboxMetal, interpolationMode: .off),
            BenchmarkCaseConfiguration(label: "高刷 · 720p / 120FPS / H.264 / VT+Metal / 直通", resolution: 1280, targetFps: 120, codec: .h264, renderBackend: .videoToolboxMetal, interpolationMode: .off),
            BenchmarkCaseConfiguration(label: "高刷 · 1080p / 90FPS / H.264 / VT+Metal / 直通", resolution: 1920, targetFps: 90, codec: .h264, renderBackend: .videoToolboxMetal, interpolationMode: .off),
            BenchmarkCaseConfiguration(label: "高刷 · 1080p / 120FPS / H.264 / VT+Metal / 直通", resolution: 1920, targetFps: 120, codec: .h264, renderBackend: .videoToolboxMetal, interpolationMode: .off),
            BenchmarkCaseConfiguration(label: "编码对照 · 1080p / 120FPS / HEVC / VT+Metal / 直通", resolution: 1920, targetFps: 120, codec: .h265, renderBackend: .videoToolboxMetal, interpolationMode: .off),
            BenchmarkCaseConfiguration(label: "渲染对照 · 1080p / 120FPS / H.264 / DisplayLayer / 直通", resolution: 1920, targetFps: 120, codec: .h264, renderBackend: .sampleBufferLayer, interpolationMode: .off),
            BenchmarkCaseConfiguration(label: "画质 · 原尺寸 / 60FPS / HEVC / VT+Metal / 智能补帧", resolution: 0, targetFps: 60, codec: .h265, renderBackend: .videoToolboxMetal, interpolationMode: .appleVTLowLatency)
        ]
    }
}

public struct BenchmarkCaseResult: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let caseConfig: BenchmarkCaseConfiguration
    public let durationPreset: BenchmarkDurationPreset
    public let startedAtISO8601: String
    public let actualSamplesSec: Int
    public let completedFullDuration: Bool
    public let summary: TelemetryWindowSummary
    public let activeInterpolationBackendUsed: String
    public let peakThermalState: String
    public let bottleneckFindings: [String]
    public let recommendations: [String]

    public init(
        id: UUID = UUID(),
        caseConfig: BenchmarkCaseConfiguration,
        durationPreset: BenchmarkDurationPreset,
        startedAtISO8601: String,
        actualSamplesSec: Int,
        completedFullDuration: Bool,
        summary: TelemetryWindowSummary,
        activeInterpolationBackendUsed: String,
        peakThermalState: String,
        bottleneckFindings: [String],
        recommendations: [String]
    ) {
        self.id = id
        self.caseConfig = caseConfig
        self.durationPreset = durationPreset
        self.startedAtISO8601 = startedAtISO8601
        self.actualSamplesSec = actualSamplesSec
        self.completedFullDuration = completedFullDuration
        self.summary = summary
        self.activeInterpolationBackendUsed = activeInterpolationBackendUsed
        self.peakThermalState = peakThermalState
        self.bottleneckFindings = bottleneckFindings
        self.recommendations = recommendations
    }
}

/// Pure analyzer attributing real bottlenecks strictly from measured telemetry (never fabricates claims).
public enum BenchmarkBottleneckAnalyzer {
    public static func analyze(
        config: BenchmarkCaseConfiguration,
        summary: TelemetryWindowSummary,
        peakThermalState: String
    ) -> (findings: [String], recommendations: [String]) {
        var findings: [String] = []
        var recs: [String] = []

        guard summary.sampleCount >= 3 else {
            return (
                ["样本数不足（\(summary.sampleCount) 秒），无法下结论。"],
                ["请在安卓端保持连续动态滚动画面并完整采集至少 10 秒后再评估。"]
            )
        }

        if summary.avgReceivedFps < 15.0 && summary.totalDecoderDrops == 0 && summary.totalNetworkDrops == 0 {
            findings.append(String(format: "测试期间安卓画面大多静态（平均收帧 %.1f FPS），属正常变化驱动出帧，无法测得满载高刷上限。", summary.avgReceivedFps))
            recs.append("请在测试期间保持同一持续动态场景（如列表匀速滑动或 120Hz 动画测试页）。")
        } else {
            if config.targetFps >= 120 && summary.avgDisplayRefreshHz < 110.0 {
                findings.append(String(format: "iOS 屏幕实测刷新率仅 %.1f Hz（可能受低电量模式、非 ProMotion 屏或温控限制）。", summary.avgDisplayRefreshHz))
                recs.append("关闭低电量模式、确认 ProMotion 机型并改善散热后重测。")
            }
            if summary.avgReceivedFps < Double(config.targetFps) * 0.85 {
                findings.append(String(format: "安卓源端/网络收帧（%.1f FPS）低于目标（%d FPS），瓶颈在安卓采集编码上限或局域网传输。", summary.avgReceivedFps, config.targetFps))
                recs.append("检查安卓是否开启高刷模式、关闭省电，或先测 720p/1080p 与更低码率以分离网络与编码瓶颈。")
            }
            if summary.avgDecodeP95Ms > 8.0 {
                findings.append(String(format: "iOS 硬件解码 P95 耗时偏高（%.1f ms）。", summary.avgDecodeP95Ms))
                recs.append("尝试关闭原尺寸或切换 H.264 / DisplayLayer 进行对照。")
            }
            if summary.avgRenderP95Ms > 6.0 {
                findings.append(String(format: "GPU 渲染/补帧 P95 耗时偏高（%.1f ms）。", summary.avgRenderP95Ms))
                recs.append("电竞场景建议关闭智能补帧，切回「电竞超低延迟」原生直通。")
            }
            if let rtt = summary.avgRttMs, rtt > 25.0 {
                findings.append(String(format: "局域网 ADB RTT 偏高（均值 %.1f ms，抖动 %.1f ms）。", rtt, summary.avgRttJitterMs ?? 0))
                recs.append("建议两端靠近 5GHz/6GHz Wi-Fi 路由器并避开 2.4GHz 干扰。")
            }
            if summary.totalDecoderDrops > 5 || summary.totalSupersededDrops > 15 {
                findings.append("存在丢帧/被最新帧替代（解码丢 \(summary.totalDecoderDrops) / 替旧 \(summary.totalSupersededDrops)）。")
                recs.append("可适当下调码率或分辨率以稳定帧间隔 P95/P99。")
            }
            if peakThermalState.contains("较热") || peakThermalState.contains("过热") {
                findings.append("测试期间触发机身升温（峰值：\(peakThermalState)），可能导致系统限频。")
                recs.append("长时高刷建议改用 90 平衡档或使用散热背夹。")
            }
        }

        if findings.isEmpty {
            findings.append(String(format: "当前样本表现平稳：收帧 %.1f / 独立呈现 %.1f FPS（屏 %.1f Hz），帧间隔 P95 %.1f ms。", summary.avgReceivedFps, summary.avgPresentedFps, summary.avgDisplayRefreshHz, summary.p95FrameIntervalMs))
            recs.append("可继续对比更高档位或执行 10 分钟持续动态稳态测试确认温控余量。")
        }
        return (findings, recs)
    }

    public static func renderMarkdownReport(results: [BenchmarkCaseResult]) -> String {
        var md = "# ScrcpyKit-120Hz 实机性能诊断报告\n\n"
        md += "> 本报告全部数据均来自真机实时采集，绝不含未测估算的“达标”声明；未上报字段留空。\n\n"
        md += "| 测试场景 | 时长(s) | 收帧FPS | 硬解FPS | 生成FPS | 独立呈现FPS | 屏幕Hz | 帧间隔P95/P99(ms) | 解码P95(ms) | RTT(ms) | 峰值温控 |\n"
        md += "|---|---:|---:|---:|---:|---:|---:|---|---:|---:|---|\n"
        for r in results {
            let s = r.summary
            let rttStr = s.avgRttMs.map { String(format: "%.1f", $0) } ?? "--"
            md += "| \(r.caseConfig.label) | \(r.actualSamplesSec) | \(String(format: "%.1f", s.avgReceivedFps)) | \(String(format: "%.1f", s.avgDecodedFps)) | \(String(format: "%.1f", s.avgGeneratedFps)) | \(String(format: "%.1f", s.avgPresentedFps)) | \(String(format: "%.1f", s.avgDisplayRefreshHz)) | \(String(format: "%.1f/%.1f", s.p95FrameIntervalMs, s.p99FrameIntervalMs)) | \(String(format: "%.1f", s.avgDecodeP95Ms)) | \(rttStr) | \(r.peakThermalState) |\n"
        }
        md += "\n## 卡顿来源分析与优化建议\n"
        for r in results {
            md += "\n### \(r.caseConfig.label)（\(r.durationPreset.rawValue)）\n"
            md += "- 补帧实际后端：\(r.activeInterpolationBackendUsed)\n"
            for f in r.bottleneckFindings { md += "- 诊断：\(f)\n" }
            for rec in r.recommendations { md += "- 建议：\(rec)\n" }
        }
        return md
    }
}

/// Manages user-initiated single-case or sequential benchmark runs against the active live session.
@MainActor
public final class PerformanceBenchmarkRunner: ObservableObject {
    @Published public private(set) var isRunning: Bool = false
    @Published public private(set) var activeCase: BenchmarkCaseConfiguration?
    @Published public private(set) var elapsedSeconds: Int = 0
    @Published public private(set) var targetSeconds: Int = 10
    @Published public private(set) var statusPrompt: String = "点击下方测试方案开始实测（需先建立连接，测试期间请在安卓端保持连续动态画面）"
    @Published public private(set) var completedResults: [BenchmarkCaseResult] = []

    private var runTask: Task<Void, Never>?
    private var activeRecords: [TelemetrySecondRecord] = []
    private var activeStartISO: String = ""
    private var activePresetDuration: BenchmarkDurationPreset = .quick10sSwipe
    private var activeInterpBackend: String = "原生直通"
    private var peakThermal: String = "正常"

    public init() {}

    public func startCase(
        _ config: BenchmarkCaseConfiguration,
        duration: BenchmarkDurationPreset,
        activeInterpolationBackend: String
    ) {
        stopAndFinalizeIfNeeded()
        self.activeCase = config
        self.activePresetDuration = duration
        self.targetSeconds = duration.durationSeconds
        self.elapsedSeconds = 0
        self.activeRecords = []
        self.activeInterpBackend = activeInterpolationBackend
        self.peakThermal = DisplayCapabilities.shared.thermalStateDescription
        self.activeStartISO = ISO8601DateFormatter().string(from: Date())
        self.isRunning = true
        self.statusPrompt = "正在采集「\(config.label)」(\(duration.rawValue))：请保持同一动态画面（例如持续均匀滑动列表）..."

        runTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled, self.isRunning else { break }
                self.elapsedSeconds += 1
                let curThermal = DisplayCapabilities.shared.thermalStateDescription
                if Self.thermalRank(curThermal) > Self.thermalRank(self.peakThermal) {
                    self.peakThermal = curThermal
                }
                if self.elapsedSeconds >= self.targetSeconds {
                    self.finalizeCurrentCase(completedFull: true)
                    break
                }
            }
        }
    }

    /// Fed once per second by `ScrcpyClient` while a benchmark run is active.
    public func ingestSecondSample(_ record: TelemetrySecondRecord) {
        guard isRunning else { return }
        activeRecords.append(record)
        activeInterpBackend = record.activeInterpolationBackend
        if Self.thermalRank(record.thermalState) > Self.thermalRank(peakThermal) {
            peakThermal = record.thermalState
        }
    }

    public func stopAndFinalizeIfNeeded() {
        runTask?.cancel()
        runTask = nil
        if isRunning {
            finalizeCurrentCase(completedFull: elapsedSeconds >= targetSeconds)
        }
    }

    public func clearResults() {
        completedResults.removeAll()
    }

    public func exportMarkdownReport() throws -> URL {
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd_HHmmss"
        let url = TelemetryDiagnosticsLogger.diagnosticsDirectory
            .appendingPathComponent("ScrcpyBenchmarkReport_\(df.string(from: Date())).md")
        let md = BenchmarkBottleneckAnalyzer.renderMarkdownReport(results: completedResults)
        try md.write(to: url, atomically: true, encoding: .utf8)
        return url
    }

    private func finalizeCurrentCase(completedFull: Bool) {
        guard let cfg = activeCase else {
            isRunning = false
            return
        }
        let tempLogger = TelemetryDiagnosticsLogger()
        for r in activeRecords {
            tempLogger.append(
                snapshot: r.snapshot,
                videoWidth: r.videoWidth,
                videoHeight: r.videoHeight,
                codec: r.codec,
                renderBackend: r.renderBackend,
                activePreset: r.activePreset,
                activeInterpolationBackend: r.activeInterpolationBackend,
                activeAspectScheme: r.activeAspectScheme,
                thermalState: r.thermalState,
                audioBufferedMs: r.audioBufferedMs
            )
        }
        let summary = tempLogger.summarize(scope: .fullSession)
        let analysis = BenchmarkBottleneckAnalyzer.analyze(
            config: cfg,
            summary: summary,
            peakThermalState: peakThermal
        )
        let result = BenchmarkCaseResult(
            caseConfig: cfg,
            durationPreset: activePresetDuration,
            startedAtISO8601: activeStartISO,
            actualSamplesSec: activeRecords.count,
            completedFullDuration: completedFull,
            summary: summary,
            activeInterpolationBackendUsed: activeInterpBackend,
            peakThermalState: peakThermal,
            bottleneckFindings: analysis.findings,
            recommendations: analysis.recommendations
        )
        completedResults.insert(result, at: 0)
        isRunning = false
        activeCase = nil
        statusPrompt = completedFull
            ? "测试完成：\(cfg.label)（共采集 \(result.actualSamplesSec) 秒真实数据）"
            : "测试已提前停止并保留已采集的 \(result.actualSamplesSec) 秒真实数据"
    }

    private static func thermalRank(_ desc: String) -> Int {
        if desc.contains("过热") { return 3 }
        if desc.contains("较热") { return 2 }
        if desc.contains("温热") { return 1 }
        return 0
    }
}
