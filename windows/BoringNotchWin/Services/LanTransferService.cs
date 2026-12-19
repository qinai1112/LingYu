using System;
using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed class LanTransferService : IDisposable
    {
        private const int ChunkSize = 524_288; // 512 KB high-speed LAN streaming chunks
        private const int MaxHeaderBytes = 32_768;
        private const int MaxTextPayloadBytes = 2 * 1024 * 1024;
        private const int MaxHistoryItems = 60;
        private const int MaxConcurrentClients = 16;

        private static readonly JsonSerializerOptions HistoryJsonOpts = new() { WriteIndented = false };
        private static readonly string HistoryStorePath = Path.Combine(AppPaths.LocalDataDir, "transfer_history.json");

        private static readonly HashSet<string> SafePreviewExtensions = new(StringComparer.OrdinalIgnoreCase)
        {
            ".png", ".jpg", ".jpeg", ".webp", ".gif"
        };

        private static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
        {
            ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".heic", ".heif", ".tif", ".tiff"
        };

        private static readonly HashSet<string> WindowsReservedNames = new(StringComparer.OrdinalIgnoreCase)
        {
            "CON", "PRN", "AUX", "NUL",
            "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
            "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
        };

        // Bypass HTTP/SOCKS proxies AND bind directly to physical LAN IPv4 for RFC1918 targets (immune to TUN VPN!)
        private static readonly HttpClient OutgoingHttp = new HttpClient(new SocketsHttpHandler
        {
            UseProxy = false,
            AutomaticDecompression = DecompressionMethods.None,
            ConnectTimeout = TimeSpan.FromSeconds(5),
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
            ConnectCallback = async (context, ct) =>
            {
                var sock = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp)
                {
                    NoDelay = true
                };
                try
                {
                    if (LanDiscoveryService.IsPrivateLanIPv4(context.DnsEndPoint.Host))
                    {
                        string localLan = LanDiscoveryService.DetectBestLanIPv4();
                        if (LanDiscoveryService.IsPrivateLanIPv4(localLan) && IPAddress.TryParse(localLan, out var localAddr))
                        {
                            try { sock.Bind(new IPEndPoint(localAddr, 0)); } catch { }
                        }
                    }
                    await sock.ConnectAsync(context.DnsEndPoint.Host, context.DnsEndPoint.Port, ct).ConfigureAwait(false);
                    return new NetworkStream(sock, ownsSocket: true);
                }
                catch
                {
                    sock.Dispose();
                    throw;
                }
            }
        })
        {
            Timeout = Timeout.InfiniteTimeSpan
        };

        public static LanTransferService Shared { get; } = new LanTransferService();

        private sealed class TransferItemRecord
        {
            public string Id { get; set; } = "";
            public string Kind { get; set; } = "receivedFile";
            public string Title { get; set; } = "";
            public string? FilePath { get; set; }
            public long FileSize { get; set; }
            public string? Text { get; set; }
            public string? SenderName { get; set; }
            public string? SenderPlatform { get; set; }
            public double Timestamp { get; set; }
        }

        private readonly object _lock = new();
        private readonly object _saveLock = new();
        private readonly List<TransferItemModel> _items = new();
        private readonly LanDiscoveryService _discovery = new();
        private readonly SemaphoreSlim _clientSlots = new(MaxConcurrentClients, MaxConcurrentClients);

        private TcpListener? _listener;
        private CancellationTokenSource? _cts;
        private CancellationTokenSource? _outgoingCts;
        private int _revision;
        private string _sessionToken = "";

        public bool IsRunning { get; private set; }
        public string ServerIp { get; private set; } = "";
        public int ServerPort { get; private set; }
        public string ServerUrl => (IsRunning && ServerPort > 0)
            ? (string.IsNullOrEmpty(_sessionToken) ? $"http://{ServerIp}:{ServerPort}" : $"http://{ServerIp}:{ServerPort}/?t={_sessionToken}")
            : "";
        public TransferProgressModel? ActiveTransfer { get; private set; }
        public List<DiscoveredPeer> DiscoveredPeers => _discovery.GetPeers();

        public event Action? StateChanged;
        public event Action? TransferProgressChanged;
        public event Action<string>? IncomingToast;

        private LanTransferService()
        {
            LoadHistoryFromDisk();
            _discovery.PeersChanged += _ => StateChanged?.Invoke();
            NetworkChange.NetworkAddressChanged += (_, _) => RefreshNetworkIp();
        }

        public void RefreshNetworkIp()
        {
            if (!IsRunning) return;
            string detected = LanDiscoveryService.DetectBestLanIPv4();
            if (string.IsNullOrWhiteSpace(detected) || detected == ServerIp) return;
            ServerIp = detected;
            lock (_lock) { _revision++; }
            _discovery.UpdateLocalIp(detected);
            StateChanged?.Invoke();
        }

        public void CancelActiveTransfer()
        {
            try { _outgoingCts?.Cancel(); } catch { }
            ActiveTransfer = null;
            TransferProgressChanged?.Invoke();
            StateChanged?.Invoke();
        }

        public bool RemoveItem(string itemId)
        {
            bool removed;
            lock (_lock)
            {
                int before = _items.Count;
                _items.RemoveAll(x => x.Id == itemId);
                removed = _items.Count != before;
                if (removed) _revision++;
            }
            if (removed)
            {
                SaveHistoryToDisk();
                StateChanged?.Invoke();
            }
            return removed;
        }

        private static void CleanupOrphanedPartFiles(string dir)
        {
            try
            {
                foreach (string f in Directory.EnumerateFiles(dir, ".bn_upload_*.part"))
                {
                    try { File.Delete(f); } catch { }
                }
            }
            catch { }
        }

        public List<TransferItemModel> GetItemsSnapshot()
        {
            lock (_lock)
            {
                return _items.ToList();
            }
        }

        public bool StartServer(out string error)
        {
            error = "";
            if (IsRunning) return true;

            int basePort = SettingsService.Shared.Current.TransferPreferredPort;
            if (basePort < 1024 || basePort > 65000) basePort = 18765;

            TcpListener? bound = null;
            int actualPort = 0;

            for (int offset = 0; offset <= 16; offset++)
            {
                int candidate = offset == 16 ? 0 : basePort + offset;
                try
                {
                    var tcp = new TcpListener(IPAddress.Any, candidate);
                    tcp.Start();
                    actualPort = ((IPEndPoint)tcp.LocalEndpoint).Port;
                    bound = tcp;
                    break;
                }
                catch (Exception ex)
                {
                    error = ex.Message;
                }
            }

            if (bound == null || actualPort <= 0)
            {
                if (string.IsNullOrWhiteSpace(error)) error = "无法绑定局域网监听端口";
                return false;
            }

            string saveDir = SettingsService.Shared.EnsureTransferSaveDirectory();
            CleanupOrphanedPartFiles(saveDir);
            string ip = LanDiscoveryService.DetectBestLanIPv4();

            _listener = bound;
            _cts = new CancellationTokenSource();
            _sessionToken = KvmWireConstants.RandomHex(12);
            ServerIp = ip;
            ServerPort = actualPort;
            IsRunning = true;
            lock (_lock) { _revision++; }

            _discovery.Start(ip, actualPort);
            var ct = _cts.Token;
            _ = Task.Run(() => AcceptLoopAsync(bound, ct), ct);

            StateChanged?.Invoke();
            return true;
        }

        public void StopServer()
        {
            IsRunning = false;
            _discovery.Stop();

            try { _outgoingCts?.Cancel(); } catch { }
            try { _cts?.Cancel(); } catch { }
            try { _cts?.Dispose(); } catch { }
            _cts = null;

            try { _listener?.Stop(); } catch { }
            _listener = null;

            ServerPort = 0;
            _sessionToken = "";
            ActiveTransfer = null;
            StateChanged?.Invoke();
        }

        public void RefreshPeersNow()
        {
            if (IsRunning)
            {
                _discovery.SendProbeNow();
            }
        }

        public void OpenSaveDirectory()
        {
            string dir = SettingsService.Shared.EnsureTransferSaveDirectory();
            try
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
            }
            catch { }
        }

        public void ShareLocalFiles(IEnumerable<string> paths)
        {
            bool addedAny = false;
            foreach (string p in paths)
            {
                var resolved = ResolvePathOrZipDirectory(p);
                if (!resolved.HasValue || !File.Exists(resolved.Value.FilePath)) continue;
                var fi = new FileInfo(resolved.Value.FilePath);
                var item = new TransferItemModel
                {
                    Id = Guid.NewGuid().ToString("N"),
                    Kind = "sharedFile",
                    Title = resolved.Value.DisplayName,
                    FilePath = fi.FullName,
                    FileSize = fi.Length,
                    Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                };
                lock (_lock)
                {
                    _items.RemoveAll(x => x.Kind == "sharedFile" &&
                                          string.Equals(x.FilePath, fi.FullName, StringComparison.OrdinalIgnoreCase));
                    _items.Insert(0, item);
                    TrimHistoryLocked();
                    _revision++;
                }
                addedAny = true;
            }

            if (addedAny)
            {
                SaveHistoryToDisk();
                StateChanged?.Invoke();
            }
        }

        public void ShareLocalText(string text)
        {
            string trimmed = text.Trim();
            if (string.IsNullOrWhiteSpace(trimmed)) return;

            string preview = trimmed.Replace("\r\n", " ").Replace("\n", " ");
            if (preview.Length > 60) preview = preview.Substring(0, 60);

            var item = new TransferItemModel
            {
                Id = Guid.NewGuid().ToString("N"),
                Kind = "sentText",
                Title = preview,
                FileSize = Encoding.UTF8.GetByteCount(trimmed),
                Text = trimmed,
                Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };

            lock (_lock)
            {
                _items.Insert(0, item);
                TrimHistoryLocked();
                _revision++;
            }
            SaveHistoryToDisk();
            StateChanged?.Invoke();
        }

        public void ClearItems()
        {
            lock (_lock)
            {
                _items.Clear();
                _revision++;
            }
            SaveHistoryToDisk();
            StateChanged?.Invoke();
        }

        private static (string FilePath, string DisplayName, bool IsTempZip)? ResolvePathOrZipDirectory(string path)
        {
            if (File.Exists(path))
                return (path, Path.GetFileName(path), false);
            if (!Directory.Exists(path))
                return null;

            try
            {
                string folderName = new DirectoryInfo(path).Name;
                string safeName = SanitizeFileName(folderName);
                string zipDir = Path.Combine(Path.GetTempPath(), "LingYuTransferZips");
                Directory.CreateDirectory(zipDir);
                string zipPath = Path.Combine(zipDir, $"{Guid.NewGuid():N}_{safeName}.zip");
                ZipFile.CreateFromDirectory(path, zipPath, CompressionLevel.Fastest, includeBaseDirectory: true);
                return (zipPath, $"{safeName}.zip", true);
            }
            catch
            {
                return null;
            }
        }

        private static void AttachPeerAuthHeaders(HttpRequestMessage req, DiscoveredPeer peer)
        {
            try
            {
                var kvmCfg = KvmService.Shared.Config;
                string myPeerId = !string.IsNullOrWhiteSpace(kvmCfg.PeerId)
                    ? kvmCfg.PeerId
                    : SettingsService.Shared.Current.PeerId;
                string? secret = null;
                if (kvmCfg.TrustedPeers.TryGetValue(peer.PeerId, out var matched))
                {
                    secret = matched.Secret;
                }
                else
                {
                    var byIp = kvmCfg.TrustedPeers.Values.FirstOrDefault(t => t.LastIp == peer.Ip);
                    secret = byIp?.Secret ?? (kvmCfg.TrustedPeers.Count == 1 ? kvmCfg.TrustedPeers.Values.First().Secret : null);
                }
                if (!string.IsNullOrWhiteSpace(secret) && !string.IsNullOrWhiteSpace(myPeerId))
                {
                    string ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();
                    string auth = KvmWireConstants.HmacSha256Hex(secret, $"LINGYU_TRANSFER:{myPeerId}:{ts}");
                    req.Headers.TryAddWithoutValidation("X-LingYu-Peer-Id", myPeerId);
                    req.Headers.TryAddWithoutValidation("X-LingYu-Timestamp", ts);
                    req.Headers.TryAddWithoutValidation("X-LingYu-Auth", auth);
                }
            }
            catch { }
        }

        // MARK: - Direct Peer Push (Windows -> Mac / Windows, zero QR needed)

        public async Task<(bool Ok, string Message)> SendFilesToPeerAsync(DiscoveredPeer peer, IEnumerable<string> filePaths)
        {
            var resolved = filePaths
                .Select(ResolvePathOrZipDirectory)
                .Where(x => x.HasValue)
                .Select(x => x!.Value)
                .ToList();
            if (resolved.Count == 0) return (false, "没有可发送的文件或文件夹");

            _outgoingCts?.Cancel();
            _outgoingCts?.Dispose();
            _outgoingCts = new CancellationTokenSource();
            var ct = _outgoingCts.Token;

            int sentCount = 0;
            int failedCount = 0;
            string lastErr = "";

            foreach (var entry in resolved)
            {
                if (ct.IsCancellationRequested)
                {
                    if (entry.IsTempZip) { try { File.Delete(entry.FilePath); } catch { } }
                    break;
                }

                var fi = new FileInfo(entry.FilePath);
                string transferId = Guid.NewGuid().ToString("N");
                long total = fi.Length;

                try
                {
                    string encodedName = Uri.EscapeDataString(entry.DisplayName);
                    string encodedSender = Uri.EscapeDataString(SettingsService.Shared.Current.DeviceName);
                    string url = $"{peer.BaseUrl}/api/upload?name={encodedName}";

                    using var fs = new FileStream(entry.FilePath, FileMode.Open, FileAccess.Read, FileShare.Read, ChunkSize, useAsync: true);
                    using var content = new ProgressStreamContent(fs, total, sent =>
                    {
                        ActiveTransfer = new TransferProgressModel
                        {
                            Id = transferId,
                            Direction = "download",
                            FileName = entry.DisplayName,
                            TransferredBytes = sent,
                            TotalBytes = total
                        };
                        TransferProgressChanged?.Invoke();
                    });
                    content.Headers.ContentLength = total;

                    using var req = new HttpRequestMessage(HttpMethod.Post, url) { Content = content };
                    req.Headers.TryAddWithoutValidation("X-File-Name", encodedName);
                    req.Headers.TryAddWithoutValidation("X-Sender-Name", encodedSender);
                    req.Headers.TryAddWithoutValidation("X-Sender-Platform", "Windows");
                    AttachPeerAuthHeaders(req, peer);

                    using var resp = await OutgoingHttp.SendAsync(req, ct);
                    if (!resp.IsSuccessStatusCode)
                    {
                        failedCount++;
                        lastErr = (int)resp.StatusCode == 403
                            ? "对方开启了快传隐私保护（请先完成 KVM 配对）"
                            : $"发送 {entry.DisplayName} 失败 ({(int)resp.StatusCode})";
                        continue;
                    }

                    sentCount++;
                    lock (_lock)
                    {
                        _items.Insert(0, new TransferItemModel
                        {
                            Id = Guid.NewGuid().ToString("N"),
                            Kind = "sharedFile",
                            Title = $"{entry.DisplayName} → {peer.DeviceName}",
                            FilePath = entry.IsTempZip ? null : fi.FullName,
                            FileSize = total,
                            Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        });
                        TrimHistoryLocked();
                        _revision++;
                    }
                    SaveHistoryToDisk();
                }
                catch (OperationCanceledException)
                {
                    lastErr = "传输已取消";
                    break;
                }
                catch (Exception ex)
                {
                    failedCount++;
                    lastErr = $"连接 {peer.DeviceName} 失败：{ex.Message}";
                }
                finally
                {
                    if (entry.IsTempZip) { try { File.Delete(entry.FilePath); } catch { } }
                    ActiveTransfer = null;
                    TransferProgressChanged?.Invoke();
                    StateChanged?.Invoke();
                }
            }

            if (sentCount > 0) OperationFeedback.Result(BoringNotchWin.Models.NotchTab.Transfer);
            if (sentCount > 0 && failedCount == 0)
                return (true, $"已直传 {sentCount} 项到 {peer.DeviceName}");
            if (sentCount > 0)
                return (true, $"已直传 {sentCount} 项（{failedCount} 项失败：{lastErr}）");
            return (false, string.IsNullOrEmpty(lastErr) ? "发送失败" : lastErr);
        }

        public async Task<(bool Ok, string Message)> SendTextToPeerAsync(DiscoveredPeer peer, string text)
        {
            string trimmed = text.Trim();
            if (string.IsNullOrWhiteSpace(trimmed)) return (false, "文字不能为空");

            try
            {
                string json = JsonSerializer.Serialize(new
                {
                    text = trimmed,
                    sender = SettingsService.Shared.Current.DeviceName,
                    platform = "Windows"
                });

                using var req = new HttpRequestMessage(HttpMethod.Post, $"{peer.BaseUrl}/api/text")
                {
                    Content = new StringContent(json, Encoding.UTF8, "application/json")
                };
                req.Headers.TryAddWithoutValidation("X-Sender-Name", Uri.EscapeDataString(SettingsService.Shared.Current.DeviceName));
                req.Headers.TryAddWithoutValidation("X-Sender-Platform", "Windows");
                AttachPeerAuthHeaders(req, peer);

                using var timeoutCts = new CancellationTokenSource(TimeSpan.FromSeconds(10));
                using var resp = await OutgoingHttp.SendAsync(req, timeoutCts.Token);
                if (!resp.IsSuccessStatusCode)
                {
                    if ((int)resp.StatusCode == 403)
                        return (false, "对方开启了快传隐私保护（请先完成 KVM 配对）");
                    return (false, $"发送失败 ({(int)resp.StatusCode})");
                }

                ShareLocalText(trimmed);
                OperationFeedback.Result(BoringNotchWin.Models.NotchTab.Transfer);
                return (true, $"已发送文字到 {peer.DeviceName}");
            }
            catch (Exception ex)
            {
                return (false, $"发送失败：{ex.Message}");
            }
        }

        // MARK: - HTTP/1.1 Streaming Server

        private async Task AcceptLoopAsync(TcpListener listener, CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    var client = await listener.AcceptTcpClientAsync(ct);
                    _ = Task.Run(() => HandleClientAsync(client, ct), ct);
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

        private static string SafeUnescape(string raw)
        {
            try { return Uri.UnescapeDataString(raw); }
            catch { return raw; }
        }

        private static string ExtractCookieToken(Dictionary<string, string> headers)
        {
            if (!headers.TryGetValue("cookie", out string? raw) || string.IsNullOrEmpty(raw)) return "";
            foreach (string part in raw.Split(';'))
            {
                string trimmed = part.Trim();
                if (trimmed.StartsWith("ly_tok=", StringComparison.Ordinal))
                    return trimmed.Substring("ly_tok=".Length);
            }
            return "";
        }

        private bool IsOriginAllowed(Dictionary<string, string> headers)
        {
            if (!headers.TryGetValue("origin", out string? origin) || string.IsNullOrWhiteSpace(origin))
                return true;
            return string.Equals(origin, $"http://{ServerIp}:{ServerPort}", StringComparison.OrdinalIgnoreCase)
                || string.Equals(origin, $"http://127.0.0.1:{ServerPort}", StringComparison.OrdinalIgnoreCase)
                || string.Equals(origin, $"http://localhost:{ServerPort}", StringComparison.OrdinalIgnoreCase);
        }

        private static bool VerifyPairedPeerHmac(Dictionary<string, string> headers)
        {
            if (!headers.TryGetValue("x-lingyu-peer-id", out string? peerId) || string.IsNullOrWhiteSpace(peerId)) return false;
            if (!headers.TryGetValue("x-lingyu-timestamp", out string? tsStr) || !long.TryParse(tsStr, out long ts)) return false;
            if (!headers.TryGetValue("x-lingyu-auth", out string? auth) || string.IsNullOrWhiteSpace(auth)) return false;

            long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            if (Math.Abs(now - ts) > 180) return false;

            var kvmCfg = KvmService.Shared.Config;
            if (!kvmCfg.TrustedPeers.TryGetValue(peerId, out var trusted) || string.IsNullOrWhiteSpace(trusted.Secret))
                return false;
            string expected = KvmWireConstants.HmacSha256Hex(trusted.Secret, $"LINGYU_TRANSFER:{peerId}:{tsStr}");
            return KvmWireConstants.ConstantTimeEquals(expected, auth);
        }

        private bool IsAuthorized(Dictionary<string, string> headers, Dictionary<string, string> query, bool allowUnpairedPush)
        {
            string tok = _sessionToken;
            if (!string.IsNullOrEmpty(tok))
            {
                string qTok = query.TryGetValue("t", out string? qt) ? qt : "";
                string hTok = headers.TryGetValue("x-lingyu-token", out string? ht) ? ht : "";
                string cTok = ExtractCookieToken(headers);
                if (KvmWireConstants.ConstantTimeEquals(qTok, tok) ||
                    KvmWireConstants.ConstantTimeEquals(hTok, tok) ||
                    KvmWireConstants.ConstantTimeEquals(cTok, tok))
                {
                    return true;
                }
            }

            if (VerifyPairedPeerHmac(headers)) return true;

            if (allowUnpairedPush && !SettingsService.Shared.Current.TransferOnlyPairedPeers)
                return true;

            return false;
        }

        private async Task HandleClientAsync(TcpClient client, CancellationToken ct)
        {
            if (!await _clientSlots.WaitAsync(TimeSpan.FromSeconds(2), ct).ConfigureAwait(false))
            {
                try { client.Close(); } catch { }
                return;
            }
            using (client)
            {
                try
                {
                    client.NoDelay = true;
                    using var stream = client.GetStream();

                    using var headerCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                    headerCts.CancelAfter(TimeSpan.FromSeconds(15));
                    var headerRead = await ReadHttpHeadersAsync(stream, headerCts.Token);
                    if (headerRead == null) return;

                    var (method, rawTarget, headers, bodyPrefix) = headerRead.Value;
                    if (!IsOriginAllowed(headers))
                    {
                        await SendResponseAsync(stream, "403 Forbidden", "application/json; charset=utf-8",
                            Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"Origin not allowed\"}"), ct);
                        return;
                    }

                    string path = rawTarget;
                    var query = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                    int qIdx = rawTarget.IndexOf('?');
                    if (qIdx >= 0)
                    {
                        path = rawTarget.Substring(0, qIdx);
                        string qs = rawTarget.Substring(qIdx + 1);
                        foreach (string pair in qs.Split('&', StringSplitOptions.RemoveEmptyEntries))
                        {
                            int eq = pair.IndexOf('=');
                            if (eq > 0)
                            {
                                query[SafeUnescape(pair.Substring(0, eq))] =
                                    SafeUnescape(pair.Substring(eq + 1).Replace('+', ' '));
                            }
                        }
                    }

                    if (method == "OPTIONS")
                    {
                        await stream.WriteAsync(Encoding.ASCII.GetBytes("HTTP/1.1 204 No Content\r\nConnection: close\r\n\r\n"), ct);
                        return;
                    }

                    if (method == "GET" && (path == "/" || path == "/index.html"))
                    {
                        string tok = _sessionToken;
                        string qTok = query.TryGetValue("t", out string? qt) ? qt : "";
                        string cTok = ExtractCookieToken(headers);
                        bool validWeb = string.IsNullOrEmpty(tok)
                            || KvmWireConstants.ConstantTimeEquals(qTok, tok)
                            || KvmWireConstants.ConstantTimeEquals(cTok, tok);
                        if (!validWeb)
                        {
                            string denied = "<!doctype html><html lang='zh-CN'><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><body style='background:#0b0c10;color:#f3f4f6;font-family:sans-serif;display:flex;align-items:center;justify-content:center;min-height:100vh;text-align:center;padding:24px'><div><h2>🔒 访问受保护</h2><p style='color:#9ca3af'>请使用灵屿快传面板里的最新二维码扫码访问。</p></div></body></html>";
                            await SendResponseAsync(stream, "403 Forbidden", "text/html; charset=utf-8", Encoding.UTF8.GetBytes(denied), ct);
                            return;
                        }
                        string extra = string.IsNullOrEmpty(tok) ? "" : $"Set-Cookie: ly_tok={tok}; HttpOnly; SameSite=Strict; Path=/\r\n";
                        await SendResponseAsync(stream, "200 OK", "text/html; charset=utf-8", Encoding.UTF8.GetBytes(MobileWebHtml), ct, extra);
                        return;
                    }

                    if (method == "GET" && path == "/api/ping")
                    {
                        string ping = JsonSerializer.Serialize(new
                        {
                            ok = true,
                            deviceName = SettingsService.Shared.Current.DeviceName,
                            platform = "Windows",
                            peerId = SettingsService.Shared.Current.PeerId
                        });
                        await SendResponseAsync(stream, "200 OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(ping), ct);
                        return;
                    }

                    if (method == "GET" && path == "/api/state")
                    {
                        if (!IsAuthorized(headers, query, allowUnpairedPush: false))
                        {
                            await SendResponseAsync(stream, "403 Forbidden", "application/json; charset=utf-8",
                                Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"Unauthorized\"}"), ct);
                            return;
                        }
                        await HandleGetStateAsync(stream, query, ct);
                        return;
                    }

                    if (method == "POST" && path == "/api/text")
                    {
                        if (!IsAuthorized(headers, query, allowUnpairedPush: true))
                        {
                            await SendResponseAsync(stream, "403 Forbidden", "application/json; charset=utf-8",
                                Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"对方开启了快传隐私保护，仅接收已配对设备\"}"), ct);
                            return;
                        }
                        await HandlePostTextAsync(stream, headers, bodyPrefix, ct);
                        return;
                    }

                    if (method == "POST" && path == "/api/upload")
                    {
                        if (!IsAuthorized(headers, query, allowUnpairedPush: true))
                        {
                            await SendResponseAsync(stream, "403 Forbidden", "application/json; charset=utf-8",
                                Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"对方开启了快传隐私保护，仅接收已配对设备\"}"), ct);
                            return;
                        }
                        client.ReceiveBufferSize = 2 * 1024 * 1024;
                        await HandlePostUploadAsync(stream, headers, query, bodyPrefix, ct);
                        return;
                    }

                    if ((method == "GET" || method == "HEAD") &&
                        (path.StartsWith("/api/download/", StringComparison.Ordinal) ||
                         path.StartsWith("/api/preview/", StringComparison.Ordinal)))
                    {
                        if (!IsAuthorized(headers, query, allowUnpairedPush: false))
                        {
                            await SendResponseAsync(stream, "403 Forbidden", "text/plain; charset=utf-8",
                                Encoding.UTF8.GetBytes("Forbidden"), ct);
                            return;
                        }
                        client.SendBufferSize = 2 * 1024 * 1024;
                        bool isPreview = path.StartsWith("/api/preview/", StringComparison.Ordinal);
                        string id = path.Substring(isPreview ? "/api/preview/".Length : "/api/download/".Length);
                        await HandleFileDownloadAsync(stream, id, headers, method == "HEAD", isPreview, ct);
                        return;
                    }

                    await SendResponseAsync(stream, "404 Not Found", "application/json; charset=utf-8",
                        Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"Not Found\"}"), ct);
                }
                catch { }
                finally
                {
                    _clientSlots.Release();
                }
            }
        }

        private async Task HandleGetStateAsync(NetworkStream stream, Dictionary<string, string> query, CancellationToken ct)
        {
            int? clientRev = query.TryGetValue("rev", out string? rStr) && int.TryParse(rStr, out int rVal) ? rVal : null;
            int rev;
            List<TransferItemModel> snapshot;
            lock (_lock)
            {
                rev = _revision;
                if (clientRev.HasValue && clientRev.Value == rev)
                {
                    snapshot = new List<TransferItemModel>();
                }
                else
                {
                    snapshot = _items.ToList();
                }
            }

            if (clientRev.HasValue && clientRev.Value == rev)
            {
                string unchanged = $"{{\"unchanged\":true,\"revision\":{rev}}}";
                await SendResponseAsync(stream, "200 OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(unchanged), ct);
                return;
            }

            var webItems = snapshot.Select(i => new
            {
                id = i.Id,
                kind = i.Kind,
                title = i.Title,
                fileSize = i.FileSize,
                text = i.Text,
                timestamp = i.Timestamp,
                isImage = i.IsFile && ImageExtensions.Contains(Path.GetExtension(i.Title))
            }).ToList();

            string payload = JsonSerializer.Serialize(new
            {
                unchanged = false,
                revision = rev,
                deviceName = SettingsService.Shared.Current.DeviceName,
                items = webItems
            });
            await SendResponseAsync(stream, "200 OK", "application/json; charset=utf-8", Encoding.UTF8.GetBytes(payload), ct);
        }

        private async Task HandlePostTextAsync(
            NetworkStream stream, Dictionary<string, string> headers, byte[] bodyPrefix, CancellationToken ct)
        {
            int contentLength = headers.TryGetValue("content-length", out string? clStr) && int.TryParse(clStr, out int cl) ? cl : 0;
            if (contentLength <= 0 || contentLength > MaxTextPayloadBytes)
            {
                await SendResponseAsync(stream, "400 Bad Request", "application/json; charset=utf-8",
                    Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"Invalid payload\"}"), ct);
                return;
            }

            if (headers.TryGetValue("expect", out string? exp) && exp.Contains("100-continue", StringComparison.OrdinalIgnoreCase))
            {
                await stream.WriteAsync(Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n"), ct);
            }

            byte[]? body = await ReadExactAsync(stream, bodyPrefix, contentLength, ct);
            if (body == null)
            {
                await SendResponseAsync(stream, "400 Bad Request", "application/json; charset=utf-8",
                    Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"Incomplete body\"}"), ct);
                return;
            }
            string rawUtf8 = Encoding.UTF8.GetString(body);
            string text = rawUtf8;
            string? sender = headers.TryGetValue("x-sender-name", out string? sh) ? SafeUnescape(sh) : null;
            string? platform = headers.TryGetValue("x-sender-platform", out string? sp) ? sp : null;

            try
            {
                using var doc = JsonDocument.Parse(rawUtf8);
                if (doc.RootElement.TryGetProperty("text", out var tEl) && tEl.ValueKind == JsonValueKind.String)
                {
                    text = tEl.GetString() ?? "";
                }
                if (string.IsNullOrWhiteSpace(sender) &&
                    doc.RootElement.TryGetProperty("sender", out var sEl) && sEl.ValueKind == JsonValueKind.String)
                {
                    sender = sEl.GetString();
                }
                if (string.IsNullOrWhiteSpace(platform) &&
                    doc.RootElement.TryGetProperty("platform", out var pEl) && pEl.ValueKind == JsonValueKind.String)
                {
                    platform = pEl.GetString();
                }
            }
            catch { }

            string trimmed = text.Trim();
            if (string.IsNullOrWhiteSpace(trimmed))
            {
                await SendResponseAsync(stream, "400 Bad Request", "application/json; charset=utf-8",
                    Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"Empty text\"}"), ct);
                return;
            }

            string preview = trimmed.Replace("\r\n", " ").Replace("\n", " ");
            if (preview.Length > 60) preview = preview.Substring(0, 60);

            var item = new TransferItemModel
            {
                Id = Guid.NewGuid().ToString("N"),
                Kind = "receivedText",
                Title = preview,
                FileSize = Encoding.UTF8.GetByteCount(trimmed),
                Text = trimmed,
                SenderName = sender,
                SenderPlatform = platform,
                Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };

            lock (_lock)
            {
                _items.Insert(0, item);
                TrimHistoryLocked();
                _revision++;
            }

            SaveHistoryToDisk();
            StateChanged?.Invoke();
            IncomingToast?.Invoke(string.IsNullOrWhiteSpace(sender) ? "收到手机文字" : $"收到来自 {sender} 的文字");

            await SendResponseAsync(stream, "200 OK", "application/json; charset=utf-8",
                Encoding.UTF8.GetBytes($"{{\"ok\":true,\"id\":\"{item.Id}\"}}"), ct);
        }

        private async Task HandlePostUploadAsync(
            NetworkStream stream,
            Dictionary<string, string> headers,
            Dictionary<string, string> query,
            byte[] bodyPrefix,
            CancellationToken ct)
        {
            if (!headers.TryGetValue("content-length", out string? clStr) || !long.TryParse(clStr, out long contentLength) || contentLength < 0)
            {
                await SendResponseAsync(stream, "411 Length Required", "application/json; charset=utf-8",
                    Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"Missing Content-Length\"}"), ct);
                return;
            }

            string rawName = query.TryGetValue("name", out string? qn) && !string.IsNullOrWhiteSpace(qn)
                ? qn
                : (headers.TryGetValue("x-file-name", out string? hn) && !string.IsNullOrWhiteSpace(hn)
                    ? Uri.UnescapeDataString(hn)
                    : $"接收文件_{DateTimeOffset.UtcNow.ToUnixTimeSeconds()}");

            string safeName = SanitizeFileName(rawName);
            string? sender = headers.TryGetValue("x-sender-name", out string? sh) ? Uri.UnescapeDataString(sh) : null;
            string? platform = headers.TryGetValue("x-sender-platform", out string? sp) ? sp : null;

            string saveDir = SettingsService.Shared.EnsureTransferSaveDirectory();
            string transferId = Guid.NewGuid().ToString("N");
            string tempPath = Path.Combine(saveDir, $".bn_upload_{transferId}.part");

            if (headers.TryGetValue("expect", out string? exp) && exp.Contains("100-continue", StringComparison.OrdinalIgnoreCase))
            {
                await stream.WriteAsync(Encoding.ASCII.GetBytes("HTTP/1.1 100 Continue\r\n\r\n"), ct);
            }

            long received = 0;
            try
            {
                using (var fs = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None, ChunkSize, useAsync: true))
                {
                    if (bodyPrefix.Length > 0)
                    {
                        int take = (int)Math.Min(bodyPrefix.Length, contentLength);
                        if (take > 0)
                        {
                            await fs.WriteAsync(bodyPrefix.AsMemory(0, take), ct);
                            received += take;
                        }
                    }

                    byte[] buf = ArrayPool<byte>.Shared.Rent(ChunkSize);
                    DateTime lastNotify = DateTime.UtcNow;

                    try
                    {
                        while (received < contentLength)
                        {
                            int toRead = (int)Math.Min(ChunkSize, contentLength - received);
                            int read = await stream.ReadAsync(buf.AsMemory(0, toRead), ct);
                            if (read <= 0) throw new IOException("Client disconnected early");

                            await fs.WriteAsync(buf.AsMemory(0, read), ct);
                            received += read;

                            if ((DateTime.UtcNow - lastNotify).TotalMilliseconds >= 150 || received >= contentLength)
                            {
                                lastNotify = DateTime.UtcNow;
                                ActiveTransfer = new TransferProgressModel
                                {
                                    Id = transferId,
                                    Direction = "upload",
                                    FileName = safeName,
                                    TransferredBytes = received,
                                    TotalBytes = contentLength
                                };
                                TransferProgressChanged?.Invoke();
                            }
                        }
                    }
                    finally
                    {
                        ArrayPool<byte>.Shared.Return(buf);
                    }
                }

                string finalPath = MakeUniqueFilePath(saveDir, safeName);
                File.Move(tempPath, finalPath);
                string finalName = Path.GetFileName(finalPath);

                var item = new TransferItemModel
                {
                    Id = transferId,
                    Kind = "receivedFile",
                    Title = finalName,
                    FilePath = finalPath,
                    FileSize = received,
                    SenderName = sender,
                    SenderPlatform = platform,
                    Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                };

                lock (_lock)
                {
                    _items.Insert(0, item);
                    TrimHistoryLocked();
                    _revision++;
                }

                SaveHistoryToDisk();
                ActiveTransfer = null;
                StateChanged?.Invoke();
                OperationFeedback.Result(BoringNotchWin.Models.NotchTab.Transfer);
                IncomingToast?.Invoke(string.IsNullOrWhiteSpace(sender)
                    ? $"已接收：{finalName}"
                    : $"收到来自 {sender}：{finalName}");

                await SendResponseAsync(stream, "200 OK", "application/json; charset=utf-8",
                    Encoding.UTF8.GetBytes($"{{\"ok\":true,\"id\":\"{item.Id}\"}}"), ct);
            }
            catch
            {
                try { if (File.Exists(tempPath)) File.Delete(tempPath); } catch { }
                ActiveTransfer = null;
                StateChanged?.Invoke();
            }
        }

        private async Task HandleFileDownloadAsync(
            NetworkStream stream,
            string itemId,
            Dictionary<string, string> headers,
            bool isHead,
            bool isInline,
            CancellationToken ct)
        {
            TransferItemModel? item;
            lock (_lock)
            {
                // Strictly only serve explicitly shared files (never expose previously receivedFile items!)
                item = _items.FirstOrDefault(x => x.Id == itemId && x.Kind == "sharedFile");
            }

            if (item == null || string.IsNullOrWhiteSpace(item.FilePath) || !File.Exists(item.FilePath))
            {
                await SendResponseAsync(stream, "404 Not Found", "text/plain; charset=utf-8", Encoding.UTF8.GetBytes("File Not Found"), ct);
                return;
            }

            var fi = new FileInfo(item.FilePath);
            long totalLen = fi.Length;
            long start = 0;
            long end = totalLen - 1;
            bool isRange = false;

            if (headers.TryGetValue("range", out string? rangeVal) &&
                rangeVal.StartsWith("bytes=", StringComparison.OrdinalIgnoreCase))
            {
                string spec = rangeVal.Substring(6).Split(',')[0].Trim();
                string[] parts = spec.Split('-');
                if (parts.Length == 2 && long.TryParse(parts[0], out long parsedStart))
                {
                    start = Math.Clamp(parsedStart, 0, Math.Max(0, totalLen - 1));
                    if (long.TryParse(parts[1], out long parsedEnd))
                    {
                        end = Math.Clamp(parsedEnd, start, Math.Max(0, totalLen - 1));
                    }
                    isRange = true;
                }
            }

            long contentLen = Math.Max(0, end - start + 1);
            bool allowInline = isInline && SafePreviewExtensions.Contains(fi.Extension);
            string mime = allowInline ? GuessMimeType(fi.Extension) : "application/octet-stream";
            string encodedName = Uri.EscapeDataString(fi.Name);

            var sb = new StringBuilder();
            sb.Append(isRange ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n");
            sb.Append($"Content-Type: {mime}\r\n");
            sb.Append($"Content-Length: {contentLen}\r\n");
            sb.Append("Accept-Ranges: bytes\r\n");
            sb.Append("X-Content-Type-Options: nosniff\r\n");
            sb.Append("Content-Security-Policy: default-src 'none'; sandbox\r\n");
            sb.Append("Cache-Control: no-store\r\n");
            if (isRange) sb.Append($"Content-Range: bytes {start}-{end}/{totalLen}\r\n");
            if (allowInline) sb.Append($"Content-Disposition: inline; filename*=UTF-8''{encodedName}\r\n");
            else sb.Append($"Content-Disposition: attachment; filename*=UTF-8''{encodedName}\r\n");
            sb.Append("Connection: close\r\n\r\n");

            await stream.WriteAsync(Encoding.UTF8.GetBytes(sb.ToString()), ct);
            if (isHead || contentLen == 0) return;

            using var fs = new FileStream(fi.FullName, FileMode.Open, FileAccess.Read, FileShare.Read, ChunkSize, useAsync: true);
            fs.Seek(start, SeekOrigin.Begin);
            byte[] buf = ArrayPool<byte>.Shared.Rent(ChunkSize);
            try
            {
                long remaining = contentLen;
                while (remaining > 0)
                {
                    int toRead = (int)Math.Min(ChunkSize, remaining);
                    int read = await fs.ReadAsync(buf.AsMemory(0, toRead), ct);
                    if (read <= 0) break;
                    await stream.WriteAsync(buf.AsMemory(0, read), ct);
                    remaining -= read;
                }
            }
            finally
            {
                ArrayPool<byte>.Shared.Return(buf);
            }
        }

        private static async Task<(string Method, string Target, Dictionary<string, string> Headers, byte[] BodyPrefix)?> ReadHttpHeadersAsync(
            NetworkStream stream, CancellationToken ct)
        {
            byte[] buf = new byte[4096];
            using var ms = new MemoryStream();
            int delimiterIdx = -1;

            while (ms.Length < MaxHeaderBytes)
            {
                int read = await stream.ReadAsync(buf, ct);
                if (read <= 0) return null;
                ms.Write(buf, 0, read);

                byte[] arr = ms.ToArray();
                delimiterIdx = IndexOfHeaderEnd(arr);
                if (delimiterIdx >= 0)
                {
                    string headerText = Encoding.UTF8.GetString(arr, 0, delimiterIdx);
                    int bodyOffset = delimiterIdx + 4;
                    byte[] prefix = new byte[arr.Length - bodyOffset];
                    if (prefix.Length > 0) Buffer.BlockCopy(arr, bodyOffset, prefix, 0, prefix.Length);

                    string[] lines = headerText.Split("\r\n");
                    if (lines.Length == 0) return null;
                    string[] reqParts = lines[0].Split(' ', 3, StringSplitOptions.RemoveEmptyEntries);
                    if (reqParts.Length < 2) return null;

                    var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
                    for (int i = 1; i < lines.Length; i++)
                    {
                        int colon = lines[i].IndexOf(':');
                        if (colon > 0)
                        {
                            headers[lines[i].Substring(0, colon).Trim()] = lines[i].Substring(colon + 1).Trim();
                        }
                    }
                    return (reqParts[0].ToUpperInvariant(), reqParts[1], headers, prefix);
                }
            }
            return null;
        }

        private static int IndexOfHeaderEnd(byte[] data)
        {
            for (int i = 0; i <= data.Length - 4; i++)
            {
                if (data[i] == '\r' && data[i + 1] == '\n' && data[i + 2] == '\r' && data[i + 3] == '\n')
                    return i;
            }
            return -1;
        }

        private static async Task<byte[]?> ReadExactAsync(NetworkStream stream, byte[] prefix, int totalLength, CancellationToken ct)
        {
            byte[] result = new byte[totalLength];
            int copied = Math.Min(prefix.Length, totalLength);
            if (copied > 0) Buffer.BlockCopy(prefix, 0, result, 0, copied);

            while (copied < totalLength)
            {
                int read = await stream.ReadAsync(result.AsMemory(copied, totalLength - copied), ct);
                if (read <= 0) return null; // Reject truncated bodies instead of returning NUL-padded garbage!
                copied += read;
            }
            return result;
        }

        private static async Task SendResponseAsync(
            NetworkStream stream, string status, string contentType, byte[] body, CancellationToken ct, string extraHeaders = "")
        {
            string head =
                $"HTTP/1.1 {status}\r\n" +
                $"Content-Type: {contentType}\r\n" +
                $"Content-Length: {body.Length}\r\n" +
                "X-Content-Type-Options: nosniff\r\n" +
                "Cache-Control: no-store\r\n" +
                extraHeaders +
                "Connection: close\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(head), ct);
            if (body.Length > 0)
            {
                await stream.WriteAsync(body, ct);
            }
        }

        private static string SanitizeFileName(string name)
        {
            string clean = Path.GetFileName((name ?? "").Replace('\\', '/'));
            var sb = new StringBuilder(clean.Length);
            foreach (char c in clean)
            {
                if (c < 0x20 || c == 0x7F) continue;
                if ((c >= '\u202A' && c <= '\u202E') || (c >= '\u2066' && c <= '\u2069')) continue;
                sb.Append(c);
            }
            clean = sb.ToString();
            foreach (char c in Path.GetInvalidFileNameChars())
            {
                clean = clean.Replace(c, '_');
            }
            clean = clean.Trim().TrimEnd('.', ' ');
            while (clean.StartsWith('.')) clean = clean[1..];

            if (clean.Length > 180)
            {
                string ext = Path.GetExtension(clean);
                string stem = Path.GetFileNameWithoutExtension(clean);
                int maxStem = Math.Max(16, 180 - ext.Length);
                clean = (stem.Length > maxStem ? stem.Substring(0, maxStem) : stem) + ext;
            }

            string stemCheck = Path.GetFileNameWithoutExtension(clean);
            if (string.IsNullOrWhiteSpace(clean) || clean == "." || clean == ".." || WindowsReservedNames.Contains(stemCheck))
            {
                return $"快传文件_{DateTimeOffset.UtcNow.ToUnixTimeSeconds()}";
            }
            return clean;
        }

        private static string MakeUniqueFilePath(string dir, string fileName)
        {
            string candidate = Path.Combine(dir, fileName);
            if (!File.Exists(candidate)) return candidate;

            string stem = Path.GetFileNameWithoutExtension(fileName);
            string ext = Path.GetExtension(fileName);
            for (int i = 1; i < 10_000; i++)
            {
                string next = Path.Combine(dir, $"{stem} ({i}){ext}");
                if (!File.Exists(next)) return next;
            }
            return Path.Combine(dir, $"{stem}_{Guid.NewGuid().ToString("N")[..6]}{ext}");
        }

        private static string GuessMimeType(string ext) => ext.ToLowerInvariant() switch
        {
            ".png" => "image/png",
            ".jpg" or ".jpeg" => "image/jpeg",
            ".webp" => "image/webp",
            ".gif" => "image/gif",
            ".mp4" => "video/mp4",
            ".mov" => "video/quicktime",
            ".mp3" => "audio/mpeg",
            ".pdf" => "application/pdf",
            ".txt" => "text/plain; charset=utf-8",
            _ => "application/octet-stream"
        };

        private void TrimHistoryLocked()
        {
            if (_items.Count > MaxHistoryItems)
            {
                _items.RemoveRange(MaxHistoryItems, _items.Count - MaxHistoryItems);
            }
        }

        private void LoadHistoryFromDisk()
        {
            try
            {
                if (!File.Exists(HistoryStorePath)) return;
                string json = File.ReadAllText(HistoryStorePath);
                var records = JsonSerializer.Deserialize<List<TransferItemRecord>>(json, HistoryJsonOpts);
                if (records == null || records.Count == 0) return;

                lock (_lock)
                {
                    _items.Clear();
                    foreach (var r in records.Take(MaxHistoryItems))
                    {
                        if (string.IsNullOrWhiteSpace(r.Id) || string.IsNullOrWhiteSpace(r.Kind)) continue;
                        _items.Add(new TransferItemModel
                        {
                            Id = r.Id,
                            Kind = r.Kind,
                            Title = r.Title,
                            FilePath = r.FilePath,
                            FileSize = r.FileSize,
                            Text = r.Text,
                            SenderName = r.SenderName,
                            SenderPlatform = r.SenderPlatform,
                            Timestamp = r.Timestamp
                        });
                    }
                }
            }
            catch { }
        }

        private void SaveHistoryToDisk()
        {
            try
            {
                List<TransferItemRecord> records;
                lock (_lock)
                {
                    records = _items.Select(x => new TransferItemRecord
                    {
                        Id = x.Id,
                        Kind = x.Kind,
                        Title = x.Title,
                        FilePath = x.FilePath,
                        FileSize = x.FileSize,
                        Text = x.Text,
                        SenderName = x.SenderName,
                        SenderPlatform = x.SenderPlatform,
                        Timestamp = x.Timestamp
                    }).ToList();
                }

                lock (_saveLock)
                {
                    Directory.CreateDirectory(AppPaths.LocalDataDir);
                    string tmp = HistoryStorePath + ".tmp";
                    File.WriteAllText(tmp, JsonSerializer.Serialize(records, HistoryJsonOpts));
                    File.Move(tmp, HistoryStorePath, overwrite: true);
                }
            }
            catch { }
        }

        public void Dispose() => StopServer();

        private sealed class ProgressStreamContent : HttpContent
        {
            private readonly Stream _source;
            private readonly long _total;
            private readonly Action<long> _onProgress;

            public ProgressStreamContent(Stream source, long total, Action<long> onProgress)
            {
                _source = source;
                _total = total;
                _onProgress = onProgress;
            }

            protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context)
            {
                byte[] buffer = ArrayPool<byte>.Shared.Rent(ChunkSize);
                try
                {
                    long sent = 0;
                    DateTime lastReport = DateTime.MinValue;
                    int read;
                    while ((read = await _source.ReadAsync(buffer.AsMemory(0, ChunkSize))) > 0)
                    {
                        await stream.WriteAsync(buffer.AsMemory(0, read));
                        sent += read;
                        if ((DateTime.UtcNow - lastReport).TotalMilliseconds >= 120 || sent >= _total)
                        {
                            lastReport = DateTime.UtcNow;
                            _onProgress(sent);
                        }
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(buffer);
                }
            }

            protected override bool TryComputeLength(out long length)
            {
                length = _total;
                return true;
            }
        }

        private const string MobileWebHtml = """
<!doctype html>
<html lang="zh-CN">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no"/>
<title>灵屿快传</title>
<style>
  :root{--bg:#0b0c10;--card:#151821;--accent:#38bdf8;--text:#f3f4f6;--muted:#9ca3af;--danger:#ef4444;}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif;padding:14px;max-width:560px;margin:auto}
  .hdr{display:flex;justify-content:space-between;align-items:center;margin-bottom:12px}
  .title{font-size:18px;font-weight:700}
  .badge{font-size:12px;color:var(--accent);background:rgba(56,189,248,.14);padding:4px 10px;border-radius:999px}
  .card{background:var(--card);border:1px solid rgba(255,255,255,.08);border-radius:14px;padding:12px;margin-bottom:12px}
  .btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;background:var(--accent);color:#03131d;border:none;border-radius:10px;padding:10px 14px;font-weight:700;font-size:14px;cursor:pointer;width:100%}
  .btn-cancel{background:rgba(239,68,68,.2);color:#fca5a5;width:auto;padding:6px 12px;font-size:12px}
  .btn:disabled{opacity:.5}
  textarea{width:100%;min-height:66px;background:#0f1117;color:var(--text);border:1px solid rgba(255,255,255,.12);border-radius:10px;padding:10px;font-size:14px;resize:vertical}
  .row{display:flex;gap:8px;margin-top:8px;align-items:center}
  .prog{height:6px;background:rgba(255,255,255,.1);border-radius:99px;overflow:hidden;margin-top:8px;display:none}
  .prog>div{height:100%;background:var(--accent);width:0%;transition:width .1s}
  .item{display:flex;justify-content:space-between;align-items:center;gap:10px;padding:10px 0;border-bottom:1px solid rgba(255,255,255,.07)}
  .item:last-child{border-bottom:none}
  .thumb{width:42px;height:42px;object-fit:cover;border-radius:8px;flex-shrink:0;background:#1f2430}
  .info{flex:1;min-width:0}
  .info-title{word-break:break-all;font-size:13.5px}
  .meta{font-size:12px;color:var(--muted)}
  .dl{background:rgba(255,255,255,.12);color:#fff;text-decoration:none;padding:6px 10px;border-radius:8px;font-size:12px;white-space:nowrap;border:none;cursor:pointer}
</style>
</head>
<body>
  <div class="hdr">
    <div class="title">灵屿快传</div>
    <div class="badge" id="devName">连接中…</div>
  </div>
  <div class="card">
    <input type="file" id="fileInput" multiple style="display:none"/>
    <button class="btn" id="pickBtn">选择照片 / 视频 / 文件发送到电脑</button>
    <div class="prog" id="progBox"><div id="progBar"></div></div>
    <div class="row" style="justify-content:space-between">
      <div class="meta" id="uploadStatus">原图原画质局域网直传，不压缩</div>
      <button class="btn btn-cancel" id="cancelBtn" style="display:none">取消</button>
    </div>
  </div>
  <div class="card">
    <textarea id="txtInput" placeholder="输入文字或链接发送到电脑…"></textarea>
    <div class="row"><button class="btn" id="sendTxtBtn">发送文字</button></div>
  </div>
  <div class="card">
    <div style="font-weight:600;margin-bottom:6px">收发记录</div>
    <div id="list" class="meta">暂无记录</div>
  </div>
<script>
let rev=-1, activeXhr=null, cancelBatch=false;
const fileInput=document.getElementById('fileInput');
const cancelBtn=document.getElementById('cancelBtn');
document.getElementById('pickBtn').onclick=()=>fileInput.click();
cancelBtn.onclick=()=>{cancelBatch=true; if(activeXhr){try{activeXhr.abort();}catch{}}};

function copyText(text, btn){
  const done=()=>{const old=btn.textContent; btn.textContent='已复制'; setTimeout(()=>btn.textContent=old,1200);};
  if(navigator.clipboard&&navigator.clipboard.writeText){
    navigator.clipboard.writeText(text).then(done).catch(()=>fallbackCopy(text,done));
  }else{fallbackCopy(text,done);}
}
function fallbackCopy(text, done){
  const ta=document.createElement('textarea');
  ta.value=text; ta.style.position='fixed'; ta.style.opacity='0';
  document.body.appendChild(ta); ta.select();
  try{document.execCommand('copy'); done();}catch{}
  document.body.removeChild(ta);
}

fileInput.onchange=async()=>{
  const files=[...fileInput.files]; if(!files.length) return;
  const box=document.getElementById('progBox'), bar=document.getElementById('progBar'), st=document.getElementById('uploadStatus');
  box.style.display='block'; cancelBtn.style.display='inline-flex'; cancelBatch=false;
  let okCount=0, failCount=0;
  for(let i=0;i<files.length;i++){
    if(cancelBatch) break;
    const f=files[i]; st.textContent=`正在发送 (${i+1}/${files.length})：${f.name}`; bar.style.width='0%';
    await new Promise((resolve)=>{
      const xhr=new XMLHttpRequest(); activeXhr=xhr;
      xhr.open('POST','/api/upload?name='+encodeURIComponent(f.name));
      xhr.upload.onprogress=e=>{if(e.lengthComputable) bar.style.width=Math.round(e.loaded*100/e.total)+'%';};
      xhr.onload=()=>{if(xhr.status>=200&&xhr.status<300) okCount++; else failCount++; resolve();};
      xhr.onerror=()=>{failCount++; resolve();};
      xhr.onabort=()=>{resolve();};
      xhr.send(f);
    });
    activeXhr=null;
  }
  cancelBtn.style.display='none';
  if(cancelBatch) st.textContent=`已取消（已发送 ${okCount} 个）`;
  else if(failCount>0) st.textContent=`完成：成功 ${okCount} 个，失败 ${failCount} 个`;
  else { st.textContent=`发送完成（共 ${okCount} 个文件）`; bar.style.width='100%'; }
  fileInput.value=''; poll();
};

document.getElementById('sendTxtBtn').onclick=async()=>{
  const el=document.getElementById('txtInput'), t=el.value.trim(); if(!t) return;
  const r=await fetch('/api/text',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({text:t})});
  if(r.ok){el.value=''; poll();}
};

function fmtSize(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';if(b<1073741824)return (b/1048576).toFixed(2)+' MB';return (b/1073741824).toFixed(2)+' GB';}

async function poll(){
  if(document.hidden) return;
  try{
    const r=await fetch('/api/state?rev='+rev);
    if(!r.ok) return;
    const d=await r.json();
    if(d.unchanged) return; rev=d.revision;
    document.getElementById('devName').textContent=d.deviceName||'电脑';
    const list=document.getElementById('list');
    list.textContent='';
    if(!d.items||!d.items.length){
      const empty=document.createElement('div'); empty.className='meta'; empty.textContent='暂无记录';
      list.appendChild(empty); return;
    }
    for(const it of d.items){
      const row=document.createElement('div'); row.className='item';
      if(it.kind==='sharedFile'&&it.isImage){
        const img=document.createElement('img'); img.className='thumb';
        img.src='/api/preview/'+encodeURIComponent(it.id); img.loading='lazy';
        row.appendChild(img);
      }
      const info=document.createElement('div'); info.className='info';
      const title=document.createElement('div'); title.className='info-title';
      title.textContent=(it.kind==='sharedFile'||it.kind==='receivedFile')?(it.title||''):(it.text||it.title||'');
      info.appendChild(title);
      if(it.kind==='sharedFile'||it.kind==='receivedFile'){
        const meta=document.createElement('div'); meta.className='meta';
        meta.textContent=fmtSize(it.fileSize||0)+(it.kind==='receivedFile'?' · 已收到':' · 可下载');
        info.appendChild(meta);
      }
      row.appendChild(info);
      if(it.kind==='sharedFile'){
        const a=document.createElement('a'); a.className='dl';
        a.href='/api/download/'+encodeURIComponent(it.id); a.textContent='下载';
        row.appendChild(a);
      }else if(it.kind!=='receivedFile'){
        const btn=document.createElement('button'); btn.className='dl'; btn.textContent='复制';
        const txt=it.text||it.title||'';
        btn.addEventListener('click',()=>copyText(txt,btn));
        row.appendChild(btn);
      }
      list.appendChild(row);
    }
  }catch{}
}
document.addEventListener('visibilitychange',()=>{if(!document.hidden) poll();});
poll(); setInterval(poll, 1800);
</script>
</body>
</html>
""";
    }
}
