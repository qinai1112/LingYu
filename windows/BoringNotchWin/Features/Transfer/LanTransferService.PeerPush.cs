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

    }
}
