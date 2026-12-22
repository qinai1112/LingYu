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
    public sealed partial class LanTransferService
    {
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

    }
}
