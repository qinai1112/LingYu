import CryptoKit
import Foundation

final class KvmSessionCipher: @unchecked Sendable {
    private let key: SymmetricKey
    private let sendDirTag: [UInt8]
    private let recvDirTag: [UInt8]
    private let lock = NSLock()
    private var sendCounter: UInt64 = 0
    private var recvMaxCounter: UInt64 = 0

    init(key: SymmetricKey, isHost: Bool) {
        self.key = key
        // Host -> Client: "C2S!", Client -> Host: "S2C!"
        self.sendDirTag = isHost ? [0x43, 0x32, 0x53, 0x21] : [0x53, 0x32, 0x43, 0x21]
        self.recvDirTag = isHost ? [0x53, 0x32, 0x43, 0x21] : [0x43, 0x32, 0x53, 0x21]
    }

    func sealFrame(innerType: UInt8, innerPayload: Data) -> Data? {
        lock.lock()
        sendCounter &+= 1
        let ctr = sendCounter
        lock.unlock()

        var nonceBytes = [UInt8](repeating: 0, count: 12)
        for i in 0..<4 { nonceBytes[i] = sendDirTag[i] }
        for i in 0..<8 { nonceBytes[4 + i] = UInt8((ctr >> UInt64(56 - i * 8)) & 0xFF) }

        var plain = Data(capacity: 1 + innerPayload.count)
        plain.append(innerType)
        plain.append(innerPayload)

        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes),
              let sealed = try? AES.GCM.seal(plain, using: key, nonce: nonce) else {
            return nil
        }
        var out = Data(capacity: 12 + sealed.ciphertext.count + 16)
        out.append(contentsOf: nonceBytes)
        out.append(sealed.ciphertext)
        out.append(sealed.tag)
        return out
    }

    func openFrame(_ encryptedPayload: Data) -> (UInt8, Data)? {
        guard encryptedPayload.count >= 12 + 1 + 16 else { return nil }
        let nonceData = encryptedPayload.prefix(12)
        let nonceBytes = Array(nonceData)
        for i in 0..<4 where nonceBytes[i] != recvDirTag[i] {
            return nil
        }
        var ctr: UInt64 = 0
        for i in 0..<8 {
            ctr = (ctr << 8) | UInt64(nonceBytes[4 + i])
        }
        lock.lock()
        if ctr <= recvMaxCounter {
            lock.unlock()
            return nil
        }
        lock.unlock()

        let cipherLen = encryptedPayload.count - 12 - 16
        let ctStart = encryptedPayload.startIndex + 12
        let tagStart = ctStart + cipherLen
        let ciphertext = encryptedPayload[ctStart..<tagStart]
        let tag = encryptedPayload[tagStart...]

        guard let nonce = try? AES.GCM.Nonce(data: nonceData),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ciphertext, tag: tag),
              let plain = try? AES.GCM.open(box, using: key),
              !plain.isEmpty else {
            return nil
        }

        lock.lock()
        if ctr > recvMaxCounter { recvMaxCounter = ctr }
        lock.unlock()

        let innerType = plain[plain.startIndex]
        let innerPayload = plain.count > 1 ? Data(plain[(plain.startIndex + 1)...]) : Data()
        return (innerType, innerPayload)
    }

    func sealUdpMouse(prefix: [UInt8], seq: UInt32, nx: Float, ny: Float) -> [UInt8]? {
        guard prefix.count == 8 else { return nil }
        var header = [UInt8](repeating: 0, count: 13)
        for i in 0..<8 { header[i] = prefix[i] }
        header[8] = 0x03 // Encrypted absolute cursor
        header[9] = UInt8((seq >> 24) & 0xFF)
        header[10] = UInt8((seq >> 16) & 0xFF)
        header[11] = UInt8((seq >> 8) & 0xFF)
        header[12] = UInt8(seq & 0xFF)

        var nonceBytes = [UInt8](repeating: 0, count: 12)
        nonceBytes[0] = 0x55; nonceBytes[1] = 0x44; nonceBytes[2] = 0x50; nonceBytes[3] = 0x4D // "UDPM"
        nonceBytes[4] = prefix[0]; nonceBytes[5] = prefix[1]; nonceBytes[6] = prefix[2]; nonceBytes[7] = prefix[3]
        nonceBytes[8] = header[9]; nonceBytes[9] = header[10]; nonceBytes[10] = header[11]; nonceBytes[11] = header[12]

        var plain = [UInt8](repeating: 0, count: 12)
        let nxBits = nx.bitPattern
        let nyBits = ny.bitPattern
        plain[0] = UInt8((nxBits >> 24) & 0xFF); plain[1] = UInt8((nxBits >> 16) & 0xFF)
        plain[2] = UInt8((nxBits >> 8) & 0xFF); plain[3] = UInt8(nxBits & 0xFF)
        plain[4] = UInt8((nyBits >> 24) & 0xFF); plain[5] = UInt8((nyBits >> 16) & 0xFF)
        plain[6] = UInt8((nyBits >> 8) & 0xFF); plain[7] = UInt8(nyBits & 0xFF)

        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes),
              let sealed = try? AES.GCM.seal(Data(plain), using: key, nonce: nonce, authenticating: Data(header)) else {
            return nil
        }
        var out = [UInt8]()
        out.reserveCapacity(41)
        out.append(contentsOf: header)
        out.append(contentsOf: sealed.ciphertext)
        out.append(contentsOf: sealed.tag)
        return out
    }

    func openUdpMouse(_ packet: [UInt8], length: Int) -> (Float, Float)? {
        guard length >= 41, packet[8] == 0x03 else { return nil }
        let header = Array(packet[0..<13])
        var nonceBytes = [UInt8](repeating: 0, count: 12)
        nonceBytes[0] = 0x55; nonceBytes[1] = 0x44; nonceBytes[2] = 0x50; nonceBytes[3] = 0x4D
        nonceBytes[4] = packet[0]; nonceBytes[5] = packet[1]; nonceBytes[6] = packet[2]; nonceBytes[7] = packet[3]
        nonceBytes[8] = packet[9]; nonceBytes[9] = packet[10]; nonceBytes[10] = packet[11]; nonceBytes[11] = packet[12]

        let ct = Data(packet[13..<25])
        let tag = Data(packet[25..<41])
        guard let nonce = try? AES.GCM.Nonce(data: nonceBytes),
              let box = try? AES.GCM.SealedBox(nonce: nonce, ciphertext: ct, tag: tag),
              let plain = try? AES.GCM.open(box, using: key, authenticating: Data(header)),
              plain.count >= 8 else {
            return nil
        }
        let b = Array(plain)
        let nxBits = (UInt32(b[0]) << 24) | (UInt32(b[1]) << 16) | (UInt32(b[2]) << 8) | UInt32(b[3])
        let nyBits = (UInt32(b[4]) << 24) | (UInt32(b[5]) << 16) | (UInt32(b[6]) << 8) | UInt32(b[7])
        return (Float(bitPattern: nxBits), Float(bitPattern: nyBits))
    }
}
