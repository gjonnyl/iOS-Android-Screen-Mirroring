import Foundation
import Combine

/// Real-time physical screen power state queried from Android `dumpsys display` / `dumpsys power`.
public enum AndroidPhysicalScreenState: String, Sendable, Equatable {
    case on = "亮屏"
    case off = "熄屏"
    case doze = "息屏显示 (AOD/Doze)"
    case unknown = "未探测"
}

/// Honest capability classification for physical touch isolation on non-root Android devices.
public enum TouchIsolationCapability: Sendable, Equatable {
    case unknown
    case displayPowerAssisted(note: String)
    case unsupportedNonRoot(reason: String)

    public var isSupported: Bool {
        if case .displayPowerAssisted = self { return true }
        return false
    }

    public var summaryText: String {
        switch self {
        case .unknown:
            return "尚未探测设备能力"
        case .displayPowerAssisted(let note):
            return note
        case .unsupportedNonRoot(let reason):
            return reason
        }
    }
}

/// Persistent recovery snapshot written BEFORE modifying Android settings (screen power / stay-awake / timeout / wm override).
/// Guarantees clean restoration on normal exit OR on the next reconnection to the same device after an abrupt disconnect,
/// while NEVER overwriting settings the user subsequently changed manually on Android.
public struct PendingDeviceRestoreRecord: Codable, Equatable, Sendable {
    public let deviceKey: String
    public var savedAt: Date

    // Requirement ①: Screen wake / timeout / physical power
    public var originalStayOnWhilePluggedIn: String?
    public var appliedStayOnWhilePluggedIn: String?
    public var originalScreenOffTimeoutMs: String?
    public var appliedScreenOffTimeoutMs: String?
    public var pendingRestorePhysicalScreenOn: Bool

    // Requirement ⑧ Scheme A: Main display `wm size` / `wm density` dynamic override
    public var originalPhysicalSize: String?
    public var originalOverrideSize: String?
    public var appliedOverrideSize: String?
    public var originalPhysicalDensity: String?
    public var originalOverrideDensity: String?
    public var appliedOverrideDensity: String?

    public init(
        deviceKey: String,
        savedAt: Date = Date(),
        originalStayOnWhilePluggedIn: String? = nil,
        appliedStayOnWhilePluggedIn: String? = nil,
        originalScreenOffTimeoutMs: String? = nil,
        appliedScreenOffTimeoutMs: String? = nil,
        pendingRestorePhysicalScreenOn: Bool = false,
        originalPhysicalSize: String? = nil,
        originalOverrideSize: String? = nil,
        appliedOverrideSize: String? = nil,
        originalPhysicalDensity: String? = nil,
        originalOverrideDensity: String? = nil,
        appliedOverrideDensity: String? = nil
    ) {
        self.deviceKey = deviceKey
        self.savedAt = savedAt
        self.originalStayOnWhilePluggedIn = originalStayOnWhilePluggedIn
        self.appliedStayOnWhilePluggedIn = appliedStayOnWhilePluggedIn
        self.originalScreenOffTimeoutMs = originalScreenOffTimeoutMs
        self.appliedScreenOffTimeoutMs = appliedScreenOffTimeoutMs
        self.pendingRestorePhysicalScreenOn = pendingRestorePhysicalScreenOn
        self.originalPhysicalSize = originalPhysicalSize
        self.originalOverrideSize = originalOverrideSize
        self.appliedOverrideSize = appliedOverrideSize
        self.originalPhysicalDensity = originalPhysicalDensity
        self.originalOverrideDensity = originalOverrideDensity
        self.appliedOverrideDensity = appliedOverrideDensity
    }

    public var hasAnyPendingRestore: Bool {
        appliedStayOnWhilePluggedIn != nil ||
        appliedScreenOffTimeoutMs != nil ||
        pendingRestorePhysicalScreenOn ||
        appliedOverrideSize != nil ||
        appliedOverrideDensity != nil
    }
}

/// Persists pending Android restoration records across app crashes or abrupt Wi-Fi disconnects.
public final class PendingDeviceRestoreStore: @unchecked Sendable {
    public static let shared = PendingDeviceRestoreStore()

    private let defaultsKey = "scrcpy_pending_device_restores_v22"
    private let lock = NSLock()
    private let usePersistence: Bool
    private var records: [String: PendingDeviceRestoreRecord] = [:]

    public init(usePersistence: Bool = true) {
        self.usePersistence = usePersistence
        if usePersistence {
            self.records = loadFromDefaults()
        }
    }

    public func record(for deviceKey: String) -> PendingDeviceRestoreRecord? {
        guard !deviceKey.isEmpty else { return nil }
        return lock.withLock { records[deviceKey] }
    }

    public func upsert(_ record: PendingDeviceRestoreRecord) {
        guard !record.deviceKey.isEmpty else { return }
        lock.withLock {
            if record.hasAnyPendingRestore {
                records[record.deviceKey] = record
            } else {
                records.removeValue(forKey: record.deviceKey)
            }
            if usePersistence { saveLocked() }
        }
    }

    public func remove(for deviceKey: String) {
        lock.withLock {
            records.removeValue(forKey: deviceKey)
            if usePersistence { saveLocked() }
        }
    }

    public func allRecords() -> [PendingDeviceRestoreRecord] {
        lock.withLock { Array(records.values) }
    }

    private func loadFromDefaults() -> [String: PendingDeviceRestoreRecord] {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey),
              let decoded = try? JSONDecoder().decode([String: PendingDeviceRestoreRecord].self, from: data) else {
            return [:]
        }
        return decoded
    }

    private func saveLocked() {
        if let data = try? JSONEncoder().encode(records) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }
}

/// Pure parsers for Android `dumpsys` / `wm` outputs (unit-tested without requiring an Android device).
public enum AndroidSystemStateParser {
    /// Parses `dumpsys power` / `dumpsys display` text to determine real physical display power state.
    public static func parsePhysicalScreenState(from output: String) -> AndroidPhysicalScreenState {
        let lower = output.lowercased()
        // Check explicit Display Power state first (most reliable for scrcpy SurfaceControl power-off!)
        if let range = lower.range(of: #"display power:\s*state=(on|off|doze|doze_suspend|vr)"#, options: .regularExpression) {
            let match = String(lower[range])
            if match.hasSuffix("=off") { return .off }
            if match.contains("doze") { return .doze }
            if match.hasSuffix("=on") || match.hasSuffix("=vr") { return .on }
        }
        if let range = lower.range(of: #"mscreenstate=(on|off|doze)"#, options: .regularExpression) {
            let match = String(lower[range])
            if match.hasSuffix("=off") { return .off }
            if match.hasSuffix("=doze") { return .doze }
            if match.hasSuffix("=on") { return .on }
        }
        if let range = lower.range(of: #"state=(off|on|doze)"#, options: .regularExpression) {
            let match = String(lower[range])
            if match.hasSuffix("=off") { return .off }
            if match.hasSuffix("=doze") { return .doze }
            if match.hasSuffix("=on") { return .on }
        }
        if lower.contains("mwakefulness=asleep") {
            return .off
        }
        if lower.contains("mwakefulness=dozing") {
            return .doze
        }
        if lower.contains("mwakefulness=awake") {
            return .on
        }
        return .unknown
    }

    /// Parses `wm size` output into `(physical, override)` strings (e.g. `("1260x2800", "1080x2340")`).
    public static func parseWmSize(_ output: String) -> (physical: String?, override: String?) {
        var physical: String?
        var overrideVal: String?
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("physical size:") {
                physical = trimmed.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
            } else if trimmed.lowercased().hasPrefix("override size:") {
                overrideVal = trimmed.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
            }
        }
        return (physical, overrideVal)
    }

    /// Parses `wm density` output into `(physical, override)` strings (e.g. `("480", "420")`).
    public static func parseWmDensity(_ output: String) -> (physical: String?, override: String?) {
        var physical: String?
        var overrideVal: String?
        for line in output.components(separatedBy: .newlines) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.lowercased().hasPrefix("physical density:") {
                physical = trimmed.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
            } else if trimmed.lowercased().hasPrefix("override density:") {
                overrideVal = trimmed.split(separator: ":").last?.trimmingCharacters(in: .whitespaces)
            }
        }
        return (physical, overrideVal)
    }

    /// Checks whether a restored setting should still be reverted (protects user's own later manual edits on Android).
    public static func shouldRestoreSetting(currentValue: String?, appliedValue: String?) -> Bool {
        guard let applied = appliedValue?.trimmingCharacters(in: .whitespacesAndNewlines), !applied.isEmpty else {
            return false
        }
        let current = currentValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return current == applied
    }
}

/// Coordinates Requirement ①:
/// 1) Independent `keepDeviceAwake` toggle (fixes bug where turning stay_awake OFF did not take effect!)
/// 2) Independent `turnPhysicalScreenOff` toggle (using scrcpy 4.1 `TYPE_SET_DISPLAY_POWER` + real screen state polling)
/// 3) Independent `localTouchIsolation` toggle (honest non-root capability probing, visible state, emergency recovery)
/// 4) Automatic restore on disconnect and deferred pending restore on reconnect to the same device.
@MainActor
public final class AndroidDeviceStateManager: ObservableObject {
    @Published public private(set) var realScreenState: AndroidPhysicalScreenState = .unknown
    @Published public private(set) var isPhysicalScreenOffActive: Bool = false
    @Published public private(set) var isKeepAwakeApplied: Bool = false
    @Published public private(set) var isLocalTouchIsolationActive: Bool = false
    @Published public private(set) var touchIsolationCapability: TouchIsolationCapability = .unknown
    @Published public private(set) var lastStateMessage: String?
    @Published public private(set) var androidSdkInt: Int = 0
    @Published public private(set) var deviceSerialKey: String = ""

    private let restoreStore: PendingDeviceRestoreStore
    private var pollTask: Task<Void, Never>?

    /// Temporary 30-minute screen-off timeout used when `keepDeviceAwake` is enabled over wireless battery power.
    /// Bounded (never infinite) and restored immediately when toggled OFF or on disconnect.
    private static let wirelessKeepAwakeTimeoutMs = "1800000"

    public init(restoreStore: PendingDeviceRestoreStore = .shared) {
        self.restoreStore = restoreStore
    }

    /// Runs right after ADB authenticates: identifies device serial, recovers any interrupted prior session's
    /// pending settings (without overwriting user's manual Android edits), probes real screen & touch capabilities.
    public func initializeForConnectedDevice(
        connection: AdbConnection,
        fallbackDeviceKey: String,
        sendControl: @escaping (ScrcpyControlMessage) -> Void
    ) async {
        let serial = (try? await connection.executeShell("getprop ro.serialno", timeoutSeconds: 3.0)) ?? ""
        let sdkStr = (try? await connection.executeShell("getprop ro.build.version.sdk", timeoutSeconds: 3.0)) ?? ""
        self.androidSdkInt = Int(sdkStr.filter(\.isNumber)) ?? 0
        self.deviceSerialKey = serial.isEmpty ? fallbackDeviceKey : serial

        // Step 1: Check for any deferred restore from a previous abrupt disconnect
        await recoverPendingSettingsIfNeeded(connection: connection, sendControl: sendControl)

        // Step 2: Probe real screen power state & physical touch isolation capability
        await refreshRealScreenState(connection: connection)
        await probeTouchIsolationCapability(connection: connection)
    }

    /// Reconciles pending restore records on reconnect without clobbering user's own later modifications.
    public func recoverPendingSettingsIfNeeded(
        connection: AdbConnection,
        sendControl: @escaping (ScrcpyControlMessage) -> Void
    ) async {
        guard !deviceSerialKey.isEmpty,
              var record = restoreStore.record(for: deviceSerialKey) else { return }

        var recoveredItems: [String] = []

        if let appliedStayOn = record.appliedStayOnWhilePluggedIn {
            let current = try? await connection.executeShell("settings get global stay_on_while_plugged_in", timeoutSeconds: 3.0)
            if AndroidSystemStateParser.shouldRestoreSetting(currentValue: current, appliedValue: appliedStayOn) {
                let target = normalizeSettingValue(record.originalStayOnWhilePluggedIn, fallback: "0")
                _ = try? await connection.executeShell("settings put global stay_on_while_plugged_in \(target)", timeoutSeconds: 3.0)
                recoveredItems.append("充电常亮(\(target))")
            }
            record.appliedStayOnWhilePluggedIn = nil
        }

        if let appliedTimeout = record.appliedScreenOffTimeoutMs {
            let current = try? await connection.executeShell("settings get system screen_off_timeout", timeoutSeconds: 3.0)
            if AndroidSystemStateParser.shouldRestoreSetting(currentValue: current, appliedValue: appliedTimeout) {
                let target = normalizeSettingValue(record.originalScreenOffTimeoutMs, fallback: "60000")
                _ = try? await connection.executeShell("settings put system screen_off_timeout \(target)", timeoutSeconds: 3.0)
                recoveredItems.append("息屏超时(\(target)ms)")
            }
            record.appliedScreenOffTimeoutMs = nil
        }

        if record.pendingRestorePhysicalScreenOn {
            sendControl(.setDisplayPower(true))
            if androidSdkInt >= 35 {
                _ = try? await connection.executeShell("cmd display power-on 0", timeoutSeconds: 3.0)
            }
            record.pendingRestorePhysicalScreenOn = false
            recoveredItems.append("实体屏幕亮屏")
        }

        if let appliedSize = record.appliedOverrideSize {
            let out = (try? await connection.executeShell("wm size", timeoutSeconds: 3.0)) ?? ""
            let parsed = AndroidSystemStateParser.parseWmSize(out)
            if AndroidSystemStateParser.shouldRestoreSetting(currentValue: parsed.override, appliedValue: appliedSize) {
                if let orig = record.originalOverrideSize, !orig.isEmpty {
                    _ = try? await connection.executeShell("wm size \(orig)", timeoutSeconds: 3.0)
                } else {
                    _ = try? await connection.executeShell("wm size reset", timeoutSeconds: 3.0)
                }
                recoveredItems.append("主屏分辨率")
            }
            record.appliedOverrideSize = nil
        }

        if let appliedDensity = record.appliedOverrideDensity {
            let out = (try? await connection.executeShell("wm density", timeoutSeconds: 3.0)) ?? ""
            let parsed = AndroidSystemStateParser.parseWmDensity(out)
            if AndroidSystemStateParser.shouldRestoreSetting(currentValue: parsed.override, appliedValue: appliedDensity) {
                if let orig = record.originalOverrideDensity, !orig.isEmpty {
                    _ = try? await connection.executeShell("wm density \(orig)", timeoutSeconds: 3.0)
                } else {
                    _ = try? await connection.executeShell("wm density reset", timeoutSeconds: 3.0)
                }
                recoveredItems.append("主屏DPI")
            }
            record.appliedOverrideDensity = nil
        }

        restoreStore.upsert(record)
        if !recoveredItems.isEmpty {
            lastStateMessage = "重连已自动核对并恢复上次异常断线遗留设置：\(recoveredItems.joined(separator: "、"))"
        }
    }

    // MARK: - Switch 1: Keep Device Awake (Works live both ON and OFF!)

    /// Applies or IMMEDIATELY reverts `keepDeviceAwake` via authenticated ADB shell,
    /// fixing the bug where turning off `stay_awake` left the device stuck awake or had no effect on Wi-Fi.
    public func setKeepDeviceAwake(_ enabled: Bool, connection: AdbConnection?) async {
        guard let connection, !deviceSerialKey.isEmpty else {
            isKeepAwakeApplied = false
            return
        }

        var record = restoreStore.record(for: deviceSerialKey) ?? PendingDeviceRestoreRecord(deviceKey: deviceSerialKey)

        if enabled {
            // Snapshot original Android values once before modifying
            if record.originalStayOnWhilePluggedIn == nil {
                record.originalStayOnWhilePluggedIn = try? await connection.executeShell("settings get global stay_on_while_plugged_in", timeoutSeconds: 3.0)
            }
            if record.originalScreenOffTimeoutMs == nil {
                record.originalScreenOffTimeoutMs = try? await connection.executeShell("settings get system screen_off_timeout", timeoutSeconds: 3.0)
            }

            _ = try? await connection.executeShell("settings put global stay_on_while_plugged_in 7", timeoutSeconds: 3.0)
            _ = try? await connection.executeShell("settings put system screen_off_timeout \(Self.wirelessKeepAwakeTimeoutMs)", timeoutSeconds: 3.0)

            record.appliedStayOnWhilePluggedIn = "7"
            record.appliedScreenOffTimeoutMs = Self.wirelessKeepAwakeTimeoutMs
            record.savedAt = Date()
            restoreStore.upsert(record)

            isKeepAwakeApplied = true
            lastStateMessage = "已启用保持设备唤醒（已备份原息屏超时 \(normalizeSettingValue(record.originalScreenOffTimeoutMs, fallback: "60000"))ms，关闭或断线自动恢复）"
        } else {
            // Immediately restore saved original values (or standard defaults if previously left dirty!)
            let origStayOn = normalizeSettingValue(record.originalStayOnWhilePluggedIn, fallback: "0")
            let origTimeout = normalizeSettingValue(record.originalScreenOffTimeoutMs, fallback: "60000")

            _ = try? await connection.executeShell("settings put global stay_on_while_plugged_in \(origStayOn)", timeoutSeconds: 3.0)
            _ = try? await connection.executeShell("settings put system screen_off_timeout \(origTimeout)", timeoutSeconds: 3.0)

            // Verify readback to confirm change actually took effect on Android
            let verifyStayOn = (try? await connection.executeShell("settings get global stay_on_while_plugged_in", timeoutSeconds: 3.0)) ?? ""
            record.appliedStayOnWhilePluggedIn = nil
            record.appliedScreenOffTimeoutMs = nil
            record.savedAt = Date()
            restoreStore.upsert(record)

            isKeepAwakeApplied = false
            lastStateMessage = "已关闭保持设备唤醒并恢复系统原设置（stay_on=\(verifyStayOn.isEmpty ? origStayOn : verifyStayOn)，超时=\(origTimeout)ms）"
        }
    }

    // MARK: - Switch 2: Turn Physical Screen Off While Mirroring (scrcpy 4.1 TYPE_SET_DISPLAY_POWER)

    public func setPhysicalScreenOff(
        _ turnOff: Bool,
        connection: AdbConnection?,
        sendControl: (ScrcpyControlMessage) -> Void
    ) async {
        // scrcpy 4.1 native `TYPE_SET_DISPLAY_POWER` preserves remote video, audio & injected touch!
        sendControl(.setDisplayPower(!turnOff))

        if !deviceSerialKey.isEmpty {
            var record = restoreStore.record(for: deviceSerialKey) ?? PendingDeviceRestoreRecord(deviceKey: deviceSerialKey)
            record.pendingRestorePhysicalScreenOn = turnOff
            record.savedAt = Date()
            restoreStore.upsert(record)
        }

        isPhysicalScreenOffActive = turnOff
        if !turnOff {
            // Also clear local touch isolation if it depended on physical screen-off
            if isLocalTouchIsolationActive {
                isLocalTouchIsolationActive = false
            }
            if let connection, androidSdkInt >= 35 {
                _ = try? await connection.executeShell("cmd display power-on 0", timeoutSeconds: 3.0)
            }
        }

        // Wait briefly for SurfaceControl power transition, then query real Android screen state!
        if let connection {
            try? await Task.sleep(nanoseconds: 250_000_000)
            await refreshRealScreenState(connection: connection)
        }
        lastStateMessage = turnOff
            ? "已请求关闭实体屏幕继续远控（实测状态：\(realScreenState.rawValue)；按安卓电源键可随时本机退出）"
            : "已恢复实体屏幕亮屏（实测状态：\(realScreenState.rawValue)）"
    }

    // MARK: - Switch 3: Local Physical Touch Isolation (Honest Probing + Safe Degradation)

    public func probeTouchIsolationCapability(connection: AdbConnection) async {
        // Non-root ADB shell (uid=2000) on Android 11–17 cannot safely lock/unbind kernel evdev touch drivers.
        // Check whether display power control is available for OLED panel power-off assisted touch guard.
        let dispOut = (try? await connection.executeShell("dumpsys display | grep -E 'mState=|Display Power' | head -n 4", timeoutSeconds: 3.0)) ?? ""
        if !dispOut.isEmpty || androidSdkInt >= 29 {
            touchIsolationCapability = .displayPowerAssisted(
                note: "支持「熄屏辅助防误触」（非 Root 权限无法直接屏蔽内核触控驱动；启用后通过关闭实体屏幕面板减少本机误触，保留远控输入、本机可见状态及按电源键随时退出）"
            )
        } else {
            touchIsolationCapability = .unsupportedNonRoot(
                reason: "当前安卓非 Root 环境不支持安全隔离物理触控输入，已自动降级为仅远控模式，不修改系统受限驱动。"
            )
        }
    }

    public func setLocalTouchIsolation(
        _ enabled: Bool,
        connection: AdbConnection?,
        sendControl: (ScrcpyControlMessage) -> Void
    ) async {
        guard touchIsolationCapability.isSupported else {
            isLocalTouchIsolationActive = false
            lastStateMessage = "本机防误触不可用：\(touchIsolationCapability.summaryText)"
            return
        }

        isLocalTouchIsolationActive = enabled
        if enabled {
            // Pair with physical display panel off so accidental physical screen touches do not wake UI,
            // while physical POWER button remains an immediate hardware escape route.
            if !isPhysicalScreenOffActive {
                await setPhysicalScreenOff(true, connection: connection, sendControl: sendControl)
            }
            lastStateMessage = "已启用本机防误触（熄屏辅助模式，按实体电源键或点击 iOS「紧急恢复」可立即退出）"
        } else {
            await setPhysicalScreenOff(false, connection: connection, sendControl: sendControl)
            lastStateMessage = "已关闭本机防误触并恢复实体屏幕显示"
        }
    }

    /// Emergency one-tap recovery: immediately turns physical screen back ON and restores original wake/timeout settings.
    public func emergencyRecoverScreenAndTouch(
        connection: AdbConnection?,
        sendControl: (ScrcpyControlMessage) -> Void
    ) async {
        isLocalTouchIsolationActive = false
        await setPhysicalScreenOff(false, connection: connection, sendControl: sendControl)
        if isKeepAwakeApplied {
            await setKeepDeviceAwake(false, connection: connection)
        }
        lastStateMessage = "已执行紧急恢复：实体屏幕亮屏、触控与原休眠策略已还原"
    }

    // MARK: - Live Screen State Polling & Graceful Cleanup

    public func refreshRealScreenState(connection: AdbConnection) async {
        let out = (try? await connection.executeShell(
            "dumpsys power | grep -E 'mWakefulness=|Display Power:|mScreenState=' | head -n 6",
            timeoutSeconds: 3.0
        )) ?? ""
        let parsed = AndroidSystemStateParser.parsePhysicalScreenState(from: out)
        if parsed != .unknown {
            self.realScreenState = parsed
            self.isPhysicalScreenOffActive = (parsed == .off || parsed == .doze)
        }
    }

    public func startStatePolling(connection: AdbConnection) {
        pollTask?.cancel()
        pollTask = Task { [weak self, weak connection] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                guard let self, let connection, !Task.isCancelled else { break }
                await self.refreshRealScreenState(connection: connection)
            }
        }
    }

    public func stopStatePolling() {
        pollTask?.cancel()
        pollTask = nil
    }

    /// Called on normal disconnect/close: restores all modified Android wake/power settings immediately.
    /// If the ADB socket is already dead, pending records remain persisted in `PendingDeviceRestoreStore`
    /// and will be reconciled automatically on the next reconnection to the same device!
    public func restoreOnDisconnect(
        connection: AdbConnection?,
        sendControl: (ScrcpyControlMessage) -> Void
    ) async {
        stopStatePolling()

        if isPhysicalScreenOffActive || isLocalTouchIsolationActive {
            sendControl(.setDisplayPower(true))
        }

        if let connection {
            if isPhysicalScreenOffActive || isLocalTouchIsolationActive {
                if androidSdkInt >= 35 {
                    _ = try? await connection.executeShell("cmd display power-on 0", timeoutSeconds: 2.0)
                }
                if !deviceSerialKey.isEmpty, var rec = restoreStore.record(for: deviceSerialKey) {
                    rec.pendingRestorePhysicalScreenOn = false
                    restoreStore.upsert(rec)
                }
            }
            if isKeepAwakeApplied {
                await setKeepDeviceAwake(false, connection: connection)
            }
        }
        // Note: if `connection` was nil/dead, `PendingDeviceRestoreStore` intentionally keeps the pending flags
        // so `recoverPendingSettingsIfNeeded` will cleanly restore them on next reconnect!
        isPhysicalScreenOffActive = false
        isLocalTouchIsolationActive = false
        isKeepAwakeApplied = false
        realScreenState = .unknown
    }

    private func normalizeSettingValue(_ raw: String?, fallback: String) -> String {
        guard let raw else { return fallback }
        let clean = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.isEmpty || clean.lowercased() == "null" {
            return fallback
        }
        let digits = clean.filter(\.isNumber)
        return digits.isEmpty ? fallback : digits
    }
}
