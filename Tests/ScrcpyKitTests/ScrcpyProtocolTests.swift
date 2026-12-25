import XCTest
@testable import ScrcpyKit

final class ScrcpyProtocolTests: XCTestCase {
    func testSessionPacketParsing() {
        var data = Data()
        data.appendBigEndian(UInt32(0x80000001))
        data.appendBigEndian(UInt32(1080))
        data.appendBigEndian(UInt32(2400))

        let session = ScrcpySessionMeta(data: data)
        XCTAssertNotNil(session)
        XCTAssertEqual(session?.width, 1080)
        XCTAssertEqual(session?.height, 2400)
        XCTAssertEqual(session?.isClientResize, true)
    }

    func testMediaPacketHeaderParsing() {
        var data = Data()
        data.appendBigEndian(UInt64(0x2000000000000000 | 1234567))
        data.appendBigEndian(UInt32(4096))

        let header = ScrcpyMediaPacketHeader(data: data)
        XCTAssertNotNil(header)
        XCTAssertEqual(header?.pts, 1234567)
        XCTAssertEqual(header?.isKeyFrame, true)
        XCTAssertEqual(header?.isConfig, false)
        XCTAssertEqual(header?.packetSize, 4096)
    }

    func testInjectTouchEventSerialization() {
        let msg = ScrcpyControlMessage.injectTouchEvent(
            action: .down,
            pointerId: 0,
            x: 540,
            y: 1200,
            screenWidth: 1080,
            screenHeight: 2400,
            pressure: 1.0
        )

        let data = msg.serialize()
        XCTAssertEqual(data.count, 32)
        XCTAssertEqual(data[0], 2)
        XCTAssertEqual(data[1], 0)

        let posX = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 10, as: Int32.self).bigEndian }
        let posY = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 14, as: Int32.self).bigEndian }
        let sw = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 18, as: UInt16.self).bigEndian }
        let sh = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 20, as: UInt16.self).bigEndian }
        let pressure = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 22, as: UInt16.self).bigEndian }

        XCTAssertEqual(posX, 540)
        XCTAssertEqual(posY, 1200)
        XCTAssertEqual(sw, 1080)
        XCTAssertEqual(sh, 2400)
        XCTAssertEqual(pressure, 0xFFFF)
    }

    func testInjectKeycodeSerialization() {
        let msg = ScrcpyControlMessage.injectKeycode(action: .down, keycode: .home)
        let data = msg.serialize()
        XCTAssertEqual(data.count, 14)
        XCTAssertEqual(data[0], 0)
        XCTAssertEqual(data[1], 0)

        let kc = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 2, as: UInt32.self).bigEndian }
        XCTAssertEqual(kc, AndroidKeycode.home.rawValue)
    }

    func testInjectTextSerialization() {
        let text = "Hello from ScrcpyKit-120Hz!"
        let msg = ScrcpyControlMessage.injectText(text)
        let data = msg.serialize()

        XCTAssertEqual(data[0], 1)
        let len = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 1, as: UInt32.self).bigEndian }
        XCTAssertEqual(len, UInt32(text.utf8.count))

        let payload = String(data: data.subdata(in: 5..<(5 + Int(len))), encoding: .utf8)
        XCTAssertEqual(payload, text)
    }

    func testDeviceClipboardDeserialization() {
        var data = Data()
        data.append(0)
        let text = "中文剪贴板双向测试"
        let utf8 = Data(text.utf8)
        data.appendBigEndian(UInt32(utf8.count))
        data.append(utf8)

        let result = ScrcpyDeviceMessage.deserialize(from: data)
        XCTAssertNotNil(result)
        XCTAssertEqual(result?.bytesConsumed, data.count)

        if case .clipboard(let clip) = result?.message {
            XCTAssertEqual(clip, text)
        } else {
            XCTFail("Expected .clipboard message")
        }
    }
}
