import XCTest
@testable import ScrcpyKit

final class HighRefreshAndSecurityTests: XCTestCase {
    func testAdbStlsMessageRoundtrip() {
        let msg = AdbMessage(command: .stls, arg0: AdbMessage.stlsVersion, arg1: 0)
        let bytes = msg.serialize()
        XCTAssertEqual(bytes.count, AdbMessage.headerSize)
        let parsed = AdbMessage(headerData: bytes)
        XCTAssertEqual(parsed?.command, .stls)
        XCTAssertEqual(parsed?.arg0, AdbMessage.stlsVersion)
    }

    func testAdbPairingProtocolAndCipherRoundtrip() throws {
        let header = AdbPairingPacketHeader(type: .spake2Msg, payloadLength: 32)
        let encodedHeader = header.serialize()
        XCTAssertEqual(encodedHeader.count, 6)
        XCTAssertEqual(AdbPairingPacketHeader(data: encodedHeader), header)

        let payload = Data("adb-public-key-sample scrcpy@ios".utf8)
        let info = AdbPeerInfo(type: .rsaPublicKey, payload: payload)
        let encodedInfo = info.serialize()
        XCTAssertEqual(encodedInfo.count, 8192)
        XCTAssertEqual(AdbPeerInfo(serialized: encodedInfo)?.payload, payload)

        let keyMaterial = Data(repeating: 0x3C, count: 32)
        let tx = AdbPairingCipher(spake2KeyMaterial: keyMaterial)
        let rx = AdbPairingCipher(spake2KeyMaterial: keyMaterial)
        let ct = try tx.encrypt(encodedInfo)
        let pt = try rx.decrypt(ct)
        XCTAssertEqual(pt, encodedInfo)
    }

    func testAuthRateLimiterLockoutAndReset() {
        let limiter = AdbAuthRateLimiter(maxAttempts: 2, lockoutWindowSeconds: 120)
        let k = "unit:192.168.0.2:41234"
        XCTAssertFalse(limiter.recordFailure(for: k))
        XCTAssertTrue(limiter.recordFailure(for: k))
        XCTAssertNotNil(limiter.remainingLockoutSeconds(for: k))
        limiter.reset(for: k)
        XCTAssertNil(limiter.remainingLockoutSeconds(for: k))
    }

    func testH264SpsZeroReorderPatch() {
        let spsNoVui = Data([0x67, 0x42, 0x00, 0x1F, 0xF4, 0xF2])
        let before = H264SpsLowLatencyPatcher.inspect(spsNalu: spsNoVui)
        XCTAssertEqual(before?.vuiPresent, false)

        let patched = H264SpsLowLatencyPatcher.ensureZeroReorderFrames(spsNalu: spsNoVui)
        let after = H264SpsLowLatencyPatcher.inspect(spsNalu: patched)
        XCTAssertEqual(after?.vuiPresent, true)
        XCTAssertEqual(after?.hadBitstreamRestriction, true)
        XCTAssertEqual(after?.originalMaxReorderFrames, 0)
    }

    func testTelemetryDoesNotDoubleCountDuplicateFrames() {
        let collector = StreamTelemetryCollector()
        let base: TimeInterval = 50.0
        for i in 1...60 {
            let ts = base + Double(i) / 60.0
            collector.recordPacketReceived(byteCount: 4000, now: ts)
            collector.recordFrameDecoded(decodeLatencyMs: 1.8)
            collector.recordUniqueFramePresented(sequenceId: UInt64(i))
            collector.recordUniqueFramePresented(sequenceId: UInt64(i))
        }
        collector.updateMeasuredDisplayRefreshHz(120.0)
        let snap = collector.flushWindow(now: base + 1.01)
        XCTAssertEqual(snap.totalPresentedFrames, 60)
        XCTAssertTrue(snap.isNotTrue120(requestedFps: 120))
    }

    func testTouchMapperAndPointerPool() {
        let bounds = CGRect(x: 0, y: 0, width: 400, height: 800)
        let video = CGSize(width: 1000, height: 1000)
        XCTAssertNil(TouchCoordinateMapper.mapPoint(CGPoint(x: 200, y: 40), in: bounds, videoSize: video, ignoreOutsideLetterbox: true))
        let clamped = TouchCoordinateMapper.mapPoint(CGPoint(x: 200, y: 40), in: bounds, videoSize: video, ignoreOutsideLetterbox: false)
        XCTAssertEqual(clamped?.y, 0)

        var pool = TouchPointerPool()
        let f0 = pool.acquire()
        let f1 = pool.acquire()
        XCTAssertEqual(f0, 0)
        XCTAssertEqual(f1, 1)
        pool.release(0)
        XCTAssertEqual(pool.acquire(), 0)
        XCTAssertEqual(pool.releaseAll(), [0, 1])
    }

    func testControlMessageResetVideoAndTouchFlags() {
        XCTAssertEqual(ScrcpyControlMessage.resetVideo.serialize(), Data([17]))
        let touch = ScrcpyControlMessage.injectTouchEvent(
            action: .down, pointerId: 0, x: 100, y: 200, screenWidth: 1080, screenHeight: 2400
        ).serialize()
        XCTAssertEqual(touch.count, 32)
        let btn = touch.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 24, as: UInt32.self).bigEndian }
        XCTAssertEqual(btn, 0)
    }
}
