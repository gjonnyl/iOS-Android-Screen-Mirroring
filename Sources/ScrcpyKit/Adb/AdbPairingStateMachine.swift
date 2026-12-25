import Foundation
import Combine

/// Explicit finite state machine for Wireless ADB Pairing (both 6-digit code & native Android QR code).
/// Prevents stale-port races (e.g., UI shows 42943 while zombie request hangs on 38677),
/// supports immediate cancellation, and separates Pairing Passed from Connect & Video First Frame.
public enum AdbPairingState: Equatable, Sendable {
    case idle
    case awaitingQrScan(session: AdbQrPairingSession, remainingSeconds: Int)
    case inProgress(requestId: UUID, host: String, port: UInt16, mode: AdbPairingMode, phase: AdbPairingPhase)
    case paired(AdbPairSuccessInfo)
    case cancelled(String)
    case failed(AdbPairingFailure)

    public var isBusy: Bool {
        if case .inProgress = self { return true }
        return false
    }
}

/// Testable pairing controller managing frozen request snapshots, cancellation, QR TTL countdown,
/// exact Bonjour service-name matching, and post-pairing `_adb-tls-connect._tcp` port resolution.
@MainActor
public final class AdbPairingController: ObservableObject {
    public typealias PairExecutor = @Sendable (
        AdbPairingRequestSnapshot,
        @escaping @Sendable (AdbPairingPhase) -> Void
    ) async -> AdbPairResult

    @Published public private(set) var state: AdbPairingState = .idle
    @Published public private(set) var activeSnapshot: AdbPairingRequestSnapshot?
    @Published public private(set) var qrSession: AdbQrPairingSession?
    @Published public private(set) var qrRemainingSeconds: Int = 0
    @Published public private(set) var lastPairedInfo: AdbPairSuccessInfo?

    private final class TaskBox: @unchecked Sendable {
        var activeTask: Task<Void, Never>?
        var qrTimerTask: Task<Void, Never>?
        deinit {
            activeTask?.cancel()
            qrTimerTask?.cancel()
        }
    }

    private let taskBox = TaskBox()
    private var activeRequestId: UUID?
    private let executor: PairExecutor

    public init(executor: PairExecutor? = nil) {
        self.executor = executor ?? { snapshot, onPhase in
            await AdbPairService.pair(snapshot: snapshot, onPhase: onPhase)
        }
    }

    // MARK: - 6-Digit Code Pairing (Frozen Snapshot + Cancel Prior Stale Task)

    /// Cancels any previous in-flight pairing request, freezes the exact `(host, port, code)` snapshot,
    /// and validates against discovered services to avoid accidentally using a `_adb-tls-connect._tcp` port.
    public func startSixDigitPairing(
        host: String,
        portText: String,
        code: String,
        selectedServiceName: String? = nil,
        discoveredDevices: [DiscoveredAdbDevice] = []
    ) {
        // Cancel any prior zombie task IMMEDIATELY (fixes 38677 stuck while user submits 42943!)
        cancelActiveTaskOnly()
        stopQrSession(clearState: false)

        let cleanHost = normalizeHost(host)
        guard !cleanHost.isEmpty else {
            state = .failed(.invalidInput("请输入安卓设备的局域网 IP 地址。"))
            return
        }
        guard let port = UInt16(portText.trimmingCharacters(in: .whitespacesAndNewlines)), port > 0 else {
            state = .failed(.invalidInput("请输入有效的临时无线配对端口（例如 42943）。"))
            return
        }

        // Guard: detect if user accidentally entered a known `_adb-tls-connect._tcp` port!
        let isKnownConnectPort = discoveredDevices.contains {
            $0.kind == .tlsConnect && $0.host == cleanHost && $0.port == port
        }
        let isKnownPairingPort = discoveredDevices.contains {
            $0.kind == .tlsPairing && $0.host == cleanHost && $0.port == port
        }
        if isKnownConnectPort && !isKnownPairingPort {
            state = .failed(.wrongServiceKind)
            return
        }

        let snapshot = AdbPairingRequestSnapshot(
            mode: .sixDigitCode,
            serviceName: selectedServiceName,
            serviceKind: .tlsPairing,
            host: cleanHost,
            port: port,
            secret: code
        )
        launchFrozenPairing(snapshot: snapshot)
    }

    // MARK: - Native Android QR Code Pairing (`WIFI:T:ADB;S:...;P:...;;`)

    /// Generates a brand-new short-lived one-time QR pairing session and starts its countdown timer.
    public func startQrPairingSession(ttlSeconds: TimeInterval = AdbQrPairingSession.defaultTTLSeconds) {
        cancelActiveTaskOnly()
        taskBox.qrTimerTask?.cancel()

        let session = AdbQrPairingSession.generate(ttlSeconds: ttlSeconds)
        self.qrSession = session
        self.qrRemainingSeconds = session.remainingSeconds()
        self.state = .awaitingQrScan(session: session, remainingSeconds: qrRemainingSeconds)

        taskBox.qrTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { break }
                guard let current = self.qrSession else { break }
                let rem = current.remainingSeconds()
                self.qrRemainingSeconds = rem
                if rem <= 0 {
                    // Automatically wipe expired secret and notify user
                    self.qrSession = nil
                    if case .awaitingQrScan = self.state {
                        self.state = .failed(.staleEndpoint("一次性二维码已过期（120 秒），原密钥已自动销毁。请点击“刷新二维码”重新生成。"))
                    }
                    break
                } else if case .awaitingQrScan = self.state {
                    self.state = .awaitingQrScan(session: current, remainingSeconds: rem)
                }
            }
        }
    }

    /// Evaluates newly discovered Bonjour devices against the active one-time QR session.
    /// Triggers pairing ONLY when an exact `serviceName` match arrives on `_adb-tls-pairing._tcp`.
    public func handleDiscoveredDevicesForQr(_ devices: [DiscoveredAdbDevice], now: Date = Date()) {
        guard case .awaitingQrScan(let session, _) = state else { return }
        guard !session.isExpired(at: now) else {
            stopQrSession(clearState: false)
            state = .failed(.staleEndpoint("二维码已过期，原密钥已清除，请刷新二维码后重试。"))
            return
        }
        guard let matched = devices.first(where: { session.matchesDiscoveredService($0, now: now) }) else {
            return
        }

        // Freeze immutable snapshot using the matched service's exact resolved host & port
        let snapshot = AdbPairingRequestSnapshot(
            mode: .qrCode,
            serviceName: matched.serviceName,
            serviceKind: .tlsPairing,
            host: matched.host,
            port: matched.port,
            secret: session.pairingSecret
        )
        // Consume one-time QR session so it cannot be replayed
        stopQrSession(clearState: false)
        launchFrozenPairing(snapshot: snapshot)
    }

    /// Explicitly cancels any active pairing task or QR session and releases network resources.
    public func cancel(reason: String = "用户已取消本次配对") {
        cancelActiveTaskOnly()
        stopQrSession(clearState: false)
        state = .cancelled(reason)
    }

    /// Called when the user selects a different device or clicks "填入配对" for a newly discovered port.
    /// Ensures no old request (like 38677) remains running behind the newly filled endpoint (like 42943).
    public func prepareForEndpointSwitch() {
        if state.isBusy {
            cancel(reason: "已切换至新的配对端口，原配对请求已取消")
        }
    }

    /// Post-pairing resolver: strictly finds the real dynamic `_adb-tls-connect._tcp` endpoint
    /// matching the newly paired Android device (NEVER returns a `_adb-tls-pairing._tcp` port!).
    public static func resolveConnectEndpoint(
        afterPairing info: AdbPairSuccessInfo,
        discoveredDevices: [DiscoveredAdbDevice]
    ) -> DiscoveredAdbDevice? {
        let connectCandidates = discoveredDevices.filter { $0.kind == .tlsConnect && $0.port > 0 }

        // 1. Exact GUID match in Bonjour service instance name (e.g. "adb-<guid>-<suffix>")
        if !info.deviceGuid.isEmpty,
           let guidMatch = connectCandidates.first(where: { $0.serviceName.contains(info.deviceGuid) }) {
            return guidMatch
        }

        // 2. Fallback: exact same LAN IP on `_adb-tls-connect._tcp`
        return connectCandidates.first(where: { $0.host == info.host })
    }

    // MARK: - Internal Execution

    private func launchFrozenPairing(snapshot: AdbPairingRequestSnapshot) {
        let reqId = snapshot.requestId
        self.activeRequestId = reqId
        self.activeSnapshot = snapshot
        self.state = .inProgress(
            requestId: reqId,
            host: snapshot.host,
            port: snapshot.port,
            mode: snapshot.mode,
            phase: .connectingTcp
        )

        let runExecutor = self.executor
        taskBox.activeTask = Task { [weak self] in
            let result = await runExecutor(snapshot) { phase in
                Task { @MainActor [weak self] in
                    guard let self, self.activeRequestId == reqId else { return }
                    self.state = .inProgress(
                        requestId: reqId,
                        host: snapshot.host,
                        port: snapshot.port,
                        mode: snapshot.mode,
                        phase: phase
                    )
                }
            }

            await MainActor.run { [weak self] in
                guard let self, self.activeRequestId == reqId else {
                    // Discard stale completion from a cancelled/replaced request!
                    return
                }
                self.activeRequestId = nil
                self.activeSnapshot = nil
                self.taskBox.activeTask = nil

                switch result {
                case .success(let info):
                    self.lastPairedInfo = info
                    self.state = .paired(info)
                case .failure(let failure):
                    if failure == .cancelled {
                        self.state = .cancelled("配对已取消")
                    } else {
                        self.state = .failed(failure)
                    }
                }
            }
        }
    }

    private func cancelActiveTaskOnly() {
        activeRequestId = nil
        activeSnapshot = nil
        taskBox.activeTask?.cancel()
        taskBox.activeTask = nil
    }

    private func stopQrSession(clearState: Bool) {
        taskBox.qrTimerTask?.cancel()
        taskBox.qrTimerTask = nil
        qrSession = nil
        qrRemainingSeconds = 0
        if clearState {
            state = .idle
        }
    }

    private func normalizeHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if host.contains(":") && !host.contains("]") && host.filter({ $0 == ":" }).count == 1 {
            host = String(host.split(separator: ":")[0])
        }
        return host
    }
}
