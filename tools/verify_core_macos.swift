import CryptoKit
import Foundation

// Standalone macOS Core Layer regression test driver.
// Compiled directly against:
//   - boringNotch/Core/Calculator/SafeMathParser.swift
//   - boringNotch/Core/Media/SyncedLrcParser.swift
//   - boringNotch/Core/Kvm/KvmSessionCipher.swift
//   - boringNotch/Core/Kvm/KvmWireProtocol.swift

@main
enum CoreTestRunner {
    static func check(_ condition: Bool, _ message: String) {
        if !condition {
            fputs("FAIL: \(message)\n", stderr)
            exit(1)
        }
    }

    static func evalMath(_ expr: String) throws -> Double {
        var parser = SafeMathParser(expr)
        return try parser.parseFullExpression()
    }

    static func main() {
        // 1. SafeMathParser
        do {
            check(abs((try evalMath("2 + 3 * 4")) - 14.0) < 1e-9, "operator precedence failed")
            check(abs((try evalMath("(2 + 3) * 4")) - 20.0) < 1e-9, "parentheses precedence failed")
            check(abs((try evalMath("2999 - 15%")) - 2549.15) < 1e-6, "percentage discount failed")
            check(abs((try evalMath("100 + 20%")) - 120.0) < 1e-9, "percentage markup failed")
            check(abs((try evalMath("2^10")) - 1024.0) < 1e-9, "power operator failed")
            check(abs((try evalMath("-5 + 12")) - 7.0) < 1e-9, "unary minus failed")

            var sawDivZero = false
            do {
                _ = try evalMath("10 / (3 - 3)")
            } catch SafeMathError.divideByZero {
                sawDivZero = true
            }
            check(sawDivZero, "divide by zero must throw SafeMathError.divideByZero")

            var sawSyntax = false
            do {
                _ = try evalMath("2 + * 3")
            } catch SafeMathError.syntax {
                sawSyntax = true
            }
            check(sawSyntax, "malformed expression must throw SafeMathError.syntax")
            print("PASS SafeMathParser: precedence, parentheses, percent math, power, error handling")
        } catch {
            fputs("FAIL SafeMathParser unexpected error: \(error)\n", stderr)
            exit(1)
        }

        // 2. SyncedLrcParser
        do {
            let lrc = """
            [ti:測試歌曲]
            [offset:+500]
            [00:02.50][01:02.500]繁體中文歌詞測試
            [00:10.5]十點五秒
            [00:15.00]纯音乐，请欣赏
            """
            let parsed = SyncedLrcParser.parseLRC(lrc)
            check(parsed.count == 3, "expected 3 parsed lines, got \(parsed.count)")
            check(abs(parsed[0].time - 2.0) < 1e-3, "first timestamp with +500ms offset should be 2.0s")
            check(parsed[0].text == "繁体中文歌词测试", "Traditional-to-Simplified conversion failed: \(parsed[0].text)")
            check(abs(parsed[1].time - 10.0) < 1e-3, "1-digit fractional timestamp failed")
            check(abs(parsed[2].time - 62.0) < 1e-3, "second multi-timestamp failed")

            // Japanese track must NOT be converted to Simplified Chinese
            let jp = SyncedLrcParser.parseLRC("[00:05.00]紅蓮華の歌詞テスト")
            check(jp.count == 1 && jp[0].text == "紅蓮華の歌詞テスト", "Japanese kana lyrics must be preserved verbatim")
            print("PASS SyncedLrcParser: multi-timestamps, [offset:], Traditional->Simplified, JP kana preservation")
        }

        // 3. KvmSessionCipher + KvmWire + KvmHidMap
        do {
            check(KvmHidMap.macToHid[0x00] == 0x04, "macOS key A (0x00) must map to HID 0x04")
            check(KvmHidMap.macToHid[0x24] == 0x28, "macOS Return (0x24) must map to HID 0x28")

            let mac1 = KvmWire.hmacHex(secret: "secret-key", message: "hello-kvm")
            let mac2 = KvmWire.hmacHex(secret: "secret-key", message: "hello-kvm")
            check(KvmWire.constantTimeEquals(mac1, mac2), "HMAC constant-time equality failed")
            check(!KvmWire.constantTimeEquals(mac1, String(mac1.dropLast(2)) + "00"), "tampered HMAC must fail")

            let key = KvmWire.deriveSessionKey(secret: "shared-secret", serverNonce: "srv-nonce-1", clientNonce: "cli-nonce-2")
            let host = KvmSessionCipher(key: key, isHost: true)
            let client = KvmSessionCipher(key: key, isHost: false)

            let payload = Data("clipboard-sync-payload".utf8)
            guard let frame1 = host.sealFrame(innerType: KvmWire.msgClipboardText, innerPayload: payload) else {
                check(false, "host sealFrame returned nil")
                exit(1)
            }

            // Wrong direction rejected
            check(host.openFrame(frame1) == nil, "same-direction openFrame must fail")

            // Client opens frame1
            guard let opened1 = client.openFrame(frame1) else {
                check(false, "client openFrame returned nil")
                exit(1)
            }
            check(opened1.0 == KvmWire.msgClipboardText && opened1.1 == payload, "client openFrame round-trip mismatch")

            // Anti-replay rejected
            check(client.openFrame(frame1) == nil, "replay of frame1 must be rejected")

            // Bidirectional client -> host
            let ack = Data([0x01, 0x02, 0x03])
            guard let frame2 = client.sealFrame(innerType: KvmWire.msgPong, innerPayload: ack),
                  let opened2 = host.openFrame(frame2) else {
                check(false, "client -> host round-trip failed")
                exit(1)
            }
            check(opened2.0 == KvmWire.msgPong && opened2.1 == ack, "host openFrame mismatch")

            // UDP mouse AEAD round-trip + tamper rejection
            let prefix: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]
            guard let pkt = host.sealUdpMouse(prefix: prefix, seq: 42, nx: 0.375, ny: 0.625),
                  let decoded = client.openUdpMouse(pkt, length: pkt.count) else {
                check(false, "UDP mouse seal/open failed")
                exit(1)
            }
            check(abs(decoded.0 - 0.375) < 1e-5 && abs(decoded.1 - 0.625) < 1e-5, "UDP mouse coords mismatch")

            var tampered = pkt
            tampered[20] ^= 0xFF
            check(client.openUdpMouse(tampered, length: tampered.count) == nil, "tampered UDP mouse packet must be rejected")
            print("PASS KvmSessionCipher & KvmWire: HID map, HMAC, AES-GCM round-trip, anti-replay, UDP mouse AEAD")
        }

        print("ALL MACOS CORE REGRESSION TESTS PASSED")
    }
}
