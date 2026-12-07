using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Zero-admin, zero-idle LAN HTTP/1.1 streaming transfer engine implementing BORING_NOTCH_PEER_V1.
    /// - Uses raw TcpListener (requires NO Administrator UAC / urlacl on Windows!).
    /// - 256 KB streaming chunks for multi-GB videos/files with flat RAM.
    /// - Full compatibility with Mac LanTransferServer + mobile QR web page + Mac <-> Windows direct push.
    /// </summary>
    public sealed class LanTransferService : IDisposable
    {
        public static LanTransferService Shared { get; } = new LanTransferService();

        private const int ChunkSize = 524_288; // 512 KB high-speed LAN streaming chunks
        private const int MaxHeaderBytes = 32_768;
        private const int MaxTextPayloadBytes = 2 * 1024 * 1024;
        private const int MaxHistoryItems = 60;

        private static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
        {
            ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".heic", ".heif", ".tif", ".tiff"
        };

        // Explicitly bypass system HTTP/SOCKS VPN proxies so LAN direct transfers run at full gigabit speed!
        private static readonly HttpClient OutgoingHttp = new HttpClient(new SocketsHttpHandler
        {
            UseProxy = false,
            AutomaticDecompression = DecompressionMethods.None,
            PooledConnectionLifetime = TimeSpan.FromMinutes(2)
        })
        {
            Timeout = Timeout.InfiniteTimeSpan
        };

        private readonly object _lock = new();
        private readonly List<TransferItemModel> _items = new();
        private readonly LanDiscoveryService _discovery = new();

        private TcpListener? _listener;
        private CancellationTokenSource? _cts;
        private int _revision;

        public bool IsRunning { get; private set; }
        public string ServerIp { get; private set; } = "";
        public int ServerPort { get; private set; }
        public string ServerUrl => (IsRunning && ServerPort > 0) ? $"http://{ServerIp}:{ServerPort}" : "";
        public TransferProgressModel? ActiveTransfer { get; private set; }
        public List<DiscoveredPeer> DiscoveredPeers => _discovery.GetPeers();

        public event Action? StateChanged;
        public event Action<string>? IncomingToast;

        private LanTransferService()
        {
            _discovery.PeersChanged += _ => StateChanged?.Invoke();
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

            SettingsService.Shared.EnsureTransferSaveDirectory();
            string ip = LanDiscoveryService.DetectBestLanIPv4();

            _listener = bound;
            _cts = new CancellationTokenSource();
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

            try { _cts?.Cancel(); } catch { }
            try { _cts?.Dispose(); } catch { }
            _cts = null;

            try { _listener?.Stop(); } catch { }
            _listener = null;

            ServerPort = 0;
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
                if (!File.Exists(p)) continue;
                var fi = new FileInfo(p);
                var item = new TransferItemModel
                {
                    Id = Guid.NewGuid().ToString("N"),
                    Kind = "sharedFile",
                    Title = fi.Name,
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

            if (addedAny) StateChanged?.Invoke();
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
            StateChanged?.Invoke();
        }

        public void ClearItems()
        {
            lock (_lock)
            {
                _items.Clear();
                _revision++;
            }
            StateChanged?.Invoke();
        }

        // MARK: - Direct Peer Push (Windows -> Mac / Windows, zero QR needed)

        public async Task<(bool Ok, string Message)> SendFilesToPeerAsync(DiscoveredPeer peer, IEnumerable<string> filePaths)
        {
            var files = filePaths.Where(File.Exists).ToList();
            if (files.Count == 0) return (false, "没有可发送的文件");

            int sentCount = 0;
            foreach (string path in files)
            {
                var fi = new FileInfo(path);
                string transferId = Guid.NewGuid().ToString("N");
                long total = fi.Length;

                try
                {
                    string encodedName = Uri.EscapeDataString(fi.Name);
                    string encodedSender = Uri.EscapeDataString(SettingsService.Shared.Current.DeviceName);
                    string url = $"{peer.BaseUrl}/api/upload?name={encodedName}";

                    using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, ChunkSize, useAsync: true);
                    using var content = new ProgressStreamContent(fs, total, sent =>
                    {
                        ActiveTransfer = new TransferProgressModel
                        {
                            Id = transferId,
                            Direction = "download",
                            FileName = fi.Name,
                            TransferredBytes = sent,
                            TotalBytes = total
                        };
                        StateChanged?.Invoke();
                    });
                    content.Headers.ContentLength = total;

                    using var req = new HttpRequestMessage(HttpMethod.Post, url) { Content = content };
                    req.Headers.TryAddWithoutValidation("X-File-Name", encodedName);
                    req.Headers.TryAddWithoutValidation("X-Sender-Name", encodedSender);
                    req.Headers.TryAddWithoutValidation("X-Sender-Platform", "Windows");

                    using var resp = await OutgoingHttp.SendAsync(req);
                    if (!resp.IsSuccessStatusCode)
                    {
                        return (false, $"发送 {fi.Name} 失败 ({(int)resp.StatusCode})");
                    }

                    sentCount++;
                    lock (_lock)
                    {
                        _items.Insert(0, new TransferItemModel
                        {
                            Id = Guid.NewGuid().ToString("N"),
                            Kind = "sharedFile",
                            Title = $"{fi.Name} → {peer.DeviceName}",
                            FilePath = fi.FullName,
                            FileSize = total,
                            Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        });
                        TrimHistoryLocked();
                        _revision++;
                    }
                }
                catch (Exception ex)
                {
                    return (false, $"连接 {peer.DeviceName} 失败：{ex.Message}");
                }
                finally
                {
                    ActiveTransfer = null;
                    StateChanged?.Invoke();
                }
            }

            return (true, $"已直传 {sentCount} 个文件到 {peer.DeviceName}");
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

                using var resp = await OutgoingHttp.SendAsync(req);
                if (!resp.IsSuccessStatusCode)
                {
                    return (false, $"发送失败 ({(int)resp.StatusCode})");
                }

                ShareLocalText(trimmed);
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

        private async Task HandleClientAsync(TcpClient client, CancellationToken ct)
        {
            using (client)
            {
                try
                {
                    client.NoDelay = true;
                    client.SendBufferSize = 1024 * 1024;
                    client.ReceiveBufferSize = 1024 * 1024;
                    using var stream = client.GetStream();

                    var headerRead = await ReadHttpHeadersAsync(stream, ct);
                    if (headerRead == null) return;

                    var (method, rawTarget, headers, bodyPrefix) = headerRead.Value;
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
                                query[Uri.UnescapeDataString(pair.Substring(0, eq))] =
                                    Uri.UnescapeDataString(pair.Substring(eq + 1).Replace('+', ' '));
                            }
                        }
                    }

                    if (method == "OPTIONS")
                    {
                        string preflight =
                            "HTTP/1.1 204 No Content\r\n" +
                            "Access-Control-Allow-Origin: *\r\n" +
                            "Access-Control-Allow-Methods: GET, POST, HEAD, OPTIONS\r\n" +
                            "Access-Control-Allow-Headers: Content-Type, X-File-Name, X-Sender-Name, X-Sender-Platform\r\n" +
                            "Connection: close\r\n\r\n";
                        await stream.WriteAsync(Encoding.ASCII.GetBytes(preflight), ct);
                        return;
                    }

                    if (method == "GET" && (path == "/" || path == "/index.html"))
                    {
                        await SendResponseAsync(stream, "200 OK", "text/html; charset=utf-8", Encoding.UTF8.GetBytes(MobileWebHtml), ct);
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
                        await HandleGetStateAsync(stream, query, ct);
                        return;
                    }

                    if (method == "POST" && path == "/api/text")
                    {
                        await HandlePostTextAsync(stream, headers, bodyPrefix, ct);
                        return;
                    }

                    if (method == "POST" && path == "/api/upload")
                    {
                        await HandlePostUploadAsync(stream, headers, query, bodyPrefix, ct);
                        return;
                    }

                    if ((method == "GET" || method == "HEAD") &&
                        (path.StartsWith("/api/download/", StringComparison.Ordinal) ||
                         path.StartsWith("/api/preview/", StringComparison.Ordinal)))
                    {
                        bool isPreview = path.StartsWith("/api/preview/", StringComparison.Ordinal);
                        string id = path.Substring(isPreview ? "/api/preview/".Length : "/api/download/".Length);
                        await HandleFileDownloadAsync(stream, id, headers, method == "HEAD", isPreview, ct);
                        return;
                    }

                    await SendResponseAsync(stream, "404 Not Found", "application/json; charset=utf-8",
                        Encoding.UTF8.GetBytes("{\"ok\":false,\"error\":\"Not Found\"}"), ct);
                }
                catch { }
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

            byte[] body = await ReadExactAsync(stream, bodyPrefix, contentLength, ct);
            string rawUtf8 = Encoding.UTF8.GetString(body);
            string text = rawUtf8;
            string? sender = headers.TryGetValue("x-sender-name", out string? sh) ? Uri.UnescapeDataString(sh) : null;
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

                    byte[] buf = new byte[ChunkSize];
                    DateTime lastNotify = DateTime.UtcNow;

                    while (received < contentLength)
                    {
                        int toRead = (int)Math.Min(buf.Length, contentLength - received);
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
                            StateChanged?.Invoke();
                        }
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

                ActiveTransfer = null;
                StateChanged?.Invoke();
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
                item = _items.FirstOrDefault(x => x.Id == itemId);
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
            string mime = GuessMimeType(fi.Extension);
            string encodedName = Uri.EscapeDataString(fi.Name);

            var sb = new StringBuilder();
            sb.Append(isRange ? "HTTP/1.1 206 Partial Content\r\n" : "HTTP/1.1 200 OK\r\n");
            sb.Append($"Content-Type: {mime}\r\n");
            sb.Append($"Content-Length: {contentLen}\r\n");
            sb.Append("Accept-Ranges: bytes\r\n");
            if (isRange) sb.Append($"Content-Range: bytes {start}-{end}/{totalLen}\r\n");
            if (!isInline) sb.Append($"Content-Disposition: attachment; filename*=UTF-8''{encodedName}\r\n");
            sb.Append("Access-Control-Allow-Origin: *\r\n");
            sb.Append("Connection: close\r\n\r\n");

            await stream.WriteAsync(Encoding.UTF8.GetBytes(sb.ToString()), ct);
            if (isHead || contentLen == 0) return;

            using var fs = new FileStream(fi.FullName, FileMode.Open, FileAccess.Read, FileShare.Read, ChunkSize, useAsync: true);
            fs.Seek(start, SeekOrigin.Begin);
            byte[] buf = new byte[ChunkSize];
            long remaining = contentLen;
            while (remaining > 0)
            {
                int toRead = (int)Math.Min(buf.Length, remaining);
                int read = await fs.ReadAsync(buf.AsMemory(0, toRead), ct);
                if (read <= 0) break;
                await stream.WriteAsync(buf.AsMemory(0, read), ct);
                remaining -= read;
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

        private static async Task<byte[]> ReadExactAsync(NetworkStream stream, byte[] prefix, int totalLength, CancellationToken ct)
        {
            byte[] result = new byte[totalLength];
            int copied = Math.Min(prefix.Length, totalLength);
            if (copied > 0) Buffer.BlockCopy(prefix, 0, result, 0, copied);

            while (copied < totalLength)
            {
                int read = await stream.ReadAsync(result.AsMemory(copied, totalLength - copied), ct);
                if (read <= 0) break;
                copied += read;
            }
            return result;
        }

        private static async Task SendResponseAsync(
            NetworkStream stream, string status, string contentType, byte[] body, CancellationToken ct)
        {
            string head =
                $"HTTP/1.1 {status}\r\n" +
                $"Content-Type: {contentType}\r\n" +
                $"Content-Length: {body.Length}\r\n" +
                "Access-Control-Allow-Origin: *\r\n" +
                "Connection: close\r\n\r\n";
            await stream.WriteAsync(Encoding.ASCII.GetBytes(head), ct);
            if (body.Length > 0)
            {
                await stream.WriteAsync(body, ct);
            }
        }

        private static string SanitizeFileName(string name)
        {
            string clean = Path.GetFileName(name.Replace('\\', '/'));
            foreach (char c in Path.GetInvalidFileNameChars())
            {
                clean = clean.Replace(c, '_');
            }
            clean = clean.Trim();
            return string.IsNullOrWhiteSpace(clean) ? $"file_{DateTimeOffset.UtcNow.ToUnixTimeSeconds()}" : clean;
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
                byte[] buffer = new byte[ChunkSize];
                long sent = 0;
                DateTime lastReport = DateTime.MinValue;
                int read;
                while ((read = await _source.ReadAsync(buffer)) > 0)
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
<title>Boring Notch 局域网快传</title>
<style>
  :root{--bg:#0b0c10;--card:#151821;--accent:#38bdf8;--text:#f3f4f6;--muted:#9ca3af;}
  *{box-sizing:border-box}
  body{margin:0;background:var(--bg);color:var(--text);font-family:-apple-system,BlinkMacSystemFont,"Segoe UI","Microsoft YaHei",sans-serif;padding:14px;max-width:560px;margin:auto}
  .hdr{display:flex;justify-content:space-between;align-items:center;margin-bottom:12px}
  .title{font-size:18px;font-weight:700}
  .badge{font-size:12px;color:var(--accent);background:rgba(56,189,248,.14);padding:4px 10px;border-radius:999px}
  .card{background:var(--card);border:1px solid rgba(255,255,255,.08);border-radius:14px;padding:12px;margin-bottom:12px}
  .btn{display:inline-flex;align-items:center;justify-content:center;gap:6px;background:var(--accent);color:#03131d;border:none;border-radius:10px;padding:10px 14px;font-weight:700;font-size:14px;cursor:pointer;width:100%}
  .btn:disabled{opacity:.5}
  textarea{width:100%;min-height:66px;background:#0f1117;color:var(--text);border:1px solid rgba(255,255,255,.12);border-radius:10px;padding:10px;font-size:14px;resize:vertical}
  .row{display:flex;gap:8px;margin-top:8px}
  .prog{height:6px;background:rgba(255,255,255,.1);border-radius:99px;overflow:hidden;margin-top:8px;display:none}
  .prog>div{height:100%;background:var(--accent);width:0%;transition:width .1s}
  .item{display:flex;justify-content:space-between;align-items:center;gap:8px;padding:10px 0;border-bottom:1px solid rgba(255,255,255,.07)}
  .item:last-child{border-bottom:none}
  .meta{font-size:12px;color:var(--muted)}
  .dl{background:rgba(255,255,255,.12);color:#fff;text-decoration:none;padding:6px 10px;border-radius:8px;font-size:12px;white-space:nowrap}
</style>
</head>
<body>
  <div class="hdr">
    <div class="title">Boring Notch 快传</div>
    <div class="badge" id="devName">连接中…</div>
  </div>
  <div class="card">
    <input type="file" id="fileInput" multiple style="display:none"/>
    <button class="btn" id="pickBtn">选择照片 / 视频 / 文件发送到电脑</button>
    <div class="prog" id="progBox"><div id="progBar"></div></div>
    <div class="meta" id="uploadStatus" style="margin-top:6px">原图原画质局域网直传，不压缩</div>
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
let rev=-1;
const fileInput=document.getElementById('fileInput');
document.getElementById('pickBtn').onclick=()=>fileInput.click();
fileInput.onchange=async()=>{
  const files=[...fileInput.files]; if(!files.length) return;
  const box=document.getElementById('progBox'), bar=document.getElementById('progBar'), st=document.getElementById('uploadStatus');
  box.style.display='block';
  for(let i=0;i<files.length;i++){
    const f=files[i]; st.textContent=`正在发送 (${i+1}/${files.length})：${f.name}`;
    await new Promise((resolve,reject)=>{
      const xhr=new XMLHttpRequest();
      xhr.open('POST','/api/upload?name='+encodeURIComponent(f.name));
      xhr.upload.onprogress=e=>{if(e.lengthComputable) bar.style.width=Math.round(e.loaded*100/e.total)+'%';};
      xhr.onload=()=>xhr.status<300?resolve():reject();
      xhr.onerror=reject;
      xhr.send(f);
    }).catch(()=>{st.textContent='发送失败：'+f.name;});
  }
  st.textContent='发送完成！'; bar.style.width='100%'; fileInput.value=''; poll();
};
document.getElementById('sendTxtBtn').onclick=async()=>{
  const el=document.getElementById('txtInput'), t=el.value.trim(); if(!t) return;
  await fetch('/api/text',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({text:t})});
  el.value=''; poll();
};
function fmtSize(b){if(b<1024)return b+' B';if(b<1048576)return (b/1024).toFixed(1)+' KB';if(b<1073741824)return (b/1048576).toFixed(2)+' MB';return (b/1073741824).toFixed(2)+' GB';}
async function poll(){
  try{
    const r=await fetch('/api/state?rev='+rev); const d=await r.json();
    if(d.unchanged) return; rev=d.revision;
    document.getElementById('devName').textContent=d.deviceName||'电脑';
    const list=document.getElementById('list');
    if(!d.items||!d.items.length){list.innerHTML='<div class="meta">暂无记录</div>';return;}
    list.innerHTML=d.items.map(it=>{
      if(it.kind==='sharedFile'||it.kind==='receivedFile'){
        return `<div class="item"><div><div style="word-break:break-all">${it.title}</div><div class="meta">${fmtSize(it.fileSize)}</div></div><a class="dl" href="/api/download/${it.id}">下载</a></div>`;
      }
      const safe=(it.text||it.title||'').replace(/</g,'&lt;');
      return `<div class="item"><div style="word-break:break-all">${safe}</div><button class="dl" style="border:none;cursor:pointer" onclick="navigator.clipboard?.writeText(${JSON.stringify(it.text||'')})">复制</button></div>`;
    }).join('');
  }catch{}
}
poll(); setInterval(poll, 1500);
</script>
</body>
</html>
""";
    }
}
