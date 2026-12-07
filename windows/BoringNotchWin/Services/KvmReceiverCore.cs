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
        public const byte MsgMouseButton = 0x20;
        public const byte MsgMouseWheel = 0x21;
        public const byte MsgKeyEvent = 0x22;
        public const byte MsgMouseMoveRelTcp = 0x23;
        public const byte MsgMouseMoveAbsTcp = 0x24;
        public const byte MsgClipboardText = 0x30;
        public const byte MsgPing = 0x40;
        public const byte MsgPong = 0x41;

        public static string HmacSha256Hex(string secret, string message)
        {
            using var hmac = new HMACSHA256(Encoding.UTF8.GetBytes(secret));
            byte[] hash = hmac.ComputeHash(Encoding.UTF8.GetBytes(message));
            return Convert.ToHexString(hash).ToLowerInvariant();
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
        private readonly SemaphoreSlim _activeWriteLock = new(1, 1);
        private string _controlledByPeerId = "";
        private string _controlledByPeerName = "";
        private byte[] _activeUdpPrefix = Array.Empty<byte>();
        private uint _lastUdpSeq;
        private bool _isRunning;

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
            lock (_stateLock)
            {
                client = _activeClient;
                stream = _activeStream;
                wasControlled = !string.IsNullOrEmpty(_controlledByPeerId);
                _activeClient = null;
                _activeStream = null;
                _controlledByPeerId = "";
                _controlledByPeerName = "";
                _activeUdpPrefix = Array.Empty<byte>();
            }
            bool ok = false;
            if (stream != null)
            {
                byte[] payload = JsonSerializer.SerializeToUtf8Bytes(new { switchDisplayVcp, reason });
                ok = await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgReleaseRequest, payload, _activeWriteLock, CancellationToken.None).ConfigureAwait(false);
                try { await stream.FlushAsync().ConfigureAwait(false); } catch { }
            }
            try { client?.Close(); } catch { }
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
            lock (_stateLock)
            {
                stream = _activeStream;
            }
            if (stream == null) return;
            await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgClipboardText, utf8, _activeWriteLock, CancellationToken.None).ConfigureAwait(false);
        }

        public void NotifyShutdownToController()
        {
            try
            {
                // Tell Mac to switch monitor back to HDMI 1 (0x11) and reclaim keyboard/mouse!
                SendReleaseToActiveControllerAsync(0x11, "shutdown").GetAwaiter().GetResult();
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

                string type = root.TryGetProperty("type", out var t) ? (t.GetString() ?? "") : "";
                if (type == "bye")
                {
                    if (_peers.TryRemove(peerId, out _)) PeersChanged?.Invoke(GetPeersSnapshot());
                    return;
                }

                string name = root.TryGetProperty("deviceName", out var dn) ? (dn.GetString() ?? "未知设备") : "未知设备";
                string platform = root.TryGetProperty("platform", out var pl) ? (pl.GetString() ?? "macOS") : "macOS";
                string ipField = root.TryGetProperty("ip", out var ipEl) ? (ipEl.GetString() ?? "") : "";
                int tcpPort = root.TryGetProperty("tcpPort", out var tp) && tp.TryGetInt32(out int tVal) && tVal > 0 ? tVal : KvmWireConstants.TcpPort;
                int udpPort = root.TryGetProperty("udpPort", out var up) && up.TryGetInt32(out int uVal) && uVal > 0 ? uVal : KvmWireConstants.UdpPort;
                bool lockCap = root.TryGetProperty("lockScreenCapable", out var lc) && lc.ValueKind == JsonValueKind.True;

                string resolvedIp = !string.IsNullOrWhiteSpace(senderIp) && senderIp != "0.0.0.0" ? senderIp : ipField;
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

                // Keep saved trusted IP fresh
                lock (_stateLock)
                {
                    if (_config.TrustedPeers.TryGetValue(peerId, out var trusted) && trusted.LastIp != resolvedIp)
                    {
                        trusted.LastIp = resolvedIp;
                        trusted.DeviceName = name;
                        KvmConfigStore.Save(_config);
                    }
                }

                PeersChanged?.Invoke(GetPeersSnapshot());
                if (type == "probe") SendDiscoveryBeacon("announce");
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
                        desc.Contains("hyper-v") || desc.Contains("vmware") || desc.Contains("tailscale") || desc.Contains("clash"))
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
                            // No desktop UI listener attached (e.g. Lock Screen before first-time pairing)
                            _pendingPairReplies.TryRemove(reqId, out _);
                            tcs.TrySetResult(false);
                        }

                        var completed = await Task.WhenAny(tcs.Task, Task.Delay(TimeSpan.FromSeconds(45), ct)).ConfigureAwait(false);
                        bool approved = completed == tcs.Task && tcs.Task.Result;
                        _pendingPairReplies.TryRemove(reqId, out _);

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
                        if (!string.Equals(expected, reqHmac, StringComparison.OrdinalIgnoreCase))
                        {
                            byte[] err = JsonSerializer.SerializeToUtf8Bytes(new { ok = false, reason = "密钥校验失败" });
                            await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgAuthResult, err, writeLock, ct).ConfigureAwait(false);
                            return;
                        }

                        authedPeerId = reqPeerId;
                        authedPeerName = string.IsNullOrWhiteSpace(reqName) ? trusted.DeviceName : reqName;
                        authedPlatform = reqPlat;
                    }
                    else
                    {
                        return;
                    }

                    string sessionToken = KvmWireConstants.RandomHex(16);
                    byte[] okBytes = JsonSerializer.SerializeToUtf8Bytes(new
                    {
                        ok = true,
                        sessionToken,
                        udpPort = KvmWireConstants.UdpPort,
                        peerId = cfg.PeerId,
                        deviceName = cfg.DeviceName,
                        platform = "Windows"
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
                        var relFrame = await KvmWireConstants.ReadFrameAsync(stream, handshakeCts.Token).ConfigureAwait(false);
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
                        _controlledByPeerId = authedPeerId;
                        _controlledByPeerName = authedPeerName;
                        _activeUdpPrefix = prefix;
                        _lastUdpSeq = 0;
                    }
                    try { oldClient?.Close(); } catch { }

                    bool entered = false;
                    while (!ct.IsCancellationRequested)
                    {
                        using var readTimeout = CancellationTokenSource.CreateLinkedTokenSource(ct);
                        readTimeout.CancelAfter(TimeSpan.FromSeconds(7));
                        var frame = await KvmWireConstants.ReadFrameAsync(stream, readTimeout.Token).ConfigureAwait(false);
                        if (frame == null) break;

                        byte type = frame.Value.MsgType;
                        byte[] payload = frame.Value.Payload;

                        switch (type)
                        {
                            case KvmWireConstants.MsgEnterControl:
                                entered = true;
                                lock (_absMouseLock) { _absInitialized = false; _hasAbsTarget = false; }
                                ControlledStateChanged?.Invoke(authedPeerId, authedPeerName);
                                ToastMessage?.Invoke($"{authedPeerName} 正在控制本机键鼠");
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
                                            // Execute DDC switch from Windows's active input port (works on Desktop & Lock Screen!)
                                            _ = Task.Run(() => DisplayControlService.Shared.SetInputSource(vcpCode));
                                        }
                                    }
                                    catch { }
                                }
                                break;

                            case KvmWireConstants.MsgReleaseRequest:
                                ParseAndEmitRelease(payload);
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
                                await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgPong, payload, _activeWriteLock, ct).ConfigureAwait(false);
                                break;
                        }
                    }

                    bool shouldReset = false;
                    lock (_stateLock)
                    {
                        if (_activeClient == client)
                        {
                            _activeClient = null;
                            _activeStream = null;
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
                    if (buf.Length < 21 || (buf[8] != 0x01 && buf[8] != 0x02)) continue;
                    byte kind = buf[8];

                    bool accepted = false;
                    lock (_stateLock)
                    {
                        if (_activeClient != null && _activeUdpPrefix.Length == 8)
                        {
                            bool match = true;
                            for (int i = 0; i < 8; i++)
                            {
                                if (buf[i] != _activeUdpPrefix[i]) { match = false; break; }
                            }
                            if (match)
                            {
                                uint seq = ((uint)buf[9] << 24) | ((uint)buf[10] << 16) | ((uint)buf[11] << 8) | buf[12];
                                if (seq > _lastUdpSeq)
                                {
                                    _lastUdpSeq = seq;
                                    accepted = true;
                                }
                            }
                        }
                    }

                    if (!accepted) continue;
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
                    }
                    else
                    {
                        _injectSignal.WaitOne(250);
                        // Check for desktop switch (e.g. Win+L lock screen) ONLY while cursor is idle!
                        if ((DateTime.UtcNow - _lastMouseMoveUtc).TotalMilliseconds > 800)
                        {
                            EnsureActiveInputDesktop(force: false);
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
            if (!force && (now - _lastDesktopSwitchCheck).TotalMilliseconds < 2500) return;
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

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr OpenInputDesktop(uint dwFlags, bool fInherit, uint dwDesiredAccess);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool SetThreadDesktop(IntPtr hDesktop);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool CloseDesktop(IntPtr hDesktop);
    }
}
