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
    internal sealed partial class KvmReceiverCore
    {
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

    }
}
