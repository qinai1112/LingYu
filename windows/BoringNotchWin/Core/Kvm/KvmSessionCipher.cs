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
    internal sealed class KvmSessionCipher : IDisposable
    {
        private readonly AesGcm _aes;
        private readonly byte[] _sendDirTag;
        private readonly byte[] _recvDirTag;
        private readonly object _lock = new();
        private ulong _sendCounter;
        private ulong _recvMaxCounter;
        private bool _disposed;

        public KvmSessionCipher(byte[] key, bool isHost)
        {
            _aes = new AesGcm(key, 16);
            // Host -> Client: "C2S!", Client -> Host: "S2C!"
            _sendDirTag = isHost ? new byte[] { 0x43, 0x32, 0x53, 0x21 } : new byte[] { 0x53, 0x32, 0x43, 0x21 };
            _recvDirTag = isHost ? new byte[] { 0x53, 0x32, 0x43, 0x21 } : new byte[] { 0x43, 0x32, 0x53, 0x21 };
        }

        public byte[]? SealFrame(byte innerType, byte[] innerPayload)
        {
            lock (_lock)
            {
                if (_disposed) return null;
                _sendCounter++;
                ulong ctr = _sendCounter;

                byte[] nonce = new byte[12];
                Buffer.BlockCopy(_sendDirTag, 0, nonce, 0, 4);
                for (int i = 0; i < 8; i++)
                    nonce[4 + i] = (byte)((ctr >> (56 - i * 8)) & 0xFF);

                byte[] plain = new byte[1 + innerPayload.Length];
                plain[0] = innerType;
                if (innerPayload.Length > 0)
                    Buffer.BlockCopy(innerPayload, 0, plain, 1, innerPayload.Length);

                byte[] ciphertext = new byte[plain.Length];
                byte[] tag = new byte[16];
                try
                {
                    _aes.Encrypt(nonce, plain, ciphertext, tag);
                }
                catch
                {
                    return null;
                }

                byte[] result = new byte[12 + ciphertext.Length + 16];
                Buffer.BlockCopy(nonce, 0, result, 0, 12);
                Buffer.BlockCopy(ciphertext, 0, result, 12, ciphertext.Length);
                Buffer.BlockCopy(tag, 0, result, 12 + ciphertext.Length, 16);
                return result;
            }
        }

        public (byte MsgType, byte[] Payload)? OpenFrame(byte[] encryptedPayload)
        {
            if (encryptedPayload.Length < 12 + 1 + 16) return null;
            lock (_lock)
            {
                if (_disposed) return null;
                for (int i = 0; i < 4; i++)
                {
                    if (encryptedPayload[i] != _recvDirTag[i]) return null;
                }

                ulong ctr = 0;
                for (int i = 0; i < 8; i++)
                    ctr = (ctr << 8) | encryptedPayload[4 + i];
                if (ctr <= _recvMaxCounter) return null;

                int cipherLen = encryptedPayload.Length - 12 - 16;
                var nonce = encryptedPayload.AsSpan(0, 12);
                var ciphertext = encryptedPayload.AsSpan(12, cipherLen);
                var tag = encryptedPayload.AsSpan(12 + cipherLen, 16);
                byte[] plain = new byte[cipherLen];

                try
                {
                    _aes.Decrypt(nonce, ciphertext, tag, plain);
                }
                catch
                {
                    return null;
                }

                _recvMaxCounter = ctr;
                byte innerType = plain[0];
                byte[] innerPayload = plain.Length > 1 ? plain[1..] : Array.Empty<byte>();
                return (innerType, innerPayload);
            }
        }

        public byte[]? SealUdpMouse(byte[] prefix, uint seq, float nx, float ny)
        {
            if (prefix.Length != 8) return null;
            lock (_lock)
            {
                if (_disposed) return null;
                byte[] header = new byte[13];
                Buffer.BlockCopy(prefix, 0, header, 0, 8);
                header[8] = 0x03; // Encrypted absolute cursor
                header[9] = (byte)((seq >> 24) & 0xFF);
                header[10] = (byte)((seq >> 16) & 0xFF);
                header[11] = (byte)((seq >> 8) & 0xFF);
                header[12] = (byte)(seq & 0xFF);

                byte[] nonce = new byte[12];
                nonce[0] = 0x55; nonce[1] = 0x44; nonce[2] = 0x50; nonce[3] = 0x4D; // "UDPM"
                nonce[4] = prefix[0]; nonce[5] = prefix[1]; nonce[6] = prefix[2]; nonce[7] = prefix[3];
                nonce[8] = header[9]; nonce[9] = header[10]; nonce[10] = header[11]; nonce[11] = header[12];

                byte[] plain = new byte[12];
                uint nxBits = BitConverter.SingleToUInt32Bits(nx);
                uint nyBits = BitConverter.SingleToUInt32Bits(ny);
                plain[0] = (byte)((nxBits >> 24) & 0xFF); plain[1] = (byte)((nxBits >> 16) & 0xFF);
                plain[2] = (byte)((nxBits >> 8) & 0xFF); plain[3] = (byte)(nxBits & 0xFF);
                plain[4] = (byte)((nyBits >> 24) & 0xFF); plain[5] = (byte)((nyBits >> 16) & 0xFF);
                plain[6] = (byte)((nyBits >> 8) & 0xFF); plain[7] = (byte)(nyBits & 0xFF);

                byte[] ct = new byte[12];
                byte[] tag = new byte[16];
                try
                {
                    _aes.Encrypt(nonce, plain, ct, tag, header);
                }
                catch
                {
                    return null;
                }

                byte[] packet = new byte[41];
                Buffer.BlockCopy(header, 0, packet, 0, 13);
                Buffer.BlockCopy(ct, 0, packet, 13, 12);
                Buffer.BlockCopy(tag, 0, packet, 25, 16);
                return packet;
            }
        }

        public (float Nx, float Ny)? OpenUdpMouse(byte[] packet)
        {
            if (packet.Length < 41 || packet[8] != 0x03) return null;
            lock (_lock)
            {
                if (_disposed) return null;
                var header = packet.AsSpan(0, 13);
                Span<byte> nonce = stackalloc byte[12];
                nonce[0] = 0x55; nonce[1] = 0x44; nonce[2] = 0x50; nonce[3] = 0x4D;
                nonce[4] = packet[0]; nonce[5] = packet[1]; nonce[6] = packet[2]; nonce[7] = packet[3];
                nonce[8] = packet[9]; nonce[9] = packet[10]; nonce[10] = packet[11]; nonce[11] = packet[12];

                var ct = packet.AsSpan(13, 12);
                var tag = packet.AsSpan(25, 16);
                Span<byte> plain = stackalloc byte[12];
                try
                {
                    _aes.Decrypt(nonce, ct, tag, plain, header);
                }
                catch
                {
                    return null;
                }

                uint nxBits = ((uint)plain[0] << 24) | ((uint)plain[1] << 16) | ((uint)plain[2] << 8) | plain[3];
                uint nyBits = ((uint)plain[4] << 24) | ((uint)plain[5] << 16) | ((uint)plain[6] << 8) | plain[7];
                return (BitConverter.UInt32BitsToSingle(nxBits), BitConverter.UInt32BitsToSingle(nyBits));
            }
        }

        public void Dispose()
        {
            lock (_lock)
            {
                if (_disposed) return;
                _disposed = true;
                _aes.Dispose();
            }
        }
    }

    public sealed class KvmPairPromptArgs
    {
        public string RequestId { get; set; } = "";
        public string PeerId { get; set; } = "";
        public string DeviceName { get; set; } = "";
        public string Platform { get; set; } = "macOS";
        public string Pin { get; set; } = "";
        public string Secret { get; set; } = "";
    }
}
