using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed class GitHubCiMonitorService : IDisposable
    {
        private const int IdlePollSeconds = 60;
        private const int ActivePollSeconds = 8;

        private static readonly HttpClient ApiHttp = CreateHttpClient(allowAutoRedirect: true);
        private static readonly HttpClient RedirectProbeHttp = CreateHttpClient(allowAutoRedirect: false);
        private static readonly JsonSerializerOptions JsonOptions = new() { PropertyNameCaseInsensitive = true };

        // Singleton Shared MUST be declared after all static readonly fields.
        public static readonly GitHubCiMonitorService Shared = new();

        private readonly object _lock = new();
        private readonly Dictionary<string, string> _etagByRepo = new(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, List<GhWorkflowRun>> _cachedRunsByRepo = new(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<string> _trackedActiveCommits = new(StringComparer.OrdinalIgnoreCase);
        private CancellationTokenSource? _cts;
        private bool _isSuspended;
        private string? _cachedGhToken;
        private DateTimeOffset _cachedGhTokenAt = DateTimeOffset.MinValue;

        public bool HasActiveBuilds { get; private set; }
        public string AuthSourceLabel { get; private set; } = "未检测";
        public string LastStatusMessage { get; private set; } = "未启用";
        public bool HasCustomPat => !string.IsNullOrEmpty(LoadEncryptedPat());

        public event Action? StateChanged;

        private GitHubCiMonitorService()
        {
            LiveActivityHub.Shared.RegisterCallbackHandler("gh_download:", (cbId, decision) =>
            {
                _ = decision;
                _ = Task.Run(() => HandleDownloadArtifactCallbackAsync(cbId));
            });
        }

        private static HttpClient CreateHttpClient(bool allowAutoRedirect)
        {
            var handler = new HttpClientHandler
            {
                AllowAutoRedirect = allowAutoRedirect,
                AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate
            };
            var client = new HttpClient(handler) { Timeout = TimeSpan.FromSeconds(15) };
            client.DefaultRequestHeaders.UserAgent.ParseAdd("LingYu-Desktop");
            client.DefaultRequestHeaders.Accept.Add(new MediaTypeWithQualityHeaderValue("application/vnd.github+json"));
            client.DefaultRequestHeaders.Add("X-GitHub-Api-Version", "2022-11-28");
            return client;
        }

        public List<string> GetParsedRepos()
        {
            string raw = SettingsService.Shared.Current.GitHubCiRepos ?? "";
            var seen = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var list = new List<string>();
            foreach (string token in raw.Split(new[] { '\r', '\n', ',', ';', ' ' }, StringSplitOptions.RemoveEmptyEntries))
            {
                string t = token.Trim();
                if (IsValidOwnerRepo(t) && seen.Add(t))
                {
                    list.Add(t);
                }
            }
            return list;
        }

        public bool AddRepo(string candidate)
        {
            string t = (candidate ?? "").Trim();
            if (!IsValidOwnerRepo(t)) return false;
            var current = GetParsedRepos();
            if (!current.Any(r => r.Equals(t, StringComparison.OrdinalIgnoreCase)))
            {
                current.Add(t);
                SettingsService.Shared.Current.GitHubCiRepos = string.Join("\n", current);
                SettingsService.Shared.Save();
            }
            if (SettingsService.Shared.Current.GitHubCiMonitorEnabled) WakeNow();
            StateChanged?.Invoke();
            return true;
        }

        public void RemoveRepo(string repo)
        {
            var current = GetParsedRepos().Where(r => !r.Equals(repo, StringComparison.OrdinalIgnoreCase)).ToList();
            SettingsService.Shared.Current.GitHubCiRepos = string.Join("\n", current);
            SettingsService.Shared.Save();
            lock (_lock)
            {
                _etagByRepo.Remove(repo);
                _cachedRunsByRepo.Remove(repo);
            }
            StateChanged?.Invoke();
        }

        public void SaveCustomPat(string pat)
        {
            string trimmed = (pat ?? "").Trim();
            string filePath = GetPatFilePath();
            if (string.IsNullOrEmpty(trimmed))
            {
                ClearCustomPat();
                return;
            }
            try
            {
                string? dir = Path.GetDirectoryName(filePath);
                if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
                byte[] plain = Encoding.UTF8.GetBytes(trimmed);
                byte[] protectedBytes = ProtectedData.Protect(plain, null, DataProtectionScope.CurrentUser);
                File.WriteAllBytes(filePath, protectedBytes);
                AuthSourceLabel = "使用自定义只读 PAT（DPAPI 加密）";
                lock (_lock) { _etagByRepo.Clear(); }
                if (SettingsService.Shared.Current.GitHubCiMonitorEnabled) WakeNow();
            }
            catch { }
            StateChanged?.Invoke();
        }

        public void ClearCustomPat()
        {
            try
            {
                string path = GetPatFilePath();
                if (File.Exists(path)) File.Delete(path);
            }
            catch { }
            AuthSourceLabel = "未检测";
            lock (_lock) { _etagByRepo.Clear(); }
            StateChanged?.Invoke();
        }

        public void StartIfEnabled()
        {
            if (!SettingsService.Shared.Current.GitHubCiMonitorEnabled)
            {
                Stop();
                return;
            }
            if (GetParsedRepos().Count == 0)
            {
                Stop("请先添加至少一个 GitHub 仓库（如 owner/repo）");
                return;
            }
            if (_isSuspended) return;

            lock (_lock)
            {
                if (_cts != null) return;
                _cts = new CancellationTokenSource();
                var token = _cts.Token;
                _ = Task.Run(() => PollLoopAsync(token), token);
            }
        }

        public void Stop(string message = "未启用")
        {
            lock (_lock)
            {
                try { _cts?.Cancel(); } catch { }
                try { _cts?.Dispose(); } catch { }
                _cts = null;
                _trackedActiveCommits.Clear();
            }
            HasActiveBuilds = false;
            LastStatusMessage = message;
            LiveActivityHub.Shared.RemoveAllExternal(LiveActivitySource.GitHubCi);
            StateChanged?.Invoke();
        }

        public void SetSuspended(bool suspended)
        {
            _isSuspended = suspended;
            if (suspended)
            {
                lock (_lock)
                {
                    try { _cts?.Cancel(); } catch { }
                    try { _cts?.Dispose(); } catch { }
                    _cts = null;
                }
            }
            else if (SettingsService.Shared.Current.GitHubCiMonitorEnabled)
            {
                WakeNow();
            }
        }

        public void WakeNow()
        {
            if (!SettingsService.Shared.Current.GitHubCiMonitorEnabled || _isSuspended) return;
            if (GetParsedRepos().Count == 0)
            {
                LastStatusMessage = "请先添加要监控的仓库";
                StateChanged?.Invoke();
                return;
            }
            lock (_lock)
            {
                try { _cts?.Cancel(); } catch { }
                try { _cts?.Dispose(); } catch { }
                _cts = new CancellationTokenSource();
                var token = _cts.Token;
                _ = Task.Run(() => PollLoopAsync(token), token);
            }
        }

        public async Task<string> TestConnectionAsync()
        {
            string? token = await ResolveTokenAsync(forceRefreshGh: true).ConfigureAwait(false);
            if (string.IsNullOrEmpty(token))
            {
                LastStatusMessage = "未检测到 gh 登录态或只读 PAT";
                StateChanged?.Invoke();
                return LastStatusMessage;
            }

            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, "https://api.github.com/user");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                using var resp = await ApiHttp.SendAsync(req).ConfigureAwait(false);
                if (resp.StatusCode == HttpStatusCode.OK)
                {
                    string json = await resp.Content.ReadAsStringAsync().ConfigureAwait(false);
                    using var doc = JsonDocument.Parse(json);
                    string login = doc.RootElement.TryGetProperty("login", out var l) ? (l.GetString() ?? "") : "";
                    LastStatusMessage = string.IsNullOrEmpty(login) ? "已连接 GitHub" : $"已连接 GitHub：@{login}";
                }
                else if (resp.StatusCode == HttpStatusCode.Unauthorized)
                {
                    _cachedGhToken = null;
                    LastStatusMessage = "Token 无效或已过期 (HTTP 401)";
                }
                else
                {
                    LastStatusMessage = $"GitHub 返回 HTTP {(int)resp.StatusCode}";
                }
            }
            catch (Exception ex)
            {
                LastStatusMessage = $"连接失败：{ex.Message}";
            }

            StateChanged?.Invoke();
            return LastStatusMessage;
        }

        public void Dispose() => Stop();

        private async Task PollLoopAsync(CancellationToken ct)
        {
            while (!ct.IsCancellationRequested && SettingsService.Shared.Current.GitHubCiMonitorEnabled && !_isSuspended)
            {
                try
                {
                    await PollOnceAsync(ct).ConfigureAwait(false);
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch { }

                int waitSec = HasActiveBuilds ? ActivePollSeconds : IdlePollSeconds;
                try { await Task.Delay(TimeSpan.FromSeconds(waitSec), ct).ConfigureAwait(false); }
                catch (OperationCanceledException) { break; }
            }
        }

        private async Task PollOnceAsync(CancellationToken ct)
        {
            var repos = GetParsedRepos();
            if (repos.Count == 0)
            {
                HasActiveBuilds = false;
                StateChanged?.Invoke();
                return;
            }

            string? token = await ResolveTokenAsync(forceRefreshGh: false).ConfigureAwait(false);
            if (string.IsNullOrEmpty(token))
            {
                HasActiveBuilds = false;
                LastStatusMessage = "未检测到 gh 登录态或 PAT";
                StateChanged?.Invoke();
                return;
            }

            bool anyActive = false;
            int activeCount = 0;
            var now = DateTimeOffset.UtcNow;

            foreach (string repo in repos)
            {
                if (ct.IsCancellationRequested) return;
                var runs = await FetchLatestRunsAsync(repo, token, ct).ConfigureAwait(false);
                if (runs.Count == 0) continue;

                var groups = runs
                    .Where(r => !string.IsNullOrEmpty(r.HeadSha))
                    .GroupBy(r => r.HeadSha, StringComparer.OrdinalIgnoreCase)
                    .Select(g => new { Sha = g.Key, Runs = g.ToList(), MaxId = g.Max(x => x.Id) })
                    .OrderByDescending(g => g.MaxId)
                    .Take(2);

                string shortRepo = repo.Contains('/') ? repo[(repo.IndexOf('/') + 1)..] : repo;

                foreach (var group in groups)
                {
                    string commitKey = $"{repo}#{group.Sha}";
                    bool inFlight = group.Runs.Any(r => r.IsInFlight);
                    bool wasTracked;
                    lock (_lock) { wasTracked = _trackedActiveCommits.Contains(commitKey); }
                    string shortSha = group.Sha.Length >= 7 ? group.Sha[..7] : group.Sha;
                    string activityId = $"github.ci.{repo.ToLowerInvariant()}.{shortSha}";

                    if (inFlight)
                    {
                        anyActive = true;
                        activeCount++;
                        lock (_lock) { _trackedActiveCommits.Add(commitKey); }

                        int doneSteps = 0;
                        int totalSteps = 0;
                        var wfParts = new List<string>();
                        string? activeStepName = null;

                        foreach (var run in group.Runs.OrderBy(r => r.Name, StringComparer.Ordinal))
                        {
                            var jobs = await FetchJobsAsync(repo, run.Id, token, ct).ConfigureAwait(false);
                            var (done, total, activeStep) = SummarizeSteps(jobs, run.Status);
                            doneSteps += done;
                            totalSteps += total;
                            activeStepName ??= activeStep;
                            string shortWf = ShortenWorkflowName(run.Name);
                            if (run.IsInFlight) wfParts.Add($"{shortWf} {done}/{Math.Max(1, total)}");
                            else if (string.Equals(run.Conclusion, "success", StringComparison.OrdinalIgnoreCase)) wfParts.Add($"{shortWf} ✓");
                            else wfParts.Add($"{shortWf} ✕");
                        }

                        double progress = totalSteps > 0 ? (double)doneSteps / totalSteps : 0.08;
                        string joined = string.Join(" | ", wfParts.Take(2));
                        string title = string.IsNullOrEmpty(joined)
                            ? $"{shortRepo} CI · {activeStepName ?? "编译中"}"
                            : $"{shortRepo} CI · {joined}";
                        string primaryUrl = group.Runs[0].HtmlUrl ?? $"https://github.com/{repo}/actions";

                        LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
                        {
                            Id = activityId,
                            Source = LiveActivitySource.GitHubCi,
                            Priority = LiveActivityPriority.GitHubCi,
                            Status = LiveActivityStatus.Running,
                            Progress = progress,
                            IsIndeterminate = totalSteps == 0,
                            Title = title,
                            CompactText = totalSteps > 0 ? $"{doneSteps}/{totalSteps}" : "运行中",
                            Icon = "github",
                            AccentHex = "#38BDF8",
                            Actions = new[]
                            {
                                new LiveActivityAction { Label = "日志", Type = LiveActivityActionType.OpenUrl, Url = primaryUrl, AccentHex = "#38BDF8" }
                            },
                            UpdatedAt = now,
                            ExpiresAt = now.AddSeconds(180),
                            Dismissible = true
                        });
                    }
                    else if (wasTracked)
                    {
                        lock (_lock) { _trackedActiveCommits.Remove(commitKey); }
                        var failedRuns = group.Runs
                            .Where(r => !string.Equals(r.Conclusion, "success", StringComparison.OrdinalIgnoreCase) &&
                                        !string.Equals(r.Conclusion, "skipped", StringComparison.OrdinalIgnoreCase))
                            .ToList();

                        if (failedRuns.Count == 0)
                        {
                            var first = group.Runs[0];
                            string primaryUrl = first.HtmlUrl ?? $"https://github.com/{repo}/actions";
                            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
                            {
                                Id = activityId,
                                Source = LiveActivitySource.GitHubCi,
                                Priority = 76,
                                Status = LiveActivityStatus.Success,
                                Progress = 1.0,
                                Title = $"{shortRepo} 编译通过",
                                CompactText = "✓",
                                Icon = "check",
                                AccentHex = "#22C55E",
                                Actions = new[]
                                {
                                    new LiveActivityAction { Label = "查看", Type = LiveActivityActionType.OpenUrl, Url = primaryUrl, AccentHex = "#22C55E" },
                                    new LiveActivityAction { Label = "拉包", Type = LiveActivityActionType.Callback, CallbackId = $"gh_download:{repo}:{first.Id}", Decision = "download", AccentHex = "#38BDF8" }
                                },
                                UpdatedAt = now,
                                ExpiresAt = now.AddSeconds(18),
                                Dismissible = true
                            });
                        }
                        else
                        {
                            var failed = failedRuns[0];
                            var jobs = await FetchJobsAsync(repo, failed.Id, token, ct).ConfigureAwait(false);
                            string failedStep = FindFirstFailedStep(jobs) ?? ShortenWorkflowName(failed.Name);
                            string failUrl = jobs.FirstOrDefault(j => string.Equals(j.Conclusion, "failure", StringComparison.OrdinalIgnoreCase))?.HtmlUrl
                                             ?? failed.HtmlUrl
                                             ?? $"https://github.com/{repo}/actions";

                            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
                            {
                                Id = activityId,
                                Source = LiveActivitySource.GitHubCi,
                                Priority = 88,
                                Status = LiveActivityStatus.Error,
                                Progress = 1.0,
                                Title = $"{shortRepo} 失败 · {failedStep}",
                                CompactText = "失败",
                                Icon = "warning",
                                AccentHex = "#EF4444",
                                Actions = new[]
                                {
                                    new LiveActivityAction { Label = "报错日志", Type = LiveActivityActionType.OpenUrl, Url = failUrl, AccentHex = "#EF4444" }
                                },
                                UpdatedAt = now,
                                ExpiresAt = now.AddSeconds(35),
                                Dismissible = true
                            });
                        }
                    }
                }
            }

            HasActiveBuilds = anyActive;
            LastStatusMessage = anyActive
                ? $"检测到 {activeCount} 组活跃编译（8s 轮询）"
                : $"已监控 {repos.Count} 个仓库 · 当前空闲（ETag 60s）";
            StateChanged?.Invoke();
        }

        private async Task<List<GhWorkflowRun>> FetchLatestRunsAsync(string repo, string token, CancellationToken ct)
        {
            string? etag;
            lock (_lock) { _etagByRepo.TryGetValue(repo, out etag); }

            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, $"https://api.github.com/repos/{repo}/actions/runs?per_page=10");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                if (!string.IsNullOrEmpty(etag)) req.Headers.TryAddWithoutValidation("If-None-Match", etag);

                using var resp = await ApiHttp.SendAsync(req, ct).ConfigureAwait(false);
                if (resp.StatusCode == HttpStatusCode.NotModified)
                {
                    lock (_lock) { return _cachedRunsByRepo.TryGetValue(repo, out var cached) ? cached : new List<GhWorkflowRun>(); }
                }
                if (resp.StatusCode == HttpStatusCode.Unauthorized)
                {
                    _cachedGhToken = null;
                    return new List<GhWorkflowRun>();
                }
                if (!resp.IsSuccessStatusCode)
                {
                    lock (_lock) { return _cachedRunsByRepo.TryGetValue(repo, out var cached) ? cached : new List<GhWorkflowRun>(); }
                }

                if (resp.Headers.ETag != null)
                {
                    lock (_lock) { _etagByRepo[repo] = resp.Headers.ETag.Tag; }
                }

                string json = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                var parsed = JsonSerializer.Deserialize<GhRunsResponse>(json, JsonOptions)?.WorkflowRuns ?? new List<GhWorkflowRun>();
                lock (_lock) { _cachedRunsByRepo[repo] = parsed; }
                return parsed;
            }
            catch
            {
                lock (_lock) { return _cachedRunsByRepo.TryGetValue(repo, out var cached) ? cached : new List<GhWorkflowRun>(); }
            }
        }

        private async Task<List<GhJob>> FetchJobsAsync(string repo, long runId, string token, CancellationToken ct)
        {
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, $"https://api.github.com/repos/{repo}/actions/runs/{runId}/jobs?per_page=30");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                using var resp = await ApiHttp.SendAsync(req, ct).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode) return new List<GhJob>();
                string json = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
                return JsonSerializer.Deserialize<GhJobsResponse>(json, JsonOptions)?.Jobs ?? new List<GhJob>();
            }
            catch
            {
                return new List<GhJob>();
            }
        }

        private async Task HandleDownloadArtifactCallbackAsync(string callbackId)
        {
            string[] parts = callbackId.Split(':');
            if (parts.Length != 3 || !long.TryParse(parts[2], out long runId)) return;
            string repo = parts[1];
            string? token = await ResolveTokenAsync(forceRefreshGh: false).ConfigureAwait(false);
            if (string.IsNullOrEmpty(token)) return;

            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Get, $"https://api.github.com/repos/{repo}/actions/runs/{runId}/artifacts");
                req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                using var resp = await ApiHttp.SendAsync(req).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode) return;

                string json = await resp.Content.ReadAsStringAsync().ConfigureAwait(false);
                var artifacts = JsonSerializer.Deserialize<GhArtifactsResponse>(json, JsonOptions)?.Artifacts
                    ?.Where(a => !a.Expired && !string.IsNullOrEmpty(a.ArchiveDownloadUrl))
                    .ToList();
                if (artifacts == null || artifacts.Count == 0) return;

                string downloads = DownloadCenter.DownloadsFolder();
                string shortRepo = repo.Contains('/') ? repo[(repo.IndexOf('/') + 1)..] : repo;
                string targetDir = Path.Combine(downloads, "LingYu-CI", $"{shortRepo}-{runId}");
                Directory.CreateDirectory(targetDir);

                await System.Windows.Application.Current.Dispatcher.InvokeAsync(() => Views.WorkspaceWindow.Open());
                foreach (var art in artifacts)
                {
                    string safeName = string.Join("_", (art.Name ?? "artifact").Split(Path.GetInvalidFileNameChars())) + ".zip";
                    string dest = Path.Combine(targetDir, safeName);
                    async Task<HttpResponseMessage> Request(CancellationToken ct)
                    {
                        using var probe = new HttpRequestMessage(HttpMethod.Get, art.ArchiveDownloadUrl);
                        probe.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                        using var redirect = await RedirectProbeHttp.SendAsync(probe, ct).ConfigureAwait(false);
                        if (redirect.Headers.Location is not { IsAbsoluteUri: true, Scheme: "https" } finalUri)
                            throw new IOException("未获得有效的构建包地址");
                        return await ApiHttp.GetAsync(finalUri, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
                    }
                    await System.Windows.Application.Current.Dispatcher.InvokeAsync(() =>
                        DownloadCenter.Shared.DownloadAsync(dest, Request)).Task.Unwrap().ConfigureAwait(false);
                }
            }
            catch { }
        }

        private async Task<string?> ResolveTokenAsync(bool forceRefreshGh)
        {
            string? pat = LoadEncryptedPat();
            if (!string.IsNullOrEmpty(pat))
            {
                AuthSourceLabel = "使用自定义只读 PAT（DPAPI 加密）";
                return pat;
            }

            if (!forceRefreshGh && !string.IsNullOrEmpty(_cachedGhToken) &&
                (DateTimeOffset.UtcNow - _cachedGhTokenAt) < TimeSpan.FromMinutes(10))
            {
                AuthSourceLabel = "复用本机 gh CLI 登录态";
                return _cachedGhToken;
            }

            string? ghToken = await TryReadGhCliTokenAsync().ConfigureAwait(false);
            if (!string.IsNullOrEmpty(ghToken))
            {
                _cachedGhToken = ghToken;
                _cachedGhTokenAt = DateTimeOffset.UtcNow;
                AuthSourceLabel = "复用本机 gh CLI 登录态";
                return ghToken;
            }

            AuthSourceLabel = "未检测到登录态";
            return null;
        }

        private static async Task<string?> TryReadGhCliTokenAsync()
        {
            try
            {
                var psi = new ProcessStartInfo("gh", "auth token")
                {
                    UseShellExecute = false,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    CreateNoWindow = true
                };
                using var proc = Process.Start(psi);
                if (proc == null) return null;
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(4));
                string output = await proc.StandardOutput.ReadToEndAsync(cts.Token).ConfigureAwait(false);
                await proc.WaitForExitAsync(cts.Token).ConfigureAwait(false);
                if (proc.ExitCode != 0) return null;
                string trimmed = output.Trim();
                return string.IsNullOrEmpty(trimmed) ? null : trimmed;
            }
            catch
            {
                return null;
            }
        }

        private static (int Done, int Total, string? ActiveStep) SummarizeSteps(List<GhJob> jobs, string runStatus)
        {
            int done = 0;
            int total = 0;
            string? active = null;
            foreach (var job in jobs)
            {
                if (job.Steps != null && job.Steps.Count > 0)
                {
                    foreach (var step in job.Steps)
                    {
                        total++;
                        if (string.Equals(step.Status, "completed", StringComparison.OrdinalIgnoreCase)) done++;
                        else if (string.Equals(step.Status, "in_progress", StringComparison.OrdinalIgnoreCase) && active == null) active = step.Name;
                    }
                }
                else
                {
                    total++;
                    if (string.Equals(job.Status, "completed", StringComparison.OrdinalIgnoreCase)) done++;
                    else if (active == null) active = job.Name;
                }
            }
            if (total == 0 && string.Equals(runStatus, "completed", StringComparison.OrdinalIgnoreCase))
                return (1, 1, null);
            return (done, total, active);
        }

        private static string? FindFirstFailedStep(List<GhJob> jobs)
        {
            foreach (var job in jobs)
            {
                if (string.Equals(job.Conclusion, "failure", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(job.Conclusion, "cancelled", StringComparison.OrdinalIgnoreCase) ||
                    string.Equals(job.Conclusion, "timed_out", StringComparison.OrdinalIgnoreCase))
                {
                    var bad = job.Steps?.FirstOrDefault(s =>
                        string.Equals(s.Conclusion, "failure", StringComparison.OrdinalIgnoreCase) ||
                        string.Equals(s.Conclusion, "timed_out", StringComparison.OrdinalIgnoreCase));
                    return bad?.Name ?? job.Name;
                }
            }
            return null;
        }

        private static string ShortenWorkflowName(string name)
        {
            string lower = (name ?? "").ToLowerInvariant();
            if (lower.Contains("macos") || lower.Contains("arm64")) return "macOS";
            if (lower.Contains("windows") || lower.Contains("win")) return "Win";
            if (lower.Contains("linux")) return "Linux";
            if (lower.Contains("release")) return "Release";
            if (lower.Contains("test")) return "Test";
            return (name ?? "CI").Length > 12 ? name![..12] : (name ?? "CI");
        }

        private static bool IsValidOwnerRepo(string text)
        {
            string[] parts = text.Split('/');
            if (parts.Length != 2) return false;
            return parts.All(p => p.Length > 0 && p.All(c => char.IsLetterOrDigit(c) || c == '.' || c == '_' || c == '-'));
        }

        private static string GetPatFilePath()
        {
            string appData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            return Path.Combine(appData, "LingYu", "github_ci_pat.dat");
        }

        private static string? LoadEncryptedPat()
        {
            try
            {
                string path = GetPatFilePath();
                if (!File.Exists(path)) return null;
                byte[] enc = File.ReadAllBytes(path);
                byte[] plain = ProtectedData.Unprotect(enc, null, DataProtectionScope.CurrentUser);
                string s = Encoding.UTF8.GetString(plain).Trim();
                return string.IsNullOrEmpty(s) ? null : s;
            }
            catch
            {
                return null;
            }
        }

        private sealed class GhRunsResponse
        {
            [JsonPropertyName("workflow_runs")]
            public List<GhWorkflowRun>? WorkflowRuns { get; set; }
        }

        private sealed class GhWorkflowRun
        {
            public long Id { get; set; }
            public string Name { get; set; } = "";
            [JsonPropertyName("head_sha")]
            public string HeadSha { get; set; } = "";
            public string Status { get; set; } = "";
            public string? Conclusion { get; set; }
            [JsonPropertyName("html_url")]
            public string? HtmlUrl { get; set; }

            public bool IsInFlight =>
                string.Equals(Status, "queued", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(Status, "in_progress", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(Status, "waiting", StringComparison.OrdinalIgnoreCase) ||
                string.Equals(Status, "requested", StringComparison.OrdinalIgnoreCase);
        }

        private sealed class GhJobsResponse
        {
            public List<GhJob>? Jobs { get; set; }
        }

        private sealed class GhJob
        {
            public long Id { get; set; }
            public string Name { get; set; } = "";
            public string Status { get; set; } = "";
            public string? Conclusion { get; set; }
            [JsonPropertyName("html_url")]
            public string? HtmlUrl { get; set; }
            public List<GhStep>? Steps { get; set; }
        }

        private sealed class GhStep
        {
            public string Name { get; set; } = "";
            public string Status { get; set; } = "";
            public string? Conclusion { get; set; }
        }

        private sealed class GhArtifactsResponse
        {
            public List<GhArtifact>? Artifacts { get; set; }
        }

        private sealed class GhArtifact
        {
            public long Id { get; set; }
            public string? Name { get; set; }
            public bool Expired { get; set; }
            [JsonPropertyName("archive_download_url")]
            public string? ArchiveDownloadUrl { get; set; }
        }
    }
}
