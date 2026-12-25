import Foundation
import Security
import CryptoKit

/// Manages RSA-2048 ADB identity keys securely in Apple Keychain,
/// including automatic migration from legacy plaintext files, revocation,
/// Android RSAPublicKey formatting, and self-signed X.509 v3 DER certificate generation for STLS/TLS 1.3.
public final class AdbCrypto: @unchecked Sendable {
    public static let shared = AdbCrypto()

    private static let keychainService = "com.scrcpy.ios.adb.identity"
    private static let keychainAccount = "adb_rsa2048_private_der_v1"

    private let lock = NSLock()
    private var privateKey: SecKey?
    private var privateKeyDER: Data?
    private var publicKeyData: Data?
    private var cachedAdbPublicKeyString: String?
    private var cachedSelfSignedCertDER: Data?
    private let useKeychain: Bool

    public init(useKeychain: Bool = true) {
        self.useKeychain = useKeychain
        loadOrGenerateKey()
    }

    /// SHA-256 fingerprint of the current ADB public key for user verification
    public var keyFingerprintSHA256: String {
        lock.lock()
        let pub = publicKeyData
        lock.unlock()
        guard let pub else { return "未生成" }
        let digest = SHA256.hash(data: pub)
        return digest.prefix(8).map { String(format: "%02X", $0) }.joined(separator: ":")
    }

    /// Revokes the persisted Keychain key and generates a brand-new RSA-2048 identity.
    /// Previously authorized Android devices will require re-confirmation.
    @discardableResult
    public func revokeAndRegenerateKey() -> Bool {
        lock.lock()
        defer { lock.unlock() }

        if useKeychain {
            deleteFromKeychain()
        }
        removeLegacyPlaintextKeyFile()

        privateKey = nil
        privateKeyDER = nil
        publicKeyData = nil
        cachedAdbPublicKeyString = nil
        cachedSelfSignedCertDER = nil

        return generateAndPersistKeyLocked()
    }

    /// Returns PKCS#1 DER bytes of the RSA-2048 private key (for TLS 1.3 client cert bridge)
    public func getPrivateKeyPKCS1DER() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        return privateKeyDER
    }

    /// Returns a self-signed X.509 v3 DER certificate bound to this ADB RSA-2048 key (for Android 11+ STLS / Wireless Pairing)
    public func getSelfSignedCertificateDER() -> Data? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = cachedSelfSignedCertDER {
            return cached
        }
        guard let priv = privateKey, let pubPKCS1 = publicKeyData else { return nil }
        guard let cert = buildSelfSignedX509DER(privateKey: priv, publicKeyPKCS1DER: pubPKCS1) else {
            return nil
        }
        cachedSelfSignedCertDER = cert
        return cert
    }

    private func loadOrGenerateKey() {
        lock.lock()
        defer { lock.unlock() }

        let importAttrs: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass as String: kSecAttrKeyClassPrivate,
            kSecAttrKeySizeInBits as String: 2048
        ]

        // 1. Primary path: load from Keychain
        if useKeychain, let derData = readFromKeychain() {
            var error: Unmanaged<CFError>?
            if let key = SecKeyCreateWithData(derData as CFData, importAttrs as CFDictionary, &error) {
                self.privateKey = key
                self.privateKeyDER = derData
                extractPublicKeyLocked()
                removeLegacyPlaintextKeyFile()
                return
            }
        }

        // 2. Migrate from legacy plaintext file if present, then remove plaintext file
        if let legacyURL = legacyKeyFileURL(),
           let legacyDER = try? Data(contentsOf: legacyURL) {
            var error: Unmanaged<CFError>?
            if let key = SecKeyCreateWithData(legacyDER as CFData, importAttrs as CFDictionary, &error) {
                self.privateKey = key
                self.privateKeyDER = legacyDER
                extractPublicKeyLocked()
                if useKeychain, saveToKeychain(legacyDER) {
                    removeLegacyPlaintextKeyFile()
                }
                return
            }
        }

        // 3. Generate fresh RSA-2048 key
        _ = generateAndPersistKeyLocked()
    }

    private func generateAndPersistKeyLocked() -> Bool {
        let attributes: [String: Any] = [
            kSecAttrKeyType as String: kSecAttrKeyTypeRSA,
            kSecAttrKeySizeInBits as String: 2048,
            kSecAttrIsPermanent as String: false
        ]

        var error: Unmanaged<CFError>?
        guard let newKey = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            return false
        }
        self.privateKey = newKey

        if let der = SecKeyCopyExternalRepresentation(newKey, &error) as Data? {
            self.privateKeyDER = der
            if useKeychain {
                _ = saveToKeychain(der)
            }
        }
        extractPublicKeyLocked()
        return true
    }

    private func extractPublicKeyLocked() {
        guard let priv = privateKey,
              let pub = SecKeyCopyPublicKey(priv) else { return }
        var error: Unmanaged<CFError>?
        if let data = SecKeyCopyExternalRepresentation(pub, &error) as Data? {
            self.publicKeyData = data
            self.cachedAdbPublicKeyString = generateAndroidPublicKeyString(derData: data)
            self.cachedSelfSignedCertDER = nil
        }
    }

    // MARK: - Keychain Helpers

    private func readFromKeychain() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data else {
            return nil
        }
        return data
    }

    @discardableResult
    private func saveToKeychain(_ data: Data) -> Bool {
        deleteFromKeychain()
        let attrs: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount,
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        ]
        let status = SecItemAdd(attrs as CFDictionary, nil)
        return status == errSecSuccess
    }

    private func deleteFromKeychain() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount
        ]
        SecItemDelete(query as CFDictionary)
    }

    private func legacyKeyFileURL() -> URL? {
        let fm = FileManager.default
        guard let appSupport = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            return nil
        }
        return appSupport
            .appendingPathComponent("com.scrcpy.ios", isDirectory: true)
            .appendingPathComponent("adbkey.der")
    }

    private func removeLegacyPlaintextKeyFile() {
        guard let url = legacyKeyFileURL(), FileManager.default.fileExists(atPath: url.path) else { return }
        try? FileManager.default.removeItem(at: url)
    }

    // MARK: - ADB RSA Signing & Public Key Formatting

    /// Sign the 20-byte ADB token using RSA-2048 PKCS#1 v1.5 with SHA1 digest
    public func sign(token: Data) -> Data? {
        lock.lock()
        let priv = privateKey
        lock.unlock()
        guard let priv else { return nil }

        var error: Unmanaged<CFError>?
        let algorithm: SecKeyAlgorithm = .rsaSignatureDigestPKCS1v15SHA1

        guard SecKeyIsAlgorithmSupported(priv, .sign, algorithm) else {
            return nil
        }

        guard let signature = SecKeyCreateSignature(priv, algorithm, token as CFData, &error) as Data? else {
            return nil
        }
        return signature
    }

    /// Formats the RSA public key into Android ADB public key string format:
    /// `<base64_encoded_RSAPublicKey> scrcpy@ios\0`
    public func getAdbPublicKeyPayload() -> Data {
        lock.lock()
        let cached = cachedAdbPublicKeyString
        lock.unlock()
        if let cached, let data = (cached + "\0").data(using: .utf8) {
            return data
        }
        return "scrcpy@ios\0".data(using: .utf8)!
    }

    private func generateAndroidPublicKeyString(derData: Data) -> String? {
        guard derData.count > 10, derData[0] == 0x30 else { return nil }

        var offset = 1
        if derData[offset] == 0x82 {
            offset += 3
        } else if derData[offset] == 0x81 {
            offset += 2
        } else {
            offset += 1
        }

        // Modulus
        guard offset < derData.count, derData[offset] == 0x02 else { return nil }
        offset += 1
        var modLen = 0
        if derData[offset] == 0x82 {
            guard offset + 2 < derData.count else { return nil }
            modLen = (Int(derData[offset + 1]) << 8) | Int(derData[offset + 2])
            offset += 3
        } else if derData[offset] == 0x81 {
            guard offset + 1 < derData.count else { return nil }
            modLen = Int(derData[offset + 1])
            offset += 2
        } else {
            modLen = Int(derData[offset])
            offset += 1
        }

        guard offset + modLen <= derData.count else { return nil }
        var modBytes = derData.subdata(in: offset..<(offset + modLen))
        offset += modLen
        if modBytes.first == 0x00 {
            modBytes = Data(modBytes.dropFirst())
        }
        guard modBytes.count == 256 else { return nil }

        // Exponent
        guard offset + 1 < derData.count, derData[offset] == 0x02 else { return nil }
        offset += 1
        let expLen = Int(derData[offset])
        offset += 1
        guard offset + expLen <= derData.count else { return nil }
        let expBytes = derData.subdata(in: offset..<(offset + expLen))
        var exp: UInt32 = 0
        for b in expBytes {
            exp = (exp << 8) | UInt32(b)
        }

        // Modulus in little-endian order
        let modLE = Data(modBytes.reversed())

        // Compute n0inv = -1 / N[0] mod 2^32
        let n0 = modLE.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
        var x: UInt32 = 1
        for _ in 0..<5 {
            x = x &* (2 &- n0 &* x)
        }
        let n0inv = 0 &- x

        // Compute rr = (2^2048)^2 mod N
        let rrLE = computeRR(modulusLE: modLE)

        // Construct 524-byte RSAPublicKey binary struct
        var structData = Data(capacity: 524)
        structData.appendLittleEndian(UInt32(64)) // 2048 / 32
        structData.appendLittleEndian(n0inv)
        structData.append(modLE)
        structData.append(rrLE)
        structData.appendLittleEndian(exp)

        let b64 = structData.base64EncodedString()
        return "\(b64) scrcpy@ios"
    }

    private func computeRR(modulusLE: Data) -> Data {
        var nWords = [UInt32](repeating: 0, count: 65)
        for i in 0..<64 {
            let offset = i * 4
            let w = UInt32(modulusLE[offset]) |
                    (UInt32(modulusLE[offset + 1]) << 8) |
                    (UInt32(modulusLE[offset + 2]) << 16) |
                    (UInt32(modulusLE[offset + 3]) << 24)
            nWords[i] = w
        }

        var xWords = [UInt32](repeating: 0, count: 65)
        var borrow: Int64 = 0
        for i in 0..<64 {
            let diff = 0 - Int64(nWords[i]) - borrow
            if diff < 0 {
                xWords[i] = UInt32(diff + 0x1_0000_0000)
                borrow = 1
            } else {
                xWords[i] = UInt32(diff)
                borrow = 0
            }
        }

        for _ in 0..<2048 {
            var carry: UInt32 = 0
            for i in 0..<65 {
                let nextCarry = xWords[i] >> 31
                xWords[i] = (xWords[i] << 1) | carry
                carry = nextCarry
            }

            var isGte = false
            if xWords[64] > 0 {
                isGte = true
            } else {
                isGte = true
                for i in (0..<64).reversed() {
                    if xWords[i] > nWords[i] { isGte = true; break }
                    if xWords[i] < nWords[i] { isGte = false; break }
                }
            }

            if isGte {
                var b: Int64 = 0
                for i in 0..<64 {
                    let diff = Int64(xWords[i]) - Int64(nWords[i]) - b
                    if diff < 0 {
                        xWords[i] = UInt32(diff + 0x1_0000_0000)
                        b = 1
                    } else {
                        xWords[i] = UInt32(diff)
                        b = 0
                    }
                }
                xWords[64] = 0
            }
        }

        var rrData = Data(capacity: 256)
        for i in 0..<64 {
            rrData.appendLittleEndian(xWords[i])
        }
        return rrData
    }

    // MARK: - Pure Swift Self-Signed X.509 v3 DER Builder (for Android 11+ ADB TLS)

    private func buildSelfSignedX509DER(privateKey: SecKey, publicKeyPKCS1DER: Data) -> Data? {
        // OID sha256WithRSAEncryption: 1.2.840.113549.1.1.11
        let sigAlgId = derSequence([
            derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x0B]),
            Data([0x05, 0x00]) // NULL
        ])

        // OID rsaEncryption: 1.2.840.113549.1.1.1
        let rsaAlgId = derSequence([
            derOID([0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01]),
            Data([0x05, 0x00])
        ])

        // SubjectPublicKeyInfo
        let spki = derSequence([
            rsaAlgId,
            derBitString(publicKeyPKCS1DER)
        ])

        // Subject / Issuer matching AOSP x509_generator.cpp: C=US, O=Android, CN=Adb
        let cAttr = derSequence([
            derOID([0x55, 0x04, 0x06]), // countryName 2.5.4.6
            derPrintableString("US")
        ])
        let oAttr = derSequence([
            derOID([0x55, 0x04, 0x0A]), // organizationName 2.5.4.10
            derUTF8String("Android")
        ])
        let cnAttr = derSequence([
            derOID([0x55, 0x04, 0x03]), // commonName 2.5.4.3
            derUTF8String("Adb")
        ])
        let name = derSequence([derSet([cAttr]), derSet([oAttr]), derSet([cnAttr])])

        // Version [0] EXPLICIT INTEGER v3 (2)
        let version = derExplicitTag(0, content: derInteger(Data([0x02])))
        // Random positive 8-byte serial number
        var serialBytes = [UInt8](repeating: 0, count: 8)
        _ = SecRandomCopyBytes(kSecRandomDefault, serialBytes.count, &serialBytes)
        serialBytes[0] &= 0x7F
        if serialBytes[0] == 0 { serialBytes[0] = 0x01 }
        let serial = derInteger(Data(serialBytes))

        // Validity: 2024-01-01 to 2049-12-31 (UTCTime)
        let validity = derSequence([
            derUTCTime("240101000000Z"),
            derUTCTime("491231235959Z")
        ])

        // X.509 v3 Extensions matching AOSP x509_generator.cpp:
        // 1) BasicConstraints (OID 2.5.29.19): critical = TRUE, SEQUENCE { BOOLEAN TRUE (cA) }
        let basicConstraintsVal = derSequence([Data([0x01, 0x01, 0xFF])])
        let basicConstraintsExt = derSequence([
            derOID([0x55, 0x1D, 0x13]),
            Data([0x01, 0x01, 0xFF]), // critical = TRUE
            derOctetString(basicConstraintsVal)
        ])

        // 2) KeyUsage (OID 2.5.29.15): critical = TRUE, digitalSignature(0) | keyCertSign(5) | cRLSign(6) = 0x86 (1 unused bit)
        let keyUsageBits = Data([0x03, 0x02, 0x01, 0x86])
        let keyUsageExt = derSequence([
            derOID([0x55, 0x1D, 0x0F]),
            Data([0x01, 0x01, 0xFF]), // critical = TRUE
            derOctetString(keyUsageBits)
        ])

        let extensions = derExplicitTag(3, content: derSequence([basicConstraintsExt, keyUsageExt]))

        let tbsCertificate = derSequence([
            version,
            serial,
            sigAlgId,
            name,
            validity,
            name,
            spki,
            extensions
        ])

        var error: Unmanaged<CFError>?
        guard let signature = SecKeyCreateSignature(
            privateKey,
            .rsaSignatureMessagePKCS1v15SHA256,
            tbsCertificate as CFData,
            &error
        ) as Data? else {
            return nil
        }

        return derSequence([
            tbsCertificate,
            sigAlgId,
            derBitString(signature)
        ])
    }

    private func derLength(_ length: Int) -> Data {
        if length < 0x80 {
            return Data([UInt8(length)])
        } else if length <= 0xFF {
            return Data([0x81, UInt8(length)])
        } else {
            return Data([0x82, UInt8((length >> 8) & 0xFF), UInt8(length & 0xFF)])
        }
    }

    private func derTLV(tag: UInt8, content: Data) -> Data {
        var out = Data()
        out.append(tag)
        out.append(derLength(content.count))
        out.append(content)
        return out
    }

    private func derSequence(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return derTLV(tag: 0x30, content: body)
    }

    private func derSet(_ items: [Data]) -> Data {
        var body = Data()
        for item in items { body.append(item) }
        return derTLV(tag: 0x31, content: body)
    }

    private func derExplicitTag(_ tagNum: UInt8, content: Data) -> Data {
        derTLV(tag: 0xA0 | tagNum, content: content)
    }

    private func derOID(_ bytes: [UInt8]) -> Data {
        derTLV(tag: 0x06, content: Data(bytes))
    }

    private func derInteger(_ bytes: Data) -> Data {
        var content = bytes
        if let first = content.first, (first & 0x80) != 0 {
            content.insert(0x00, at: 0)
        }
        return derTLV(tag: 0x02, content: content)
    }

    private func derBitString(_ bytes: Data) -> Data {
        var content = Data([0x00]) // 0 unused bits
        content.append(bytes)
        return derTLV(tag: 0x03, content: content)
    }

    private func derUTF8String(_ str: String) -> Data {
        derTLV(tag: 0x0C, content: Data(str.utf8))
    }

    private func derPrintableString(_ str: String) -> Data {
        derTLV(tag: 0x13, content: Data(str.utf8))
    }

    private func derOctetString(_ bytes: Data) -> Data {
        derTLV(tag: 0x04, content: bytes)
    }

    private func derUTCTime(_ str: String) -> Data {
        derTLV(tag: 0x17, content: Data(str.utf8))
    }
}
