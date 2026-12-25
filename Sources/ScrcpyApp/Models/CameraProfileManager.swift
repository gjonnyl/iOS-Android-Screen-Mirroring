import Foundation
import Combine
import ScrcpyKit

/// Completely isolated configuration & dynamic lens discovery cache manager for「相机串流」.
/// Never shares persistence keys, presets, or screen-mirroring flags with `ProfileManager` (`ConnectionProfile`).
@MainActor
public final class CameraProfileManager: ObservableObject {
    public static let shared = CameraProfileManager()

    private let profilesKey = "scrcpy_camera_profiles_v23"
    private let activeIdKey = "scrcpy_active_camera_profile_id_v23"
    private let cacheKey = "scrcpy_camera_discovery_cache_v23"

    @Published public var profiles: [CameraStreamProfile] = []
    @Published public var activeProfile: CameraStreamProfile {
        didSet { saveCurrentState() }
    }
    @Published public private(set) var discoveryCaches: [String: CameraDeviceDiscoveryCache] = [:]
    @Published public private(set) var isProbingCameras: Bool = false
    @Published public private(set) var lastProbeError: String?
    @Published public private(set) var lastProbeSummary: String?

    private init() {
        var loaded: [CameraStreamProfile] = []
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let decoded = try? JSONDecoder().decode([CameraStreamProfile].self, from: data),
           !decoded.isEmpty {
            loaded = decoded
        }

        if loaded.isEmpty {
            loaded = [CameraStreamProfile(name: "iQOO / 安卓相机串流")]
        }
        self.profiles = loaded

        if let savedIdStr = UserDefaults.standard.string(forKey: activeIdKey),
           let savedId = UUID(uuidString: savedIdStr),
           let found = loaded.first(where: { $0.id == savedId }) {
            self.activeProfile = found
        } else {
            self.activeProfile = loaded[0]
        }

        if let cacheData = UserDefaults.standard.data(forKey: cacheKey),
           let decodedCache = try? JSONDecoder().decode([String: CameraDeviceDiscoveryCache].self, from: cacheData) {
            self.discoveryCaches = decodedCache
        }
    }

    /// Discovered camera hardware list for the active target device (matched by deviceGuid or host).
    public var activeDiscoveryCache: CameraDeviceDiscoveryCache? {
        let guid = activeProfile.deviceGuid.trimmingCharacters(in: .whitespacesAndNewlines)
        if !guid.isEmpty, let byGuid = discoveryCaches[guid] {
            return byGuid
        }
        let host = activeProfile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty, let byHost = discoveryCaches[host] {
            return byHost
        }
        return nil
    }

    public var activeDiscoveredCameras: [AndroidCameraCapability] {
        activeDiscoveryCache?.cameras ?? []
    }

    /// Currently selected lens capability (exact `cameraId` match or first matching `cameraFacing`).
    public var selectedCameraCapability: AndroidCameraCapability? {
        let cams = activeDiscoveredCameras
        if let cid = activeProfile.cameraId, !cid.isEmpty,
           let exact = cams.first(where: { $0.id == cid }) {
            return exact
        }
        return cams.first(where: { $0.facing == activeProfile.cameraFacing }) ?? cams.first
    }

    public func saveCurrentState() {
        if let idx = profiles.firstIndex(where: { $0.id == activeProfile.id }) {
            profiles[idx] = activeProfile
        } else {
            profiles.append(activeProfile)
        }
        if let encoded = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(encoded, forKey: profilesKey)
        }
        UserDefaults.standard.set(activeProfile.id.uuidString, forKey: activeIdKey)
    }

    private func saveDiscoveryCaches() {
        if let encoded = try? JSONEncoder().encode(discoveryCaches) {
            UserDefaults.standard.set(encoded, forKey: cacheKey)
        }
    }

    /// Syncs a newly paired device's host/connect-port/GUID so Camera tab is immediately ready without retyping.
    public func syncPairedEndpoint(host: String, port: UInt16?, deviceGuid: String) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty else { return }
        activeProfile.host = trimmedHost
        if let port, port > 0 {
            activeProfile.port = port
            activeProfile.isUserConfirmed = true
        }
        if !deviceGuid.isEmpty {
            activeProfile.deviceGuid = deviceGuid
        }
        saveCurrentState()
    }

    public func applyDiscoveredConnectDevice(_ device: DiscoveredAdbDevice) {
        guard device.kind != .tlsPairing else { return }
        activeProfile.host = device.host
        activeProfile.port = device.port
        activeProfile.isUserConfirmed = false
        if activeProfile.name == "iQOO / 安卓相机串流" {
            activeProfile.name = "\(device.serviceName) 相机"
        }
        saveCurrentState()
    }

    public func markActiveProfileConfirmed() {
        activeProfile.isUserConfirmed = true
        saveCurrentState()
    }

    public func revokeAllConfirmations() {
        for idx in profiles.indices {
            profiles[idx].isUserConfirmed = false
            profiles[idx].screenOffPhotographyAuthorized = false
            profiles[idx].screenOffPhotographyEnabled = false
        }
        activeProfile.isUserConfirmed = false
        activeProfile.screenOffPhotographyAuthorized = false
        activeProfile.screenOffPhotographyEnabled = false
        saveCurrentState()
    }

    /// Selects a discovered lens and reconciles resolution, FPS, high-speed, torch & zoom against hardware capability.
    public func selectCamera(_ capability: AndroidCameraCapability) {
        activeProfile.cameraId = capability.id
        activeProfile.cameraFacing = capability.facing

        // Validate high-speed mode against selected lens
        if activeProfile.cameraHighSpeed && !capability.supportsAnyHighSpeed {
            activeProfile.cameraHighSpeed = false
            activeProfile.cameraSize = nil
        }

        let validSizes = capability.supportedSizes(highSpeed: activeProfile.cameraHighSpeed)
        if let curSize = activeProfile.cameraSize, !validSizes.isEmpty, !validSizes.contains(curSize) {
            activeProfile.cameraSize = validSizes.contains("1920x1080") ? "1920x1080" : validSizes.first
        }

        let validFps = capability.supportedFpsOptions(forSize: activeProfile.cameraSize, highSpeed: activeProfile.cameraHighSpeed)
        if !validFps.isEmpty && !validFps.contains(activeProfile.cameraFps) {
            activeProfile.cameraFps = validFps.contains(60) ? 60 : (validFps.max() ?? 30)
        }

        if capability.hasFlash == false {
            activeProfile.initialTorchOn = false
        }
        if let lo = capability.zoomMin, let hi = capability.zoomMax {
            activeProfile.initialZoom = min(hi, max(lo, activeProfile.initialZoom))
        } else {
            activeProfile.initialZoom = 1.0
        }
        saveCurrentState()
    }

    /// Dynamically enumerates Android cameras over authenticated ADB using `scrcpy-server 4.1 list_camera_sizes=true`.
    public func probeActiveDeviceCameras(serverAsset: ScrcpyServerAsset?) async {
        guard !isProbingCameras else { return }
        guard let asset = serverAsset else {
            lastProbeError = "未找到内置 scrcpy-server.jar 资源，无法探测安卓镜头。"
            return
        }

        let host = activeProfile.host.trimmingCharacters(in: .whitespacesAndNewlines)
        let port = activeProfile.port
        guard !host.isEmpty, port > 0 else {
            lastProbeError = "请先选用局域网发现的安卓连接端口（_adb-tls-connect._tcp）或输入 IP 与端口。"
            return
        }

        isProbingCameras = true
        lastProbeError = nil
        lastProbeSummary = nil
        defer { isProbingCameras = false }

        do {
            let cache = try await CameraCapabilityProber.probeCameras(
                host: host,
                port: port,
                expectedDeviceGuid: activeProfile.deviceGuid.isEmpty ? nil : activeProfile.deviceGuid,
                isUserConfirmedDevice: activeProfile.isUserConfirmed,
                serverAsset: asset
            )

            // Store under BOTH probed serial key and host for reliable lookup
            discoveryCaches[cache.deviceKey] = cache
            if !host.isEmpty {
                discoveryCaches[host] = cache
            }
            if !activeProfile.deviceGuid.isEmpty {
                discoveryCaches[activeProfile.deviceGuid] = cache
            }
            saveDiscoveryCaches()

            // Reconcile current camera selection against newly probed cameras
            if let existingId = activeProfile.cameraId,
               let matched = cache.cameras.first(where: { $0.id == existingId }) {
                selectCamera(matched)
            } else if let defaultCam = cache.cameras.first(where: { $0.facing == activeProfile.cameraFacing }) ?? cache.cameras.first {
                selectCamera(defaultCam)
            }

            let hsCount = cache.cameras.filter(\.supportsAnyHighSpeed).count
            let flashNote = cache.flashProbedFromDumpsys ? "含补光灯探测" : "补光灯能力由系统实测决定"
            lastProbeSummary = "已探测到 \(cache.cameras.count) 颗镜头（其中 \(hsCount) 颗支持高速采集，\(flashNote)）"
        } catch {
            lastProbeError = error.localizedDescription
        }
    }
}
