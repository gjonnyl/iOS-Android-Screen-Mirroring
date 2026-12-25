import SwiftUI
import ScrcpyKit

/// Requirements ④ & ⑨:
/// - Real-time diagnostics dashboard with 10s / 60s / Full-session summaries, explicit metric provenance tags,
///   and sanitized CSV/JSON time-series export (NEVER logs keys, clipboard, QR, or private frames).
/// - User-initiated one-click benchmark matrix (10s swipe & 10m sustained dynamic) with honest bottleneck attribution & Markdown report export.
public struct DiagnosticsDashboardView: View {
    @ObservedObject public var client: ScrcpyClient
    @ObservedObject private var benchmark: PerformanceBenchmarkRunner
    @ObservedObject private var displayCaps = DisplayCapabilities.shared
    @Environment(\.dismiss) private var dismiss

    @State private var selectedSection: Int = 0
    @State private var windowScope: TelemetryWindowScope = .last10s
    @State private var benchmarkDuration: BenchmarkDurationPreset = .quick10sSwipe
    @State private var exportedFileURL: URL?
    @State private var showShareSheet: Bool = false
    @State private var exportNotice: String?

    public init(client: ScrcpyClient) {
        self.client = client
        self._benchmark = ObservedObject(wrappedValue: client.benchmarkRunner)
    }

    public var body: some View {
        NavigationStack {
            VStack(spacing: 10) {
                Picker("视图", selection: $selectedSection) {
                    Text("实时监控与导出").tag(0)
                    Text("一键性能诊断").tag(1)
                }
                .pickerStyle(.segmented)
                .padding(.horizontal)
                .padding(.top, 6)

                if let exportNotice {
                    Text(exportNotice)
                        .font(.caption.bold())
                        .foregroundColor(.green)
                        .padding(.horizontal)
                }

                if selectedSection == 0 {
                    telemetrySection
                } else {
                    benchmarkSection
                }
            }
            .navigationTitle("性能监控与一键诊断")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            #if canImport(UIKit)
            .sheet(isPresented: $showShareSheet) {
                if let url = exportedFileURL {
                    DiagnosticsShareSheet(url: url)
                }
            }
            #endif
        }
    }

    // MARK: - Requirement ④ Live Telemetry & Sanitized Export

    private var telemetrySection: some View {
        let summary = client.telemetryLogger.summarize(scope: windowScope)
        let snap = client.telemetrySnapshot

        return List {
            Section {
                Picker("统计窗口", selection: $windowScope) {
                    ForEach(TelemetryWindowScope.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }
                .pickerStyle(.segmented)

                Text("采集样本：\(summary.sampleCount) 秒 · 当前模式：\(client.activeDualPreset.displayName) · 补帧后端：\(client.activeInterpolationBackendLabel)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            } header: {
                Text("窗口范围（默认脱敏，不记录密钥/剪贴板/二维码/画面）")
            }

            Section("帧率与刷新率分解") {
                metricRow("源端采集 FPS", value: fmtOpt(snap.sourceCaptureFps), source: .unavailable)
                metricRow("安卓编码输出 FPS", value: fmtOpt(snap.encoderOutputFps), source: .unavailable)
                metricRow("网络接收真实 FPS", value: String(format: "%.1f FPS", summary.avgReceivedFps), source: .directMeasured)
                metricRow("iOS 硬解 FPS", value: snap.isDirectLayerMode ? "直出层" : String(format: "%.1f FPS", summary.avgDecodedFps), source: .directMeasured)
                metricRow("补帧生成 FPS", value: String(format: "%.1f FPS", summary.avgGeneratedFps), source: .directMeasured)
                metricRow("独立显示 FPS（去重）", value: String(format: "%.1f FPS", summary.avgPresentedFps), source: .directMeasured)
                metricRow("屏幕实测刷新率", value: String(format: "%.1f Hz（硬件上限 %d Hz）", summary.avgDisplayRefreshHz, displayCaps.hardwareMaxRefreshHz), source: .directMeasured)
                metricRow("窗口内重复 VSync 帧", value: "\(summary.totalRepeatedVsyncFrames) 帧", source: .directMeasured)
            }

            Section("帧节奏、耗时、网络与队列") {
                metricRow("帧间隔 P50 / P95 / P99", value: String(format: "%.1f / %.1f / %.1f ms", summary.p50FrameIntervalMs, summary.p95FrameIntervalMs, summary.p99FrameIntervalMs), source: .directMeasured)
                metricRow("解码耗时 P95", value: snap.isDirectLayerMode ? "直出层不可见" : String(format: "%.2f ms", summary.avgDecodeP95Ms), source: .directMeasured)
                metricRow("GPU 渲染耗时 P95", value: String(format: "%.2f ms", summary.avgRenderP95Ms), source: .directMeasured)
                metricRow("接收码率", value: String(format: "%.2f Mbps", summary.avgBitrateMbps), source: .directMeasured)
                metricRow("局域网 ADB RTT / 抖动", value: summary.avgRttMs.map { String(format: "%.1f ms / %.1f ms", $0, summary.avgRttJitterMs ?? 0) } ?? "未采样", source: .directMeasured)
                metricRow("丢帧（网络 / 解码 / 替旧）", value: "\(summary.totalNetworkDrops) / \(summary.totalDecoderDrops) / \(summary.totalSupersededDrops)", source: .directMeasured)
                metricRow("待渲染队列深度", value: "\(snap.queueDepthPending)", source: .directMeasured)
                metricRow("音视频同步偏移", value: snap.avSyncOffsetMs.map { String(format: "%+.1f ms", $0) } ?? "音频未启用", source: snap.avSyncOffsetMs == nil ? .unavailable : .estimated)
                metricRow("触控本地派发耗时 P95", value: summary.avgTouchDispatchP95Ms.map { String(format: "%.2f ms", $0) } ?? "暂无触控样本", source: .directMeasured)
                metricRow("机身温控 / 连接错误", value: "\(displayCaps.thermalStateDescription) · 错误 \(summary.connectionErrorCount) 次", source: .directMeasured)
            }

            Section("脱敏时序日志导出（保存至 文件 App / Diagnostics）") {
                HStack(spacing: 12) {
                    Button(action: { exportTelemetry(format: "csv") }) {
                        Label("导出 CSV", systemImage: "tablecells")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)

                    Button(action: { exportTelemetry(format: "json") }) {
                        Label("导出 JSON", systemImage: "curlybraces")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }
            }
        }
    }

    // MARK: - Requirement ⑨ One-Click Performance Benchmark & Report

    private var benchmarkSection: some View {
        List {
            Section {
                Picker("单组测试时长", selection: $benchmarkDuration) {
                    ForEach(BenchmarkDurationPreset.allCases) { p in
                        Text(p.rawValue).tag(p)
                    }
                }
                .pickerStyle(.segmented)

                Text(benchmark.statusPrompt)
                    .font(.caption)
                    .foregroundColor(benchmark.isRunning ? .accentColor : .secondary)

                if benchmark.isRunning {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: Double(benchmark.elapsedSeconds), total: Double(max(1, benchmark.targetSeconds)))
                        HStack {
                            Text("已采集 \(benchmark.elapsedSeconds) / \(benchmark.targetSeconds) 秒")
                                .font(.caption.monospacedDigit())
                            Spacer()
                            Button("提前结束并生成结果") {
                                benchmark.stopAndFinalizeIfNeeded()
                            }
                            .font(.caption.bold())
                            .foregroundColor(.red)
                        }
                    }
                } else if client.state != .mirroring {
                    Text("⚠️ 请先建立安卓远控连接进入画面后，再由您手动点击启动以下测试预案（本工具绝不在后台模拟私人应用操作）。")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            } header: {
                Text("同一动态场景受控对比预案（先验 60FPS 基线，再评高刷与补帧）")
            }

            Section("标准对比测试组合（点击启动）") {
                ForEach(BenchmarkCaseConfiguration.standardComparisonMatrix) { item in
                    Button(action: {
                        client.runUserInitiatedBenchmark(item, duration: benchmarkDuration)
                    }) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.label)
                                    .font(.caption.bold())
                                    .foregroundColor(.primary)
                                Text("分辨率: \(item.resolution == 0 ? "原尺寸" : "\(item.resolution)p") · 目标 \(item.targetFps)FPS · \(item.codec.serverArgumentValue.uppercased()) · \(item.interpolationMode == .off ? "直通" : "智能补帧")")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Image(systemName: "play.circle.fill")
                                .foregroundColor(client.state == .mirroring && !benchmark.isRunning ? .accentColor : .gray)
                        }
                    }
                    .disabled(client.state != .mirroring || benchmark.isRunning)
                }
            }

            if !benchmark.completedResults.isEmpty {
                Section {
                    ForEach(benchmark.completedResults) { res in
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(res.caseConfig.label)
                                    .font(.caption.bold())
                                Spacer()
                                Text("\(res.actualSamplesSec)s")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.secondary)
                            }
                            Text(String(
                                format: "收帧 %.1f · 硬解 %.1f · 补帧 %.1f · 独立呈现 %.1f FPS · 屏 %.1f Hz · 帧间隔 P95 %.1fms",
                                res.summary.avgReceivedFps,
                                res.summary.avgDecodedFps,
                                res.summary.avgGeneratedFps,
                                res.summary.avgPresentedFps,
                                res.summary.avgDisplayRefreshHz,
                                res.summary.p95FrameIntervalMs
                            ))
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundColor(.accentColor)

                            ForEach(res.bottleneckFindings, id: \.self) { finding in
                                Text("• 诊断：\(finding)")
                                    .font(.caption2)
                            }
                            ForEach(res.recommendations, id: \.self) { rec in
                                Text("→ 建议：\(rec)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }

                    HStack {
                        Button(action: exportBenchmarkReport) {
                            Label("导出 Markdown 报告", systemImage: "doc.text")
                        }
                        .buttonStyle(.borderedProminent)

                        Spacer()

                        Button("清空历史", role: .destructive) {
                            benchmark.clearResults()
                        }
                    }
                } header: {
                    Text("实测对比结果（共 \(benchmark.completedResults.count) 组）")
                }
            }
        }
    }

    private func metricRow(_ title: String, value: String, source: MetricSourceKind) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.caption.bold())
                Text(source.rawValue)
                    .font(.system(size: 9, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(sourceColor(source).opacity(0.16))
                    .foregroundColor(sourceColor(source))
                    .cornerRadius(4)
            }
            Spacer()
            Text(value)
                .font(.system(.caption, design: .monospaced))
                .foregroundColor(.primary)
                .multilineTextAlignment(.trailing)
        }
    }

    private func sourceColor(_ s: MetricSourceKind) -> Color {
        switch s {
        case .directMeasured: return .green
        case .deviceReported: return .blue
        case .estimated: return .orange
        case .unavailable: return .secondary
        }
    }

    private func fmtOpt(_ v: Double?) -> String {
        v.map { String(format: "%.1f FPS", $0) } ?? "未上报（不伪造）"
    }

    private func exportTelemetry(format: String) {
        do {
            let url = try client.telemetryLogger.exportToFile(scope: windowScope, format: format)
            exportedFileURL = url
            exportNotice = "已导出：\(url.lastPathComponent)"
            showShareSheet = true
        } catch {
            exportNotice = "导出失败：\(error.localizedDescription)"
        }
    }

    private func exportBenchmarkReport() {
        do {
            let url = try benchmark.exportMarkdownReport()
            exportedFileURL = url
            exportNotice = "已导出诊断报告：\(url.lastPathComponent)"
            showShareSheet = true
        } catch {
            exportNotice = "导出失败：\(error.localizedDescription)"
        }
    }
}

#if canImport(UIKit)
import UIKit

private struct DiagnosticsShareSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
