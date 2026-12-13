using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Media;

namespace BoringNotchWin.Services
{
    public enum MediaDeckSubMode
    {
        Controls = 0,
        AiQuota = 1
    }

    public sealed record AiQuotaProviderMeta(
        string ProviderId,
        string DisplayName,
        string CategoryLabel,
        bool RequiresApiKey,
        bool SupportsRegion,
        bool IsBalanceBased,
        double DefaultBudgetReference,
        string BrandColorHex,
        string SetupHint);

    public sealed class AiQuotaProviderConfig
    {
        public string ProviderId { get; set; } = "";
        public bool Enabled { get; set; }
        public string Region { get; set; } = "cn";
        public double BudgetReference { get; set; } = 100.0;
    }

    public sealed class AiQuotaWindowInfo
    {
        public string Label { get; set; } = "";
        public double RemainingPercent { get; set; }
        public double? ResetEpoch { get; set; }
        public string? ResetText { get; set; }

        public double UsedPercent => Math.Clamp(100.0 - RemainingPercent, 0, 100);

        public string FormatResetCountdown()
        {
            if (!string.IsNullOrWhiteSpace(ResetText)) return ResetText!;
            if (!ResetEpoch.HasValue || ResetEpoch.Value <= 0) return "";
            double delta = ResetEpoch.Value - DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            if (delta <= 30) return "即将恢复";
            int totalMins = (int)Math.Ceiling(delta / 60.0);
            if (totalMins < 60) return $"{totalMins}m 后恢复";
            int hours = totalMins / 60;
            int mins = totalMins % 60;
            if (hours < 48) return mins > 0 ? $"{hours}h {mins}m" : $"{hours}h";
            int days = hours / 24;
            int remH = hours % 24;
            return remH > 0 ? $"{days}天{remH}h" : $"{days}天";
        }
    }

    public sealed class AiQuotaSnapshotItem
    {
        public string ProviderId { get; set; } = "";
        public bool Available { get; set; }
        public bool IsBalanceBased { get; set; }
        public AiQuotaWindowInfo? Primary { get; set; }
        public AiQuotaWindowInfo? Secondary { get; set; }
        public double? BalanceAmount { get; set; }
        public string? BalanceCurrency { get; set; }
        public double? BalanceTotalReference { get; set; }
        public string? PlanLabel { get; set; }
        public string? StatusMessage { get; set; }
        public double UpdatedEpoch { get; set; }

        public double PrimaryRemainingPercent => Primary?.RemainingPercent ?? 0;

        public double LowestRemainingPercent
        {
            get
            {
                double p = Primary?.RemainingPercent ?? 100;
                double s = Secondary?.RemainingPercent ?? 100;
                return Math.Min(p, s);
            }
        }

        public string FormatCenterText(bool showRemaining)
        {
            if (!Available) return "—";
            if (IsBalanceBased && BalanceAmount.HasValue)
            {
                double bal = BalanceAmount.Value;
                string sym = string.Equals(BalanceCurrency, "USD", StringComparison.OrdinalIgnoreCase) ? "$" : "¥";
                if (bal >= 100) return $"{sym}{Math.Round(bal):0}";
                return $"{sym}{bal:0.0}";
            }
            double val = showRemaining ? PrimaryRemainingPercent : (100.0 - PrimaryRemainingPercent);
            return $"{Math.Round(val):0}%";
        }
    }

    public sealed class AiLowQuotaAlert
    {
        public string ProviderId { get; set; } = "";
        public string ProviderName { get; set; } = "";
        public int RemainingPercent { get; set; }
        public string ResetHint { get; set; } = "";
    }

    internal sealed class AiQuotaCacheDto
    {
        public List<AiQuotaSnapshotItem>? Results { get; set; }
        public double FetchedEpoch { get; set; }
    }

    public sealed class AiQuotaService : IDisposable
    {
        // IMPORTANT: ALL static readonly fields MUST be declared BEFORE `Shared`!
        private static readonly JsonSerializerOptions JsonOpts = new() { WriteIndented = true };
        private static readonly object StateLock = new();
        private static readonly string ConfigPath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_config.json");
        private static readonly string CachePath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_cache.json");
        private static readonly string SecretsPath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_keys.dpapi.json");

        private static readonly HttpClient Http = new()
        {
            Timeout = TimeSpan.FromSeconds(10)
        };

        private static readonly HttpClient LocalInsecureHttp = new(new HttpClientHandler
        {
            ServerCertificateCustomValidationCallback = (_, _, _, _) => true
        })
        {
            Timeout = TimeSpan.FromSeconds(4)
        };

        public static readonly AiQuotaProviderMeta[] ProviderCatalog =
        {
            new("claude", "Claude", "本机自动探测", false, false, false, 100, "#FFF97316", "无需配置 · 自动读取 %USERPROFILE%\\.claude\\.credentials.json"),
            new("codex", "Codex", "本机自动探测", false, false, false, 100, "#FF38BDF8", "无需配置 · 自动读取 %USERPROFILE%\\.codex\\auth.json"),
            new("antigravity", "Antigravity", "本机自动探测", false, false, false, 100, "#FFA855F7", "无需配置 · 自动探测本机运行中的 Antigravity 服务"),
            new("gemini", "Gemini CLI", "本机自动探测", false, false, false, 100, "#FF3B82F6", "无需配置 · 自动读取 %USERPROFILE%\\.gemini\\oauth_creds.json"),
            new("deepseek", "DeepSeek", "国内主流模型", true, false, true, 100, "#FF4D6BFE", "填写 DeepSeek API Key，查询官方余额并按参考预算显示电量环"),
            new("glm", "智谱 GLM", "国内主流模型", true, true, false, 100, "#FF2563EB", "填写智谱 Coding Plan / Z.ai API Key，查询 5 小时与工具额度"),
            new("kimi", "Kimi", "国内主流模型", true, true, true, 100, "#FF06B6D4", "填写 Moonshot (Kimi) API Key，支持国内 .cn / 国际 .ai 节点"),
            new("openrouter", "OpenRouter", "聚合网关", true, false, true, 20, "#FFD946EF", "填写 OpenRouter Management Key 或普通 Key，查询剩余美元额度")
        };

        private static readonly Dictionary<string, AiQuotaProviderMeta> CatalogById =
            ProviderCatalog.ToDictionary(p => p.ProviderId, StringComparer.OrdinalIgnoreCase);

        public static AiQuotaService Shared { get; } = new AiQuotaService();

        public event Action? StateChanged;
        public event Action<AiLowQuotaAlert>? LowQuotaAlertTriggered;

        private readonly List<AiQuotaProviderConfig> _configs = new();
        private readonly List<AiQuotaSnapshotItem> _snapshots = new();
        private readonly Dictionary<string, string> _encryptedKeys = new(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, DateTimeOffset> _lastAlertUtc = new(StringComparer.OrdinalIgnoreCase);

        private MediaDeckSubMode _activeDeckSubMode = MediaDeckSubMode.Controls;
        private Timer? _pollTimer;
        private DateTimeOffset? _lastUpdatedUtc;
        private int _isRefreshingFlag;
        private bool _disposed;

        private AiQuotaService()
        {
            LoadConfigsFromDisk();
            LoadSecretsFromDisk();
            LoadCacheFromDisk();

            SettingsService.Shared.SettingsChanged += OnSettingsChanged;

            // Zero overhead on startup if disabled (Windows default = OFF!)
            if (IsEnabled)
            {
                SchedulePolling();
                _ = Task.Run(async () =>
                {
                    await Task.Delay(2500);
                    await RefreshNowAsync(force: false);
                });
            }
        }

        public bool IsEnabled => SettingsService.Shared.Current.AiQuotaEnabled;
        public bool IsRefreshing => Volatile.Read(ref _isRefreshingFlag) == 1;
        public DateTimeOffset? LastUpdatedUtc { get { lock (StateLock) return _lastUpdatedUtc; } }

        public MediaDeckSubMode ActiveDeckSubMode
        {
            get { lock (StateLock) return IsEnabled ? _activeDeckSubMode : MediaDeckSubMode.Controls; }
            set
            {
                bool changed = false;
                lock (StateLock)
                {
                    var effective = IsEnabled ? value : MediaDeckSubMode.Controls;
                    if (_activeDeckSubMode != effective)
                    {
                        _activeDeckSubMode = effective;
                        changed = true;
                    }
                }
                if (changed) RaiseStateChanged();
            }
        }

        public static AiQuotaProviderMeta? GetMeta(string providerId) =>
            CatalogById.TryGetValue(providerId, out var meta) ? meta : null;

        public static Color GetBrandColor(string providerId)
        {
            try
            {
                if (GetMeta(providerId) is { } meta && ColorConverter.ConvertFromString(meta.BrandColorHex) is Color c)
                    return c;
            }
            catch { }
            return Color.FromRgb(56, 189, 248);
        }

        public List<AiQuotaProviderConfig> GetConfigsSnapshot()
        {
            lock (StateLock)
            {
                return _configs.Select(c => new AiQuotaProviderConfig
                {
                    ProviderId = c.ProviderId,
                    Enabled = c.Enabled,
                    Region = c.Region,
                    BudgetReference = c.BudgetReference
                }).ToList();
            }
        }

        public List<AiQuotaSnapshotItem> GetVisibleSnapshots()
        {
            if (!IsEnabled) return new List<AiQuotaSnapshotItem>();
            lock (StateLock)
            {
                var list = new List<AiQuotaSnapshotItem>();
                foreach (var cfg in _configs)
                {
                    if (!cfg.Enabled) continue;
                    var snap = _snapshots.FirstOrDefault(s => string.Equals(s.ProviderId, cfg.ProviderId, StringComparison.OrdinalIgnoreCase));
                    if (snap == null) continue;
                    if (snap.Available)
                    {
                        list.Add(snap);
                    }
                    else if (GetMeta(cfg.ProviderId)?.RequiresApiKey == true && !string.IsNullOrWhiteSpace(GetApiKeyLocked(cfg.ProviderId)))
                    {
                        list.Add(snap);
                    }
                }
                return list;
            }
        }

        public List<AiQuotaSnapshotItem> GetIdleMiniRingSnapshots()
        {
            var s = SettingsService.Shared.Current;
            if (!s.AiQuotaEnabled || !s.AiQuotaShowIdleMiniRings) return new List<AiQuotaSnapshotItem>();
            return GetVisibleSnapshots().Where(x => x.Available).Take(4).ToList();
        }

        public bool HasAnyLowQuotaWarning()
        {
            if (!IsEnabled) return false;
            double threshold = Math.Clamp(SettingsService.Shared.Current.AiQuotaAlertThreshold, 5, 50);
            return GetVisibleSnapshots().Any(x => x.Available && x.LowestRemainingPercent <= threshold);
        }

        private void OnSettingsChanged()
        {
            if (_disposed) return;
            if (IsEnabled)
            {
                SchedulePolling();
                if (LastUpdatedUtc == null)
                {
                    _ = Task.Run(() => RefreshNowAsync(force: true));
                }
            }
            else
            {
                StopPolling();
                lock (StateLock)
                {
                    _activeDeckSubMode = MediaDeckSubMode.Controls;
                }
            }
            RaiseStateChanged();
        }

        private void StopPolling()
        {
            lock (StateLock)
            {
                try { _pollTimer?.Dispose(); } catch { }
                _pollTimer = null;
            }
        }

        private void SchedulePolling()
        {
            StopPolling();
            if (!IsEnabled || _disposed) return;
            int mins = SettingsService.Shared.Current.AiQuotaRefreshIntervalMinutes;
            if (mins <= 0) return;
            int ms = Math.Max(2, mins) * 60 * 1000;
            lock (StateLock)
            {
                _pollTimer = new Timer(_ => _ = RefreshNowAsync(force: false), null, ms, ms);
            }
        }

        public async Task RefreshNowAsync(bool force = true)
        {
            if (!IsEnabled || _disposed) return;
            if (!force && LastUpdatedUtc.HasValue && (DateTimeOffset.UtcNow - LastUpdatedUtc.Value).TotalSeconds < 60)
                return;
            if (Interlocked.CompareExchange(ref _isRefreshingFlag, 1, 0) != 0)
                return;

            RaiseStateChanged();
            try
            {
                List<AiQuotaProviderConfig> enabled;
                lock (StateLock)
                {
                    enabled = _configs.Where(c => c.Enabled).ToList();
                }

                if (enabled.Count == 0)
                {
                    lock (StateLock) { _snapshots.Clear(); }
                    return;
                }

                var tasks = enabled.Select(cfg => FetchSingleSafeAsync(cfg)).ToArray();
                var results = await Task.WhenAll(tasks).ConfigureAwait(false);

                List<AiQuotaSnapshotItem> merged = new();
                lock (StateLock)
                {
                    double nowEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                    foreach (var fresh in results)
                    {
                        if (fresh.Available)
                        {
                            merged.Add(fresh);
                        }
                        else
                        {
                            var prev = _snapshots.FirstOrDefault(x =>
                                string.Equals(x.ProviderId, fresh.ProviderId, StringComparison.OrdinalIgnoreCase) && x.Available);
                            if (prev != null && nowEpoch - prev.UpdatedEpoch < 3600 && fresh.StatusMessage == "网络不可达")
                                merged.Add(prev);
                            else
                                merged.Add(fresh);
                        }
                    }
                    _snapshots.Clear();
                    _snapshots.AddRange(merged);
                    _lastUpdatedUtc = DateTimeOffset.UtcNow;
                    SaveCacheToDiskLocked();
                }

                EvaluateLowQuotaAlerts(merged);
            }
            catch { }
            finally
            {
                Interlocked.Exchange(ref _isRefreshingFlag, 0);
                RaiseStateChanged();
            }
        }

        public async Task<(bool Ok, string Message)> TestSingleProviderAsync(string providerId)
        {
            AiQuotaProviderConfig? cfg;
            lock (StateLock)
            {
                cfg = _configs.FirstOrDefault(c => string.Equals(c.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
            }
            if (cfg == null) return (false, "未找到该提供商");

            var item = await FetchSingleSafeAsync(cfg).ConfigureAwait(false);
            lock (StateLock)
            {
                int idx = _snapshots.FindIndex(x => string.Equals(x.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
                if (idx >= 0) _snapshots[idx] = item;
                else _snapshots.Add(item);
                SaveCacheToDiskLocked();
            }
            RaiseStateChanged();

            if (item.Available)
            {
                return (true, $"连接成功 · 剩余 {item.FormatCenterText(showRemaining: true)}");
            }
            return (false, item.StatusMessage ?? "暂无数据");
        }

        private void EvaluateLowQuotaAlerts(List<AiQuotaSnapshotItem> items)
        {
            var s = SettingsService.Shared.Current;
            if (!s.AiQuotaEnabled || !s.AiQuotaAlertEnabled) return;
            double threshold = Math.Clamp(s.AiQuotaAlertThreshold, 5, 50);
            var now = DateTimeOffset.UtcNow;

            foreach (var item in items)
            {
                if (!item.Available) continue;
                double rem = item.LowestRemainingPercent;
                if (rem <= threshold)
                {
                    lock (StateLock)
                    {
                        if (_lastAlertUtc.TryGetValue(item.ProviderId, out var prev) && (now - prev).TotalMinutes < 30)
                            continue;
                        _lastAlertUtc[item.ProviderId] = now;
                    }
                    var alert = new AiLowQuotaAlert
                    {
                        ProviderId = item.ProviderId,
                        ProviderName = GetMeta(item.ProviderId)?.DisplayName ?? item.ProviderId,
                        RemainingPercent = (int)Math.Round(rem),
                        ResetHint = item.Primary?.FormatResetCountdown() ?? ""
                    };
                    try { LowQuotaAlertTriggered?.Invoke(alert); } catch { }
                    break;
                }
                else if (rem > threshold + 10)
                {
                    lock (StateLock) { _lastAlertUtc.Remove(item.ProviderId); }
                }
            }
        }

        // MARK: - Config & DPAPI Key Management

        public void SetProviderEnabled(string providerId, bool enabled)
        {
            lock (StateLock)
            {
                var c = _configs.FirstOrDefault(x => string.Equals(x.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
                if (c == null) return;
                c.Enabled = enabled;
                SaveConfigsToDiskLocked();
            }
            RaiseStateChanged();
        }

        public void SetProviderRegion(string providerId, string region)
        {
            lock (StateLock)
            {
                var c = _configs.FirstOrDefault(x => string.Equals(x.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
                if (c == null) return;
                c.Region = string.Equals(region, "global", StringComparison.OrdinalIgnoreCase) ? "global" : "cn";
                SaveConfigsToDiskLocked();
            }
            RaiseStateChanged();
        }

        public void SetProviderBudget(string providerId, double budget)
        {
            lock (StateLock)
            {
                var c = _configs.FirstOrDefault(x => string.Equals(x.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
                if (c == null) return;
                c.BudgetReference = Math.Clamp(budget, 1, 100000);
                SaveConfigsToDiskLocked();
            }
            RaiseStateChanged();
        }

        public void MoveProvider(string providerId, int delta)
        {
            lock (StateLock)
            {
                int idx = _configs.FindIndex(x => string.Equals(x.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
                int target = idx + delta;
                if (idx < 0 || target < 0 || target >= _configs.Count) return;
                var item = _configs[idx];
                _configs.RemoveAt(idx);
                _configs.Insert(target, item);
                SaveConfigsToDiskLocked();
            }
            RaiseStateChanged();
        }

        public string GetApiKey(string providerId)
        {
            lock (StateLock) return GetApiKeyLocked(providerId);
        }

        public void SetApiKey(string providerId, string rawKey)
        {
            string trimmed = (rawKey ?? "").Trim();
            lock (StateLock)
            {
                if (string.IsNullOrEmpty(trimmed))
                {
                    _encryptedKeys.Remove(providerId);
                }
                else
                {
                    _encryptedKeys[providerId] = ProtectDpapi(trimmed);
                    var cfg = _configs.FirstOrDefault(x => string.Equals(x.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
                    if (cfg != null && !cfg.Enabled)
                    {
                        cfg.Enabled = true;
                        SaveConfigsToDiskLocked();
                    }
                }
                SaveSecretsToDiskLocked();
            }
            RaiseStateChanged();
        }

        private string GetApiKeyLocked(string providerId)
        {
            if (!_encryptedKeys.TryGetValue(providerId, out var blob) || string.IsNullOrWhiteSpace(blob))
                return "";
            return UnprotectDpapi(blob);
        }

        // MARK: - Provider Fetchers (8 Native Providers)

        private async Task<AiQuotaSnapshotItem> FetchSingleSafeAsync(AiQuotaProviderConfig cfg)
        {
            string key = GetApiKey(cfg.ProviderId);
            try
            {
                return cfg.ProviderId.ToLowerInvariant() switch
                {
                    "claude" => await FetchClaudeAsync().ConfigureAwait(false),
                    "codex" => await FetchCodexAsync().ConfigureAwait(false),
                    "antigravity" => await FetchAntigravityAsync().ConfigureAwait(false),
                    "gemini" => await FetchGeminiCliAsync().ConfigureAwait(false),
                    "deepseek" => await FetchDeepSeekAsync(key, cfg.BudgetReference).ConfigureAwait(false),
                    "glm" => await FetchGlmAsync(key, cfg.Region).ConfigureAwait(false),
                    "kimi" => await FetchKimiAsync(key, cfg.Region, cfg.BudgetReference).ConfigureAwait(false),
                    "openrouter" => await FetchOpenRouterAsync(key, cfg.BudgetReference).ConfigureAwait(false),
                    _ => Unavailable(cfg.ProviderId, false, "暂不支持")
                };
            }
            catch
            {
                return Unavailable(cfg.ProviderId, GetMeta(cfg.ProviderId)?.IsBalanceBased ?? false, "网络不可达");
            }
        }

        private static AiQuotaSnapshotItem Unavailable(string id, bool isBalance, string message) => new()
        {
            ProviderId = id,
            Available = false,
            IsBalanceBased = isBalance,
            StatusMessage = message,
            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
        };

        private async Task<AiQuotaSnapshotItem> FetchClaudeAsync()
        {
            string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", ".credentials.json");
            if (!File.Exists(path)) return Unavailable("claude", false, "未检测到 Claude Code 登录");

            string? token = null;
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(path));
                if (doc.RootElement.TryGetProperty("claudeAiOauth", out var oauth) &&
                    oauth.TryGetProperty("accessToken", out var tokEl))
                    token = tokEl.GetString();
                else if (doc.RootElement.TryGetProperty("accessToken", out var tokEl2))
                    token = tokEl2.GetString();
            }
            catch { }

            if (string.IsNullOrWhiteSpace(token)) return Unavailable("claude", false, "未检测到 Claude 凭据");

            using var req = new HttpRequestMessage(HttpMethod.Get, "https://api.anthropic.com/api/oauth/usage");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            req.Headers.TryAddWithoutValidation("anthropic-beta", "oauth-2025-04-20");
            req.Headers.TryAddWithoutValidation("User-Agent", "LingYu-Quota/1.0");
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("claude", false, "令牌已过期，打开 claude 续期");
            if (!resp.IsSuccessStatusCode) return Unavailable("claude", false, $"HTTP {(int)resp.StatusCode}");

            using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            static AiQuotaWindowInfo? ParseWin(JsonElement root, string prop, string label)
            {
                if (!root.TryGetProperty(prop, out var w) || w.ValueKind != JsonValueKind.Object) return null;
                if (!TryReadDouble(w, "utilization", out double util)) return null;
                double? reset = w.TryGetProperty("resets_at", out var rEl) ? ParseIsoEpoch(rEl.GetString()) : null;
                return new AiQuotaWindowInfo { Label = label, RemainingPercent = Math.Clamp(100.0 - util, 0, 100), ResetEpoch = reset };
            }

            var five = ParseWin(body.RootElement, "five_hour", "5小时");
            var seven = ParseWin(body.RootElement, "seven_day", "7天");
            if (five == null && seven == null) return Unavailable("claude", false, "暂无窗口数据");
            return new AiQuotaSnapshotItem
            {
                ProviderId = "claude",
                Available = true,
                Primary = five ?? seven,
                Secondary = five != null ? seven : null,
                PlanLabel = "Pro / Max",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchCodexAsync()
        {
            string codexHome = Environment.GetEnvironmentVariable("CODEX_HOME")
                ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex");
            string path = Path.Combine(codexHome, "auth.json");
            if (!File.Exists(path)) return Unavailable("codex", false, "未检测到 Codex 登录");

            string? token = null;
            string? accountId = null;
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(path));
                if (doc.RootElement.TryGetProperty("tokens", out var tokens) && tokens.ValueKind == JsonValueKind.Object)
                {
                    if (tokens.TryGetProperty("access_token", out var t1)) token = t1.GetString();
                    else if (tokens.TryGetProperty("accessToken", out var t2)) token = t2.GetString();
                    if (tokens.TryGetProperty("account_id", out var a1)) accountId = a1.GetString();
                    else if (tokens.TryGetProperty("accountId", out var a2)) accountId = a2.GetString();
                }
            }
            catch { }

            if (string.IsNullOrWhiteSpace(token)) return Unavailable("codex", false, "未检测到 Codex 令牌");

            using var req = new HttpRequestMessage(HttpMethod.Get, "https://chatgpt.com/backend-api/wham/usage");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            req.Headers.TryAddWithoutValidation("User-Agent", "codex-cli");
            if (!string.IsNullOrWhiteSpace(accountId)) req.Headers.TryAddWithoutValidation("ChatGPT-Account-Id", accountId);

            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("codex", false, "登录已过期，打开 Codex 续期");
            if (!resp.IsSuccessStatusCode) return Unavailable("codex", false, $"HTTP {(int)resp.StatusCode}");

            using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!body.RootElement.TryGetProperty("rate_limit", out var rl) || rl.ValueKind != JsonValueKind.Object)
                return Unavailable("codex", false, "暂无窗口数据");

            double now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            AiQuotaWindowInfo? five = null;
            AiQuotaWindowInfo? weekly = null;

            foreach (string key in new[] { "primary_window", "secondary_window" })
            {
                if (!rl.TryGetProperty(key, out var w) || w.ValueKind != JsonValueKind.Object) continue;
                if (!TryReadDouble(w, "used_percent", out double used)) continue;
                TryReadDouble(w, "limit_window_seconds", out double winSecs);
                double? reset = null;
                if (TryReadDouble(w, "reset_at", out double rAt)) reset = rAt > 1e12 ? rAt / 1000.0 : rAt;
                else if (TryReadDouble(w, "reset_after_seconds", out double after)) reset = now + after;

                var info = new AiQuotaWindowInfo
                {
                    Label = (winSecs > 0 && winSecs <= 86400) ? "5小时" : "7天",
                    RemainingPercent = Math.Clamp(100.0 - used, 0, 100),
                    ResetEpoch = reset
                };
                if (winSecs > 0 && winSecs <= 86400) five = info; else weekly = info;
            }

            if (five == null && weekly == null) return Unavailable("codex", false, "暂无窗口数据");
            return new AiQuotaSnapshotItem
            {
                ProviderId = "codex",
                Available = true,
                Primary = five ?? weekly,
                Secondary = five != null ? weekly : null,
                PlanLabel = body.RootElement.TryGetProperty("plan_type", out var pt) ? pt.GetString() : "Codex",
                UpdatedEpoch = now
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchAntigravityAsync()
        {
            string daemonDir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".gemini", "antigravity", "daemon");
            if (!Directory.Exists(daemonDir)) return Unavailable("antigravity", false, "需打开 Antigravity 应用");

            var hubFiles = Directory.GetFiles(daemonDir, "hub_*.json")
                .OrderByDescending(File.GetLastWriteTimeUtc)
                .Take(4)
                .ToArray();
            if (hubFiles.Length == 0) return Unavailable("antigravity", false, "需打开 Antigravity 应用");

            const string payload = "{\"metadata\":{\"ideName\":\"antigravity\",\"extensionName\":\"antigravity\",\"locale\":\"en\",\"ideVersion\":\"unknown\"}}";
            foreach (string file in hubFiles)
            {
                var m = Regex.Match(Path.GetFileName(file), @"hub_(\d+)\.json$");
                if (!m.Success || !int.TryParse(m.Groups[1].Value, out int port)) continue;
                string? csrf = null;
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(file));
                    if (doc.RootElement.TryGetProperty("csrfToken", out var t)) csrf = t.GetString();
                }
                catch { continue; }
                if (string.IsNullOrWhiteSpace(csrf)) continue;

                foreach (bool tls in new[] { false, true })
                {
                    try
                    {
                        string url = $"{(tls ? "https" : "http")}://127.0.0.1:{port}/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary";
                        using var req = new HttpRequestMessage(HttpMethod.Post, url)
                        {
                            Version = new Version(2, 0),
                            VersionPolicy = HttpVersionPolicy.RequestVersionOrLower,
                            Content = new StringContent(payload, Encoding.UTF8, "application/json")
                        };
                        req.Headers.TryAddWithoutValidation("Connect-Protocol-Version", "1");
                        req.Headers.TryAddWithoutValidation("X-Codeium-Csrf-Token", csrf);
                        using var resp = await LocalInsecureHttp.SendAsync(req).ConfigureAwait(false);
                        if (!resp.IsSuccessStatusCode) continue;

                        using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                        var buckets = new List<(double Pct, double? Reset)>();
                        if (body.RootElement.TryGetProperty("response", out var rEl) &&
                            rEl.TryGetProperty("groups", out var groups) && groups.ValueKind == JsonValueKind.Array)
                        {
                            foreach (var g in groups.EnumerateArray())
                            {
                                if (!g.TryGetProperty("buckets", out var bs) || bs.ValueKind != JsonValueKind.Array) continue;
                                foreach (var b in bs.EnumerateArray())
                                {
                                    string? resetStr = b.TryGetProperty("resetTime", out var rt1) ? rt1.GetString()
                                        : (b.TryGetProperty("reset_time", out var rt2) ? rt2.GetString() : null);
                                    double? resetEpoch = ParseIsoEpoch(resetStr);
                                    double frac;
                                    if (TryReadDouble(b, "remainingFraction", out double f1)) frac = f1;
                                    else if (TryReadDouble(b, "remaining_fraction", out double f2)) frac = f2;
                                    else frac = (resetEpoch.HasValue && resetEpoch.Value > 0) ? 0.0 : 1.0;
                                    buckets.Add((Math.Clamp(frac * 100.0, 0, 100), resetEpoch));
                                }
                            }
                        }

                        if (buckets.Count == 0) continue;
                        buckets.Sort((a, b) => a.Pct.CompareTo(b.Pct));
                        var primary = new AiQuotaWindowInfo { Label = "当前池", RemainingPercent = buckets[0].Pct, ResetEpoch = buckets[0].Reset };
                        var secondary = buckets.Count > 1
                            ? new AiQuotaWindowInfo { Label = "备用池", RemainingPercent = buckets[^1].Pct, ResetEpoch = buckets[^1].Reset }
                            : null;
                        return new AiQuotaSnapshotItem
                        {
                            ProviderId = "antigravity",
                            Available = true,
                            Primary = primary,
                            Secondary = secondary,
                            PlanLabel = "本地服务",
                            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        };
                    }
                    catch { }
                }
            }

            return Unavailable("antigravity", false, "本地服务未响应");
        }

        private async Task<AiQuotaSnapshotItem> FetchGeminiCliAsync()
        {
            string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".gemini", "oauth_creds.json");
            if (!File.Exists(path)) return Unavailable("gemini", false, "未检测到 Gemini CLI 登录");

            string? token = null;
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(path));
                if (doc.RootElement.TryGetProperty("access_token", out var t)) token = t.GetString();
            }
            catch { }
            if (string.IsNullOrWhiteSpace(token)) return Unavailable("gemini", false, "未检测到 Gemini 凭据");

            using var req = new HttpRequestMessage(HttpMethod.Post, "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")
            {
                Content = new StringContent("{}", Encoding.UTF8, "application/json")
            };
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("gemini", false, "令牌已过期，运行 gemini 续期");
            if (!resp.IsSuccessStatusCode) return Unavailable("gemini", false, $"HTTP {(int)resp.StatusCode}");

            using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!body.RootElement.TryGetProperty("buckets", out var bs) || bs.ValueKind != JsonValueKind.Array)
                return Unavailable("gemini", false, "暂无配额数据");

            double minPct = 100, maxPct = 0;
            double? minReset = null, maxReset = null;
            int count = 0;
            foreach (var b in bs.EnumerateArray())
            {
                double frac = TryReadDouble(b, "remainingFraction", out double f) ? f : 1.0;
                double pct = Math.Clamp(frac * 100.0, 0, 100);
                double? reset = b.TryGetProperty("resetTime", out var rt) ? ParseIsoEpoch(rt.GetString()) : null;
                if (pct <= minPct) { minPct = pct; minReset = reset; }
                if (pct >= maxPct) { maxPct = pct; maxReset = reset; }
                count++;
            }
            if (count == 0) return Unavailable("gemini", false, "暂无配额数据");

            return new AiQuotaSnapshotItem
            {
                ProviderId = "gemini",
                Available = true,
                Primary = new AiQuotaWindowInfo { Label = "主力模型", RemainingPercent = minPct, ResetEpoch = minReset },
                Secondary = count > 1 ? new AiQuotaWindowInfo { Label = "轻量模型", RemainingPercent = maxPct, ResetEpoch = maxReset } : null,
                PlanLabel = "Gemini CLI",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchDeepSeekAsync(string apiKey, double budgetRef)
        {
            string token = !string.IsNullOrWhiteSpace(apiKey) ? apiKey : (Environment.GetEnvironmentVariable("DEEPSEEK_API_KEY") ?? "");
            if (string.IsNullOrWhiteSpace(token)) return Unavailable("deepseek", true, "请在设置填写 API Key");

            using var req = new HttpRequestMessage(HttpMethod.Get, "https://api.deepseek.com/user/balance");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("deepseek", true, "API Key 无效");
            if (!resp.IsSuccessStatusCode) return Unavailable("deepseek", true, $"HTTP {(int)resp.StatusCode}");

            using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!body.RootElement.TryGetProperty("balance_infos", out var infos) || infos.ValueKind != JsonValueKind.Array)
                return Unavailable("deepseek", true, "暂无余额数据");

            JsonElement? chosen = null;
            foreach (var info in infos.EnumerateArray())
            {
                chosen ??= info;
                if (info.TryGetProperty("currency", out var cur) && string.Equals(cur.GetString(), "CNY", StringComparison.OrdinalIgnoreCase))
                {
                    chosen = info;
                    break;
                }
            }
            if (chosen == null) return Unavailable("deepseek", true, "暂无余额数据");

            string currency = chosen.Value.TryGetProperty("currency", out var cEl) ? (cEl.GetString() ?? "CNY") : "CNY";
            TryReadDouble(chosen.Value, "total_balance", out double bal);
            double refVal = Math.Max(1.0, budgetRef);
            double pct = Math.Clamp(bal / refVal * 100.0, 0, 100);
            bool avail = !body.RootElement.TryGetProperty("is_available", out var av) || av.GetBoolean();

            return new AiQuotaSnapshotItem
            {
                ProviderId = "deepseek",
                Available = true,
                IsBalanceBased = true,
                Primary = new AiQuotaWindowInfo { Label = "账户余额", RemainingPercent = pct, ResetText = avail ? "余额可用" : "余额不足" },
                BalanceAmount = bal,
                BalanceCurrency = currency,
                BalanceTotalReference = refVal,
                PlanLabel = currency,
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchGlmAsync(string apiKey, string region)
        {
            string token = !string.IsNullOrWhiteSpace(apiKey)
                ? apiKey
                : (Environment.GetEnvironmentVariable("ZHIPU_API_KEY") ?? Environment.GetEnvironmentVariable("ZAI_API_KEY") ?? "");
            if (string.IsNullOrWhiteSpace(token)) return Unavailable("glm", false, "请在设置填写智谱 API Key");

            string url = string.Equals(region, "global", StringComparison.OrdinalIgnoreCase)
                ? "https://api.z.ai/api/monitor/usage/quota/limit"
                : "https://open.bigmodel.cn/api/monitor/usage/quota/limit";
            using var req = new HttpRequestMessage(HttpMethod.Get, url);
            req.Headers.TryAddWithoutValidation("Authorization", token);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("glm", false, "API Key 无效或未开通 Coding Plan");
            if (!resp.IsSuccessStatusCode) return Unavailable("glm", false, $"HTTP {(int)resp.StatusCode}");

            using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!body.RootElement.TryGetProperty("data", out var data) ||
                !data.TryGetProperty("limits", out var limits) || limits.ValueKind != JsonValueKind.Array)
                return Unavailable("glm", false, "暂无套餐额度数据");

            AiQuotaWindowInfo? tokenWin = null;
            AiQuotaWindowInfo? secWin = null;
            foreach (var lim in limits.EnumerateArray())
            {
                string typeStr = lim.TryGetProperty("type", out var tEl) ? (tEl.GetString() ?? "") : "";
                TryReadDouble(lim, "percentage", out double usedPct);
                double? reset = TryReadDouble(lim, "nextResetTime", out double r) ? (r > 1e12 ? r / 1000.0 : r) : null;
                var info = new AiQuotaWindowInfo
                {
                    Label = typeStr == "TOKENS_LIMIT" ? "5小时" : "MCP/工具",
                    RemainingPercent = Math.Clamp(100.0 - usedPct, 0, 100),
                    ResetEpoch = reset
                };
                if (typeStr == "TOKENS_LIMIT") tokenWin = info; else secWin = info;
            }
            if (tokenWin == null && secWin == null) return Unavailable("glm", false, "暂无套餐额度数据");

            return new AiQuotaSnapshotItem
            {
                ProviderId = "glm",
                Available = true,
                Primary = tokenWin ?? secWin,
                Secondary = tokenWin != null ? secWin : null,
                PlanLabel = string.Equals(region, "global", StringComparison.OrdinalIgnoreCase) ? "Z.ai" : "智谱 Coding",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchKimiAsync(string apiKey, string region, double budgetRef)
        {
            string token = !string.IsNullOrWhiteSpace(apiKey)
                ? apiKey
                : (Environment.GetEnvironmentVariable("MOONSHOT_API_KEY") ?? Environment.GetEnvironmentVariable("KIMI_API_KEY") ?? "");
            if (string.IsNullOrWhiteSpace(token)) return Unavailable("kimi", true, "请在设置填写 Moonshot API Key");

            bool isGlobal = string.Equals(region, "global", StringComparison.OrdinalIgnoreCase);
            string url = isGlobal ? "https://api.moonshot.ai/v1/users/me/balance" : "https://api.moonshot.cn/v1/users/me/balance";
            using var req = new HttpRequestMessage(HttpMethod.Get, url);
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("kimi", true, "API Key 无效");
            if (!resp.IsSuccessStatusCode) return Unavailable("kimi", true, $"HTTP {(int)resp.StatusCode}");

            using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!body.RootElement.TryGetProperty("data", out var data) || !TryReadDouble(data, "available_balance", out double avail))
                return Unavailable("kimi", true, "暂无余额数据");

            double refVal = Math.Max(1.0, budgetRef);
            return new AiQuotaSnapshotItem
            {
                ProviderId = "kimi",
                Available = true,
                IsBalanceBased = true,
                Primary = new AiQuotaWindowInfo
                {
                    Label = "可用余额",
                    RemainingPercent = Math.Clamp(avail / refVal * 100.0, 0, 100),
                    ResetText = avail > 0 ? "余额可用" : "余额耗尽"
                },
                BalanceAmount = avail,
                BalanceCurrency = isGlobal ? "USD" : "CNY",
                BalanceTotalReference = refVal,
                PlanLabel = isGlobal ? "Moonshot AI" : "月之暗面",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchOpenRouterAsync(string apiKey, double budgetRef)
        {
            string token = !string.IsNullOrWhiteSpace(apiKey) ? apiKey : (Environment.GetEnvironmentVariable("OPENROUTER_API_KEY") ?? "");
            if (string.IsNullOrWhiteSpace(token)) return Unavailable("openrouter", true, "请在设置填写 API Key");

            try
            {
                using var req1 = new HttpRequestMessage(HttpMethod.Get, "https://openrouter.ai/api/v1/credits");
                req1.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
                using var resp1 = await Http.SendAsync(req1).ConfigureAwait(false);
                if (resp1.IsSuccessStatusCode)
                {
                    using var doc = JsonDocument.Parse(await resp1.Content.ReadAsStringAsync().ConfigureAwait(false));
                    if (doc.RootElement.TryGetProperty("data", out var d) && TryReadDouble(d, "total_credits", out double total))
                    {
                        TryReadDouble(d, "total_usage", out double usage);
                        double rem = Math.Max(0, total - usage);
                        double refVal = total > 0 ? total : Math.Max(1.0, budgetRef);
                        return new AiQuotaSnapshotItem
                        {
                            ProviderId = "openrouter",
                            Available = true,
                            IsBalanceBased = true,
                            Primary = new AiQuotaWindowInfo
                            {
                                Label = "剩余额度",
                                RemainingPercent = Math.Clamp(rem / refVal * 100.0, 0, 100),
                                ResetText = $"已用 ${usage:0.00}"
                            },
                            BalanceAmount = rem,
                            BalanceCurrency = "USD",
                            BalanceTotalReference = refVal,
                            PlanLabel = "Credits",
                            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        };
                    }
                }
            }
            catch { }

            using var req2 = new HttpRequestMessage(HttpMethod.Get, "https://openrouter.ai/api/v1/auth/key");
            req2.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var resp2 = await Http.SendAsync(req2).ConfigureAwait(false);
            if ((int)resp2.StatusCode is 401 or 403) return Unavailable("openrouter", true, "API Key 无效");
            if (!resp2.IsSuccessStatusCode) return Unavailable("openrouter", true, $"HTTP {(int)resp2.StatusCode}");

            using var body2 = JsonDocument.Parse(await resp2.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!body2.RootElement.TryGetProperty("data", out var data2)) return Unavailable("openrouter", true, "暂无额度数据");
            TryReadDouble(data2, "usage", out double u2);
            bool hasLimit = TryReadDouble(data2, "limit", out double limit2) && limit2 > 0;
            double ref2 = Math.Max(1.0, hasLimit ? limit2 : budgetRef);
            double rem2 = Math.Max(0, ref2 - u2);

            return new AiQuotaSnapshotItem
            {
                ProviderId = "openrouter",
                Available = true,
                IsBalanceBased = true,
                Primary = new AiQuotaWindowInfo
                {
                    Label = hasLimit ? "密钥限额" : "估算余量",
                    RemainingPercent = Math.Clamp(rem2 / ref2 * 100.0, 0, 100),
                    ResetText = $"已用 ${u2:0.00}"
                },
                BalanceAmount = rem2,
                BalanceCurrency = "USD",
                BalanceTotalReference = ref2,
                PlanLabel = "API Key",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        // MARK: - Native Windows DPAPI Encryption (Zero External Packages, CurrentUser Scope)

        [StructLayout(LayoutKind.Sequential)]
        private struct DATA_BLOB
        {
            public int cbData;
            public IntPtr pbData;
        }

        [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CryptProtectData(
            ref DATA_BLOB pDataIn, string? szDataDescr, IntPtr pOptionalEntropy,
            IntPtr pvReserved, IntPtr pPromptStruct, int dwFlags, out DATA_BLOB pDataOut);

        [DllImport("crypt32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern bool CryptUnprotectData(
            ref DATA_BLOB pDataIn, IntPtr ppszDataDescr, IntPtr pOptionalEntropy,
            IntPtr pvReserved, IntPtr pPromptStruct, int dwFlags, out DATA_BLOB pDataOut);

        [DllImport("kernel32.dll")]
        private static extern IntPtr LocalFree(IntPtr hMem);

        private static string ProtectDpapi(string plain)
        {
            byte[] raw = Encoding.UTF8.GetBytes(plain);
            var inBlob = new DATA_BLOB { cbData = raw.Length, pbData = Marshal.AllocHGlobal(raw.Length) };
            try
            {
                Marshal.Copy(raw, 0, inBlob.pbData, raw.Length);
                if (!CryptProtectData(ref inBlob, "LingYuAiQuota", IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 0, out var outBlob))
                    return "";
                try
                {
                    byte[] enc = new byte[outBlob.cbData];
                    Marshal.Copy(outBlob.pbData, enc, 0, outBlob.cbData);
                    return Convert.ToBase64String(enc);
                }
                finally
                {
                    if (outBlob.pbData != IntPtr.Zero) LocalFree(outBlob.pbData);
                }
            }
            catch { return ""; }
            finally
            {
                if (inBlob.pbData != IntPtr.Zero) Marshal.FreeHGlobal(inBlob.pbData);
            }
        }

        private static string UnprotectDpapi(string base64)
        {
            try
            {
                byte[] enc = Convert.FromBase64String(base64);
                var inBlob = new DATA_BLOB { cbData = enc.Length, pbData = Marshal.AllocHGlobal(enc.Length) };
                try
                {
                    Marshal.Copy(enc, 0, inBlob.pbData, enc.Length);
                    if (!CryptUnprotectData(ref inBlob, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero, 0, out var outBlob))
                        return "";
                    try
                    {
                        byte[] raw = new byte[outBlob.cbData];
                        Marshal.Copy(outBlob.pbData, raw, 0, outBlob.cbData);
                        return Encoding.UTF8.GetString(raw);
                    }
                    finally
                    {
                        if (outBlob.pbData != IntPtr.Zero) LocalFree(outBlob.pbData);
                    }
                }
                finally
                {
                    if (inBlob.pbData != IntPtr.Zero) Marshal.FreeHGlobal(inBlob.pbData);
                }
            }
            catch { return ""; }
        }

        // MARK: - Helpers & Persistence

        private static bool TryReadDouble(JsonElement el, string prop, out double value)
        {
            value = 0;
            if (!el.TryGetProperty(prop, out var p)) return false;
            if (p.ValueKind == JsonValueKind.Number && p.TryGetDouble(out value)) return true;
            if (p.ValueKind == JsonValueKind.String &&
                double.TryParse(p.GetString(), NumberStyles.Float, CultureInfo.InvariantCulture, out value))
                return true;
            return false;
        }

        private static double? ParseIsoEpoch(string? raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return null;
            if (DateTimeOffset.TryParse(raw, CultureInfo.InvariantCulture, DateTimeStyles.AssumeUniversal, out var dto))
                return dto.ToUnixTimeSeconds();
            return null;
        }

        private void LoadConfigsFromDisk()
        {
            var loaded = new List<AiQuotaProviderConfig>();
            try
            {
                if (File.Exists(ConfigPath))
                {
                    var list = JsonSerializer.Deserialize<List<AiQuotaProviderConfig>>(File.ReadAllText(ConfigPath));
                    if (list != null) loaded.AddRange(list.Where(x => CatalogById.ContainsKey(x.ProviderId)));
                }
            }
            catch { }

            foreach (var meta in ProviderCatalog)
            {
                if (!loaded.Any(x => string.Equals(x.ProviderId, meta.ProviderId, StringComparison.OrdinalIgnoreCase)))
                {
                    loaded.Add(new AiQuotaProviderConfig
                    {
                        ProviderId = meta.ProviderId,
                        Enabled = !meta.RequiresApiKey,
                        Region = "cn",
                        BudgetReference = meta.DefaultBudgetReference
                    });
                }
            }
            lock (StateLock)
            {
                _configs.Clear();
                _configs.AddRange(loaded);
            }
        }

        private void SaveConfigsToDiskLocked()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                File.WriteAllText(ConfigPath, JsonSerializer.Serialize(_configs, JsonOpts));
            }
            catch { }
        }

        private void LoadSecretsFromDisk()
        {
            try
            {
                if (!File.Exists(SecretsPath)) return;
                var map = JsonSerializer.Deserialize<Dictionary<string, string>>(File.ReadAllText(SecretsPath));
                if (map == null) return;
                lock (StateLock)
                {
                    foreach (var (k, v) in map) _encryptedKeys[k] = v;
                }
            }
            catch { }
        }

        private void SaveSecretsToDiskLocked()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                File.WriteAllText(SecretsPath, JsonSerializer.Serialize(_encryptedKeys, JsonOpts));
            }
            catch { }
        }

        private void LoadCacheFromDisk()
        {
            try
            {
                if (!File.Exists(CachePath)) return;
                var dto = JsonSerializer.Deserialize<AiQuotaCacheDto>(File.ReadAllText(CachePath));
                if (dto?.Results == null) return;
                lock (StateLock)
                {
                    _snapshots.Clear();
                    _snapshots.AddRange(dto.Results);
                    if (dto.FetchedEpoch > 0)
                        _lastUpdatedUtc = DateTimeOffset.FromUnixTimeSeconds((long)dto.FetchedEpoch);
                }
            }
            catch { }
        }

        private void SaveCacheToDiskLocked()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                var dto = new AiQuotaCacheDto
                {
                    Results = _snapshots.ToList(),
                    FetchedEpoch = _lastUpdatedUtc?.ToUnixTimeSeconds() ?? DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                };
                File.WriteAllText(CachePath, JsonSerializer.Serialize(dto, JsonOpts));
            }
            catch { }
        }

        private void RaiseStateChanged()
        {
            try { StateChanged?.Invoke(); } catch { }
        }

        public void Dispose()
        {
            _disposed = true;
            SettingsService.Shared.SettingsChanged -= OnSettingsChanged;
            StopPolling();
        }
    }
}
