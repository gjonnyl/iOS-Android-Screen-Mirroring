import Foundation

public enum AndroidKeycode: UInt32, Sendable {
    case home = 3
    case back = 4
    case dpadUp = 19
    case dpadDown = 20
    case dpadLeft = 21
    case dpadRight = 22
    case volumeUp = 24
    case volumeDown = 25
    case power = 26
    case camera = 27
    case clear = 28
    case tab = 61
    case space = 62
    case enter = 66
    case del = 67 // Backspace
    case menu = 82
    case escape = 111
    case forwardDel = 112
    case appSwitch = 187
    case cut = 277
    case copy = 278
    case paste = 279
}

public enum AndroidMotionEventAction: UInt8, Sendable {
    case down = 0
    case up = 1
    case move = 2
    case cancel = 3
}

public enum AndroidKeyEventAction: UInt8, Sendable {
    case down = 0
    case up = 1
}

/// Official scrcpy v4.x / v5.2 binary control messages (Client -> Server, Big-Endian).
public enum ScrcpyControlMessage: Sendable {
    case injectKeycode(action: AndroidKeyEventAction, keycode: AndroidKeycode, repeatCount: UInt32 = 0, metastate: UInt32 = 0)
    case injectText(String)
    case injectTouchEvent(
        action: AndroidMotionEventAction,
        pointerId: UInt64 = 0,
        x: Int32,
        y: Int32,
        screenWidth: UInt16,
        screenHeight: UInt16,
        pressure: Float = 1.0,
        actionButton: UInt32 = 0,
        buttons: UInt32 = 0
    )
    case injectScrollEvent(
        x: Int32,
        y: Int32,
        screenWidth: UInt16,
        screenHeight: UInt16,
        hscroll: Float,
        vscroll: Float,
        buttons: UInt32 = 0
    )
    case backOrScreenOn(action: AndroidKeyEventAction)
    case expandNotificationPanel
    case expandSettingsPanel
    case collapsePanels
    case getClipboard(copyKey: UInt8 = 0)
    case setClipboard(sequence: UInt64 = 0, text: String, paste: Bool = false)
    case setDisplayPower(Bool)
    case rotateDevice
    case resetVideo
    case cameraSetTorch(Bool)
    case cameraZoomIn
    case cameraZoomOut
    case resizeDisplay(width: UInt16, height: UInt16)

    /// Backwards-compatible convenience alias
    public static var getClipboard: ScrcpyControlMessage {
        .getClipboard(copyKey: 0)
    }

    public func serialize() -> Data {
        var data = Data()

        switch self {
        case .injectKeycode(let action, let keycode, let repeatCount, let metastate):
            data.append(0) // TYPE_INJECT_KEYCODE
            data.append(action.rawValue)
            data.appendBigEndian(keycode.rawValue)
            data.appendBigEndian(repeatCount)
            data.appendBigEndian(metastate)

        case .injectText(let text):
            data.append(1) // TYPE_INJECT_TEXT
            let textData = Data(text.utf8)
            data.appendBigEndian(UInt32(textData.count))
            data.append(textData)

        case .injectTouchEvent(let action, let pointerId, let x, let y, let screenWidth, let screenHeight, let pressure, let actionButton, let buttons):
            data.append(2) // TYPE_INJECT_TOUCH_EVENT (32 bytes total)
            data.append(action.rawValue)
            data.appendBigEndian(pointerId)

            // Position (12 bytes)
            data.appendBigEndian(x)
            data.appendBigEndian(y)
            data.appendBigEndian(screenWidth)
            data.appendBigEndian(screenHeight)

            // Pressure (fixed-point u16 in [0, 1])
            let clampedP = max(0.0, min(1.0, pressure))
            let u16p: UInt16 = (clampedP >= 1.0) ? 0xFFFF : UInt16(clampedP * 65536.0)
            data.appendBigEndian(u16p)

            data.appendBigEndian(actionButton)
            data.appendBigEndian(buttons)

        case .injectScrollEvent(let x, let y, let screenWidth, let screenHeight, let hscroll, let vscroll, let buttons):
            data.append(3) // TYPE_INJECT_SCROLL_EVENT (21 bytes total)
            data.appendBigEndian(x)
            data.appendBigEndian(y)
            data.appendBigEndian(screenWidth)
            data.appendBigEndian(screenHeight)

            let hNorm = max(-1.0, min(1.0, hscroll / 16.0))
            let vNorm = max(-1.0, min(1.0, vscroll / 16.0))
            let hFixed = Int16(hNorm * 32767.0)
            let vFixed = Int16(vNorm * 32767.0)
            data.appendBigEndian(hFixed)
            data.appendBigEndian(vFixed)
            data.appendBigEndian(buttons)

        case .backOrScreenOn(let action):
            data.append(4) // TYPE_BACK_OR_SCREEN_ON
            data.append(action.rawValue)

        case .expandNotificationPanel:
            data.append(5)

        case .expandSettingsPanel:
            data.append(6)

        case .collapsePanels:
            data.append(7)

        case .getClipboard(let copyKey):
            data.append(8) // TYPE_GET_CLIPBOARD
            data.append(copyKey)

        case .setClipboard(let sequence, let text, let paste):
            data.append(9) // TYPE_SET_CLIPBOARD (14 + N bytes)
            data.appendBigEndian(sequence)
            data.append(paste ? 1 : 0)
            let textData = Data(text.utf8).prefix(262_130)
            data.appendBigEndian(UInt32(textData.count))
            data.append(textData)

        case .setDisplayPower(let on):
            data.append(10) // TYPE_SET_DISPLAY_POWER
            data.append(on ? 1 : 0)

        case .rotateDevice:
            data.append(11) // TYPE_ROTATE_DEVICE

        case .resetVideo:
            data.append(17) // TYPE_RESET_VIDEO (triggers full encoder/capture restart + fresh IDR)

        case .cameraSetTorch(let on):
            data.append(18) // TYPE_CAMERA_SET_TORCH
            data.append(on ? 1 : 0)

        case .cameraZoomIn:
            data.append(19) // TYPE_CAMERA_ZOOM_IN

        case .cameraZoomOut:
            data.append(20) // TYPE_CAMERA_ZOOM_OUT

        case .resizeDisplay(let width, let height):
            data.append(21) // TYPE_RESIZE_DISPLAY (v5.2 flex display)
            data.appendBigEndian(width)
            data.appendBigEndian(height)
        }

        return data
    }
}
