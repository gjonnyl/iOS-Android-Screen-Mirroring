import XCTest
@testable import ScrcpyKit

final class AdbCryptoTests: XCTestCase {
    func testTokenSigning() {
        let crypto = AdbCrypto(useKeychain: false)
        let fakeToken = Data(repeating: 0x42, count: 20)
        let signature = crypto.sign(token: fakeToken)
        XCTAssertNotNil(signature)
        XCTAssertEqual(signature?.count, 256)
    }

    func testAndroidPublicKeyStringFormatAndSelfSignedX509() {
        let crypto = AdbCrypto(useKeychain: false)
        let pubKeyPayload = crypto.getAdbPublicKeyPayload()
        guard let pubKeyStr = String(data: pubKeyPayload, encoding: .utf8)?
            .trimmingCharacters(in: .controlCharacters) else {
            XCTFail("Failed to decode public key string")
            return
        }

        let parts = pubKeyStr.split(separator: " ")
        XCTAssertGreaterThanOrEqual(parts.count, 2)
        XCTAssertEqual(parts.last, "scrcpy@ios")

        guard let binaryData = Data(base64Encoded: String(parts[0])) else {
            XCTFail("Invalid base64 in adb key")
            return
        }

        XCTAssertEqual(binaryData.count, 524)
        let words = binaryData.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).littleEndian }
        XCTAssertEqual(words, 64)

        let cert = crypto.getSelfSignedCertificateDER()
        XCTAssertNotNil(cert)
        XCTAssertEqual(cert?.first, 0x30)
    }
}
