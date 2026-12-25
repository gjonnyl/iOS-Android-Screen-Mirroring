import Foundation
import Combine
import ScrcpyKit

@MainActor
public final class ProfileManager: ObservableObject {
    public static let shared = ProfileManager()

    private let profilesKey = "scrcpy_saved_profiles_v3"
    private let activeIdKey = "scrcpy_active_profile_id_v3"

    @Published public var profiles: [ConnectionProfile] = []
    @Published public var activeProfile: ConnectionProfile {
        didSet {
            saveCurrentState()
        }
    }

    private init() {
        var loadedProfiles: [ConnectionProfile] = []

        // 1. Load v3 profiles
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let decoded = try? JSONDecoder().decode([ConnectionProfile].self, from: data),
           !decoded.isEmpty {
            loadedProfiles = decoded
        }

        // 2. Migrate from legacy v2 profiles if present
        if loadedProfiles.isEmpty,
           let data = UserDefaults.standard.data(forKey: "scrcpy_saved_profiles_v2"),
           let decoded = try? JSONDecoder().decode([ConnectionProfile].self, from: data),
           !decoded.isEmpty {
            loadedProfiles = decoded
        }

        // 3. Clean default profile: NO hardcoded IP or default 5555 port!
        if loadedProfiles.isEmpty {
            let defaultProfile = ConnectionProfile(
                name: "iQOO / 我的安卓设备",
                host: "",
                port: 0,
                performanceMode: .stable60,
                resolution: 1920,
                bitrateMbps: 8.0,
                fps: 60,
                codec: .h264,
                renderBackend: .videoToolboxMetal,
                audioEnabled: true,
                audioBufferMs: 40.0
            )
            loadedProfiles = [defaultProfile]
        }

        self.profiles = loadedProfiles

        if let savedActiveIdString = UserDefaults.standard.string(forKey: activeIdKey),
           let savedActiveId = UUID(uuidString: savedActiveIdString),
           let found = loadedProfiles.first(where: { $0.id == savedActiveId }) {
            self.activeProfile = found
        } else {
            self.activeProfile = loadedProfiles[0]
        }
    }

    public func selectProfile(_ profile: ConnectionProfile) {
        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            self.activeProfile = profiles[index]
            UserDefaults.standard.set(profile.id.uuidString, forKey: activeIdKey)
        }
    }

    public func selectProfile(id: UUID) {
        if let found = profiles.first(where: { $0.id == id }) {
            self.activeProfile = found
            UserDefaults.standard.set(id.uuidString, forKey: activeIdKey)
        }
    }

    public func saveCurrentState() {
        if let index = profiles.firstIndex(where: { $0.id == activeProfile.id }) {
            profiles[index] = activeProfile
        } else {
            profiles.append(activeProfile)
        }

        if let encoded = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(encoded, forKey: profilesKey)
        }
        UserDefaults.standard.set(activeProfile.id.uuidString, forKey: activeIdKey)
    }

    @discardableResult
    public func createNewProfile(name: String, host: String, port: UInt16 = 0) -> ConnectionProfile {
        let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let newProfile = ConnectionProfile(
            name: trimmedName.isEmpty ? "新建安卓设备" : trimmedName,
            host: trimmedHost,
            port: port,
            performanceMode: activeProfile.performanceMode,
            resolution: activeProfile.resolution,
            bitrateMbps: activeProfile.bitrateMbps,
            fps: activeProfile.fps,
            codec: activeProfile.codec,
            renderBackend: activeProfile.renderBackend,
            audioEnabled: activeProfile.audioEnabled,
            audioBufferMs: activeProfile.audioBufferMs,
            stayAwake: activeProfile.stayAwake,
            showTouches: activeProfile.showTouches
        )
        profiles.append(newProfile)
        activeProfile = newProfile
        saveCurrentState()
        return newProfile
    }

    public func renameProfile(id: UUID, newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let index = profiles.firstIndex(where: { $0.id == id }) {
            profiles[index].name = trimmed
            if activeProfile.id == id {
                activeProfile.name = trimmed
            }
            saveCurrentState()
        }
    }

    public func deleteProfile(id: UUID) {
        guard profiles.count > 1 else { return }
        profiles.removeAll(where: { $0.id == id })
        if activeProfile.id == id, let first = profiles.first {
            activeProfile = first
        }
        saveCurrentState()
    }

    public func markActiveProfileConfirmed() {
        activeProfile.isUserConfirmed = true
        saveCurrentState()
    }

    /// Revokes confirmation on all saved devices (used when revoking Keychain ADB identity).
    public func revokeAllDeviceConfirmations() {
        for idx in profiles.indices {
            profiles[idx].isUserConfirmed = false
        }
        activeProfile.isUserConfirmed = false
        saveCurrentState()
    }

    public func recordSuccessfulConnection(host: String, port: UInt16, deviceName: String?) {
        var targetIndex: Int? = profiles.firstIndex(where: { $0.host == host && $0.port == port })
        if targetIndex == nil {
            targetIndex = profiles.firstIndex(where: { $0.id == activeProfile.id })
        }

        if let idx = targetIndex {
            profiles[idx].lastConnected = Date()
            profiles[idx].isUserConfirmed = true
            if let name = deviceName, !name.isEmpty,
               (profiles[idx].name == "iQOO / 我的安卓设备" || profiles[idx].name == "新建安卓设备" || profiles[idx].name == "Android Device") {
                profiles[idx].name = name
            }
            if activeProfile.id == profiles[idx].id {
                activeProfile = profiles[idx]
            }
            saveCurrentState()
        }
    }
}
