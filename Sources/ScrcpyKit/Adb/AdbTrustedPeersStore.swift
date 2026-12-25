import Foundation
import Security

/// Represents a paired/trusted Android device persisted in Apple Keychain.
///
/// IMPORTANT AOSP ARCHITECTURE DISTINCTION:
/// Android's wireless pairing server (`_adb-tls-pairing._tcp`) and ADB daemon (`adbd` on
/// `_adb-tls-connect._tcp`) are separate servers that each generate independent ephemeral
/// self-signed X.509 certificates. Therefore:
/// - `pairingCertSha256Hex`: audit fingerprint captured during Stage 1 SPAKE2 pairing.
/// - `lastConnectCertSha256Hex`: most recent `adbd` cert fingerprint observed during Stage 2 STLS.
/// - `strictPinnedConnectCertSha256Hex`: OPTIONAL explicit connect-port pin (nil by default;
///   NEVER populated from `pairingCertSha256Hex`).
public struct AdbTrustedPeer: Codable, Equatable, Sendable, Identifiable {
    public var id: String { deviceGuid.isEmpty ? lastKnownHost : deviceGuid }
    public let deviceGuid: String
    public var lastKnownHost: String
    public var pairingCertSha256Hex: String
    public var lastConnectCertSha256Hex: String?
    public var strictPinnedConnectCertSha256Hex: String?
    public var pairedAt: Date
    public var lastConnectedAt: Date?

    private enum CodingKeys: String, CodingKey {
        case deviceGuid
        case lastKnownHost
        case pairingCertSha256Hex
        case lastConnectCertSha256Hex
        case strictPinnedConnectCertSha256Hex
        case pairedAt
        case lastConnectedAt
        // Legacy v2.1.0 schema key (migrated safely into `pairingCertSha256Hex` without setting strict connect pin)
        case legacyPeerCertSha256Hex = "peerCertSha256Hex"
    }

    public init(
        deviceGuid: String,
        lastKnownHost: String,
        pairingCertSha256Hex: String,
        lastConnectCertSha256Hex: String? = nil,
        strictPinnedConnectCertSha256Hex: String? = nil,
        pairedAt: Date = Date(),
        lastConnectedAt: Date? = nil
    ) {
        self.deviceGuid = deviceGuid
        self.lastKnownHost = lastKnownHost
        self.pairingCertSha256Hex = pairingCertSha256Hex.lowercased()
        self.lastConnectCertSha256Hex = lastConnectCertSha256Hex?.lowercased()
        self.strictPinnedConnectCertSha256Hex = strictPinnedConnectCertSha256Hex?.lowercased()
        self.pairedAt = pairedAt
        self.lastConnectedAt = lastConnectedAt
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.deviceGuid = try c.decodeIfPresent(String.self, forKey: .deviceGuid) ?? ""
        self.lastKnownHost = try c.decodeIfPresent(String.self, forKey: .lastKnownHost) ?? ""
        let newPairing = try c.decodeIfPresent(String.self, forKey: .pairingCertSha256Hex)
        let legacyPeer = try c.decodeIfPresent(String.self, forKey: .legacyPeerCertSha256Hex)
        self.pairingCertSha256Hex = (newPairing ?? legacyPeer ?? "").lowercased()
        self.lastConnectCertSha256Hex = try c.decodeIfPresent(String.self, forKey: .lastConnectCertSha256Hex)?.lowercased()
        // CRITICAL MIGRATION: Legacy v2.1.0 stored the pairing server's ephemeral cert under `peerCertSha256Hex`.
        // Migrating it into `pairingCertSha256Hex` with `strictPinnedConnectCertSha256Hex = nil` ensures
        // already-paired devices connect immediately on v2.1.1 without requiring re-pairing!
        self.strictPinnedConnectCertSha256Hex = try c.decodeIfPresent(String.self, forKey: .strictPinnedConnectCertSha256Hex)?.lowercased()
        self.pairedAt = try c.decodeIfPresent(Date.self, forKey: .pairedAt) ?? Date()
        self.lastConnectedAt = try c.decodeIfPresent(Date.self, forKey: .lastConnectedAt)
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(deviceGuid, forKey: .deviceGuid)
        try c.encode(lastKnownHost, forKey: .lastKnownHost)
        try c.encode(pairingCertSha256Hex, forKey: .pairingCertSha256Hex)
        try c.encodeIfPresent(lastConnectCertSha256Hex, forKey: .lastConnectCertSha256Hex)
        try c.encodeIfPresent(strictPinnedConnectCertSha256Hex, forKey: .strictPinnedConnectCertSha256Hex)
        try c.encode(pairedAt, forKey: .pairedAt)
        try c.encodeIfPresent(lastConnectedAt, forKey: .lastConnectedAt)
    }

    /// Most relevant audit fingerprint for UI display (prefers observed connect cert, falls back to pairing cert).
    public var peerCertSha256Hex: String {
        if let conn = lastConnectCertSha256Hex, conn.count == 64 {
            return conn
        }
        return pairingCertSha256Hex
    }

    /// Returns 32-byte SHA-256 ONLY if the user explicitly enabled strict connect-port pinning.
    /// NEVER returns the pairing server's ephemeral certificate digest.
    public var strictPinnedConnectCertSha256Bytes: Data? {
        guard let strict = strictPinnedConnectCertSha256Hex else { return nil }
        return Self.decodeHex(strict)
    }

    /// Redacted short fingerprint for safe UI/log display (never exposes raw keys or pairing secrets).
    public var shortFingerprintDisplay: String {
        let source = peerCertSha256Hex
        guard !source.isEmpty else { return "已认证" }
        let prefix = source.uppercased().prefix(12)
        return stride(from: 0, to: prefix.count, by: 2).map { idx -> String in
            let s = prefix.index(prefix.startIndex, offsetBy: idx)
            let e = prefix.index(s, offsetBy: min(2, prefix.count - idx))
            return String(prefix[s..<e])
        }.joined(separator: ":")
    }

    public static func decodeHex(_ hex: String) -> Data? {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count == 64 else { return nil }
        var out = Data(capacity: 32)
        var idx = clean.startIndex
        for _ in 0..<32 {
            let next = clean.index(idx, offsetBy: 2)
            guard let byte = UInt8(clean[idx..<next], radix: 16) else { return nil }
            out.append(byte)
            idx = next
        }
        return out
    }
}

/// Persists trusted paired Android peers and X.509 audit records in Apple Keychain.
/// Supports in-memory test mode (`useKeychain: false`) for headless unit tests.
public final class AdbTrustedPeersStore: @unchecked Sendable {
    public static let shared = AdbTrustedPeersStore()

    private static let service = "com.scrcpy.ios.adb.trusted_peers"
    private static let account = "pinned_peers_v1"

    private let lock = NSLock()
    private let useKeychain: Bool
    private var peers: [AdbTrustedPeer] = []

    public init(useKeychain: Bool = true) {
        self.useKeychain = useKeychain
        if useKeychain {
            self.peers = loadFromKeychain()
        }
    }

    public func allPeers() -> [AdbTrustedPeer] {
        lock.withLock { peers }
    }

    /// Records a device that passed Stage 1 SPAKE2 + TLS 1.3 wireless pairing (`_adb-tls-pairing._tcp`).
    /// Stores the pairing server's ephemeral cert fingerprint for audit ONLY (does NOT strictly pin connect port).
    public func recordPairedPeer(deviceGuid: String, host: String, pairingCertSha256Hex: String) {
        let normalized = pairingCertSha256Hex.lowercased()
        guard normalized.count == 64 else { return }

        lock.withLock {
            if let idx = matchingIndexLocked(deviceGuid: deviceGuid, host: host) {
                var existing = peers[idx]
                existing.lastKnownHost = host
                existing.pairingCertSha256Hex = normalized
                existing.pairedAt = Date()
                // Clear any stale strict connect pin after re-pairing
                existing.strictPinnedConnectCertSha256Hex = nil
                peers[idx] = AdbTrustedPeer(
                    deviceGuid: deviceGuid.isEmpty ? existing.deviceGuid : deviceGuid,
                    lastKnownHost: existing.lastKnownHost,
                    pairingCertSha256Hex: existing.pairingCertSha256Hex,
                    lastConnectCertSha256Hex: existing.lastConnectCertSha256Hex,
                    strictPinnedConnectCertSha256Hex: nil,
                    pairedAt: existing.pairedAt,
                    lastConnectedAt: existing.lastConnectedAt
                )
            } else {
                peers.append(AdbTrustedPeer(
                    deviceGuid: deviceGuid,
                    lastKnownHost: host,
                    pairingCertSha256Hex: normalized
                ))
            }
            if useKeychain { saveToKeychainLocked() }
        }
    }

    /// Records the observed ephemeral `adbd` X.509 certificate SHA-256 after Stage 2 STLS + CNXN succeeds.
    public func recordConnectObservation(deviceGuid: String, host: String, connectCertSha256Hex: String) {
        let normalized = connectCertSha256Hex.lowercased()
        guard normalized.count == 64 else { return }

        lock.withLock {
            if let idx = matchingIndexLocked(deviceGuid: deviceGuid, host: host) {
                let existing = peers[idx]
                peers[idx] = AdbTrustedPeer(
                    deviceGuid: deviceGuid.isEmpty ? existing.deviceGuid : deviceGuid,
                    lastKnownHost: host,
                    pairingCertSha256Hex: existing.pairingCertSha256Hex,
                    lastConnectCertSha256Hex: normalized,
                    strictPinnedConnectCertSha256Hex: existing.strictPinnedConnectCertSha256Hex,
                    pairedAt: existing.pairedAt,
                    lastConnectedAt: Date()
                )
            } else {
                peers.append(AdbTrustedPeer(
                    deviceGuid: deviceGuid,
                    lastKnownHost: host,
                    pairingCertSha256Hex: "",
                    lastConnectCertSha256Hex: normalized,
                    strictPinnedConnectCertSha256Hex: nil,
                    pairedAt: Date(),
                    lastConnectedAt: Date()
                ))
            }
            if useKeychain { saveToKeychainLocked() }
        }
    }

    /// Explicitly sets or clears a strict connect-port certificate SHA-256 pin (advanced opt-in only).
    public func setStrictConnectPin(deviceGuid: String, host: String, connectCertSha256Hex: String?) {
        let normalized = connectCertSha256Hex?.lowercased()
        if let normalized, normalized.count != 64 { return }

        lock.withLock {
            if let idx = matchingIndexLocked(deviceGuid: deviceGuid, host: host) {
                let existing = peers[idx]
                peers[idx] = AdbTrustedPeer(
                    deviceGuid: deviceGuid.isEmpty ? existing.deviceGuid : deviceGuid,
                    lastKnownHost: host,
                    pairingCertSha256Hex: existing.pairingCertSha256Hex,
                    lastConnectCertSha256Hex: existing.lastConnectCertSha256Hex,
                    strictPinnedConnectCertSha256Hex: normalized,
                    pairedAt: existing.pairedAt,
                    lastConnectedAt: existing.lastConnectedAt
                )
            } else if let normalized {
                peers.append(AdbTrustedPeer(
                    deviceGuid: deviceGuid,
                    lastKnownHost: host,
                    pairingCertSha256Hex: "",
                    lastConnectCertSha256Hex: normalized,
                    strictPinnedConnectCertSha256Hex: normalized
                ))
            }
            if useKeychain { saveToKeychainLocked() }
        }
    }

    /// Backwards-compatible helper forwarding to `recordPairedPeer` (never creates a bogus strict connect pin).
    public func pinPeer(deviceGuid: String, host: String, certSha256Hex: String) {
        recordPairedPeer(deviceGuid: deviceGuid, host: host, pairingCertSha256Hex: certSha256Hex)
    }

    public func trustedPeer(forDeviceGuid guid: String?, host: String) -> AdbTrustedPeer? {
        lock.withLock {
            if let guid, !guid.isEmpty, let match = peers.first(where: { $0.deviceGuid == guid }) {
                return match
            }
            return peers.first(where: { $0.lastKnownHost == host })
        }
    }

    /// Backwards-compatible alias for `trustedPeer(forDeviceGuid:host:)`.
    public func pinnedPeer(forDeviceGuid guid: String?, host: String) -> AdbTrustedPeer? {
        trustedPeer(forDeviceGuid: guid, host: host)
    }

    public func removePeer(id: String) {
        lock.withLock {
            peers.removeAll { $0.id == id }
            if useKeychain { saveToKeychainLocked() }
        }
    }

    public func removeAll() {
        lock.withLock {
            peers.removeAll()
            if useKeychain { deleteFromKeychainLocked() }
        }
    }

    private func matchingIndexLocked(deviceGuid: String, host: String) -> Int? {
        if !deviceGuid.isEmpty, let idx = peers.firstIndex(where: { $0.deviceGuid == deviceGuid }) {
            return idx
        }
        return peers.firstIndex(where: { $0.lastKnownHost == host })
    }

    private func loadFromKeychain() -> [AdbTrustedPeer] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data,
              let decoded = try? JSONDecoder().decode([AdbTrustedPeer].self, from: data) else {
            return []
        }
        return decoded
    }

    private func saveToKeychainLocked() {
        guard let data = try? JSONEncoder().encode(peers) else { return }
        deleteFromKeychainLocked()
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        SecItemAdd(attrs as CFDictionary, nil)
    }

    private func deleteFromKeychainLocked() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.service,
            kSecAttrAccount as String: Self.account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
