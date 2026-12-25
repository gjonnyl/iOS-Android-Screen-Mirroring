import Foundation
import Security
#if canImport(CoreImage) && canImport(UIKit)
import CoreImage
import UIKit
#endif

/// Implements Android 11–17 native Wireless Debugging QR Code pairing specification
/// per AOSP `packages/modules/adb/docs/dev/adb_wifi.md`:
///   `WIFI:T:ADB;S:<escaped_service_name>;P:<escaped_pairing_secret>;;`
///
/// Flow:
/// 1. iPhone generates a one-time short-lived `AdbQrPairingSession` (random service name + secure random secret)
///    and displays the QR code on screen.
/// 2. User opens Android Settings -> Developer Options -> Wireless Debugging -> "Pair device with QR code"
///    and scans the iPhone's QR code.
/// 3. Android starts `_adb-tls-pairing._tcp` advertising the EXACT `serviceName` from the QR code.
/// 4. iPhone's `AdbBonjourBrowser` matches `kind == .tlsPairing && serviceName == session.serviceName`,
///    freezes the resolved `(host, port)` snapshot, and completes standard TLS 1.3 + SPAKE2 pairing using `pairingSecret`.
public struct AdbQrPairingSession: Equatable, Sendable, CustomStringConvertible {
    public static let defaultTTLSeconds: TimeInterval = 120

    public let sessionId: UUID
    public let serviceName: String
    public let pairingSecret: String
    public let createdAt: Date
    public let expiresAt: Date

    /// Escaped AOSP QR payload string (`WIFI:T:ADB;S:...;P:...;;`)
    public var qrPayloadString: String {
        Self.encodeQrPayload(serviceName: serviceName, password: pairingSecret)
    }

    /// Redacted description: NEVER logs `pairingSecret`.
    public var description: String {
        "AdbQrPairingSession(id=\(sessionId.uuidString.prefix(8)), service=\(serviceName), secret=<redacted>, expiresAt=\(expiresAt))"
    }

    public init(
        sessionId: UUID = UUID(),
        serviceName: String,
        pairingSecret: String,
        createdAt: Date = Date(),
        ttlSeconds: TimeInterval = AdbQrPairingSession.defaultTTLSeconds
    ) {
        self.sessionId = sessionId
        self.serviceName = serviceName
        self.pairingSecret = pairingSecret
        self.createdAt = createdAt
        self.expiresAt = createdAt.addingTimeInterval(max(15, ttlSeconds))
    }

    /// Creates a fresh one-time QR pairing session using `SecRandomCopyBytes`.
    public static func generate(
        now: Date = Date(),
        ttlSeconds: TimeInterval = defaultTTLSeconds
    ) -> AdbQrPairingSession {
        let serviceSuffix = randomToken(length: 12, alphabet: "abcdefghijkmnpqrstuvwxyz23456789")
        let serviceName = "studio-\(serviceSuffix)" // Matches AOSP adb_wifi convention & DNS-SD 63-byte label limit
        let secret = randomToken(
            length: 22,
            alphabet: "ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789!@#$%^&*()-_"
        )
        return AdbQrPairingSession(
            serviceName: serviceName,
            pairingSecret: secret,
            createdAt: now,
            ttlSeconds: ttlSeconds
        )
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        now >= expiresAt
    }

    public func remainingSeconds(at now: Date = Date()) -> Int {
        max(0, Int(ceil(expiresAt.timeIntervalSince(now))))
    }

    /// Strictly checks whether a Bonjour-discovered service matches THIS exact one-time QR session.
    /// Rejects non-pairing services (`_adb-tls-connect._tcp`), expired sessions, or mismatched service names.
    public func matchesDiscoveredService(_ device: DiscoveredAdbDevice, now: Date = Date()) -> Bool {
        guard !isExpired(at: now) else { return false }
        guard device.kind == .tlsPairing else { return false }
        guard device.serviceName == serviceName else { return false }
        guard !device.host.isEmpty && device.port > 0 else { return false }
        return true
    }

    // MARK: - AOSP / ZXing QR Payload Escaping & Parsing

    /// Escapes special ZXing Wi-Fi URI characters: `\`, `;`, `,`, `:`, `"`
    public static func escapeField(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 4)
        for ch in raw {
            switch ch {
            case "\\", ";", ",", ":", "\"":
                out.append("\\")
                out.append(ch)
            default:
                out.append(ch)
            }
        }
        return out
    }

    /// Unescapes ZXing backslash-escaped field content.
    public static func unescapeField(_ escaped: String) -> String {
        var out = ""
        out.reserveCapacity(escaped.count)
        var idx = escaped.startIndex
        while idx < escaped.endIndex {
            let ch = escaped[idx]
            if ch == "\\" {
                let next = escaped.index(after: idx)
                if next < escaped.endIndex {
                    out.append(escaped[next])
                    idx = escaped.index(after: next)
                    continue
                }
            }
            out.append(ch)
            idx = escaped.index(after: idx)
        }
        return out
    }

    /// Formats `WIFI:T:ADB;S:<escapedService>;P:<escapedPassword>;;`
    public static func encodeQrPayload(serviceName: String, password: String) -> String {
        "WIFI:T:ADB;S:\(escapeField(serviceName));P:\(escapeField(password));;"
    }

    /// Parses and validates an AOSP `WIFI:T:ADB;S:...;P:...;;` payload (used in unit tests & validation).
    public static func parseQrPayload(_ payload: String) -> (serviceName: String, password: String)? {
        guard payload.hasPrefix("WIFI:"), payload.hasSuffix(";;") else { return nil }
        let body = String(payload.dropFirst(5).dropLast(2))

        // Split on unescaped ';'
        var tokens: [String] = []
        var current = ""
        var escaped = false
        for ch in body {
            if escaped {
                current.append("\\")
                current.append(ch)
                escaped = false
            } else if ch == "\\" {
                escaped = true
            } else if ch == ";" {
                tokens.append(current)
                current = ""
            } else {
                current.append(ch)
            }
        }
        if escaped { current.append("\\") }
        if !current.isEmpty { tokens.append(current) }

        var typeVal: String?
        var serviceVal: String?
        var passVal: String?

        for token in tokens {
            guard let colonIdx = token.firstIndex(of: ":") else { continue }
            let key = String(token[..<colonIdx])
            let rawVal = String(token[token.index(after: colonIdx)...])
            switch key {
            case "T": typeVal = unescapeField(rawVal)
            case "S": serviceVal = unescapeField(rawVal)
            case "P": passVal = unescapeField(rawVal)
            default: break
            }
        }

        guard typeVal == "ADB",
              let s = serviceVal, !s.isEmpty,
              let p = passVal, !p.isEmpty else {
            return nil
        }
        return (s, p)
    }

    private static func randomToken(length: Int, alphabet: String) -> String {
        let chars = Array(alphabet)
        var bytes = [UInt8](repeating: 0, count: length)
        let status = SecRandomCopyBytes(kSecRandomDefault, length, &bytes)
        if status != errSecSuccess {
            for i in 0..<length { bytes[i] = UInt8.random(in: 0...255) }
        }
        return String(bytes.map { chars[Int($0) % chars.count] })
    }
}

#if canImport(CoreImage) && canImport(UIKit)
/// Native zero-dependency QR code renderer using Apple's built-in `CIQRCodeGenerator`.
public enum AdbQrCodeImageRenderer {
    public static func renderUIImage(from payload: String, scale: CGFloat = 10.0) -> UIImage? {
        guard let data = payload.data(using: .utf8),
              let filter = CIFilter(name: "CIQRCodeGenerator") else {
            return nil
        }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let outputImage = filter.outputImage else { return nil }

        let transformed = outputImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: nil)
        guard let cgImage = context.createCGImage(transformed, from: transformed.extent) else {
            return nil
        }
        return UIImage(cgImage: cgImage)
    }
}
#endif
