import Foundation
import CryptoKit

/// Wire-exact AOSP Android 11+ ADB Wireless Pairing packet structures and AES-128-GCM framing.
/// Reference: AOSP system/core/adb/pairing_connection/include/adb/pairing/pairing_connection.h
/// & system/core/adb/pairing_auth/aes_128_gcm.cpp (Apache-2.0 specification).
public enum AdbPairingPacketType: UInt8, Sendable {
    case spake2Msg = 0
    case peerInfo  = 1
}

public struct AdbPairingPacketHeader: Sendable, Equatable {
    public static let currentVersion: UInt8 = 1
    public static let headerSize = 6
    public static let maxPayloadSize: UInt32 = 16384

    public let version: UInt8
    public let type: AdbPairingPacketType
    public let payloadLength: UInt32

    public init(version: UInt8 = AdbPairingPacketHeader.currentVersion, type: AdbPairingPacketType, payloadLength: UInt32) {
        self.version = version
        self.type = type
        self.payloadLength = payloadLength
    }

    public init?(data: Data) {
        guard data.count >= Self.headerSize else { return nil }
        let ver = data[data.startIndex]
        guard let type = AdbPairingPacketType(rawValue: data[data.startIndex + 1]) else { return nil }
        let len = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2, as: UInt32.self).bigEndian }
        guard len <= Self.maxPayloadSize else { return nil }
        self.version = ver
        self.type = type
        self.payloadLength = len
    }

    public func serialize() -> Data {
        var out = Data(capacity: Self.headerSize)
        out.append(version)
        out.append(type.rawValue)
        out.appendBigEndian(payloadLength)
        return out
    }
}

public enum AdbPeerInfoType: UInt8, Sendable {
    case rsaPublicKey = 0
    case deviceGuid   = 1
}

/// Fixed 8192-byte PeerInfo structure exchanged encrypted over AES-128-GCM after SPAKE2 completes.
public struct AdbPeerInfo: Sendable, Equatable {
    public static let totalSize = 8192
    public static let maxDataSize = 8191

    public let type: AdbPeerInfoType
    public let payload: Data

    public init(type: AdbPeerInfoType, payload: Data) {
        self.type = type
        self.payload = payload.prefix(Self.maxDataSize)
    }

    public init?(serialized: Data) {
        guard serialized.count == Self.totalSize else { return nil }
        guard let type = AdbPeerInfoType(rawValue: serialized[serialized.startIndex]) else { return nil }
        let body = serialized.subdata(in: 1..<Self.totalSize)
        if let zeroIdx = body.firstIndex(of: 0) {
            self.payload = body.subdata(in: 0..<zeroIdx)
        } else {
            self.payload = body
        }
        self.type = type
    }

    public func serialize() -> Data {
        var out = Data(count: Self.totalSize)
        out[0] = type.rawValue
        let count = min(payload.count, Self.maxDataSize)
        out.replaceSubrange(1..<(1 + count), with: payload.prefix(count))
        return out
    }
}

/// HKDF-SHA256 + AES-128-GCM pairing session cipher matching AOSP `adb/pairing_auth/aes_128_gcm.cpp`.
public final class AdbPairingCipher: @unchecked Sendable {
    private static let hkdfInfo = Data("adb pairing_auth aes-128-gcm key".utf8)

    private let symmetricKey: SymmetricKey
    private var encryptSequence: UInt64 = 0
    private var decryptSequence: UInt64 = 0
    private let lock = NSLock()

    public init(spake2KeyMaterial: Data) {
        let ikm = SymmetricKey(data: spake2KeyMaterial)
        self.symmetricKey = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: ikm,
            salt: Data(),
            info: Self.hkdfInfo,
            outputByteCount: 16 // AES-128
        )
    }

    public func encrypt(_ plaintext: Data) throws -> Data {
        let seq = lock.withLock { () -> UInt64 in
            let current = encryptSequence
            encryptSequence &+= 1
            return current
        }
        let nonce = try makeNonce(sequence: seq)
        let sealed = try AES.GCM.seal(plaintext, using: symmetricKey, nonce: nonce)
        var combined = Data(capacity: sealed.ciphertext.count + sealed.tag.count)
        combined.append(sealed.ciphertext)
        combined.append(sealed.tag)
        return combined
    }

    public func decrypt(_ ciphertextAndTag: Data) throws -> Data {
        guard ciphertextAndTag.count >= 16 else {
            throw AdbError.authenticationFailed
        }
        let seq = lock.withLock { () -> UInt64 in
            let current = decryptSequence
            decryptSequence &+= 1
            return current
        }
        let nonce = try makeNonce(sequence: seq)
        let split = ciphertextAndTag.count - 16
        let ct = ciphertextAndTag.prefix(split)
        let tag = ciphertextAndTag.suffix(16)
        let box = try AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag)
        return try AES.GCM.open(box, using: symmetricKey)
    }

    private func makeNonce(sequence: UInt64) throws -> AES.GCM.Nonce {
        var nonceBytes = Data(count: 12)
        var le = sequence.littleEndian
        withUnsafeBytes(of: &le) { raw in
            nonceBytes.replaceSubrange(0..<8, with: raw)
        }
        return try AES.GCM.Nonce(data: nonceBytes)
    }
}
