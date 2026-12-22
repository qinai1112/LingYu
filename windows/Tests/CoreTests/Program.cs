using System;
using System.IO;
using System.Linq;
using System.Text;
using BoringNotchWin.Core.Archive;
using BoringNotchWin.Core.Media;
using BoringNotchWin.Services;

void Check(bool ok, string msg)
{
    if (!ok) throw new Exception($"CORE REGRESSION FAILED: {msg}");
}

// 1. LrcParser: multi-timestamps, [offset:], fractional digits, metadata filtering, sorting/dedup
{
    string sample = """
        [ti:Test Song]
        [offset:+500]
        [00:01.00]作词: Tester
        [00:02.50][01:02.500]Chorus line
        [00:10.5]Ten half
        [00:00.20]Clamped to zero
        [00:15.00]纯音乐，请欣赏
        """;
    var lines = LrcParser.ParseLrcRaw(sample);
    Check(lines.Count == 4, $"expected 4 lyric lines, got {lines.Count}");
    Check(Math.Abs(lines[0].TimeSeconds - 0.0) < 0.001 && lines[0].Text == "Clamped to zero", "offset clamp failed");
    Check(Math.Abs(lines[1].TimeSeconds - 2.0) < 0.001 && lines[1].Text == "Chorus line", "first multi-timestamp failed");
    Check(Math.Abs(lines[2].TimeSeconds - 10.0) < 0.001 && lines[2].Text == "Ten half", "1-digit fractional timestamp failed");
    Check(Math.Abs(lines[3].TimeSeconds - 62.0) < 0.001 && lines[3].Text == "Chorus line", "second multi-timestamp failed");
    Check(LrcParser.ParseLrcRaw("").Count == 0, "empty LRC should return empty list");
    Console.WriteLine("PASS LrcParser: multi-timestamps, [offset:], fractional precision, credit filtering");
}

// 2. KvmSessionCipher & KvmWireConstants: key derivation, HMAC, AES-GCM round-trip, anti-replay, direction & tamper checks
{
    string mac1 = KvmWireConstants.HmacSha256Hex("secret-key", "hello-kvm");
    string mac2 = KvmWireConstants.HmacSha256Hex("secret-key", "hello-kvm");
    Check(KvmWireConstants.ConstantTimeEquals(mac1, mac2), "HMAC constant-time equality failed");
    Check(!KvmWireConstants.ConstantTimeEquals(mac1, mac1[..^2] + "00"), "tampered HMAC must fail");

    byte[] key = KvmWireConstants.DeriveSessionKey("shared-secret", "srv-nonce-1", "cli-nonce-2");
    Check(key.Length == 32, "derived AES-256 key must be 32 bytes");

    using var host = new KvmSessionCipher(key, isHost: true);
    using var client = new KvmSessionCipher(key, isHost: false);

    byte[] payload = Encoding.UTF8.GetBytes("clipboard-sync-payload");
    byte[]? frame1 = host.SealFrame(KvmWireConstants.MsgClipboardText, payload);
    Check(frame1 != null, "host SealFrame returned null");

    // Wrong direction: host trying to open its own outgoing frame must fail
    Check(host.OpenFrame(frame1!) == null, "same-direction OpenFrame must fail");

    // Client opens frame1
    var opened1 = client.OpenFrame(frame1!);
    Check(opened1 != null && opened1.Value.MsgType == KvmWireConstants.MsgClipboardText && opened1.Value.Payload.SequenceEqual(payload),
        "client OpenFrame round-trip mismatch");

    // Anti-replay: re-opening frame1 must fail
    Check(client.OpenFrame(frame1!) == null, "replay of frame1 must be rejected");

    // Bidirectional: client -> host
    byte[] ackPayload = new byte[] { 0x01, 0x02, 0x03 };
    byte[]? frame2 = client.SealFrame(KvmWireConstants.MsgPong, ackPayload);
    Check(frame2 != null, "client SealFrame returned null");
    var opened2 = host.OpenFrame(frame2!);
    Check(opened2 != null && opened2.Value.MsgType == KvmWireConstants.MsgPong && opened2.Value.Payload.SequenceEqual(ackPayload),
        "host OpenFrame round-trip mismatch");

    // UDP encrypted mouse packet round-trip + tamper rejection
    byte[] prefix = new byte[] { 1, 2, 3, 4, 5, 6, 7, 8 };
    byte[]? udpPkt = host.SealUdpMouse(prefix, seq: 42, nx: 0.375f, ny: 0.625f);
    Check(udpPkt != null && udpPkt.Length == 41, "UDP mouse packet length must be 41");
    var mouse = client.OpenUdpMouse(udpPkt!);
    Check(mouse != null && Math.Abs(mouse.Value.Nx - 0.375f) < 1e-5f && Math.Abs(mouse.Value.Ny - 0.625f) < 1e-5f,
        "UDP mouse round-trip mismatch");

    byte[] tampered = (byte[])udpPkt!.Clone();
    tampered[20] ^= 0xFF;
    Check(client.OpenUdpMouse(tampered) == null, "tampered UDP mouse packet must be rejected");
    Console.WriteLine("PASS KvmSessionCipher: key derivation, AES-GCM bidirectional round-trip, anti-replay, UDP mouse AEAD");
}

// 3. ZipCentralDirectoryInspector: UTF-8, encrypted flag, legacy non-UTF-8 (GB18030), ZIP64
{
    var tmpDir = Directory.CreateTempSubdirectory("lingyu-zip-test-").FullName;
    try
    {
        string WriteSyntheticZip(string fileName, byte[] entryNameBytes, ushort flags, ushort method, bool fakeZip64 = false)
        {
            string p = Path.Combine(tmpDir, fileName);
            using var ms = new MemoryStream();
            using var bw = new BinaryWriter(ms);

            // Central Directory Header (46 + nameLen) at offset 0 (sufficient for CD inspection)
            int cdOffset = 0;
            bw.Write((uint)0x02014B50); // CD signature
            bw.Write((ushort)20);       // version made by
            bw.Write((ushort)20);       // version needed
            bw.Write(flags);            // general purpose bit flag
            bw.Write(method);           // compression method
            bw.Write((ushort)0);        // mod time
            bw.Write((ushort)0);        // mod date
            bw.Write((uint)0);          // crc32
            bw.Write((uint)0);          // comp size
            bw.Write((uint)0);          // uncomp size
            bw.Write((ushort)entryNameBytes.Length);
            bw.Write((ushort)0);        // extra len
            bw.Write((ushort)0);        // comment len
            bw.Write((ushort)0);        // disk start
            bw.Write((ushort)0);        // internal attr
            bw.Write((uint)0);          // external attr
            bw.Write((uint)0);          // local header offset
            bw.Write(entryNameBytes);

            uint cdSize = (uint)ms.Position;

            // EOCD (22 bytes)
            bw.Write((uint)0x06054B50); // EOCD signature
            bw.Write((ushort)0);
            bw.Write((ushort)0);
            bw.Write((ushort)1);
            bw.Write(fakeZip64 ? (ushort)0xFFFF : (ushort)1);
            bw.Write(fakeZip64 ? 0xFFFFFFFFu : cdSize);
            bw.Write(fakeZip64 ? 0xFFFFFFFFu : (uint)cdOffset);
            bw.Write((ushort)0);

            File.WriteAllBytes(p, ms.ToArray());
            return p;
        }

        var utf8Zip = WriteSyntheticZip("utf8.zip", Encoding.UTF8.GetBytes("文档.txt"), flags: 0x0800, method: 8);
        var r1 = ZipCentralDirectoryInspector.Inspect(utf8Zip);
        Check(r1 != null && !r1.IsEncrypted && !r1.Needs7Zip && !r1.HasLegacyEncoding, "UTF-8 zip misclassified");

        var encZip = WriteSyntheticZip("enc.zip", Encoding.ASCII.GetBytes("secret.txt"), flags: 0x0001, method: 8);
        var r2 = ZipCentralDirectoryInspector.Inspect(encZip);
        Check(r2 != null && r2.IsEncrypted && !r2.Needs7Zip, "encrypted zip flag not detected");

        // GBK/GB18030 bytes for "测试.txt" (0xB2 0xE2 0xCA 0xD4 — invalid UTF-8)
        var gbkZip = WriteSyntheticZip("gbk.zip", new byte[] { 0xB2, 0xE2, 0xCA, 0xD4, 0x2E, 0x74, 0x78, 0x74 }, flags: 0x0000, method: 0);
        var r3 = ZipCentralDirectoryInspector.Inspect(gbkZip);
        Check(r3 != null && r3.HasLegacyEncoding && !r3.IsEncrypted && !r3.Needs7Zip, "GB18030 legacy encoding not detected");

        var z64Zip = WriteSyntheticZip("z64.zip", Encoding.ASCII.GetBytes("big.bin"), flags: 0x0000, method: 8, fakeZip64: true);
        var r4 = ZipCentralDirectoryInspector.Inspect(z64Zip);
        Check(r4 != null && r4.Needs7Zip, "ZIP64 Needs7Zip flag not detected");

        Console.WriteLine("PASS ZipCentralDirectoryInspector: UTF-8, encrypted, GB18030 legacy encoding, ZIP64");
    }
    finally
    {
        Directory.Delete(tmpDir, recursive: true);
    }
}

Console.WriteLine("ALL WINDOWS CORE REGRESSION TESTS PASSED");
