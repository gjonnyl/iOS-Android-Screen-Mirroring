import XCTest
@testable import ScrcpyKit

final class CameraStreamRegressionTests: XCTestCase {
    func testParseListCameraSizesOutputStandardAndHighSpeed() {
        let output = """
        List of cameras:
            --camera-id=0    (back, 4096x3072, fps={30, 60}, zoom-range=[0.6, 10])
                - 3840x2160
                - 1920x1080
                - 1280x720
              High speed capture (--camera-high-speed):
                - 1920x1080 (fps={120, 240})
                - 1280x720 (fps={120, 240})
            --camera-id=1    (front, 3264x2448, fps={30})
                - 1920x1080
        """

        let cameras = CameraCapabilityProber.parseListCameraSizesOutput(output)
        XCTAssertEqual(cameras.count, 2)

        let back = cameras[0]
        XCTAssertEqual(back.id, "0")
        XCTAssertEqual(back.facing, .back)
        XCTAssertEqual(back.sensorWidth, 4096)
        XCTAssertEqual(back.sensorHeight, 3072)
        XCTAssertEqual(back.sensorAspectRatioString, "4:3 (4096×3072)")
        XCTAssertEqual(back.standardFpsOptions, [30, 60])
        XCTAssertEqual(back.zoomMin, 0.6)
        XCTAssertEqual(back.zoomMax, 10.0)
        XCTAssertEqual(back.standardSizes, ["3840x2160", "1920x1080", "1280x720"])
        XCTAssertTrue(back.supportsHighSpeed120)
        XCTAssertEqual(back.highSpeedEntries.count, 2)
        XCTAssertEqual(back.highSpeedEntries[0].size, "1920x1080")
        XCTAssertEqual(back.highSpeedEntries[0].fpsOptions, [120, 240])

        let front = cameras[1]
        XCTAssertEqual(front.id, "1")
        XCTAssertEqual(front.facing, .front)
        XCTAssertFalse(front.supportsAnyHighSpeed)
        XCTAssertNil(front.zoomMin)
    }

    func testParseDumpsysFlashAvailabilityHonestUnreported() {
        let dumpsys = """
        Camera "0" static metadata:
          android.flash.info.available (b0000): byte[1] [1]
        Camera "1" static metadata:
          android.flash.info.available (b0000): byte[1] [0]
        """
        let map = CameraCapabilityProber.parseDumpsysCameraFlashAvailability(dumpsys)
        XCTAssertEqual(map["0"], true)
        XCTAssertEqual(map["1"], false)
        XCTAssertNil(map["2"])
    }

    func testCameraServerCommandLineMutualExclusionsAndScreenIsolation() {
        var profile = CameraStreamProfile(
            cameraId: "0",
            cameraFacing: .back,
            cameraSize: "1920x1080",
            cameraAspectRatio: .ratio16x9,
            fallbackMaxSize: 1920,
            cameraFps: 120,
            cameraHighSpeed: true,
            codec: .h265,
            bitrateMbps: 24.0,
            micEnabled: true,
            initialTorchOn: true,
            initialZoom: 1.5,
            captureOrientation: .rot90
        )

        let explicitCmd = CameraServerCommandBuilder.buildCommandLine(
            profile: profile,
            scidHex: "a1b2c3d4",
            serverVersion: "4.1"
        )
        XCTAssertTrue(explicitCmd.contains("video_source=camera"))
        XCTAssertTrue(explicitCmd.contains("camera_id=0"))
        XCTAssertFalse(explicitCmd.contains("camera_facing="))
        XCTAssertTrue(explicitCmd.contains("camera_size=1920x1080"))
        XCTAssertFalse(explicitCmd.contains("camera_ar="))
        XCTAssertFalse(explicitCmd.contains("max_size="))
        XCTAssertTrue(explicitCmd.contains("camera_fps=120"))
        XCTAssertTrue(explicitCmd.contains("camera_high_speed=true"))
        XCTAssertTrue(explicitCmd.contains("audio_source=mic"))
        XCTAssertTrue(explicitCmd.contains("camera_torch=true"))
        XCTAssertTrue(explicitCmd.contains("camera_zoom=1.50"))
        XCTAssertTrue(explicitCmd.contains("capture_orientation=90"))

        // Zero screen-mirroring contamination
        XCTAssertFalse(explicitCmd.contains("stay_awake"))
        XCTAssertFalse(explicitCmd.contains("new_display"))
        XCTAssertFalse(explicitCmd.contains("flex_display"))
        XCTAssertFalse(explicitCmd.contains("show_touches"))

        // Switching to auto-size + facing mode
        profile.cameraId = nil
        profile.cameraFacing = .front
        profile.cameraSize = nil
        profile.cameraAspectRatio = .sensor
        profile.cameraHighSpeed = false
        profile.micEnabled = false

        let autoCmd = CameraServerCommandBuilder.buildCommandLine(
            profile: profile,
            scidHex: "b1c2d3e4",
            serverVersion: "4.1"
        )
        XCTAssertTrue(autoCmd.contains("camera_facing=front"))
        XCTAssertFalse(autoCmd.contains("camera_id="))
        XCTAssertTrue(autoCmd.contains("camera_ar=sensor"))
        XCTAssertTrue(autoCmd.contains("max_size=1920"))
        XCTAssertFalse(autoCmd.contains("camera_size="))
        XCTAssertTrue(autoCmd.contains("audio=false"))
    }

    func testCameraPresetAdaptsToProbedCapability() {
        let cam = AndroidCameraCapability(
            id: "0",
            facing: .back,
            sensorWidth: 4096,
            sensorHeight: 3072,
            standardFpsOptions: [30, 60],
            zoomMin: 0.6,
            zoomMax: 10.0,
            standardSizes: ["3840x2160", "1920x1080"],
            highSpeedEntries: [CameraHighSpeedEntry(size: "1920x1080", width: 1920, height: 1080, fpsOptions: [120, 240])],
            hasFlash: true
        )

        var profile = CameraStreamProfile()
        profile.applyCameraPreset(.highSpeed120, selectedCamera: cam)
        XCTAssertTrue(profile.cameraHighSpeed)
        XCTAssertEqual(profile.cameraSize, "1920x1080")
        XCTAssertEqual(profile.cameraFps, 120)

        profile.applyCameraPreset(.highQuality4k30, selectedCamera: cam)
        XCTAssertFalse(profile.cameraHighSpeed)
        XCTAssertEqual(profile.cameraSize, "3840x2160")
        XCTAssertEqual(profile.cameraFps, 30)
        XCTAssertEqual(profile.codec, .h265)
    }

    @MainActor
    func testUnauthorizedScreenOffPhotographyIsRefused() {
        let client = ScrcpyClient()
        client.videoSource = .camera
        client.setCameraScreenOffPhotography(true, explicitlyAuthorized: false)
        XCTAssertFalse(client.screenOffPhotographyState.isActive)
    }

    func testCumulativeVideoReceiveCountAcrossWindowsAndReset() throws {
        let collector = StreamTelemetryCollector()
        XCTAssertEqual(collector.totalReceivedFrames, 0)
        collector.recordPacketReceived(byteCount: 1000, now: 100)
        collector.recordPacketReceived(byteCount: 1000, now: 100.1)
        collector.recordFrameDecoded(decodeLatencyMs: 2)
        collector.recordUniqueFramePresented(sequenceId: 1, isGenerated: true, now: 100.2)
        collector.recordRepeatedVsyncTick()
        collector.recordAudioSyncSample(audioPtsUs: 10, bufferedMs: 20)
        collector.recordDecoderDrop()
        XCTAssertEqual(collector.totalReceivedFrames, 2)
        let first = collector.flushWindow(now: 101)
        XCTAssertEqual(first.totalReceivedFrames, 2)
        XCTAssertEqual(first.totalGeneratedFrames, 1)
        // An idle window must not fabricate additional received video frames.
        let idle = collector.flushWindow(now: 102)
        XCTAssertEqual(idle.receivedFps, 0)
        XCTAssertEqual(idle.totalReceivedFrames, 2)
        collector.recordPacketReceived(byteCount: 1000, now: 102.1)
        XCTAssertEqual(collector.totalReceivedFrames, 3)
        // Live total advances even while the 1Hz snapshot is unchanged.
        XCTAssertEqual(collector.flushWindow(now: 102.2).totalReceivedFrames, 2)
        let next = collector.flushWindow(now: 103)
        XCTAssertEqual(next.totalReceivedFrames, 3)
        let encoded = try JSONEncoder().encode(next)
        XCTAssertEqual(try JSONDecoder().decode(StreamTelemetrySnapshot.self, from: encoded), next)
        XCTAssertEqual(StreamTelemetrySnapshot.provenanceMap["totalReceivedFrames"], .directMeasured)
        collector.reset()
        XCTAssertEqual(collector.totalReceivedFrames, 0)
        XCTAssertEqual(collector.flushWindow(now: 104).totalReceivedFrames, 0)
        collector.recordPacketReceived(byteCount: 1000, now: 104.1)
        XCTAssertEqual(collector.flushWindow(now: 105).totalReceivedFrames, 1)
    }

    func testStreamTelemetryLastDisplayHzStartsAtZeroAndResetsCleanly() {
        let collector = StreamTelemetryCollector()
        collector.updateMeasuredDisplayRefreshHz(120.0)
        let first = collector.flushWindow(now: 100.0)
        XCTAssertEqual(first.displayRefreshHz, 120.0, accuracy: 0.01)

        collector.reset()
        collector.updateMeasuredDisplayRefreshHz(120.0)
        let afterReset = collector.flushWindow(now: 102.0)
        XCTAssertEqual(afterReset.displayRefreshHz, 120.0, accuracy: 0.01)
    }
}
