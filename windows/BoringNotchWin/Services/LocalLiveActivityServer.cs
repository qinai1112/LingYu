using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed class LocalLiveActivityServer : IDisposable
    {
        public const int DefaultPort = 19388;
        public const int MaxPortOffset = 10;
        public const int MaxBodyBytes = 16 * 1024;
        public const int MaxRawRequestBytes = 20 * 1024;

        private static readonly JsonSerializerOptions JsonOptions = new()
        {
            PropertyNameCaseInsensitive = true,
            WriteIndented = false
        };

        // Singleton Shared MUST be declared after all static readonly fields.
        public static readonly LocalLiveActivityServer Shared = new();

        private readonly object _lock = new();
        private readonly ConcurrentDictionary<string, (TaskCompletionSource<string> Tcs, string ActivityId)> _pendingApprovals = new(StringComparer.Ordinal);
        private TcpListener? _listener;
        private CancellationTokenSource? _cts;
        private string _authToken = "";
        private string _startedAtIso = "";

        public bool IsRunning { get; private set; }
        public int ActivePort { get; private set; } = DefaultPort;
        public bool DiscoveryFileWritten { get; private set; }
        public string? LastError { get; private set; }

        public event Action? StateChanged;

        private LocalLiveActivityServer()
        {
            LiveActivityHub.Shared.RegisterCallbackHandler("approval:", (cbId, decision) =>
            {
                ResolvePendingApproval(cbId, decision);
            });
        }

        public void StartIfEnabled()
        {
            var s = SettingsService.Shared.Current;
            if (!s.LiveActivityApiEnabled)
            {
                Stop();
                return;
            }

            lock (_lock)
            {
                if (IsRunning) return;
                if (string.IsNullOrEmpty(_authToken))
                {
                    _authToken = GenerateSecureToken();
                }

                int preferred = Math.Clamp(s.LiveActivityApiPort, 1024, 65500);
                TcpListener? bound = null;
                int boundPort = preferred;
                Exception? lastEx = null;

                for (int offset = 0; offset <= MaxPortOffset; offset++)
                {
                    int candidate = preferred + offset;
                    if (candidate > 65534) break;
                    try
                    {
                        var l = new TcpListener(IPAddress.Loopback, candidate);
                        l.Start();
                        bound = l;
                        boundPort = candidate;
                        break;
                    }
                    catch (Exception ex)
                    {
                        lastEx = ex;
                    }
                }

                if (bound == null)
                {
                    LastError = $"无法在 127.0.0.1:{preferred}–{preferred + MaxPortOffset} 绑定端口：{lastEx?.Message}";
                    IsRunning = false;
                    DiscoveryFileWritten = false;
                }
                else
                {
                    _listener = bound;
                    _cts = new CancellationTokenSource();
                    ActivePort = boundPort;
                    IsRunning = true;
                    LastError = null;
                    _startedAtIso = DateTimeOffset.UtcNow.ToString("O");
                    DiscoveryFileWritten = WriteDiscoveryFile(boundPort, _authToken, _startedAtIso);
                    var token = _cts.Token;
                    _ = Task.Run(() => AcceptLoopAsync(bound, token), token);
                }
            }

            StateChanged?.Invoke();
        }

        public void Stop()
        {
            foreach (string key in _pendingApprovals.Keys)
            {
                ResolvePendingApproval(key, "fallback");
            }
            bool changed;
            lock (_lock)
            {
                changed = IsRunning || DiscoveryFileWritten || _listener != null;
                try { _cts?.Cancel(); } catch { }
                try { _listener?.Stop(); } catch { }
                try { _cts?.Dispose(); } catch { }
                _cts = null;
                _listener = null;
                IsRunning = false;
                DiscoveryFileWritten = false;
            }

            if (changed)
            {
                RemoveDiscoveryFile();
                LiveActivityHub.Shared.RemoveAllExternal(LiveActivitySource.LocalApi);
                StateChanged?.Invoke();
            }
        }

        public void Dispose() => Stop();

        public void SendSelfTestActivity()
        {
            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
            {
                Id = "local.selftest",
                Source = LiveActivitySource.LocalApi,
                Priority = 65,
                Status = LiveActivityStatus.Running,
                Progress = 0.72,
                Title = "本地 API 测试 · 编译中",
                CompactText = "72%",
                Icon = "github",
                AccentHex = "#38BDF8",
                Actions = new[]
                {
                    new LiveActivityAction { Label = "关闭", Type = LiveActivityActionType.Dismiss, AccentHex = "#64748B" }
                },
                UpdatedAt = DateTimeOffset.UtcNow,
                ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(8),
                Dismissible = true
            });
        }

        public string BuildSamplePowerShellCommand()
        {
            return "$c = Get-Content \"$env:USERPROFILE\\.lingyu\\api.json\" | ConvertFrom-Json; " +
                   "Invoke-RestMethod -Method Post -Uri \"http://127.0.0.1:$($c.port)/v1/notify\" " +
                   "-Headers @{ Authorization = \"Bearer $($c.token)\" } -ContentType 'application/json' " +
                   "-Body '{\"title\":\"构建完成 · 测试通知\",\"status\":\"success\",\"icon\":\"check\",\"durationSeconds\":5}'";
        }

        private async Task AcceptLoopAsync(TcpListener listener, CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                try
                {
                    var client = await listener.AcceptTcpClientAsync(ct).ConfigureAwait(false);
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
                catch
                {
                    if (ct.IsCancellationRequested) break;
                    try { await Task.Delay(120, ct).ConfigureAwait(false); } catch { break; }
                }
            }
        }

        private async Task HandleClientAsync(TcpClient client, CancellationToken ct)
        {
            using (client)
            {
                client.ReceiveTimeout = 3000;
                client.SendTimeout = 3000;

                try
                {
                    using var stream = client.GetStream();
                    using var ms = new MemoryStream();
                    byte[] buf = new byte[4096];
                    int headerEnd = -1;
                    int contentLength = 0;

                    while (!ct.IsCancellationRequested)
                    {
                        int read = await stream.ReadAsync(buf.AsMemory(0, buf.Length), ct).ConfigureAwait(false);
                        if (read <= 0) break;
                        ms.Write(buf, 0, read);

                        if (ms.Length > MaxRawRequestBytes)
                        {
                            await WriteJsonResponseAsync(stream, 413, "Payload Too Large", "{\"error\":\"request_too_large\"}", ct).ConfigureAwait(false);
                            return;
                        }

                        if (headerEnd < 0)
                        {
                            headerEnd = FindHeaderEnd(ms.GetBuffer(), (int)ms.Length);
                            if (headerEnd >= 0)
                            {
                                string headerStr = Encoding.UTF8.GetString(ms.GetBuffer(), 0, headerEnd);
                                contentLength = ParseContentLength(headerStr);
                                if (contentLength > MaxBodyBytes)
                                {
                                    await WriteJsonResponseAsync(stream, 413, "Payload Too Large", "{\"error\":\"body_too_large\"}", ct).ConfigureAwait(false);
                                    return;
                                }
                            }
                        }

                        if (headerEnd >= 0 && ms.Length >= headerEnd + 4 + contentLength)
                        {
                            break;
                        }
                    }

                    if (headerEnd < 0)
                    {
                        await WriteJsonResponseAsync(stream, 400, "Bad Request", "{\"error\":\"malformed_http\"}", ct).ConfigureAwait(false);
                        return;
                    }

                    byte[] raw = ms.ToArray();
                    string headerText = Encoding.UTF8.GetString(raw, 0, headerEnd);
                    int bodyStart = headerEnd + 4;
                    int bodyLen = Math.Min(contentLength, Math.Max(0, raw.Length - bodyStart));
                    string bodyText = bodyLen > 0 ? Encoding.UTF8.GetString(raw, bodyStart, bodyLen) : "";

                    var (status, reason, json) = await RouteRequestAsync(headerText, bodyText, ct).ConfigureAwait(false);
                    await WriteJsonResponseAsync(stream, status, reason, json, ct).ConfigureAwait(false);
                }
                catch { }
            }
        }

        private async Task<(int Status, string Reason, string Json)> RouteRequestAsync(string headerText, string bodyText, CancellationToken ct)
        {
            string[] lines = headerText.Split(new[] { "\r\n" }, StringSplitOptions.None);
            if (lines.Length == 0) return (400, "Bad Request", "{\"error\":\"empty_request\"}");

            string[] reqLine = lines[0].Split(' ');
            if (reqLine.Length < 2) return (400, "Bad Request", "{\"error\":\"invalid_request_line\"}");

            string method = reqLine[0].Trim().ToUpperInvariant();
            string rawPath = reqLine[1].Trim();
            int qIdx = rawPath.IndexOf('?');
            string path = qIdx >= 0 ? rawPath[..qIdx] : rawPath;

            var headers = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            for (int i = 1; i < lines.Length; i++)
            {
                int colon = lines[i].IndexOf(':');
                if (colon > 0)
                {
                    headers[lines[i][..colon].Trim()] = lines[i][(colon + 1)..].Trim();
                }
            }

            // 1. Reject cross-origin browser requests
            if (headers.ContainsKey("Origin"))
            {
                return (403, "Forbidden", "{\"error\":\"origin_not_allowed\"}");
            }

            // 2. Strict loopback Host header validation (DNS Rebinding protection)
            if (!headers.TryGetValue("Host", out string? host) || !IsAllowedLoopbackHost(host))
            {
                return (403, "Forbidden", "{\"error\":\"invalid_host\"}");
            }

            // 3. Constant-time Bearer token validation
            if (!headers.TryGetValue("Authorization", out string? auth) ||
                !auth.StartsWith("Bearer ", StringComparison.Ordinal))
            {
                return (401, "Unauthorized", "{\"error\":\"missing_bearer_token\"}");
            }

            string provided = auth[7..].Trim();
            if (!ConstantTimeEquals(provided, _authToken))
            {
                return (401, "Unauthorized", "{\"error\":\"invalid_token\"}");
            }

            // 4. Route
            if (method == "GET" && path == "/v1/health")
            {
                string payload = JsonSerializer.Serialize(new
                {
                    ok = true,
                    port = ActivePort,
                    pid = Environment.ProcessId,
                    activeExternalCount = LiveActivityHub.Shared.GetExternalActivitiesSnapshot().Count
                });
                return (200, "OK", payload);
            }

            if (method == "GET" && path == "/v1/activities")
            {
                string payload = JsonSerializer.Serialize(new
                {
                    ok = true,
                    pinnedPrimaryId = LiveActivityHub.Shared.PinnedPrimaryId,
                    activities = LiveActivityHub.Shared.GetExternalActivitiesSnapshot()
                });
                return (200, "OK", payload);
            }

            if (method == "POST" && path == "/v1/activities")
            {
                return HandlePostActivity(bodyText);
            }

            if (method == "POST" && path == "/v1/notify")
            {
                return HandlePostNotify(bodyText);
            }

            if (method == "POST" && path == "/v1/approvals")
            {
                return await HandlePostApprovalAsync(bodyText, ct).ConfigureAwait(false);
            }

            if (method == "POST" && path == "/v1/ci/wake")
            {
                GitHubCiMonitorService.Shared.WakeNow();
                return (200, "OK", "{\"ok\":true}");
            }

            if (method == "DELETE" && path.StartsWith("/v1/activities/", StringComparison.Ordinal))
            {
                string id = Uri.UnescapeDataString(path["/v1/activities/".Length..]);
                if (string.IsNullOrWhiteSpace(id)) return (400, "Bad Request", "{\"error\":\"missing_id\"}");
                LiveActivityHub.Shared.RemoveExternal(id);
                return (200, "OK", JsonSerializer.Serialize(new { ok = true, deleted = id }));
            }

            return (404, "Not Found", "{\"error\":\"not_found\"}");
        }

        private (int, string, string) HandlePostActivity(string bodyText)
        {
            UpsertActivityDto? dto;
            try
            {
                dto = JsonSerializer.Deserialize<UpsertActivityDto>(bodyText, JsonOptions);
            }
            catch
            {
                return (400, "Bad Request", "{\"error\":\"invalid_json\"}");
            }

            if (dto == null || string.IsNullOrWhiteSpace(dto.Id) || string.IsNullOrWhiteSpace(dto.Title))
            {
                return (400, "Bad Request", "{\"error\":\"invalid_id_or_title\"}");
            }

            string id = dto.Id.Trim();
            if (id.StartsWith("builtin.", StringComparison.OrdinalIgnoreCase))
            {
                return (400, "Bad Request", "{\"error\":\"reserved_id_prefix\"}");
            }

            var source = (dto.Source ?? "").ToLowerInvariant() switch
            {
                "githubci" or "github_ci" => LiveActivitySource.GitHubCi,
                "aiagent" or "ai_agent" => LiveActivitySource.AiAgent,
                _ => LiveActivitySource.LocalApi
            };

            var status = (dto.Status ?? "").ToLowerInvariant() switch
            {
                "waiting" => LiveActivityStatus.Waiting,
                "success" => LiveActivityStatus.Success,
                "error" => LiveActivityStatus.Error,
                _ => LiveActivityStatus.Running
            };

            double ttl = Math.Clamp(dto.TtlSeconds ?? LiveActivityHub.DefaultExternalTtlSeconds, 1.0, LiveActivityHub.MaxExternalTtlSeconds);
            var safeActions = new List<LiveActivityAction>(2);
            if (dto.Actions != null)
            {
                foreach (var act in dto.Actions)
                {
                    if (safeActions.Count >= 2) break;
                    string label = (act.Label ?? "").Trim();
                    if (string.IsNullOrEmpty(label)) continue;
                    string shortLabel = label.Length > 16 ? label[..16] : label;
                    switch ((act.Type ?? "").ToLowerInvariant())
                    {
                        case "open_url":
                            if (!string.IsNullOrWhiteSpace(act.Url) &&
                                Uri.TryCreate(act.Url.Trim(), UriKind.Absolute, out var uri) &&
                                (uri.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase) ||
                                 uri.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase)))
                            {
                                safeActions.Add(new LiveActivityAction
                                {
                                    Label = shortLabel,
                                    Type = LiveActivityActionType.OpenUrl,
                                    Url = uri.AbsoluteUri,
                                    AccentHex = act.AccentHex
                                });
                            }
                            break;
                        case "focus_app":
                            if (!string.IsNullOrWhiteSpace(act.AppIdentifier))
                            {
                                safeActions.Add(new LiveActivityAction
                                {
                                    Label = shortLabel,
                                    Type = LiveActivityActionType.FocusApp,
                                    AppIdentifier = act.AppIdentifier.Trim(),
                                    AccentHex = act.AccentHex
                                });
                            }
                            break;
                        case "dismiss":
                            safeActions.Add(new LiveActivityAction
                            {
                                Label = shortLabel,
                                Type = LiveActivityActionType.Dismiss,
                                AccentHex = act.AccentHex
                            });
                            break;
                    }
                }
            }

            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
            {
                Id = id,
                Source = source,
                Priority = Math.Clamp(dto.Priority ?? LiveActivityPriority.LocalApiDefault, 1, 94),
                Status = status,
                Progress = dto.Progress,
                IsIndeterminate = dto.IsIndeterminate ?? false,
                Title = dto.Title.Trim(),
                CompactText = dto.CompactText ?? "",
                Icon = dto.Icon ?? "bolt",
                AccentHex = dto.AccentHex ?? "#38BDF8",
                Actions = safeActions,
                UpdatedAt = DateTimeOffset.UtcNow,
                ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(ttl),
                Dismissible = dto.Dismissible ?? true
            });

            return (200, "OK", JsonSerializer.Serialize(new { ok = true, id }));
        }

        private async Task<(int, string, string)> HandlePostApprovalAsync(string bodyText, CancellationToken ct)
        {
            ApprovalDto? dto;
            try
            {
                dto = JsonSerializer.Deserialize<ApprovalDto>(bodyText, JsonOptions);
            }
            catch
            {
                return (400, "Bad Request", "{\"error\":\"invalid_json\"}");
            }

            string title = (dto?.Title ?? "").Trim();
            if (string.IsNullOrEmpty(title)) return (400, "Bad Request", "{\"error\":\"empty_title\"}");

            string approvalKey = $"approval:{Guid.NewGuid().ToString("N")[..10]}";
            string activityId = !string.IsNullOrWhiteSpace(dto?.Id) ? dto!.Id!.Trim() : approvalKey;
            double timeoutSec = Math.Clamp(dto?.TimeoutSeconds ?? 55.0, 5.0, 115.0);

            var tcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
            _pendingApprovals[approvalKey] = (tcs, activityId);

            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
            {
                Id = activityId,
                Source = LiveActivitySource.AiAgent,
                Priority = LiveActivityPriority.UrgentApproval,
                Status = LiveActivityStatus.Waiting,
                IsIndeterminate = true,
                Title = title,
                CompactText = string.IsNullOrWhiteSpace(dto?.CompactText) ? "待确认" : dto!.CompactText!,
                Icon = string.IsNullOrWhiteSpace(dto?.Icon) ? "claude" : dto!.Icon!,
                AccentHex = "#F59E0B",
                Actions = new[]
                {
                    new LiveActivityAction { Label = "允许", Type = LiveActivityActionType.Callback, CallbackId = approvalKey, Decision = "allow", AccentHex = "#22C55E" },
                    new LiveActivityAction { Label = "拒绝", Type = LiveActivityActionType.Callback, CallbackId = approvalKey, Decision = "deny", AccentHex = "#EF4444" }
                },
                UpdatedAt = DateTimeOffset.UtcNow,
                ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(timeoutSec + 2),
                Dismissible = true
            });

            string decision = "fallback";
            try
            {
                using var delayCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                var delayTask = Task.Delay(TimeSpan.FromSeconds(timeoutSec), delayCts.Token);
                var winner = await Task.WhenAny(tcs.Task, delayTask).ConfigureAwait(false);
                if (winner == tcs.Task)
                {
                    delayCts.Cancel();
                    decision = await tcs.Task.ConfigureAwait(false);
                }
            }
            catch { }
            finally
            {
                _pendingApprovals.TryRemove(approvalKey, out _);
                LiveActivityHub.Shared.RemoveExternal(activityId);
            }

            return (200, "OK", JsonSerializer.Serialize(new { ok = true, decision }));
        }

        private void ResolvePendingApproval(string callbackId, string decision)
        {
            if (_pendingApprovals.TryRemove(callbackId, out var entry))
            {
                LiveActivityHub.Shared.RemoveExternal(entry.ActivityId);
                entry.Tcs.TrySetResult(decision);
            }
        }

        private (int, string, string) HandlePostNotify(string bodyText)
        {
            NotifyDto? dto;
            try
            {
                dto = JsonSerializer.Deserialize<NotifyDto>(bodyText, JsonOptions);
            }
            catch
            {
                return (400, "Bad Request", "{\"error\":\"invalid_json\"}");
            }

            string title = (dto?.Title ?? "").Trim();
            if (string.IsNullOrEmpty(title)) return (400, "Bad Request", "{\"error\":\"empty_title\"}");

            var status = (dto?.Status ?? "").ToLowerInvariant() switch
            {
                "waiting" => LiveActivityStatus.Waiting,
                "error" => LiveActivityStatus.Error,
                "running" => LiveActivityStatus.Running,
                _ => LiveActivityStatus.Success
            };

            double dur = Math.Clamp(dto?.DurationSeconds ?? 3.5, 1.0, 15.0);
            string id = $"notify.{Guid.NewGuid().ToString("N")[..8]}";
            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
            {
                Id = id,
                Source = LiveActivitySource.LocalApi,
                Priority = 85,
                Status = status,
                Title = title,
                CompactText = dto?.CompactText ?? "",
                Icon = dto?.Icon ?? (status == LiveActivityStatus.Error ? "warning" : "check"),
                AccentHex = dto?.AccentHex ?? (status == LiveActivityStatus.Error ? "#EF4444" : "#22C55E"),
                UpdatedAt = DateTimeOffset.UtcNow,
                ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(dur),
                Dismissible = true
            });

            return (200, "OK", JsonSerializer.Serialize(new { ok = true, id }));
        }

        private async Task<(int, string, string)> HandlePostApprovalAsync(string bodyText, CancellationToken ct)
        {
            ApprovalDto? dto;
            try
            {
                dto = JsonSerializer.Deserialize<ApprovalDto>(bodyText, JsonOptions);
            }
            catch
            {
                return (400, "Bad Request", "{\"error\":\"invalid_json\"}");
            }

            string title = (dto?.Title ?? "").Trim();
            if (string.IsNullOrEmpty(title)) return (400, "Bad Request", "{\"error\":\"empty_title\"}");

            string approvalKey = $"approval:{Guid.NewGuid().ToString("N")[..10]}";
            string activityId = !string.IsNullOrWhiteSpace(dto?.Id) ? dto!.Id!.Trim() : approvalKey;
            double timeoutSec = Math.Clamp(dto?.TimeoutSeconds ?? 55.0, 5.0, 115.0);

            var tcs = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
            _pendingApprovals[approvalKey] = (tcs, activityId);

            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
            {
                Id = activityId,
                Source = LiveActivitySource.AiAgent,
                Priority = LiveActivityPriority.UrgentApproval,
                Status = LiveActivityStatus.Waiting,
                IsIndeterminate = true,
                Title = title,
                CompactText = string.IsNullOrWhiteSpace(dto?.CompactText) ? "待确认" : dto!.CompactText!,
                Icon = string.IsNullOrWhiteSpace(dto?.Icon) ? "claude" : dto!.Icon!,
                AccentHex = "#F59E0B",
                Actions = new[]
                {
                    new LiveActivityAction { Label = "允许", Type = LiveActivityActionType.Callback, CallbackId = approvalKey, Decision = "allow", AccentHex = "#22C55E" },
                    new LiveActivityAction { Label = "拒绝", Type = LiveActivityActionType.Callback, CallbackId = approvalKey, Decision = "deny", AccentHex = "#EF4444" }
                },
                UpdatedAt = DateTimeOffset.UtcNow,
                ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(timeoutSec + 2),
                Dismissible = true
            });

            string decision = "fallback";
            try
            {
                using var delayCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                var delayTask = Task.Delay(TimeSpan.FromSeconds(timeoutSec), delayCts.Token);
                var winner = await Task.WhenAny(tcs.Task, delayTask).ConfigureAwait(false);
                if (winner == tcs.Task)
                {
                    delayCts.Cancel();
                    decision = await tcs.Task.ConfigureAwait(false);
                }
            }
            catch { }
            finally
            {
                _pendingApprovals.TryRemove(approvalKey, out _);
                LiveActivityHub.Shared.RemoveExternal(activityId);
            }

            return (200, "OK", JsonSerializer.Serialize(new { ok = true, decision }));
        }

        private void ResolvePendingApproval(string callbackId, string decision)
        {
            if (_pendingApprovals.TryRemove(callbackId, out var entry))
            {
                LiveActivityHub.Shared.RemoveExternal(entry.ActivityId);
                entry.Tcs.TrySetResult(decision);
            }
        }

        private bool IsAllowedLoopbackHost(string host)
        {
            string h = host.Trim().ToLowerInvariant();
            return h == "127.0.0.1"
                || h == $"127.0.0.1:{ActivePort}"
                || h == "localhost"
                || h == $"localhost:{ActivePort}";
        }

        private static bool ConstantTimeEquals(string a, string b)
        {
            if (string.IsNullOrEmpty(a) || string.IsNullOrEmpty(b)) return false;
            byte[] ba = Encoding.UTF8.GetBytes(a);
            byte[] bb = Encoding.UTF8.GetBytes(b);
            return ba.Length == bb.Length && CryptographicOperations.FixedTimeEquals(ba, bb);
        }

        private static string GenerateSecureToken()
        {
            byte[] bytes = RandomNumberGenerator.GetBytes(32);
            return "ly_live_" + Convert.ToHexString(bytes).ToLowerInvariant();
        }

        private static int FindHeaderEnd(byte[] buf, int length)
        {
            for (int i = 0; i <= length - 4; i++)
            {
                if (buf[i] == 13 && buf[i + 1] == 10 && buf[i + 2] == 13 && buf[i + 3] == 10)
                    return i;
            }
            return -1;
        }

        private static int ParseContentLength(string headerText)
        {
            foreach (string line in headerText.Split(new[] { "\r\n" }, StringSplitOptions.None))
            {
                int colon = line.IndexOf(':');
                if (colon > 0 && line[..colon].Trim().Equals("Content-Length", StringComparison.OrdinalIgnoreCase))
                {
                    if (int.TryParse(line[(colon + 1)..].Trim(), out int len) && len >= 0) return len;
                }
            }
            return 0;
        }

        private static async Task WriteJsonResponseAsync(NetworkStream stream, int status, string reason, string json, CancellationToken ct)
        {
            byte[] body = Encoding.UTF8.GetBytes(json);
            string header = $"HTTP/1.1 {status} {reason}\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: {body.Length}\r\nConnection: close\r\n\r\n";
            byte[] headerBytes = Encoding.ASCII.GetBytes(header);
            await stream.WriteAsync(headerBytes, ct).ConfigureAwait(false);
            await stream.WriteAsync(body, ct).ConfigureAwait(false);
            await stream.FlushAsync(ct).ConfigureAwait(false);
        }

        private static string GetDiscoveryFilePath()
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            return Path.Combine(home, ".lingyu", "api.json");
        }

        private static bool WriteDiscoveryFile(int port, string token, string startedAtIso)
        {
            try
            {
                string path = GetDiscoveryFilePath();
                string? dir = Path.GetDirectoryName(path);
                if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
                string json = JsonSerializer.Serialize(new
                {
                    version = 1,
                    host = "127.0.0.1",
                    port,
                    token,
                    pid = Environment.ProcessId,
                    startedAt = startedAtIso
                }, new JsonSerializerOptions { WriteIndented = true });
                File.WriteAllText(path, json, new UTF8Encoding(encoderShouldEmitUTF8Identifier: false));
                return true;
            }
            catch
            {
                return false;
            }
        }

        private static void RemoveDiscoveryFile()
        {
            try
            {
                string path = GetDiscoveryFilePath();
                if (File.Exists(path)) File.Delete(path);
            }
            catch { }
        }

        private sealed class UpsertActionDto
        {
            public string? Label { get; set; }
            public string? Type { get; set; }
            public string? Url { get; set; }
            public string? AppIdentifier { get; set; }
            public string? AccentHex { get; set; }
        }

        private sealed class UpsertActivityDto
        {
            public string? Id { get; set; }
            public string? Source { get; set; }
            public int? Priority { get; set; }
            public string? Status { get; set; }
            public double? Progress { get; set; }
            public bool? IsIndeterminate { get; set; }
            public string? Title { get; set; }
            public string? CompactText { get; set; }
            public string? Icon { get; set; }
            public string? AccentHex { get; set; }
            public double? TtlSeconds { get; set; }
            public bool? Dismissible { get; set; }
            public List<UpsertActionDto>? Actions { get; set; }
        }

        private sealed class NotifyDto
        {
            public string? Title { get; set; }
            public string? Status { get; set; }
            public string? CompactText { get; set; }
            public string? Icon { get; set; }
            public string? AccentHex { get; set; }
            public double? DurationSeconds { get; set; }
        }

        private sealed class ApprovalDto
        {
            public string? Id { get; set; }
            public string? Title { get; set; }
            public string? CompactText { get; set; }
            public string? Icon { get; set; }
            public double? TimeoutSeconds { get; set; }
        }
    }
}
