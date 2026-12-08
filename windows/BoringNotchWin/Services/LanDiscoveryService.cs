using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// UDP port 18766 LAN peer discovery implementing BORING_NOTCH_PEER_V1.
    /// Automatically filters virtual/VPN/TUN adapters and runs strictly while LAN transfer is active.
    /// </summary>
    public sealed class LanDiscoveryService : IDisposable
    {
        public const int DiscoveryPort = 18766;
        private const string Magic = "BORING_NOTCH_PEER_V1";

        private readonly ConcurrentDictionary<string, DiscoveredPeer> _peers = new();
        private UdpClient? _udp;
        private CancellationTokenSource? _cts;
        private int _httpPort;
        private string _localIp = "";
        private bool _isRunning;

        public event Action<List<DiscoveredPeer>>? PeersChanged;

        public List<DiscoveredPeer> GetPeers()
        {
            var cutoff = DateTime.UtcNow.AddSeconds(-9);
            foreach (var kv in _peers.ToArray())
            {
                if (kv.Value.LastSeenUtc < cutoff)
                {
                    _peers.TryRemove(kv.Key, out _);
                }
            }
            return _peers.Values.OrderBy(p => p.DeviceName, StringComparer.CurrentCultureIgnoreCase).ToList();
        }

        public void Start(string localIp, int httpPort)
        {
            Stop();

            _localIp = localIp;
            _httpPort = httpPort;
            _cts = new CancellationTokenSource();

            try
            {
                var udp = new UdpClient();
                udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                udp.Client.Bind(new IPEndPoint(IPAddress.Any, DiscoveryPort));
                udp.EnableBroadcast = true;
                _udp = udp;
                _isRunning = true;

                var ct = _cts.Token;
                _ = Task.Run(() => ReceiveLoopAsync(udp, ct), ct);
                _ = Task.Run(() => HeartbeatLoopAsync(ct), ct);
                SendBeacon("probe");
                SendBeacon("announce");
            }
            catch
            {
                // Fallback: even if UDP 18766 is occupied, send-only probe still works via ephemeral socket
                try
                {
                    var udp = new UdpClient { EnableBroadcast = true };
                    _udp = udp;
                    _isRunning = true;
                    var ct = _cts.Token;
                    _ = Task.Run(() => HeartbeatLoopAsync(ct), ct);
                    SendBeacon("announce");
                }
                catch { }
            }
        }

        public void SendProbeNow()
        {
            if (!_isRunning) return;
            SendBeacon("probe");
            SendBeacon("announce");
        }

        public void Stop()
        {
            if (_isRunning)
            {
                try { SendBeacon("bye"); } catch { }
            }

            _isRunning = false;
            try { _cts?.Cancel(); } catch { }
            try { _cts?.Dispose(); } catch { }
            _cts = null;

            try { _udp?.Close(); } catch { }
            try { _udp?.Dispose(); } catch { }
            _udp = null;

            _peers.Clear();
            PeersChanged?.Invoke(new List<DiscoveredPeer>());
        }

        private async Task HeartbeatLoopAsync(CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    await Task.Delay(2500, ct);
                    if (ct.IsCancellationRequested) break;
                    SendBeacon("announce");

                    bool pruned = false;
                    var cutoff = DateTime.UtcNow.AddSeconds(-9);
                    foreach (var kv in _peers.ToArray())
                    {
                        if (kv.Value.LastSeenUtc < cutoff && _peers.TryRemove(kv.Key, out _))
                        {
                            pruned = true;
                        }
                    }
                    if (pruned)
                    {
                        PeersChanged?.Invoke(GetPeers());
                    }
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch { }
            }
        }

        private async Task ReceiveLoopAsync(UdpClient udp, CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    var result = await udp.ReceiveAsync(ct);
                    string json = Encoding.UTF8.GetString(result.Buffer);
                    HandleBeaconJson(json, result.RemoteEndPoint.Address.ToString());
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch (ObjectDisposedException)
                {
                    break;
                }
                catch { }
            }
        }

        public void UpdateLocalIp(string newIp)
        {
            if (string.IsNullOrWhiteSpace(newIp) || newIp == _localIp) return;
            _localIp = newIp;
            if (_httpPort > 0) SendProbeNow();
        }

        public static bool IsPrivateLanIPv4(string? ip)
        {
            if (string.IsNullOrWhiteSpace(ip) || !IPAddress.TryParse(ip, out var addr)) return false;
            if (addr.AddressFamily != AddressFamily.InterNetwork) return false;
            byte[] b = addr.GetAddressBytes();
            if (b[0] == 10) return true;
            if (b[0] == 192 && b[1] == 168) return true;
            if (b[0] == 172 && b[1] >= 16 && b[1] <= 31) return true;
            return false;
        }

        private void HandleBeaconJson(string json, string remoteIp)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                if (!root.TryGetProperty("magic", out var magicEl) || magicEl.GetString() != Magic)
                    return;

                string peerId = root.TryGetProperty("peerId", out var idEl) ? (idEl.GetString() ?? "") : "";
                if (string.IsNullOrWhiteSpace(peerId) ||
                    string.Equals(peerId, SettingsService.Shared.Current.PeerId, StringComparison.OrdinalIgnoreCase))
                {
                    return;
                }

                if (!IsPrivateLanIPv4(remoteIp)) return;

                string type = root.TryGetProperty("type", out var typeEl) ? (typeEl.GetString() ?? "") : "";
                if (type == "bye")
                {
                    if (_peers.TryGetValue(peerId, out var existingBye) && existingBye.Ip == remoteIp)
                    {
                        if (_peers.TryRemove(peerId, out _))
                        {
                            PeersChanged?.Invoke(GetPeers());
                        }
                    }
                    return;
                }

                if (type == "probe")
                {
                    SendBeacon("announce");
                }

                string deviceName = root.TryGetProperty("deviceName", out var nameEl) ? (nameEl.GetString() ?? "灵屿设备") : "灵屿设备";
                if (string.IsNullOrWhiteSpace(deviceName) || deviceName == "Boring Notch") deviceName = "灵屿设备";
                string platform = root.TryGetProperty("platform", out var platEl) ? (platEl.GetString() ?? "macOS") : "macOS";
                int port = root.TryGetProperty("port", out var portEl) && portEl.TryGetInt32(out int p) ? p : 18765;

                // Always trust the real UDP source IP (prevents LAN spoofing / SSRF via forged pkt.ip)
                if (port <= 0 || port > 65535) return;

                var peer = new DiscoveredPeer
                {
                    PeerId = peerId,
                    DeviceName = deviceName,
                    Platform = platform,
                    Ip = remoteIp,
                    Port = port,
                    LastSeenUtc = DateTime.UtcNow
                };

                bool changed = !_peers.TryGetValue(peerId, out var prev)
                    || prev.Ip != remoteIp
                    || prev.Port != port
                    || prev.DeviceName != deviceName
                    || prev.Platform != platform;

                foreach (var kv in _peers)
                {
                    if (!string.Equals(kv.Key, peerId, StringComparison.OrdinalIgnoreCase) &&
                        kv.Value.Ip == remoteIp && kv.Value.Port == port)
                    {
                        _peers.TryRemove(kv.Key, out _);
                        changed = true;
                    }
                }

                _peers[peerId] = peer;
                if (changed)
                {
                    PeersChanged?.Invoke(GetPeers());
                }
            }
            catch { }
        }

        private void SendBeacon(string type)
        {
            if (_udp == null || _httpPort <= 0) return;

            var payload = new
            {
                magic = Magic,
                type,
                peerId = SettingsService.Shared.Current.PeerId,
                deviceName = SettingsService.Shared.Current.DeviceName,
                platform = "Windows",
                ip = _localIp,
                port = _httpPort,
                timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };

            byte[] bytes = Encoding.UTF8.GetBytes(JsonSerializer.Serialize(payload));
            var targets = GetBroadcastEndpoints();
            foreach (var ep in targets)
            {
                try
                {
                    _udp.Send(bytes, bytes.Length, ep);
                }
                catch { }
            }
        }

        public static string DetectBestLanIPv4()
        {
            string? best = null;
            int bestScore = -1;

            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback ||
                    nic.NetworkInterfaceType == NetworkInterfaceType.Tunnel)
                {
                    continue;
                }

                if (IsVirtualOrProxyAdapter(nic.Name, nic.Description))
                    continue;

                var props = nic.GetIPProperties();
                bool hasGateway = props.GatewayAddresses.Any(g =>
                    g.Address.AddressFamily == AddressFamily.InterNetwork &&
                    !IPAddress.IsLoopback(g.Address));

                foreach (var ua in props.UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork) continue;
                    string ip = ua.Address.ToString();
                    if (ip.StartsWith("127.") || ip.StartsWith("169.254.") || ip.StartsWith("198.18.") || ip.StartsWith("198.19.") || ip.StartsWith("100.64."))
                        continue;

                    int score = 0;
                    if (ip.StartsWith("192.168.")) score += 50;
                    else if (ip.StartsWith("10.")) score += 35;
                    else if (IsPrivateLanIPv4(ip)) score += 30;
                    if (hasGateway) score += 30;
                    if (nic.NetworkInterfaceType == NetworkInterfaceType.Ethernet) score += 15;
                    else if (nic.NetworkInterfaceType == NetworkInterfaceType.Wireless80211) score += 12;

                    if (score > bestScore)
                    {
                        bestScore = score;
                        best = ip;
                    }
                }
            }

            return best ?? "127.0.0.1";
        }

        private static List<IPEndPoint> GetBroadcastEndpoints()
        {
            var set = new HashSet<string>();
            var list = new List<IPEndPoint>();

            foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
            {
                if (nic.OperationalStatus != OperationalStatus.Up) continue;
                if (nic.NetworkInterfaceType == NetworkInterfaceType.Loopback ||
                    nic.NetworkInterfaceType == NetworkInterfaceType.Tunnel)
                {
                    continue;
                }
                if (IsVirtualOrProxyAdapter(nic.Name, nic.Description)) continue;

                foreach (var ua in nic.GetIPProperties().UnicastAddresses)
                {
                    if (ua.Address.AddressFamily != AddressFamily.InterNetwork || ua.IPv4Mask == null) continue;
                    string ipStr = ua.Address.ToString();
                    if (ipStr.StartsWith("127.") || ipStr.StartsWith("169.254.") || ipStr.StartsWith("198.18.") || ipStr.StartsWith("198.19.") || ipStr.StartsWith("100.64.")) continue;

                    byte[] ipBytes = ua.Address.GetAddressBytes();
                    byte[] maskBytes = ua.IPv4Mask.GetAddressBytes();
                    byte[] bcast = new byte[4];
                    for (int i = 0; i < 4; i++) bcast[i] = (byte)(ipBytes[i] | ~maskBytes[i]);

                    var bcastAddr = new IPAddress(bcast);
                    if (set.Add(bcastAddr.ToString()))
                    {
                        list.Add(new IPEndPoint(bcastAddr, DiscoveryPort));
                    }
                }
            }

            if (set.Add("255.255.255.255"))
            {
                list.Add(new IPEndPoint(IPAddress.Broadcast, DiscoveryPort));
            }

            // Also unicast probe directly to any LAN peer already known via KVM discovery/pairing
            try
            {
                foreach (var kp in KvmService.Shared.DiscoveredPeers)
                {
                    if (!string.IsNullOrWhiteSpace(kp.Ip) && IPAddress.TryParse(kp.Ip, out var ip) && set.Add(kp.Ip))
                    {
                        list.Add(new IPEndPoint(ip, DiscoveryPort));
                    }
                }
                foreach (var tp in KvmService.Shared.TrustedPeers)
                {
                    if (!string.IsNullOrWhiteSpace(tp.LastIp) && IPAddress.TryParse(tp.LastIp, out var ip) && set.Add(tp.LastIp))
                    {
                        list.Add(new IPEndPoint(ip, DiscoveryPort));
                    }
                }
            }
            catch { }

            return list;
        }

        private static bool IsVirtualOrProxyAdapter(string name, string description)
        {
            string combined = $"{name} {description}".ToLowerInvariant();
            string[] blocked =
            {
                "clash", "mihomo", "sing-box", "v2ray", "wintun", "wireguard", "tailscale",
                "zerotier", "openvpn", "tap-windows", "utun", "tun", "vmware", "virtualbox",
                "vbox", "hyper-v", "vethernet", "wsl", "hamachi", "radmin", "bluetooth"
            };
            return blocked.Any(combined.Contains);
        }

        public void Dispose() => Stop();
    }
}
