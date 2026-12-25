import XCTest
@testable import ScrcpyKit

@MainActor
final class PairingAndQrRegressionTests: XCTestCase {

    /// Regression Test #1: Reproduces screenshot bug (UI discovered 42943 while stale request hung on 38677).
    /// Verifies switching endpoint cancels 38677, discards any late result from 38677, and pairs strictly with 42943.
    func testEndpointMismatch42943CancelsStale38677() async {
        final class Tracker: @unchecked Sendable {
            let lock = NSLock()
            var requestedPorts: [UInt16] = []
            var cancelledPorts: [UInt16] = []
        }
        let tracker = Tracker()

        let controller = AdbPairingController { snapshot, onPhase in
            tracker.lock.withLock { tracker.requestedPorts.append(snapshot.port) }
            onPhase(.connectingTcp)

            if snapshot.port == 38677 {
                // Simulate hung stale port 38677 waiting until cancelled
                do {
                    try await Task.sleep(nanoseconds: 5_000_000_000)
                } catch {
                    tracker.lock.withLock { tracker.cancelledPorts.append(38677) }
                    return .failure(.cancelled)
                }
                return .failure(.timeout(phase: .connectingTcp, seconds: 5))
            }

            // Fresh port 42943 succeeds immediately
            onPhase(.spake2Exchange)
            return .success(AdbPairSuccessInfo(
                deviceGuid: "adb-10AF8K0ULF002EX-test",
                peerCertSha256Hex: String(repeating: "a", count: 64),
                host: snapshot.host,
                pairingPort: snapshot.port,
                mode: snapshot.mode,
                summary: "配对通过"
            ))
        }

        // 1. Start stale pairing on 38677
        controller.startSixDigitPairing(host: "192.168.1.13", portText: "38677", code: "111222")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.activeSnapshot?.port, 38677)
        XCTAssertTrue(controller.state.isBusy)

        // 2. User taps "填入配对" for newly discovered 42943 -> MUST cancel stale 38677 immediately
        controller.prepareForEndpointSwitch()
        XCTAssertFalse(controller.state.isBusy)

        // 3. User starts pairing with 42943
        controller.startSixDigitPairing(host: "192.168.1.13", portText: "42943", code: "798283")
        try? await Task.sleep(nanoseconds: 120_000_000)

        let (requested, cancelled) = tracker.lock.withLock { (tracker.requestedPorts, tracker.cancelledPorts) }
        XCTAssertEqual(requested, [38677, 42943])
        XCTAssertTrue(cancelled.contains(38677))

        if case .paired(let info) = controller.state {
            XCTAssertEqual(info.pairingPort, 42943)
            XCTAssertEqual(info.host, "192.168.1.13")
        } else {
            XCTFail("Expected .paired on 42943, got \(controller.state)")
        }
    }

    /// Regression Test #2: Attempting to pair with a known `_adb-tls-connect._tcp` port MUST be rejected.
    func testRejectsConnectPortForPairing() {
        let controller = AdbPairingController()
        let discovered = [
            DiscoveredAdbDevice(serviceName: "adb-iqoo-connect", kind: .tlsConnect, host: "192.168.1.13", port: 40123)
        ]
        controller.startSixDigitPairing(
            host: "192.168.1.13",
            portText: "40123",
            code: "798283",
            discoveredDevices: discovered
        )
        XCTAssertEqual(controller.state, .failed(.wrongServiceKind))
    }

    /// Regression Test #3: Post-pairing resolver strictly returns `_adb-tls-connect._tcp` dynamic port, NEVER pairing port.
    func testPostPairingResolvesDynamicConnectPortOnly() {
        let pairedInfo = AdbPairSuccessInfo(
            deviceGuid: "10AF8K0ULF002EX",
            peerCertSha256Hex: String(repeating: "b", count: 64),
            host: "192.168.1.13",
            pairingPort: 42943,
            mode: .sixDigitCode,
            summary: "ok"
        )
        let devices = [
            DiscoveredAdbDevice(serviceName: "adb-10AF8K0ULF002EX-pair", kind: .tlsPairing, host: "192.168.1.13", port: 42943),
            DiscoveredAdbDevice(serviceName: "adb-10AF8K0ULF002EX-conn", kind: .tlsConnect, host: "192.168.1.13", port: 41899)
        ]

        let resolved = AdbPairingController.resolveConnectEndpoint(afterPairing: pairedInfo, discoveredDevices: devices)
        XCTAssertEqual(resolved?.kind, .tlsConnect)
        XCTAssertEqual(resolved?.port, 41899)
        XCTAssertNotEqual(resolved?.port, 42943)

        // When only pairing service exists, must return nil (never fall back to pairing port!)
        let pairingOnly = [devices[0]]
        XCTAssertNil(AdbPairingController.resolveConnectEndpoint(afterPairing: pairedInfo, discoveredDevices: pairingOnly))
    }

    /// Regression Test #4: Cancel, timeout, invalid code, and restart flow cleanly reset state without hanging.
    func testCancelTimeoutAndRestartRecovery() async {
        let controller = AdbPairingController { snapshot, _ in
            if snapshot.secret == "000000" {
                return .failure(.invalidCodeOrSecret("配对码错误"))
            }
            if snapshot.secret == "999999" {
                return .failure(.timeout(phase: .tlsHandshake, seconds: 5))
            }
            return .success(AdbPairSuccessInfo(
                deviceGuid: "guid-ok",
                peerCertSha256Hex: String(repeating: "c", count: 64),
                host: snapshot.host,
                pairingPort: snapshot.port,
                mode: snapshot.mode,
                summary: "ok"
            ))
        }

        // Invalid code
        controller.startSixDigitPairing(host: "192.168.1.13", portText: "42943", code: "000000")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.state, .failed(.invalidCodeOrSecret("配对码错误")))
        XCTAssertFalse(controller.state.isBusy)

        // Timeout
        controller.startSixDigitPairing(host: "192.168.1.13", portText: "42943", code: "999999")
        try? await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(controller.state, .failed(.timeout(phase: .tlsHandshake, seconds: 5)))
        XCTAssertFalse(controller.state.isBusy)

        // Restart cleanly succeeds
        controller.startSixDigitPairing(host: "192.168.1.13", portText: "42943", code: "123456")
        try? await Task.sleep(nanoseconds: 50_000_000)
        if case .paired(let info) = controller.state {
            XCTAssertEqual(info.deviceGuid, "guid-ok")
        } else {
            XCTFail("Expected clean recovery to .paired")
        }
    }

    /// Regression Test #5: AOSP `WIFI:T:ADB;S:...;P:...;;` QR escaping, exact Bonjour matching, mismatch & expiry rejection.
    func testQrPayloadEscapingMatchingAndExpiry() async {
        // Test special characters escaping per ZXing / AOSP adb_wifi.md
        let specialService = "studio-a;b:c\\d,e\"f"
        let specialSecret = "p\\;:,\"!123"
        let encoded = AdbQrPairingSession.encodeQrPayload(serviceName: specialService, password: specialSecret)
        XCTAssertTrue(encoded.hasPrefix("WIFI:T:ADB;S:"))
        XCTAssertTrue(encoded.hasSuffix(";;"))
        let parsed = AdbQrPairingSession.parseQrPayload(encoded)
        XCTAssertEqual(parsed?.serviceName, specialService)
        XCTAssertEqual(parsed?.password, specialSecret)

        // Test exact mDNS matching vs mismatch vs wrong kind vs expired
        let now = Date()
        let session = AdbQrPairingSession(
            serviceName: "studio-exact123",
            pairingSecret: "secret-should-not-leak",
            createdAt: now,
            ttlSeconds: 60
        )
        XCTAssertFalse(session.description.contains("secret-should-not-leak"))

        let wrongName = DiscoveredAdbDevice(serviceName: "studio-other999", kind: .tlsPairing, host: "192.168.1.13", port: 42943)
        let wrongKind = DiscoveredAdbDevice(serviceName: "studio-exact123", kind: .tlsConnect, host: "192.168.1.13", port: 41899)
        let exactMatch = DiscoveredAdbDevice(serviceName: "studio-exact123", kind: .tlsPairing, host: "192.168.1.13", port: 42943)

        XCTAssertFalse(session.matchesDiscoveredService(wrongName, now: now))
        XCTAssertFalse(session.matchesDiscoveredService(wrongKind, now: now))
        XCTAssertTrue(session.matchesDiscoveredService(exactMatch, now: now))
        // Expired session must NOT match even exact service!
        XCTAssertFalse(session.matchesDiscoveredService(exactMatch, now: now.addingTimeInterval(61)))

        // End-to-end controller QR auto-match triggers ONLY for exact match and consumes one-time session
        let qrController = AdbPairingController { snapshot, _ in
            XCTAssertEqual(snapshot.mode, .qrCode)
            XCTAssertEqual(snapshot.port, 42943)
            return .success(AdbPairSuccessInfo(
                deviceGuid: "qr-iqoo-guid",
                peerCertSha256Hex: String(repeating: "d", count: 64),
                host: snapshot.host,
                pairingPort: snapshot.port,
                mode: .qrCode,
                summary: "QR配对通过"
            ))
        }
        qrController.startQrPairingSession(ttlSeconds: 60)
        guard let activeQr = qrController.qrSession else {
            XCTFail("QR session must be active")
            return
        }

        // Mismatched service must keep awaitingQrScan
        qrController.handleDiscoveredDevicesForQr([wrongName])
        if case .awaitingQrScan = qrController.state {} else {
            XCTFail("Mismatched service should not trigger pairing")
        }

        // Exact service triggers pairing & consumes QR secret
        let liveMatch = DiscoveredAdbDevice(serviceName: activeQr.serviceName, kind: .tlsPairing, host: "192.168.1.13", port: 42943)
        qrController.handleDiscoveredDevicesForQr([liveMatch])
        try? await Task.sleep(nanoseconds: 80_000_000)
        XCTAssertNil(qrController.qrSession, "One-time QR secret must be cleared once matched")
        if case .paired(let info) = qrController.state {
            XCTAssertEqual(info.mode, .qrCode)
            XCTAssertEqual(info.pairingPort, 42943)
        } else {
            XCTFail("Expected .paired after exact QR Bonjour match, got \(qrController.state)")
        }
    }

    /// Regression Test #6: Trusted peer store separates ephemeral pairing cert from STLS connect cert,
    /// cleanly migrates legacy v2.1.0 Keychain entries without blocking connect, and redacts secrets.
    func testTrustedPeersStoreMigrationAndEphemeralConnectSeparation() throws {
        let store = AdbTrustedPeersStore(useKeychain: false)
        let pairingFp = String(repeating: "e", count: 64)
        let adbdConnectFp = String(repeating: "1", count: 64)

        // Stage 1 pairing records pairing server's ephemeral cert for audit ONLY — MUST NOT strictly pin STLS connect port!
        store.recordPairedPeer(deviceGuid: "iqoo-guid-1", host: "192.168.1.13", pairingCertSha256Hex: pairingFp)
        let afterPair = store.trustedPeer(forDeviceGuid: "iqoo-guid-1", host: "192.168.1.99")
        XCTAssertEqual(afterPair?.pairingCertSha256Hex, pairingFp)
        XCTAssertNil(afterPair?.strictPinnedConnectCertSha256Bytes, "Pairing server ephemeral cert must NEVER strictly pin adbd connect port")

        // Stage 2 STLS connect observes a DIFFERENT ephemeral adbd cert and records it cleanly
        store.recordConnectObservation(deviceGuid: "iqoo-guid-1", host: "192.168.1.13", connectCertSha256Hex: adbdConnectFp)
        let afterConnect = store.trustedPeer(forDeviceGuid: "iqoo-guid-1", host: "192.168.1.13")
        XCTAssertEqual(afterConnect?.pairingCertSha256Hex, pairingFp)
        XCTAssertEqual(afterConnect?.lastConnectCertSha256Hex, adbdConnectFp)
        XCTAssertNil(afterConnect?.strictPinnedConnectCertSha256Bytes)

        // Optional explicit strict connect pin still produces 32-byte digest when explicitly requested
        store.setStrictConnectPin(deviceGuid: "iqoo-guid-1", host: "192.168.1.13", connectCertSha256Hex: adbdConnectFp)
        XCTAssertEqual(store.trustedPeer(forDeviceGuid: "iqoo-guid-1", host: "192.168.1.13")?.strictPinnedConnectCertSha256Bytes?.count, 32)

        // Legacy v2.1.0 Keychain payload (`peerCertSha256Hex`) MUST migrate to pairingCertSha256Hex with nil strict connect pin
        let legacyJson = """
        [{"deviceGuid":"10AF8K0ULF002EX","lastKnownHost":"192.168.1.13","peerCertSha256Hex":"\(pairingFp)","pairedAt":0}]
        """
        let migrated = try JSONDecoder().decode([AdbTrustedPeer].self, from: Data(legacyJson.utf8))
        XCTAssertEqual(migrated.count, 1)
        XCTAssertEqual(migrated[0].pairingCertSha256Hex, pairingFp)
        XCTAssertNil(migrated[0].strictPinnedConnectCertSha256Bytes, "Migrated v2.1.0 Keychain record must not block connect with stale pairing cert pin")

        let snap = AdbPairingRequestSnapshot(mode: .sixDigitCode, host: "192.168.1.13", port: 42943, secret: "798283")
        XCTAssertFalse(snap.description.contains("798283"))

        store.removeAll()
        XCTAssertTrue(store.allPeers().isEmpty)
    }
}
