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

    /// <summary>
    /// Core KVM Receiver + Discovery + Desktop-Aware SendInput Injector.
    /// Runs inside --kvm-agent (Session 1 SYSTEM, supporting Windows Lock Screen & UAC)
    /// OR in-process inside desktop BoringNotchWin (Portable fallback).
    /// </summary>
    internal sealed class KvmReceiverCore : IDisposable
    {
        private readonly bool _isServiceAgent;
        private readonly object _stateLock = new();
        private readonly ConcurrentDictionary<string, KvmDiscoveredPeerRecord> _peers = new();
        private readonly ConcurrentDictionary<string, TaskCompletionSource<bool>> _pendingPairReplies = new();

        private KvmConfigData _config;
        private CancellationTokenSource? _cts;
        private UdpClient? _discoveryUdp;
        private TcpListener? _tcpListener;
        private UdpClient? _udpMouseRecv;

        // Active incoming controller session (remote peer controlling THIS Windows PC)
        private TcpClient? _activeClient;
        private NetworkStream? _activeStream;
        private KvmSessionCipher? _activeCipher;
        private string _activeRemoteIp = "";
        private readonly SemaphoreSlim _activeWriteLock = new(1, 1);
        private string _controlledByPeerId = "";
        private string _controlledByPeerName = "";
        private byte[] _activeUdpPrefix = Array.Empty<byte>();
        private uint _lastUdpSeq;
        private bool _isRunning;
        private bool _isPairPromptInFlight;
        private readonly Dictionary<string, DateTime> _pairCooldownByIp = new();
        private DateTime _lastProbeReplyUtc = DateTime.MinValue;

        // Dedicated desktop-aware SendInput worker thread (owns NO windows so SetThreadDesktop always succeeds!)
        private readonly ConcurrentQueue<Action> _injectQueue = new();
        private readonly AutoResetEvent _injectSignal = new(false);
        private volatile bool _injectStopRequested;
        private Thread? _injectThread;
        private readonly HashSet<ushort> _heldHidKeys = new();
        private uint _heldButtonMask;
        private float _accumDx;
        private float _accumDy;
        private readonly object _absMouseLock = new();
        private float _curNormX = 0.5f;
        private float _curNormY = 0.5f;
        private float _targetNormX = 0.5f;
        private float _targetNormY = 0.5f;
        private bool _hasAbsTarget;
        private bool _absInitialized;
        private DateTime _lastDesktopSwitchCheck = DateTime.MinValue;
        private DateTime _lastMouseMoveUtc = DateTime.MinValue;
        private IntPtr _currentDesktopHandle = IntPtr.Zero;

        public event Action<List<KvmDiscoveredPeerRecord>>? PeersChanged;
        public event Action<string, string>? ControlledStateChanged; // (peerId, peerName) — empty when idle
        public event Action<KvmPairPromptArgs>? PairPromptRequested;
        public event Action<string>? RemoteClipboardReceived;
        public event Action<int, string>? ReleaseLocalHostRequested; // (switchDisplayVcp, reason)
        public event Action<string>? ToastMessage;
        public event Action? ConfigUpdated;

        public bool IsLockScreenCapable => _isServiceAgent;
        public string ControlledByPeerId { get { lock (_stateLock) return _controlledByPeerId; } }
        public string ControlledByPeerName { get { lock (_stateLock) return _controlledByPeerName; } }

        public KvmReceiverCore(bool isServiceAgent)
        {
            _isServiceAgent = isServiceAgent;
            _config = KvmConfigStore.Load();
        }

        public void ReloadConfig()
        {
            lock (_stateLock)
            {
                _config = KvmConfigStore.Load();
            }
            ConfigUpdated?.Invoke();
        }

        public List<KvmDiscoveredPeerRecord> GetPeersSnapshot()
        {
            double cutoff = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - 11;
            foreach (var kv in _peers.ToArray())
            {
                if (kv.Value.LastSeenUnix < cutoff)
                {
                    _peers.TryRemove(kv.Key, out _);
                }
            }
            return _peers.Values.OrderBy(p => p.DeviceName, StringComparer.CurrentCultureIgnoreCase).ToList();
        }

        public void Start()
        {
            lock (_stateLock)
            {
                if (_isRunning) return;
                _isRunning = true;
                _config = KvmConfigStore.Load();
                _cts = new CancellationTokenSource();
            }

            StartInjectorThread();
            var ct = _cts!.Token;
            _ = Task.Run(() => RunDiscoveryAsync(ct), ct);
            _ = Task.Run(() => RunTcpServerAsync(ct), ct);
            _ = Task.Run(() => RunUdpMouseReceiverAsync(ct), ct);
        }

        public void Stop()
        {
            lock (_stateLock)
            {
                if (!_isRunning) return;
                _isRunning = false;
            }

            try { SendDiscoveryBeacon("bye"); } catch { }
            try { _cts?.Cancel(); } catch { }
            try { _discoveryUdp?.Close(); } catch { }
            try { _tcpListener?.Stop(); } catch { }
            try { _udpMouseRecv?.Close(); } catch { }
            try { _activeClient?.Close(); } catch { }

            EnqueueInject(ReleaseAllHeldInputsOnInjectorThread);
            _injectStopRequested = true;
            try { _injectSignal.Set(); } catch { }
            try { _injectThread?.Join(500); } catch { }

            try { _cts?.Dispose(); } catch { }
            _cts = null;
        }

        public void ProbePeersNow()
        {
            try
            {
                SendDiscoveryBeacon("probe");
                SendDiscoveryBeacon("announce");
            }
            catch { }
        }

        public void ResolvePairPrompt(string requestId, bool approved)
        {
            if (_pendingPairReplies.TryRemove(requestId, out var tcs))
            {
                tcs.TrySetResult(approved);
            }
        }

        public async Task<bool> SendReleaseToActiveControllerAsync(int switchDisplayVcp, string reason)
        {
            TcpClient? client;
            NetworkStream? stream;
            bool wasControlled;
            KvmSessionCipher? cipher;
            lock (_stateLock)
            {
                client = _activeClient;
                stream = _activeStream;
                cipher = _activeCipher;
                wasControlled = !string.IsNullOrEmpty(_controlledByPeerId);
                _activeClient = null;
                _activeStream = null;
                _activeCipher = null;
                _activeRemoteIp = "";
                _controlledByPeerId = "";
                _controlledByPeerName = "";
                _activeUdpPrefix = Array.Empty<byte>();
            }
            bool ok = false;
            if (stream != null)
            {
                byte[] payload = JsonSerializer.SerializeToUtf8Bytes(new { switchDisplayVcp, reason });
                ok = await KvmWireConstants.SendSessionFrameAsync(stream, KvmWireConstants.MsgReleaseRequest, payload, cipher, _activeWriteLock, CancellationToken.None).ConfigureAwait(false);
                try { await stream.FlushAsync().ConfigureAwait(false); } catch { }
            }
            try { client?.Close(); } catch { }
            try { cipher?.Dispose(); } catch { }
            EnqueueInject(ReleaseAllHeldInputsOnInjectorThread);
            if (wasControlled)
            {
                ControlledStateChanged?.Invoke("", "");
            }
            return ok;
        }

        public async Task SendClipboardToActiveControllerAsync(string text)
        {
            if (string.IsNullOrEmpty(text)) return;
            byte[] utf8 = Encoding.UTF8.GetBytes(text);
            if (utf8.Length > 512 * 1024) return;
            NetworkStream? stream;
            KvmSessionCipher? cipher;
            lock (_stateLock)
            {
                stream = _activeStream;
                cipher = _activeCipher;
            }
            if (stream == null) return;
            await KvmWireConstants.SendSessionFrameAsync(stream, KvmWireConstants.MsgClipboardText, utf8, cipher, _activeWriteLock, CancellationToken.None).ConfigureAwait(false);
        }

        public void NotifyShutdownToController()
        {
            try
            {
                int vcp = 0;
                lock (_stateLock)
                {
                    if (_config.LinkDisplaySwitch && _config.RemoteInputSource > 0)
                        vcp = _config.RemoteInputSource;
                }
                SendReleaseToActiveControllerAsync(vcp, "shutdown").GetAwaiter().GetResult();
            }
            catch { }
        }

        // MARK: - UDP Discovery (Port 18767)

        private async Task RunDiscoveryAsync(CancellationToken ct)
        {
            try
            {
                var udp = new UdpClient();
                udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                udp.Client.Bind(new IPEndPoint(IPAddress.Any, KvmWireConstants.DiscoveryPort));
                udp.EnableBroadcast = true;
                _discoveryUdp = udp;

                _ = Task.Run(() => DiscoveryHeartbeatLoopAsync(ct), ct);
                SendDiscoveryBeacon("probe");
                SendDiscoveryBeacon("announce");

                while (!ct.IsCancellationRequested)
                {
                    var res = await udp.ReceiveAsync(ct).ConfigureAwait(false);
                    HandleDiscoveryJson(Encoding.UTF8.GetString(res.Buffer), res.RemoteEndPoint.Address.ToString());
                }
            }
            catch { }
        }

        private async Task DiscoveryHeartbeatLoopAsync(CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    await Task.Delay(3000, ct).ConfigureAwait(false);
                    if (ct.IsCancellationRequested) break;
                    SendDiscoveryBeacon("announce");

                    bool pruned = false;
                    double cutoff = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - 11;
                    foreach (var kv in _peers.ToArray())
                    {
                        if (kv.Value.LastSeenUnix < cutoff && _peers.TryRemove(kv.Key, out _))
                        {
                            pruned = true;
                        }
                    }
                    if (pruned) PeersChanged?.Invoke(GetPeersSnapshot());
                }
                catch { break; }
            }
        }

        private void SendDiscoveryBeacon(string type)
        {
            var udp = _discoveryUdp;
            if (udp == null) return;

            KvmConfigData cfg;
            lock (_stateLock) cfg = _config;
            if (!cfg.Enabled && type != "bye") return;

            string localIp = LanDiscoveryService.DetectBestLanIPv4();
            byte[] payload = JsonSerializer.SerializeToUtf8Bytes(new
            {
                magic = KvmWireConstants.Magic,
                type,
                peerId = cfg.PeerId,
                deviceName = cfg.DeviceName,
                platform = "Windows",
                ip = localIp,
                tcpPort = KvmWireConstants.TcpPort,
                udpPort = KvmWireConstants.UdpPort,
                lockScreenCapable = _isServiceAgent
            });

            var targets = new HashSet<string>(StringComparer.OrdinalIgnoreCase) { "255.255.255.255" };
            foreach (var bcast in GetLanBroadcastAddresses()) targets.Add(bcast);
            foreach (var tp in cfg.TrustedPeers.Values)
            {
                if (!string.IsNullOrWhiteSpace(tp.LastIp)) targets.Add(tp.LastIp);
            }

            foreach (string ip in targets)
            {
                try
                {
                    if (IPAddress.TryParse(ip, out var addr))
                    {
                        udp.Send(payload, payload.Length, new IPEndPoint(addr, KvmWireConstants.DiscoveryPort));
                    }
                }
                catch { }
            }
        }

        private void HandleDiscoveryJson(string json, string senderIp)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                if (!root.TryGetProperty("magic", out var m) || m.GetString() != KvmWireConstants.Magic) return;
                string peerId = root.TryGetProperty("peerId", out var pid) ? (pid.GetString() ?? "") : "";
                if (string.IsNullOrWhiteSpace(peerId)) return;

                KvmConfigData cfg;
                lock (_stateLock) cfg = _config;
                if (string.Equals(peerId, cfg.PeerId, StringComparison.OrdinalIgnoreCase)) return;

                string ipField = root.TryGetProperty("ip", out var ipEl) ? (ipEl.GetString() ?? "") : "";
                string resolvedIp = !string.IsNullOrWhiteSpace(senderIp) && senderIp != "0.0.0.0" ? senderIp : ipField;
                if (!LanDiscoveryService.IsPrivateLanIPv4(resolvedIp)) return;

                string type = root.TryGetProperty("type", out var t) ? (t.GetString() ?? "") : "";
                if (type == "bye")
                {
                    if (_peers.TryGetValue(peerId, out var existingBye) && existingBye.Ip == resolvedIp)
                    {
                        if (_peers.TryRemove(peerId, out _)) PeersChanged?.Invoke(GetPeersSnapshot());
                    }
                    return;
                }

                string name = root.TryGetProperty("deviceName", out var dn) ? (dn.GetString() ?? "未知设备") : "未知设备";
                string platform = root.TryGetProperty("platform", out var pl) ? (pl.GetString() ?? "macOS") : "macOS";
                int tcpPort = root.TryGetProperty("tcpPort", out var tp) && tp.TryGetInt32(out int tVal) && tVal > 0 ? tVal : KvmWireConstants.TcpPort;
                int udpPort = root.TryGetProperty("udpPort", out var up) && up.TryGetInt32(out int uVal) && uVal > 0 ? uVal : KvmWireConstants.UdpPort;
                bool lockCap = root.TryGetProperty("lockScreenCapable", out var lc) && lc.ValueKind == JsonValueKind.True;

                bool changed = !_peers.TryGetValue(peerId, out var prev)
                    || prev.Ip != resolvedIp
                    || prev.DeviceName != name
                    || prev.TcpPort != tcpPort
                    || prev.LockScreenCapable != lockCap;

                var rec = new KvmDiscoveredPeerRecord
                {
                    PeerId = peerId,
                    DeviceName = name,
                    Platform = platform,
                    Ip = resolvedIp,
                    TcpPort = tcpPort,
                    UdpPort = udpPort,
                    LockScreenCapable = lockCap,
                    LastSeenUnix = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                };

                _peers[peerId] = rec;

                // Never overwrite TrustedPeers[peerId].LastIp from unauthenticated UDP beacons!
                if (changed)
                {
                    PeersChanged?.Invoke(GetPeersSnapshot());
                }

                if (type == "probe")
                {
                    bool reply;
                    lock (_stateLock)
                    {
                        reply = (DateTime.UtcNow - _lastProbeReplyUtc).TotalSeconds >= 1.5;
                        if (reply) _lastProbeReplyUtc = DateTime.UtcNow;
                    }
                    if (reply) SendDiscoveryBeacon("announce");
                }
            }
            catch { }
        }

        private static List<string> GetLanBroadcastAddresses()
        {
            var result = new List<string>();
            try
            {
                foreach (var ni in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (ni.OperationalStatus != OperationalStatus.Up) continue;
                    if (ni.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel) continue;
                    string desc = (ni.Name + " " + ni.Description).ToLowerInvariant();
                    if (desc.Contains("virtual") || desc.Contains("vpn") || desc.Contains("wintun") ||
                        desc.Contains("hyper-v") || desc.Contains("vethernet") || desc.Contains("wsl") ||
                        desc.Contains("vmware") || desc.Contains("virtualbox") || desc.Contains("docker") ||
                        desc.Contains("tailscale") || desc.Contains("zerotier") || desc.Contains("wireguard") ||
                        desc.Contains("clash") || desc.Contains("mihomo") || desc.Contains("sing-box") ||
                        desc.Contains("warp") || desc.Contains("nordlynx") || desc.Contains("mullvad"))
                        continue;

                    foreach (var uni in ni.GetIPProperties().UnicastAddresses)
                    {
                        if (uni.Address.AddressFamily != AddressFamily.InterNetwork || uni.IPv4Mask == null) continue;
                        byte[] ipB = uni.Address.GetAddressBytes();
                        byte[] maskB = uni.IPv4Mask.GetAddressBytes();
                        if (ipB[0] == 127 || (ipB[0] == 169 && ipB[1] == 254) || (ipB[0] == 198 && (ipB[1] == 18 || ipB[1] == 19)))
                            continue;
                        byte[] bcast = new byte[4];
                        for (int i = 0; i < 4; i++) bcast[i] = (byte)(ipB[i] | ~maskB[i]);
                        result.Add(new IPAddress(bcast).ToString());
                    }
                }
            }
            catch { }
            return result;
        }

        // MARK: - TCP Control & Reliable Input Server (Port 18768)

        private async Task RunTcpServerAsync(CancellationToken ct)
        {
            try
            {
                var listener = new TcpListener(IPAddress.Any, KvmWireConstants.TcpPort);
                listener.Server.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                listener.Start();
                _tcpListener = listener;

                while (!ct.IsCancellationRequested)
                {
                    var client = await listener.AcceptTcpClientAsync(ct).ConfigureAwait(false);
                    _ = Task.Run(() => HandleTcpClientAsync(client, ct), ct);
                }
            }
            catch { }
        }

        private async Task HandleTcpClientAsync(TcpClient client, CancellationToken ct)
        {
            string remoteIp = (client.Client.RemoteEndPoint as IPEndPoint)?.Address.ToString() ?? "";
            using (client)
            {
                try
                {
                    client.NoDelay = true;
                    using var stream = client.GetStream();
                    var writeLock = new SemaphoreSlim(1, 1);

                    KvmConfigData cfg;
                    lock (_stateLock) cfg = _config;

                    string nonce = KvmWireConstants.RandomHex(16);
                    byte[] challengeBytes = JsonSerializer.SerializeToUtf8Bytes(new
                    {
                        peerId = cfg.PeerId,
                        deviceName = cfg.DeviceName,
                        platform = "Windows",
                        nonce
                    });
                    if (!await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgChallenge, challengeBytes, writeLock, ct).ConfigureAwait(false))
                        return;

                    using var handshakeCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    handshakeCts.CancelAfter(TimeSpan.FromSeconds(15));
                    var first = await KvmWireConstants.ReadFrameAsync(stream, handshakeCts.Token).ConfigureAwait(false);
                    if (first == null) return;

                    string authedPeerId = "";
                    string authedPeerName = "";
                    string authedPlatform = "macOS";
                    string authedSecret = "";
                    string clientNonce = "";
                    bool negotiateEnc = false;
                    string role = "control";

                    if (first.Value.MsgType == KvmWireConstants.MsgPairRequest)
                    {
                        using var doc = JsonDocument.Parse(first.Value.Payload);
                        var r = doc.RootElement;
                        string reqPeerId = r.GetProperty("peerId").GetString() ?? "";
                        string reqName = r.GetProperty("deviceName").GetString() ?? "Mac";
                        string reqPlat = r.GetProperty("platform").GetString() ?? "macOS";
                        string reqSecret = r.GetProperty("secret").GetString() ?? "";
                        string reqPin = r.GetProperty("pin").GetString() ?? "";

                        if (string.IsNullOrWhiteSpace(reqPeerId) || reqSecret.Length < 32)
                            return;

                        string? rejectReason = null;
                        lock (_stateLock)
                        {
                            _config = KvmConfigStore.Load();
                            if (_config.OnlyPairedMode)
                                rejectReason = "对方开启了宿舍免打扰（仅响应已配对设备）";
                            else if (_config.TrustedPeers.ContainsKey(reqPeerId))
                                rejectReason = "该设备已配对（如需重新配对请先取消信任）";
                            else if (_isPairPromptInFlight)
                                rejectReason = "对方正在处理另一条配对请求，请稍后再试";
                            else if (_pairCooldownByIp.TryGetValue(remoteIp, out var lastAt) && (DateTime.UtcNow - lastAt).TotalSeconds < 25)
                                rejectReason = "请求过于频繁，请 25 秒后再试";
                            else
                            {
                                _isPairPromptInFlight = true;
                                _pairCooldownByIp[remoteIp] = DateTime.UtcNow;
                            }
                        }

                        if (rejectReason != null)
                        {
                            byte[] err = JsonSerializer.SerializeToUtf8Bytes(new { ok = false, reason = rejectReason });
                            await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgAuthResult, err, writeLock, ct).ConfigureAwait(false);
                            return;
                        }

                        bool approved = false;
                        try
                        {
                            string reqId = Guid.NewGuid().ToString("N");
                            var tcs = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
                            _pendingPairReplies[reqId] = tcs;

                            if (PairPromptRequested != null)
                            {
                                PairPromptRequested.Invoke(new KvmPairPromptArgs
                                {
                                    RequestId = reqId,
                                    PeerId = reqPeerId,
                                    DeviceName = reqName,
                                    Platform = reqPlat,
                                    Pin = reqPin,
                                    Secret = reqSecret
                                });
                            }
                            else
                            {
                                _pendingPairReplies.TryRemove(reqId, out _);
                                tcs.TrySetResult(false);
                            }

                            var completed = await Task.WhenAny(tcs.Task, Task.Delay(TimeSpan.FromSeconds(45), ct)).ConfigureAwait(false);
                            approved = completed == tcs.Task && tcs.Task.Result;
                            _pendingPairReplies.TryRemove(reqId, out _);
                        }
                        finally
                        {
                            lock (_stateLock) { _isPairPromptInFlight = false; }
                        }

                        if (!approved)
                        {
                            byte[] err = JsonSerializer.SerializeToUtf8Bytes(new { ok = false, reason = "对方未批准或当前处于锁屏未登录状态（首次配对请先登录桌面）" });
                            await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgAuthResult, err, writeLock, ct).ConfigureAwait(false);
                            return;
                        }

                        lock (_stateLock)
                        {
                            _config = KvmConfigStore.Load();
                            _config.TrustedPeers[reqPeerId] = new KvmTrustedPeerRecord
                            {
                                PeerId = reqPeerId,
                                DeviceName = reqName,
                                Platform = reqPlat,
                                LastIp = remoteIp,
                                TcpPort = KvmWireConstants.TcpPort,
                                UdpPort = KvmWireConstants.UdpPort,
                                Secret = reqSecret
                            };
                            if (string.IsNullOrWhiteSpace(_config.PreferredPeerId))
                            {
                                _config.PreferredPeerId = reqPeerId;
                            }
                            KvmConfigStore.Save(_config);
                        }
                        ConfigUpdated?.Invoke();

                        authedPeerId = reqPeerId;
                        authedPeerName = reqName;
                        authedPlatform = reqPlat;
                        authedSecret = reqSecret;
                        role = "pair";
                    }
                    else if (first.Value.MsgType == KvmWireConstants.MsgAuth)
                    {
                        using var doc = JsonDocument.Parse(first.Value.Payload);
                        var r = doc.RootElement;
                        string reqPeerId = r.GetProperty("peerId").GetString() ?? "";
                        string reqName = r.TryGetProperty("deviceName", out var dn) ? (dn.GetString() ?? "") : "";
                        string reqPlat = r.TryGetProperty("platform", out var pl) ? (pl.GetString() ?? "macOS") : "macOS";
                        string reqHmac = r.GetProperty("hmac").GetString() ?? "";
                        role = r.TryGetProperty("role", out var rl) ? (rl.GetString() ?? "control") : "control";
                        clientNonce = r.TryGetProperty("clientNonce", out var cn) ? (cn.GetString() ?? "") : "";
                        string encReq = r.TryGetProperty("enc", out var ec) ? (ec.GetString() ?? "") : "";

                        KvmTrustedPeerRecord? trusted;
                        lock (_stateLock)
                        {
                            _config = KvmConfigStore.Load();
                            _config.TrustedPeers.TryGetValue(reqPeerId, out trusted);
                        }

                        if (trusted == null)
                        {
                            byte[] err = JsonSerializer.SerializeToUtf8Bytes(new { ok = false, reason = "未配对设备" });
                            await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgAuthResult, err, writeLock, ct).ConfigureAwait(false);
                            return;
                        }

                        string expected = KvmWireConstants.HmacSha256Hex(trusted.Secret, $"LINGYU_KVM_AUTH:{nonce}:{reqPeerId}");
                        if (!KvmWireConstants.ConstantTimeEquals(expected, reqHmac))
                        {
                            byte[] err = JsonSerializer.SerializeToUtf8Bytes(new { ok = false, reason = "密钥校验失败" });
                            await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgAuthResult, err, writeLock, ct).ConfigureAwait(false);
                            return;
                        }

                        authedPeerId = reqPeerId;
                        authedPeerName = string.IsNullOrWhiteSpace(reqName) ? trusted.DeviceName : reqName;
                        authedPlatform = reqPlat;
                        authedSecret = trusted.Secret;
                        negotiateEnc = encReq == "aes-256-gcm" && !string.IsNullOrEmpty(clientNonce);

                        // Update trusted LastIp only after verified HMAC auth!
                        bool ipUpdated = false;
                        lock (_stateLock)
                        {
                            if (_config.TrustedPeers.TryGetValue(reqPeerId, out var tRec) &&
                                (tRec.LastIp != remoteIp || tRec.DeviceName != authedPeerName))
                            {
                                tRec.LastIp = remoteIp;
                                tRec.DeviceName = authedPeerName;
                                KvmConfigStore.Save(_config);
                                ipUpdated = true;
                            }
                        }
                        if (ipUpdated) ConfigUpdated?.Invoke();
                    }
                    else
                    {
                        return;
                    }

                    string sessionToken = KvmWireConstants.RandomHex(16);
                    string? serverHmac = (!string.IsNullOrEmpty(authedSecret) && !string.IsNullOrEmpty(clientNonce))
                        ? KvmWireConstants.HmacSha256Hex(authedSecret, $"LINGYU_KVM_SERVER_AUTH:{nonce}:{clientNonce}:{sessionToken}")
                        : null;
                    using var sessionCipher = negotiateEnc
                        ? new KvmSessionCipher(KvmWireConstants.DeriveSessionKey(authedSecret, nonce, clientNonce), isHost: false)
                        : null;

                    int vLeft = GetSystemMetrics(76);
                    int vTop = GetSystemMetrics(77);
                    int vW = Math.Max(800, GetSystemMetrics(78));
                    int vH = Math.Max(600, GetSystemMetrics(79));
                    float curNx = 0.5f, curNy = 0.5f;
                    if (Interop.Win32Native.GetCursorPos(out var pt))
                    {
                        curNx = Math.Clamp((pt.X - vLeft) / (float)Math.Max(1, vW - 1), 0f, 1f);
                        curNy = Math.Clamp((pt.Y - vTop) / (float)Math.Max(1, vH - 1), 0f, 1f);
                    }

                    byte[] okBytes = JsonSerializer.SerializeToUtf8Bytes(new
                    {
                        ok = true,
                        sessionToken,
                        udpPort = KvmWireConstants.UdpPort,
                        peerId = cfg.PeerId,
                        deviceName = cfg.DeviceName,
                        platform = "Windows",
                        serverHmac,
                        enc = negotiateEnc ? "aes-256-gcm" : null,
                        screenW = vW,
                        screenH = vH,
                        cursorNormX = curNx,
                        cursorNormY = curNy
                    });
                    if (!await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgAuthResult, okBytes, writeLock, ct).ConfigureAwait(false))
                        return;

                    if (role == "pair")
                    {
                        ToastMessage?.Invoke($"已信任并配对 {authedPeerName}");
                        return;
                    }

                    if (role == "release")
                    {
                        var relFrame = await KvmWireConstants.ReadSessionFrameAsync(stream, sessionCipher, handshakeCts.Token).ConfigureAwait(false);
                        if (relFrame != null && relFrame.Value.MsgType == KvmWireConstants.MsgReleaseRequest)
                        {
                            ParseAndEmitRelease(relFrame.Value.Payload);
                        }
                        return;
                    }

                    // Active remote control session -> tell desktop UI to stop any local outgoing Host control first
                    ReleaseLocalHostRequested?.Invoke(0, "takeover");

                    byte[] prefix = Convert.FromHexString(sessionToken)[..8];
                    TcpClient? oldClient;
                    lock (_stateLock)
                    {
                        oldClient = _activeClient;
                        _activeClient = client;
                        _activeStream = stream;
                        _activeCipher = sessionCipher;
                        _activeRemoteIp = remoteIp;
                        _controlledByPeerId = authedPeerId;
                        _controlledByPeerName = authedPeerName;
                        _activeUdpPrefix = prefix;
                        _lastUdpSeq = 0;
                    }
                    try { oldClient?.Close(); } catch { }

                    bool entered = false;
                    try
                    {
                        while (!ct.IsCancellationRequested)
                        {
                            using var readTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
                            readTimeout.CancelAfter(TimeSpan.FromSeconds(7));
                            var frame = await KvmWireConstants.ReadSessionFrameAsync(stream, sessionCipher, readTimeout.Token).ConfigureAwait(false);
                            if (frame == null) break;

                            byte type = frame.Value.MsgType;
                            byte[] payload = frame.Value.Payload;

                            switch (type)
                            {
                                case KvmWireConstants.MsgEnterControl:
                                    entered = true;
                                    lock (_absMouseLock) { _absInitialized = false; _hasAbsTarget = false; }
                                    ControlledStateChanged?.Invoke(authedPeerId, authedPeerName);
                                    ToastMessage?.Invoke($"{authedPeerName} 正在控制本机键鼠{(sessionCipher != null ? "（已加密）" : "")}");
                                    break;

                                case KvmWireConstants.MsgLeaveControl:
                                    entered = false;
                                    EnqueueInject(ReleaseAllHeldInputsOnInjectorThread);
                                    ControlledStateChanged?.Invoke("", "");
                                    ToastMessage?.Invoke($"{authedPeerName} 已归还控制权");
                                    if (payload.Length > 0)
                                    {
                                        try
                                        {
                                            using var leaveDoc = JsonDocument.Parse(payload);
                                            if (leaveDoc.RootElement.TryGetProperty("switchDisplayVcp", out var sv) &&
                                                sv.TryGetInt32(out int vcpCode) && vcpCode > 0)
                                            {
                                                _ = Task.Run(() => DisplayControlService.Shared.SetInputSource(vcpCode));
                                            }
                                        }
                                        catch { }
                                    }
                                    break;

                                case KvmWireConstants.MsgReleaseRequest:
                                    ParseAndEmitRelease(payload);
                                    break;

                                case KvmWireConstants.MsgSwitchDisplay:
                                    if (payload.Length > 0)
                                    {
                                        try
                                        {
                                            using var swDoc = JsonDocument.Parse(payload);
                                            if (swDoc.RootElement.TryGetProperty("switchDisplayVcp", out var sv) &&
                                                sv.TryGetInt32(out int vcpCode) && vcpCode > 0)
                                            {
                                                _ = Task.Run(() => DisplayControlService.Shared.SetInputSource(vcpCode));
                                            }
                                        }
                                        catch { }
                                    }
                                    break;

                                case KvmWireConstants.MsgMouseButton:
                                    if (payload.Length >= 2)
                                    {
                                        byte btn = payload[0];
                                        bool down = payload[1] != 0;
                                        EnqueueInject(() => InjectMouseButtonOnThread(btn, down));
                                    }
                                    break;

                                case KvmWireConstants.MsgMouseWheel:
                                    if (payload.Length >= 8)
                                    {
                                        int dy = (payload[0] << 24) | (payload[1] << 16) | (payload[2] << 8) | payload[3];
                                        int dx = (payload[4] << 24) | (payload[5] << 16) | (payload[6] << 8) | payload[7];
                                        EnqueueInject(() => InjectMouseWheelOnThread(dy, dx));
                                    }
                                    break;

                                case KvmWireConstants.MsgMouseMoveRelTcp:
                                    if (payload.Length >= 8)
                                    {
                                        float dx = ReadBEFloat(payload, 0);
                                        float dy = ReadBEFloat(payload, 4);
                                        EnqueueInject(() => InjectMouseMoveOnThread(dx, dy));
                                    }
                                    break;

                                case KvmWireConstants.MsgMouseMoveAbsTcp:
                                    if (payload.Length >= 8)
                                    {
                                        float nx = ReadBEFloat(payload, 0);
                                        float ny = ReadBEFloat(payload, 4);
                                        SetAbsMouseTarget(nx, ny);
                                    }
                                    break;

                                case KvmWireConstants.MsgKeyEvent:
                                    if (payload.Length >= 3)
                                    {
                                        ushort hid = (ushort)((payload[0] << 8) | payload[1]);
                                        bool down = payload[2] != 0;
                                        EnqueueInject(() => InjectKeyOnThread(hid, down));
                                    }
                                    break;

                                case KvmWireConstants.MsgClipboardText:
                                    string text = Encoding.UTF8.GetString(payload);
                                    if (!string.IsNullOrEmpty(text))
                                    {
                                        RemoteClipboardReceived?.Invoke(text);
                                    }
                                    break;

                                case KvmWireConstants.MsgPing:
                                    await KvmWireConstants.SendSessionFrameAsync(stream, KvmWireConstants.MsgPong, payload, sessionCipher, _activeWriteLock, ct).ConfigureAwait(false);
                                    break;
                            }
                        }
                    }
                    finally
                    {
                        // ALWAYS run cleanup even on OperationCanceledException (7s timeout) or IOException!
                        bool shouldReset = false;
                        lock (_stateLock)
                        {
                            if (_activeClient == client)
                            {
                                _activeClient = null;
                                _activeStream = null;
                                _activeCipher = null;
                                _activeRemoteIp = "";
                                _controlledByPeerId = "";
                                _controlledByPeerName = "";
                                _activeUdpPrefix = Array.Empty<byte>();
                                shouldReset = entered;
                            }
                        }
                        EnqueueInject(ReleaseAllHeldInputsOnInjectorThread);
                        if (shouldReset)
                        {
                            ControlledStateChanged?.Invoke("", "");
                        }
                    }
                }
                catch { }
            }
        }

        private void ParseAndEmitRelease(byte[] payload)
        {
            int vcp = 0;
            string reason = "remote";
            try
            {
                using var doc = JsonDocument.Parse(payload);
                if (doc.RootElement.TryGetProperty("switchDisplayVcp", out var v) && v.TryGetInt32(out int vInt)) vcp = vInt;
                if (doc.RootElement.TryGetProperty("reason", out var rs)) reason = rs.GetString() ?? "remote";
            }
            catch { }
            ReleaseLocalHostRequested?.Invoke(vcp, reason);
        }

        // MARK: - UDP Fast Mouse Motion Receiver (Port 18769)

        private async Task RunUdpMouseReceiverAsync(CancellationToken ct)
        {
            try
            {
                var udp = new UdpClient();
                udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                udp.Client.ReceiveBufferSize = 512 * 1024;
                udp.Client.Bind(new IPEndPoint(IPAddress.Any, KvmWireConstants.UdpPort));
                _udpMouseRecv = udp;

                while (!ct.IsCancellationRequested)
                {
                    var res = await udp.ReceiveAsync(ct).ConfigureAwait(false);
                    byte[] buf = res.Buffer;
                    if (buf.Length < 21) continue;
                    byte kind = buf[8];
                    if (kind != 0x01 && kind != 0x02 && kind != 0x03) continue;

                    string senderIp = res.RemoteEndPoint.Address.ToString();
                    bool accepted = false;
                    KvmSessionCipher? cipher = null;
                    uint seq = ((uint)buf[9] << 24) | ((uint)buf[10] << 16) | ((uint)buf[11] << 8) | buf[12];
                    lock (_stateLock)
                    {
                        if (_activeClient != null && _activeUdpPrefix.Length == 8 &&
                            (string.IsNullOrEmpty(_activeRemoteIp) || _activeRemoteIp == senderIp))
                        {
                            bool match = true;
                            for (int i = 0; i < 8; i++)
                            {
                                if (buf[i] != _activeUdpPrefix[i]) { match = false; break; }
                            }
                            cipher = _activeCipher;
                            if (match && cipher != null && kind != 0x03) match = false;
                            uint seqDelta = unchecked(seq - _lastUdpSeq);
                            if (match && seq > _lastUdpSeq && seqDelta < 1_000_000)
                            {
                                if (cipher == null) _lastUdpSeq = seq;
                                accepted = true;
                            }
                        }
                    }

                    if (!accepted) continue;
                    if (kind == 0x03)
                    {
                        if (cipher == null) continue;
                        var decrypted = cipher.OpenUdpMouse(buf);
                        if (decrypted == null) continue;
                        lock (_stateLock)
                        {
                            if (seq > _lastUdpSeq) _lastUdpSeq = seq;
                        }
                        SetAbsMouseTarget(decrypted.Value.Nx, decrypted.Value.Ny);
                    }
                    else
                    {
                        float v1 = ReadBEFloat(buf, 13);
                        float v2 = ReadBEFloat(buf, 17);
                        if (kind == 0x02)
                        {
                            SetAbsMouseTarget(v1, v2);
                        }
                        else
                        {
                            EnqueueInject(() => InjectMouseMoveOnThread(v1, v2));
                        }
                    }
                }
            }
            catch { }
        }

        private static float ReadBEFloat(byte[] buf, int offset)
        {
            uint bits = ((uint)buf[offset] << 24) | ((uint)buf[offset + 1] << 16) | ((uint)buf[offset + 2] << 8) | buf[offset + 3];
            return BitConverter.UInt32BitsToSingle(bits);
        }

        // MARK: - Dedicated Desktop-Aware SendInput Worker (Works on Winlogon Lock Screen + UAC + Default Desktop!)

        private void StartInjectorThread()
        {
            _injectStopRequested = false;
            _injectThread = new Thread(InjectorLoop)
            {
                IsBackground = true,
                Name = "LingYuKvmSendInput",
                Priority = ThreadPriority.Highest
            };
            _injectThread.Start();
        }

        private void EnqueueInject(Action action)
        {
            if (!_injectStopRequested)
            {
                _injectQueue.Enqueue(action);
                _injectSignal.Set();
            }
        }

        private void SetAbsMouseTarget(float nx, float ny)
        {
            float cx = Math.Clamp(nx, 0f, 1f);
            float cy = Math.Clamp(ny, 0f, 1f);
            lock (_absMouseLock)
            {
                _targetNormX = cx;
                _targetNormY = cy;
                if (!_absInitialized)
                {
                    _curNormX = cx;
                    _curNormY = cy;
                    _absInitialized = true;
                }
                _hasAbsTarget = true;
            }
            _lastMouseMoveUtc = DateTime.UtcNow;
            _injectSignal.Set();
        }

        private void InjectorLoop()
        {
            try
            {
                EnsureActiveInputDesktop(force: true);
                while (!_injectStopRequested)
                {
                    // Drain discrete actions (clicks, keys, wheel, release) immediately
                    while (_injectQueue.TryDequeue(out var act))
                    {
                        try { act(); } catch { }
                    }

                    // 125Hz smooth micro-interpolation for normalized absolute mouse target
                    bool needMoreSteps = StepAbsMouseSmoothOnThread();

                    if (needMoreSteps)
                    {
                        _injectSignal.WaitOne(7);
                        if (_isServiceAgent && (DateTime.UtcNow - _lastDesktopSwitchCheck).TotalMilliseconds > 350)
                        {
                            EnsureActiveInputDesktop(force: false);
                        }
                    }
                    else
                    {
                        bool hasSession;
                        lock (_stateLock) hasSession = _activeClient != null;
                        if (hasSession)
                        {
                            _injectSignal.WaitOne(250);
                            EnsureActiveInputDesktop(force: false);
                        }
                        else
                        {
                            // Wait indefinitely while no KVM session is active -> 0% idle wakeup!
                            _injectSignal.WaitOne();
                        }
                    }
                }
            }
            catch { }
            finally
            {
                if (_currentDesktopHandle != IntPtr.Zero)
                {
                    CloseDesktop(_currentDesktopHandle);
                    _currentDesktopHandle = IntPtr.Zero;
                }
            }
        }

        private bool StepAbsMouseSmoothOnThread()
        {
            float tx, ty, cx, cy;
            lock (_absMouseLock)
            {
                if (!_hasAbsTarget) return false;
                tx = _targetNormX;
                ty = _targetNormY;
                cx = _curNormX;
                cy = _curNormY;
            }

            float dx = tx - cx;
            float dy = ty - cy;
            float distSq = dx * dx + dy * dy;

            float nextX, nextY;
            bool done;
            if (distSq < 0.00000025f || distSq > 0.12f)
            {
                nextX = tx;
                nextY = ty;
                done = true;
            }
            else
            {
                // Crisp exponential chase (zero overshoot, smooths 15-20ms Wi-Fi clumping into silky 125Hz motion)
                const float alpha = 0.58f;
                nextX = cx + dx * alpha;
                nextY = cy + dy * alpha;
                done = false;
            }

            lock (_absMouseLock)
            {
                _curNormX = nextX;
                _curNormY = nextY;
                if (done && _targetNormX == tx && _targetNormY == ty)
                {
                    _hasAbsTarget = false;
                }
            }

            SendAbsMousePositionOnThread(nextX, nextY);
            return !done;
        }

        private void SnapAbsMouseToTargetOnThread()
        {
            float tx, ty;
            lock (_absMouseLock)
            {
                if (!_absInitialized) return;
                tx = _targetNormX;
                ty = _targetNormY;
                _curNormX = tx;
                _curNormY = ty;
                _hasAbsTarget = false;
            }
            SendAbsMousePositionOnThread(tx, ty);
        }

        private void SendAbsMousePositionOnThread(float nx, float ny)
        {
            int absX = (int)Math.Round(Math.Clamp(nx, 0f, 1f) * 65535.0);
            int absY = (int)Math.Round(Math.Clamp(ny, 0f, 1f) * 65535.0);
            var input = new INPUT
            {
                type = INPUT_MOUSE,
                U = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        dx = absX,
                        dy = absY,
                        dwFlags = MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE | MOUSEEVENTF_VIRTUALDESK,
                        dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                    }
                }
            };
            SendSingleInput(input);
        }

        private void EnsureActiveInputDesktop(bool force)
        {
            var now = DateTime.UtcNow;
            if (!force && (now - _lastDesktopSwitchCheck).TotalMilliseconds < 350) return;
            _lastDesktopSwitchCheck = now;

            IntPtr hDesk = OpenInputDesktop(0, false, DESKTOP_ALL_ACCESS);
            if (hDesk == IntPtr.Zero) return;

            if (SetThreadDesktop(hDesk))
            {
                if (_currentDesktopHandle != IntPtr.Zero && _currentDesktopHandle != hDesk)
                {
                    CloseDesktop(_currentDesktopHandle);
                }
                _currentDesktopHandle = hDesk;
            }
            else
            {
                CloseDesktop(hDesk);
            }
        }

        private void SendSingleInput(INPUT input)
        {
            var arr = new[] { input };
            uint sent = SendInput(1, arr, Marshal.SizeOf<INPUT>());
            if (sent == 0)
            {
                // Desktop may have just transitioned (Default <-> Winlogon Lock Screen / UAC) -> re-bind and retry once!
                EnsureActiveInputDesktop(force: true);
                SendInput(1, arr, Marshal.SizeOf<INPUT>());
            }
        }

        private void InjectMouseMoveOnThread(float dx, float dy)
        {
            _accumDx += dx;
            _accumDy += dy;
            int ix = (int)MathF.Truncate(_accumDx);
            int iy = (int)MathF.Truncate(_accumDy);
            if (ix == 0 && iy == 0) return;
            _accumDx -= ix;
            _accumDy -= iy;

            var input = new INPUT
            {
                type = INPUT_MOUSE,
                U = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        dx = ix,
                        dy = iy,
                        dwFlags = MOUSEEVENTF_MOVE,
                        dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                    }
                }
            };
            SendSingleInput(input);
        }

        private void InjectMouseButtonOnThread(byte button, bool isDown)
        {
            // Ensure cursor snaps to exact final coordinate before clicking!
            SnapAbsMouseToTargetOnThread();

            uint bit = 1u << Math.Min(button, (byte)4);
            if (isDown) _heldButtonMask |= bit; else _heldButtonMask &= ~bit;

            uint flag;
            uint data = 0;
            switch (button)
            {
                case 0: flag = isDown ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP; break;
                case 1: flag = isDown ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP; break;
                case 2: flag = isDown ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP; break;
                case 3: flag = isDown ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP; data = 1; break;
                default: flag = isDown ? MOUSEEVENTF_XDOWN : MOUSEEVENTF_XUP; data = 2; break;
            }

            var input = new INPUT
            {
                type = INPUT_MOUSE,
                U = new InputUnion
                {
                    mi = new MOUSEINPUT
                    {
                        mouseData = data,
                        dwFlags = flag,
                        dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                    }
                }
            };
            SendSingleInput(input);
        }

        private void InjectMouseWheelOnThread(int deltaY, int deltaX)
        {
            if (deltaY != 0)
            {
                SendSingleInput(new INPUT
                {
                    type = INPUT_MOUSE,
                    U = new InputUnion
                    {
                        mi = new MOUSEINPUT
                        {
                            mouseData = unchecked((uint)deltaY),
                            dwFlags = MOUSEEVENTF_WHEEL,
                            dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                        }
                    }
                });
            }
            if (deltaX != 0)
            {
                SendSingleInput(new INPUT
                {
                    type = INPUT_MOUSE,
                    U = new InputUnion
                    {
                        mi = new MOUSEINPUT
                        {
                            mouseData = unchecked((uint)deltaX),
                            dwFlags = MOUSEEVENTF_HWHEEL,
                            dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                        }
                    }
                });
            }
        }

        private void InjectKeyOnThread(ushort hid, bool isDown)
        {
            if (!KvmHidMap.HidToVk.TryGetValue(hid, out int vk)) return;
            if (isDown) _heldHidKeys.Add(hid); else _heldHidKeys.Remove(hid);

            uint scan = MapVirtualKeyW((uint)vk, 0);
            uint flags = isDown ? 0u : KEYEVENTF_KEYUP;
            if (KvmHidMap.IsExtendedHidKey(hid)) flags |= KEYEVENTF_EXTENDEDKEY;

            ushort wVk = (ushort)vk;
            ushort wScan = (ushort)(scan & 0xFF);
            if (wScan != 0 && vk is not (0x5B or 0x5C))
            {
                flags |= KEYEVENTF_SCANCODE;
            }

            SendSingleInput(new INPUT
            {
                type = INPUT_KEYBOARD,
                U = new InputUnion
                {
                    ki = new KEYBDINPUT
                    {
                        wVk = (flags & KEYEVENTF_SCANCODE) != 0 ? (ushort)0 : wVk,
                        wScan = wScan,
                        dwFlags = flags,
                        dwExtraInfo = KvmWireConstants.SyntheticExtraInfo
                    }
                }
            });
        }

        private void ReleaseAllHeldInputsOnInjectorThread()
        {
            foreach (ushort hid in _heldHidKeys.ToArray())
            {
                InjectKeyOnThread(hid, false);
            }
            _heldHidKeys.Clear();

            uint mask = _heldButtonMask;
            _heldButtonMask = 0;
            for (byte b = 0; b < 5; b++)
            {
                if ((mask & (1u << b)) != 0)
                {
                    InjectMouseButtonOnThread(b, false);
                }
            }
        }

        public void Dispose() => Stop();

        // MARK: - Win32 SendInput & Desktop Switching P/Invoke

        private const uint INPUT_MOUSE = 0;
        private const uint INPUT_KEYBOARD = 1;
        private const uint MOUSEEVENTF_MOVE = 0x0001;
        private const uint MOUSEEVENTF_LEFTDOWN = 0x0002;
        private const uint MOUSEEVENTF_LEFTUP = 0x0004;
        private const uint MOUSEEVENTF_RIGHTDOWN = 0x0008;
        private const uint MOUSEEVENTF_RIGHTUP = 0x0010;
        private const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
        private const uint MOUSEEVENTF_MIDDLEUP = 0x0040;
        private const uint MOUSEEVENTF_XDOWN = 0x0080;
        private const uint MOUSEEVENTF_XUP = 0x0100;
        private const uint MOUSEEVENTF_WHEEL = 0x0800;
        private const uint MOUSEEVENTF_HWHEEL = 0x01000;
        private const uint MOUSEEVENTF_VIRTUALDESK = 0x4000;
        private const uint MOUSEEVENTF_ABSOLUTE = 0x8000;
        private const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
        private const uint KEYEVENTF_KEYUP = 0x0002;
        private const uint KEYEVENTF_SCANCODE = 0x0008;
        private const uint DESKTOP_ALL_ACCESS = 0x000F01FF;

        [StructLayout(LayoutKind.Sequential)]
        private struct INPUT
        {
            public uint type;
            public InputUnion U;
        }

        [StructLayout(LayoutKind.Explicit)]
        private struct InputUnion
        {
            [FieldOffset(0)] public MOUSEINPUT mi;
            [FieldOffset(0)] public KEYBDINPUT ki;
            [FieldOffset(0)] public HARDWAREINPUT hi;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MOUSEINPUT
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public UIntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct KEYBDINPUT
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public UIntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct HARDWAREINPUT
        {
            public uint uMsg;
            public ushort wParamL;
            public ushort wParamH;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint nInputs, INPUT[] pInputs, int cbSize);

        [DllImport("user32.dll")]
        private static extern uint MapVirtualKeyW(uint uCode, uint uMapType);

        [DllImport("user32.dll")]
        private static extern int GetSystemMetrics(int nIndex);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr OpenInputDesktop(uint dwFlags, bool fInherit, uint dwDesiredAccess);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool SetThreadDesktop(IntPtr hDesktop);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool CloseDesktop(IntPtr hDesktop);
    }
}
