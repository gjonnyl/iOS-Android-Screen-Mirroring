import XCTest
import CoreGraphics
@testable import ScrcpyKit

final class V22FeatureRegressionTests: XCTestCase {

    /// Requirement ①: Real Android screen state parsing, wm size/density parsing, and safe restore guard
    /// (NEVER overwrites a setting that the user manually changed on Android after an unexpected disconnect).
    func testAndroidScreenStateAndRestoreGuard() {
        XCTAssertEqual(
            AndroidSystemStateParser.parsePhysicalScreenState(from: "Display Power: state=OFF\n  mWakefulness=Awake"),
            .off
        )
        XCTAssertEqual(
            AndroidSystemStateParser.parsePhysicalScreenState(from: "Display Power: state=ON\n  mWakefulness=Awake"),
            .on
        )
        XCTAssertEqual(
            AndroidSystemStateParser.parsePhysicalScreenState(from: "Display Power: state=DOZE\n  mWakefulness=Dozing"),
            .doze
        )

        let wmSize = AndroidSystemStateParser.parseWmSize("Physical size: 1260x2800\nOverride size: 1080x2340")
        XCTAssertEqual(wmSize.physical, "1260x2800")
        XCTAssertEqual(wmSize.override, "1080x2340")

        let wmDensity = AndroidSystemStateParser.parseWmDensity("Physical density: 480\nOverride density: 320")
        XCTAssertEqual(wmDensity.physical, "480")
        XCTAssertEqual(wmDensity.override, "320")

        // Only restore when Android still holds our applied value; protect subsequent user manual edits!
        XCTAssertTrue(AndroidSystemStateParser.shouldRestoreSetting(currentValue: "1080x2340", appliedValue: "1080x2340"))
        XCTAssertFalse(AndroidSystemStateParser.shouldRestoreSetting(currentValue: "1200x2600", appliedValue: "1080x2340"))

        let store = PendingDeviceRestoreStore(usePersistence: false)
        var rec = PendingDeviceRestoreRecord(deviceKey: "IQOO-SERIAL-001")
        rec.originalStayOnWhilePluggedIn = "0"
        rec.appliedStayOnWhilePluggedIn = "7"
        rec.pendingRestorePhysicalScreenOn = true
        store.upsert(rec)
        XCTAssertTrue(store.record(for: "IQOO-SERIAL-001")?.hasAnyPendingRestore == true)

        rec.appliedStayOnWhilePluggedIn = nil
        rec.pendingRestorePhysicalScreenOn = false
        store.upsert(rec)
        XCTAssertNil(store.record(for: "IQOO-SERIAL-001"), "Empty pending record must auto-clean")
    }

    /// Requirement ② & ④: Static screen low FPS is NEVER flagged as <120 anomaly;
    /// generated FPS, real decoded FPS, repeated VSync ticks & sanitized CSV/JSON export stay strictly separated.
    func testTelemetryStaticGuardProvenanceAndSanitizedExport() throws {
        let collector = StreamTelemetryCollector()
        let base: TimeInterval = 200.0
        for i in 1...5 {
            collector.recordPacketReceived(byteCount: 2048, ptsUs: UInt64(i * 200_000), now: base + Double(i) * 0.2)
            collector.recordFrameDecoded(decodeLatencyMs: 2.0)
            collector.recordUniqueFramePresented(sequenceId: UInt64(i * 2), isGenerated: false, renderLatencyMs: 1.2, now: base + Double(i) * 0.2)
        }
        for _ in 0..<115 {
            collector.recordRepeatedVsyncTick()
        }
        collector.updateMeasuredDisplayRefreshHz(120.0)
        let snap = collector.flushWindow(now: base + 1.05)

        XCTAssertTrue(snap.isLikelyStaticScreen, "5 FPS with 0 drops must be classified as static power-saving screen")
        XCTAssertFalse(snap.isNotTrue120(requestedFps: 120), "Static low FPS must NEVER trigger <120FPS anomaly warning")
        XCTAssertEqual(snap.repeatedVsyncFrames, 115)
        XCTAssertNil(snap.sourceCaptureFps, "Unavailable source capture FPS must remain nil (never fabricated)")
        XCTAssertNil(snap.encoderOutputFps, "Unavailable encoder output FPS must remain nil (never fabricated)")

        // Test separated generated FPS counting
        collector.reset()
        for i in 1...60 {
            let t = base + 10.0 + Double(i) / 60.0
            collector.recordPacketReceived(byteCount: 4000, ptsUs: UInt64(i * 16_666), now: t)
            collector.recordFrameDecoded(decodeLatencyMs: 2.1)
            collector.recordUniqueFramePresented(sequenceId: UInt64(i * 2 - 1), isGenerated: true, renderLatencyMs: 1.5, now: t - 0.008)
            collector.recordUniqueFramePresented(sequenceId: UInt64(i * 2), isGenerated: false, renderLatencyMs: 1.1, now: t)
        }
        collector.updateMeasuredDisplayRefreshHz(120.0)
        let interpSnap = collector.flushWindow(now: base + 11.02)
        XCTAssertEqual(interpSnap.totalGeneratedFrames, 60)
        XCTAssertEqual(interpSnap.totalPresentedFrames, 120)
        XCTAssertGreaterThan(interpSnap.generatedFps, 50.0)

        // Test sanitized CSV/JSON export redacts IPs and QR secrets
        let logger = TelemetryDiagnosticsLogger()
        logger.recordConnectionError("Failed to reach 192.168.1.13 WIFI:T:ADB;S:studio-1;P:secret123;;")
        logger.append(
            snapshot: interpSnap,
            videoWidth: 1080,
            videoHeight: 2400,
            codec: "h265",
            renderBackend: "videoToolboxMetal",
            activePreset: "极致画质流畅",
            activeInterpolationBackend: "Metal 光流补帧（回退）",
            activeAspectScheme: "默认等比（不改安卓屏）",
            thermalState: "正常",
            audioBufferedMs: 36.0
        )
        let jsonData = try logger.generateJSONData(scope: .last10s)
        let jsonStr = String(data: jsonData, encoding: .utf8) ?? ""
        XCTAssertFalse(jsonStr.contains("192.168.1.13"), "LAN IP must be redacted in diagnostics JSON")
        XCTAssertFalse(jsonStr.contains("secret123"), "QR secret must NEVER appear in diagnostics JSON")

        let csv = logger.generateCSV(scope: .last10s)
        XCTAssertTrue(csv.contains("generated_fps"))
        XCTAssertTrue(csv.contains("repeated_vsync"))
    }

    /// Requirement ③ & ⑧: Unified VideoViewportTransform (fit / fill / custom aspect without stretching),
    /// aligned resolution calculator, Scheme B scrcpy 4.1 virtual display args, and Game Mode gestures.
    func testUnifiedViewportTransformAspectSchemesAndGameGestures() async {
        let viewBounds = CGRect(x: 0, y: 0, width: 393, height: 852)
        let safeRect = CGRect(x: 0, y: 59, width: 393, height: 759)
        let videoSize = CGSize(width: 1260, height: 2800)

        let fit = VideoViewportTransform.compute(
            viewBounds: viewBounds,
            safeAreaInsets: safeRect,
            videoSize: videoSize,
            framingMode: .aspectFit,
            respectSafeArea: true
        )
        XCTAssertNotNil(fit)
        // Verify zero stretching in aspectFit
        let fitVideoAspect = videoSize.width / videoSize.height
        let fitRenderedAspect = fit!.renderedVideoRect.width / fit!.renderedVideoRect.height
        XCTAssertEqual(fitVideoAspect, fitRenderedAspect, accuracy: 0.01)

        // Verify aspectFill also preserves exact aspect ratio (crops via UV, NEVER stretches!)
        let fill = VideoViewportTransform.compute(
            viewBounds: viewBounds,
            safeAreaInsets: safeRect,
            videoSize: videoSize,
            framingMode: .aspectFill,
            respectSafeArea: true
        )
        XCTAssertNotNil(fill)
        let fillRenderedAspect = fill!.renderedVideoRect.width / fill!.renderedVideoRect.height
        XCTAssertEqual(fitVideoAspect, fillRenderedAspect, accuracy: 0.01)
        XCTAssertLessThanOrEqual(fill!.uvWidth, 1.0)
        XCTAssertLessThanOrEqual(fill!.uvHeight, 1.0)

        // Aligned resolution calculator produces 16-pixel aligned dimensions
        let aligned = DisplayResolutionCalculator.computeAlignedTargetSize(
            viewportSize: CGSize(width: 393, height: 852),
            maxLongEdge: 1920,
            alignment: 16
        )
        XCTAssertEqual(aligned.width % 16, 0)
        XCTAssertEqual(aligned.height % 16, 0)

        // Scheme B virtual display command line on scrcpy-server 4.1 MUST NOT emit v5.2-only flags (`vd_desktop_mode`)
        await MainActor.run {
            let client = ScrcpyClient(videoCodec: .h264, maxSize: 1920, bitRate: 14_000_000, maxFps: 120)
            client.stayAwake = false
            client.aspectManager.scheme = .independentVirtualDisplay
            let cmd = client.buildServerCommandLine(scidHex: "11223344", resolvedVersion: "4.1")
            XCTAssertTrue(cmd.contains("new_display="))
            XCTAssertTrue(cmd.contains("flex_display=true"))
            XCTAssertTrue(cmd.contains("stay_awake=false"))
            XCTAssertFalse(cmd.contains("vd_desktop_mode"), "scrcpy-server 4.1 does not support vd_desktop_mode")
        }

        // Game Mode palm rejection & swipe-down Back gesture
        var gameCfg = GameGestureConfig(isGameModeEnabled: true, swipeDownBackEnabled: true, palmRejectionMarginPt: 10)
        XCTAssertTrue(gameCfg.shouldRejectAsAccidentalEdgeTouch(CGPoint(x: 4, y: 62), in: safeRect))
        XCTAssertFalse(gameCfg.shouldRejectAsAccidentalEdgeTouch(CGPoint(x: 196, y: 400), in: safeRect))
        XCTAssertTrue(gameCfg.qualifiesAsSwipeDownBack(
            startPoint: CGPoint(x: 20, y: 220),
            currentPoint: CGPoint(x: 25, y: 290),
            in: safeRect
        ))
        gameCfg.swipeDownBackEnabled = false
        XCTAssertFalse(gameCfg.qualifiesAsSwipeDownBack(
            startPoint: CGPoint(x: 20, y: 220),
            currentPoint: CGPoint(x: 25, y: 290),
            in: safeRect
        ))
    }

    /// Requirement ⑤, ⑦ & ⑨: Esports preset enforces interpolation OFF, FLAG_SECURE detection works cleanly,
    /// and benchmark bottleneck analyzer attributes low display Hz vs static screen honestly.
    func testDualPresetsPrivacyDetectionAndBenchmarkAnalyzer() {
        var profile = ConnectionProfile()
        var esportsParams = PerformancePresetParameters.defaultEsports
        esportsParams.interpolationMode = .appleVTLowLatency // Even if attempted, Esports forces OFF!
        profile.applyDualPreset(.esportsUltraLowLatency, params: esportsParams)
        XCTAssertEqual(profile.interpolationMode, .off)
        XCTAssertEqual(profile.codec, .h264)

        let protectedOut = "mCurrentFocus=Window{abc u0 com.bank.app/com.bank.LoginActivity}\n  flags=FLAG_SECURE"
        let status = PrivacyAndAuthorizationManager.parseProtectedStatus(from: protectedOut)
        XCTAssertTrue(status.isProtected)

        let normalOut = "mCurrentFocus=Window{def u0 com.example.game/com.example.MainActivity}\n  flags=FLAG_LAYOUT_IN_SCREEN"
        let normalStatus = PrivacyAndAuthorizationManager.parseProtectedStatus(from: normalOut)
        XCTAssertFalse(normalStatus.isProtected)

        let cap60Summary = TelemetryWindowSummary(
            scopeName: "10秒",
            sampleCount: 10,
            avgReceivedFps: 118,
            avgDecodedFps: 118,
            avgGeneratedFps: 0,
            avgPresentedFps: 60,
            avgDisplayRefreshHz: 60,
            totalRepeatedVsyncFrames: 0,
            avgBitrateMbps: 14,
            p50FrameIntervalMs: 16.6,
            p95FrameIntervalMs: 17.2,
            p99FrameIntervalMs: 18.0,
            avgDecodeP95Ms: 2.1,
            avgRenderP95Ms: 1.5,
            avgRttMs: 5.0,
            avgRttJitterMs: 1.0,
            avgTouchDispatchP95Ms: 0.4,
            totalDecoderDrops: 0,
            totalSupersededDrops: 0,
            totalNetworkDrops: 0,
            connectionErrorCount: 0
        )
        let diag = BenchmarkBottleneckAnalyzer.analyze(
            config: BenchmarkCaseConfiguration.standardComparisonMatrix[3],
            summary: cap60Summary,
            peakThermalState: "正常"
        )
        XCTAssertTrue(diag.findings.contains(where: { $0.contains("刷新率") }))
    }
}
