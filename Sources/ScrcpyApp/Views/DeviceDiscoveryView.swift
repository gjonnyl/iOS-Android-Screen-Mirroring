import SwiftUI
import Combine
import ScrcpyKit

public enum DiscoveryTab: String, CaseIterable, Identifiable {
    case mirror = "屏幕远控"
    case camera = "相机串流"
    case pair = "无线配对"
    case settings = "设置与许可"

    public var id: String { rawValue }
}

@MainActor
public final class DeviceDiscoveryViewModel: ObservableObject {
    public let profileManager = ProfileManager.shared
    public let bonjourBrowser = AdbBonjourBrowser()
    public let displayCaps = DisplayCapabilities.shared
    public let pairingController = AdbPairingController()

    @Published public var keyFingerprint: String = AdbCrypto.shared.keyFingerprintSHA256
    @Published public var trustedPeers: [AdbTrustedPeer] = AdbTrustedPeersStore.shared.allPeers()
    @Published public var selectedPairingServiceName: String?

    // Modals & confirmations
    @Published public var isRenamingDevice: Bool = false
    @Published public var renamingDeviceName: String = ""
    @Published public var isAddingDevice: Bool = false
    @Published public var newDeviceName: String = ""
    @Published public var newDeviceHost: String = ""
    @Published public var newDevicePort: String = ""
    @Published public var pendingConfirmMode: DiscoveryTab?
    @Published public var showConfirmConnectionAlert: Bool = false
    @Published public var showSecurityStatementSheet: Bool = false
    @Published public var showSchemeAAuthAlert: Bool = false
    @Published public var showRevokeKeyAlert: Bool = false
    @Published public var statusToast: String?

    public let client: ScrcpyClient
    private var cancellables = Set<AnyCancellable>()

    public init(client: ScrcpyClient) {
        self.client = client

        client.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.objectWillChange.send()
                if case .mirroring = self.client.state {
                    self.profileManager.recordSuccessfulConnection(
                        host: self.client.host,
                        port: self.client.port,
                        deviceName: self.client.deviceName
                    )
                    self.trustedPeers = AdbTrustedPeersStore.shared.allPeers()
                }
            }
            .store(in: &cancellables)

        profileManager.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        bonjourBrowser.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.objectWillChange.send()
                // Feed live Bonjour updates into active QR pairing session (exact serviceName match ONLY)
                self.pairingController.handleDiscoveredDevicesForQr(self.bonjourBrowser.devices)
            }
            .store(in: &cancellables)

        displayCaps.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)

        pairingController.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.objectWillChange.send()
                if case .paired(let info) = self.pairingController.state {
                    self.trustedPeers = AdbTrustedPeersStore.shared.allPeers()
                    self.applyPairedDeviceIdentity(info)
                }
            }
            .store(in: &cancellables)
    }

    private func applyPairedDeviceIdentity(_ info: AdbPairSuccessInfo) {
        profileManager.activeProfile.host = info.host
        if !info.deviceGuid.isEmpty {
            profileManager.activeProfile.deviceGuid = info.deviceGuid
        }
        // Automatically populate the REAL `_adb-tls-connect._tcp` port if already discovered (NEVER the pairing port!)
        var resolvedConnectPort: UInt16?
        if let connectSvc = AdbPairingController.resolveConnectEndpoint(
            afterPairing: info,
            discoveredDevices: bonjourBrowser.devices
        ) {
            profileManager.activeProfile.port = connectSvc.port
            profileManager.activeProfile.isUserConfirmed = true
            resolvedConnectPort = connectSvc.port
        }
        profileManager.saveCurrentState()
        // Also keep isolated Camera Streaming endpoint synced with paired device identity
        CameraProfileManager.shared.syncPairedEndpoint(
            host: info.host,
            port: resolvedConnectPort,
            deviceGuid: info.deviceGuid
        )
    }

    public func resolvedPostPairingConnectEndpoint() -> DiscoveredAdbDevice? {
        guard let info = pairingController.lastPairedInfo else { return nil }
        return AdbPairingController.resolveConnectEndpoint(
            afterPairing: info,
            discoveredDevices: bonjourBrowser.devices
        )
    }

    public func requestConnect(mode: DiscoveryTab) {
        let profile = profileManager.activeProfile
        let trimmedHost = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)

        // Guard: prevent accidentally connecting ScrcpyClient to a `_adb-tls-pairing._tcp` port!
        if profile.port > 0 {
            let isOnlyPairingPort = bonjourBrowser.devices.contains {
                $0.kind == .tlsPairing && $0.host == trimmedHost && $0.port == profile.port
            } && !bonjourBrowser.devices.contains {
                ($0.kind == .tlsConnect || $0.kind == .legacyTcp) && $0.host == trimmedHost && $0.port == profile.port
            }
            if isOnlyPairingPort {
                showTemporaryToast("该端口为临时配对端口，不能直接远控！请从局域网发现选择 _adb-tls-connect._tcp 连接端口。")
                return
            }
        }

        guard !trimmedHost.isEmpty, profile.port > 0 else {
            connectDevice(mode: mode)
            return
        }

        // Requirement ⑦: Enforce mandatory 10-second security compliance statement on first authorization
        if !PrivacyAndAuthorizationManager.shared.hasAcceptedSecurityStatement {
            pendingConfirmMode = mode
            showSecurityStatementSheet = true
            return
        }

        if !profile.isUserConfirmed {
            pendingConfirmMode = mode
            showConfirmConnectionAlert = true
            return
        }
        connectDevice(mode: mode)
    }

    public func confirmAndConnect() {
        profileManager.markActiveProfileConfirmed()
        let mode = pendingConfirmMode ?? .mirror
        pendingConfirmMode = nil
        connectDevice(mode: mode)
    }

    public func connectDevice(mode: DiscoveryTab) {
        let profile = profileManager.activeProfile
        displayCaps.refreshDisplayCapability()

        var targetFps = profile.fps
        // Requirement ⑤: Do NOT silently throttle user's target FPS under nominal thermal state in Esports mode!
        if profile.autoDowngradeOnShortfall
            && !profile.enableExperimental144Capture
            && (displayCaps.isLowPowerModeEnabled || displayCaps.thermalState == .critical || displayCaps.thermalState == .serious || profile.fps > displayCaps.hardwareMaxRefreshHz) {
            let maxSafe = displayCaps.effectiveRecommendedMaxFps
            if targetFps > maxSafe {
                targetFps = maxSafe
            }
        }

        client.host = profile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        client.port = profile.port
        client.expectedDeviceGuid = profile.deviceGuid.isEmpty ? nil : profile.deviceGuid
        client.isUserConfirmedDevice = profile.isUserConfirmed
        client.activeDualPreset = profile.activeDualPreset
        client.activeCameraProfile = nil
        client.videoSource = .display
        client.videoCodec = profile.codec
        client.renderBackend = profile.renderBackend
        client.interpolationMode = (profile.activeDualPreset == .esportsUltraLowLatency) ? .off : profile.interpolationMode
        client.maxSize = profile.resolution
        client.bitRate = Int(profile.bitrateMbps * 1_000_000)
        client.maxFps = targetFps
        client.audioEnabled = profile.audioEnabled
        client.audioBufferMs = profile.audioBufferMs
        client.stayAwake = profile.stayAwake
        client.turnPhysicalScreenOff = profile.turnPhysicalScreenOff
        client.localTouchIsolation = profile.localTouchIsolation
        client.aspectManager.scheme = profile.aspectScheme
        client.aspectManager.framingMode = profile.framingMode
        client.aspectManager.respectSafeAreaForDynamicIsland = profile.respectSafeAreaForDynamicIsland
        client.showTouches = profile.showTouches
        client.enableLowLatencyCodecOptions = profile.enableLowLatencyCodecOptions
        client.enableH264SpsReorderPatch = profile.enableH264SpsReorderPatch
        client.autoDowngradeOnShortfall = profile.autoDowngradeOnShortfall
        client.customServerArgs = profile.customServerArgs
        client.start()
    }

    public func quickConnect(to profile: ConnectionProfile, mode: DiscoveryTab) {
        profileManager.selectProfile(profile)
        requestConnect(mode: mode)
    }

    public func applyDiscoveredConnectDevice(_ device: DiscoveredAdbDevice) {
        guard device.kind != .tlsPairing else { return }
        profileManager.activeProfile.host = device.host
        profileManager.activeProfile.port = device.port
        profileManager.activeProfile.isUserConfirmed = false
        if profileManager.activeProfile.name == "iQOO / 我的安卓设备" || profileManager.activeProfile.name == "新建安卓设备" {
            profileManager.activeProfile.name = device.serviceName
        }
        profileManager.saveCurrentState()
        showTemporaryToast("已选用连接端点：\(device.host):\(device.port)")
    }

    public func revokeAdbIdentityAndTrustedPeers() {
        pairingController.cancel(reason: "密钥已撤销，当前配对已中止")
        _ = AdbCrypto.shared.revokeAndRegenerateKey()
        AdbTrustedPeersStore.shared.removeAll()
        keyFingerprint = AdbCrypto.shared.keyFingerprintSHA256
        trustedPeers = []
        profileManager.revokeAllDeviceConfirmations()
        CameraProfileManager.shared.revokeAllConfirmations()
        AdbAuthRateLimiter.shared.resetAll()
        showTemporaryToast("已撤销旧密钥与全部对端证书固定记录，并重新生成 RSA-2048 身份")
    }

    public func showTemporaryToast(_ msg: String) {
        statusToast = msg
        Task {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            await MainActor.run {
                if self.statusToast == msg { self.statusToast = nil }
            }
        }
    }
}

public struct DeviceDiscoveryView: View {
    @StateObject private var vm: DeviceDiscoveryViewModel
    @ObservedObject private var profileManager = ProfileManager.shared
    @ObservedObject private var ux = ScrcpyUserExperienceStore.shared
    @ObservedObject private var privacy = PrivacyAndAuthorizationManager.shared

    @AppStorage("scrcpy_selected_tab_v3") private var currentTab: DiscoveryTab = .mirror
    @AppStorage("scrcpy_pairing_host") private var pairingHostInput: String = ""
    @AppStorage("scrcpy_pairing_port") private var pairingPortInput: String = ""
    // SECURITY: Pairing code MUST stay in volatile RAM only — NEVER persisted via @AppStorage!
    @State private var pairingCodeInput: String = ""
    @State private var pairingMode: AdbPairingMode = .sixDigitCode

    @AppStorage("scrcpy_show_advanced") private var showAdvanced: Bool = false
    @AppStorage("scrcpy_auto_save_photos") private var autoSaveToPhotos: Bool = true
    @AppStorage("scrcpy_extended_bitrate") private var extendedBitrateRange: Bool = false
    @AppStorage("scrcpy_theme_mode") private var themeModeRaw: String = AppThemeMode.system.rawValue
    @State private var showRecordingsSheet: Bool = false
    @State private var showGameModeSheet: Bool = false
    @State private var showDiagnosticsSheet: Bool = false
    @State private var showPrivacySettingsSheet: Bool = false

    public init(client: ScrcpyClient) {
        _vm = StateObject(wrappedValue: DeviceDiscoveryViewModel(client: client))
    }

    private var pageBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGroupedBackground)
        #else
        Color.clear
        #endif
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

    public var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    if let toast = vm.statusToast {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                            Text(toast)
                                .font(.caption.bold())
                            Spacer()
                        }
                        .padding(10)
                        .background(Color.green.opacity(0.14))
                        .cornerRadius(10)
                    }

                    Picker("模式", selection: $currentTab) {
                        ForEach(DiscoveryTab.allCases) { tab in
                            Text(tab.rawValue).tag(tab)
                        }
                    }
                    .pickerStyle(.segmented)

                    // 3-Stage Connection Status Strip (strictly separates Pairing vs ADB Auth vs First Frame)
                    connectionStagesStrip

                    switch currentTab {
                    case .mirror:
                        displayCapabilityBanner
                        lanDiscoveryCard(filterKind: nil)
                        savedDevicesSection
                        connectionCard
                        dualPerformancePresetsCard
                        aspectAdaptationCard
                        performanceAndQualityCard
                        advancedCard
                    case .camera:
                        CameraSetupTabView(
                            client: vm.client,
                            bonjourBrowser: vm.bonjourBrowser,
                            onSwitchToPairTab: { currentTab = .pair }
                        )
                    case .pair:
                        lanDiscoveryCard(filterKind: .tlsPairing)
                        pairingCard
                    case .settings:
                        settingsAndComplianceCard
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .frame(maxWidth: 580)
            }
            .frame(maxWidth: .infinity)
            .background(pageBackground.ignoresSafeArea(edges: .bottom))
            .navigationTitle("Scrcpy 高刷远控")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItemGroup(placement: .primaryAction) {
                    Button(action: { showDiagnosticsSheet = true }) {
                        Label("诊断", systemImage: "waveform.path.ecg")
                    }
                    if currentTab != .camera {
                        Button(action: { showGameModeSheet = true }) {
                            Label("手势", systemImage: "gamecontroller")
                        }
                    }
                    Button(action: { showRecordingsSheet = true }) {
                        Label("录制", systemImage: "film.stack")
                    }
                }
            }
        }
        .onAppear {
            vm.displayCaps.refreshDisplayCapability()
            vm.bonjourBrowser.startScanning()
            if pairingHostInput.isEmpty && !profileManager.activeProfile.host.isEmpty {
                pairingHostInput = profileManager.activeProfile.host
            }
        }
        .onDisappear {
            vm.bonjourBrowser.stopScanning()
            vm.pairingController.cancel(reason: "离开页面，已中止未完成的配对任务")
            pairingCodeInput = ""
        }
        .onChange(of: profileManager.activeProfile) { _ in
            profileManager.saveCurrentState()
        }
        .onChange(of: vm.pairingController.state) { newState in
            if case .paired = newState {
                pairingCodeInput = "" // Wipe sensitive 6-digit code from memory immediately
            }
        }
        .onChange(of: pairingMode) { newMode in
            vm.pairingController.cancel(reason: "已切换配对方式")
            pairingCodeInput = ""
            if newMode == .qrCode {
                vm.bonjourBrowser.refreshScanning()
                vm.pairingController.startQrPairingSession()
            }
        }
        .alert("重命名设备", isPresented: $vm.isRenamingDevice) {
            TextField("设备名称", text: $vm.renamingDeviceName)
            Button("保存") {
                vm.profileManager.renameProfile(id: vm.profileManager.activeProfile.id, newName: vm.renamingDeviceName)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("为该安卓设备设置便于识别的名称（如 iQOO Neo11 Pro+）。")
        }
        .alert("新增安卓设备", isPresented: $vm.isAddingDevice) {
            TextField("设备名称（如 iQOO Neo11 Pro+）", text: $vm.newDeviceName)
            TextField("局域网 IP（如 192.168.1.13）", text: $vm.newDeviceHost)
            TextField("无线调试连接端口（非配对端口，留空自动发现）", text: $vm.newDevicePort)
            Button("添加") {
                let p = UInt16(vm.newDevicePort.filter(\.isNumber)) ?? 0
                _ = vm.profileManager.createNewProfile(name: vm.newDeviceName, host: vm.newDeviceHost, port: p)
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("仅连接可信局域网内您本人拥有并授权的安卓设备，不默认使用公网或固定 5555 端口。")
        }
        .alert("确认连接本人授权设备", isPresented: $vm.showConfirmConnectionAlert) {
            Button("确认并连接") { vm.confirmAndConnect() }
            Button("取消", role: .cancel) { vm.pendingConfirmMode = nil }
        } message: {
            Text(
                "即将通过局域网连接 \(profileManager.activeProfile.host):\(profileManager.activeProfile.port)。\n" +
                "请确认该设备为您本人授权的安卓设备且处于可信 Wi-Fi 局域网；应用遵循安卓系统权限，不捕获受保护屏幕内容。"
            )
        }
        .alert("撤销并重置本机密钥与信任指纹？", isPresented: $vm.showRevokeKeyAlert) {
            Button("确认撤销并重新生成", role: .destructive) { vm.revokeAdbIdentityAndTrustedPeers() }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将删除当前 Keychain 中的 RSA-2048 私钥与全部已固定的安卓证书指纹，并重新生成身份密钥。所有设备下次均需重新配对或确认授权。")
        }
        .sheet(isPresented: $showRecordingsSheet) {
            RecordingsListView()
        }
        .sheet(isPresented: $showGameModeSheet) {
            GameModeSettingsView()
        }
        .sheet(isPresented: $showDiagnosticsSheet) {
            DiagnosticsDashboardView(client: vm.client)
        }
        .sheet(isPresented: $showPrivacySettingsSheet) {
            SecurityAuthorizationSheet(requireTenSecondCountdown: !privacy.hasAcceptedSecurityStatement, onAuthorized: nil)
        }
        .sheet(isPresented: $vm.showSecurityStatementSheet) {
            SecurityAuthorizationSheet(requireTenSecondCountdown: true) {
                vm.confirmAndConnect()
            }
        }
        .alert("授权方案A临时调整安卓主屏分辨率？", isPresented: $vm.showSchemeAAuthAlert) {
            Button("授权启用方案A") {
                profileManager.activeProfile.aspectScheme = .mainDisplayDynamicOverride
                vm.client.aspectManager.schemeAAuthorized = true
                profileManager.saveCurrentState()
            }
            Button("改用方案B（独立虚拟屏）") {
                profileManager.activeProfile.aspectScheme = .independentVirtualDisplay
                profileManager.saveCurrentState()
            }
            Button("保持默认等比", role: .cancel) {
                profileManager.activeProfile.aspectScheme = .standardProportional
                profileManager.saveCurrentState()
            }
        } message: {
            Text("方案A会在连接后临时修改安卓主屏逻辑分辨率与 DPI（wm size/density），并备份原参数在正常关闭或异常断线后下次同设备重连时自动恢复（不覆盖后续手动修改）。若不想改动主屏，推荐使用方案B独立虚拟屏。")
        }
    }

    // MARK: - 3-Stage Milestone Strip
    private var connectionStagesStrip: some View {
        let pairedOk = (vm.pairingController.lastPairedInfo != nil) || !vm.trustedPeers.isEmpty
        let adbOk = vm.client.isAdbAuthenticated
        let firstFrameOk = vm.client.isFirstFrameRendered

        return HStack(spacing: 8) {
            stagePill(step: "1", title: "无线配对", done: pairedOk)
            Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary)
            stagePill(step: "2", title: "ADB 认证", done: adbOk)
            Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary)
            stagePill(step: "3", title: "视频首帧", done: firstFrameOk)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity)
        .background(cardBackground)
        .cornerRadius(12)
    }

    private func stagePill(step: String, title: String, done: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: done ? "checkmark.circle.fill" : "circle")
                .font(.caption)
                .foregroundColor(done ? .green : .secondary)
            Text("\(step).\(title)")
                .font(.caption2.bold())
                .foregroundColor(done ? .primary : .secondary)
        }
    }

    // MARK: - Display Capability Banner
    private var displayCapabilityBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: vm.displayCaps.isProMotionCapable ? "gauge.with.dots.needle.100percent" : "display")
                    .foregroundColor(vm.displayCaps.isProMotionCapable ? .green : .orange)
                Text("本机屏幕硬件上限：\(vm.displayCaps.hardwareMaxRefreshHz) Hz")
                    .font(.caption.bold())
                Spacer()
                Text("热状态：\(vm.displayCaps.thermalStateDescription)")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            if let warn = vm.displayCaps.degradationWarning(forRequestedFps: profileManager.activeProfile.fps) {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundColor(.orange)
                    Text(warn)
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
            } else {
                Text("提示：官方 scrcpy 为内容变化驱动出帧，静态画面低帧率属正常省电行为；动态高刷表现需以真机实测为准。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(12)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - mDNS / Bonjour LAN Discovery Card
    private func lanDiscoveryCard(filterKind: AdbServiceKind?) -> some View {
        let matched = vm.bonjourBrowser.devices.filter { dev in
            if let filterKind { return dev.kind == filterKind }
            return true
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("局域网设备自动发现（mDNS / Bonjour）", systemImage: "dot.radiowaves.left.and.right")
                    .font(.subheadline.bold())
                Spacer()
                Button("刷新") {
                    vm.bonjourBrowser.refreshScanning()
                }
                .font(.caption.bold())
            }

            if matched.isEmpty {
                HStack(spacing: 8) {
                    if vm.bonjourBrowser.isScanning {
                        ProgressView().scaleEffect(0.8)
                    }
                    Text("\(vm.bonjourBrowser.statusMessage)（未发现时可手动输入端点）")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            } else {
                ForEach(matched) { dev in
                    HStack(spacing: 10) {
                        Image(systemName: dev.kind == .tlsPairing ? "key.radiowaves.forward.fill" : "iphone")
                            .foregroundColor(dev.kind == .tlsPairing ? .green : .accentColor)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(dev.serviceName)
                                .font(.caption.bold())
                                .lineLimit(1)
                            Text("\(dev.host):\(String(dev.port)) · \(dev.kind.displayLabel)")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(dev.kind == .tlsPairing ? "填入配对" : "选用连接") {
                            if dev.kind == .tlsPairing {
                                // CRITICAL FIX: cancel any stale in-flight pairing task (e.g. old 38677) BEFORE switching to new port (42943)!
                                vm.pairingController.prepareForEndpointSwitch()
                                pairingMode = .sixDigitCode
                                pairingHostInput = dev.host
                                pairingPortInput = String(dev.port)
                                vm.selectedPairingServiceName = dev.serviceName
                                currentTab = .pair
                                vm.showTemporaryToast("已切换至配对端点 \(dev.host):\(dev.port)")
                            } else {
                                vm.applyDiscoveredConnectDevice(dev)
                            }
                        }
                        .font(.caption.bold())
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                    .padding(10)
                    .background(inputBackground)
                    .cornerRadius(10)
                }
            }
        }
        .padding(14)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - Saved Devices Section
    private var savedDevicesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("已保存设备", systemImage: "iphone.gen3.radiowaves.left.and.right")
                    .font(.subheadline.bold())
                Spacer()
                Button(action: {
                    vm.newDeviceName = ""
                    vm.newDeviceHost = ""
                    vm.newDevicePort = ""
                    vm.isAddingDevice = true
                }) {
                    Label("新增设备", systemImage: "plus.circle.fill")
                        .font(.caption.bold())
                }
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 12) {
                    ForEach(profileManager.profiles) { profile in
                        let isSelected = profile.id == profileManager.activeProfile.id
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Image(systemName: profile.isUserConfirmed ? "checkmark.shield.fill" : "shield")
                                    .foregroundColor(profile.isUserConfirmed ? .green : .secondary)
                                    .font(.caption)
                                Text(profile.performanceMode.displayName)
                                    .font(.caption2.bold())
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Color.accentColor.opacity(0.15))
                                    .cornerRadius(6)
                                Spacer()
                                if isSelected {
                                    Image(systemName: "checkmark.circle.fill")
                                        .foregroundColor(.accentColor)
                                        .font(.caption)
                                }
                            }

                            Text(profile.name)
                                .font(.subheadline.bold())
                                .lineLimit(1)

                            Text(profile.host.isEmpty ? "待配置 IP / 端口" : "\(profile.host):\(profile.port == 0 ? "未填端口" : String(profile.port))")
                                .font(.caption2)
                                .foregroundColor(.secondary)
                                .lineLimit(1)

                            HStack {
                                Button(action: {
                                    vm.renamingDeviceName = profile.name
                                    profileManager.selectProfile(profile)
                                    vm.isRenamingDevice = true
                                }) {
                                    Image(systemName: "pencil")
                                        .font(.caption2)
                                        .padding(6)
                                        .background(inputBackground)
                                        .clipShape(Circle())
                                }
                                .buttonStyle(.plain)

                                if profileManager.profiles.count > 1 {
                                    Button(action: { profileManager.deleteProfile(id: profile.id) }) {
                                        Image(systemName: "trash")
                                            .font(.caption2)
                                            .foregroundColor(.red)
                                            .padding(6)
                                            .background(inputBackground)
                                            .clipShape(Circle())
                                    }
                                    .buttonStyle(.plain)
                                }

                                Spacer()

                                Button(action: { vm.quickConnect(to: profile, mode: currentTab) }) {
                                    Label("连接", systemImage: "play.fill")
                                        .font(.caption2.bold())
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.mini)
                            }
                        }
                        .padding(12)
                        .frame(width: 195)
                        .background(cardBackground)
                        .cornerRadius(14)
                        .overlay(
                            RoundedRectangle(cornerRadius: 14)
                                .stroke(isSelected ? Color.accentColor : Color.secondary.opacity(0.25), lineWidth: isSelected ? 2 : 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture { profileManager.selectProfile(profile) }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    // MARK: - Connection Card
    private var connectionCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("局域网直连配置（连接端口，非配对端口）")
                        .font(.subheadline.bold())
                    Text("当前配置：\(profileManager.activeProfile.name)")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button("重命名") {
                    vm.renamingDeviceName = profileManager.activeProfile.name
                    vm.isRenamingDevice = true
                }
                .font(.caption.bold())
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("安卓设备局域网 IP")
                    .font(.caption.bold())
                    .foregroundColor(.secondary)
                HStack {
                    Image(systemName: "wifi").foregroundColor(.accentColor)
                    TextField("例如 192.168.1.13（仅限可信局域网）", text: $profileManager.activeProfile.host)
                        .textFieldStyle(.plain)
                        .autocorrectionDisabled(true)
                        .disableTextInputAutocapitalization()
                    if !profileManager.activeProfile.host.isEmpty {
                        Button(action: { profileManager.activeProfile.host = "" }) {
                            Image(systemName: "xmark.circle.fill").foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(10)
                .background(inputBackground)
                .cornerRadius(10)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("无线调试连接端口（_adb-tls-connect._tcp）")
                        .font(.caption.bold())
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("传统 TCP 5555") {
                        profileManager.activeProfile.port = 5555
                        profileManager.activeProfile.isUserConfirmed = false
                    }
                    .font(.caption2)
                }

                HStack {
                    Image(systemName: "number").foregroundColor(.accentColor)
                    TextField("无线调试主页面端口（优先点上方自动发现选用）", text: Binding(
                        get: { profileManager.activeProfile.port == 0 ? "" : String(profileManager.activeProfile.port) },
                        set: {
                            let digits = $0.filter(\.isNumber)
                            if let val = UInt16(digits) {
                                profileManager.activeProfile.port = val
                            } else if digits.isEmpty {
                                profileManager.activeProfile.port = 0
                            }
                        }
                    ))
                    .textFieldStyle(.plain)
                    #if os(iOS)
                    .keyboardType(.numberPad)
                    #endif
                }
                .padding(10)
                .background(inputBackground)
                .cornerRadius(10)
            }

            if case .error(let errMsg) = vm.client.state {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.red)
                    Text(errMsg).font(.caption).foregroundColor(.red)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.red.opacity(0.12))
                .cornerRadius(8)
            }

            if case .connecting(let step) = vm.client.state {
                HStack(spacing: 10) {
                    ProgressView()
                    Text(step).font(.footnote).lineLimit(2)
                    Spacer()
                    Button("取消") {
                        vm.client.stop()
                    }
                    .font(.caption.bold())
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity)
                .background(Color.accentColor.opacity(0.16))
                .cornerRadius(12)
            } else {
                Button(action: { vm.requestConnect(mode: .mirror) }) {
                    HStack {
                        Spacer()
                        Image(systemName: "play.fill")
                        Text("连接并开始远控")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .foregroundColor(.white)
                    .padding(.vertical, 12)
                    .background(Color.accentColor)
                    .cornerRadius(12)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - Requirement ⑤ Dual Independent Performance Presets Card
    private var dualPerformancePresetsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("双独立超高性能预设（一键切换）", systemImage: "bolt.shield.fill")
                    .font(.subheadline.bold())
                Spacer()
                Button("保存当前至该预设") {
                    let current = PerformancePresetParameters(
                        resolution: profileManager.activeProfile.resolution,
                        fps: profileManager.activeProfile.fps,
                        bitrateMbps: profileManager.activeProfile.bitrateMbps,
                        codec: profileManager.activeProfile.codec,
                        renderBackend: profileManager.activeProfile.renderBackend,
                        interpolationMode: profileManager.activeProfile.interpolationMode,
                        enableLowLatencyCodecOptions: profileManager.activeProfile.enableLowLatencyCodecOptions,
                        enableH264SpsReorderPatch: profileManager.activeProfile.enableH264SpsReorderPatch,
                        audioBufferMs: profileManager.activeProfile.audioBufferMs
                    )
                    ux.updateParameters(current, for: profileManager.activeProfile.activeDualPreset)
                    vm.showTemporaryToast("已保存参数至「\(profileManager.activeProfile.activeDualPreset.displayName)」")
                }
                .font(.caption2.bold())
            }

            HStack(spacing: 10) {
                ForEach(DualPerformancePresetKind.allCases) { kind in
                    let selected = profileManager.activeProfile.activeDualPreset == kind
                    Button(action: {
                        ux.activeDualPreset = kind
                        profileManager.activeProfile.applyDualPreset(kind, params: ux.parameters(for: kind))
                        profileManager.saveCurrentState()
                    }) {
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Image(systemName: kind == .esportsUltraLowLatency ? "flame.fill" : "sparkles.tv.fill")
                                    .foregroundColor(selected ? .white : .accentColor)
                                Text(kind.displayName)
                                    .font(.caption.bold())
                                Spacer()
                            }
                            Text(kind.subtitle)
                                .font(.system(size: 10))
                                .foregroundColor(selected ? .white.opacity(0.9) : .secondary)
                                .multilineTextAlignment(.leading)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(selected ? Color.accentColor : inputBackground)
                        .foregroundColor(selected ? .white : .primary)
                        .cornerRadius(12)
                    }
                    .buttonStyle(.plain)
                }
            }

            if profileManager.activeProfile.activeDualPreset == .cinemaQualitySmooth {
                VStack(alignment: .leading, spacing: 6) {
                    Text("帧呈现与智能低延迟补帧（60→120，兼容设备支持 Apple VT，否则自动回退 Metal 光流或直通）")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Picker("补帧模式", selection: $profileManager.activeProfile.interpolationMode) {
                        ForEach(FrameInterpolationMode.allCases) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.menu)
                    Text(FrameInterpolationEngine.isAppleVTLowLatencyAvailableOnThisRuntime
                         ? "本机运行时检测：支持 Apple VideoToolbox 低延迟补帧（iOS 26+）"
                         : "本机运行时检测：非 iOS 26+ 或芯片不支持 Apple VT 补帧，启用后将自动回退 Metal 光流或原生直通")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            } else {
                Text("电竞模式固定关闭补帧、优先最新真实帧，正常温度与闲置时不主动降低用户设定目标；仅严重过热/网络严重拥堵/编解码失败触发应急保护。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - Requirement ⑧ Dual-Scheme Aspect Adaptation Card
    private var aspectAdaptationCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("投屏比例智能适配（默认等比 / 方案A / 方案B）", systemImage: "aspectratio")
                .font(.subheadline.bold())

            Picker("适配方案", selection: Binding(
                get: { profileManager.activeProfile.aspectScheme },
                set: { newVal in
                    if newVal == .mainDisplayDynamicOverride {
                        vm.showSchemeAAuthAlert = true
                    } else {
                        profileManager.activeProfile.aspectScheme = newVal
                    }
                }
            )) {
                ForEach(DisplayAdaptationScheme.allCases) { sc in
                    Text(sc.displayName).tag(sc)
                }
            }
            .pickerStyle(.menu)

            Text(profileManager.activeProfile.aspectScheme.shortDescription)
                .font(.caption2)
                .foregroundColor(.secondary)

            HStack {
                Text("画幅裁切（绝不拉伸）").font(.caption).foregroundColor(.secondary)
                Spacer()
                Picker("画幅", selection: $profileManager.activeProfile.framingMode) {
                    ForEach(VideoFramingMode.allCases) { fm in
                        Text(fm.displayName).tag(fm)
                    }
                }
                .pickerStyle(.menu)
            }

            Toggle("兼容灵动岛安全区（避免画面与边缘触控被遮挡）", isOn: $profileManager.activeProfile.respectSafeAreaForDynamicIsland)
                .font(.caption.bold())
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - Performance Mode & Video/Audio Card
    private var performanceAndQualityCard: some View {
        let maxBitrate: Double = extendedBitrateRange ? 50.0 : 20.0

        return VStack(alignment: .leading, spacing: 14) {
            Text("性能模式与视频/音频参数")
                .font(.subheadline.bold())

            VStack(alignment: .leading, spacing: 6) {
                Text("性能档位（建议首次实测从「60 稳定」起步，稳定后再切换「120 高刷」）")
                    .font(.caption2)
                    .foregroundColor(.secondary)

                Picker("性能模式", selection: Binding(
                    get: { profileManager.activeProfile.performanceMode },
                    set: { profileManager.activeProfile.applyPerformanceMode($0) }
                )) {
                    ForEach(ScrcpyPerformanceMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("目标帧率上限（max_fps）")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("目标帧率", selection: Binding(
                    get: { profileManager.activeProfile.fps },
                    set: {
                        profileManager.activeProfile.fps = $0
                        profileManager.activeProfile.performanceMode = .custom
                    }
                )) {
                    Text("60").tag(60)
                    Text("90").tag(90)
                    Text("120").tag(120)
                    if profileManager.activeProfile.enableExperimental144Capture {
                        Text("144(实验)").tag(144)
                    }
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("最大分辨率")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("分辨率", selection: Binding(
                    get: { profileManager.activeProfile.resolution },
                    set: {
                        profileManager.activeProfile.resolution = $0
                        profileManager.activeProfile.performanceMode = .custom
                    }
                )) {
                    Text("720p").tag(1280)
                    Text("1080p").tag(1920)
                    Text("原尺寸").tag(0)
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("视频编码（H.264 优先延迟测试，HEVC 对比画质带宽）")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("编码格式", selection: $profileManager.activeProfile.codec) {
                    Text("H.264").tag(ScrcpyVideoCodec.h264)
                    Text("H.265 (HEVC)").tag(ScrcpyVideoCodec.h265)
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("iOS 硬解渲染方案")
                    .font(.caption)
                    .foregroundColor(.secondary)
                Picker("渲染引擎", selection: $profileManager.activeProfile.renderBackend) {
                    Text("VT + Metal").tag(ScrcpyRenderBackend.videoToolboxMetal)
                    Text("DisplayLayer").tag(ScrcpyRenderBackend.sampleBufferLayer)
                }
                .pickerStyle(.segmented)
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("目标码率").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Text("\(Int(profileManager.activeProfile.bitrateMbps)) Mbps")
                        .font(.caption.bold())
                        .foregroundColor(.accentColor)
                }
                Slider(
                    value: Binding(
                        get: { min(maxBitrate, profileManager.activeProfile.bitrateMbps) },
                        set: {
                            profileManager.activeProfile.bitrateMbps = $0
                            profileManager.activeProfile.performanceMode = .custom
                        }
                    ),
                    in: 2...maxBitrate,
                    step: 1
                )
            }

            Divider()

            Toggle("转发系统音频（Android 11+，与视频独立隔离）", isOn: $profileManager.activeProfile.audioEnabled)
                .font(.caption.bold())

            if profileManager.activeProfile.audioEnabled {
                HStack {
                    Text("音频目标缓冲").font(.caption).foregroundColor(.secondary)
                    Spacer()
                    Picker("音频缓冲", selection: $profileManager.activeProfile.audioBufferMs) {
                        Text("20ms").tag(20.0)
                        Text("40ms").tag(40.0)
                        Text("80ms").tag(80.0)
                        Text("150ms").tag(150.0)
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 240)
                }
            }

            Toggle("能力不足时自动降级并提示（防伪 120）", isOn: $profileManager.activeProfile.autoDowngradeOnShortfall)
                .font(.caption.bold())

            Toggle("录制完成自动保存到系统相册", isOn: $autoSaveToPhotos)
                .font(.caption.bold())
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - Advanced Options Card
    private var advancedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: { withAnimation { showAdvanced.toggle() } }) {
                HStack {
                    Image(systemName: "slider.horizontal.3").foregroundColor(.accentColor)
                    Text("高级编码与实验参数").font(.subheadline.bold())
                    Spacer()
                    Image(systemName: showAdvanced ? "chevron.up" : "chevron.down")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }
            .buttonStyle(.plain)

            if showAdvanced {
                VStack(alignment: .leading, spacing: 10) {
                    Toggle("发送安卓低延迟编码参数（low-latency/operating-rate）", isOn: $profileManager.activeProfile.enableLowLatencyCodecOptions)
                    Toggle("H.264 SPS 零重排补丁（max_num_reorder_frames=0）", isOn: $profileManager.activeProfile.enableH264SpsReorderPatch)
                    Toggle("扩展高码率范围至 50 Mbps（供高刷实测调参）", isOn: $extendedBitrateRange)
                    Toggle("解锁实验性 144 FPS 安卓采集请求（iPhone 屏上限 120Hz）", isOn: $profileManager.activeProfile.enableExperimental144Capture)
                    Toggle("连接期间保持安卓设备唤醒（独立开关，关闭即恢复原休眠）", isOn: $profileManager.activeProfile.stayAwake)
                    Toggle("连接后自动关闭安卓实体屏幕继续远控（保留远控与音视频）", isOn: $profileManager.activeProfile.turnPhysicalScreenOff)
                    Toggle("启用本机防误触（按非 Root 设备能力降级提示，保留电源键退出）", isOn: $profileManager.activeProfile.localTouchIsolation)
                    Toggle("安卓端显示触控点（show_touches）", isOn: $profileManager.activeProfile.showTouches)

                    VStack(alignment: .leading, spacing: 4) {
                        Text("自定义 scrcpy-server 参数（key=value）：")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                        TextField("例如 crop=1080:1920:0:0", text: $profileManager.activeProfile.customServerArgs)
                            .font(.system(.caption, design: .monospaced))
                            .padding(8)
                            .background(inputBackground)
                            .cornerRadius(8)
                    }
                }
                .font(.caption)
                .padding(.top, 4)
            }
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - Dual-Mode Wireless ADB Pairing Card (6-Digit Code + Native Android QR Code)
    private var pairingCard: some View {
        let cryptoVerified = AdbPairService.supportsStandaloneOnDevicePairing

        return VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: cryptoVerified ? "lock.shield.fill" : "exclamationmark.shield.fill")
                    .font(.title2)
                    .foregroundColor(cryptoVerified ? .green : .orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Android 11–17 无线 ADB 配对")
                        .font(.subheadline.bold())
                    Text(cryptoVerified
                         ? "BoringSSL 运行时 SPAKE2 自检通过（TLS 1.3 双向认证已启用）"
                         : "未检测到通过自检的 BoringSSL 加密引擎，真机独立配对需开启 ENABLE_BORINGSSL=1 编译")
                        .font(.caption2)
                        .foregroundColor(cryptoVerified ? .green : .orange)
                }
            }

            // Dual mode switcher: 6-digit code | Native Android QR code
            Picker("配对方式", selection: $pairingMode) {
                ForEach(AdbPairingMode.allCases) { m in
                    Text(m.rawValue).tag(m)
                }
            }
            .pickerStyle(.segmented)

            if pairingMode == .sixDigitCode {
                sixDigitPairingSection
            } else {
                qrCodePairingSection
            }

            // Live Pairing State Machine Feedback + Cancel Button
            pairingStateFeedbackSection

            // Post-Pairing Next Step Card (strictly resolves `_adb-tls-connect._tcp`, NEVER pairing port!)
            if case .paired(let info) = vm.pairingController.state {
                postPairingConnectCard(info: info)
            }

            Divider()

            // Keychain Identity & Pinned Peers Management
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("本机 Keychain ADB 指纹", systemImage: "key.fill")
                        .font(.caption.bold())
                    Spacer()
                    Text(vm.keyFingerprint)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                }

                if !vm.trustedPeers.isEmpty {
                    Text("已配对可信设备：\(vm.trustedPeers.count) 台（最新记录指纹：\(vm.trustedPeers.last?.shortFingerprintDisplay ?? "")）")
                        .font(.caption2)
                        .foregroundColor(.green)
                }

                HStack {
                    Button(role: .destructive, action: { vm.showRevokeKeyAlert = true }) {
                        Label("撤销密钥与信任", systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption.bold())
                    }
                    .buttonStyle(.bordered)

                    Spacer()

                    Button("解除失败锁定") {
                        AdbAuthRateLimiter.shared.resetAll()
                        vm.showTemporaryToast("已重置认证失败冷却计数")
                    }
                    .font(.caption)
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }

    // MARK: - 6-Digit Pairing Section
    private var sixDigitPairingSection: some View {
        let busy = vm.pairingController.state.isBusy

        return VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("六位码配对步骤（配对码仅驻留内存，绝不落盘）：")
                    .font(.caption.bold())
                Text("1. 在 iQOO 进入「设置 > 开发者选项 > 无线调试 > 使用配对码配对设备」（保持弹窗开启，关闭即端口失效）。\n2. 点击上方刚发现的「填入配对」或手动输入弹窗中的临时配对端口与 6 位码。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(10)
            .background(inputBackground)
            .cornerRadius(10)

            VStack(alignment: .leading, spacing: 6) {
                Text("设备局域网 IP").font(.caption.bold()).foregroundColor(.secondary)
                TextField("例如 192.168.1.13", text: $pairingHostInput)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled(true)
                    .disableTextInputAutocapitalization()
                    .disabled(busy)
                    .padding(10)
                    .background(inputBackground)
                    .cornerRadius(10)
            }

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Text("临时配对端口").font(.caption.bold()).foregroundColor(.secondary)
                    TextField("例如 42943", text: $pairingPortInput)
                        .textFieldStyle(.plain)
                        .disabled(busy)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .padding(10)
                        .background(inputBackground)
                        .cornerRadius(10)
                }

                VStack(alignment: .leading, spacing: 6) {
                    Text("6 位配对码（不落盘）").font(.caption.bold()).foregroundColor(.secondary)
                    TextField("6 位数字", text: $pairingCodeInput)
                        .textFieldStyle(.plain)
                        .font(.system(.body, design: .monospaced).bold())
                        .disabled(busy)
                        #if os(iOS)
                        .keyboardType(.numberPad)
                        #endif
                        .padding(10)
                        .background(inputBackground)
                        .cornerRadius(10)
                }
            }

            HStack(spacing: 10) {
                Button(action: {
                    let hostToUse = pairingHostInput.isEmpty ? profileManager.activeProfile.host : pairingHostInput
                    vm.pairingController.startSixDigitPairing(
                        host: hostToUse,
                        portText: pairingPortInput,
                        code: pairingCodeInput,
                        selectedServiceName: vm.selectedPairingServiceName,
                        discoveredDevices: vm.bonjourBrowser.devices
                    )
                }) {
                    HStack {
                        Spacer()
                        if busy { ProgressView().padding(.trailing, 6) }
                        Text(busy ? "配对进行中..." : "发起六位码无线配对")
                            .fontWeight(.semibold)
                        Spacer()
                    }
                    .foregroundColor(.white)
                    .padding(.vertical, 12)
                    .background(busy ? Color.green.opacity(0.6) : Color.green)
                    .cornerRadius(12)
                }
                .buttonStyle(.plain)
                .disabled(busy)

                if busy {
                    Button(role: .destructive, action: {
                        vm.pairingController.cancel(reason: "用户手动取消配对，已立即释放 Socket")
                    }) {
                        Text("取消")
                            .fontWeight(.semibold)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 12)
                            .background(Color.red.opacity(0.15))
                            .foregroundColor(.red)
                            .cornerRadius(12)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    // MARK: - Native Android QR Code Pairing Section (`WIFI:T:ADB;S:...;P:...;;`)
    private var qrCodePairingSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Android 原生二维码配对（iPhone 展示，iQOO 扫描）：")
                    .font(.caption.bold())
                Text("1. 在 iQOO 打开「设置 > 开发者选项 > 无线调试 > 使用二维码配对设备」。\n2. 用 iQOO 摄像头扫描下方一次性二维码，iPhone 将自动通过 Bonjour 精确匹配本次随机服务名并完成 SPAKE2 配对。\n3. 若部分定制 ROM 不支持原生扫码配对，请随时切回「六位码配对」。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            .padding(10)
            .background(inputBackground)
            .cornerRadius(10)

            if let session = vm.pairingController.qrSession {
                VStack(spacing: 10) {
                    #if canImport(CoreImage) && canImport(UIKit)
                    if let uiImage = AdbQrCodeImageRenderer.renderUIImage(from: session.qrPayloadString, scale: 8.0) {
                        Image(uiImage: uiImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 210, height: 210)
                            .padding(14)
                            .background(Color.white)
                            .cornerRadius(14)
                            .shadow(color: .black.opacity(0.1), radius: 4, y: 2)
                    }
                    #else
                    Text("二维码预览仅在 iOS 真机显示（\(session.serviceName)）")
                        .font(.caption)
                    #endif

                    HStack(spacing: 8) {
                        ProgressView().scaleEffect(0.75)
                        Text("等待 iQOO 扫码广播 \(session.serviceName) · 剩余 \(vm.pairingController.qrRemainingSeconds) 秒")
                            .font(.caption.bold())
                            .foregroundColor(.accentColor)
                    }

                    HStack(spacing: 10) {
                        Button(action: {
                            vm.bonjourBrowser.refreshScanning()
                            vm.pairingController.startQrPairingSession()
                        }) {
                            Label("刷新二维码", systemImage: "arrow.clockwise")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.borderedProminent)

                        Button(role: .destructive, action: {
                            vm.pairingController.cancel(reason: "已取消二维码配对并销毁一次性密钥")
                        }) {
                            Label("取消", systemImage: "xmark")
                                .font(.caption.bold())
                        }
                        .buttonStyle(.bordered)

                        Button("改用六位码") {
                            pairingMode = .sixDigitCode
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            } else {
                HStack(spacing: 10) {
                    Button(action: {
                        vm.bonjourBrowser.refreshScanning()
                        vm.pairingController.startQrPairingSession()
                    }) {
                        Label("生成一次性配对二维码", systemImage: "qrcode")
                            .font(.subheadline.bold())
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                    }
                    .buttonStyle(.borderedProminent)

                    if vm.pairingController.state.isBusy {
                        Button(role: .destructive, action: {
                            vm.pairingController.cancel(reason: "用户手动取消扫码配对")
                        }) {
                            Text("取消")
                                .font(.subheadline.bold())
                                .padding(.horizontal, 14)
                                .padding(.vertical, 10)
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
        }
    }

    // MARK: - Pairing State Feedback Banner
    @ViewBuilder
    private var pairingStateFeedbackSection: some View {
        switch vm.pairingController.state {
        case .idle, .awaitingQrScan:
            EmptyView()
        case .inProgress(_, let host, let port, let mode, let phase):
            HStack(alignment: .top, spacing: 8) {
                ProgressView().scaleEffect(0.85)
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(mode.rawValue) · 冻结目标 \(host):\(String(port))")
                        .font(.caption.bold())
                    Text(phase.rawValue)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Spacer()
            }
            .padding(10)
            .background(Color.accentColor.opacity(0.12))
            .cornerRadius(8)

        case .paired(let info):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "checkmark.circle.fill").foregroundColor(.green)
                VStack(alignment: .leading, spacing: 3) {
                    Text("阶段 1 已通过：\(info.summary)")
                        .font(.caption.bold())
                        .foregroundColor(.green)
                    Text("设备标识：\(info.redactedDeviceLabel) · 仅表示配对完成，请继续执行阶段 2 连接动态端口。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.green.opacity(0.12))
            .cornerRadius(8)

        case .cancelled(let msg):
            HStack(spacing: 8) {
                Image(systemName: "stop.circle.fill").foregroundColor(.secondary)
                Text(msg).font(.caption).foregroundColor(.secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(inputBackground)
            .cornerRadius(8)

        case .failed(let failure):
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill").foregroundColor(.orange)
                Text(failure.localizedDescription)
                    .font(.caption)
                    .foregroundColor(.primary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.orange.opacity(0.14))
            .cornerRadius(8)
        }
    }

    // MARK: - Post-Pairing Connect Endpoint Resolver Card
    private func postPairingConnectCard(info: AdbPairSuccessInfo) -> some View {
        let resolvedConnect = vm.resolvedPostPairingConnectEndpoint()

        return VStack(alignment: .leading, spacing: 8) {
            Text("下一步：建立认证连接（_adb-tls-connect._tcp）")
                .font(.caption.bold())

            if let svc = resolvedConnect {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已自动解析最新连接端口：\(svc.host):\(String(svc.port))")
                            .font(.caption.bold())
                            .foregroundColor(.accentColor)
                        Text("服务实例：\(svc.serviceName)（绝不复用临时配对端口 \(info.pairingPort)）")
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button("立即连接") {
                        profileManager.activeProfile.host = svc.host
                        profileManager.activeProfile.port = svc.port
                        profileManager.activeProfile.deviceGuid = info.deviceGuid
                        profileManager.activeProfile.isUserConfirmed = true
                        profileManager.saveCurrentState()
                        currentTab = .mirror
                        vm.connectDevice(mode: .mirror)
                    }
                    .font(.caption.bold())
                    .buttonStyle(.borderedProminent)
                }
            } else {
                HStack {
                    Text("尚未广播 _adb-tls-connect._tcp 连接端口：请确认安卓已开启“无线调试”总开关，或点击刷新扫描 / 切回屏幕远控手动填写无线调试主页面端口。")
                        .font(.caption2)
                        .foregroundColor(.secondary)
                    Button("刷新") {
                        vm.bonjourBrowser.refreshScanning()
                    }
                    .font(.caption.bold())
                    .buttonStyle(.bordered)
                }
            }
        }
        .padding(10)
        .background(inputBackground)
        .cornerRadius(10)
    }

    // MARK: - Settings, Permissions & Licenses Card
    private var settingsAndComplianceCard: some View {
        let verifiedAsset = vm.client.resolveVerifiedServerAsset()

        return VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text("外观主题").font(.subheadline.bold())
                Picker("主题", selection: $themeModeRaw) {
                    ForEach(AppThemeMode.allCases) { mode in
                        Text(mode.title).tag(mode.rawValue)
                    }
                }
                .pickerStyle(.segmented)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Text("扩展功能、安全授权与一键诊断").font(.subheadline.bold())
                HStack(spacing: 10) {
                    Button(action: { showGameModeSheet = true }) {
                        Label("游戏手势与三键", systemImage: "gamecontroller.fill")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)

                    Button(action: { showDiagnosticsSheet = true }) {
                        Label("性能监控与测速", systemImage: "waveform.path.ecg")
                            .font(.caption.bold())
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                }

                Button(action: { showPrivacySettingsSheet = true }) {
                    Label(
                        privacy.hasAcceptedSecurityStatement ? "安全授权声明与隐私保护（已授权）" : "阅读 10 秒安全声明与本机授权",
                        systemImage: "checkmark.shield.fill"
                    )
                    .font(.caption.bold())
                    .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("权限与安全边界说明").font(.subheadline.bold())
                Text("• 本地网络权限：仅用于在同一可信局域网内发现并直连您本人授权的安卓设备，不配置公网端口、不经过任何云中转。\n• 凭据安全：ADB RSA-2048 身份私钥与配对记录保存在系统 Keychain，配对码与一次性二维码密钥仅驻留内存不落盘，支持随时撤销重置。\n• TLS 校验：无线配对与 STLS 均强制 SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT 校验对端有效 X.509 证书，并由安卓 adbd 核验本机 Keychain RSA-2048 客户端证书（严格遵循 AOSP 分离配对临时证书与连接临时证书的规范）。\n• 系统权限边界：不捕获受保护屏幕（FLAG_SECURE）。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineSpacing(3)
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("内核校验与开源许可声明").font(.subheadline.bold())
                if let asset = verifiedAsset {
                    Text("内置服务端版本：scrcpy-server v\(asset.version)（协议族：\(asset.protocolFamily)）")
                        .font(.caption.bold())
                    Text("SHA-256：\(asset.sha256)")
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundColor(.secondary)
                } else {
                    Text("未检测到经 SHA-256 核验的 scrcpy-server.jar 资源。")
                        .font(.caption)
                        .foregroundColor(.red)
                }
                Text("• 主工程 ScrcpyKit-120Hz v2.3.0：MIT License。\n• 内置服务端 scrcpy-server：Apache License 2.0（Genymobile / Romain Vimont）。\n• 可选 BoringSSL 模块（ENABLE_BORINGSSL=1）：OpenSSL / ISC / BSD License。\n• 严格零 GPL 源码混入：Moonlight iOS（GPL-3.0）仅作高刷系统 API 架构参考。")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineSpacing(3)
            }
        }
        .padding(16)
        .background(cardBackground)
        .cornerRadius(14)
    }
}

fileprivate extension View {
    @ViewBuilder
    func disableTextInputAutocapitalization() -> some View {
        #if os(iOS)
        self.textInputAutocapitalization(.never)
        #else
        self
        #endif
    }
}
