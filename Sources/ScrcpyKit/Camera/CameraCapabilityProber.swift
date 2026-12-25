import Foundation

/// Pure parser + live authenticated ADB capability enumerator for `scrcpy-server 4.1` cameras.
/// Parses exact `LogUtils.java` `list_camera_sizes=true` output (ID, facing, sensor resolution & aspect ratio,
/// standard FPS set, zoom range, standard sizes, high-speed sizes + FPS sets) and enriches flash support
/// via best-effort read-only `dumpsys media.camera` inspection.
public enum CameraCapabilityProber {
    // MARK: - Pure Parsers (Unit-Tested Without Device)

    /// Parses stdout of `com.genymobile.scrcpy.Server <ver> list_camera_sizes=true`.
    public static func parseListCameraSizesOutput(_ output: String) -> [AndroidCameraCapability] {
        var cameras: [AndroidCameraCapability] = []

        var currentId: String?
        var currentFacing: ScrcpyCameraFacing = .back
        var currentSensorW: Int = 0
        var currentSensorH: Int = 0
        var currentStdFps: [Int] = []
        var currentZoomMin: Double?
        var currentZoomMax: Double?
        var currentStdSizes: [String] = []
        var currentHighSpeed: [CameraHighSpeedEntry] = []
        var inHighSpeedSection = false

        func flushCurrent() {
            guard let cid = currentId else { return }
            cameras.append(AndroidCameraCapability(
                id: cid,
                facing: currentFacing,
                sensorWidth: currentSensorW,
                sensorHeight: currentSensorH,
                standardFpsOptions: currentStdFps,
                zoomMin: currentZoomMin,
                zoomMax: currentZoomMax,
                standardSizes: currentStdSizes,
                highSpeedEntries: currentHighSpeed,
                hasFlash: nil
            ))
            currentId = nil
            currentFacing = .back
            currentSensorW = 0
            currentSensorH = 0
            currentStdFps = []
            currentZoomMin = nil
            currentZoomMax = nil
            currentStdSizes = []
            currentHighSpeed = []
            inHighSpeedSection = false
        }

        let lines = output.components(separatedBy: .newlines)
        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            // Header line: `--camera-id=0    (back, 4096x3072, fps={30, 60}, zoom-range=[0.6, 10])`
            if line.contains("--camera-id=") {
                flushCurrent()
                if let parsedHeader = parseCameraHeaderLine(line) {
                    currentId = parsedHeader.id
                    currentFacing = parsedHeader.facing
                    currentSensorW = parsedHeader.sensorW
                    currentSensorH = parsedHeader.sensorH
                    currentStdFps = parsedHeader.fps
                    currentZoomMin = parsedHeader.zoomMin
                    currentZoomMax = parsedHeader.zoomMax
                    inHighSpeedSection = false
                }
                continue
            }

            guard currentId != nil else { continue }

            let lower = line.lowercased()
            if lower.contains("high speed capture") || lower.contains("--camera-high-speed") {
                inHighSpeedSection = true
                continue
            }

            // Size bullet line: `- 1920x1080` or `- 1920x1080 (fps={120, 240})`
            if line.hasPrefix("-") {
                let body = line.dropFirst().trimmingCharacters(in: .whitespaces)
                if let (sizeStr, w, h) = extractFirstResolution(from: body) {
                    if inHighSpeedSection {
                        let hsFps = extractFpsBraceList(from: body)
                        currentHighSpeed.append(CameraHighSpeedEntry(
                            size: sizeStr,
                            width: w,
                            height: h,
                            fpsOptions: hsFps
                        ))
                    } else if !currentStdSizes.contains(sizeStr) {
                        currentStdSizes.append(sizeStr)
                    }
                }
            }
        }

        flushCurrent()
        return cameras
    }

    /// Best-effort read-only parser for `dumpsys media.camera` flash availability (`android.flash.info.available`).
    /// Never fabricates entries: only returns IDs explicitly found in dumpsys output.
    public static func parseDumpsysCameraFlashAvailability(_ output: String) -> [String: Bool] {
        var result: [String: Bool] = [:]
        var activeCameraId: String?

        for rawLine in output.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty { continue }

            // Matches common Android 11-17 dumpsys media.camera headers:
            //   Camera "0" static metadata:
            //   Device 0 is closed, ...
            //   Camera ID: 0
            if let quotedRange = line.range(of: #"Camera\s+"([^"]+)""#, options: .regularExpression) {
                let segment = String(line[quotedRange])
                let parts = segment.split(separator: "\"")
                if parts.count >= 2 {
                    activeCameraId = String(parts[1])
                }
                continue
            }
            if let idRange = line.range(of: #"Camera\s+ID:\s*([A-Za-z0-9_.-]+)"#, options: [.regularExpression, .caseInsensitive]) {
                let segment = String(line[idRange])
                if let val = segment.split(separator: ":").last?.trimmingCharacters(in: .whitespaces) {
                    activeCameraId = val
                }
                continue
            }

            if let cid = activeCameraId, line.lowercased().contains("flash.info.available") {
                let lower = line.lowercased()
                // AOSP includes the field's element count (byte[1]) before its value.
                // Match only an explicit terminal value, never the type/count token.
                if lower.range(of: #"(?:^|[\s:=])(?:\[1\]|true)\s*$"#, options: .regularExpression) != nil
                    || lower.hasSuffix("available (1)") {
                    result[cid] = true
                } else if lower.range(of: #"(?:^|[\s:=])(?:\[0\]|false)\s*$"#, options: .regularExpression) != nil
                    || lower.hasSuffix("available (0)") {
                    result[cid] = false
                }
            }
        }

        return result
    }

    /// Merges dumpsys flash capability map into parsed camera list.
    public static func mergeFlashCapabilities(
        _ cameras: [AndroidCameraCapability],
        flashMap: [String: Bool]
    ) -> [AndroidCameraCapability] {
        cameras.map { cam in
            var copy = cam
            if let reported = flashMap[cam.id] {
                copy.hasFlash = reported
            }
            return copy
        }
    }

    // MARK: - Live Authenticated ADB Enumeration

    /// Connects over authenticated ADB (Keychain RSA-2048 + STLS), ensures `scrcpy-server.jar` is present,
    /// runs `list_camera_sizes=true` + read-only `dumpsys media.camera` flash probe, and disconnects cleanly.
    public static func probeCameras(
        host: String,
        port: UInt16,
        expectedDeviceGuid: String?,
        isUserConfirmedDevice: Bool,
        serverAsset: ScrcpyServerAsset
    ) async throws -> CameraDeviceDiscoveryCache {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedHost.isEmpty, port > 0 else {
            throw AdbError.connectionFailed("请先选择或填写安卓设备的局域网 IP 和无线调试连接端口后再探测镜头。")
        }

        let conn = AdbConnection(
            host: trimmedHost,
            port: port,
            expectedDeviceGuid: expectedDeviceGuid,
            isUserConfirmedDevice: isUserConfirmedDevice
        )
        defer { conn.disconnect() }

        try await conn.connect()

        // Ensure verified scrcpy-server.jar is pushed to /data/local/tmp/scrcpy-server.jar
        let sync = AdbSyncService(connection: conn)
        try await sync.pushFile(data: serverAsset.data, remotePath: "/data/local/tmp/scrcpy-server.jar")

        let serial = (try? await conn.executeShell("getprop ro.serialno", timeoutSeconds: 3.0)) ?? ""
        let deviceKey = serial.isEmpty ? (expectedDeviceGuid ?? trimmedHost) : serial

        let listCmd = "CLASSPATH=/data/local/tmp/scrcpy-server.jar app_process / com.genymobile.scrcpy.Server \(serverAsset.version) list_camera_sizes=true 2>&1"
        let listOut = try await conn.executeShell(listCmd, timeoutSeconds: 10.0)
        var parsed = parseListCameraSizesOutput(listOut)

        guard !parsed.isEmpty else {
            let snippet = String(listOut.trimmingCharacters(in: .whitespacesAndNewlines).prefix(320))
            throw AdbError.connectionFailed("未从安卓端枚举到可用摄像头（scrcpy-server 输出：\(snippet.isEmpty ? "空" : snippet)）")
        }

        // Best-effort read-only flash capability probe from dumpsys media.camera (never fails enumeration)
        let dumpsysOut = (try? await conn.executeShell(
            "dumpsys media.camera | grep -E 'Camera \"|Camera ID:|flash\\.info\\.available' | head -n 160",
            timeoutSeconds: 4.0
        )) ?? ""
        let flashMap = parseDumpsysCameraFlashAvailability(dumpsysOut)
        parsed = mergeFlashCapabilities(parsed, flashMap: flashMap)

        return CameraDeviceDiscoveryCache(
            deviceKey: deviceKey,
            probedAt: Date(),
            cameras: parsed,
            flashProbedFromDumpsys: !flashMap.isEmpty,
            serverVersionUsed: serverAsset.version
        )
    }

    // MARK: - Internal Regex / String Helpers

    private struct ParsedHeader {
        let id: String
        let facing: ScrcpyCameraFacing
        let sensorW: Int
        let sensorH: Int
        let fps: [Int]
        let zoomMin: Double?
        let zoomMax: Double?
    }

    private static func parseCameraHeaderLine(_ line: String) -> ParsedHeader? {
        guard let idRange = line.range(of: "--camera-id=") else { return nil }
        let afterId = line[idRange.upperBound...]
        let idToken = afterId.prefix { !$0.isWhitespace && $0 != "(" }
        let cameraId = String(idToken)
        guard !cameraId.isEmpty else { return nil }

        // Extract contents inside outer `(...)`
        let inner: String
        if let openIdx = line.firstIndex(of: "("), let closeIdx = line.lastIndex(of: ")"), openIdx < closeIdx {
            inner = String(line[line.index(after: openIdx)..<closeIdx])
        } else {
            inner = ""
        }

        let lowerInner = inner.lowercased()
        let facing: ScrcpyCameraFacing
        if lowerInner.contains("front") {
            facing = .front
        } else if lowerInner.contains("external") {
            facing = .external
        } else {
            facing = .back
        }

        let (_, sensorW, sensorH) = extractFirstResolution(from: inner) ?? ("", 0, 0)
        let fpsList = extractFpsBraceList(from: inner)
        let (zMin, zMax) = extractZoomRange(from: inner)

        return ParsedHeader(
            id: cameraId,
            facing: facing,
            sensorW: sensorW,
            sensorH: sensorH,
            fps: fpsList,
            zoomMin: zMin,
            zoomMax: zMax
        )
    }

    private static func extractFirstResolution(from text: String) -> (String, Int, Int)? {
        guard let range = text.range(of: #"\b([0-9]{2,5})x([0-9]{2,5})\b"#, options: .regularExpression) else {
            return nil
        }
        let match = String(text[range])
        let parts = match.split(separator: "x")
        guard parts.count == 2, let w = Int(parts[0]), let h = Int(parts[1]), w > 0, h > 0 else {
            return nil
        }
        return (match, w, h)
    }

    private static func extractFpsBraceList(from text: String) -> [Int] {
        guard let range = text.range(of: #"fps=[\{\[]([^}\]]+)[\}\]]"#, options: .regularExpression) else {
            return []
        }
        let matched = String(text[range])
        guard let openIdx = matched.firstIndex(where: { $0 == "{" || $0 == "[" }) else { return [] }
        let closeIdx = matched.lastIndex(where: { $0 == "}" || $0 == "]" }) ?? matched.endIndex
        let body = matched[matched.index(after: openIdx)..<closeIdx]
        var values: [Int] = []
        for token in body.split(separator: ",") {
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            if let v = Int(trimmed), v > 0, !values.contains(v) {
                values.append(v)
            }
        }
        return values.sorted()
    }

    private static func extractZoomRange(from text: String) -> (Double?, Double?) {
        guard let range = text.range(of: #"zoom-range=\[([^\]]+)\]"#, options: .regularExpression) else {
            return (nil, nil)
        }
        let matched = String(text[range])
        guard let openIdx = matched.firstIndex(of: "["), let closeIdx = matched.lastIndex(of: "]") else {
            return (nil, nil)
        }
        let body = matched[matched.index(after: openIdx)..<closeIdx]
        let parts = body.split(separator: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        guard parts.count == 2, let lo = Double(parts[0]), let hi = Double(parts[1]) else {
            return (nil, nil)
        }
        return (lo, hi)
    }
}
