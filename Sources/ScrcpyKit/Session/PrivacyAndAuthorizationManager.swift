import Foundation
import Combine

/// Protected screen status detected from Android window flags (`FLAG_SECURE` / DRM).
/// Strictly respects Android OS security boundaries — NEVER attempts to bypass third-party screen protection.
public enum ProtectedScreenStatus: Equatable, Sendable {
    case normal(focusedApp: String)
    case protectedWindowDetected(focusedApp: String, reason: String)
    case unknown

    public var isProtected: Bool {
        if case .protectedWindowDetected = self { return true }
        return false
    }
}

/// Manages Requirement ⑦:
/// 1) 10-second security compliance statement & explicit local device authorization consent
/// 2) User's own opt-in test app allowlist (normal non-protected windows only)
/// 3) Detection of Android `FLAG_SECURE` / DRM protected surfaces with automatic preview/recording pause and clear exit path.
@MainActor
public final class PrivacyAndAuthorizationManager: ObservableObject {
    public static let shared = PrivacyAndAuthorizationManager()

    private static let consentAcceptedKey = "scrcpy_security_statement_v22_accepted"
    private static let consentTimestampKey = "scrcpy_security_statement_v22_ts"
    private static let ownTestAppsKey = "scrcpy_own_test_app_packages_v22"
    private static let privacyGuardEnabledKey = "scrcpy_privacy_guard_enabled_v22"

    @Published public private(set) var hasAcceptedSecurityStatement: Bool
    @Published public var isPrivacyGuardEnabled: Bool {
        didSet { UserDefaults.standard.set(isPrivacyGuardEnabled, forKey: Self.privacyGuardEnabledKey) }
    }
    @Published public var ownTestAppPackages: [String] {
        didSet { UserDefaults.standard.set(ownTestAppPackages, forKey: Self.ownTestAppsKey) }
    }
    @Published public private(set) var protectedStatus: ProtectedScreenStatus = .unknown
    @Published public private(set) var isPreviewAndRecordingPausedForPrivacy: Bool = false

    private var monitorTask: Task<Void, Never>?

    public init() {
        self.hasAcceptedSecurityStatement = UserDefaults.standard.bool(forKey: Self.consentAcceptedKey)
        if UserDefaults.standard.object(forKey: Self.privacyGuardEnabledKey) == nil {
            self.isPrivacyGuardEnabled = true
        } else {
            self.isPrivacyGuardEnabled = UserDefaults.standard.bool(forKey: Self.privacyGuardEnabledKey)
        }
        self.ownTestAppPackages = UserDefaults.standard.stringArray(forKey: Self.ownTestAppsKey) ?? []
    }

    public func markSecurityStatementAccepted() {
        hasAcceptedSecurityStatement = true
        UserDefaults.standard.set(true, forKey: Self.consentAcceptedKey)
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Self.consentTimestampKey)
    }

    public func revokeSecurityConsent() {
        hasAcceptedSecurityStatement = false
        UserDefaults.standard.set(false, forKey: Self.consentAcceptedKey)
    }

    public func addOwnTestAppPackage(_ rawPackage: String) {
        let pkg = rawPackage.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !pkg.isEmpty, !ownTestAppPackages.contains(pkg) else { return }
        ownTestAppPackages.append(pkg)
    }

    public func removeOwnTestAppPackage(_ pkg: String) {
        ownTestAppPackages.removeAll { $0 == pkg }
    }

    /// Parses read-only `dumpsys window windows` / `dumpsys window displays` snippets for `FLAG_SECURE` / DRM markers.
    public nonisolated static func parseProtectedStatus(from dumpsysOutput: String) -> ProtectedScreenStatus {
        let lines = dumpsysOutput.components(separatedBy: .newlines)
        var focusedApp = ""
        var hasSecureFlag = false

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.contains("mCurrentFocus") || trimmed.contains("mFocusedApp") {
                focusedApp = extractPackageName(from: trimmed) ?? focusedApp
            }
            let upper = trimmed.uppercased()
            if upper.contains("FLAG_SECURE") || upper.contains("ISSECURE=TRUE") || upper.contains("SECURE=TRUE") || upper.contains("HASSECURELAYERS=TRUE") {
                hasSecureFlag = true
            }
        }

        if hasSecureFlag {
            let label = focusedApp.isEmpty ? "当前受保护应用" : focusedApp
            return .protectedWindowDetected(
                focusedApp: label,
                reason: "检测到安卓系统 FLAG_SECURE / DRM 受保护画面，本应用严格遵守系统安全策略，不尝试绕过保护。"
            )
        }
        if !focusedApp.isEmpty {
            return .normal(focusedApp: focusedApp)
        }
        return .unknown
    }

    private nonisolated static func extractPackageName(from line: String) -> String? {
        // Matches typical dumpsys tokens like `com.example.app/com.example.MainActivity`
        guard let regex = try? NSRegularExpression(pattern: #"([a-zA-Z0-9_]+(?:\.[a-zA-Z0-9_]+)+)/"#),
              let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
              let range = Range(match.range(at: 1), in: line) else {
            return nil
        }
        return String(line[range])
    }

    /// Starts non-blocking read-only monitoring of focused Android window protection flags during a session.
    public func startMonitoring(connection: AdbConnection) {
        stopMonitoring()
        guard isPrivacyGuardEnabled else {
            protectedStatus = .unknown
            isPreviewAndRecordingPausedForPrivacy = false
            return
        }

        monitorTask = Task { [weak self, weak connection] in
            while !Task.isCancelled {
                guard let self, let connection else { break }
                if self.isPrivacyGuardEnabled {
                    let out = (try? await connection.executeShell(
                        "dumpsys window windows | grep -E 'mCurrentFocus|mFocusedApp|FLAG_SECURE|isSecure=true' | head -n 12",
                        timeoutSeconds: 2.5
                    )) ?? ""
                    let parsed = Self.parseProtectedStatus(from: out)
                    self.protectedStatus = parsed
                    self.isPreviewAndRecordingPausedForPrivacy = parsed.isProtected
                } else {
                    self.protectedStatus = .unknown
                    self.isPreviewAndRecordingPausedForPrivacy = false
                }
                try? await Task.sleep(nanoseconds: 1_800_000_000)
            }
        }
    }

    public func stopMonitoring() {
        monitorTask?.cancel()
        monitorTask = nil
        protectedStatus = .unknown
        isPreviewAndRecordingPausedForPrivacy = false
    }
}
