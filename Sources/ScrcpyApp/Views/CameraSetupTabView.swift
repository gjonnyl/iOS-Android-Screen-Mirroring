import SwiftUI
import ScrcpyKit

/// Dedicated「相机串流」configuration page — 100% isolated from Screen Mirroring!
/// Does NOT display virtual display, 3-button nav bar, main-display resolution adaptation, game mode, or screen stay-awake.
public struct CameraSetupTabView: View {
    @ObservedObject public var client: ScrcpyClient
    @ObservedObject public var bonjourBrowser: AdbBonjourBrowser
    @ObservedObject private var cameraManager = CameraProfileManager.shared
    @ObservedObject private var privacy = PrivacyAndAuthorizationManager.shared

    public var onSwitchToPairTab: () -> Void

    @State private var showConfirmConnectAlert: Bool = false
    @State private var showSecurityStatementSheet: Bool = false
    @State private var showScreenOffAuthAlert: Bool = false
    @State private var showCapabilityMatrixSheet: Bool = false
    @State private var localToast: String?

    public init(
        client: ScrcpyClient,
        bonjourBrowser: AdbBonjourBrowser,
        onSwitchToPairTab: @escaping () -> Void
    ) {
        self.client = client
        self.bonjourBrowser = bonjourBrowser
        self.onSwitchToPairTab = onSwitchToPairTab
    }

    private var cardBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemGroupedBackground)
        #else
        Color.gray.opacity(0.12)
        #endif
    }

    private var inputBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .tertiarySystemGroupedBackground)
        #else
        Color.gray.opacity(0.18)
        #endif
    }

    private var selectedCamera: AndroidCameraCapability? {
        cameraManager.selectedCameraCapability
    }

    private var connectDevices: [DiscoveredAdbDevice] {
        bonjourBrowser.devices.filter { $0.kind != .tlsPairing }
    }

    public var body: some View {
        VStack(spacing: 16) {
            if let toast = localToast {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                    Text(toast).font(.caption.bold())
                    Spacer()
                }
                .padding(10)
                .background(Color.green.opacity(0.14))
                .cornerRadius(10)
            }

            cameraTargetAndProbeCard
            discoveredLensesCard
            cameraPresetAndCaptureCard
            cameraAudioAndToolsCard
            screenOffPhotographySetupCard
            protocolBoundaryCard
            launchCameraButtonCard
        }
        .alert("确认连接本人授权设备（相机串流）", isPresented: $showConfirmConnectAlert) {
            Button("确认并启动相机串流") {
                cameraManager.markActiveProfileConfirmed()
                launchCameraNow()
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(
                "即将通过可信局域网连接 \(cameraManager.activeProfile.host):\(cameraManager.activeProfile.port) 并启动安卓摄像头实时取景。\n" +
                "取景期间安卓系统将按规范保留相机与麦克风隐私状态提示，不进行隐藏采集。"
            )
        }
        .alert("本机明确授权：启用息屏摄影模式？", isPresented: $showScreenOffAuthAlert) {
            Button("明确授权并启用") {
                cameraManager.activeProfile.screenOffPhotographyAuthorized = true
                cameraManager.activeProfile.screenOffPhotographyEnabled = true
                cameraManager.saveCurrentState()
                showToast("已完成本机授权：启动相机串流后将尝试息屏取景（不支持时自动亮屏降级）")
            }
            Button("取消", role: .cancel) {
                cameraManager.activeProfile.screenOffPhotographyEnabled = false
                cameraManager.saveCurrentState()
            }
        } message: {
            Text(
                "息屏摄影模式仅在您本机明确授权且设备系统支持（Android 15+）时关闭安卓实体显示并持续取景：\n" +
                "• 严格保留安卓系统相机/麦克风隐私指示与会话提示，禁止隐藏采集或后台静默启动；\n" +
                "• 按下安卓实体电源键或点击 iOS「恢复亮屏 / 断开」将立即停止并恢复显示；\n" +
                "• 若系统禁止息屏采集，应用将在 3 秒内自动恢复亮屏并降级为常规取景。"
            )
        }
        .sheet(isPresented: $showSecurityStatementSheet) {
            SecurityAuthorizationSheet(requireTenSecondCountdown: true) {
                requestStartCameraStream()
            }
        }
        .sheet(isPresented: $showCapabilityMatrixSheet) {
            CameraCapabilityMatrixSheet()
        }
    }

    // MARK: - 1. LAN Target & Dynamic Camera Probe Card

    private var cameraTargetAndProbeCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("安卓相机连接端点（独立相机配置）", systemImage: "camera.aperture")
                    .font(.subheadline.bold())
                Spacer()
                Button("刷新发现") {
                    bonjourBrowser.refreshScanning()
                }
                .font(.caption.bold())
            }

            if !connectDevices.isEmpty {
                VStack(spacing: 8) {
                    ForEach(connectDevices) { dev in
                        HStack(spacing: 10) {
                            Image(systemName: "iphone.rear.camera")
                                .foregroundColor(.orange)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(dev.serviceName).font(.caption.bold()).lineLimit(1)
                                Text("\(dev.host):\(String(dev.port)) · \(dev.kind.displayLabel)")
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                            Button("选用") {
                                cameraManager.applyDiscoveredConnectDevice(dev)
                                showToast("已选定相机设备 \(dev.host):\(dev.port)")
                            }
                            .font(.caption.bold())
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            .controlSize(.small)
                        }
                        .padding(10)
                        .background(inputBackground)
                        .cornerRadius(10)
                    }
                }
            } else {
                HStack(spacing: 8) {
                    Text("未自动发现连接端点时，可先在「无线配对」完成配对，或手动输入无线调试连接端口。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("去配对") { onSwitchToPairTab() }
                        .font(.caption2.bold())
                        .buttonStyle(.bordered)
                }
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("局域网 IP").font(.caption2.bold()).foregroundColor(.secondary)
                    TextField("例如 192.168.1.13", text: $cameraManager.activeProfile.host)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled(true)
                        .cameraDisableAutocap()
                        .padding(9)
                        .background(inputBackground)
                        .cornerRadius(9)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("连接端口（非配对端口）").font(.caption2.bold()).foregroundColor(.secondary)
                    TextField("如 44233", text: Binding(
                        get: { cameraManager.activeProfile.port == 0 ? "" : String(cameraManager.activeProfile.port) },
                        set: {
                            let digits = $0.filter(\.isNumber)
                            cameraManager.activeProfile.port = UInt16(digits) ?? 0
                        }
                    ))
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                    .padding(9)
                    .background(inputBackground)
                    .cornerRadius(9)
                }
            }

            Button(action: {
                Task {
                    await cameraManager.probeActiveDeviceCameras(serverAsset: client.resolveVerifiedServerAsset())
                }
            }) {
                HStack {
                    Spacer()
                    if cameraManager.isProbingCameras {
                        ProgressView().padding(.trailing, 6)
                        Text("正在通过 scrcpy-server 4.1 动态枚举安卓镜头与能力...")
                            .font(.caption.bold())
                    } else {
                        Image(systemName: "magnifyingglass.circle.fill")
                        Text(cameraManager.activeDiscoveredCameras.isEmpty
                             ? "动态枚举安卓镜头、分辨率、FPS 与高速能力"
                             : "重新探测安卓镜头能力（list_camera_sizes）")
                            .font(.caption.bold())
                    }
                    Spacer()
                }
                .padding(.vertical, 10)
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .disabled(cameraManager.isProbingCameras)

            if let summary = cameraManager.lastProbeSummary {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.seal.fill").foregroundColor(.green)
                    Text(summary).font(.caption2).foregroundColor(.green)
                }
            }

            if let err = cameraManager.lastProbeError {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                    Text(err).font(.caption2).foregroundColor(.orange)
                }
            }
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - 2. Dynamically Enumerated Lenses Card

    private var discoveredLensesCard: some View {
        let cameras = cameraManager.activeDiscoveredCameras

        return VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("安卓镜头选择与传感器能力", systemImage: "camera.filters")
                    .font(.subheadline.bold())
                Spacer()
                if !cameras.isEmpty {
                    Text("已枚举 \(cameras.count) 颗")
                        .font(.caption2.bold())
                        .foregroundColor(.orange)
                }
            }

            if cameras.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("尚未枚举设备镜头：可先按朝向快速连接，或点击上方「动态枚举安卓镜头」读取真实镜头 ID、传感器比例、高速 120FPS 组合、变焦范围与补光灯能力。")
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    Picker("镜头朝向", selection: Binding(
                        get: { cameraManager.activeProfile.cameraFacing },
                        set: { newFacing in
                            cameraManager.activeProfile.cameraId = nil
                            cameraManager.activeProfile.cameraFacing = newFacing
                        }
                    )) {
                        ForEach(ScrcpyCameraFacing.allCases, id: \.self) { facing in
                            Text(facing.displayName).tag(facing)
                        }
                    }
                    .pickerStyle(.segmented)
                }
            } else {
                VStack(spacing: 8) {
                    ForEach(cameras) { cam in
                        let isSelected = (cameraManager.activeProfile.cameraId == cam.id)
                            || (cameraManager.activeProfile.cameraId == nil && selectedCamera?.id == cam.id)
                        Button(action: { cameraManager.selectCamera(cam) }) {
                            VStack(alignment: .leading, spacing: 5) {
                                HStack {
                                    Image(systemName: cam.facing == .front ? "person.crop.rectangle" : (cam.facing == .external ? "cable.connector" : "camera.circle.fill"))
                                        .foregroundColor(isSelected ? .white : .orange)
                                    Text(cam.displayTitle)
                                        .font(.caption.bold())
                                    Spacer()
                                    if cam.supportsHighSpeed120 {
                                        Text("支持 120+ 高速")
                                            .font(.system(size: 10, weight: .bold))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(isSelected ? Color.white.opacity(0.22) : Color.green.opacity(0.18))
                                            .foregroundColor(isSelected ? .white : .green)
                                            .cornerRadius(5)
                                    }
                                    if isSelected {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundColor(.white)
                                    }
                                }
                                Text(cam.conciseBadgeSummary)
                                    .font(.caption2)
                                    .foregroundColor(isSelected ? .white.opacity(0.92) : .secondary)
                                    .multilineTextAlignment(.leading)
                            }
                            .padding(10)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(isSelected ? Color.orange : inputBackground)
                            .foregroundColor(isSelected ? .white : .primary)
                            .cornerRadius(10)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - 3. Camera Presets, Resolution, Framing, FPS & Codec Card

    private var cameraPresetAndCaptureCard: some View {
        let cam = selectedCamera
        let supportsHighSpeed = cam?.supportsAnyHighSpeed ?? true
        let availableSizes = cam?.supportedSizes(highSpeed: cameraManager.activeProfile.cameraHighSpeed) ?? []
        let availableFps = cam?.supportedFpsOptions(
            forSize: cameraManager.activeProfile.cameraSize,
            highSpeed: cameraManager.activeProfile.cameraHighSpeed
        ) ?? (cameraManager.activeProfile.cameraHighSpeed ? [120] : [30, 60, 120])

        return VStack(alignment: .leading, spacing: 14) {
            Text("相机专属预设与采集参数（与屏幕投屏完全独立）")
                .font(.subheadline.bold())

            Picker("相机预设", selection: Binding(
                get: { cameraManager.activeProfile.preset },
                set: { cameraManager.activeProfile.applyCameraPreset($0, selectedCamera: cam) }
            )) {
                ForEach(CameraStreamPreset.allCases) { p in
                    Text(p.displayName).tag(p)
                }
            }
            .pickerStyle(.segmented)

            Text(cameraManager.activeProfile.preset.subtitle)
                .font(.caption2)
                .foregroundColor(.secondary)

            // High-Speed Capture Mode toggle (only enabled if current lens supports high speed or not yet probed)
            VStack(alignment: .leading, spacing: 4) {
                Toggle("高速采集模式（camera_high_speed，用于受支持的 120FPS 组合）", isOn: Binding(
                    get: { cameraManager.activeProfile.cameraHighSpeed },
                    set: { enabled in
                        cameraManager.activeProfile.cameraHighSpeed = enabled
                        cameraManager.activeProfile.preset = .custom
                        if enabled, let firstHs = cam?.highSpeedEntries.first {
                            cameraManager.activeProfile.cameraSize = firstHs.size
                            cameraManager.activeProfile.cameraFps = firstHs.fpsOptions.contains(120)
                                ? 120
                                : (firstHs.fpsOptions.min() ?? 120)
                        } else if !enabled {
                            if let cur = cameraManager.activeProfile.cameraSize,
                               let std = cam?.standardSizes, !std.isEmpty, !std.contains(cur) {
                                cameraManager.activeProfile.cameraSize = nil
                            }
                            if cameraManager.activeProfile.cameraFps > 60 {
                                cameraManager.activeProfile.cameraFps = 60
                            }
                        }
                    }
                ))
                .font(.caption.bold())
                .disabled(cam != nil && !supportsHighSpeed)

                if let cam, !cam.supportsAnyHighSpeed {
                    Text("当前所选镜头（镜头 \(cam.id)）未上报 Camera2 高速采集组合，高速开关已禁用。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                } else if let cam, cameraManager.activeProfile.cameraHighSpeed {
                    Text("已列出该镜头实机支持的高速组合：\(cam.highSpeedEntries.map(\.summaryLabel).joined(separator: " / "))")
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            }

            // Resolution picker (exact camera_size vs auto/aspect-ratio)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("分辨率（camera_size）").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Picker("分辨率", selection: Binding(
                        get: { cameraManager.activeProfile.cameraSize ?? "auto" },
                        set: { val in
                            cameraManager.activeProfile.preset = .custom
                            if val == "auto" {
                                cameraManager.activeProfile.cameraSize = nil
                            } else {
                                cameraManager.activeProfile.cameraSize = val
                                if cameraManager.activeProfile.cameraHighSpeed,
                                   let entry = cam?.highSpeedEntries.first(where: { $0.size == val }),
                                   !entry.fpsOptions.contains(cameraManager.activeProfile.cameraFps) {
                                    cameraManager.activeProfile.cameraFps = entry.fpsOptions.min() ?? 120
                                }
                            }
                        }
                    )) {
                        if !cameraManager.activeProfile.cameraHighSpeed {
                            Text("自动（按画幅与上限）").tag("auto")
                        }
                        if availableSizes.isEmpty {
                            Text("3840x2160 (4K)").tag("3840x2160")
                            Text("1920x1080 (1080p)").tag("1920x1080")
                            Text("1280x720 (720p)").tag("1280x720")
                        } else {
                            ForEach(availableSizes, id: \.self) { sz in
                                Text(sz).tag(sz)
                            }
                        }
                    }
                    .pickerStyle(.menu)
                }

                // Aspect Ratio & fallback max_size (mutually exclusive with explicit camera_size in scrcpy-server 4.1!)
                if cameraManager.activeProfile.cameraSize == nil {
                    HStack {
                        Text("目标画幅（camera_ar）").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Picker("画幅", selection: $cameraManager.activeProfile.cameraAspectRatio) {
                            ForEach(CameraAspectRatioOption.allCases) { opt in
                                Text(opt.displayName).tag(opt)
                            }
                        }
                        .pickerStyle(.menu)
                    }

                    HStack {
                        Text("自动模式长边上限（max_size）").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Picker("长边上限", selection: $cameraManager.activeProfile.fallbackMaxSize) {
                            Text("1280").tag(1280)
                            Text("1920").tag(1920)
                            Text("3840").tag(3840)
                            Text("传感器最高").tag(0)
                        }
                        .pickerStyle(.segmented)
                        .frame(maxWidth: 230)
                    }
                } else {
                    Text("已指定精确分辨率 \(cameraManager.activeProfile.cameraSize ?? "")：按 scrcpy-server 4.1 协议规范自动省略 camera_ar 与 max_size 以避免参数冲突。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }

            // FPS picker
            VStack(alignment: .leading, spacing: 6) {
                Text("相机采集帧率（camera_fps）")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("帧率", selection: Binding(
                    get: { cameraManager.activeProfile.cameraFps },
                    set: {
                        cameraManager.activeProfile.cameraFps = $0
                        cameraManager.activeProfile.preset = .custom
                    }
                )) {
                    ForEach(availableFps, id: \.self) { fps in
                        Text("\(fps) FPS").tag(fps)
                    }
                }
                .pickerStyle(.segmented)
            }

            // Orientation lock
            HStack {
                Text("采集方向（capture_orientation）").font(.caption).foregroundColor(.secondary)
                Spacer()
                Picker("方向", selection: $cameraManager.activeProfile.captureOrientation) {
                    ForEach(CameraCaptureOrientationOption.allCases) { ori in
                        Text(ori.displayName).tag(ori)
                    }
                }
                .pickerStyle(.menu)
            }

            // Codec
            VStack(alignment: .leading, spacing: 6) {
                Text("视频编码格式").font(.caption).foregroundColor(.secondary)
                Picker("编码", selection: $cameraManager.activeProfile.codec) {
                    Text("H.264（低延迟优先）").tag(ScrcpyVideoCodec.h264)
                    Text("H.265 / HEVC（高画质）").tag(ScrcpyVideoCodec.h265)
                }
                .pickerStyle(.segmented)
            }

            // Bitrate
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("视频码率").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Text("\(Int(cameraManager.activeProfile.bitrateMbps)) Mbps")
                        .font(.caption.bold())
                        .foregroundColor(.orange)
                }
                Slider(
                    value: Binding(
                        get: { cameraManager.activeProfile.bitrateMbps },
                        set: {
                            cameraManager.activeProfile.bitrateMbps = $0
                            cameraManager.activeProfile.preset = .custom
                        }
                    ),
                    in: 4...50,
                    step: 2
                )
                .tint(.orange)
            }
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - 4. Microphone, Mirror, Torch, Zoom & Viewfinder Overlays Card

    private var cameraAudioAndToolsCard: some View {
        let cam = selectedCamera
        let zoomMin = cam?.zoomMin ?? 1.0
        let zoomMax = cam?.zoomMax ?? 4.0
        let canUseTorch = (cam?.hasFlash != false)

        return VStack(alignment: .leading, spacing: 12) {
            Text("麦克风、镜像、初始光学与取景辅助")
                .font(.subheadline.bold())

            Toggle("启用安卓麦克风音频（audio_source=mic）", isOn: $cameraManager.activeProfile.micEnabled)
                .font(.caption.bold())

            if cameraManager.activeProfile.micEnabled {
                HStack {
                    Text("麦克风低延迟缓冲").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Picker("缓冲", selection: $cameraManager.activeProfile.audioBufferMs) {
                        Text("20ms").tag(20.0)
                        Text("40ms").tag(40.0)
                        Text("80ms").tag(80.0)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 210)
                }
            }

            Toggle("预览水平镜像（仅 iOS 视图与预览截图，零额外开销）", isOn: $cameraManager.activeProfile.mirrorHorizontal)
                .font(.caption.bold())

            Toggle("启动时开启补光灯（camera_torch）", isOn: $cameraManager.activeProfile.initialTorchOn)
                .font(.caption.bold())
                .disabled(!canUseTorch)
            if !canUseTorch {
                Text("当前镜头未配备补光灯，已自动禁用补光灯选项。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if zoomMax > zoomMin {
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("初始变焦倍率（camera_zoom）").font(.caption).foregroundColor(.secondary)
                        Spacer()
                        Text(String(format: "%.1f×（范围 %.1f×–%.1f×）", cameraManager.activeProfile.initialZoom, zoomMin, zoomMax))
                            .font(.caption.bold())
                            .foregroundColor(.orange)
                    }
                    Slider(
                        value: $cameraManager.activeProfile.initialZoom,
                        in: zoomMin...min(zoomMax, 10.0),
                        step: 0.1
                    )
                    .tint(.orange)
                }
            }

            Divider()

            Text("取景器默认叠加层（取景时可随时折叠/切换）")
                .font(.caption.bold())
                .foregroundColor(.secondary)

            Toggle("九宫格构图辅助线", isOn: $cameraManager.activeProfile.showGridOverlay).font(.caption)
            Toggle("水平参考仪（CoreMotion 实测倾角）", isOn: $cameraManager.activeProfile.showHorizonLevel).font(.caption)
            Toggle("实时亮度直方图（NV12 Y 平面实测）", isOn: $cameraManager.activeProfile.showHistogram).font(.caption)
            Toggle("真实帧率与音画同步 HUD", isOn: $cameraManager.activeProfile.showFpsHud).font(.caption)
            Toggle("预览截图与录像自动保存到系统相册", isOn: $cameraManager.activeProfile.autoSaveSnapshotsToPhotos).font(.caption)
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - 5. Explicitly Authorized Screen-Off Photography Card

    private var screenOffPhotographySetupCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("息屏摄影模式（需本机明确授权）", systemImage: "moon.circle.fill")
                    .font(.subheadline.bold())
                Spacer()
                Text(cameraManager.activeProfile.screenOffPhotographyEnabled ? "已授权待启" : "默认关闭")
                    .font(.caption2.bold())
                    .foregroundColor(cameraManager.activeProfile.screenOffPhotographyEnabled ? .orange : .secondary)
            }

            Toggle("连接后自动进入息屏摄影模式", isOn: Binding(
                get: { cameraManager.activeProfile.screenOffPhotographyEnabled },
                set: { newVal in
                    if newVal {
                        showScreenOffAuthAlert = true
                    } else {
                        cameraManager.activeProfile.screenOffPhotographyEnabled = false
                        cameraManager.saveCurrentState()
                    }
                }
            ))
            .font(.caption.bold())

            Text("说明：仅在 Android 15–17 系统支持时关闭安卓实体显示 0 并持续取景，严格保留系统相机/麦克风隐私指示与实体电源键立即停止能力；断开时立即停止相机与录制并恢复原显示；若系统禁止息屏采集将自动亮屏降级，严禁隐藏采集或后台静默启动。")
                .font(.caption2)
                .foregroundColor(.secondary)
                .lineSpacing(2)
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - 6. Honest scrcpy-server 4.1 Camera2 Protocol Capability Boundary Card

    private var protocolBoundaryCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("scrcpy-server 4.1 相机协议能力边界", systemImage: "checkmark.shield")
                    .font(.subheadline.bold())
                Spacer()
                Button("查看详情") { showCapabilityMatrixSheet = true }
                    .font(.caption.bold())
            }

            Text("已原生支持：镜头 ID 切换、分辨率/画幅、30/60/120FPS 受支持高速模式、补光灯、变焦步进、麦克风、镜像、直通 MP4 录制与预览截图。")
                .font(.caption2)
                .foregroundColor(.secondary)
            Text("暂未在官方 scrcpy 4.1 中实现并已隐藏：点击对焦 (AF)、手动曝光、ISO、快门速度、白平衡、RAW (DNG) 拍照（仅待实际 Camera2 服务端扩展并真机验收后开放）。")
                .font(.caption2)
                .foregroundColor(.orange)
        }
        .padding(14)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - 7. Launch Camera Button Card

    private var launchCameraButtonCard: some View {
        VStack(spacing: 10) {
            if case .error(let errMsg) = client.state {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                    Text(errMsg).font(.caption).foregroundColor(.red)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.12))
                .cornerRadius(8)
            }

            if case .connecting(let step) = client.state {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(step).font(.footnote).lineLimit(2)
                    Spacer()
                    Button("取消") { client.stop() }
                        .font(.caption.bold())
                        .buttonStyle(.bordered)
                        .tint(.red)
                }
                .padding(12)
                .background(Color.orange.opacity(0.16))
                .cornerRadius(12)
            } else {
                Button(action: { requestStartCameraStream() }) {
                    HStack {
                        Spacer()
                        Image(systemName: "video.fill")
                        Text("启动独立相机串流取景")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .foregroundColor(.white)
                    .padding(.vertical, 13)
                    .background(Color.orange)
                    .cornerRadius(12)
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Connection Guards

    private func requestStartCameraStream() {
        let profile = cameraManager.activeProfile
        let trimmedHost = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)

        // Prevent accidentally targeting a `_adb-tls-pairing._tcp` port!
        if profile.port > 0 {
            let isOnlyPairingPort = bonjourBrowser.devices.contains {
                $0.kind == .tlsPairing && $0.host == trimmedHost && $0.port == profile.port
            } && !bonjourBrowser.devices.contains {
                ($0.kind == .tlsConnect || $0.kind == .legacyTcp) && $0.host == trimmedHost && $0.port == profile.port
            }
            if isOnlyPairingPort {
                showToast("该端口为临时配对端口！请选用 _adb-tls-connect._tcp 连接端口。")
                return
            }
        }

        if !privacy.hasAcceptedSecurityStatement {
            showSecurityStatementSheet = true
            return
        }

        guard !trimmedHost.isEmpty, profile.port > 0 else {
            launchCameraNow()
            return
        }

        if !profile.isUserConfirmed {
            showConfirmConnectAlert = true
            return
        }

        launchCameraNow()
    }

    private func launchCameraNow() {
        cameraManager.activeProfile.lastConnected = Date()
        cameraManager.saveCurrentState()
        client.startCameraSession(with: cameraManager.activeProfile)
    }

    private func showToast(_ msg: String) {
        localToast = msg
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                if localToast == msg { localToast = nil }
            }
        }
    }
}

/// Honest capability matrix sheet shared by `CameraSetupTabView` and `CameraSessionView`.
public struct CameraCapabilityMatrixSheet: View {
    @Environment(\.dismiss) private var dismiss

    public init() {}

    public var body: some View {
        NavigationStack {
            List {
                Section("scrcpy-server 4.1 已支持并启用") {
                    ForEach(CameraProtocolCapabilityMatrix.scrcpy41Items.filter(\.isSupportedInScrcpy41)) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Label(item.name, systemImage: "checkmark.circle.fill")
                                .font(.subheadline.bold())
                                .foregroundColor(.green)
                            Text(item.technicalNote)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }

                Section("当前未在官方 scrcpy 4.1 实现（已隐藏，禁止虚假控件）") {
                    ForEach(CameraProtocolCapabilityMatrix.scrcpy41Items.filter { !$0.isSupportedInScrcpy41 }) { item in
                        VStack(alignment: .leading, spacing: 4) {
                            Label(item.name, systemImage: "nosign")
                                .font(.subheadline.bold())
                                .foregroundColor(.orange)
                            Text(item.technicalNote)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
            .navigationTitle("相机协议能力清单")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

fileprivate extension View {
    @ViewBuilder
    func cameraDisableAutocap() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never)
        #else
        self
        #endif
    }
}
