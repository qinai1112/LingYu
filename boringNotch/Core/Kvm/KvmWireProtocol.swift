import CryptoKit
import Foundation

// MARK: - USB HID Page 0x07 <-> macOS Virtual KeyCode Mapping

enum KvmHidMap {
    static let syntheticEventTag: Int64 = 0x4C59_4B56 // "LYKV"

    // macOS CGKeyCode -> USB HID Usage ID (Page 0x07)
    static let macToHid: [UInt16: UInt16] = [
        0x00: 0x04, // A
        0x0B: 0x05, // B
        0x08: 0x06, // C
        0x02: 0x07, // D
        0x0E: 0x08, // E
        0x03: 0x09, // F
        0x05: 0x0A, // G
        0x04: 0x0B, // H
        0x22: 0x0C, // I
        0x26: 0x0D, // J
        0x28: 0x0E, // K
        0x25: 0x0F, // L
        0x2E: 0x10, // M
        0x2D: 0x11, // N
        0x1F: 0x12, // O
        0x23: 0x13, // P
        0x0C: 0x14, // Q
        0x0F: 0x15, // R
        0x01: 0x16, // S
        0x11: 0x17, // T
        0x20: 0x18, // U
        0x09: 0x19, // V
        0x0D: 0x1A, // W
        0x07: 0x1B, // X
        0x10: 0x1C, // Y
        0x06: 0x1D, // Z

        0x12: 0x1E, // 1
        0x13: 0x1F, // 2
        0x14: 0x20, // 3
        0x15: 0x21, // 4
        0x17: 0x22, // 5
        0x16: 0x23, // 6
        0x1A: 0x24, // 7
        0x1C: 0x25, // 8
        0x19: 0x26, // 9
        0x1D: 0x27, // 0

        0x24: 0x28, // Return
        0x35: 0x29, // Escape
        0x33: 0x2A, // Backspace
        0x30: 0x2B, // Tab
        0x31: 0x2C, // Space
        0x1B: 0x2D, // -
        0x18: 0x2E, // =
        0x21: 0x2F, // [
        0x1E: 0x30, // ]
        0x2A: 0x31, // \
        0x29: 0x33, // ;
        0x27: 0x34, // '
        0x32: 0x35, // `
        0x2B: 0x36, // ,
        0x2F: 0x37, // .
        0x2C: 0x38, // /
        0x39: 0x39, // CapsLock

        0x7A: 0x3A, // F1
        0x78: 0x3B, // F2
        0x63: 0x3C, // F3
        0x76: 0x3D, // F4
        0x60: 0x3E, // F5
        0x61: 0x3F, // F6
        0x62: 0x40, // F7
        0x64: 0x41, // F8
        0x65: 0x42, // F9
        0x6D: 0x43, // F10
        0x67: 0x44, // F11
        0x6F: 0x45, // F12

        0x72: 0x49, // Insert / Help
        0x73: 0x4A, // Home
        0x74: 0x4B, // PageUp
        0x75: 0x4C, // Forward Delete
        0x77: 0x4D, // End
        0x79: 0x4E, // PageDown
        0x7C: 0x4F, // Right Arrow
        0x7B: 0x50, // Left Arrow
        0x7D: 0x51, // Down Arrow
        0x7E: 0x52, // Up Arrow

        // Numpad
        0x47: 0x53, // NumLock / Clear
        0x4B: 0x54, // KP /
        0x43: 0x55, // KP *
        0x4E: 0x56, // KP -
        0x45: 0x57, // KP +
        0x4C: 0x58, // KP Enter
        0x53: 0x59, // KP 1
        0x54: 0x5A, // KP 2
        0x55: 0x5B, // KP 3
        0x56: 0x5C, // KP 4
        0x57: 0x5D, // KP 5
        0x58: 0x5E, // KP 6
        0x59: 0x5F, // KP 7
        0x5B: 0x60, // KP 8
        0x5C: 0x61, // KP 9
        0x52: 0x62, // KP 0
        0x41: 0x63, // KP .

        // Modifiers
        0x3B: 0xE0, // Left Control
        0x38: 0xE1, // Left Shift
        0x3A: 0xE2, // Left Option / Alt
        0x37: 0xE3, // Left Command / GUI
        0x3E: 0xE4, // Right Control
        0x3C: 0xE5, // Right Shift
        0x3D: 0xE6, // Right Option / Alt
        0x36: 0xE7  // Right Command / GUI
    ]

    static let hidToMac: [UInt16: UInt16] = {
        var map: [UInt16: UInt16] = [:]
        for (mac, hid) in macToHid {
            map[hid] = mac
        }
        return map
    }()

    static func remapHidCrossPlatform(_ hid: UInt16, mapCmdToCtrl: Bool) -> UInt16 {
        guard mapCmdToCtrl else { return hid }
        switch hid {
        case 0xE3: return 0xE0 // LGui <-> LCtrl
        case 0xE0: return 0xE3 // LCtrl <-> LGui
        case 0xE7: return 0xE4 // RGui <-> RCtrl
        case 0xE4: return 0xE7 // RCtrl <-> RGui
        default: return hid
        }
    }
}

// MARK: - Protocol Constants

enum KvmWire {
    static let discoveryPort: UInt16 = 18767
    static let tcpPort: UInt16 = 18768
    static let udpPort: UInt16 = 18769
    static let magic = "LINGYU_KVM_V1"

    static let msgChallenge: UInt8 = 0x02
    static let msgAuth: UInt8 = 0x03
    static let msgPairRequest: UInt8 = 0x04
    static let msgAuthResult: UInt8 = 0x05
    static let msgEnterControl: UInt8 = 0x10
    static let msgLeaveControl: UInt8 = 0x11
    static let msgReleaseRequest: UInt8 = 0x12
    static let msgSwitchDisplay: UInt8 = 0x13
    static let msgMouseButton: UInt8 = 0x20
    static let msgMouseWheel: UInt8 = 0x21
    static let msgKeyEvent: UInt8 = 0x22
    static let msgMouseMoveRelTcp: UInt8 = 0x23
    static let msgMouseMoveAbsTcp: UInt8 = 0x24
    static let msgClipboardText: UInt8 = 0x30
    static let msgPing: UInt8 = 0x40
    static let msgPong: UInt8 = 0x41
    static let msgEncryptedFrame: UInt8 = 0x7F

    static func hmacHex(secret: String, message: String) -> String {
        let key = SymmetricKey(data: Data(secret.utf8))
        let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count {
            diff |= (ab[i] ^ bb[i])
        }
        return diff == 0
    }

    static func deriveSessionKey(secret: String, serverNonce: String, clientNonce: String) -> SymmetricKey {
        let material = "LINGYU_KVM_SESSION_KEY:\(secret):\(serverNonce):\(clientNonce)"
        let digest = SHA256.hash(data: Data(material.utf8))
        return SymmetricKey(data: digest)
    }

    static func sha256Hex(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func randomHex(bytes: Int) -> String {
        var raw = [UInt8](repeating: 0, count: bytes)
        _ = SecRandomCopyBytes(kSecRandomDefault, bytes, &raw)
        return raw.map { String(format: "%02x", $0) }.joined()
    }

    static func hexToBytes(_ hex: String) -> [UInt8] {
        let chars = Array(hex)
        var out: [UInt8] = []
        out.reserveCapacity(chars.count / 2)
        var i = 0
        while i + 1 < chars.count {
            if let b = UInt8(String(chars[i...i + 1]), radix: 16) {
                out.append(b)
            }
            i += 2
        }
        return out
    }
}
