import Foundation
import AVFoundation
import CoreMedia
import ScrcpyKit

func assertTrue(_ condition: Bool, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if !condition {
        print("❌ Assertion Failed at \(file):\(line): \(message)")
        exit(1)
    }
}

func assertEqual<T: Equatable>(_ a: T, _ b: T, _ message: String = "", file: StaticString = #file, line: UInt = #line) {
    if a != b {
        print("❌ Assertion Failed at \(file):\(line): Expected '\(b)', got '\(a)' - \(message)")
        exit(1)
    }
}

print("================================================")
print("  Running ScrcpyKit-120Hz Automated Test Suite")
print("================================================")

// MARK: - 1. AdbMessage & STLS Tests (including unaligned Data slices)
print("[TEST 1/14] AdbMessage & STLS Tests...")
do {
    let payload = "host::features=cmd,shell_v2\0".data(using: .utf8)!
    let msg = AdbMessage(command: .cnxn, arg0: AdbMessage.protocolVersion, arg1: AdbMessage.maxPayloadSize, payload: payload)
    let serialized = msg.serialize()
    assertEqual(serialized.count, AdbMessage.headerSize + payload.count, "Serialized size")

    // Test unaligned slice parsing (prefix 1 garbage byte)
    var unaligned = Data([0xAA])
    unaligned.append(serialized)
    let headerSlice = unaligned.subdata(in: 1..<(1 + AdbMessage.headerSize))
    let parsed = AdbMessage(headerData: headerSlice, payload: payload)
    assertTrue(parsed != nil, "Parsing unaligned ADB header")
    assertEqual(parsed?.command, .cnxn, "Command match")

    // STLS command test
    let stls = AdbMessage(command: .stls, arg0: AdbMessage.stlsVersion, arg1: 0)
    let stlsParsed = AdbMessage(headerData: stls.serialize())
    assertEqual(stlsParsed?.command, .stls, "STLS command roundtrip")
    assertEqual(stlsParsed?.arg0, AdbMessage.stlsVersion, "STLS version")
    print("  ✓ AdbMessage & STLS passed")
}

// MARK: - 2. AdbCrypto RSA-2048, Fingerprint & Self-Signed X.509 DER Tests
print("[TEST 2/14] AdbCrypto RSA-2048 & X.509 DER Tests...")
do {
    let crypto = AdbCrypto(useKeychain: false)
    let fakeToken = Data(repeating: 0x42, count: 20)
    let sig = crypto.sign(token: fakeToken)
    assertTrue(sig != nil, "RSA token signing")
    assertEqual(sig?.count, 256, "RSA-2048 signature size")

    let pubPayload = crypto.getAdbPublicKeyPayload()
    let pubStr = String(data: pubPayload, encoding: .utf8)!.trimmingCharacters(in: .controlCharacters)
    let parts = pubStr.split(separator: " ")
    assertTrue(parts.count >= 2, "PublicKey base64 + tag")
    assertEqual(parts.last, "scrcpy@ios", "Tag match")
    let binaryData = Data(base64Encoded: String(parts[0]))!
    assertEqual(binaryData.count, 524, "RSAPublicKey struct size")
    let words = binaryData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
    assertEqual(words, 64, "2048 / 32 words")

    let certDER = crypto.getSelfSignedCertificateDER()
    assertTrue(certDER != nil, "Self-signed X.509 DER generated")
    assertTrue((certDER?.count ?? 0) > 400, "X.509 DER size reasonable")
    assertEqual(certDER?.first, 0x30, "X.509 starts with ASN.1 SEQUENCE tag")

    let fpBefore = crypto.keyFingerprintSHA256
    assertTrue(crypto.revokeAndRegenerateKey(), "Key revocation/regeneration")
    let fpAfter = crypto.keyFingerprintSHA256
    assertTrue(fpBefore != fpAfter, "Regenerated key must have distinct SHA-256 fingerprint")
    print("  ✓ AdbCrypto & X.509 DER passed")
}

// MARK: - 3. AdbAuthRateLimiter Tests
print("[TEST 3/14] AdbAuthRateLimiter Tests...")
do {
    let limiter = AdbAuthRateLimiter(maxAttempts: 3, lockoutWindowSeconds: 60)
    let key = "test:192.168.1.50"
    assertEqual(limiter.remainingAttempts(for: key), 3, "Initial remaining attempts")
    assertTrue(!limiter.recordFailure(for: key), "1st failure not locked")
    assertTrue(!limiter.recordFailure(for: key), "2nd failure not locked")
    assertTrue(limiter.recordFailure(for: key), "3rd failure triggers lockout")
    assertTrue((limiter.remainingLockoutSeconds(for: key) ?? 0) > 0, "Lockout seconds positive")
    limiter.reset(for: key)
    assertTrue(limiter.remainingLockoutSeconds(for: key) == nil, "Manual reset clears lockout")
    print("  ✓ AdbAuthRateLimiter passed")
}

// MARK: - 4. AOSP Wireless Pairing Wire Protocol & AES-128-GCM Cipher Tests
print("[TEST 4/14] AdbPairingProtocol & PairingCipher Tests...")
do {
    let hdr = AdbPairingPacketHeader(type: .peerInfo, payloadLength: 8208)
    let hdrBytes = hdr.serialize()
    assertEqual(hdrBytes.count, 6, "PairingPacketHeader size is 6 bytes")
    let parsedHdr = AdbPairingPacketHeader(data: hdrBytes)
    assertEqual(parsedHdr, hdr, "PairingPacketHeader roundtrip")

    let pub = Data("test-adb-pubkey scrcpy@ios".utf8)
    let peer = AdbPeerInfo(type: .rsaPublicKey, payload: pub)
    let peerBytes = peer.serialize()
    assertEqual(peerBytes.count, 8192, "PeerInfo fixed 8192 bytes")
    let parsedPeer = AdbPeerInfo(serialized: peerBytes)
    assertEqual(parsedPeer?.type, .rsaPublicKey, "PeerInfo type")
    assertEqual(parsedPeer?.payload, pub, "PeerInfo payload")

    let sharedSecret = Data(repeating: 0x5A, count: 32)
    let senderCipher = AdbPairingCipher(spake2KeyMaterial: sharedSecret)
    let receiverCipher = AdbPairingCipher(spake2KeyMaterial: sharedSecret)
    let encrypted = try! senderCipher.encrypt(peerBytes)
    assertEqual(encrypted.count, 8192 + 16, "AES-128-GCM adds 16-byte tag")
    let decrypted = try! receiverCipher.decrypt(encrypted)
    assertEqual(decrypted, peerBytes, "AES-128-GCM roundtrip exact match")
    print("  ✓ AdbPairingProtocol & PairingCipher passed")
}

// MARK: - 5. ByteAccumulator Zero-Realloc Tests
print("[TEST 5/14] ByteAccumulator Tests...")
do {
    var acc = ByteAccumulator(initialCapacity: 128)
    acc.append(Data([1, 2, 3, 4]))
    acc.append(Data([5, 6, 7, 8]))
    assertEqual(acc.count, 8, "Accumulated count")
    assertEqual(acc.peekByte(at: 0), 1, "Peek byte 0")
    assertEqual(acc.readData(length: 3), Data([1, 2, 3]), "Read first 3 bytes")
    assertEqual(acc.count, 5, "Remaining count")
    assertEqual(acc.readData(length: 5), Data([4, 5, 6, 7, 8]), "Read remaining bytes")
    assertTrue(acc.isEmpty, "Empty after draining")
    print("  ✓ ByteAccumulator passed")
}

// MARK: - 6. ScrcpyProtocol, Server Catalog & Control Message Tests
print("[TEST 6/14] ScrcpyProtocol, ServerCatalog & ControlMessages Tests...")
do {
    // Session Meta
    var sessData = Data()
    sessData.appendBigEndian(UInt32(0x80000001))
    sessData.appendBigEndian(UInt32(1260))
    sessData.appendBigEndian(UInt32(2800))
    let session = ScrcpySessionMeta(data: sessData)
    assertEqual(session?.width, 1260, "Session width")
    assertEqual(session?.height, 2800, "Session height")
    assertEqual(session?.isClientResize, true, "Session resize flag")

    // Media Packet Header (bit 63=0, bit 62=CONFIG, bit 61=KEY_FRAME)
    var mediaData = Data()
    mediaData.appendBigEndian(UInt64(0x2000000000000000 | 9876543))
    mediaData.appendBigEndian(UInt32(8192))
    let media = ScrcpyMediaPacketHeader(data: mediaData)
    assertEqual(media?.pts, 9876543, "Media PTS")
    assertEqual(media?.isKeyFrame, true, "KeyFrame flag")
    assertEqual(media?.isConfig, false, "Config flag")
    assertEqual(media?.packetSize, 8192, "Packet size")

    // Touch message defaults (actionButton=0, buttons=0 for real finger multi-touch)
    let touch = ScrcpyControlMessage.injectTouchEvent(
        action: .down, pointerId: 1, x: 540, y: 1200, screenWidth: 1080, screenHeight: 2400, pressure: 1.0
    ).serialize()
    assertEqual(touch.count, 32, "Touch message is 32 bytes")
    let actionBtn = touch.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self).bigEndian }
    let btns = touch.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 28, as: UInt32.self).bigEndian }
    assertEqual(actionBtn, 0, "Finger touch actionButton must default to 0")
    assertEqual(btns, 0, "Finger touch buttons must default to 0")

    // TYPE_RESET_VIDEO = 17
    let resetVid = ScrcpyControlMessage.resetVideo.serialize()
    assertEqual(resetVid, Data([17]), "TYPE_RESET_VIDEO wire byte")

    // TYPE_RESIZE_DISPLAY = 21
    let resize = ScrcpyControlMessage.resizeDisplay(width: 1080, height: 2400).serialize()
    assertEqual(resize.count, 5, "TYPE_RESIZE_DISPLAY is 5 bytes")
    assertEqual(resize[0], 21, "TYPE_RESIZE_DISPLAY type ID")

    // Chinese clipboard paste serialization
    let clipMsg = ScrcpyControlMessage.setClipboard(sequence: 42, text: "你好，iQOO 120Hz 测试", paste: true).serialize()
    assertEqual(clipMsg[0], 9, "TYPE_SET_CLIPBOARD")
    assertEqual(clipMsg[9], 1, "paste=true")

    print("  ✓ ScrcpyProtocol & ControlMessages passed")
}

// MARK: - 7. H.264 SPS Low-Latency VUI Patcher Tests
print("[TEST 7/14] H264SpsLowLatencyPatcher Tests...")
do {
    // Baseline 1280x720 SPS without VUI (vui_parameters_present_flag = 0)
    // Built cleanly: 67 42 C0 1F D9 00 50 05 BB 01 10 00 00 03 00 10 ... -> test minimal valid Baseline SPS without VUI:
    // nal=0x67, profile=66(0x42), constraint=0x00, level=31(0x1F),
    // sps_id=0(1), log2_max_frame=0(1), poc_type=0(1), log2_max_poc=0(1),
    // max_ref=1(010), gaps=0(0), w_mbs=0(1), h_mbs=0(1), frame_mbs_only=1(1),
    // direct8x8=1(1), crop=0(0), vui=0(0), rbsp_stop=1(1) -> bits: 1111 0100 1111 0010 = 0xF4 0xF2
    let spsNoVui = Data([0x67, 0x42, 0x00, 0x1F, 0xF4, 0xF2])
    let before = H264SpsLowLatencyPatcher.inspect(spsNalu: spsNoVui)
    assertTrue(before != nil, "Inspect minimal Baseline SPS")
    assertEqual(before?.vuiPresent, false, "Original SPS has no VUI")
    assertEqual(before?.hadBitstreamRestriction, false, "Original SPS has no bitstream restriction")

    let patched = H264SpsLowLatencyPatcher.ensureZeroReorderFrames(spsNalu: spsNoVui)
    assertTrue(patched != spsNoVui, "SPS should be patched when VUI missing")
    let after = H264SpsLowLatencyPatcher.inspect(spsNalu: patched)
    assertTrue(after != nil, "Patched SPS must remain valid")
    assertEqual(after?.vuiPresent, true, "Patched SPS has VUI")
    assertEqual(after?.hadBitstreamRestriction, true, "Patched SPS has bitstream restriction")
    assertEqual(after?.originalMaxReorderFrames, 0, "Patched SPS max_num_reorder_frames == 0")

    // Idempotency check
    let patchedAgain = H264SpsLowLatencyPatcher.ensureZeroReorderFrames(spsNalu: patched)
    assertEqual(patchedAgain, patched, "Already optimal SPS must be returned unchanged")
    print("  ✓ H264SpsLowLatencyPatcher passed")
}

// MARK: - 8. Telemetry Unique-Frame Deduplication Tests
print("[TEST 8/14] StreamTelemetryCollector Deduplication Tests...")
do {
    let collector = StreamTelemetryCollector()
    let t0: TimeInterval = 100.0
    for i in 1...120 {
        let now = t0 + Double(i) * (1.0 / 120.0)
        collector.recordPacketReceived(byteCount: 8000, now: now)
        collector.recordFrameDecoded(decodeLatencyMs: 2.5)
        collector.recordUniqueFramePresented(sequenceId: UInt64(i))
        // Simulate duplicate VSync ticks with SAME sequenceId — MUST NOT inflate presentedFps!
        collector.recordUniqueFramePresented(sequenceId: UInt64(i))
        collector.recordUniqueFramePresented(sequenceId: UInt64(i))
    }
    collector.updateMeasuredDisplayRefreshHz(120.0)
    let snap = collector.flushWindow(now: t0 + 1.01)
    assertEqual(snap.totalReceivedFrames, 120, "Cumulative receive count matches video packets")
    assertEqual(collector.totalReceivedFrames, 120, "Live receive counter matches 1Hz snapshot")
    assertEqual(snap.totalPresentedFrames, 120, "Duplicate VSync ticks must not increment unique presented frames")
    assertTrue(snap.presentedFps > 110.0 && snap.presentedFps < 125.0, "Presented FPS accurate around 120")
    assertTrue(!snap.isNotTrue120(requestedFps: 120), "True 120Hz/120FPS should not trigger warning")

    let idle = collector.flushWindow(now: t0 + 2.01)
    assertEqual(idle.totalReceivedFrames, 120, "Idle window does not advance cumulative receive count")
    assertEqual(idle.receivedFps, 0.0, "Idle window has zero receive FPS")
    collector.recordPacketReceived(byteCount: 8000, now: t0 + 2.1)
    assertEqual(collector.totalReceivedFrames, 121, "Receive increments independently of rendering")
    assertEqual(collector.flushWindow(now: t0 + 3.01).totalReceivedFrames, 121, "Total survives window rollover")
    collector.reset()
    assertEqual(collector.totalReceivedFrames, 0, "Session reset clears receive total")

    // Verify "Not True 120" detection when display is capped at 60Hz
    let cap60 = StreamTelemetrySnapshot(receivedFps: 118, decodedFps: 118, presentedFps: 60, displayRefreshHz: 60)
    assertTrue(cap60.isNotTrue120(requestedFps: 120), "60Hz display must trigger non-true-120 flag")
    print("  ✓ StreamTelemetryCollector passed")
}

// MARK: - 9. Multi-Touch Coordinate Mapper & 10-Finger Pointer Pool Tests
print("[TEST 9/14] TouchCoordinateMapper & TouchPointerPool Tests...")
do {
    let viewBounds = CGRect(x: 0, y: 0, width: 400, height: 800)
    let videoSize = CGSize(width: 1000, height: 1000) // Square video inside portrait view -> top/bottom 200pt letterbox

    // Tap inside top letterbox bar (y=50) must be ignored on touchesBegan
    let letterboxTap = TouchCoordinateMapper.mapPoint(CGPoint(x: 200, y: 50), in: viewBounds, videoSize: videoSize, ignoreOutsideLetterbox: true)
    assertTrue(letterboxTap == nil, "Letterbox tap ignored on touchesBegan")

    // Active drag crossing into letterbox clamps cleanly to y=0
    let dragClamp = TouchCoordinateMapper.mapPoint(CGPoint(x: 200, y: 50), in: viewBounds, videoSize: videoSize, ignoreOutsideLetterbox: false)
    assertEqual(dragClamp?.y, 0, "Drag crossing top letterbox clamps to 0")
    assertEqual(dragClamp?.x, 500, "Center X maps to 500")

    // 10-finger collision-free pool test: hold finger 0 while tapping 20 times with finger 1
    var pool = TouchPointerPool()
    let held = pool.acquire()!
    assertEqual(held, 0, "First finger gets ID 0")
    for _ in 0..<20 {
        let tap = pool.acquire()!
        assertTrue(tap != held, "Second finger must NEVER collide with held finger 0")
        pool.release(tap)
    }
    let released = pool.releaseAll()
    assertEqual(released, [0], "releaseAll returns remaining held finger 0")
    assertEqual(pool.activeCount, 0, "Pool empty after releaseAll")
    print("  ✓ TouchCoordinateMapper & TouchPointerPool passed")
}

// MARK: - 10. Server Command Line Builder & Low-Latency Options Tests
print("[TEST 10/14] ScrcpyClient Command Line & v5.2 Alignment Tests...")
do {
    MainActor.assumeIsolated {
        let client = ScrcpyClient(videoCodec: .h264, maxSize: 1920, bitRate: 16_000_000, maxFps: 120, audioEnabled: true)
        let cmd41 = client.buildServerCommandLine(scidHex: "12345678", resolvedVersion: "4.1", includeLowLatencyCodecOptions: true)
        assertTrue(cmd41.contains("com.genymobile.scrcpy.Server 4.1"), "v4.1 version match")
        assertTrue(cmd41.contains("max_fps=120"), "max_fps=120")
        assertTrue(cmd41.contains("video_codec_options=low-latency=1,operating-rate=120,frame-rate=120"), "Low-latency codec options")

        let cmd52 = client.buildServerCommandLine(scidHex: "abcdef01", resolvedVersion: "5.2", includeLowLatencyCodecOptions: false)
        assertTrue(cmd52.contains("com.genymobile.scrcpy.Server 5.2"), "v5.2 version match")
        assertTrue(cmd52.contains("send_stream_meta=true"), "v5.2 includes send_stream_meta=true")
        assertTrue(!cmd52.contains("video_codec_options="), "Fallback omits codec options")
    }
    print("  ✓ ScrcpyClient Command Line tests passed")
}

// MARK: - 11. NaluParser & StreamRecorder Lifecycle Tests
print("[TEST 11/14] NaluParser & StreamRecorder Tests...")
do {
    var rawStream = Data()
    rawStream.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x67, 0x42, 0x00, 0x1f])
    rawStream.append(contentsOf: [0x00, 0x00, 0x01, 0x68, 0xce, 0x3c, 0x80])
    rawStream.append(contentsOf: [0x00, 0x00, 0x00, 0x01, 0x65, 0x88, 0x84, 0x00, 0x33])
    let units = NaluParser.parseAnnexB(data: rawStream)
    assertEqual(units.count, 3, "3 NAL units parsed")
    assertTrue(units[0].isH264SPS && units[1].isH264PPS && units[2].isH264IDR, "NAL types correct")

    let recorder = StreamRecorder()
    assertEqual(recorder.state, .idle, "Recorder initial state idle")
    recorder.startRecording(source: .display, includeAudio: false, customFileName: "test_cancel.mp4")
    assertEqual(recorder.state, .waitingForFirstKeyframe, "Waiting for first keyframe")

    let sema = DispatchSemaphore(value: 0)
    Task.detached {
        let url = try? await recorder.stopRecording()
        assertEqual(url, nil, "Cancelled recording returns nil")
        assertEqual(recorder.state, .idle, "Recorder reset to idle")
        sema.signal()
    }
    sema.wait()
    print("  ✓ NaluParser & StreamRecorder passed")
}

/// Thread-safe completion flag used with `RunLoop.main.run(...)` so async `@MainActor` tests
/// NEVER deadlock the top-level main thread with `DispatchSemaphore.wait()`.
final class MainRunLoopDoneBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    var isDone: Bool {
        lock.withLock { done }
    }

    func markDone() {
        lock.withLock { done = true }
    }
}

func runMainActorAsyncTest(timeoutSeconds: TimeInterval = 10.0, _ body: @escaping @MainActor () async -> Void) {
    let box = MainRunLoopDoneBox()
    Task { @MainActor in
        await body()
        box.markDone()
    }
    let deadline = Date(timeIntervalSinceNow: timeoutSeconds)
    while !box.isDone && Date() < deadline {
        RunLoop.main.run(mode: .default, before: Date(timeIntervalSinceNow: 0.01))
    }
    assertTrue(box.isDone, "Async MainActor test timed out after \(timeoutSeconds)s")
}

// MARK: - 12. Endpoint Mismatch (42943 vs 38677), QR Escaping/Match/Expiry & Trusted Peer Pinning Regression Tests
print("[TEST 12/14] Pairing Snapshot Isolation (42943 vs 38677), QR Pairing & Cert Pinning Tests...")
do {
    // QR Escaping & Roundtrip (AOSP adb_wifi.md)
    let rawSvc = "studio-a;b:c\\d,e\"f"
    let rawPwd = "p\\;:,\"!987"
    let qrStr = AdbQrPairingSession.encodeQrPayload(serviceName: rawSvc, password: rawPwd)
    assertTrue(qrStr.hasPrefix("WIFI:T:ADB;S:") && qrStr.hasSuffix(";;"), "QR format wrapper")
    let parsedQr = AdbQrPairingSession.parseQrPayload(qrStr)
    assertEqual(parsedQr?.serviceName, rawSvc, "QR escaped serviceName roundtrip")
    assertEqual(parsedQr?.password, rawPwd, "QR escaped password roundtrip")

    // QR Exact Service Name Match + Wrong Kind + Expiry Rejection
    let now = Date()
    let qrSession = AdbQrPairingSession(serviceName: "studio-exact42", pairingSecret: "topsecret-value", createdAt: now, ttlSeconds: 60)
    assertTrue(!qrSession.description.contains("topsecret-value"), "QR secret must never leak in description")
    let badSvc = DiscoveredAdbDevice(serviceName: "studio-wrong99", kind: .tlsPairing, host: "192.168.1.13", port: 42943)
    let badKind = DiscoveredAdbDevice(serviceName: "studio-exact42", kind: .tlsConnect, host: "192.168.1.13", port: 41899)
    let goodSvc = DiscoveredAdbDevice(serviceName: "studio-exact42", kind: .tlsPairing, host: "192.168.1.13", port: 42943)
    assertTrue(!qrSession.matchesDiscoveredService(badSvc, now: now), "Mismatched QR service must be rejected")
    assertTrue(!qrSession.matchesDiscoveredService(badKind, now: now), "Connect service must never match QR pairing")
    assertTrue(qrSession.matchesDiscoveredService(goodSvc, now: now), "Exact QR pairing service must match")
    assertTrue(!qrSession.matchesDiscoveredService(goodSvc, now: now.addingTimeInterval(61)), "Expired QR session must be rejected")

    // Trusted Peer Store: pairing ephemeral cert MUST NOT strictly pin adbd connect port; v2.1.0 JSON migrates cleanly
    let peerStore = AdbTrustedPeersStore(useKeychain: false)
    let fakePairingSha = String(repeating: "f", count: 64)
    let fakeConnectSha = String(repeating: "2", count: 64)
    peerStore.recordPairedPeer(deviceGuid: "10AF8K0ULF002EX", host: "192.168.1.13", pairingCertSha256Hex: fakePairingSha)
    let afterPair = peerStore.trustedPeer(forDeviceGuid: "10AF8K0ULF002EX", host: "192.168.1.99")
    assertEqual(afterPair?.pairingCertSha256Hex, fakePairingSha, "GUID pairing cert audit lookup")
    assertTrue(afterPair?.strictPinnedConnectCertSha256Bytes == nil, "Pairing server ephemeral cert must not block STLS connect")
    peerStore.recordConnectObservation(deviceGuid: "10AF8K0ULF002EX", host: "192.168.1.13", connectCertSha256Hex: fakeConnectSha)
    assertEqual(peerStore.trustedPeer(forDeviceGuid: "10AF8K0ULF002EX", host: "192.168.1.13")?.lastConnectCertSha256Hex, fakeConnectSha, "Connect cert observation stored")
    let legacyV21Json = Data("[{\"deviceGuid\":\"10AF8K0ULF002EX\",\"lastKnownHost\":\"192.168.1.13\",\"peerCertSha256Hex\":\"\(fakePairingSha)\",\"pairedAt\":0}]".utf8)
    let migratedPeers = try! JSONDecoder().decode([AdbTrustedPeer].self, from: legacyV21Json)
    assertEqual(migratedPeers.first?.pairingCertSha256Hex, fakePairingSha, "v2.1.0 Keychain schema migrates to pairingCertSha256Hex")
    assertTrue(migratedPeers.first?.strictPinnedConnectCertSha256Bytes == nil, "Migrated v2.1.0 entry clears strict connect pin")
    let fakeSha = fakePairingSha

    // Endpoint Mismatch (38677 stale cancelled when switching to 42943) + Post-Pairing Dynamic Connect Port
    // Uses MainRunLoopDoneBox + RunLoop.main.run (NEVER DispatchSemaphore.wait on main thread!)
    runMainActorAsyncTest {
        let ctrl = AdbPairingController { snapshot, _ in
            if snapshot.port == 38677 {
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    return .failure(.cancelled)
                }
                return .failure(.timeout(phase: .connectingTcp, seconds: 5))
            }
            return .success(AdbPairSuccessInfo(
                deviceGuid: "10AF8K0ULF002EX",
                peerCertSha256Hex: fakeSha,
                host: snapshot.host,
                pairingPort: snapshot.port,
                mode: snapshot.mode,
                summary: "配对通过"
            ))
        }

        ctrl.startSixDigitPairing(host: "192.168.1.13", portText: "38677", code: "111222")
        try? await Task.sleep(nanoseconds: 40_000_000)
        assertEqual(ctrl.activeSnapshot?.port, 38677, "Initial snapshot frozen to 38677")
        ctrl.prepareForEndpointSwitch()
        assertTrue(!ctrl.state.isBusy, "Switching endpoint must immediately cancel stale 38677 task")

        ctrl.startSixDigitPairing(host: "192.168.1.13", portText: "42943", code: "798283")
        try? await Task.sleep(nanoseconds: 100_000_000)
        if case .paired(let info) = ctrl.state {
            assertEqual(info.pairingPort, 42943, "Must pair strictly against fresh port 42943")
            let discovered = [
                DiscoveredAdbDevice(serviceName: "adb-10AF8K0ULF002EX-p", kind: .tlsPairing, host: "192.168.1.13", port: 42943),
                DiscoveredAdbDevice(serviceName: "adb-10AF8K0ULF002EX-c", kind: .tlsConnect, host: "192.168.1.13", port: 41899)
            ]
            let connectTarget = AdbPairingController.resolveConnectEndpoint(afterPairing: info, discoveredDevices: discovered)
            assertEqual(connectTarget?.port, 41899, "Post-pairing must resolve dynamic _adb-tls-connect._tcp port, never pairing port")
        } else {
            assertTrue(false, "Expected .paired on 42943, got \(ctrl.state)")
        }
    }
    print("  ✓ Pairing Snapshot Isolation, QR Escaping/Match/Expiry & Cert Pinning passed")
}

// MARK: - 13. v2.2.0 Enhancements Regression Suite (①–⑨)
print("[TEST 13/14] v2.2.0 Screen State, Privacy, Viewport Transform, Dual Presets & Diagnostics Tests...")
do {
    // ① Screen state & wm size/density parsing + non-clobbering restore guard
    assertEqual(AndroidSystemStateParser.parsePhysicalScreenState(from: "Display Power: state=OFF"), .off, "Parse OFF")
    assertEqual(AndroidSystemStateParser.parsePhysicalScreenState(from: "Display Power: state=ON"), .on, "Parse ON")
    let wmSz = AndroidSystemStateParser.parseWmSize("Physical size: 1260x2800\nOverride size: 1080x2340")
    assertEqual(wmSz.physical, "1260x2800", "wm physical size")
    assertEqual(wmSz.override, "1080x2340", "wm override size")
    assertTrue(AndroidSystemStateParser.shouldRestoreSetting(currentValue: "1080x2340", appliedValue: "1080x2340"), "Restore unchanged override")
    assertTrue(!AndroidSystemStateParser.shouldRestoreSetting(currentValue: "1200x2600", appliedValue: "1080x2340"), "Do not clobber user manual edit")

    // ② Static low-FPS must NOT trigger <120FPS anomaly
    let staticSnap = StreamTelemetrySnapshot(receivedFps: 4.0, decodedFps: 4.0, generatedFps: 0.0, presentedFps: 4.0, displayRefreshHz: 120.0, isLikelyStaticScreen: true)
    assertTrue(!staticSnap.isNotTrue120(requestedFps: 120), "Static screen low FPS is not an anomaly")

    // ③ & ⑧ Unified non-stretching transform + aligned resolution
    let fitT = VideoViewportTransform.compute(
        viewBounds: CGRect(x: 0, y: 0, width: 393, height: 852),
        safeAreaInsets: CGRect(x: 0, y: 59, width: 393, height: 759),
        videoSize: CGSize(width: 1260, height: 2800),
        framingMode: .aspectFill,
        respectSafeArea: true
    )
    assertTrue(fitT != nil, "Unified transform computed")
    let aligned = DisplayResolutionCalculator.computeAlignedTargetSize(viewportSize: CGSize(width: 393, height: 852), maxLongEdge: 1920)
    assertEqual(aligned.width % 16, 0, "16px width alignment")
    assertEqual(aligned.height % 16, 0, "16px height alignment")

    // ④ Sanitized telemetry export redaction
    let redacted = TelemetryDiagnosticsLogger.sanitizeSensitiveText("err 192.168.1.13 WIFI:T:ADB;S:a;P:secret;;")
    assertTrue(!redacted.contains("192.168.1.13") && !redacted.contains("secret"), "Diagnostics redacts IP & QR secret")

    // ⑤ Esports preset forces interpolation OFF
    var prof = ConnectionProfile()
    // Construct from a separate module, as the app's preset save button does.
    var esp = PerformancePresetParameters(
        resolution: 1920, fps: 120, bitrateMbps: 14.0,
        codec: .h264, renderBackend: .videoToolboxMetal,
        interpolationMode: .off, enableLowLatencyCodecOptions: true,
        enableH264SpsReorderPatch: true, audioBufferMs: 20.0
    )
    assertEqual(esp, .defaultEsports, "Public preset initializer preserves all fields")
    let snapshot = StreamTelemetrySnapshot(receiveBitrateMbps: 12.5, avSyncOffsetMs: 4.0)
    assertEqual(snapshot.receiveBitrateMbps, 12.5, "Camera HUD receives measured bitrate")
    assertEqual(snapshot.avSyncOffsetMs, Optional(4.0), "Camera HUD reads estimated A/V offset")
    esp.interpolationMode = .metalOpticalFlow
    prof.applyDualPreset(.esportsUltraLowLatency, params: esp)
    assertEqual(prof.interpolationMode, .off, "Esports mode keeps interpolation OFF")

    // ⑦ FLAG_SECURE detection
    assertTrue(PrivacyAndAuthorizationManager.parseProtectedStatus(from: "mCurrentFocus=Window{1 u0 com.bank.app/.Main}\nFLAG_SECURE").isProtected, "Detect FLAG_SECURE")
    assertTrue(!PrivacyAndAuthorizationManager.parseProtectedStatus(from: "mCurrentFocus=Window{2 u0 com.demo.app/.Main}").isProtected, "Normal window not flagged")

    // ⑧ Scheme B scrcpy-server 4.1 command line compatibility (sync MainActor.assumeIsolated)
    MainActor.assumeIsolated {
        let c = ScrcpyClient(videoCodec: .h264, maxSize: 1920, bitRate: 14_000_000, maxFps: 120)
        c.stayAwake = false
        c.aspectManager.scheme = .independentVirtualDisplay
        let cmd = c.buildServerCommandLine(scidHex: "deadbeef", resolvedVersion: "4.1")
        assertTrue(cmd.contains("new_display=") && cmd.contains("flex_display=true"), "Scheme B v4.1 args present")
        assertTrue(cmd.contains("stay_awake=false"), "stay_awake=false honored")
        assertTrue(!cmd.contains("vd_desktop_mode"), "v4.1 omits v5.2-only vd_desktop_mode")
    }
    print("  ✓ v2.2.0 Screen State, Privacy, Viewport Transform, Dual Presets & Diagnostics passed")
}

// MARK: - 14. v2.3.0 Isolated Camera Streaming, Dynamic Enumeration & Authorization Guard Tests
print("[TEST 14/14] v2.3.0 Camera Enumeration, Mutual-Exclusion CLI, Isolation & Screen-Off Auth Tests...")
do {
    let sampleListOut = """
    List of cameras:
        --camera-id=0    (back, 4096x3072, fps={30, 60}, zoom-range=[0.6, 10])
            - 3840x2160
            - 1920x1080
            - 1280x720
          High speed capture (--camera-high-speed):
            - 1920x1080 (fps={120, 240})
        --camera-id=1    (front, 3264x2448, fps={30})
            - 1920x1080
        --camera-id=2    (external, 1920x1080, fps={30, 60})
            - 1920x1080
    """
    let parsedCams = CameraCapabilityProber.parseListCameraSizesOutput(sampleListOut)
    assertEqual(parsedCams.count, 3, "Parsed 3 Android cameras")
    assertEqual(parsedCams[0].id, "0", "Camera 0 ID")
    assertEqual(parsedCams[0].facing, .back, "Camera 0 back")
    assertEqual(parsedCams[0].sensorAspectRatioString, "4:3 (4096×3072)", "Sensor aspect ratio computed accurately")
    assertEqual(parsedCams[0].standardFpsOptions, [30, 60], "Camera 0 standard FPS")
    assertEqual(parsedCams[0].zoomMin, 0.6, "Camera 0 zoom min")
    assertEqual(parsedCams[0].zoomMax, 10.0, "Camera 0 zoom max")
    assertTrue(parsedCams[0].supportsHighSpeed120, "Camera 0 supports 120FPS high-speed")
    assertEqual(parsedCams[0].highSpeedEntries.first?.fpsOptions, [120, 240], "Camera 0 high-speed FPS list")
    assertEqual(parsedCams[1].facing, .front, "Camera 1 front")
    assertTrue(!parsedCams[1].supportsAnyHighSpeed, "Front lens has no high speed")
    assertEqual(parsedCams[2].facing, .external, "Camera 2 external")

    // Flash dumpsys parser (honest: leaves unreported camera nil!)
    let dumpsysFlash = """
    Camera "0" static metadata:
      android.flash.info.available (b0000): byte[1] [1]
    Camera "1" static metadata:
      android.flash.info.available (b0000): byte[1] [0]
    """
    let flashMap = CameraCapabilityProber.parseDumpsysCameraFlashAvailability(dumpsysFlash)
    let merged = CameraCapabilityProber.mergeFlashCapabilities(parsedCams, flashMap: flashMap)
    assertEqual(merged[0].hasFlash, true, "Back camera flash true")
    assertEqual(merged[1].hasFlash, false, "Front camera flash false")
    assertEqual(merged[2].hasFlash, nil, "Unreported camera flash stays nil")

    let flashVariants = """
    Camera ID: rear
      android.flash.info.available: true
    Camera ID: front
      android.flash.info.available: false
    Camera "missing" static metadata:
      android.flash.info.available (b0000): byte[1]
    Camera "unknown" static metadata:
      android.flash.info.available (b0000): byte[1] [2]
    Camera "alternate" static metadata:
      android.flash.info.available (1)
    """
    let variantFlashMap = CameraCapabilityProber.parseDumpsysCameraFlashAvailability(flashVariants)
    assertEqual(variantFlashMap["rear"], true, "Explicit true is supported")
    assertEqual(variantFlashMap["front"], false, "Explicit false is supported")
    assertEqual(variantFlashMap["missing"], nil, "Metadata byte count alone is not flash availability")
    assertEqual(variantFlashMap["unknown"], nil, "Unknown byte value is not flash availability")
    assertEqual(variantFlashMap["alternate"], true, "Alternate available (1) format is supported")


    // scrcpy-server 4.1 camera CLI mutual-exclusion checks
    var camProf = CameraStreamProfile(
        cameraId: "0",
        cameraFacing: .back,
        cameraSize: "1920x1080",
        cameraAspectRatio: .ratio16x9,
        fallbackMaxSize: 1920,
        cameraFps: 120,
        cameraHighSpeed: true,
        codec: .h264,
        bitrateMbps: 24.0,
        micEnabled: true,
        initialTorchOn: true,
        initialZoom: 2.0,
        captureOrientation: .rot90
    )
    let cmdExplicit = CameraServerCommandBuilder.buildCommandLine(profile: camProf, scidHex: "11223344", serverVersion: "4.1")
    assertTrue(cmdExplicit.contains("video_source=camera"), "Camera video source")
    assertTrue(cmdExplicit.contains("camera_id=0"), "Explicit camera_id present")
    assertTrue(!cmdExplicit.contains("camera_facing="), "camera_id MUST exclude camera_facing")
    assertTrue(cmdExplicit.contains("camera_size=1920x1080"), "Explicit camera_size present")
    assertTrue(!cmdExplicit.contains("camera_ar=") && !cmdExplicit.contains("max_size="), "camera_size MUST exclude camera_ar and max_size")
    assertTrue(cmdExplicit.contains("camera_fps=120") && cmdExplicit.contains("camera_high_speed=true"), "High-speed 120FPS args")
    assertTrue(cmdExplicit.contains("audio_source=mic"), "Mic audio source")
    assertTrue(cmdExplicit.contains("camera_torch=true") && cmdExplicit.contains("camera_zoom=2.00") && cmdExplicit.contains("capture_orientation=90"), "Torch, zoom, orientation args")
    assertTrue(!cmdExplicit.contains("stay_awake") && !cmdExplicit.contains("new_display") && !cmdExplicit.contains("flex_display") && !cmdExplicit.contains("show_touches"), "Zero screen-mirroring args in camera mode")

    // Auto size + facing mode
    camProf.cameraId = nil
    camProf.cameraFacing = .front
    camProf.cameraSize = nil
    camProf.cameraAspectRatio = .sensor
    camProf.cameraHighSpeed = false
    camProf.micEnabled = false
    let cmdAuto = CameraServerCommandBuilder.buildCommandLine(profile: camProf, scidHex: "55667788", serverVersion: "4.1")
    assertTrue(cmdAuto.contains("camera_facing=front") && !cmdAuto.contains("camera_id="), "Facing used when cameraId nil")
    assertTrue(cmdAuto.contains("camera_ar=sensor") && cmdAuto.contains("max_size=1920") && !cmdAuto.contains("camera_size="), "camera_ar + max_size used when cameraSize nil")
    assertTrue(cmdAuto.contains("audio=false") && !cmdAuto.contains("audio_source=mic"), "Mic disabled cleanly")

    // Honest Camera2 extended protocol matrix: unsupported controls MUST remain false
    let unsupportedIds = Set(CameraProtocolCapabilityMatrix.scrcpy41Items.filter { !$0.isSupportedInScrcpy41 }.map(\.id))
    assertTrue(unsupportedIds.contains("tap_focus") && unsupportedIds.contains("exposure_iso_shutter") && unsupportedIds.contains("wb_raw"), "Unsupported Camera2 controls honestly flagged")

    // Unauthorized screen-off photography MUST be blocked
    MainActor.assumeIsolated {
        let client = ScrcpyClient()
        client.videoSource = .camera
        client.setCameraScreenOffPhotography(true, explicitlyAuthorized: false)
        assertTrue(!client.screenOffPhotographyState.isActive, "Unauthorized screen-off photography must never activate")
    }
    print("  ✓ v2.3.0 Camera Enumeration, Mutual-Exclusion CLI, Isolation & Screen-Off Auth passed")
}

print("================================================")
print("  All 14 ScrcpyKit-120Hz Test Suites Passed! ✓")
print("================================================")
