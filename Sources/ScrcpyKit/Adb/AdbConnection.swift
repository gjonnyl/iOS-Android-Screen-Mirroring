import Foundation
import Network
import Darwin

public enum AdbError: Error, LocalizedError, Equatable {
    case connectionFailed(String)
    case authenticationFailed
    case tlsClientCertificateRejected(String)
    case authRateLimited(remainingSeconds: Int)
    case tlsUpgradeRequired
    case tlsCertificateMismatch(String)
    case portRefusedOrExpired(host: String, port: UInt16)
    case localNetworkPermissionDenied
    case cancelled
    case streamClosed
    case handshakeFailed
    case timeout

    public var errorDescription: String? {
        switch self {
        case .connectionFailed(let msg):
            return "ADB 连接失败：\(msg)"
        case .authenticationFailed:
            return "ADB 认证未通过或被安卓端拒绝。若使用无线调试端口，请确认已成功配对本机密钥，并在安卓端允许无线调试。"
        case .tlsClientCertificateRejected(let detail):
            return "安卓端拒绝了本机客户端证书（\(detail)）。请确认已完成无线配对且未在安卓「无线调试 > 已配对设备」中移除本机；若曾撤销密钥，请重新配对。"
        case .authRateLimited(let seconds):
            return "连续认证失败次数过多，已触发安全冷却，请 \(seconds) 秒后重试或在无线配对页手动解除锁定。"
        case .tlsUpgradeRequired:
            return "目标端口要求 Android 11–17 ADB TLS 1.3 (STLS) 加密升级。当前构建未链接通过自检的 AdbBoringSSL 模块，请使用 ENABLE_BORINGSSL=1 编译完整版 IPA。"
        case .tlsCertificateMismatch(let detail):
            return "对端 TLS 证书校验未通过（\(detail)），已中止连接。"
        case .portRefusedOrExpired(let host, let port):
            return "无法连接到 \(host):\(port)（连接被拒绝）。安卓无线调试每次开关都会更换动态端口，请刷新局域网发现获取最新 _adb-tls-connect._tcp 端口。"
        case .localNetworkPermissionDenied:
            return "iOS 拒绝了本地网络访问，请在系统「设置 > 隐私与安全性 > 本地网络」中允许本应用。"
        case .cancelled:
            return "已取消本次连接。"
        case .streamClosed:
            return "ADB 数据通道已关闭。"
        case .handshakeFailed:
            return "ADB 协议握手失败，请确认填写的是无线调试“连接端口”而非“临时配对端口”。"
        case .timeout:
            return "ADB 连接或握手超时，请检查两端是否在同一可信局域网 Wi-Fi 且安卓无线调试已开启。"
        }
    }
}

/// Optional TLS 1.3 transport adapter for Android 11–17 STLS upgrade (implemented when AdbBoringSSL is linked).
public protocol AdbTlsSession: AnyObject, Sendable {
    var verifiedPeerCertSha256Hex: String? { get }
    func performClientHandshake(
        timeoutSeconds: TimeInterval,
        readRaw: @escaping @Sendable (Int) async throws -> Data,
        writeRaw: @escaping @Sendable (Data) async throws -> Void
    ) async throws
    func readPlaintext(exact length: Int) async throws -> Data
    func writePlaintext(_ data: Data) async throws
    func close()
}

/// Factory hook allowing verified BoringSSL bridge to plug into AdbConnection without breaking zero-dependency SwiftPM builds.
public protocol AdbTlsUpgraderProvider: Sendable {
    func performSelfTest() -> Bool
    func createTlsSession(
        certificateDER: Data,
        privateKeyPKCS1DER: Data,
        strictPinnedConnectCertSha256: Data?,
        isAuthorizedOrConfirmedDevice: Bool
    ) throws -> AdbTlsSession
}

/// Lightweight FIFO async mutex guaranteeing serialized outgoing writes without blocking threads.
private final class AdbAsyncSerialGate: @unchecked Sendable {
    private let lock = NSLock()
    private var isLocked = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ body: () async throws -> T) async rethrows -> T {
        await acquire()
        defer { release() }
        return try await body()
    }

    private func acquire() async {
        let immediate: Bool = lock.withLock {
            if !isLocked {
                isLocked = true
                return true
            }
            return false
        }
        if immediate { return }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let granted: Bool = lock.withLock {
                if !isLocked {
                    isLocked = true
                    return true
                }
                waiters.append(cont)
                return false
            }
            if granted { cont.resume() }
        }
    }

    private func release() {
        let next: CheckedContinuation<Void, Never>? = lock.withLock {
            if !waiters.isEmpty {
                return waiters.removeFirst()
            }
            isLocked = false
            return nil
        }
        next?.resume()
    }
}

/// Pure Swift ADB connection over TCP via Network.framework with TCP_NODELAY,
/// `.waiting` fast-fail, cooperative cancellation, auth rate limiting, serialized outgoing writes,
/// and AOSP-compliant mTLS 1.3 STLS upgrade.
public final class AdbConnection: @unchecked Sendable {
    public let host: String
    public let port: UInt16
    public let expectedDeviceGuid: String?
    public let isUserConfirmedDevice: Bool

    public static var tlsUpgraderProvider: AdbTlsUpgraderProvider?

    private var connection: NWConnection?
    private var tlsSession: AdbTlsSession?
    private let queue = DispatchQueue(label: "com.scrcpy.adb.connection", qos: .userInteractive)
    private let writeGate = AdbAsyncSerialGate()

    private struct PendingOpen {
        let continuation: CheckedContinuation<AdbStream, Error>
        let timer: DispatchSourceTimer?
    }

    private var nextLocalId: UInt32 = 1
    private var streams = [UInt32: AdbStream]()
    private var pendingOpens = [UInt32: PendingOpen]()
    private let lock = NSLock()
    private var isConnectedFlag = false

    public private(set) var deviceBanner: String = ""
    public private(set) var negotiatedMaxPayload: UInt32 = 256 * 1024
    public private(set) var isTlsEncrypted: Bool = false
    public private(set) var verifiedPeerCertSha256Hex: String?

    public var onHandshakeStep: (@Sendable (String) -> Void)?
    public var onDisconnected: (@Sendable (String?) -> Void)?

    private var isConnected: Bool {
        get { lock.withLock { isConnectedFlag } }
        set { lock.withLock { isConnectedFlag = newValue } }
    }

    public init(
        host: String,
        port: UInt16,
        expectedDeviceGuid: String? = nil,
        isUserConfirmedDevice: Bool = true
    ) {
        self.host = host
        self.port = port
        self.expectedDeviceGuid = expectedDeviceGuid
        self.isUserConfirmedDevice = isUserConfirmedDevice
    }

    /// Establish TCP connection with TCP_NODELAY, `.waiting` fast-fail, cancellation support,
    /// and perform ADB authentication / AOSP STLS TLS 1.3 handshake.
    public func connect(timeoutSeconds: TimeInterval = 8) async throws {
        let rateKey = "adb:\(host):\(port)"
        if let remaining = AdbAuthRateLimiter.shared.remainingLockoutSeconds(for: rateKey) {
            throw AdbError.authRateLimited(remainingSeconds: max(1, Int(ceil(remaining))))
        }

        try Task.checkCancellation()

        let endpointHost = NWEndpoint.Host(host)
        guard let endpointPort = NWEndpoint.Port(rawValue: port) else {
            throw AdbError.connectionFailed("无效端口号 \(port)")
        }

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.noDelay = true
        tcpOptions.connectionTimeout = max(3, Int(timeoutSeconds))
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 15
        tcpOptions.keepaliveInterval = 5
        tcpOptions.keepaliveCount = 3

        let params = NWParameters(tls: nil, tcp: tcpOptions)
        let nwConn = NWConnection(host: endpointHost, port: endpointPort, using: params)
        self.connection = nwConn

        final class ResumeGate: @unchecked Sendable {
            private let lock = NSLock()
            private var didResume = false
            func resumeOnce(continuation: CheckedContinuation<Void, Error>, result: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !didResume else { return }
                didResume = true
                switch result {
                case .success: continuation.resume()
                case .failure(let err): continuation.resume(throwing: err)
                }
            }
        }
        let gate = ResumeGate()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler {
                    gate.resumeOnce(continuation: continuation, result: .failure(AdbError.timeout))
                    nwConn.cancel()
                }
                timer.resume()

                nwConn.stateUpdateHandler = { [host, port] state in
                    switch state {
                    case .ready:
                        timer.cancel()
                        gate.resumeOnce(continuation: continuation, result: .success(()))
                    case .waiting(let nwErr):
                        if let mapped = Self.mapImmediateWaitingError(nwErr, host: host, port: port) {
                            timer.cancel()
                            nwConn.cancel()
                            gate.resumeOnce(continuation: continuation, result: .failure(mapped))
                        }
                    case .failed(let nwErr):
                        timer.cancel()
                        let mapped = Self.mapImmediateWaitingError(nwErr, host: host, port: port)
                            ?? AdbError.connectionFailed(nwErr.localizedDescription)
                        gate.resumeOnce(continuation: continuation, result: .failure(mapped))
                    case .cancelled:
                        timer.cancel()
                        gate.resumeOnce(continuation: continuation, result: .failure(AdbError.cancelled))
                    default:
                        break
                    }
                }
                nwConn.start(queue: self.queue)
            }
        } onCancel: {
            nwConn.cancel()
        }

        do {
            try await performHandshake()
            AdbAuthRateLimiter.shared.recordSuccess(for: rateKey)
            self.isConnected = true
            startReceiveLoop()
        } catch {
            switch error {
            case AdbError.authenticationFailed, AdbError.tlsClientCertificateRejected:
                AdbAuthRateLimiter.shared.recordFailure(for: rateKey)
            default:
                break
            }
            disconnect(reason: error.localizedDescription)
            throw error
        }
    }

    private static func mapImmediateWaitingError(_ error: NWError, host: String, port: UInt16) -> AdbError? {
        if case .posix(let code) = error {
            switch code {
            case .ECONNREFUSED:
                return .portRefusedOrExpired(host: host, port: port)
            case .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN, .EADDRNOTAVAIL:
                return .connectionFailed("局域网不可达（\(code)），请确认处于同一 Wi-Fi")
            case .EPERM, .EACCES:
                return .localNetworkPermissionDenied
            default:
                return nil
            }
        }
        return nil
    }

    private func performHandshake() async throws {
        try Task.checkCancellation()

        // Step 1: Send CNXN
        let identity = "host::features=cmd,shell_v2,stat_v2,ls_v2,fixed_push_mkdir\0"
        let cnxnMsg = AdbMessage(
            command: .cnxn,
            arg0: AdbMessage.protocolVersion,
            arg1: AdbMessage.maxPayloadSize,
            payload: Data(identity.utf8)
        )
        try await sendRawMessage(cnxnMsg)

        // Step 2: Read initial response (CNXN, AUTH, or STLS) with bounded timeout
        let resp = try await readSingleMessage(timeoutSeconds: 8.0)

        if resp.command == .cnxn {
            acceptConnectionBanner(resp)
            return
        }

        // Android 11–17 Wireless Debugging TLS 1.3 Upgrade (STLS)
        if resp.command == .stls {
            onHandshakeStep?("检测到无线调试加密端口，正在执行 TLS 1.3 (STLS) 双向证书认证...")
            guard let provider = Self.tlsUpgraderProvider,
                  provider.performSelfTest(),
                  let certDER = AdbCrypto.shared.getSelfSignedCertificateDER(),
                  let keyDER = AdbCrypto.shared.getPrivateKeyPKCS1DER() else {
                throw AdbError.tlsUpgradeRequired
            }

            // Look up trusted peer record in Keychain.
            // CRITICAL AOSP RULE: Do NOT pin `_adb-tls-connect._tcp` against the separate pairing server's
            // ephemeral certificate! Only pass `strictPinnedConnectCertSha256` if explicitly configured.
            let trustedPeer = AdbTrustedPeersStore.shared.trustedPeer(
                forDeviceGuid: expectedDeviceGuid,
                host: host
            )
            let strictConnectPin = trustedPeer?.strictPinnedConnectCertSha256Bytes
            let authorizedOrConfirmed = (trustedPeer != nil) || isUserConfirmedDevice

            // Echo STLS back to adbd before initiating TLS 1.3 handshake on the same socket
            let stlsReply = AdbMessage(command: .stls, arg0: AdbMessage.stlsVersion, arg1: 0)
            try await sendRawMessage(stlsReply)

            let session = try provider.createTlsSession(
                certificateDER: certDER,
                privateKeyPKCS1DER: keyDER,
                strictPinnedConnectCertSha256: strictConnectPin,
                isAuthorizedOrConfirmedDevice: authorizedOrConfirmed
            )
            try await withTimeout(seconds: 8.0) {
                try await session.performClientHandshake(
                    timeoutSeconds: 8.0,
                    readRaw: { [weak self] maxLen in
                        guard let self else { throw AdbError.streamClosed }
                        return try await self.readRawAtMost(maxLen)
                    },
                    writeRaw: { [weak self] data in
                        guard let self else { throw AdbError.streamClosed }
                        try await self.writeRawBytes(data)
                    }
                )
            }
            self.tlsSession = session
            self.isTlsEncrypted = true
            self.verifiedPeerCertSha256Hex = session.verifiedPeerCertSha256Hex

            // Wait for adbd's encrypted CNXN (in TLS 1.3, adbd verifies our client X.509 cert via
            // adbd_tls_verify_cert against /data/misc/adb/adb_keys and sends CNXN on success or
            // fatal alert certificate_unknown on rejection).
            onHandshakeStep?("TLS 1.3 已建立，正在等待安卓端核验客户端证书并返回 CNXN...")
            let tlsResp = try await readSingleMessage(timeoutSeconds: 8.0)
            guard tlsResp.command == .cnxn else {
                throw AdbError.authenticationFailed
            }
            acceptConnectionBanner(tlsResp)

            // Record observed adbd connect-port cert fingerprint for audit/UI display
            if let verifiedHex = session.verifiedPeerCertSha256Hex, verifiedHex.count == 64 {
                AdbTrustedPeersStore.shared.recordConnectObservation(
                    deviceGuid: expectedDeviceGuid ?? "",
                    host: host,
                    connectCertSha256Hex: verifiedHex
                )
            }
            return
        }

        guard resp.command == .auth, resp.arg0 == 1 else { // AUTH_TYPE_TOKEN
            throw AdbError.handshakeFailed
        }

        let token = resp.payload

        // Step 3: Sign token with Keychain RSA-2048 private key
        if let signature = AdbCrypto.shared.sign(token: token) {
            let authMsg = AdbMessage(command: .auth, arg0: 2, arg1: 0, payload: signature)
            try await sendRawMessage(authMsg)

            let authResp = try await readSingleMessage(timeoutSeconds: 8.0)
            if authResp.command == .cnxn {
                acceptConnectionBanner(authResp)
                return
            }
        }

        // Step 4: First-time RSA public key authorization prompt on Android screen (legacy TCP 5555)
        onHandshakeStep?("等待安卓端授权：请在 iQOO / 安卓屏幕上点击「允许调试」...")
        let pubKeyPayload = AdbCrypto.shared.getAdbPublicKeyPayload()
        let pubKeyMsg = AdbMessage(command: .auth, arg0: 3, arg1: 0, payload: pubKeyPayload)
        try await sendRawMessage(pubKeyMsg)

        let finalResp = try await readSingleMessage(timeoutSeconds: 45.0)
        guard finalResp.command == .cnxn else {
            throw AdbError.authenticationFailed
        }
        acceptConnectionBanner(finalResp)
    }

    private func acceptConnectionBanner(_ msg: AdbMessage) {
        self.deviceBanner = String(data: msg.payload, encoding: .utf8) ?? ""
        if msg.arg1 >= 4096 {
            self.negotiatedMaxPayload = min(msg.arg1, AdbMessage.maxPayloadSize)
        }
    }

    public func openStream(destination: String, timeoutSeconds: TimeInterval = 6.0) async throws -> AdbStream {
        guard isConnected else { throw AdbError.connectionFailed("尚未建立 ADB 连接") }

        let localId: UInt32 = lock.withLock {
            let id = nextLocalId
            nextLocalId &+= 1
            if nextLocalId == 0 { nextLocalId = 1 }
            return id
        }

        let chunkCap = Int(min(negotiatedMaxPayload, 64 * 1024))
        let stream = AdbStream(localId: localId, connection: self, maxChunkSize: chunkCap)
        lock.withLock { streams[localId] = stream }

        var destData = Data(destination.utf8)
        destData.append(0)

        return try await withCheckedThrowingContinuation { continuation in
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + timeoutSeconds)
            timer.setEventHandler { [weak self] in
                guard let self else { return }
                var pending: PendingOpen?
                self.lock.withLock {
                    pending = self.pendingOpens.removeValue(forKey: localId)
                    _ = self.streams.removeValue(forKey: localId)
                }
                pending?.continuation.resume(throwing: AdbError.connectionFailed("打开通道超时：\(destination)"))
            }
            timer.resume()

            lock.withLock {
                pendingOpens[localId] = PendingOpen(continuation: continuation, timer: timer)
            }

            let openMsg = AdbMessage(command: .open, arg0: localId, arg1: 0, payload: destData)
            Task {
                do {
                    try await self.sendRawMessage(openMsg)
                } catch {
                    timer.cancel()
                    let removed = self.lock.withLock { () -> PendingOpen? in
                        _ = self.streams.removeValue(forKey: localId)
                        return self.pendingOpens.removeValue(forKey: localId)
                    }
                    removed?.continuation.resume(throwing: error)
                }
            }
        }
    }

    func sendWrite(localId: UInt32, remoteId: UInt32, data: Data) async throws {
        let msg = AdbMessage(command: .wrte, arg0: localId, arg1: remoteId, payload: data)
        try await sendRawMessage(msg)
    }

    func sendClose(localId: UInt32, remoteId: UInt32) async {
        let msg = AdbMessage(command: .clse, arg0: localId, arg1: remoteId)
        try? await sendRawMessage(msg)
        lock.withLock { _ = streams.removeValue(forKey: localId) }
    }

    private func sendRawMessage(_ msg: AdbMessage) async throws {
        let data = msg.serialize()
        try await writeGate.withLock {
            if let tls = self.tlsSession {
                try await tls.writePlaintext(data)
            } else {
                try await self.writeRawBytes(data)
            }
        }
    }

    private func writeRawBytes(_ data: Data) async throws {
        guard let conn = connection else { throw AdbError.streamClosed }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            conn.send(content: data, completion: .contentProcessed { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            })
        }
    }

    private func readRawAtMost(_ maxLength: Int, timeoutSeconds: TimeInterval? = nil) async throws -> Data {
        guard let conn = connection else { throw AdbError.streamClosed }

        final class ReadGate: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func fire(_ cont: CheckedContinuation<Data, Error>, _ res: Result<Data, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !done else { return }
                done = true
                switch res {
                case .success(let d): cont.resume(returning: d)
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
        let gate = ReadGate()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Data, Error>) in
                var timer: DispatchSourceTimer?
                if let timeoutSeconds, timeoutSeconds > 0 {
                    let t = DispatchSource.makeTimerSource(queue: self.queue)
                    t.schedule(deadline: .now() + timeoutSeconds)
                    t.setEventHandler {
                        conn.cancel()
                        gate.fire(continuation, .failure(AdbError.timeout))
                    }
                    t.resume()
                    timer = t
                }

                conn.receive(minimumIncompleteLength: 1, maximumLength: max(1, maxLength)) { data, _, isComplete, error in
                    timer?.cancel()
                    if let error {
                        gate.fire(continuation, .failure(error))
                    } else if let data, !data.isEmpty {
                        gate.fire(continuation, .success(data))
                    } else if isComplete {
                        gate.fire(continuation, .failure(AdbError.streamClosed))
                    } else {
                        gate.fire(continuation, .failure(AdbError.streamClosed))
                    }
                }
            }
        } onCancel: {
            conn.cancel()
        }
    }

    private func readExact(length: Int, timeoutSeconds: TimeInterval? = nil) async throws -> Data {
        if length == 0 { return Data() }
        if let tls = tlsSession {
            if let timeoutSeconds, timeoutSeconds > 0 {
                return try await withTimeout(seconds: timeoutSeconds) {
                    try await tls.readPlaintext(exact: length)
                }
            }
            return try await tls.readPlaintext(exact: length)
        }

        var accumulated = Data()
        accumulated.reserveCapacity(length)
        let deadline = timeoutSeconds.map { Date().addingTimeInterval($0) }
        while accumulated.count < length {
            let remainingTimeout: TimeInterval?
            if let deadline {
                let left = deadline.timeIntervalSinceNow
                if left <= 0 { throw AdbError.timeout }
                remainingTimeout = left
            } else {
                remainingTimeout = nil
            }
            let remaining = length - accumulated.count
            let chunk = try await readRawAtMost(remaining, timeoutSeconds: remainingTimeout)
            accumulated.append(chunk)
        }
        return accumulated
    }

    private func withTimeout(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> Void
    ) async throws {
        try await withThrowingTaskGroup(of: Bool.self) { group in
            group.addTask {
                try await operation()
                return true
            }
            group.addTask { [weak self] in
                try await Task.sleep(nanoseconds: UInt64(max(0.1, seconds) * 1_000_000_000))
                self?.connection?.cancel()
                throw AdbError.timeout
            }
            guard (try await group.next()) != nil else {
                throw AdbError.timeout
            }
            group.cancelAll()
        }
    }

    private func withTimeout<T: Sendable>(
        seconds: TimeInterval,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try await operation()
            }
            group.addTask { [weak self] in
                try await Task.sleep(nanoseconds: UInt64(max(0.1, seconds) * 1_000_000_000))
                self?.connection?.cancel()
                throw AdbError.timeout
            }
            guard let first = try await group.next() else {
                throw AdbError.timeout
            }
            group.cancelAll()
            return first
        }
    }

    private func readSingleMessage(timeoutSeconds: TimeInterval? = nil) async throws -> AdbMessage {
        let headerData = try await readExact(length: AdbMessage.headerSize, timeoutSeconds: timeoutSeconds)
        guard let msg = AdbMessage(headerData: headerData) else {
            throw AdbError.handshakeFailed
        }
        if msg.dataLength > 0 {
            guard msg.dataLength <= 4 * 1024 * 1024 else {
                throw AdbError.handshakeFailed
            }
            let payload = try await readExact(length: Int(msg.dataLength), timeoutSeconds: timeoutSeconds)
            return AdbMessage(headerData: headerData, payload: payload) ?? msg
        }
        return msg
    }

    private func startReceiveLoop() {
        Task.detached(priority: .userInitiated) { [weak self] in
            while let self, self.isConnected {
                do {
                    let msg = try await self.readSingleMessage()
                    await self.handleIncomingMessage(msg)
                } catch {
                    self.disconnect(reason: error.localizedDescription)
                    break
                }
            }
        }
    }

    private func handleIncomingMessage(_ msg: AdbMessage) async {
        switch msg.command {
        case .okay:
            let localId = msg.arg1
            let remoteId = msg.arg0
            var pending: PendingOpen?
            var stream: AdbStream?
            lock.withLock {
                pending = pendingOpens.removeValue(forKey: localId)
                stream = streams[localId]
            }
            pending?.timer?.cancel()
            if let continuation = pending?.continuation, let stream {
                stream.handleOkay(remoteId: remoteId)
                continuation.resume(returning: stream)
            } else if let stream {
                stream.handleOkay(remoteId: remoteId)
            }

        case .wrte:
            let localId = msg.arg1
            let remoteId = msg.arg0
            let stream = lock.withLock { streams[localId] }
            if let stream {
                stream.receiveData(msg.payload)
                let ack = AdbMessage(command: .okay, arg0: localId, arg1: remoteId)
                try? await sendRawMessage(ack)
            }

        case .clse:
            let localId = msg.arg1
            let remoteId = msg.arg0
            var pending: PendingOpen?
            var stream: AdbStream?
            lock.withLock {
                pending = pendingOpens.removeValue(forKey: localId)
                stream = streams.removeValue(forKey: localId)
            }
            pending?.timer?.cancel()
            if let continuation = pending?.continuation {
                continuation.resume(throwing: AdbError.connectionFailed("通道被安卓端拒绝或关闭"))
            }
            if stream != nil, remoteId != 0 {
                let closeAck = AdbMessage(command: .clse, arg0: localId, arg1: remoteId)
                try? await sendRawMessage(closeAck)
            }
            stream?.handleClose()

        default:
            break
        }
    }

    public func disconnect(reason: String? = nil) {
        let wasConnected = lock.withLock { () -> Bool in
            let prev = isConnectedFlag
            isConnectedFlag = false
            return prev
        }

        tlsSession?.close()
        tlsSession = nil
        connection?.cancel()
        connection = nil

        let (opens, activeStreams) = lock.withLock { () -> ([PendingOpen], [AdbStream]) in
            let o = Array(pendingOpens.values)
            pendingOpens.removeAll()
            let s = Array(streams.values)
            streams.removeAll()
            return (o, s)
        }

        for pending in opens {
            pending.timer?.cancel()
            pending.continuation.resume(throwing: AdbError.streamClosed)
        }
        for stream in activeStreams {
            stream.handleClose()
        }

        if wasConnected {
            onDisconnected?(reason)
        }
    }
}
