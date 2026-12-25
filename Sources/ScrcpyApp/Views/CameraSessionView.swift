import SwiftUI
import Combine
import ScrcpyKit
#if os(iOS)
import CoreMotion
import UIKit
#endif

/// Real CoreMotion horizon level monitor (zero simulated tilt!).
/// Uses a nonisolated holder for `CMMotionManager` so Swift 6 deinit has zero concurrency warnings.
@MainActor
private final class HorizonMotionMonitor: ObservableObject {
    @Published var tiltDegrees: Double = 0.0
    @Published var isFlat: Bool = false
    @Published var isAvailable: Bool = false

    #if os(iOS)
    private final class MotionHolder: @unchecked Sendable {
        let manager = CMMotionManager()
        deinit { manager.stopDeviceMotionUpdates() }
    }
    private let holder = MotionHolder()
    #endif

    func start() {
        #if os(iOS)
        guard holder.manager.isDeviceMotionAvailable else {
            isAvailable = false
            return
        }
        isAvailable = true
        holder.manager.deviceMotionUpdateInterval = 1.0 / 30.0
        holder.manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let motion else { return }
            let gx = motion.gravity.x
            let gy = motion.gravity.y
            let gz = motion.gravity.z
            let flat = abs(gz) > 0.92
            // Compute signed tilt relative to nearest 90° cardinal axis (works in both Portrait & Landscape!)
            let rawDeg = atan2(gx, -gy) * 180.0 / .pi
            let nearestCardinal = (rawDeg / 90.0).rounded() * 90.0
            let relativeDeg = rawDeg - nearestCardinal
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isFlat = flat
                self.tiltDegrees = relativeDeg
            }
        }
        #else
        isAvailable = false
        #endif
    }

    func stop() {
        #if os(iOS)
        holder.manager.stopDeviceMotionUpdates()
        #endif
    }
}

private struct ShareSnapshotWrapper: Identifiable {
    let id = UUID()
    let url: URL
}

/// Dedicated Camera Streaming viewfinder (`videoSource == .camera`) — completely separated from `MirrorSessionView`.
/// Features: collapsible photography toolbar, lens switcher, zoom, torch (only when supported), horizontal mirror,
/// rule-of-thirds grid, real CoreMotion horizon level, real NV12 Y-plane luminance histogram, real FPS/A-V sync HUD,
/// 1-tap preview snapshot, lossless MP4 recording, and explicitly authorized Screen-Off Photography with local stop controls.
/// Contains ZERO screen-mirroring UI (no virtual display, no 3-button nav bar, no game gestures, no main-display resize).
public struct CameraSessionView: View {
    @ObservedObject public var client: ScrcpyClient
    @ObservedObject private var cameraManager = CameraProfileManager.shared
    @StateObject private var horizon = HorizonMotionMonitor()

    @State private var isToolbarCollapsed: Bool = false
    @State private var showGridOverlay: Bool = true
    @State private var showHorizonLevel: Bool = true
    @State private var showHistogram: Bool = false
    @State private var showFpsHud: Bool = true

    @State private var showScreenOffAuthAlert: Bool = false
    @State private var showCapabilityMatrixSheet: Bool = false
    @State private var showDiagnosticsSheet: Bool = false
    @State private var shareSnapshot: ShareSnapshotWrapper?
    @State private var lastSnapshotURL: URL?
    @State private var isRecording: Bool = false
    @State private var recordingElapsedSec: Int = 0
    @State private var recordingTimerTask: Task<Void, Never>?
    @State private var shutterFlashOpacity: Double = 0.0
    @State private var toastMessage: String?

    public init(client: ScrcpyClient) {
        self.client = client
    }

    private var activeLens: AndroidCameraCapability? {
        cameraManager.selectedCameraCapability
    }

    private var canUseTorch: Bool {
        activeLens?.hasFlash != false
    }

    private var activeLensBadgeText: String {
        if let lens = activeLens {
            return "镜头 \(lens.id) · \(lens.facing.displayName)"
        }
        if let cid = client.cameraId, !cid.isEmpty {
            return "镜头 \(cid)"
        }
        return client.cameraFacing.displayName
    }

    public var body: some View {
        GeometryReader { geo in
            ZStack {
                Color.black.ignoresSafeArea()

                // 1. Live uncropped camera viewfinder (VideoToolbox + Metal + zero-overhead horizontal mirror)
                ScrcpyVideoView(
                    session: client,
                    mirrorHorizontal: client.isCameraPreviewMirrored,
                    overrideFramingMode: .aspectFit,
                    overrideRespectSafeArea: false
                )
                .ignoresSafeArea()

                // 2. Non-blocking photography composition overlays (Rule-of-Thirds Grid & Real CoreMotion Horizon Level)
                if showGridOverlay {
                    ruleOfThirdsOverlay(in: geo.size)
                        .allowsHitTesting(false)
                }

                if showHorizonLevel {
                    horizonLevelOverlay
                        .allowsHitTesting(false)
                }

                // 3. Shutter flash feedback on 1-tap preview snapshot
                if shutterFlashOpacity > 0.01 {
                    Color.white
                        .opacity(shutterFlashOpacity)
                        .ignoresSafeArea()
                        .allowsHitTesting(false)
                }

                // 4. Reconnecting overlay
                if case .reconnecting(let attempt, let maxAttempts, let reason) = client.state {
                    VStack(spacing: 12) {
                        ProgressView().tint(.white).scaleEffect(1.2)
                        Text("相机连接中断，正在重连 (\(attempt)/\(maxAttempts))...")
                            .font(.headline)
                            .foregroundColor(.white)
                        Text(reason)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.8))
                        Button("立即停止") { stopCameraAndExit() }
                            .buttonStyle(.borderedProminent)
                            .tint(.red)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial)
                    .cornerRadius(16)
                    .zIndex(20)
                }

                // 5. Collapsible Photography HUD & Control Chrome
                VStack(spacing: 10) {
                    topPhotographyBar

                    // Authorized Screen-Off Photography visible status banner + 1-tap restore/stop
                    screenOffPhotographyBanner

                    // Real FPS HUD & Real NV12 Luma Histogram strip
                    if showFpsHud || showHistogram {
                        HStack(alignment: .top, spacing: 10) {
                            if showFpsHud {
                                realCameraFpsHudCard
                            }
                            Spacer(minLength: 0)
                            if showHistogram {
                                realLuminanceHistogramCard
                            }
                        }
                        .padding(.horizontal, 14)
                    }

                    Spacer()

                    if let toast = toastMessage {
                        Text(toast)
                            .font(.caption.bold())
                            .foregroundColor(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.black.opacity(0.76))
                            .cornerRadius(18)
                            .transition(.opacity)
                    }

                    if !isToolbarCollapsed {
                        bottomPhotographyControlDock
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    } else {
                        collapsedToolbarPill
                            .transition(.opacity)
                    }
                }
                .padding(.top, max(8, geo.safeAreaInsets.top > 0 ? 4 : 10))
                .padding(.bottom, 10)
            }
        }
        .statusBarHidden(isToolbarCollapsed)
        .onAppear {
            let p = cameraManager.activeProfile
            showGridOverlay = p.showGridOverlay
            showHorizonLevel = p.showHorizonLevel
            showHistogram = p.showHistogram
            showFpsHud = p.showFpsHud
            client.isCameraHistogramEnabled = showHistogram
            if showHorizonLevel { horizon.start() }
        }
        .onDisappear {
            horizon.stop()
            stopRecordingTimer()
            client.isCameraHistogramEnabled = false
        }
        .onChange(of: showHorizonLevel) { enabled in
            cameraManager.activeProfile.showHorizonLevel = enabled
            if enabled { horizon.start() } else { horizon.stop() }
        }
        .onChange(of: showHistogram) { enabled in
            cameraManager.activeProfile.showHistogram = enabled
            client.isCameraHistogramEnabled = enabled
        }
        .onChange(of: showGridOverlay) { enabled in
            cameraManager.activeProfile.showGridOverlay = enabled
        }
        .onChange(of: showFpsHud) { enabled in
            cameraManager.activeProfile.showFpsHud = enabled
        }
        .alert("本机明确授权：开启息屏摄影模式？", isPresented: $showScreenOffAuthAlert) {
            Button("明确授权并关闭实体屏") {
                cameraManager.activeProfile.screenOffPhotographyAuthorized = true
                cameraManager.saveCurrentState()
                client.setCameraScreenOffPhotography(true, explicitlyAuthorized: true)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(
                "将在 Android 15+ 系统支持时关闭安卓实体显示 0 并持续相机取景：\n" +
                "• 保留安卓系统相机/麦克风隐私提示与本地通知，不进行隐藏采集；\n" +
                "• 可随时按安卓电源键或点击「恢复亮屏 / 断开」停止并恢复原显示；\n" +
                "• 若系统不允许息屏采集，3 秒内自动恢复亮屏并降级。"
            )
        }
        .sheet(isPresented: $showCapabilityMatrixSheet) {
            CameraCapabilityMatrixSheet()
        }
        .sheet(isPresented: $showDiagnosticsSheet) {
            DiagnosticsDashboardView(client: client)
        }
        #if canImport(UIKit)
        .sheet(item: $shareSnapshot) { wrapper in
            CameraShareSheet(items: [wrapper.url])
        }
        #endif
    }

    // MARK: - Top Photography Bar

    private var topPhotographyBar: some View {
        HStack(spacing: 8) {
            Button(action: { stopCameraAndExit() }) {
                Label("停止", systemImage: "xmark.circle.fill")
                    .font(.caption.bold())
                    .foregroundColor(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.red.opacity(0.85))
                    .cornerRadius(16)
            }
            .buttonStyle(.plain)

            // Dynamic Lens Switcher Menu
            Menu {
                let cams = cameraManager.activeDiscoveredCameras
                if cams.isEmpty {
                    ForEach(ScrcpyCameraFacing.allCases, id: \.self) { facing in
                        Button(facing.displayName) {
                            cameraManager.activeProfile.cameraId = nil
                            cameraManager.activeProfile.cameraFacing = facing
                            cameraManager.saveCurrentState()
                            client.cameraId = nil
                            client.cameraFacing = facing
                            client.reconnectWithUpdatedParameters(reason: "切换至\(facing.displayName)")
                        }
                    }
                } else {
                    ForEach(cams) { cam in
                        Button {
                            cameraManager.selectCamera(cam)
                            client.switchCameraLens(to: cam)
                        } label: {
                            HStack {
                                Text("\(cam.displayTitle) (\(cam.sensorAspectRatioString))")
                                if client.cameraId == cam.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "camera.rotate.fill")
                        .font(.caption)
                    Text(activeLensBadgeText)
                        .font(.caption.bold())
                        .lineLimit(1)
                    if let dims = client.videoDimensions, dims.width > 0 {
                        Text("\(Int(dims.width))×\(Int(dims.height))")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundColor(.white.opacity(0.8))
                    }
                }
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.black.opacity(0.65))
                .cornerRadius(16)
            }

            Spacer(minLength: 4)

            // Quick Overlay Menu (Grid / Horizon / Histogram / FPS HUD / Protocol Info)
            Menu {
                Toggle("九宫格构图线", isOn: $showGridOverlay)
                Toggle("水平参考仪", isOn: $showHorizonLevel)
                Toggle("实时亮度直方图", isOn: $showHistogram)
                Toggle("真实帧率 HUD", isOn: $showFpsHud)
                Divider()
                Button {
                    showDiagnosticsSheet = true
                } label: {
                    Label("性能监控与日志导出", systemImage: "waveform.path.ecg")
                }
                Button {
                    showCapabilityMatrixSheet = true
                } label: {
                    Label("scrcpy 4.1 协议能力说明", systemImage: "info.circle")
                }
            } label: {
                Image(systemName: "square.grid.3x3.topleft.filled")
                    .font(.subheadline)
                    .foregroundColor(.white)
                    .padding(7)
                    .background(Color.black.opacity(0.65))
                    .clipShape(Circle())
            }

            // Collapse / Expand Photography Toolbar
            Button(action: {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isToolbarCollapsed.toggle()
                }
            }) {
                Image(systemName: isToolbarCollapsed ? "chevron.down.circle.fill" : "chevron.up.circle.fill")
                    .font(.title3)
                    .foregroundColor(.white.opacity(0.9))
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 14)
    }

    // MARK: - Authorized Screen-Off Photography Banner

    @ViewBuilder
    private var screenOffPhotographyBanner: some View {
        switch client.screenOffPhotographyState {
        case .inactive:
            EmptyView()
        case .enabling, .restoring:
            HStack(spacing: 8) {
                ProgressView().tint(.orange).scaleEffect(0.8)
                Text(client.screenOffPhotographyState.statusText)
                    .font(.caption2.bold())
                    .foregroundColor(.white)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.75))
            .cornerRadius(12)
            .padding(.horizontal, 14)

        case .active(let note):
            HStack(spacing: 8) {
                Image(systemName: "moon.stars.fill").foregroundColor(.yellow)
                Text(note)
                    .font(.caption2.bold())
                    .foregroundColor(.white)
                    .lineLimit(2)
                Spacer()
                Button("恢复亮屏") {
                    client.setCameraScreenOffPhotography(false, explicitlyAuthorized: true)
                }
                .font(.caption2.bold())
                .buttonStyle(.borderedProminent)
                .tint(.yellow)
                .foregroundColor(.black)
                .controlSize(.mini)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.indigo.opacity(0.85))
            .cornerRadius(12)
            .padding(.horizontal, 14)

        case .degradedUnsupported(let reason):
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.yellow)
                Text(reason)
                    .font(.caption2)
                    .foregroundColor(.white)
                    .lineLimit(2)
                Spacer()
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.82))
            .cornerRadius(12)
            .padding(.horizontal, 14)
        }
    }

    // MARK: - Real FPS & A/V Sync HUD Card

    private var realCameraFpsHudCard: some View {
        let snap = client.telemetrySnapshot
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Circle()
                    .fill(isRecording ? Color.red : Color.green)
                    .frame(width: 7, height: 7)
                Text(String(format: "真实 %.1f FPS", snap.presentedFps))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                Text(String(format: "/ %.0fHz", snap.displayRefreshHz))
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
            }

            Text(String(
                format: "收 %.1f · 解 %.1f · %.1f Mbps · %@",
                snap.receivedFps,
                snap.decodedFps,
                snap.receiveBitrateMbps,
                client.videoCodec.serverArgumentValue.uppercased()
            ))
            .font(.system(size: 9.5, design: .monospaced))
            .foregroundColor(.white.opacity(0.85))

            if client.audioEnabled {
                let syncStr = snap.avSyncOffsetMs.map { String(format: "音画差 %+.0fms", $0) } ?? "麦克风采集已连"
                Text(String(format: "MIC %@ · 缓冲 %.0fms", syncStr, client.audioTelemetry.bufferedMs))
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundColor(.cyan.opacity(0.95))
            }
            if isRecording {
                Text(String(format: "● REC %02d:%02d", recordingElapsedSec / 60, recordingElapsedSec % 60))
                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                    .foregroundColor(.red)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.62))
        .cornerRadius(10)
    }

    // MARK: - Real NV12 Y-Plane Luminance Histogram Card

    private var realLuminanceHistogramCard: some View {
        let hist = client.cameraHistogram
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("亮度直方图")
                    .font(.system(size: 9.5, weight: .bold))
                    .foregroundColor(.white.opacity(0.9))
                Spacer()
                Text(String(format: "均 %.0f%%", hist.meanLuma * 100))
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(.white.opacity(0.75))
            }

            GeometryReader { barGeo in
                let count = max(1, hist.bins.count)
                let stepW = barGeo.size.width / CGFloat(count)
                Path { path in
                    for idx in 0..<count {
                        let val = CGFloat(min(1.0, max(0.0, hist.bins[idx])))
                        let x = CGFloat(idx) * stepW
                        let h = val * barGeo.size.height
                        path.addRect(CGRect(
                            x: x,
                            y: barGeo.size.height - h,
                            width: max(1.0, stepW - 0.5),
                            height: h
                        ))
                    }
                }
                .fill(Color.white.opacity(0.88))
            }
            .frame(height: 36)

            HStack {
                Text(String(format: "暗部截断 %.0f%%", hist.clippedShadowRatio * 100))
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundColor(hist.clippedShadowRatio > 0.08 ? .cyan : .white.opacity(0.65))
                Spacer()
                Text(String(format: "高光溢出 %.0f%%", hist.clippedHighlightRatio * 100))
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundColor(hist.clippedHighlightRatio > 0.05 ? .orange : .white.opacity(0.65))
            }
        }
        .padding(8)
        .frame(width: 158)
        .background(Color.black.opacity(0.62))
        .cornerRadius(10)
    }

    // MARK: - Rule-of-Thirds Composition Grid Overlay

    private func ruleOfThirdsOverlay(in containerSize: CGSize) -> some View {
        let videoSize = client.videoDimensions ?? containerSize
        let contentRect = VideoViewportTransform.compute(
            viewBounds: CGRect(origin: .zero, size: containerSize),
            safeAreaInsets: CGRect(origin: .zero, size: containerSize),
            videoSize: videoSize,
            framingMode: .aspectFit,
            respectSafeArea: false
        )?.visibleClipRect ?? CGRect(origin: .zero, size: containerSize)

        return Path { path in
            for i in 1...2 {
                let x = contentRect.minX + contentRect.width * CGFloat(i) / 3.0
                path.move(to: CGPoint(x: x, y: contentRect.minY))
                path.addLine(to: CGPoint(x: x, y: contentRect.maxY))

                let y = contentRect.minY + contentRect.height * CGFloat(i) / 3.0
                path.move(to: CGPoint(x: contentRect.minX, y: y))
                path.addLine(to: CGPoint(x: contentRect.maxX, y: y))
            }
        }
        .stroke(Color.white.opacity(0.32), lineWidth: 0.8)
    }

    // MARK: - Real CoreMotion Horizon Level Overlay

    private var horizonLevelOverlay: some View {
        let isLevel = !horizon.isFlat && abs(horizon.tiltDegrees) <= 1.5
        let accent: Color = isLevel ? .green : .white.opacity(0.8)

        return VStack(spacing: 4) {
            if horizon.isAvailable {
                if horizon.isFlat {
                    Text("水平参考：平放 / 俯拍")
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundColor(.white.opacity(0.75))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.45))
                        .cornerRadius(8)
                } else {
                    ZStack {
                        // Fixed center reticle ticks
                        HStack(spacing: 56) {
                            Rectangle().fill(Color.white.opacity(0.45)).frame(width: 14, height: 1.5)
                            Rectangle().fill(Color.white.opacity(0.45)).frame(width: 14, height: 1.5)
                        }
                        // Live rotating horizon bar driven by real CoreMotion gravity vector
                        Rectangle()
                            .fill(accent)
                            .frame(width: 52, height: isLevel ? 2.5 : 1.5)
                            .rotationEffect(.degrees(-horizon.tiltDegrees))
                    }
                    Text(String(format: "%+.1f°", horizon.tiltDegrees))
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .foregroundColor(accent)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.black.opacity(0.45))
                        .cornerRadius(6)
                }
            }
        }
    }

    // MARK: - Bottom Collapsible Photography Control Dock

    private var bottomPhotographyControlDock: some View {
        VStack(spacing: 10) {
            // Row 1: Zoom, Torch, Mirror, Mic, Screen-Off Photography
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Button(action: { client.cameraZoomOut() }) {
                        Image(systemName: "minus.magnifyingglass")
                            .font(.subheadline.bold())
                            .frame(width: 34, height: 32)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)

                    if let lens = activeLens, lens.zoomMin != nil {
                        Text(lens.zoomRangeDescription)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundColor(.white.opacity(0.85))
                    } else {
                        Text("变焦")
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.85))
                    }

                    Button(action: { client.cameraZoomIn() }) {
                        Image(systemName: "plus.magnifyingglass")
                            .font(.subheadline.bold())
                            .frame(width: 34, height: 32)
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                }

                Spacer(minLength: 4)

                // Torch button (disabled cleanly when lens reports no flash)
                Button(action: { client.toggleTorch() }) {
                    VStack(spacing: 2) {
                        Image(systemName: client.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .font(.subheadline)
                        Text(canUseTorch ? "补光" : "无灯")
                            .font(.system(size: 9))
                    }
                    .foregroundColor(!canUseTorch ? .gray : (client.isTorchOn ? .yellow : .white))
                    .frame(width: 44, height: 40)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(10)
                }
                .buttonStyle(.plain)
                .disabled(!canUseTorch)

                // Horizontal Mirror button
                Button(action: {
                    client.isCameraPreviewMirrored.toggle()
                    cameraManager.activeProfile.mirrorHorizontal = client.isCameraPreviewMirrored
                    showToast(client.isCameraPreviewMirrored ? "已开启预览水平镜像" : "已关闭预览水平镜像")
                }) {
                    VStack(spacing: 2) {
                        Image(systemName: "arrow.left.and.right.righttriangle.left.righttriangle.right.fill")
                            .font(.subheadline)
                        Text("镜像")
                            .font(.system(size: 9))
                    }
                    .foregroundColor(client.isCameraPreviewMirrored ? .orange : .white)
                    .frame(width: 44, height: 40)
                    .background(Color.white.opacity(0.12))
                    .cornerRadius(10)
                }
                .buttonStyle(.plain)

                // Microphone mute button
                if client.audioEnabled {
                    Button(action: { client.isAudioMuted.toggle() }) {
                        VStack(spacing: 2) {
                            Image(systemName: client.isAudioMuted ? "mic.slash.fill" : "mic.fill")
                                .font(.subheadline)
                            Text(client.isAudioMuted ? "静音" : "收音")
                                .font(.system(size: 9))
                        }
                        .foregroundColor(client.isAudioMuted ? .red : .cyan)
                        .frame(width: 44, height: 40)
                        .background(Color.white.opacity(0.12))
                        .cornerRadius(10)
                    }
                    .buttonStyle(.plain)
                }

                // Authorized Screen-Off Photography Toggle
                Button(action: {
                    if client.screenOffPhotographyState.isActive {
                        client.setCameraScreenOffPhotography(false, explicitlyAuthorized: true)
                    } else {
                        showScreenOffAuthAlert = true
                    }
                }) {
                    VStack(spacing: 2) {
                        Image(systemName: client.screenOffPhotographyState.isActive ? "moon.fill" : "moon")
                            .font(.subheadline)
                        Text(client.screenOffPhotographyState.isActive ? "亮屏" : "息屏")
                            .font(.system(size: 9))
                    }
                    .foregroundColor(client.screenOffPhotographyState.isActive ? .yellow : .white)
                    .frame(width: 44, height: 40)
                    .background(client.screenOffPhotographyState.isActive ? Color.indigo.opacity(0.85) : Color.white.opacity(0.12))
                    .cornerRadius(10)
                }
                .buttonStyle(.plain)
            }

            // Row 2: Shutter Controls (Preview Snapshot + Lossless MP4 Record + Diagnostics)
            HStack(spacing: 24) {
                // 1-Tap Preview Snapshot
                Button(action: { triggerPreviewSnapshot() }) {
                    VStack(spacing: 3) {
                        Image(systemName: "camera.shutter.button.fill")
                            .font(.title2)
                            .foregroundColor(.white)
                            .frame(width: 52, height: 52)
                            .background(Color.white.opacity(0.18))
                            .clipShape(Circle())
                        Text("预览截图")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(.white.opacity(0.9))
                    }
                }
                .buttonStyle(.plain)

                // Lossless MP4 Record Button
                Button(action: { toggleRecording() }) {
                    VStack(spacing: 3) {
                        ZStack {
                            Circle()
                                .stroke(Color.white, lineWidth: 3)
                                .frame(width: 64, height: 64)
                            if isRecording {
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(Color.red)
                                    .frame(width: 26, height: 26)
                            } else {
                                Circle()
                                    .fill(Color.red)
                                    .frame(width: 50, height: 50)
                            }
                        }
                        Text(isRecording ? "停止录像" : "直通录像")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundColor(isRecording ? .red : .white.opacity(0.9))
                    }
                }
                .buttonStyle(.plain)

                // Share last snapshot OR Diagnostics quick action
                if let snapURL = lastSnapshotURL {
                    Button(action: { shareSnapshot = ShareSnapshotWrapper(url: snapURL) }) {
                        VStack(spacing: 3) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.title3)
                                .foregroundColor(.orange)
                                .frame(width: 52, height: 52)
                                .background(Color.white.opacity(0.18))
                                .clipShape(Circle())
                            Text("分享截图")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.orange)
                        }
                    }
                    .buttonStyle(.plain)
                } else {
                    Button(action: { showDiagnosticsSheet = true }) {
                        VStack(spacing: 3) {
                            Image(systemName: "waveform.path.ecg")
                                .font(.title3)
                                .foregroundColor(.white)
                                .frame(width: 52, height: 52)
                                .background(Color.white.opacity(0.18))
                                .clipShape(Circle())
                            Text("实测日志")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundColor(.white.opacity(0.9))
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(Color.black.opacity(0.72))
        .cornerRadius(20)
        .padding(.horizontal, 12)
    }

    private var collapsedToolbarPill: some View {
        Button(action: {
            withAnimation(.easeInOut(duration: 0.2)) {
                isToolbarCollapsed = false
            }
        }) {
            Label("展开摄影工具栏", systemImage: "camera.aperture")
                .font(.caption.bold())
                .foregroundColor(.white)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.black.opacity(0.62))
                .cornerRadius(18)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private func triggerPreviewSnapshot() {
        withAnimation(.easeOut(duration: 0.08)) { shutterFlashOpacity = 0.65 }
        Task {
            try? await Task.sleep(nanoseconds: 90_000_000)
            await MainActor.run {
                withAnimation(.easeOut(duration: 0.18)) { shutterFlashOpacity = 0.0 }
            }
            do {
                let res = try await client.captureCameraPreviewSnapshot(
                    saveToPhotos: cameraManager.activeProfile.autoSaveSnapshotsToPhotos
                )
                await MainActor.run {
                    lastSnapshotURL = res.fileURL
                    if res.savedToPhotos {
                        showToast("预览截图已保存（\(res.width)×\(res.height)，文件与相册）")
                    } else if let err = res.photoSaveError {
                        showToast("截图已存本地文件（\(res.width)×\(res.height)）：\(err)")
                    } else {
                        showToast("预览截图已保存至文件 App > Scrcpy > Snapshots")
                    }
                }
            } catch {
                await MainActor.run {
                    showToast("截图失败：\(error.localizedDescription)")
                }
            }
        }
    }

    private func toggleRecording() {
        if isRecording {
            stopRecordingTimer()
            isRecording = false
            Task {
                do {
                    if let url = try await client.stopRecording() {
                        if cameraManager.activeProfile.autoSaveSnapshotsToPhotos {
                            #if canImport(Photos)
                            try? await StreamRecorder.saveToPhotos(fileURL: url)
                            #endif
                            showToast("相机录像已保存至文件与相册：\(url.lastPathComponent)")
                        } else {
                            showToast("相机录像已保存：\(url.lastPathComponent)")
                        }
                    } else {
                        showToast("录制已取消（未收到首关键帧）")
                    }
                } catch {
                    showToast("保存录像失败：\(error.localizedDescription)")
                }
            }
        } else {
            client.startRecording()
            isRecording = true
            recordingElapsedSec = 0
            startRecordingTimer()
            showToast("开始直通封装相机 MP4 录像...")
        }
    }

    private func startRecordingTimer() {
        stopRecordingTimer()
        recordingTimerTask = Task {
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard !Task.isCancelled else { break }
                recordingElapsedSec += 1
            }
        }
    }

    private func stopRecordingTimer() {
        recordingTimerTask?.cancel()
        recordingTimerTask = nil
    }

    private func stopCameraAndExit() {
        stopRecordingTimer()
        isRecording = false
        client.stop()
    }

    private func showToast(_ msg: String) {
        withAnimation { toastMessage = msg }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                if toastMessage == msg {
                    withAnimation { toastMessage = nil }
                }
            }
        }
    }
}

#if canImport(UIKit)
private struct CameraShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
