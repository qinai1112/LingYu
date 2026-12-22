using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace BoringNotchWin.Services
{
    internal static class KvmWireConstants
    {
        public const int DiscoveryPort = 18767;
        public const int TcpPort = 18768;
        public const int UdpPort = 18769;
        public const int LocalIpcPort = 18770;
        public const string Magic = "LINGYU_KVM_V1";
        public static readonly UIntPtr SyntheticExtraInfo = new(0x4C594B56); // "LYKV"

        public const byte MsgChallenge = 0x02;
        public const byte MsgAuth = 0x03;
        public const byte MsgPairRequest = 0x04;
        public const byte MsgAuthResult = 0x05;
        public const byte MsgEnterControl = 0x10;
        public const byte MsgLeaveControl = 0x11;
        public const byte MsgReleaseRequest = 0x12;
        public const byte MsgSwitchDisplay = 0x13;
        public const byte MsgMouseButton = 0x20;
        public const byte MsgMouseWheel = 0x21;
        public const byte MsgKeyEvent = 0x22;
        public const byte MsgMouseMoveRelTcp = 0x23;
        public const byte MsgMouseMoveAbsTcp = 0x24;
        public const byte MsgClipboardText = 0x30;
        public const byte MsgPing = 0x40;
        public const byte MsgPong = 0x41;
        public const byte MsgEncryptedFrame = 0x7F;

        public static string HmacSha256Hex(string secret, string message)
        {
            using var hmac = new HMACSHA256(Encoding.UTF8.GetBytes(secret));
            byte[] hash = hmac.ComputeHash(Encoding.UTF8.GetBytes(message));
            return Convert.ToHexString(hash).ToLowerInvariant();
        }

        public static bool ConstantTimeEquals(string a, string b)
        {
            if (string.IsNullOrEmpty(a) || string.IsNullOrEmpty(b)) return false;
            byte[] ab = Encoding.UTF8.GetBytes(a.ToLowerInvariant());
            byte[] bb = Encoding.UTF8.GetBytes(b.ToLowerInvariant());
            return ab.Length == bb.Length && CryptographicOperations.FixedTimeEquals(ab, bb);
        }

        public static byte[] DeriveSessionKey(string secret, string serverNonce, string clientNonce)
        {
            string material = $"LINGYU_KVM_SESSION_KEY:{secret}:{serverNonce}:{clientNonce}";
            return SHA256.HashData(Encoding.UTF8.GetBytes(material));
        }

        public static string Sha256Hex(string text)
        {
            byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(text));
            return Convert.ToHexString(hash).ToLowerInvariant();
        }

        public static string RandomHex(int byteCount)
        {
            byte[] bytes = RandomNumberGenerator.GetBytes(byteCount);
            return Convert.ToHexString(bytes).ToLowerInvariant();
        }

        public static Task<bool> SendSessionFrameAsync(NetworkStream stream, byte msgType, byte[] payload, KvmSessionCipher? cipher, SemaphoreSlim writeLock, CancellationToken ct)
        {
            if (cipher != null)
            {
                byte[]? sealedPayload = cipher.SealFrame(msgType, payload);
                if (sealedPayload == null) return Task.FromResult(false);
                return SendFrameAsync(stream, MsgEncryptedFrame, sealedPayload, writeLock, ct);
            }
            return SendFrameAsync(stream, msgType, payload, writeLock, ct);
        }

        public static async Task<(byte MsgType, byte[] Payload)?> ReadSessionFrameAsync(NetworkStream stream, KvmSessionCipher? cipher, CancellationToken ct)
        {
            var raw = await ReadFrameAsync(stream, ct).ConfigureAwait(false);
            if (raw == null) return null;
            if (cipher != null)
            {
                if (raw.Value.MsgType != MsgEncryptedFrame) return null;
                return cipher.OpenFrame(raw.Value.Payload);
            }
            return raw;
        }

        public static async Task<bool> SendFrameAsync(NetworkStream stream, byte msgType, byte[] payload, SemaphoreSlim writeLock, CancellationToken ct)
        {
            int totalLen = 1 + payload.Length;
            byte[] packet = new byte[5 + payload.Length];
            packet[0] = (byte)((totalLen >> 24) & 0xFF);
            packet[1] = (byte)((totalLen >> 16) & 0xFF);
            packet[2] = (byte)((totalLen >> 8) & 0xFF);
            packet[3] = (byte)(totalLen & 0xFF);
            packet[4] = msgType;
            if (payload.Length > 0)
            {
                Buffer.BlockCopy(payload, 0, packet, 5, payload.Length);
            }

            await writeLock.WaitAsync(ct).ConfigureAwait(false);
            try
            {
                await stream.WriteAsync(packet, ct).ConfigureAwait(false);
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                writeLock.Release();
            }
        }

        public static async Task<(byte MsgType, byte[] Payload)?> ReadFrameAsync(NetworkStream stream, CancellationToken ct)
        {
            byte[] lenBuf = new byte[4];
            if (!await ReadExactAsync(stream, lenBuf, ct).ConfigureAwait(false)) return null;
            int len = (lenBuf[0] << 24) | (lenBuf[1] << 16) | (lenBuf[2] << 8) | lenBuf[3];
            if (len < 1 || len > 1_048_576) return null;

            byte[] body = new byte[len];
            if (!await ReadExactAsync(stream, body, ct).ConfigureAwait(false)) return null;
            byte type = body[0];
            byte[] payload = len > 1 ? body[1..] : Array.Empty<byte>();
            return (type, payload);
        }

        private static async Task<bool> ReadExactAsync(NetworkStream stream, byte[] buffer, CancellationToken ct)
        {
            int offset = 0;
            while (offset < buffer.Length)
            {
                int n = await stream.ReadAsync(buffer.AsMemory(offset, buffer.Length - offset), ct).ConfigureAwait(false);
                if (n <= 0) return false;
                offset += n;
            }
            return true;
        }
    }
}
