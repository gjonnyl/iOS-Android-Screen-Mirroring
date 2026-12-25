import SwiftUI
import ScrcpyKit
#if canImport(Photos)
import Photos
#endif

public struct MirrorSessionView: View {
    @ObservedObject public var client: ScrcpyClient
    @ObservedObject private var recorder: StreamRecorder
    @ObservedObject private var displayCaps = DisplayCapabilities.shared
    @ObservedObject private var deviceState: AndroidDeviceStateManager
    @ObservedObject private var aspectManager: DisplayAspectManager
    @ObservedObject private var privacyManager = PrivacyAndAuthorizationManager.shared
    @ObservedObject private var ux = ScrcpyUserExperienceStore.shared

    @State private var showControls: Bool = false
    @State private var showHudDetails: Bool = true
    @State private var isDistractionFree: Bool = false
    @State private var showTextInput: Bool = false
    @State private var showGameModeSheet: Bool = false
    @State private var showDiagnosticsSheet: Bool = false
    @State private var showScreenControlSheet: Bool = false
    @State private var showSchemeAConfirmAlert: Bool = false
    @State private var textToInject: String = ""
    @State private var recordedURL: URL? = nil
    @State private var toastMessage: String? = nil
    @State private var showShareSheet: Bool = false
    @State private var showRecordingsGallery: Bool = false

    // Auto-hide timer for Requirement ⑥ Android 3-button nav bar
    @State private var navBarTemporarilyVisible: Bool = true
    @State private var navBarAutoHideTask: Task<Void, Never>?

    // Draggable floating capsule position offset (keeps Android touch area 100% unobstructed)
    @State private var capsuleOffset: CGSize = .zero
    @GestureState private var dragDelta: CGSize = .zero

    @AppStorage("scrcpy_auto_save_photos") private var autoSaveToPhotos: Bool = true
    @FocusState private var isTextFieldFocused: Bool

    public init(client: ScrcpyClient) {
        self.client = client
        self._recorder = ObservedObject(wrappedValue: client.recorder)
        self._deviceState = ObservedObject(wrappedValue: client.deviceStateManager)
        self._aspectManager = ObservedObject(wrappedValue: client.aspectManager)
    }

    private var shouldShowAndroidNavBar: Bool {
        guard client.videoSource == .display else { return false }
        switch ux.navBarConfig.visibilityMode {
        case .pinned:
            return true
        case .autoHide:
            return showControls || navBarTemporarilyVisible
        case .hidden:
            return false
        }
    }

    public var body: some View {
        GeometryReader { geo in
            let isLandscape = geo.size.width > geo.size.height

            ZStack {
                Color.black.ignoresSafeArea()

                #if canImport(UIKit)
                SystemEdgeGestureDeferralView(deferAllEdges: ux.gameConfig.isGameModeEnabled)
                    .frame(width: 0, height: 0)
                #endif

                // Hardware Video Stream Layer (Metal or AVSampleBufferDisplayLayer, unified VideoViewportTransform)
                ScrcpyVideoView(session: client)
                    .ignoresSafeArea()

                // Native Multi-Touch Event Layer + Non-Blocking Touch Visualizer
                #if canImport(UIKit)
                if client.videoSource == .display && !privacyManager.isPreviewAndRecordingPausedForPrivacy {
                    TouchOverlayRepresentable(session: client, gameConfig: ux.gameConfig) {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            showControls.toggle()
                            bumpNavBarAutoHideTimer()
                        }
                    }
                    .ignoresSafeArea()
                }
                #endif

                // Requirement ⑦: FLAG_SECURE / DRM Protected Screen Privacy Mask (NEVER bypasses OS protection!)
                if privacyManager.isPreviewAndRecordingPausedForPrivacy {
                    protectedScreenPrivacyOverlay
                }

                // Requirement ②: Fullscreen HUD Purity — when `isDistractionFree` (HUD off), hide ALL hints, warnings & stats!
                if !isDistractionFree {
                    VStack(spacing: 6) {
                        compactHudBar

                        if showHudDetails {
                            expandedTelemetryCard
                        }

                        if let warning = client.capabilityWarning {
                            HStack(spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .foregroundColor(.yellow)
                                Text(warning)
                                    .font(.caption2.bold())
                                    .foregroundColor(.white)
                                    .lineLimit(2)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.orange.opacity(0.85))
                            .cornerRadius(12)
                            .padding(.horizontal, 12)
                        }

                        if let emerg = client.emergencyProtectionBanner {
                            HStack(spacing: 6) {
                                Image(systemName: "flame.fill")
                                    .foregroundColor(.white)
                                Text(emerg)
                                    .font(.caption2.bold())
                                    .foregroundColor(.white)
                                    .lineLimit(2)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.red.opacity(0.82))
                            .cornerRadius(12)
                            .padding(.horizontal, 12)
                        }

                        if let banner = client.statusBanner {
                            Text(banner)
                                .font(.caption2)
                                .foregroundColor(.white)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 5)
                                .background(.ultraThinMaterial)
                                .cornerRadius(10)
                        }

                        Spacer()
                    }
                    .padding(.top, 4)
                    .allowsHitTesting(true)
                }

                // Transient Toast (only when explicitly triggered by user action)
                if let message = toastMessage {
                    VStack {
                        HStack(spacing: 8) {
                            Image(systemName: "info.circle.fill").foregroundColor(.cyan)
                            Text(message)
                                .font(.caption.bold())
                                .foregroundColor(.white)
                                .lineLimit(2)
                            if recordedURL != nil {
                                Button("分享") { showShareSheet = true }
                                    .font(.caption.bold())
                                    .foregroundColor(.cyan)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 7)
                        .background(.ultraThinMaterial)
                        .cornerRadius(18)
                        .padding(.top, isDistractionFree ? 18 : 64)
                        Spacer()
                    }
                    .allowsHitTesting(recordedURL != nil)
                }

                // Requirement ⑥: Adaptive Android 3-Button Navigation Bar (respects safe area; ZERO hit-test when hidden!)
                if shouldShowAndroidNavBar {
                    positionedAndroidNavBar(isLandscape: isLandscape)
                }

                // Bottom Expandable Controls Panel
                if showControls {
                    VStack {
                        Spacer()
                        bottomControlsBar(isLandscape: isLandscape)
                            .transition(.move(edge: .bottom).combined(with: .opacity))
                    }
                }

                // Draggable Floating Control Capsule (always reachable, never steals taps on video)
                floatingCapsuleControl(in: geo.size)

                // Reconnecting Overlay
                if case .reconnecting(let attempt, let maxAttempts, let reason) = client.state {
                    VStack(spacing: 12) {
                        ProgressView()
                            .tint(.white)
                        Text("连接中断，正在第 \(attempt)/\(maxAttempts) 次自动重连...")
                            .font(.subheadline.bold())
                            .foregroundColor(.white)
                        Text(reason)
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.75))
                            .multilineTextAlignment(.center)
                        Button("取消并返回") {
                            client.stop()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.red)
                    }
                    .padding(20)
                    .background(.ultraThinMaterial)
                    .cornerRadius(16)
                    .padding(24)
                }
            }
            .onAppear {
                client.notifyViewportChanged(size: geo.size)
                bumpNavBarAutoHideTimer()
            }
            .onChange(of: geo.size) { newSize in
                client.onReleaseAllTouches?()
                client.notifyViewportChanged(size: newSize)
            }
        }
        .sheet(isPresented: $showTextInput) {
            chineseKeyboardSheet
        }
        .sheet(isPresented: $showGameModeSheet) {
            GameModeSettingsView()
        }
        .sheet(isPresented: $showDiagnosticsSheet) {
            DiagnosticsDashboardView(client: client)
        }
        .sheet(isPresented: $showScreenControlSheet) {
            androidScreenControlSheet
        }
        #if canImport(UIKit)
        .sheet(isPresented: $showShareSheet) {
            if let url = recordedURL {
                ShareSheetView(url: url)
            }
        }
        #endif
        .sheet(isPresented: $showRecordingsGallery) {
            RecordingsListView()
        }
        .alert("授权临时调整安卓主屏分辨率（方案A）？", isPresented: $showSchemeAConfirmAlert) {
            Button("授权并适配") {
                client.switchAspectScheme(.mainDisplayDynamicOverride, authorizedSchemeA: true)
            }
            Button("改用方案B（独立虚拟屏）") {
                client.switchAspectScheme(.independentVirtualDisplay)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("方案A将通过已认证 ADB 临时修改安卓主屏逻辑分辨率与 DPI（wm size/density）以匹配 iPhone 画幅，并在断开或下次重连时自动核对恢复原设置（不会覆盖您后续在安卓端的手动修改）。")
        }
        #if os(iOS)
        .statusBarHidden(isDistractionFree || !showControls)
        #endif
    }

    // MARK: - Requirement ⑦ Privacy Protection Mask
    private var protectedScreenPrivacyOverlay: some View {
        VStack(spacing: 14) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 40))
                .foregroundColor(.yellow)
            Text("检测到受保护画面（FLAG_SECURE / DRM）")
                .font(.headline)
                .foregroundColor(.white)
            if case .protectedWindowDetected(let app, let reason) = privacyManager.protectedStatus {
                Text("前台窗口：\(app)")
                    .font(.caption.monospaced())
                    .foregroundColor(.white.opacity(0.85))
                Text(reason)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
            }
            Text("已自动暂停画面预览与录制写入。切回普通页面后自动恢复，或直接点击下方退出。")
                .font(.caption2)
                .foregroundColor(.white.opacity(0.7))
                .multilineTextAlignment(.center)

            Button(role: .destructive, action: { client.stop() }) {
                Label("退出并断开远控", systemImage: "xmark.circle.fill")
                    .font(.subheadline.bold())
                    .padding(.horizontal, 20)
                    .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
        }
        .padding(24)
        .frame(maxWidth: 360)
        .background(.ultraThinMaterial)
        .cornerRadius(18)
        .padding(20)
    }

    // MARK: - Draggable Floating Capsule
    private func floatingCapsuleControl(in containerSize: CGSize) -> some View {
        let baseX = containerSize.width / 2 - 44
        let baseY: CGFloat = 0

        return Button(action: {
            withAnimation(.spring(response: 0.25, dampingFraction: 0.85)) {
                showControls.toggle()
                bumpNavBarAutoHideTimer()
            }
        }) {
            HStack(spacing: 5) {
                Image(systemName: showControls ? "xmark" : "slider.horizontal.3")
                    .font(.caption.bold())
                Text(showControls ? "收起" : "操控")
                    .font(.caption2.bold())
            }
            .foregroundColor(.white)
            .padding(.horizontal, 11)
            .padding(.vertical, 7)
            .background(.ultraThinMaterial)
            .clipShape(Capsule())
            .overlay(Capsule().stroke(Color.white.opacity(0.25), lineWidth: 1))
            .opacity(showControls ? 0.95 : (isDistractionFree ? 0.28 : 0.5))
        }
        .buttonStyle(.plain)
        .offset(
            x: max(-containerSize.width / 2 + 44, min(containerSize.width / 2 - 44, baseX + capsuleOffset.width + dragDelta.width)),
            y: max(-containerSize.height / 2 + 70, min(containerSize.height / 2 - 70, baseY + capsuleOffset.height + dragDelta.height))
        )
        .gesture(
            DragGesture()
                .updating($dragDelta) { value, state, _ in
                    state = value.translation
                }
                .onEnded { value in
                    capsuleOffset.width += value.translation.width
                    capsuleOffset.height += value.translation.height
                }
        )
    }

    // MARK: - Requirement ② Compact Top HUD Bar (ONLY rendered when HUD is ON!)
    private var compactHudBar: some View {
        let snap = client.telemetrySnapshot
        let notTrue120 = snap.isNotTrue120(requestedFps: client.maxFps)

        return HStack(spacing: 8) {
            Button(action: { client.stop() }) {
                Image(systemName: "chevron.left.circle.fill")
                    .font(.title3)
                    .foregroundColor(.white.opacity(0.9))
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(client.isFirstFrameRendered ? Color.green : Color.yellow)
                        .frame(width: 7, height: 7)
                    Text(client.isFirstFrameRendered
                         ? (client.deviceName.isEmpty ? "已出图" : client.deviceName)
                         : "ADB已通 · 等待首帧...")
                        .font(.caption.bold())
                        .foregroundColor(.white)
                        .lineLimit(1)
                }
                if let dims = client.videoDimensions {
                    Text("\(Int(dims.width))×\(Int(dims.height)) · \(client.activeDualPreset.displayName) · 屏:\(deviceState.realScreenState.rawValue)")
                        .font(.system(size: 10))
                        .foregroundColor(.white.opacity(0.75))
                        .lineLimit(1)
                }
            }

            Spacer()

            if recorder.isRecording {
                HStack(spacing: 4) {
                    Circle().fill(Color.red).frame(width: 7, height: 7)
                    Text(formattedDuration(recorder.recordingDuration))
                        .font(.caption2.bold())
                        .foregroundColor(.white)
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(Color.red.opacity(0.85))
                .cornerRadius(10)
            }

            if notTrue120 {
                Text("低于120")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundColor(.black)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.yellow)
                    .cornerRadius(8)
            } else if snap.isLikelyStaticScreen {
                Text("静态省电")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundColor(.white.opacity(0.9))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.18))
                    .cornerRadius(8)
            }

            Button(action: {
                withAnimation(.easeInOut(duration: 0.15)) { showHudDetails.toggle() }
            }) {
                Text(String(format: "独显 %.0f · 屏 %.0fHz", snap.presentedFps, snap.displayRefreshHz))
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .foregroundColor(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial)
                    .cornerRadius(10)
            }
            .buttonStyle(.plain)

            Button(action: {
                withAnimation { isDistractionFree = true; showControls = false }
            }) {
                Image(systemName: "arrow.up.left.and.arrow.down.right")
                    .font(.caption.bold())
                    .foregroundColor(.white.opacity(0.85))
                    .padding(6)
                    .background(.ultraThinMaterial)
                    .clipShape(Circle())
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
        )
    }

    // MARK: - Requirement ② & ④ Expanded Separated Telemetry Card
    private var expandedTelemetryCard: some View {
        let snap = client.telemetrySnapshot
        let audio = client.audioTelemetry

        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 11) {
                metricCell(label: "源收帧", value: String(format: "%.1f", snap.receivedFps))
                metricCell(label: "硬解", value: snap.isDirectLayerMode ? "直出" : String(format: "%.1f", snap.decodedFps))
                metricCell(label: "补帧生成", value: String(format: "%.1f", snap.generatedFps))
                metricCell(label: "独立显示", value: String(format: "%.1f", snap.presentedFps))
                metricCell(label: "刷新Hz", value: String(format: "%.0f", snap.displayRefreshHz))
                metricCell(label: "重复VSync", value: "\(snap.repeatedVsyncFrames)")
                metricCell(label: "间隔P95", value: String(format: "%.1fms", snap.frameIntervalP95Ms))
                metricCell(label: "解码P95", value: snap.isDirectLayerMode ? "--" : String(format: "%.1fms", snap.decodeLatencyP95Ms))
                metricCell(label: "码率", value: String(format: "%.1fM", snap.receiveBitrateMbps))
                metricCell(label: "RTT", value: snap.rttMs.map { String(format: "%.0fms", $0) } ?? "--")
                metricCell(label: "丢/替", value: "\(snap.decoderDroppedFrames)/\(snap.supersededDroppedFrames)")
                if client.audioEnabled {
                    metricCell(label: "音频", value: audio.isMuted ? "静音" : String(format: "%.0fms", audio.bufferedMs))
                }
                metricCell(label: "温控", value: displayCaps.thermalStateDescription)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
        }
        .background(.ultraThinMaterial)
        .cornerRadius(10)
        .padding(.horizontal, 10)
    }

    private func metricCell(label: String, value: String) -> some View {
        VStack(spacing: 1) {
            Text(label)
                .font(.system(size: 9))
                .foregroundColor(.white.opacity(0.7))
            Text(value)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundColor(.white)
        }
    }

    // MARK: - Bottom Controls Bar (Quick Switches for ①②③④⑤⑥⑧⑨)
    private func bottomControlsBar(isLandscape: Bool) -> some View {
        VStack(spacing: 8) {
            // Quick Touch Visualizer Sub-Switches & Aspect Framing Bar (Requirements ③ & ⑧)
            if client.videoSource == .display {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        // Quick Dual Preset Toggle (Requirement ⑤)
                        ForEach(DualPerformancePresetKind.allCases) { preset in
                            Button(preset.displayName) {
                                ux.activeDualPreset = preset
                                client.applyDualPreset(preset, params: ux.parameters(for: preset), reconnectIfMirroring: true)
                            }
                            .font(.system(size: 10, weight: .bold))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(client.activeDualPreset == preset ? Color.accentColor : Color.white.opacity(0.16))
                            .foregroundColor(.white)
                            .cornerRadius(10)
                        }

                        Divider().frame(height: 16).background(Color.white.opacity(0.3))

                        // Quick Framing Mode Selector (Requirement ⑧)
                        ForEach([VideoFramingMode.aspectFit, .aspectFill, .custom16x9, .custom19_5x9, .custom21x9], id: \.self) { fm in
                            Button(fm.displayName) {
                                client.prepareForGeometryTransition(reason: "切换画幅比例")
                                aspectManager.framingMode = fm
                            }
                            .font(.system(size: 10, weight: .semibold))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(aspectManager.framingMode == fm ? Color.green.opacity(0.8) : Color.white.opacity(0.14))
                            .foregroundColor(.white)
                            .cornerRadius(10)
                        }

                        Divider().frame(height: 16).background(Color.white.opacity(0.3))

                        // Quick Touch Visualizer toggles right inside floating toolbar (Requirement ③)
                        quickToggleChip(title: "触控可视化", isOn: $ux.gameConfig.showTouchVisualizer)
                        if ux.gameConfig.showTouchVisualizer {
                            quickToggleChip(title: "起点", isOn: $ux.gameConfig.showTouchStartPoint)
                            quickToggleChip(title: "坐标", isOn: $ux.gameConfig.showLiveTouchCoordinates)
                            quickToggleChip(title: "轨迹", isOn: $ux.gameConfig.showTouchTrail)
                            quickToggleChip(title: "终点", isOn: $ux.gameConfig.showTouchEndPoint)
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                }
                .background(.ultraThinMaterial)
                .cornerRadius(14)
                .padding(.horizontal, 12)
            }

            if client.videoSource == .camera {
                HStack(spacing: 16) {
                    Button(action: { client.cameraZoomOut() }) { Label("缩小", systemImage: "minus.magnifyingglass") }
                    Button(action: { client.cameraZoomIn() }) { Label("放大", systemImage: "plus.magnifyingglass") }
                    Button(action: { client.toggleTorch() }) {
                        Label(client.isTorchOn ? "关闪光灯" : "开闪光灯", systemImage: client.isTorchOn ? "flashlight.on.fill" : "flashlight.off.fill")
                            .foregroundColor(client.isTorchOn ? .yellow : .white)
                    }
                }
                .font(.caption.bold())
                .foregroundColor(.white)
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(.ultraThinMaterial)
                .cornerRadius(18)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 13) {
                    toolButton(icon: isDistractionFree ? "eye.fill" : "eye.slash", title: isDistractionFree ? "显示HUD" : "沉浸全屏") {
                        withAnimation { isDistractionFree.toggle() }
                    }

                    if client.videoSource == .display {
                        toolButton(
                            icon: deviceState.isPhysicalScreenOffActive ? "moon.fill" : "iphone.radiowaves.left.and.right",
                            title: "屏控/防误触",
                            tint: deviceState.isPhysicalScreenOffActive ? .yellow : .white
                        ) { showScreenControlSheet = true }

                        toolButton(
                            icon: "gamecontroller.fill",
                            title: "游戏/三键",
                            tint: ux.gameConfig.isGameModeEnabled ? .green : .white
                        ) { showGameModeSheet = true }

                        toolButton(icon: "waveform.path.ecg", title: "诊断测速") {
                            showDiagnosticsSheet = true
                        }

                        toolButton(icon: "keyboard", title: "中文输入") { showTextInput = true }
                        toolButton(icon: "doc.on.clipboard", title: "发剪贴板") {
                            if client.pushLocalClipboardToAndroid(paste: false) {
                                showToast("已将 iPhone 剪贴板同步至安卓")
                            } else {
                                showToast("当前 iPhone 剪贴板为空")
                            }
                        }
                        toolButton(icon: "arrow.clockwise.circle", title: "刷新IDR") {
                            client.requestVideoReset(reason: "用户手动请求刷新关键帧")
                            showToast("已请求安卓编码器刷新 IDR")
                        }
                    }

                    if client.audioEnabled {
                        toolButton(
                            icon: client.isAudioMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                            title: client.isAudioMuted ? "取消静音" : "静音",
                            tint: client.isAudioMuted ? .orange : .white
                        ) {
                            client.isAudioMuted.toggle()
                        }
                    }

                    toolButton(
                        icon: recorder.isRecording ? "stop.circle.fill" : "record.circle",
                        title: recorder.isRecording ? "停止录制" : "录制",
                        tint: recorder.isRecording ? .red : .white
                    ) { toggleRecording() }

                    toolButton(icon: "rotate.right", title: "旋转") { client.rotate() }
                    toolButton(icon: "speaker.minus", title: "音量-") { client.pressVolumeDown() }
                    toolButton(icon: "speaker.plus", title: "音量+") { client.pressVolumeUp() }
                    toolButton(icon: "power", title: "电源") { client.pressPower() }
                    toolButton(icon: "film.stack", title: "录屏库") { showRecordingsGallery = true }
                    toolButton(icon: "xmark.circle.fill", title: "断开", tint: .red) { client.stop() }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .background(.ultraThinMaterial)
            .cornerRadius(20)
            .padding(.horizontal, 12)
        }
        .padding(.bottom, shouldShowAndroidNavBar && ux.navBarConfig.position == .bottom ? 66 : (isLandscape ? 8 : 16))
    }

    private func quickToggleChip(title: String, isOn: Binding<Bool>) -> some View {
        Button(title) {
            isOn.wrappedValue.toggle()
        }
        .font(.system(size: 10, weight: .semibold))
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(isOn.wrappedValue ? Color.cyan.opacity(0.8) : Color.white.opacity(0.14))
        .foregroundColor(.white)
        .cornerRadius(10)
    }

    private func toolButton(icon: String, title: String, tint: Color = .white, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 3) {
                Image(systemName: icon).font(.system(size: 16))
                Text(title).font(.system(size: 9, weight: .medium))
            }
            .foregroundColor(tint)
            .frame(minWidth: 42)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Requirement ① & ⑧ Live Android Screen Power, Touch Isolation & Aspect Control Sheet
    private var androidScreenControlSheet: some View {
        NavigationStack {
            Form {
                Section {
                    HStack {
                        Text("安卓实时实体屏幕状态")
                        Spacer()
                        Text(deviceState.realScreenState.rawValue)
                            .font(.subheadline.bold())
                            .foregroundColor(deviceState.realScreenState == .on ? .green : .orange)
                    }

                    Toggle("保持设备唤醒（关闭后立即恢复原息屏超时）", isOn: Binding(
                        get: { client.stayAwake },
                        set: { client.toggleKeepDeviceAwake($0) }
                    ))

                    Toggle("关闭实体屏幕继续远控（保留音视频与远控触控）", isOn: Binding(
                        get: { client.turnPhysicalScreenOff },
                        set: { client.togglePhysicalScreenOff($0) }
                    ))

                    Toggle("本机防误触（按设备支持能力安全启用）", isOn: Binding(
                        get: { client.localTouchIsolation },
                        set: { client.toggleLocalTouchIsolation($0) }
                    ))
                    .disabled(!deviceState.touchIsolationCapability.isSupported)

                    Text(deviceState.touchIsolationCapability.summaryText)
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Button(role: .destructive) {
                        client.emergencyRecoverAndroidScreen()
                    } label: {
                        Label("紧急恢复安卓亮屏、触控与原休眠设置", systemImage: "exclamationmark.arrow.circlepath")
                            .font(.subheadline.bold())
                    }
                } header: {
                    Text("① 安卓屏幕状态与本机误触防护")
                } footer: {
                    Text("基于已认证 ADB 与 scrcpy 4.1 原生电源控制实现；按安卓实体电源键随时可本机唤醒退出；异常断线后下次同设备重连会自动核对恢复。")
                }

                Section {
                    Picker("比例适配方案", selection: Binding(
                        get: { aspectManager.scheme },
                        set: { newVal in
                            if newVal == .mainDisplayDynamicOverride {
                                showSchemeAConfirmAlert = true
                            } else {
                                client.switchAspectScheme(newVal)
                            }
                        }
                    )) {
                        ForEach(DisplayAdaptationScheme.allCases) { sc in
                            Text(sc.displayName).tag(sc)
                        }
                    }

                    Picker("画幅裁切模式（绝不拉伸）", selection: $aspectManager.framingMode) {
                        ForEach(VideoFramingMode.allCases) { fm in
                            Text(fm.displayName).tag(fm)
                        }
                    }

                    Toggle("避让灵动岛与系统安全区", isOn: $aspectManager.respectSafeAreaForDynamicIsland)

                    if let status = aspectManager.lastAspectStatus {
                        Text(status).font(.caption2).foregroundColor(.secondary)
                    }
                } header: {
                    Text("⑧ 投屏比例智能适配（方案A / 方案B / 默认等比）")
                }
            }
            .navigationTitle("屏幕控制与比例适配")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showScreenControlSheet = false }
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    // MARK: - Requirement ⑥ Adaptive Android 3-Button Navigation Bar (Respects Safe Area!)
    @ViewBuilder
    private func positionedAndroidNavBar(isLandscape: Bool) -> some View {
        let cfg = ux.navBarConfig
        let size = CGFloat(cfg.buttonSizePt)
        let spacing = CGFloat(cfg.buttonSpacingPt)
        let isVertical = (cfg.position == .left || cfg.position == .right)

        let buttons = Group {
            if isVertical {
                VStack(spacing: spacing) {
                    navBarButtons(buttonSize: size)
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 4)
            } else {
                HStack(spacing: spacing) {
                    navBarButtons(buttonSize: size)
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 4)
            }
        }
        .foregroundColor(.white)
        .background(.ultraThinMaterial)
        .cornerRadius(24)
        .opacity(cfg.opacity)

        switch cfg.position {
        case .bottom:
            VStack {
                Spacer()
                buttons
                    .padding(.bottom, isLandscape ? 6 : 8)
            }
        case .left:
            HStack {
                buttons
                    .padding(.leading, 8)
                Spacer()
            }
        case .right:
            HStack {
                Spacer()
                buttons
                    .padding(.trailing, 8)
            }
        }
    }

    @ViewBuilder
    private func navBarButtons(buttonSize: CGFloat) -> some View {
        Button(action: {
            bumpNavBarAutoHideTimer()
            client.pressBack()
        }) {
            Image(systemName: "chevron.backward")
                .font(.system(size: buttonSize * 0.42, weight: .bold))
                .frame(width: buttonSize, height: buttonSize)
        }
        Button(action: {
            bumpNavBarAutoHideTimer()
            client.pressHome()
        }) {
            Circle()
                .stroke(Color.white, lineWidth: 2.2)
                .frame(width: buttonSize * 0.42, height: buttonSize * 0.42)
                .frame(width: buttonSize, height: buttonSize)
        }
        Button(action: {
            bumpNavBarAutoHideTimer()
            client.pressAppSwitch()
        }) {
            RoundedRectangle(cornerRadius: 3)
                .stroke(Color.white, lineWidth: 2.2)
                .frame(width: buttonSize * 0.38, height: buttonSize * 0.38)
                .frame(width: buttonSize, height: buttonSize)
        }
    }

    private func bumpNavBarAutoHideTimer() {
        navBarAutoHideTask?.cancel()
        guard ux.navBarConfig.visibilityMode == .autoHide else { return }
        navBarTemporarilyVisible = true
        let delay = max(1.5, ux.navBarConfig.autoHideDelaySeconds)
        navBarAutoHideTask = Task {
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if !self.showControls {
                    withAnimation(.easeOut(duration: 0.2)) {
                        self.navBarTemporarilyVisible = false
                    }
                }
            }
        }
    }

    // MARK: - Chinese Keyboard & Clipboard Input Sheet
    private var chineseKeyboardSheet: some View {
        NavigationStack {
            VStack(spacing: 14) {
                Text("支持中文、英文与表情输入：ASCII 直接注入按键，中文自动通过安全剪贴板粘贴桥发送至安卓当前焦点输入框。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.horizontal)

                HStack {
                    Image(systemName: "keyboard").foregroundColor(.accentColor)
                    TextField("输入中文或英文内容...", text: $textToInject)
                        .textFieldStyle(.plain)
                        .focused($isTextFieldFocused)
                        .onSubmit { sendInjectedText() }
                    if !textToInject.isEmpty {
                        Button(action: { textToInject = "" }) {
                            Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(12)
                .background(Color.gray.opacity(0.16))
                .cornerRadius(10)
                .padding(.horizontal)

                HStack(spacing: 10) {
                    Button("退格") { client.pressKey(.del) }.buttonStyle(.bordered)
                    Button("回车") { client.pressKey(.enter) }.buttonStyle(.bordered)
                    Button("空格") { client.pressKey(.space) }.buttonStyle(.bordered)
                    Button("粘贴剪贴板") {
                        _ = client.pushLocalClipboardToAndroid(paste: true)
                    }.buttonStyle(.bordered)
                }
                .font(.caption)

                HStack(spacing: 12) {
                    Button(action: { sendInjectedText() }) {
                        Label("发送并关闭", systemImage: "paperplane.fill")
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 11)
                            .background(Color.accentColor)
                            .foregroundColor(.white)
                            .cornerRadius(10)
                    }
                    .disabled(textToInject.isEmpty)

                    Button(action: { sendInjectedText(keepOpen: true) }) {
                        Text("发送并继续")
                            .font(.subheadline.bold())
                            .padding(.horizontal, 16)
                            .padding(.vertical, 11)
                            .background(Color.gray.opacity(0.25))
                            .cornerRadius(10)
                    }
                    .disabled(textToInject.isEmpty)
                }
                .padding(.horizontal)

                Spacer()
            }
            .padding(.top, 12)
            .navigationTitle("中文键盘输入")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showTextInput = false }
                }
            }
            .onAppear {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    isTextFieldFocused = true
                }
            }
        }
        .presentationDetents([.height(290), .medium])
    }

    // MARK: - Actions
    private func toggleRecording() {
        if recorder.isRecording {
            Task {
                do {
                    if let url = try await client.stopRecording() {
                        recordedURL = url
                        if autoSaveToPhotos {
                            #if canImport(Photos)
                            do {
                                try await StreamRecorder.saveToPhotos(fileURL: url)
                                showToast("录制已保存至系统相册与文件 App")
                            } catch {
                                showToast("已保存至文件 App：\(url.lastPathComponent)")
                            }
                            #else
                            showToast("已保存至文件 App：\(url.lastPathComponent)")
                            #endif
                        } else {
                            showToast("已保存至文件 App：\(url.lastPathComponent)")
                        }
                    }
                } catch {
                    showToast("录制保存失败：\(error.localizedDescription)")
                }
            }
        } else {
            client.startRecording()
            showToast("录制已就绪，等待关键帧写入...")
        }
    }

    private func showToast(_ message: String) {
        withAnimation { toastMessage = message }
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                withAnimation {
                    if self.toastMessage == message { self.toastMessage = nil }
                }
            }
        }
    }

    private func formattedDuration(_ sec: TimeInterval) -> String {
        let m = Int(sec) / 60
        let s = Int(sec) % 60
        return String(format: "%02d:%02d", m, s)
    }

    private func sendInjectedText(keepOpen: Bool = false) {
        guard !textToInject.isEmpty else { return }
        client.injectSmartText(textToInject)
        textToInject = ""
        if !keepOpen { showTextInput = false }
    }
}

#if canImport(UIKit)
import UIKit

private struct ShareSheetView: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {}
}
#endif
