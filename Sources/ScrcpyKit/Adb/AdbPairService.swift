import Foundation
import Darwin

public enum AdbPairingMode: String, Sendable, Equatable, CaseIterable, Identifiable {
    case sixDigitCode = "六位码配对"
    case qrCode = "二维码配对"

    public var id: String { rawValue }
}

public enum AdbPairingPhase: String, Sendable, Equatable {
    case connectingTcp = "正在建立配对 TCP 连接"
    case tlsHandshake = "正在执行 TLS 1.3 加密握手与证书校验"
    case spake2Exchange = "正在执行 SPAKE2 密钥协商"
    case peerInfoExchange = "正在交换并验证设备身份凭据"
}

/// Verified outcome of a completed Android 11–17 wireless ADB pairing exchange.
/// Strictly represents Stage 1 (Pairing Passed), NOT yet ADB connect or video first frame.
public struct AdbPairSuccessInfo: Sendable, Equatable {
    public let deviceGuid: String
    public let peerCertSha256Hex: String
    public let host: String
    public let pairingPort: UInt16
    public let mode: AdbPairingMode
    public let pairedAt: Date
    public let summary: String

    public init(
        deviceGuid: String,
        peerCertSha256Hex: String,
        host: String,
        pairingPort: UInt16,
        mode: AdbPairingMode,
        pairedAt: Date = Date(),
        summary: String
    ) {
        self.deviceGuid = deviceGuid
        self.peerCertSha256Hex = peerCertSha256Hex.lowercased()
        self.host = host
        self.pairingPort = pairingPort
        self.mode = mode
        self.pairedAt = pairedAt
        self.summary = summary
    }

    public var redactedDeviceLabel: String {
        guard !deviceGuid.isEmpty else { return host }
        if deviceGuid.count <= 10 { return deviceGuid }
        return "\(deviceGuid.prefix(6))...\(deviceGuid.suffix(4))"
    }
}

/// Structured, sanitized pairing failure categories with clear Chinese diagnostics (never contains secrets).
public enum AdbPairingFailure: Error, LocalizedError, Equatable, Sendable {
    case invalidInput(String)
    case wrongServiceKind
    case staleEndpoint(String)
    case cancelled
    case portExpiredOrRefused(host: String, port: UInt16)
    case networkUnreachable(String)
    case localNetworkPermissionDenied
    case timeout(phase: AdbPairingPhase, seconds: Int)
    case tlsVerificationFailed(String)
    case invalidCodeOrSecret(String)
    case rateLimited(remainingSeconds: Int)
    case cryptoBackendUnavailable(String)
    case other(String)

    public var errorDescription: String? {
        switch self {
        case .invalidInput(let msg):
            return msg
        case .wrongServiceKind:
            return "端口类型错误：检测到选中的是无线调试连接服务（_adb-tls-connect._tcp），不能用于无线配对。请选择 _adb-tls-pairing._tcp 配对端口。"
        case .staleEndpoint(let msg):
            return "配对端点已刷新或失效：\(msg)"
        case .cancelled:
            return "已取消本次无线配对。"
        case .portExpiredOrRefused(let host, let port):
            return "无法连接到配对端口 \(host):\(port)（连接被拒绝）。安卓临时配对弹窗关闭或超时后端口会立即失效，请重新打开“使用配对码配对设备”或刷新二维码后再试。"
        case .networkUnreachable(let detail):
            return "局域网不可达（\(detail)），请确认 iPhone 与安卓设备处于同一 5GHz/6GHz Wi-Fi 且路由器未开启 AP 隔离。"
        case .localNetworkPermissionDenied:
            return "未获得 iOS「本地网络」权限，请在 iPhone「设置 > 隐私与安全性 > 本地网络」中允许本应用访问。"
        case .timeout(let phase, let seconds):
            return "\(phase.rawValue)超时（\(seconds) 秒）。请确认安卓配对弹窗仍处于打开状态，且两端在同一局域网。"
        case .tlsVerificationFailed(let detail):
            return "TLS 1.3 握手或对端证书校验失败（\(detail)）。"
        case .invalidCodeOrSecret(let detail):
            return "SPAKE2 配对校验未通过（\(detail)）。请核对 6 位配对码是否输入错误或二维码是否已过期。"
        case .rateLimited(let sec):
            return "连续配对失败次数过多，已触发安全冷却，请 \(sec) 秒后重试或在下方手动解除锁定。"
        case .cryptoBackendUnavailable(let msg):
            return msg
        case .other(let msg):
            return msg
        }
    }
}

public enum AdbPairResult: Sendable, Equatable {
    case success(AdbPairSuccessInfo)
    case failure(AdbPairingFailure)
}

/// Immutable snapshot frozen at the exact moment the user initiates pairing.
/// Guarantees that subsequent mDNS refreshes or UI edits NEVER mutate an in-flight request.
public struct AdbPairingRequestSnapshot: Sendable, Equatable, CustomStringConvertible {
    public let requestId: UUID
    public let mode: AdbPairingMode
    public let serviceName: String?
    public let serviceKind: AdbServiceKind
    public let host: String
    public let port: UInt16
    public let secret: String
    public let frozenAt: Date

    public var description: String {
        "AdbPairingRequestSnapshot(id=\(requestId.uuidString.prefix(8)), mode=\(mode.rawValue), endpoint=\(host):\(port), kind=\(serviceKind.rawValue), secret=<redacted>)"
    }

    public init(
        requestId: UUID = UUID(),
        mode: AdbPairingMode,
        serviceName: String? = nil,
        serviceKind: AdbServiceKind = .tlsPairing,
        host: String,
        port: UInt16,
        secret: String,
        frozenAt: Date = Date()
    ) {
        self.requestId = requestId
        self.mode = mode
        self.serviceName = serviceName
        self.serviceKind = serviceKind
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        self.secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
        self.frozenAt = frozenAt
    }
}

/// Native BoringSSL SPAKE2 + TLS 1.3 pairing engine hook (registered only after passing `adb_boringssl_self_test()`).
public protocol AdbNativePairingProvider: Sendable {
    func performSelfTest() -> Bool
    func pair(
        snapshot: AdbPairingRequestSnapshot,
        certificateDER: Data,
        privateKeyPKCS1DER: Data,
        adbPublicKeyPayload: Data,
        onPhase: @escaping @Sendable (AdbPairingPhase) -> Void
    ) async -> AdbPairResult
}

public final class AdbPairService: Sendable {
    public static var nativeProvider: AdbNativePairingProvider?

    /// True ONLY when BoringSSL is linked AND passed its in-process SPAKE2 cryptographic self-test!
    public static var supportsStandaloneOnDevicePairing: Bool {
        guard let provider = nativeProvider else { return false }
        return provider.performSelfTest()
    }

    public init() {}

    /// Executes pairing against a frozen `AdbPairingRequestSnapshot`, enforcing service-kind isolation,
    /// rate limiting, cooperative cancellation, and automatic Keychain peer certificate pinning on success.
    public static func pair(
        snapshot: AdbPairingRequestSnapshot,
        rateLimiter: AdbAuthRateLimiter = .shared,
        trustedStore: AdbTrustedPeersStore = .shared,
        onPhase: @escaping @Sendable (AdbPairingPhase) -> Void = { _ in }
    ) async -> AdbPairResult {
        guard snapshot.serviceKind == .tlsPairing else {
            return .failure(.wrongServiceKind)
        }
        guard !snapshot.host.isEmpty else {
            return .failure(.invalidInput("请输入安卓设备的局域网 IP 地址。"))
        }
        guard snapshot.port > 0 else {
            return .failure(.invalidInput("请输入有效的无线配对端口号（临时端口，不同于连接端口）。"))
        }

        switch snapshot.mode {
        case .sixDigitCode:
            guard snapshot.secret.count == 6, snapshot.secret.allSatisfy(\.isNumber) else {
                return .failure(.invalidInput("无线配对码必须为 6 位数字。"))
            }
        case .qrCode:
            guard !snapshot.secret.isEmpty else {
                return .failure(.invalidInput("二维码配对密钥为空或已过期，请刷新二维码。"))
            }
        }

        let rateKey = "pair:\(snapshot.host)"
        if let lockout = rateLimiter.remainingLockoutSeconds(for: rateKey) {
            return .failure(.rateLimited(remainingSeconds: max(1, Int(ceil(lockout)))))
        }

        if Task.isCancelled {
            return .failure(.cancelled)
        }

        // Path 1: Verified on-device BoringSSL TLS 1.3 + RFC 5705 "adb-label\0" + SPAKE2
        if let provider = nativeProvider, provider.performSelfTest() {
            guard let certDER = AdbCrypto.shared.getSelfSignedCertificateDER(),
                  let keyDER = AdbCrypto.shared.getPrivateKeyPKCS1DER() else {
                return .failure(.other("无法从 Keychain 读取或生成本机 ADB 身份证书。"))
            }
            let pubKey = AdbCrypto.shared.getAdbPublicKeyPayload()
            let result = await provider.pair(
                snapshot: snapshot,
                certificateDER: certDER,
                privateKeyPKCS1DER: keyDER,
                adbPublicKeyPayload: pubKey,
                onPhase: onPhase
            )
            switch result {
            case .success(let info):
                rateLimiter.recordSuccess(for: rateKey)
                if info.peerCertSha256Hex.count == 64 {
                    trustedStore.recordPairedPeer(
                        deviceGuid: info.deviceGuid,
                        host: info.host,
                        pairingCertSha256Hex: info.peerCertSha256Hex
                    )
                }
            case .failure(let err):
                if err != .cancelled {
                    rateLimiter.recordFailure(for: rateKey)
                }
            }
            return result
        }

        // Path 2: macOS / Simulator host `adb pair` fallback (never runs on physical iOS)
        #if os(macOS) || targetEnvironment(simulator)
        let adbPaths = ["/opt/homebrew/bin/adb", "/usr/local/bin/adb", "/usr/bin/adb"]
        if let adb = adbPaths.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) {
            onPhase(.connectingTcp)
            let cliResult = await runHostAdbPair(adb: adb, snapshot: snapshot)
            switch cliResult {
            case .success:
                rateLimiter.recordSuccess(for: rateKey)
            case .failure(let err):
                if err != .cancelled { rateLimiter.recordFailure(for: rateKey) }
            }
            return cliResult
        }
        #endif

        return .failure(.cryptoBackendUnavailable(
            "当前构建未链接通过自检的 AdbBoringSSL 加密引擎，无法在 iPhone 真机脱离电脑执行 TLS 1.3 + SPAKE2 配对。请使用 ENABLE_BORINGSSL=1 重新构建。"
        ))
    }

    /// Backwards-compatible convenience wrapper for 6-digit code pairing.
    public static func pair(host: String, port: UInt16, code: String) async -> AdbPairResult {
        let snapshot = AdbPairingRequestSnapshot(
            mode: .sixDigitCode,
            serviceKind: .tlsPairing,
            host: host,
            port: port,
            secret: code
        )
        return await pair(snapshot: snapshot)
    }

    #if os(macOS) || targetEnvironment(simulator)
    private static func runHostAdbPair(adb: String, snapshot: AdbPairingRequestSnapshot) async -> AdbPairResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let target = "\(snapshot.host):\(snapshot.port)"
                let result = runSpawn(executable: adb, arguments: ["pair", target, snapshot.secret])
                let output = result.output.trimmingCharacters(in: .whitespacesAndNewlines)
                if result.status == 0 || output.lowercased().contains("successfully paired") {
                    let info = AdbPairSuccessInfo(
                        deviceGuid: "",
                        peerCertSha256Hex: "",
                        host: snapshot.host,
                        pairingPort: snapshot.port,
                        mode: snapshot.mode,
                        summary: "已通过本机 ADB 完成配对"
                    )
                    continuation.resume(returning: .success(info))
                } else {
                    continuation.resume(returning: .failure(.invalidCodeOrSecret(output.isEmpty ? "退出码 \(result.status)" : output)))
                }
            }
        }
    }

    private static func runSpawn(executable: String, arguments: [String]) -> (status: Int32, output: String) {
        var pipeOut: [Int32] = [0, 0]
        guard pipe(&pipeOut) == 0 else { return (-1, "创建管道失败") }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        posix_spawn_file_actions_adddup2(&fileActions, pipeOut[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, pipeOut[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, pipeOut[0])

        let allArgs = [executable] + arguments
        let cArgs = allArgs.map { strdup($0) } + [nil]
        defer { for ptr in cArgs { if let p = ptr { free(p) } } }

        var homeDir = NSHomeDirectory()
        let parts = homeDir.components(separatedBy: "/")
        if parts.count >= 3, parts[1] == "Users" {
            let hostUserHome = "/Users/\(parts[2])"
            if FileManager.default.fileExists(atPath: hostUserHome) {
                homeDir = hostUserHome
            }
        }

        let envStrings = ["HOME=\(homeDir)", "PATH=/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"]
        let cEnv = envStrings.map { strdup($0) } + [nil]
        defer { for ptr in cEnv { if let p = ptr { free(p) } } }

        var pid: pid_t = 0
        let spawnStatus = posix_spawn(&pid, executable, &fileActions, nil, cArgs, cEnv)
        posix_spawn_file_actions_destroy(&fileActions)
        close(pipeOut[1])

        if spawnStatus != 0 {
            close(pipeOut[0])
            return (spawnStatus, "启动 ADB 进程失败（错误码：\(spawnStatus)）")
        }

        let fileHandle = FileHandle(fileDescriptor: pipeOut[0], closeOnDealloc: true)
        let outputData = fileHandle.readDataToEndOfFile()
        let output = String(data: outputData, encoding: .utf8) ?? ""

        var waitStatus: Int32 = 0
        waitpid(pid, &waitStatus, 0)
        let exitCode = (waitStatus >> 8) & 0xff
        return (exitCode, output)
    }
    #endif
}
