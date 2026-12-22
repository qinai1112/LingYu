using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Shapes;
using Path = System.IO.Path;

namespace BoringNotchWin.Services
{
    public sealed partial class AiQuotaService : IDisposable
    {
        // IMPORTANT: ALL static readonly fields MUST be declared BEFORE `Shared`!
        private static readonly JsonSerializerOptions JsonOpts = new() { WriteIndented = true };
        private static readonly object StateLock = new();
        private static readonly string ConfigPath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_config.json");
        private static readonly string AccountsPath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_antigravity_accounts.json");
        private static readonly string ProviderAccountsPath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_provider_accounts.json");
        private static readonly string CachePath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_cache.json");
        private static readonly string SecretsPath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_keys.dpapi.json");
        private static readonly string BillingLedgerPath = Path.Combine(AppPaths.LocalDataDir, "ai_billing_ledger.json");
        private static readonly string BillingCachePath = Path.Combine(AppPaths.LocalDataDir, "ai_billing_cache.json");
        private const string CodexOAuthClientId = "app_EMoamEEZ73f0CkXaXp7hrann";
        private const string ClaudeOAuthClientId = "9d1c250a-e61b-44d9-88ed-5944d1962f5e";
        private const string ClaudeOAuthRedirectUri = "https://console.anthropic.com/oauth/code/callback";

        private static readonly HttpClient Http = new()
        {
            Timeout = TimeSpan.FromSeconds(10)
        };

        private static readonly HttpClient NoRedirectHttp = new(new HttpClientHandler
        {
            AllowAutoRedirect = false,
            UseCookies = false
        })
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
            new("claude", "Claude", "Claude", "本机自动探测", false, false, true, false, false, 100, "#FFF97316", "AiIconClaude", "自动读取 %USERPROFILE%\\.claude\\.credentials.json，支持多账号登录与排序"),
            new("codex", "Codex", "Codex", "本机自动探测", false, false, true, false, false, 100, "#FF38BDF8", "AiIconCodex", "自动读取 %USERPROFILE%\\.codex\\auth.json，支持浏览器 OAuth 登录多个账号"),
            new("antigravity", "Antigravity", "Antigravity", "本机自动探测", false, false, true, false, false, 100, "#FF60BA7E", "AiIconAntigravity", "仅监测 Gemini 模型配额（外环 5 小时 / 内环 7 天），支持本地服务与多账号 OAuth 凭据"),
            new("gemini_web", "Gemini 应用", "Gemini", "桌面 / 网页端", false, true, false, false, false, 100, "#FF4285F4", "AiIconGemini", "与 Gemini 桌面端/网页端共享配额，粘贴 gemini.google.com 的 Cookie 即可检测 5小时 + 7天额度"),
            new("gemini", "Gemini CLI", "Gemini CLI", "本机自动探测", false, false, true, false, false, 100, "#FF599EFA", "AiIconGemini", "自动读取 %USERPROFILE%\\.gemini\\oauth_creds.json，支持多账号导入与排序"),
            new("copilot", "GitHub Copilot", "Copilot", "本机自动探测", false, false, true, false, false, 100, "#FF10B981", "AiIconCopilot", "自动读取本机 Copilot / gh 令牌，支持添加多个 GitHub 账号", false, true),
            new("cursor", "Cursor", "Cursor", "本机自动探测", false, true, true, false, false, 100, "#FF6366F1", "AiIconCursor", "支持添加多个 Cursor 账号 Cookie 查询月度套餐剩余额度"),
            new("deepseek", "DeepSeek", "DeepSeek", "国内主流模型", true, false, false, false, true, 100, "#FF4D6BFE", "AiIconDeepSeek", "填写 DeepSeek API Key，查询官方余额并按参考预算显示电量环"),
            new("glm", "智谱 GLM", "智谱 GLM", "国内主流模型", true, false, false, true, false, 100, "#FF2563EB", "AiIconGlm", "填写智谱 Coding Plan / Z.ai API Key，查询 5 小时与工具额度"),
            new("kimi", "Kimi", "Kimi", "国内主流模型", true, false, false, true, true, 100, "#FF06B6D4", "AiIconKimi", "填写 Moonshot (Kimi) API Key，支持国内 .cn / 国际 .ai 节点"),
            new("minimax", "MiniMax", "MiniMax", "国内主流模型", true, false, false, true, false, 100, "#FFEC4899", "AiIconMiniMax", "填写 MiniMax Coding Plan API Key，支持国内 minimaxi.com / 国际 minimax.io"),
            new("qwen", "通义千问", "通义千问", "国内主流模型", true, false, false, true, false, 100, "#FFF59E0B", "AiIconQwen", "填写阿里云百炼 API Key（留空自动读取 Qwen CLI 凭据）"),
            new("siliconflow", "硅基流动", "硅基流动", "国内主流模型", true, false, false, true, true, 100, "#FF8B5CF6", "AiIconSiliconFlow", "填写硅基流动 API Key，查询总余额 / 充值余额 / 赠金（.cn / .com）"),
            new("doubao", "豆包方舟", "豆包方舟", "国内主流模型", true, false, false, false, false, 100, "#FF14B8A6", "AiIconDoubao", "填写火山方舟 ARK API Key，验证并监测方舟模型可用状态"),
            new("openrouter", "OpenRouter", "OpenRouter", "聚合与中转", true, false, false, false, true, 20, "#FFD946EF", "AiIconOpenRouterArrows", "填写 OpenRouter Management Key 或普通 Key，查询剩余美元额度"),
            new("custom_relay", "自定义中转站", "中转站", "聚合与中转", true, false, false, false, true, 50, "#FFEAB308", "AiIconRelay", "填写 One-API / New-API 等中转站的 Base URL 与 API Key，查询账户余额", true, false)
        };

        private static readonly Dictionary<string, AiQuotaProviderMeta> CatalogById =
            ProviderCatalog.ToDictionary(p => p.ProviderId, StringComparer.OrdinalIgnoreCase);

        public static AiQuotaService Shared { get; } = new AiQuotaService();

        public event Action? StateChanged;
        public event Action<AiLowQuotaAlert>? LowQuotaAlertTriggered;

        private readonly List<AiQuotaProviderConfig> _configs = new();
        private readonly List<AntigravityAccountRecord> _antigravityAccounts = new();
        private readonly Dictionary<string, List<AntigravityAccountRecord>> _providerAccounts = new(StringComparer.OrdinalIgnoreCase);
        private readonly List<AiQuotaSnapshotItem> _snapshots = new();
        private readonly Dictionary<string, string> _encryptedKeys = new(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, DateTimeOffset> _lastAlertUtc = new(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, double> _lastObservedWindowRemaining = new(StringComparer.OrdinalIgnoreCase);

        private MediaDeckSubMode _activeDeckSubMode = MediaDeckSubMode.Controls;
        private AiQuotaDeckViewMode _deckViewMode = AiQuotaDeckViewMode.Rings;
        private AiBillingPeriod _billingPeriod = AiBillingPeriod.Today;
        private bool _billingCurrencyCny;
        private AiBillingSummary? _billingSummary;
        private int _isRefreshingBillingFlag;
        private Timer? _pollTimer;
        private int _scheduledMinutes;
        private DateTimeOffset? _lastUpdatedUtc;
        private int _isRefreshingFlag;
        private bool _disposed;

        private AiQuotaService()
        {
            LoadConfigsFromDisk();
            LoadAntigravityAccountsFromDisk();
            LoadProviderAccountsFromDisk();
            LoadSecretsFromDisk();
            LoadCacheFromDisk();
            lock (StateLock) { SeedAlertBaselinesLocked(_snapshots); }
            LoadBillingCacheFromDisk();

            SettingsService.Shared.SettingsChanged += OnSettingsChanged;

            // Zero overhead on startup if disabled (Windows default = OFF!)
            if (IsEnabled)
            {
                SchedulePolling();
                _ = Task.Run(async () =>
                {
                    await Task.Delay(2500);
                    if (!IsEnabled || _disposed) return;
                    await RefreshNowAsync(force: false);
                    await RefreshBillingAsync(forceRescan: false);
                });
            }
        }

        public bool IsEnabled => SettingsService.Shared.Current.AiQuotaEnabled;
        public bool IsRefreshing => Volatile.Read(ref _isRefreshingFlag) == 1;
        public bool IsRefreshingBilling => Volatile.Read(ref _isRefreshingBillingFlag) == 1;
        public DateTimeOffset? LastUpdatedUtc { get { lock (StateLock) return _lastUpdatedUtc; } }
        public AiBillingSummary? BillingSummary { get { lock (StateLock) return _billingSummary; } }

        public AiQuotaDeckViewMode DeckViewMode
        {
            get { lock (StateLock) return _deckViewMode; }
            set { lock (StateLock) _deckViewMode = value; RaiseStateChanged(); }
        }

        public AiBillingPeriod BillingPeriod
        {
            get { lock (StateLock) return _billingPeriod; }
            set { lock (StateLock) _billingPeriod = value; RaiseStateChanged(); }
        }

        public bool BillingCurrencyCny
        {
            get { lock (StateLock) return _billingCurrencyCny; }
            set { lock (StateLock) _billingCurrencyCny = value; RaiseStateChanged(); }
        }

        public string BillingPillLabel
        {
            get
            {
                var summary = BillingSummary;
                if (summary == null) return "总账单";
                double usd = summary.Today.CostUsd > 0.005 ? summary.Today.CostUsd : summary.AllTime.CostUsd;
                string prefix = summary.Today.CostUsd > 0.005 ? "今日 " : "累计 ";
                return prefix + FormatBillingCost(usd, compact: true);
            }
        }

        public string FormatBillingCost(double usd, bool compact = false)
        {
            bool cny = BillingCurrencyCny;
            double rate = cny ? 7.25 : 1.0;
            string sym = cny ? "¥" : "$";
            double val = usd * rate;
            if (compact && val >= 1000) return $"{sym}{val / 1000.0:0.0}k";
            if (val >= 100) return $"{sym}{val:0.0}";
            return $"{sym}{val:0.00}";
        }

        public static string FormatTokenCount(long count)
        {
            double d = count;
            if (d >= 1_000_000_000) return $"{d / 1_000_000_000.0:0.00}B";
            if (d >= 1_000_000) return $"{d / 1_000_000.0:0.0}M";
            if (d >= 1_000) return $"{d / 1_000.0:0.0}K";
            return count.ToString(CultureInfo.InvariantCulture);
        }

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

        /// <summary>Builds a crisp CodexBar-style vector brand icon FrameworkElement for WPF.</summary>
        public static FrameworkElement BuildProviderIconElement(string providerId, Color color, double size = 13)
        {
            var brush = new SolidColorBrush(color);
            if (string.Equals(providerId, "openrouter", StringComparison.OrdinalIgnoreCase))
            {
                var canvas = new Canvas { Width = 512, Height = 512 };
                if (Application.Current?.TryFindResource("AiIconOpenRouterCurves") is Geometry curves)
                {
                    canvas.Children.Add(new System.Windows.Shapes.Path
                    {
                        Data = curves,
                        Stroke = brush,
                        StrokeThickness = 90,
                        Fill = Brushes.Transparent
                    });
                }
                if (Application.Current?.TryFindResource("AiIconOpenRouterArrows") is Geometry arrows)
                {
                    canvas.Children.Add(new System.Windows.Shapes.Path
                    {
                        Data = arrows,
                        Fill = brush
                    });
                }
                return new Viewbox
                {
                    Width = size,
                    Height = size,
                    Stretch = Stretch.Uniform,
                    Child = canvas,
                    VerticalAlignment = VerticalAlignment.Center
                };
            }

            string resKey = GetMeta(providerId)?.IconResourceKey ?? "IconGauge";
            if (Application.Current?.TryFindResource(resKey) is Geometry geo)
            {
                return new System.Windows.Shapes.Path
                {
                    Data = geo,
                    Fill = brush,
                    Stretch = Stretch.Uniform,
                    Width = size,
                    Height = size,
                    VerticalAlignment = VerticalAlignment.Center
                };
            }

            return new Ellipse
            {
                Width = Math.Max(6, size * 0.55),
                Height = Math.Max(6, size * 0.55),
                Fill = brush,
                VerticalAlignment = VerticalAlignment.Center
            };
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

        public List<AntigravityAccountRecord> GetAntigravityAccountsSnapshot()
        {
            return GetProviderAccountsSnapshot("antigravity");
        }

        public List<AntigravityAccountRecord> GetProviderAccountsSnapshot(string providerId)
        {
            lock (StateLock)
            {
                var src = GetProviderAccountListLocked(providerId, createIfMissing: false);
                if (src == null) return new List<AntigravityAccountRecord>();
                return src.Select(a => new AntigravityAccountRecord
                {
                    Id = a.Id,
                    Email = a.Email,
                    Label = a.Label
                }).ToList();
            }
        }

        private List<AntigravityAccountRecord>? GetProviderAccountListLocked(string providerId, bool createIfMissing)
        {
            if (string.Equals(providerId, "antigravity", StringComparison.OrdinalIgnoreCase))
                return _antigravityAccounts;
            if (_providerAccounts.TryGetValue(providerId, out var list))
                return list;
            if (!createIfMissing) return null;
            list = new List<AntigravityAccountRecord>();
            _providerAccounts[providerId] = list;
            return list;
        }

        private static string AccountSecretKey(string providerId, string accountId)
        {
            if (string.Equals(providerId, "antigravity", StringComparison.OrdinalIgnoreCase))
                return $"antigravity_acct_{accountId}";
            return $"acct_{providerId.ToLowerInvariant()}_{accountId}";
        }

        private static int AccountSortRank(AiQuotaSnapshotItem snap, List<AntigravityAccountRecord> accounts)
        {
            if (!string.IsNullOrWhiteSpace(snap.AccountId))
            {
                int byId = accounts.FindIndex(a => string.Equals(a.Id, snap.AccountId, StringComparison.OrdinalIgnoreCase));
                if (byId >= 0) return byId;
            }
            if (!string.IsNullOrWhiteSpace(snap.AccountLabel))
            {
                int byEmail = accounts.FindIndex(a => string.Equals(a.Email, snap.AccountLabel, StringComparison.OrdinalIgnoreCase));
                if (byEmail >= 0) return byEmail;
            }
            return int.MaxValue;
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
                    var acctList = GetProviderAccountListLocked(cfg.ProviderId, createIfMissing: false);
                    var allowedIds = acctList != null && acctList.Count > 0
                        ? new HashSet<string>(acctList.Select(a => a.Id), StringComparer.OrdinalIgnoreCase)
                        : null;
                    var seenKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    var matches = _snapshots
                        .Where(s =>
                            string.Equals(s.ProviderId, cfg.ProviderId, StringComparison.OrdinalIgnoreCase) &&
                            (allowedIds == null || (!string.IsNullOrWhiteSpace(s.AccountId) && allowedIds.Contains(s.AccountId!))))
                        .OrderByDescending(s => s.UpdatedEpoch)
                        .Where(s => seenKeys.Add(s.SnapshotKey))
                        .ToList();
                    if (acctList != null && acctList.Count > 0)
                    {
                        foreach (var account in acctList)
                            if (!matches.Any(x => string.Equals(x.AccountId, account.Id, StringComparison.OrdinalIgnoreCase)))
                            {
                                string shownLabel = string.IsNullOrWhiteSpace(account.Label) ? account.Email : account.Label.Trim();
                                matches.Add(Unavailable(cfg.ProviderId, false, "等待更新", account.Id, shownLabel));
                            }
                        matches.Sort((a, b) => AccountSortRank(a, acctList).CompareTo(AccountSortRank(b, acctList)));
                    }
                    foreach (var snap in matches)
                    {
                        if (snap.Available || snap.HadData || acctList?.Any(a => string.Equals(a.Id, snap.AccountId, StringComparison.OrdinalIgnoreCase)) == true)
                        {
                            list.Add(snap);
                        }
                        else if (GetMeta(cfg.ProviderId)?.RequiresApiKey == true && !string.IsNullOrWhiteSpace(GetSecretLocked(cfg.ProviderId)))
                        {
                            list.Add(snap);
                        }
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
            int mins = SettingsService.Shared.Current.AiQuotaRefreshIntervalMinutes;
            lock (StateLock)
            {
                if (!IsEnabled || _disposed || mins <= 0)
                {
                    StopPolling();
                    return;
                }
                if (_pollTimer != null && _scheduledMinutes == mins) return;
                StopPolling();
                _scheduledMinutes = mins;
                int ms = Math.Max(2, mins) * 60 * 1000;
                _pollTimer = new Timer(_ => _ = RefreshNowAsync(force: false), null, ms, ms);
            }
        }

        private readonly Dictionary<string, Guid> _requests = new(StringComparer.OrdinalIgnoreCase);

        private void MergeLocked(IEnumerable<AiQuotaSnapshotItem> items, HashSet<string> valid)
        {
            double now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            var allowedByProvider = new Dictionary<string, HashSet<string>>(StringComparer.OrdinalIgnoreCase);
            foreach (var pid in valid)
            {
                var acctList = GetProviderAccountListLocked(pid, createIfMissing: false);
                if (acctList != null && acctList.Count > 0)
                    allowedByProvider[pid] = new HashSet<string>(acctList.Select(a => a.Id), StringComparer.OrdinalIgnoreCase);
            }
            var seenKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var pruned = _snapshots
                .Where(x =>
                {
                    if (allowedByProvider.TryGetValue(x.ProviderId, out var allowed))
                        return !string.IsNullOrWhiteSpace(x.AccountId) && allowed.Contains(x.AccountId!);
                    return true;
                })
                .Where(x => seenKeys.Add(x.SnapshotKey))
                .ToList();
            _snapshots.Clear();
            _snapshots.AddRange(pruned);

            foreach (var old in _snapshots.Where(x => valid.Contains(x.ProviderId) && x.Available))
            {
                old.HadData = true;
                old.CachedSince ??= old.UpdatedEpoch;
                if (now-old.UpdatedEpoch > 3600) { old.Available=false; old.StatusMessage="等待更新"; }
            }
            foreach (var item in items.Where(x => valid.Contains(x.ProviderId)))
            {
                if (allowedByProvider.TryGetValue(item.ProviderId, out var allowed) &&
                    (string.IsNullOrWhiteSpace(item.AccountId) || !allowed.Contains(item.AccountId!)))
                {
                    continue;
                }
                if (!string.IsNullOrWhiteSpace(item.AccountId))
                {
                    var rec = GetProviderAccountListLocked(item.ProviderId, false)?
                        .FirstOrDefault(a => string.Equals(a.Id, item.AccountId, StringComparison.OrdinalIgnoreCase));
                    if (rec != null && !string.IsNullOrWhiteSpace(rec.Label))
                        item.AccountLabel = rec.Label.Trim();
                }
                int index = _snapshots.FindIndex(x => x.SnapshotKey == item.SnapshotKey);
                if (index < 0) { _snapshots.Add(item); continue; }
                var old = _snapshots[index];
                item.HadData = old.HadData || old.Available;
                if (old.Available && !item.Available) continue;
                if (item.ProviderId == "antigravity" && item.Available && item.Secondary == null &&
                    old.Available && now-(old.CachedSince ?? old.UpdatedEpoch) < 3600)
                {
                    var windows = new[] { item.Primary, old.Primary, old.Secondary };
                    var five = windows.FirstOrDefault(w => w?.Label == "5小时" && (w.ResetEpoch == null || w.ResetEpoch > now));
                    var week = windows.FirstOrDefault(w => w?.Label == "7天" && (w.ResetEpoch == null || w.ResetEpoch > now));
                    if (five != null && week != null)
                    {
                        item.Primary=five; item.Secondary=week; item.CachedSince=old.CachedSince ?? old.UpdatedEpoch;
                    }
                }
                _snapshots[index] = item;
            }
            _lastUpdatedUtc = DateTimeOffset.UtcNow;
            SaveCacheToDiskLocked();
        }

        private int _pendingRetry;
        private async Task RetryIncompleteAsync()
        {
            if (Interlocked.Exchange(ref _pendingRetry, 1) != 0) return;
            try
            {
                await Task.Delay(TimeSpan.FromSeconds(45)).ConfigureAwait(false);
                if (!_disposed && IsEnabled && SettingsService.Shared.Current.AiQuotaRefreshIntervalMinutes > 0 &&
                    GetVisibleSnapshots().Any(x => x.CachedSince != null || !x.Available))
                    await RefreshNowAsync().ConfigureAwait(false);
            }
            finally { Interlocked.Exchange(ref _pendingRetry, 0); }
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
                var token = Guid.NewGuid();
                List<AiQuotaProviderConfig> enabled;
                lock (StateLock)
                {
                    enabled = _configs.Where(c => c.Enabled).ToList();
                    foreach (var cfg in enabled) _requests[cfg.ProviderId] = token;
                }

                if (enabled.Count == 0)
                {
                    lock (StateLock) { _snapshots.Clear(); }
                    return;
                }

                var tasks = enabled.Select(cfg => FetchSingleSafeAsync(cfg)).ToArray();
                var batchResults = await Task.WhenAll(tasks).ConfigureAwait(false);
                if (_disposed || !IsEnabled) return;
                var results = batchResults.SelectMany(x => x).ToList();

                List<AiQuotaSnapshotItem> merged = new();
                lock (StateLock)
                {
                    var valid = enabled.Where(c => c.Enabled && _requests.GetValueOrDefault(c.ProviderId) == token)
                        .Select(c => c.ProviderId).ToHashSet(StringComparer.OrdinalIgnoreCase);
                    MergeLocked(results, valid);
                    merged = results.Where(x => valid.Contains(x.ProviderId) && x.Available && x.CachedSince == null).ToList();
                }

                EvaluateLowQuotaAlerts(merged);
                if (GetVisibleSnapshots().Any(x => x.CachedSince != null || !x.Available))
                    _ = RetryIncompleteAsync();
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
            var token = Guid.NewGuid();
            AiQuotaProviderConfig? cfg;
            lock (StateLock)
            {
                _requests[providerId] = token;
                cfg = _configs.FirstOrDefault(c => string.Equals(c.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
            }
            if (cfg == null) return (false, "未找到该提供商");

            var items = await FetchSingleSafeAsync(cfg).ConfigureAwait(false);
            lock (StateLock)
            {
                if (_requests.GetValueOrDefault(providerId) != token) return (false,"已有更新的请求");
                MergeLocked(items, new(StringComparer.OrdinalIgnoreCase) { providerId });
            }
            RaiseStateChanged();

            var okItems = items.Where(x => x.Available).ToList();
            if (okItems.Count > 1)
            {
                string summary = string.Join(" / ", okItems.Select(x => $"{x.CardTitle} {x.FormatCenterText(true)}"));
                return (true, $"连接成功 · {summary}");
            }
            if (okItems.Count == 1)
            {
                return (true, $"连接成功 · 剩余 {okItems[0].FormatCenterText(showRemaining: true)}");
            }
            return (false, items.FirstOrDefault()?.StatusMessage ?? "暂无数据");
        }

        private void SeedAlertBaselinesLocked(List<AiQuotaSnapshotItem> items)
        {
            foreach (var item in items)
            {
                if (!item.Available) continue;
                if (item.Primary != null)
                    _lastObservedWindowRemaining[$"{item.SnapshotKey}|primary"] = item.Primary.RemainingPercent;
                if (item.Secondary != null)
                    _lastObservedWindowRemaining[$"{item.SnapshotKey}|secondary"] = item.Secondary.RemainingPercent;
                _lastObservedWindowRemaining[$"{item.SnapshotKey}|lowest"] = item.LowestRemainingPercent;
            }
        }

        internal static List<AiLowQuotaAlert> EvaluateAlertTransitions(
            IReadOnlyList<AiQuotaSnapshotItem> items,
            bool lowEnabled,
            bool restoredEnabled,
            double threshold,
            DateTimeOffset now,
            Dictionary<string, double> lastObserved,
            Dictionary<string, DateTimeOffset> lastAlertUtc)
        {
            var triggered = new List<AiLowQuotaAlert>();
            if (!lowEnabled && !restoredEnabled) return triggered;

            foreach (var item in items)
            {
                if (!item.Available) continue;

                // 1. Per-window 100% restored detection (skip pure balance-only providers)
                var windows = new List<(string Slot, AiQuotaWindowInfo Info)>(2);
                if (item.Primary != null) windows.Add(("primary", item.Primary));
                if (item.Secondary != null) windows.Add(("secondary", item.Secondary));

                foreach (var (slot, win) in windows)
                {
                    string winKey = $"{item.SnapshotKey}|{slot}";
                    double curr = win.RemainingPercent;
                    bool hadPrev = lastObserved.TryGetValue(winKey, out double prev);
                    lastObserved[winKey] = curr;

                    if (restoredEnabled && item.BalanceAmount == null && hadPrev && prev <= 90.0 && curr >= 99.0)
                    {
                        string coolKey = $"restored:{winKey}";
                        if (lastAlertUtc.TryGetValue(coolKey, out var lastAt) && (now - lastAt).TotalMinutes < 10)
                            continue;
                        lastAlertUtc[coolKey] = now;
                        lastAlertUtc.Remove($"low:{item.SnapshotKey}");
                        triggered.Add(new AiLowQuotaAlert
                        {
                            ProviderId = item.ProviderId,
                            ProviderName = item.AlertDisplayName,
                            RemainingPercent = 100,
                            ResetHint = "",
                            Kind = AiQuotaAlertKind.Restored,
                            WindowLabel = win.Label ?? ""
                        });
                    }
                }

                // 2. Low-quota edge-triggered detection (default <= 10%)
                string lowestKey = $"{item.SnapshotKey}|lowest";
                double rem = item.LowestRemainingPercent;
                bool hadPrevLowest = lastObserved.TryGetValue(lowestKey, out double prevLowest);
                lastObserved[lowestKey] = rem;

                string lowCoolKey = $"low:{item.SnapshotKey}";
                if (lowEnabled && rem <= threshold)
                {
                    if (hadPrevLowest && prevLowest > threshold)
                    {
                        if (lastAlertUtc.TryGetValue(lowCoolKey, out var prevAt) && (now - prevAt).TotalMinutes < 30)
                            continue;
                        lastAlertUtc[lowCoolKey] = now;
                        var tighter = (item.Secondary != null && item.Secondary.RemainingPercent < item.PrimaryRemainingPercent)
                            ? item.Secondary
                            : item.Primary;
                        triggered.Add(new AiLowQuotaAlert
                        {
                            ProviderId = item.ProviderId,
                            ProviderName = item.AlertDisplayName,
                            RemainingPercent = (int)Math.Round(rem),
                            ResetHint = tighter?.FormatResetCountdown() ?? "",
                            Kind = AiQuotaAlertKind.Low,
                            WindowLabel = tighter?.Label ?? ""
                        });
                    }
                }
                else if (rem > threshold + 5)
                {
                    lastAlertUtc.Remove(lowCoolKey);
                }
            }

            return triggered;
        }

        private void EvaluateLowQuotaAlerts(List<AiQuotaSnapshotItem> items)
        {
            var s = SettingsService.Shared.Current;
            if (!s.AiQuotaEnabled) return;
            double threshold = Math.Clamp(s.AiQuotaAlertThreshold, 5, 50);
            var now = DateTimeOffset.UtcNow;

            List<AiLowQuotaAlert> alerts;
            lock (StateLock)
            {
                alerts = EvaluateAlertTransitions(
                    items,
                    s.AiQuotaAlertEnabled,
                    s.AiQuotaRestoredAlertEnabled,
                    threshold,
                    now,
                    _lastObservedWindowRemaining,
                    _lastAlertUtc);
            }

            foreach (var alert in alerts.Take(3))
            {
                try { LowQuotaAlertTriggered?.Invoke(alert); } catch { }
            }
        }

    }
}
