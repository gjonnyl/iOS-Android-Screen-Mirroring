#if canImport(AdbBoringSSL)
import Foundation
import Network
import Darwin
import AdbBoringSSL
import ScrcpyKit

/// Registers verified standalone on-device Android 11–17 TLS 1.3 STLS & SPAKE2 Wireless Pairing
/// ONLY after `adb_boringssl_self_test()` confirms BoringSSL symbols and SPAKE2 math execute cleanly.
public enum AdbBoringSSLBootstrap {
    @discardableResult
    public static func registerIfAvailable() -> Bool {
        guard adb_boringssl_self_test() == 1 else {
            return false
        }
        AdbConnection.tlsUpgraderProvider = BoringSSLTlsUpgraderProvider()
        AdbPairService.nativeProvider = BoringSSLNativePairingProvider()
        return true
    }
}

/// FIFO async serializer preventing concurrent TLS 1.3 record / wbio / NWConnection write races.
private final class TlsAsyncSerialGate: @unchecked Sendable {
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

private final class BoringSSLTlsSessionImpl: AdbTlsSession, @unchecked Sendable {
    private var rawCtx: OpaquePointer?
    private let lock = NSLock()
    private let readGate = TlsAsyncSerialGate()
    private let writeGate = TlsAsyncSerialGate()
    private var readRawFn: (@Sendable (Int) async throws -> Data)?
    private var writeRawFn: (@Sendable (Data) async throws -> Void)?
    private var plaintextBuffer = Data()
    private var cachedPeerSha256Hex: String?

    var verifiedPeerCertSha256Hex: String? {
        lock.withLock { cachedPeerSha256Hex }
    }

    init(
        certificateDER: Data,
        privateKeyPKCS1DER: Data,
        verifyMode: AdbTlsVerifyMode,
        expectedPeerCertSha256: Data?
    ) throws {
        let created: OpaquePointer? = certificateDER.withUnsafeBytes { certBuf in
            privateKeyPKCS1DER.withUnsafeBytes { keyBuf in
                guard let cPtr = certBuf.bindMemory(to: UInt8.self).baseAddress,
                      let kPtr = keyBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
                if let expected = expectedPeerCertSha256, expected.count == 32 {
                    return expected.withUnsafeBytes { expBuf in
                        let ePtr = expBuf.bindMemory(to: UInt8.self).baseAddress
                        return adb_tls_create(cPtr, certBuf.count, kPtr, keyBuf.count, verifyMode, ePtr, 32)
                    }
                } else {
                    return adb_tls_create(cPtr, certBuf.count, kPtr, keyBuf.count, verifyMode, nil, 0)
                }
            }
        }
        guard let created else {
            throw AdbError.handshakeFailed
        }
        self.rawCtx = created
    }

    deinit {
        close()
    }

    func lastErrorString() -> String {
        var buf = [CChar](repeating: 0, count: 256)
        lock.withLock {
            if let ctx = rawCtx {
                adb_tls_get_last_error(ctx, &buf, buf.count)
            }
        }
        return String(cString: buf)
    }

    private static func mapTlsError(_ errText: String, defaultError: AdbError) -> AdbError {
        let lower = errText.lowercased()
        if lower.contains("mismatch") {
            return .tlsCertificateMismatch(errText)
        }
        if lower.contains("certificate_unknown")
            || lower.contains("bad_certificate")
            || lower.contains("certificate_required")
            || lower.contains("unknown_ca")
            || lower.contains("certificate_revoked")
            || lower.contains("certificate_expired") {
            return .tlsClientCertificateRejected(errText)
        }
        if errText.isEmpty {
            return defaultError
        }
        return .connectionFailed(errText)
    }

    /// Must be called while holding `self.lock`. Drains all pending TLS ciphertext from wbio into one contiguous buffer.
    private func drainOutgoingCiphertextLocked(_ ctx: OpaquePointer) -> Data {
        var combined = Data()
        var chunk = [UInt8](repeating: 0, count: 16384)
        while true {
            let n = adb_tls_drain_network_output(ctx, &chunk, chunk.count)
            guard n > 0 else { break }
            combined.append(contentsOf: chunk.prefix(Int(n)))
        }
        return combined
    }

    func performClientHandshake(
        timeoutSeconds: TimeInterval,
        readRaw: @escaping @Sendable (Int) async throws -> Data,
        writeRaw: @escaping @Sendable (Data) async throws -> Void
    ) async throws {
        self.readRawFn = readRaw
        self.writeRawFn = writeRaw
        let deadline = Date().addingTimeInterval(timeoutSeconds)

        while true {
            try Task.checkCancellation()
            if Date() > deadline {
                throw AdbError.timeout
            }

            let (status, outgoing): (Int32, Data) = lock.withLock {
                guard let ctx = rawCtx else { return (-1, Data()) }
                let s = adb_tls_do_handshake(ctx)
                let out = drainOutgoingCiphertextLocked(ctx)
                return (s, out)
            }
            if !outgoing.isEmpty {
                try await writeRaw(outgoing)
            }

            if status == 1 {
                extractPeerFingerprintLocked()
                return
            }
            if status < 0 {
                let errText = lastErrorString()
                throw Self.mapTlsError(errText, defaultError: .connectionFailed("TLS 1.3 握手被拒绝"))
            }

            let incoming = try await readRaw(16384)
            let fed: Int32 = lock.withLock {
                guard let ctx = rawCtx else { return -1 }
                return incoming.withUnsafeBytes { buf in
                    guard let ptr = buf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                    return adb_tls_feed_network_input(ctx, ptr, buf.count)
                }
            }
            guard fed > 0 else { throw AdbError.handshakeFailed }
        }
    }

    private func extractPeerFingerprintLocked() {
        var digest = [UInt8](repeating: 0, count: 32)
        let ok: Int32 = lock.withLock {
            guard let ctx = rawCtx else { return 0 }
            return adb_tls_get_peer_cert_sha256(ctx, &digest)
        }
        if ok == 1 {
            let hex = digest.map { String(format: "%02x", $0) }.joined()
            lock.withLock { cachedPeerSha256Hex = hex }
        }
    }

    func exportAdbKeyingMaterial(length: Int = 64) throws -> Data {
        var out = Data(count: length)
        let ok: Int32 = lock.withLock {
            guard let ctx = rawCtx else { return 0 }
            return out.withUnsafeMutableBytes { buf in
                guard let ptr = buf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return adb_tls_export_keying_material(ctx, ptr, length)
            }
        }
        guard ok == 1 else { throw AdbError.handshakeFailed }
        return out
    }

    func readPlaintext(exact length: Int) async throws -> Data {
        try await readGate.withLock {
            guard let readRaw = readRawFn else { throw AdbError.streamClosed }
            while plaintextBuffer.count < length {
                try Task.checkCancellation()
                var tmp = [UInt8](repeating: 0, count: max(4096, length))
                let (n, hasPendingOut): (Int32, Bool) = lock.withLock {
                    guard let ctx = rawCtx else { return (-1, false) }
                    let readN = adb_tls_read_plaintext(ctx, &tmp, tmp.count)
                    let pending = adb_tls_has_pending_output(ctx) == 1
                    return (readN, pending)
                }

                // Flush any TLS 1.3 post-handshake messages/alerts strictly serialized through writeGate
                if hasPendingOut {
                    try await flushPendingCiphertextSerialized()
                }

                if n > 0 {
                    plaintextBuffer.append(contentsOf: tmp.prefix(Int(n)))
                    continue
                }
                if n < 0 {
                    let errText = lastErrorString()
                    throw Self.mapTlsError(errText, defaultError: .streamClosed)
                }

                let incoming = try await readRaw(16384)
                let fed: Int32 = lock.withLock {
                    guard let ctx = rawCtx else { return -1 }
                    return incoming.withUnsafeBytes { buf in
                        guard let ptr = buf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                        return adb_tls_feed_network_input(ctx, ptr, buf.count)
                    }
                }
                if fed <= 0 { throw AdbError.streamClosed }
            }
            let out = plaintextBuffer.prefix(length)
            plaintextBuffer.removeFirst(length)
            return Data(out)
        }
    }

    func writePlaintext(_ data: Data) async throws {
        try await writeGate.withLock {
            guard let writeRaw = writeRawFn else { throw AdbError.streamClosed }
            var offset = 0
            var zeroProgressRetries = 0
            while offset < data.count {
                try Task.checkCancellation()
                let chunk = data.subdata(in: offset..<data.count)
                let (written, outgoing): (Int32, Data) = lock.withLock {
                    guard let ctx = rawCtx else { return (-1, Data()) }
                    let w: Int32 = chunk.withUnsafeBytes { buf in
                        guard let ptr = buf.bindMemory(to: UInt8.self).baseAddress else { return -1 }
                        return adb_tls_write_plaintext(ctx, ptr, buf.count)
                    }
                    let drained = drainOutgoingCiphertextLocked(ctx)
                    return (w, drained)
                }
                if !outgoing.isEmpty {
                    try await writeRaw(outgoing)
                }
                if written < 0 {
                    let errText = lastErrorString()
                    throw Self.mapTlsError(errText, defaultError: .streamClosed)
                }
                if written == 0 {
                    zeroProgressRetries += 1
                    if outgoing.isEmpty || zeroProgressRetries > 8 {
                        throw AdbError.streamClosed
                    }
                    continue
                }
                zeroProgressRetries = 0
                offset += Int(written)
            }
        }
    }

    private func flushPendingCiphertextSerialized() async throws {
        try await writeGate.withLock {
            guard let writeRaw = writeRawFn else { return }
            let outgoing: Data = lock.withLock {
                guard let ctx = rawCtx else { return Data() }
                return drainOutgoingCiphertextLocked(ctx)
            }
            if !outgoing.isEmpty {
                try await writeRaw(outgoing)
            }
        }
    }

    func close() {
        lock.withLock {
            if let ctx = rawCtx {
                adb_tls_destroy(ctx)
                rawCtx = nil
            }
        }
    }
}

private struct BoringSSLTlsUpgraderProvider: AdbTlsUpgraderProvider {
    func performSelfTest() -> Bool {
        adb_boringssl_self_test() == 1
    }

    func createTlsSession(
        certificateDER: Data,
        privateKeyPKCS1DER: Data,
        strictPinnedConnectCertSha256: Data?,
        isAuthorizedOrConfirmedDevice: Bool
    ) throws -> AdbTlsSession {
        let mode: AdbTlsVerifyMode
        if let sha = strictPinnedConnectCertSha256, sha.count == 32 {
            mode = ADB_TLS_VERIFY_PINNED_STRICT
        } else if isAuthorizedOrConfirmedDevice {
            // AOSP-compliant mTLS connect mode: enforces SSL_VERIFY_PEER | SSL_VERIFY_FAIL_IF_NO_PEER_CERT
            // + valid peer X.509 cert/pubkey while allowing adbd's ephemeral cert distinct from pairing server.
            mode = ADB_TLS_VERIFY_ADB_CONNECT
        } else {
            throw AdbError.tlsCertificateMismatch("未确认该局域网设备身份，请先完成配对或显式确认连接")
        }
        return try BoringSSLTlsSessionImpl(
            certificateDER: certificateDER,
            privateKeyPKCS1DER: privateKeyPKCS1DER,
            verifyMode: mode,
            expectedPeerCertSha256: strictPinnedConnectCertSha256
        )
    }
}

/// Cancellable, phased-timeout TCP helper wrapping NWConnection with immediate `.waiting` fast-fail.
private final class CancellablePairingSocket: @unchecked Sendable {
    private let conn: NWConnection
    private let queue = DispatchQueue(label: "com.scrcpy.adb.pair.socket", qos: .userInitiated)
    private let host: String
    private let port: UInt16

    init(host: String, port: UInt16) throws {
        guard let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw AdbPairingFailure.invalidInput("无效配对端口 \(port)")
        }
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        tcp.connectionTimeout = 5
        self.host = host
        self.port = port
        self.conn = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: NWParameters(tls: nil, tcp: tcp))
    }

    func cancel() {
        conn.cancel()
    }

    func connect(timeoutSeconds: TimeInterval = 5.0) async throws {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func fire(_ cont: CheckedContinuation<Void, Error>, _ res: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !done else { return }
                done = true
                switch res {
                case .success: cont.resume()
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
        let gate = Gate()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler { [weak self] in
                    self?.conn.cancel()
                    gate.fire(cont, .failure(AdbPairingFailure.timeout(phase: .connectingTcp, seconds: Int(timeoutSeconds))))
                }
                timer.resume()

                self.conn.stateUpdateHandler = { [weak self] state in
                    guard let self else { return }
                    switch state {
                    case .ready:
                        timer.cancel()
                        gate.fire(cont, .success(()))
                    case .waiting(let err):
                        if let mapped = Self.mapNetworkError(err, host: self.host, port: self.port) {
                            timer.cancel()
                            self.conn.cancel()
                            gate.fire(cont, .failure(mapped))
                        }
                    case .failed(let err):
                        timer.cancel()
                        let mapped = Self.mapNetworkError(err, host: self.host, port: self.port)
                            ?? .networkUnreachable(err.localizedDescription)
                        gate.fire(cont, .failure(mapped))
                    case .cancelled:
                        timer.cancel()
                        gate.fire(cont, .failure(AdbPairingFailure.cancelled))
                    default:
                        break
                    }
                }
                self.conn.start(queue: self.queue)
            }
        } onCancel: {
            self.conn.cancel()
        }
    }

    func read(maxLength: Int, timeoutSeconds: TimeInterval, phase: AdbPairingPhase) async throws -> Data {
        final class Gate: @unchecked Sendable {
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
        let gate = Gate()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Data, Error>) in
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler { [weak self] in
                    self?.conn.cancel()
                    gate.fire(cont, .failure(AdbPairingFailure.timeout(phase: phase, seconds: Int(timeoutSeconds))))
                }
                timer.resume()

                self.conn.receive(minimumIncompleteLength: 1, maximumLength: max(1, maxLength)) { data, _, _, err in
                    timer.cancel()
                    if let err {
                        let mapped = Self.mapNetworkError(err, host: self.host, port: self.port)
                            ?? .networkUnreachable(err.localizedDescription)
                        gate.fire(cont, .failure(mapped))
                    } else if let data, !data.isEmpty {
                        gate.fire(cont, .success(data))
                    } else {
                        gate.fire(cont, .failure(AdbPairingFailure.invalidCodeOrSecret("对端已断开配对连接")))
                    }
                }
            }
        } onCancel: {
            self.conn.cancel()
        }
    }

    func write(_ data: Data, timeoutSeconds: TimeInterval, phase: AdbPairingPhase) async throws {
        final class Gate: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func fire(_ cont: CheckedContinuation<Void, Error>, _ res: Result<Void, Error>) {
                lock.lock()
                defer { lock.unlock() }
                guard !done else { return }
                done = true
                switch res {
                case .success: cont.resume()
                case .failure(let e): cont.resume(throwing: e)
                }
            }
        }
        let gate = Gate()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + timeoutSeconds)
                timer.setEventHandler { [weak self] in
                    self?.conn.cancel()
                    gate.fire(cont, .failure(AdbPairingFailure.timeout(phase: phase, seconds: Int(timeoutSeconds))))
                }
                timer.resume()

                self.conn.send(content: data, completion: .contentProcessed { err in
                    timer.cancel()
                    if let err {
                        let mapped = Self.mapNetworkError(err, host: self.host, port: self.port)
                            ?? .networkUnreachable(err.localizedDescription)
                        gate.fire(cont, .failure(mapped))
                    } else {
                        gate.fire(cont, .success(()))
                    }
                })
            }
        } onCancel: {
            self.conn.cancel()
        }
    }

    private static func mapNetworkError(_ err: NWError, host: String, port: UInt16) -> AdbPairingFailure? {
        if case .posix(let code) = err {
            switch code {
            case .ECONNREFUSED:
                return .portExpiredOrRefused(host: host, port: port)
            case .EHOSTUNREACH, .ENETUNREACH, .ENETDOWN, .EADDRNOTAVAIL:
                return .networkUnreachable("\(code)")
            case .EPERM, .EACCES:
                return .localNetworkPermissionDenied
            case .ECANCELED:
                return .cancelled
            default:
                return nil
            }
        }
        return nil
    }
}

private struct BoringSSLNativePairingProvider: AdbNativePairingProvider {
    func performSelfTest() -> Bool {
        adb_boringssl_self_test() == 1
    }

    func pair(
        snapshot: AdbPairingRequestSnapshot,
        certificateDER: Data,
        privateKeyPKCS1DER: Data,
        adbPublicKeyPayload: Data,
        onPhase: @escaping @Sendable (AdbPairingPhase) -> Void
    ) async -> AdbPairResult {
        var socket: CancellablePairingSocket?
        defer { socket?.cancel() }

        do {
            try Task.checkCancellation()
            onPhase(.connectingTcp)
            let sock = try CancellablePairingSocket(host: snapshot.host, port: snapshot.port)
            socket = sock
            try await sock.connect(timeoutSeconds: 5.0)

            try Task.checkCancellation()
            onPhase(.tlsHandshake)
            let tls = try BoringSSLTlsSessionImpl(
                certificateDER: certificateDER,
                privateKeyPKCS1DER: privateKeyPKCS1DER,
                verifyMode: ADB_TLS_VERIFY_PAIRING,
                expectedPeerCertSha256: nil
            )
            defer { tls.close() }

            try await tls.performClientHandshake(
                timeoutSeconds: 5.0,
                readRaw: { maxLen in
                    try await sock.read(maxLength: maxLen, timeoutSeconds: 5.0, phase: .tlsHandshake)
                },
                writeRaw: { data in
                    try await sock.write(data, timeoutSeconds: 5.0, phase: .tlsHandshake)
                }
            )

            guard let peerSha256Hex = tls.verifiedPeerCertSha256Hex, peerSha256Hex.count == 64 else {
                return .failure(.tlsVerificationFailed("未能获取对端 X.509 证书指纹"))
            }

            // Phase 3: Export 64-byte keying material ("adb-label\0", sizeof == 10) + SPAKE2
            try Task.checkCancellation()
            onPhase(.spake2Exchange)
            let exported = try tls.exportAdbKeyingMaterial(length: 64)
            var password = Data(snapshot.secret.utf8)
            password.append(exported)

            var clientMsg = [UInt8](repeating: 0, count: 64)
            var clientMsgLen: Int = clientMsg.count
            let spakeCtx: OpaquePointer? = password.withUnsafeBytes { pBuf in
                guard let pPtr = pBuf.bindMemory(to: UInt8.self).baseAddress else { return nil }
                return adb_spake2_create_client(pPtr, pBuf.count, &clientMsg, &clientMsgLen)
            }
            guard let spakeCtx else {
                return .failure(.other("初始化 BoringSSL SPAKE2 失败"))
            }
            defer { adb_spake2_destroy(spakeCtx) }

            let ourSpakePayload = Data(clientMsg.prefix(clientMsgLen))
            let ourSpakeHeader = AdbPairingPacketHeader(type: .spake2Msg, payloadLength: UInt32(ourSpakePayload.count))
            try await tls.writePlaintext(ourSpakeHeader.serialize() + ourSpakePayload)

            let srvSpakeHdrBytes = try await tls.readPlaintext(exact: AdbPairingPacketHeader.headerSize)
            guard let srvSpakeHdr = AdbPairingPacketHeader(data: srvSpakeHdrBytes),
                  srvSpakeHdr.version == AdbPairingPacketHeader.currentVersion,
                  srvSpakeHdr.type == .spake2Msg else {
                return .failure(.invalidCodeOrSecret("安卓端返回了无效的 SPAKE2 报文头"))
            }
            let srvSpakePayload = try await tls.readPlaintext(exact: Int(srvSpakeHdr.payloadLength))

            var sharedKey = [UInt8](repeating: 0, count: 64)
            var sharedKeyLen: Int = 0
            let spakeOk: Int32 = srvSpakePayload.withUnsafeBytes { sBuf in
                guard let sPtr = sBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return adb_spake2_process_server_msg(spakeCtx, sPtr, sBuf.count, &sharedKey, &sharedKeyLen, sharedKey.count)
            }
            guard spakeOk == 1, sharedKeyLen > 0 else {
                return .failure(.invalidCodeOrSecret("SPAKE2 协商失败"))
            }

            // Phase 4: Exchange encrypted 8192-byte PeerInfo (ADB_RSA_PUB_KEY <-> ADB_DEVICE_GUID)
            try Task.checkCancellation()
            onPhase(.peerInfoExchange)
            let cipher = AdbPairingCipher(spake2KeyMaterial: Data(sharedKey.prefix(sharedKeyLen)))
            let ourPeer = AdbPeerInfo(type: .rsaPublicKey, payload: adbPublicKeyPayload).serialize()
            let encryptedPeer = try cipher.encrypt(ourPeer)
            let peerHeader = AdbPairingPacketHeader(type: .peerInfo, payloadLength: UInt32(encryptedPeer.count))
            try await tls.writePlaintext(peerHeader.serialize() + encryptedPeer)

            let srvPeerHdrBytes = try await tls.readPlaintext(exact: AdbPairingPacketHeader.headerSize)
            guard let srvPeerHdr = AdbPairingPacketHeader(data: srvPeerHdrBytes),
                  srvPeerHdr.version == AdbPairingPacketHeader.currentVersion,
                  srvPeerHdr.type == .peerInfo else {
                return .failure(.invalidCodeOrSecret("安卓端拒绝了配对认证（配对码错误或已失效）"))
            }
            let srvEncryptedPeer = try await tls.readPlaintext(exact: Int(srvPeerHdr.payloadLength))
            let srvDecryptedPeer = try cipher.decrypt(srvEncryptedPeer)
            let deviceGuid = AdbPeerInfo(serialized: srvDecryptedPeer)
                .flatMap { String(data: $0.payload, encoding: .utf8) }?
                .trimmingCharacters(in: .controlCharacters) ?? ""

            let info = AdbPairSuccessInfo(
                deviceGuid: deviceGuid,
                peerCertSha256Hex: peerSha256Hex,
                host: snapshot.host,
                pairingPort: snapshot.port,
                mode: snapshot.mode,
                summary: "配对已通过（设备密钥已授权，可连接无线调试动态端口）"
            )
            return .success(info)

        } catch is CancellationError {
            return .failure(.cancelled)
        } catch let failure as AdbPairingFailure {
            return .failure(failure)
        } catch let adbErr as AdbError {
            switch adbErr {
            case .timeout:
                return .failure(.timeout(phase: .tlsHandshake, seconds: 5))
            case .cancelled:
                return .failure(.cancelled)
            case .tlsCertificateMismatch(let msg):
                return .failure(.tlsVerificationFailed(msg))
            case .tlsClientCertificateRejected(let msg):
                return .failure(.tlsVerificationFailed(msg))
            default:
                return .failure(.tlsVerificationFailed(adbErr.localizedDescription))
            }
        } catch {
            return .failure(.other(error.localizedDescription))
        }
    }
}
#endif
