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
    public enum MediaDeckSubMode
    {
        Controls = 0,
        AiQuota = 1
    }

    public enum AiQuotaDeckViewMode
    {
        Rings = 0,
        Billing = 1,
        Live = 2
    }

    public enum AiBillingPeriod
    {
        Today = 0,
        Last30Days = 1,
        AllTime = 2
    }

    public sealed class AiBillingProviderItem
    {
        public string ProviderId { get; set; } = "";
        public double CostUsd { get; set; }
        public long Tokens { get; set; }
    }

    public sealed class AiBillingPeriodTotals
    {
        public double CostUsd { get; set; }
        public long Tokens { get; set; }
        public List<AiBillingProviderItem> ByProvider { get; set; } = new();
    }

    public sealed class AiBillingDailyBucket
    {
        public string Date { get; set; } = "";
        public double CostUsd { get; set; }
        public long Tokens { get; set; }
    }

    public sealed class AiBillingSummary
    {
        public AiBillingPeriodTotals Today { get; set; } = new();
        public AiBillingPeriodTotals Last30Days { get; set; } = new();
        public AiBillingPeriodTotals AllTime { get; set; } = new();
        public List<AiBillingDailyBucket> Daily30 { get; set; } = new();
        public Dictionary<string, List<AiBillingDailyBucket>> Daily30ByProvider { get; set; } = new();
        public double ScannedEpoch { get; set; }

        public AiBillingPeriodTotals GetTotals(AiBillingPeriod period) => period switch
        {
            AiBillingPeriod.Today => Today,
            AiBillingPeriod.Last30Days => Last30Days,
            _ => AllTime
        };
    }

    internal sealed class BillingDayStat
    {
        public long Tokens { get; set; }
        public double CostUsd { get; set; }
    }

    internal sealed class BillingFileCacheEntry
    {
        public long LastWriteTicks { get; set; }
        public long Size { get; set; }
        public Dictionary<string, BillingDayStat> Daily { get; set; } = new();
    }

    internal sealed class BillingLedgerFile
    {
        public int Version { get; set; } = 3;
        public Dictionary<string, Dictionary<string, BillingDayStat>> Ledger { get; set; } = new();
        public Dictionary<string, BillingFileCacheEntry> FileCache { get; set; } = new();
    }

    public sealed record AiQuotaProviderMeta(
        string ProviderId,
        string DisplayName,
        string CardDisplayName,
        string CategoryLabel,
        bool RequiresApiKey,
        bool SupportsOptionalCookie,
        bool SupportsMultiAccount,
        bool SupportsRegion,
        bool IsBalanceBased,
        double DefaultBudgetReference,
        string BrandColorHex,
        string IconResourceKey,
        string SetupHint,
        bool RequiresBaseUrl = false,
        bool SupportsOptionalToken = false);

    public sealed class AiQuotaProviderConfig
    {
        public string ProviderId { get; set; } = "";
        public bool Enabled { get; set; }
        public string Region { get; set; } = "cn";
        public double BudgetReference { get; set; } = 100.0;
        public string? BaseUrl { get; set; }
    }

    public sealed class AntigravityAccountRecord
    {
        public string Id { get; set; } = "";
        public string Email { get; set; } = "";
        public string Label { get; set; } = "";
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
        public string? AccountId { get; set; }
        public string? AccountLabel { get; set; }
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

        public bool HadData { get; set; }
        public double? CachedSince { get; set; }
        public string SnapshotKey => !string.IsNullOrWhiteSpace(AccountId) ? $"{ProviderId}:{AccountId}" : ProviderId;

        public string? ShortAccountTag
        {
            get
            {
                string lbl = (AccountLabel ?? "").Trim();
                if (string.IsNullOrEmpty(lbl)) return null;
                int at = lbl.IndexOf('@');
                return at > 0 ? lbl[..at] : lbl;
            }
        }

        public string CardTitle
        {
            get
            {
                if (!string.IsNullOrWhiteSpace(AccountId) &&
                    !string.IsNullOrWhiteSpace(ShortAccountTag))
                {
                    return ShortAccountTag!;
                }
                return AiQuotaService.GetMeta(ProviderId)?.CardDisplayName ?? ProviderId;
            }
        }

        public string AlertDisplayName
        {
            get
            {
                string baseName = AiQuotaService.GetMeta(ProviderId)?.CardDisplayName ?? ProviderId;
                if (!string.IsNullOrWhiteSpace(AccountId) &&
                    !string.IsNullOrWhiteSpace(ShortAccountTag))
                {
                    return $"{baseName} ({ShortAccountTag})";
                }
                return baseName;
            }
        }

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
            return (CachedSince == null ? "" : "≈") + $"{Math.Round(val):0}%";
        }
    }

    public enum AiQuotaAlertKind
    {
        Low = 0,
        Restored = 1
    }

    public sealed class AiLowQuotaAlert
    {
        public string ProviderId { get; set; } = "";
        public string ProviderName { get; set; } = "";
        public int RemainingPercent { get; set; }
        public string ResetHint { get; set; } = "";
        public AiQuotaAlertKind Kind { get; set; } = AiQuotaAlertKind.Low;
        public string WindowLabel { get; set; } = "";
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

        // MARK: - Antigravity Multi-Account Management (DPAPI Encrypted)

        public (bool Ok, string Message) AddAntigravityAccountFromJson(string rawJson)
        {
            string trimmed = (rawJson ?? "").Trim();
            if (string.IsNullOrEmpty(trimmed)) return (false, "请粘贴 Antigravity OAuth JSON 凭据");

            try
            {
                if (!trimmed.StartsWith("{"))
                {
                    trimmed = Encoding.UTF8.GetString(Convert.FromBase64String(trimmed));
                }
                using var doc = JsonDocument.Parse(trimmed);
                var root = doc.RootElement;
                string refresh = TryReadString(root, "refresh_token") ?? TryReadString(root, "refreshToken") ?? "";
                if (string.IsNullOrWhiteSpace(refresh))
                    return (false, "JSON 中缺少 refresh_token");

                string email = TryReadString(root, "email")
                    ?? ExtractEmailFromJwt(TryReadString(root, "id_token") ?? TryReadString(root, "idToken"))
                    ?? $"Account-{DateTimeOffset.UtcNow.ToUnixTimeSeconds() % 10000}";

                lock (StateLock)
                {
                    var existing = _antigravityAccounts.FirstOrDefault(a => string.Equals(a.Email, email, StringComparison.OrdinalIgnoreCase));
                    string id = existing?.Id ?? Guid.NewGuid().ToString("N");
                    if (!StoreCredentialLocked($"antigravity_acct_{id}", trimmed)) return (false, "无法保存账号凭据");
                    _requests.Remove("antigravity");
                    if (existing == null)
                    {
                        _antigravityAccounts.Add(new AntigravityAccountRecord { Id = id, Email = email, Label = email });
                        SaveAntigravityAccountsToDiskLocked();
                    }
                }
                RaiseStateChanged();
                return (true, $"已保存账号 {email}");
            }
            catch
            {
                return (false, "凭据 JSON 格式无效");
            }
        }

        public void RemoveAntigravityAccount(string accountId)
        {
            RemoveProviderAccount("antigravity", accountId);
        }

        private void SaveAccountsForProviderLocked(string providerId)
        {
            if (string.Equals(providerId, "antigravity", StringComparison.OrdinalIgnoreCase))
                SaveAntigravityAccountsToDiskLocked();
            else
                SaveProviderAccountsToDiskLocked();
        }

        private string UpsertProviderAccount(string providerId, string email, string credentialsJson)
        {
            string pid = providerId.ToLowerInvariant();
            string cleanEmail = string.IsNullOrWhiteSpace(email)
                ? $"{GetMeta(pid)?.DisplayName ?? pid} 账号"
                : email.Trim();

            lock (StateLock)
            {
                var list = GetProviderAccountListLocked(pid, createIfMissing: true)!;
                var existing = list.FirstOrDefault(a => string.Equals(a.Email, cleanEmail, StringComparison.OrdinalIgnoreCase));
                if (existing != null && !cleanEmail.Contains('@')) throw new InvalidOperationException("已有同名账号，请使用其他名称");
                string id = existing?.Id ?? Guid.NewGuid().ToString("N");
                if (!StoreCredentialLocked(AccountSecretKey(pid,id),credentialsJson)) throw new InvalidOperationException("无法保存账号凭据");
                _requests.Remove(pid);
                if (existing == null)
                {
                    list.Add(new AntigravityAccountRecord { Id = id, Email = cleanEmail, Label = cleanEmail });
                    SaveAccountsForProviderLocked(pid);
                }
                var cfg = _configs.FirstOrDefault(c => string.Equals(c.ProviderId, pid, StringComparison.OrdinalIgnoreCase));
                if (cfg != null && !cfg.Enabled)
                {
                    cfg.Enabled = true;
                    SaveConfigsToDiskLocked();
                }
            }
            RaiseStateChanged();
            return cleanEmail;
        }

        public void MoveProviderAccount(string providerId, string accountId, int delta)
        {
            lock (StateLock)
            {
                var list = GetProviderAccountListLocked(providerId, createIfMissing: false);
                if (list == null) return;
                int idx = list.FindIndex(a => string.Equals(a.Id, accountId, StringComparison.OrdinalIgnoreCase));
                if (idx < 0) return;
                int target = idx + delta;
                if (target < 0 || target >= list.Count) return;
                var item = list[idx];
                list.RemoveAt(idx);
                list.Insert(target, item);
                SaveAccountsForProviderLocked(providerId);
            }
            RaiseStateChanged();
        }

        public void RenameProviderAccount(string providerId, string accountId, string newLabel)
        {
            string trimmed = (newLabel ?? "").Trim();
            lock (StateLock)
            {
                var list = GetProviderAccountListLocked(providerId, createIfMissing: false);
                var rec = list?.FirstOrDefault(a => string.Equals(a.Id, accountId, StringComparison.OrdinalIgnoreCase));
                if (rec == null) return;
                string resolved = string.IsNullOrWhiteSpace(trimmed) ? rec.Email : trimmed;
                rec.Label = resolved;
                foreach (var snap in _snapshots.Where(s =>
                             string.Equals(s.ProviderId, providerId, StringComparison.OrdinalIgnoreCase) &&
                             string.Equals(s.AccountId, accountId, StringComparison.OrdinalIgnoreCase)))
                {
                    snap.AccountLabel = resolved;
                }
                SaveAccountsForProviderLocked(providerId);
                SaveCacheToDiskLocked();
            }
            RaiseStateChanged();
        }

        public void RemoveProviderAccount(string providerId, string accountId)
        {
            lock (StateLock)
            {
                var list = GetProviderAccountListLocked(providerId, createIfMissing: false);
                _requests.Remove(providerId);
                list?.RemoveAll(a => string.Equals(a.Id, accountId, StringComparison.OrdinalIgnoreCase));
                _encryptedKeys.Remove(AccountSecretKey(providerId, accountId));
                _snapshots.RemoveAll(s => string.Equals(s.ProviderId, providerId, StringComparison.OrdinalIgnoreCase) &&
                                          string.Equals(s.AccountId, accountId, StringComparison.OrdinalIgnoreCase));
                SaveAccountsForProviderLocked(providerId);
                SaveSecretsToDiskLocked();
                SaveCacheToDiskLocked();
            }
            RaiseStateChanged();
        }

        public (bool Ok, string Message) AddProviderAccountFromCredential(string providerId, string label, string rawCredential)
        {
            string pid = (providerId ?? "").Trim().ToLowerInvariant();
            if (pid == "antigravity") return AddAntigravityAccountFromJson(rawCredential);

            string trimmed = (rawCredential ?? "").Trim();
            if (string.IsNullOrEmpty(trimmed)) return (false, "请先输入账号凭据");

            string cleanLabel = (label ?? "").Trim();
            int nextIndex = GetProviderAccountsSnapshot(pid).Count + 1;

            try
            {
                if (pid == "codex")
                {
                    if (!trimmed.StartsWith("{")) return (false, "请粘贴 Codex auth.json 内容");
                    using var doc = JsonDocument.Parse(trimmed);
                    var tokens = doc.RootElement.TryGetProperty("tokens", out var tEl) && tEl.ValueKind == JsonValueKind.Object ? tEl : doc.RootElement;
                    string? accTok = TryReadString(tokens, "access_token") ?? TryReadString(tokens, "accessToken");
                    if (string.IsNullOrWhiteSpace(accTok)) return (false, "JSON 中缺少 access_token");
                    string email = !string.IsNullOrEmpty(cleanLabel)
                        ? cleanLabel
                        : (TryReadString(doc.RootElement, "email")
                            ?? ExtractEmailFromJwt(TryReadString(tokens, "id_token"))
                            ?? ExtractEmailFromJwt(accTok)
                            ?? $"Codex #{nextIndex}");
                    string saved = UpsertProviderAccount(pid, email, trimmed);
                    return (true, $"已添加 {saved}");
                }

                if (pid == "claude")
                {
                    string jsonToSave;
                    string email = cleanLabel;
                    if (trimmed.StartsWith("{"))
                    {
                        using var doc = JsonDocument.Parse(trimmed);
                        string? tok = null;
                        if (doc.RootElement.TryGetProperty("claudeAiOauth", out var oauth) && oauth.ValueKind == JsonValueKind.Object)
                        {
                            tok = TryReadString(oauth, "accessToken") ?? TryReadString(oauth, "access_token");
                            if (string.IsNullOrEmpty(email)) email = TryReadString(oauth, "email") ?? "";
                        }
                        tok ??= TryReadString(doc.RootElement, "accessToken") ?? TryReadString(doc.RootElement, "access_token");
                        if (string.IsNullOrWhiteSpace(tok)) return (false, "JSON 中缺少 accessToken");
                        if (string.IsNullOrEmpty(email)) email = TryReadString(doc.RootElement, "email") ?? $"Claude #{nextIndex}";
                        jsonToSave = trimmed;
                    }
                    else
                    {
                        if (string.IsNullOrEmpty(email)) email = $"Claude #{nextIndex}";
                        jsonToSave = JsonSerializer.Serialize(new Dictionary<string, object>
                        {
                            ["email"] = email,
                            ["claudeAiOauth"] = new Dictionary<string, object> { ["accessToken"] = trimmed, ["email"] = email }
                        });
                    }
                    string saved = UpsertProviderAccount(pid, email, jsonToSave);
                    return (true, $"已添加 {saved}");
                }

                if (pid == "gemini")
                {
                    if (!trimmed.StartsWith("{")) return (false, "请粘贴 Gemini CLI oauth_creds.json 内容");
                    using var doc = JsonDocument.Parse(trimmed);
                    string? tok = TryReadString(doc.RootElement, "access_token") ?? TryReadString(doc.RootElement, "refresh_token");
                    if (string.IsNullOrWhiteSpace(tok)) return (false, "JSON 中缺少 access_token 或 refresh_token");
                    string email = !string.IsNullOrEmpty(cleanLabel)
                        ? cleanLabel
                        : (TryReadString(doc.RootElement, "email")
                            ?? ExtractEmailFromJwt(TryReadString(doc.RootElement, "id_token"))
                            ?? $"Gemini #{nextIndex}");
                    string saved = UpsertProviderAccount(pid, email, trimmed);
                    return (true, $"已添加 {saved}");
                }

                if (pid == "copilot")
                {
                    string email = !string.IsNullOrEmpty(cleanLabel) ? cleanLabel : $"Copilot #{nextIndex}";
                    string jsonToSave = trimmed.StartsWith("{")
                        ? trimmed
                        : JsonSerializer.Serialize(new Dictionary<string, string> { ["token"] = trimmed, ["email"] = email });
                    string saved = UpsertProviderAccount(pid, email, jsonToSave);
                    return (true, $"已添加 {saved}");
                }

                if (pid == "cursor")
                {
                    string email = !string.IsNullOrEmpty(cleanLabel) ? cleanLabel : $"Cursor #{nextIndex}";
                    string jsonToSave = trimmed.StartsWith("{")
                        ? trimmed
                        : JsonSerializer.Serialize(new Dictionary<string, string> { ["cookie"] = trimmed, ["email"] = email });
                    string saved = UpsertProviderAccount(pid, email, jsonToSave);
                    return (true, $"已添加 {saved}");
                }

                return (false, "该平台暂不支持多账号");
            }
            catch (InvalidOperationException error) { return (false,error.Message); }
            catch
            {
                return (false, "凭据格式无效");
            }
        }

        public async Task<(bool Ok, string Message)> ImportLocalProviderAccountAsync(string providerId)
        {
            string pid = (providerId ?? "").Trim().ToLowerInvariant();
            try
            {
                if (pid == "codex")
                {
                    string codexHome = Environment.GetEnvironmentVariable("CODEX_HOME")
                        ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex");
                    string path = Path.Combine(codexHome, "auth.json");
                    if (!File.Exists(path)) return (false, "未检测到本机 Codex 登录（~/.codex/auth.json）");
                    string raw = File.ReadAllText(path);
                    return AddProviderAccountFromCredential("codex", "", raw);
                }

                if (pid == "claude")
                {
                    string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", ".credentials.json");
                    if (!File.Exists(path)) return (false, "未检测到本机 Claude Code 登录（~/.claude/.credentials.json）");
                    string raw = File.ReadAllText(path);
                    return AddProviderAccountFromCredential("claude", "", raw);
                }

                if (pid == "gemini")
                {
                    string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".gemini", "oauth_creds.json");
                    if (!File.Exists(path)) return (false, "未检测到本机 Gemini CLI 登录（~/.gemini/oauth_creds.json）");
                    string raw = File.ReadAllText(path);
                    return AddProviderAccountFromCredential("gemini", "", raw);
                }

                if (pid == "copilot")
                {
                    string tok = ResolveLocalCopilotToken();
                    if (string.IsNullOrWhiteSpace(tok)) return (false, "未检测到本机 GitHub Copilot 令牌");
                    string login = "GitHub Copilot";
                    try
                    {
                        using var req = new HttpRequestMessage(HttpMethod.Get, "https://api.github.com/user");
                        req.Headers.TryAddWithoutValidation("Authorization", $"token {tok}");
                        req.Headers.TryAddWithoutValidation("User-Agent", "LingYu-Quota/1.0");
                        using var resp = await Http.SendAsync(req).ConfigureAwait(false);
                        if (resp.IsSuccessStatusCode)
                        {
                            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                            string? l = TryReadString(doc.RootElement, "login");
                            if (!string.IsNullOrWhiteSpace(l)) login = l;
                        }
                    }
                    catch { }
                    return AddProviderAccountFromCredential("copilot", login, tok);
                }

                return (false, "该平台不支持本机导入");
            }
            catch (Exception ex)
            {
                return (false, $"导入失败：{ex.Message}");
            }
        }

        private static string Base64UrlEncode(byte[] bytes) =>
            Convert.ToBase64String(bytes).Replace('+', '-').Replace('/', '_').TrimEnd('=');

        private static string RandomPkceToken(int byteCount = 32)
        {
            byte[] buf = new byte[byteCount];
            RandomNumberGenerator.Fill(buf);
            return Base64UrlEncode(buf);
        }

        private static string Sha256Base64Url(string input)
        {
            byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(input));
            return Base64UrlEncode(hash);
        }

        public async Task<(bool Ok, string Message)> StartCodexOAuthLoginAsync()
        {
            string verifier = RandomPkceToken(32);
            string challenge = Sha256Base64Url(verifier);
            string state = RandomPkceToken(24);
            const string redirectUri = "http://localhost:1455/auth/callback";

            using var listener = new HttpListener();
            listener.Prefixes.Add("http://localhost:1455/auth/callback/");
            listener.Prefixes.Add("http://127.0.0.1:1455/auth/callback/");
            try
            {
                listener.Start();
            }
            catch
            {
                return (false, "回调端口 1455 被占用或无法监听，请关闭正在登录的 Codex CLI 后重试");
            }

            string authUrl = "https://auth.openai.com/oauth/authorize?"
                + $"response_type=code&client_id={Uri.EscapeDataString(CodexOAuthClientId)}"
                + $"&redirect_uri={Uri.EscapeDataString(redirectUri)}"
                + $"&scope={Uri.EscapeDataString("openid profile email offline_access")}"
                + $"&code_challenge={Uri.EscapeDataString(challenge)}&code_challenge_method=S256"
                + "&id_token_add_organizations=true&codex_cli_simplified_flow=true"
                + $"&state={Uri.EscapeDataString(state)}";

            try
            {
                Process.Start(new ProcessStartInfo(authUrl) { UseShellExecute = true });
            }
            catch
            {
                return (false, "无法打开系统浏览器");
            }

            string? authCode = null;
            using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(150));
            try
            {
                while (!cts.IsCancellationRequested)
                {
                    var ctxTask = listener.GetContextAsync();
                    var done = await Task.WhenAny(ctxTask, Task.Delay(Timeout.Infinite, cts.Token)).ConfigureAwait(false);
                    if (done != ctxTask) break;

                    var ctx = await ctxTask.ConfigureAwait(false);
                    var q = ctx.Request.QueryString;
                    string? retState = q["state"];
                    string? code = q["code"];
                    string? err = q["error"];

                    string html;
                    if (!string.IsNullOrEmpty(code) && string.Equals(retState, state, StringComparison.Ordinal))
                    {
                        authCode = code;
                        html = "<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:Segoe UI,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div style='text-align:center'><h2>✅ 灵屿授权成功</h2><p style='opacity:.7'>Codex 账号已添加，可关闭此标签页返回灵屿。</p></div></body></html>";
                    }
                    else
                    {
                        html = $"<!doctype html><html><meta charset='utf-8'><body style='background:#111;color:#fff;font-family:Segoe UI,sans-serif;display:flex;align-items:center;justify-content:center;height:100vh;margin:0'><div><h2>授权未完成 ({WebUtility.HtmlEncode(err ?? "invalid_state")})</h2></div></body></html>";
                    }
                    byte[] respBytes = Encoding.UTF8.GetBytes(html);
                    ctx.Response.ContentType = "text/html; charset=utf-8";
                    ctx.Response.ContentLength64 = respBytes.Length;
                    await ctx.Response.OutputStream.WriteAsync(respBytes).ConfigureAwait(false);
                    ctx.Response.OutputStream.Close();

                    if (!string.IsNullOrEmpty(authCode)) break;
                    if (!string.IsNullOrEmpty(err)) return (false, $"授权已取消：{err}");
                }
            }
            catch
            {
                return (false, "等待 Codex 授权回调中断");
            }
            finally
            {
                try { listener.Stop(); } catch { }
            }

            if (string.IsNullOrEmpty(authCode))
                return (false, "等待 Codex 登录超时（150 秒）");

            try
            {
                using var form = new FormUrlEncodedContent(new[]
                {
                    new KeyValuePair<string, string>("grant_type", "authorization_code"),
                    new KeyValuePair<string, string>("code", authCode),
                    new KeyValuePair<string, string>("redirect_uri", redirectUri),
                    new KeyValuePair<string, string>("client_id", CodexOAuthClientId),
                    new KeyValuePair<string, string>("code_verifier", verifier)
                });
                using var resp = await Http.PostAsync("https://auth.openai.com/oauth/token", form).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode) return (false, $"交换 OpenAI 令牌失败（HTTP {(int)resp.StatusCode}）");

                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                string? accessToken = TryReadString(doc.RootElement, "access_token");
                if (string.IsNullOrWhiteSpace(accessToken)) return (false, "OpenAI 返回缺少 access_token");
                string refreshToken = TryReadString(doc.RootElement, "refresh_token") ?? "";
                string? idToken = TryReadString(doc.RootElement, "id_token");
                string email = ExtractEmailFromJwt(idToken) ?? ExtractEmailFromJwt(accessToken) ?? "Codex 账号";
                string? accountId = ExtractCodexAccountIdFromJwt(idToken) ?? ExtractCodexAccountIdFromJwt(accessToken);

                var tokens = new Dictionary<string, string>
                {
                    ["access_token"] = accessToken,
                    ["refresh_token"] = refreshToken
                };
                if (!string.IsNullOrWhiteSpace(idToken)) tokens["id_token"] = idToken;
                if (!string.IsNullOrWhiteSpace(accountId)) tokens["account_id"] = accountId;

                string credJson = JsonSerializer.Serialize(new Dictionary<string, object>
                {
                    ["auth_mode"] = "chatgpt",
                    ["email"] = email,
                    ["tokens"] = tokens
                });
                string saved = UpsertProviderAccount("codex", email, credJson);
                return (true, $"已添加 {saved}");
            }
            catch (Exception ex)
            {
                return (false, $"交换令牌异常：{ex.Message}");
            }
        }

        public (string Verifier, string State)? BeginClaudeOAuthPkce()
        {
            string verifier = RandomPkceToken(32);
            string challenge = Sha256Base64Url(verifier);
            string state = RandomPkceToken(24);
            string authUrl = "https://claude.ai/oauth/authorize?"
                + "code=true"
                + $"&client_id={Uri.EscapeDataString(ClaudeOAuthClientId)}"
                + "&response_type=code"
                + $"&redirect_uri={Uri.EscapeDataString(ClaudeOAuthRedirectUri)}"
                + $"&scope={Uri.EscapeDataString("org:create_api_key user:profile user:inference")}"
                + $"&code_challenge={Uri.EscapeDataString(challenge)}&code_challenge_method=S256"
                + $"&state={Uri.EscapeDataString(state)}";
            try
            {
                Process.Start(new ProcessStartInfo(authUrl) { UseShellExecute = true });
                return (verifier, state);
            }
            catch
            {
                return null;
            }
        }

        public async Task<(bool Ok, string Message)> CompleteClaudeOAuthPkceAsync(string rawCode, string verifier, string state, string customLabel = "")
        {
            string cleaned = (rawCode ?? "").Trim();
            if (string.IsNullOrEmpty(cleaned)) return (false, "请先粘贴浏览器返回的授权码");

            string codePart = cleaned;
            string statePart = state;
            int hashIdx = cleaned.IndexOf('#');
            if (hashIdx > 0)
            {
                codePart = cleaned[..hashIdx].Trim();
                statePart = cleaned[(hashIdx + 1)..].Trim();
            }

            try
            {
                string bodyJson = JsonSerializer.Serialize(new Dictionary<string, string>
                {
                    ["grant_type"] = "authorization_code",
                    ["code"] = codePart,
                    ["state"] = statePart,
                    ["client_id"] = ClaudeOAuthClientId,
                    ["redirect_uri"] = ClaudeOAuthRedirectUri,
                    ["code_verifier"] = verifier
                });
                using var req = new HttpRequestMessage(HttpMethod.Post, "https://console.anthropic.com/v1/oauth/token")
                {
                    Content = new StringContent(bodyJson, Encoding.UTF8, "application/json")
                };
                using var resp = await Http.SendAsync(req).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode) return (false, $"交换 Claude 令牌失败（HTTP {(int)resp.StatusCode}）");

                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                string? accessToken = TryReadString(doc.RootElement, "access_token");
                if (string.IsNullOrWhiteSpace(accessToken)) return (false, "返回缺少 access_token");
                string refreshToken = TryReadString(doc.RootElement, "refresh_token") ?? "";
                double expiresIn = TryReadDouble(doc.RootElement, "expires_in", out double ei) ? ei : 28800;
                double expiresAtMs = (DateTimeOffset.UtcNow.ToUnixTimeSeconds() + expiresIn) * 1000.0;

                string? email = null;
                if (doc.RootElement.TryGetProperty("account", out var acctEl) && acctEl.ValueKind == JsonValueKind.Object)
                    email = TryReadString(acctEl, "email_address");
                email ??= TryReadString(doc.RootElement, "email");
                string finalLabel = !string.IsNullOrWhiteSpace(customLabel) ? customLabel.Trim() : (email ?? "Claude 账号");

                string credJson = JsonSerializer.Serialize(new Dictionary<string, object>
                {
                    ["email"] = finalLabel,
                    ["claudeAiOauth"] = new Dictionary<string, object>
                    {
                        ["accessToken"] = accessToken,
                        ["refreshToken"] = refreshToken,
                        ["expiresAt"] = expiresAtMs,
                        ["email"] = finalLabel
                    }
                });
                string saved = UpsertProviderAccount("claude", finalLabel, credJson);
                return (true, $"已添加 {saved}");
            }
            catch (Exception ex)
            {
                return (false, $"绑定失败：{ex.Message}");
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

        public void SetProviderBaseUrl(string providerId, string baseUrl)
        {
            string trimmed = (baseUrl ?? "").Trim();
            lock (StateLock)
            {
                var c = _configs.FirstOrDefault(x => string.Equals(x.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
                if (c == null) return;
                c.BaseUrl = string.IsNullOrEmpty(trimmed) ? null : trimmed;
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
            lock (StateLock) return GetSecretLocked(providerId);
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
                    if (!StoreCredentialLocked(providerId,trimmed)) { OperationFeedback.Post("保存凭据失败"); return; }
                    _requests.Remove(providerId);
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

        private string GetSecretLocked(string key)
        {
            if (!_encryptedKeys.TryGetValue(key, out var blob) || string.IsNullOrWhiteSpace(blob))
                return "";
            return UnprotectDpapi(blob);
        }

        // MARK: - Provider Fetchers (9 Native Providers + Multi-Account Antigravity)

        private async Task<List<AiQuotaSnapshotItem>> FetchSingleSafeAsync(AiQuotaProviderConfig cfg)
        {
            string key = GetApiKey(cfg.ProviderId);
            try
            {
                return cfg.ProviderId.ToLowerInvariant() switch
                {
                    "claude" => await FetchClaudeAllAsync().ConfigureAwait(false),
                    "codex" => await FetchCodexAllAsync().ConfigureAwait(false),
                    "antigravity" => await FetchAntigravityAllAsync().ConfigureAwait(false),
                    "gemini_web" => new List<AiQuotaSnapshotItem> { await FetchGeminiWebAsync(key).ConfigureAwait(false) },
                    "gemini" => await FetchGeminiCliAllAsync().ConfigureAwait(false),
                    "deepseek" => new List<AiQuotaSnapshotItem> { await FetchDeepSeekAsync(key, cfg.BudgetReference).ConfigureAwait(false) },
                    "glm" => new List<AiQuotaSnapshotItem> { await FetchGlmAsync(key, cfg.Region).ConfigureAwait(false) },
                    "kimi" => new List<AiQuotaSnapshotItem> { await FetchKimiAsync(key, cfg.Region, cfg.BudgetReference).ConfigureAwait(false) },
                    "minimax" => new List<AiQuotaSnapshotItem> { await FetchMiniMaxAsync(key, cfg.Region).ConfigureAwait(false) },
                    "qwen" => new List<AiQuotaSnapshotItem> { await FetchQwenAsync(key, cfg.Region).ConfigureAwait(false) },
                    "siliconflow" => new List<AiQuotaSnapshotItem> { await FetchSiliconFlowAsync(key, cfg.Region, cfg.BudgetReference).ConfigureAwait(false) },
                    "doubao" => new List<AiQuotaSnapshotItem> { await FetchDoubaoAsync(key, cfg.BudgetReference).ConfigureAwait(false) },
                    "copilot" => await FetchCopilotAllAsync(key).ConfigureAwait(false),
                    "cursor" => await FetchCursorAllAsync(key).ConfigureAwait(false),
                    "openrouter" => new List<AiQuotaSnapshotItem> { await FetchOpenRouterAsync(key, cfg.BudgetReference).ConfigureAwait(false) },
                    "custom_relay" => new List<AiQuotaSnapshotItem> { await FetchCustomRelayAsync(key, cfg.BaseUrl, cfg.BudgetReference).ConfigureAwait(false) },
                    _ => new List<AiQuotaSnapshotItem> { Unavailable(cfg.ProviderId, false, "暂不支持") }
                };
            }
            catch (TaskCanceledException)
            {
                return new List<AiQuotaSnapshotItem>
                {
                    Unavailable(cfg.ProviderId, GetMeta(cfg.ProviderId)?.IsBalanceBased ?? false, "请求超时，稍后重试")
                };
            }
            catch
            {
                return new List<AiQuotaSnapshotItem>
                {
                    Unavailable(cfg.ProviderId, GetMeta(cfg.ProviderId)?.IsBalanceBased ?? false, "网络不可达")
                };
            }
        }

        private static AiQuotaSnapshotItem Unavailable(string id, bool isBalance, string message, string? accountId = null, string? accountLabel = null) => new()
        {
            ProviderId = id,
            AccountId = accountId,
            AccountLabel = accountLabel,
            Available = false,
            IsBalanceBased = isBalance,
            StatusMessage = message,
            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
        };

        private async Task<List<AiQuotaSnapshotItem>> FetchClaudeAllAsync()
        {
            var accounts = GetProviderAccountsSnapshot("claude");
            if (accounts.Count == 0)
                return new List<AiQuotaSnapshotItem> { await FetchClaudeAsync().ConfigureAwait(false) };
            var tasks = accounts.Select(FetchClaudeAccountAsync).ToArray();
            return (await Task.WhenAll(tasks).ConfigureAwait(false)).ToList();
        }

        private async Task<AiQuotaSnapshotItem> FetchClaudeAccountAsync(AntigravityAccountRecord acct)
        {
            string credRaw;
            lock (StateLock) credRaw = GetSecretLocked(AccountSecretKey("claude", acct.Id));
            if (string.IsNullOrWhiteSpace(credRaw))
                return Unavailable("claude", false, "凭据缺失", acct.Id, acct.Email);

            string? token = null;
            string? refreshToken = null;
            try
            {
                if (credRaw.TrimStart().StartsWith("{"))
                {
                    using var doc = JsonDocument.Parse(credRaw);
                    if (doc.RootElement.TryGetProperty("claudeAiOauth", out var oauth) && oauth.ValueKind == JsonValueKind.Object)
                    {
                        token = TryReadString(oauth, "accessToken") ?? TryReadString(oauth, "access_token");
                        refreshToken = TryReadString(oauth, "refreshToken") ?? TryReadString(oauth, "refresh_token");
                    }
                    token ??= TryReadString(doc.RootElement, "accessToken") ?? TryReadString(doc.RootElement, "access_token");
                    refreshToken ??= TryReadString(doc.RootElement, "refreshToken") ?? TryReadString(doc.RootElement, "refresh_token");
                }
                else
                {
                    token = credRaw.Trim();
                }
            }
            catch { }

            if (string.IsNullOrWhiteSpace(token))
                return Unavailable("claude", false, "凭据无效", acct.Id, acct.Email);

            var res = await FetchClaudeWithTokenAsync(token, acct.Id, acct.Email).ConfigureAwait(false);
            if (!res.Available && !string.IsNullOrWhiteSpace(refreshToken))
            {
                var refreshed = await RefreshClaudeOAuthTokenAsync(refreshToken).ConfigureAwait(false);
                if (refreshed.HasValue)
                {
                    string updatedJson = JsonSerializer.Serialize(new Dictionary<string, object>
                    {
                        ["email"] = acct.Email,
                        ["claudeAiOauth"] = new Dictionary<string, object>
                        {
                            ["accessToken"] = refreshed.Value.AccessToken,
                            ["refreshToken"] = refreshed.Value.RefreshToken ?? refreshToken,
                            ["expiresAt"] = refreshed.Value.ExpiresAtMs,
                            ["email"] = acct.Email
                        }
                    });
                    lock (StateLock)
                    {
                        if (GetProviderAccountListLocked("claude", false)?.Any(a => a.Id == acct.Id) == true)
                            StoreCredentialLocked(AccountSecretKey("claude", acct.Id), updatedJson);
                    }
                    res = await FetchClaudeWithTokenAsync(refreshed.Value.AccessToken, acct.Id, acct.Email).ConfigureAwait(false);
                }
            }
            return res;
        }

        private async Task<(string AccessToken, string? RefreshToken, double ExpiresAtMs)?> RefreshClaudeOAuthTokenAsync(string refreshToken)
        {
            try
            {
                string bodyJson = JsonSerializer.Serialize(new Dictionary<string, string>
                {
                    ["grant_type"] = "refresh_token",
                    ["refresh_token"] = refreshToken,
                    ["client_id"] = ClaudeOAuthClientId
                });
                using var req = new HttpRequestMessage(HttpMethod.Post, "https://console.anthropic.com/v1/oauth/token")
                {
                    Content = new StringContent(bodyJson, Encoding.UTF8, "application/json")
                };
                using var resp = await Http.SendAsync(req).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode) return null;
                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                string? acc = TryReadString(doc.RootElement, "access_token");
                if (string.IsNullOrWhiteSpace(acc)) return null;
                string? refTok = TryReadString(doc.RootElement, "refresh_token");
                double expIn = TryReadDouble(doc.RootElement, "expires_in", out double ei) ? ei : 28800;
                return (acc, refTok, (DateTimeOffset.UtcNow.ToUnixTimeSeconds() + expIn) * 1000.0);
            }
            catch { return null; }
        }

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
            return await FetchClaudeWithTokenAsync(token, null, null).ConfigureAwait(false);
        }

        private async Task<AiQuotaSnapshotItem> FetchClaudeWithTokenAsync(string token, string? accountId, string? accountLabel)
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, "https://api.anthropic.com/api/oauth/usage");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            req.Headers.TryAddWithoutValidation("anthropic-beta", "oauth-2025-04-20");
            req.Headers.TryAddWithoutValidation("User-Agent", "LingYu-Quota/1.0");
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("claude", false, "令牌已过期，请重新授权或打开 claude 续期", accountId, accountLabel);
            if ((int)resp.StatusCode == 429) return Unavailable("claude", false, "请求限流 (HTTP 429)，稍后重试", accountId, accountLabel);
            if (!resp.IsSuccessStatusCode) return Unavailable("claude", false, $"HTTP {(int)resp.StatusCode}", accountId, accountLabel);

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
            if (five == null && seven == null) return Unavailable("claude", false, "暂无窗口数据", accountId, accountLabel);
            return new AiQuotaSnapshotItem
            {
                ProviderId = "claude",
                AccountId = accountId,
                AccountLabel = accountLabel,
                Available = true,
                Primary = five ?? seven,
                Secondary = five != null ? seven : null,
                PlanLabel = "Pro / Max",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<List<AiQuotaSnapshotItem>> FetchCodexAllAsync()
        {
            var accounts = GetProviderAccountsSnapshot("codex");
            if (accounts.Count == 0)
                return new List<AiQuotaSnapshotItem> { await FetchCodexAsync().ConfigureAwait(false) };
            var tasks = accounts.Select(FetchCodexAccountAsync).ToArray();
            return (await Task.WhenAll(tasks).ConfigureAwait(false)).ToList();
        }

        private async Task<AiQuotaSnapshotItem> FetchCodexAccountAsync(AntigravityAccountRecord acct)
        {
            string credRaw;
            lock (StateLock) credRaw = GetSecretLocked(AccountSecretKey("codex", acct.Id));
            if (string.IsNullOrWhiteSpace(credRaw))
                return Unavailable("codex", false, "凭据缺失", acct.Id, acct.Email);

            string? token = null;
            string? refreshToken = null;
            string? idToken = null;
            string? chatgptAccId = null;
            try
            {
                using var doc = JsonDocument.Parse(credRaw);
                var tokens = doc.RootElement.TryGetProperty("tokens", out var tEl) && tEl.ValueKind == JsonValueKind.Object ? tEl : doc.RootElement;
                token = TryReadString(tokens, "access_token") ?? TryReadString(tokens, "accessToken");
                refreshToken = TryReadString(tokens, "refresh_token") ?? TryReadString(tokens, "refreshToken");
                idToken = TryReadString(tokens, "id_token") ?? TryReadString(tokens, "idToken");
                chatgptAccId = TryReadString(tokens, "account_id") ?? TryReadString(tokens, "accountId")
                    ?? ExtractCodexAccountIdFromJwt(idToken) ?? ExtractCodexAccountIdFromJwt(token);
            }
            catch { }

            if (string.IsNullOrWhiteSpace(token))
                return Unavailable("codex", false, "凭据无效", acct.Id, acct.Email);

            var res = await FetchCodexWithTokenAsync(token, chatgptAccId, acct.Id, acct.Email).ConfigureAwait(false);
            if (!res.Available && !string.IsNullOrWhiteSpace(refreshToken))
            {
                var refreshed = await RefreshCodexOAuthTokenAsync(refreshToken).ConfigureAwait(false);
                if (refreshed.HasValue)
                {
                    string? nextIdTok = refreshed.Value.IdToken ?? idToken;
                    string? nextAccId = chatgptAccId ?? ExtractCodexAccountIdFromJwt(nextIdTok) ?? ExtractCodexAccountIdFromJwt(refreshed.Value.AccessToken);
                    var nextTokens = new Dictionary<string, string>
                    {
                        ["access_token"] = refreshed.Value.AccessToken,
                        ["refresh_token"] = refreshed.Value.RefreshToken ?? refreshToken
                    };
                    if (!string.IsNullOrWhiteSpace(nextIdTok)) nextTokens["id_token"] = nextIdTok;
                    if (!string.IsNullOrWhiteSpace(nextAccId)) nextTokens["account_id"] = nextAccId;
                    string updatedJson = JsonSerializer.Serialize(new Dictionary<string, object>
                    {
                        ["auth_mode"] = "chatgpt",
                        ["email"] = acct.Email,
                        ["tokens"] = nextTokens
                    });
                    lock (StateLock)
                    {
                        if (GetProviderAccountListLocked("codex", false)?.Any(a => a.Id == acct.Id) == true)
                            StoreCredentialLocked(AccountSecretKey("codex", acct.Id), updatedJson);
                    }
                    res = await FetchCodexWithTokenAsync(refreshed.Value.AccessToken, nextAccId, acct.Id, acct.Email).ConfigureAwait(false);
                }
            }
            return res;
        }

        private async Task<(string AccessToken, string? RefreshToken, string? IdToken)?> RefreshCodexOAuthTokenAsync(string refreshToken)
        {
            try
            {
                using var form = new FormUrlEncodedContent(new[]
                {
                    new KeyValuePair<string, string>("grant_type", "refresh_token"),
                    new KeyValuePair<string, string>("client_id", CodexOAuthClientId),
                    new KeyValuePair<string, string>("refresh_token", refreshToken)
                });
                using var resp = await Http.PostAsync("https://auth.openai.com/oauth/token", form).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode) return null;
                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                string? acc = TryReadString(doc.RootElement, "access_token");
                if (string.IsNullOrWhiteSpace(acc)) return null;
                return (acc, TryReadString(doc.RootElement, "refresh_token"), TryReadString(doc.RootElement, "id_token"));
            }
            catch { return null; }
        }

        private async Task<AiQuotaSnapshotItem> FetchCodexAsync()
        {
            string codexHome = Environment.GetEnvironmentVariable("CODEX_HOME")
                ?? Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".codex");
            string path = Path.Combine(codexHome, "auth.json");
            if (!File.Exists(path)) return Unavailable("codex", false, "未检测到 Codex 登录");

            string? token = null;
            string? accountId = null;
            string? email = null;
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(path));
                if (doc.RootElement.TryGetProperty("tokens", out var tokens) && tokens.ValueKind == JsonValueKind.Object)
                {
                    token = TryReadString(tokens, "access_token") ?? TryReadString(tokens, "accessToken");
                    accountId = TryReadString(tokens, "account_id") ?? TryReadString(tokens, "accountId");
                    email = ExtractEmailFromJwt(TryReadString(tokens, "id_token")) ?? ExtractEmailFromJwt(token);
                }
            }
            catch { }

            if (string.IsNullOrWhiteSpace(token)) return Unavailable("codex", false, "未检测到 Codex 令牌");
            return await FetchCodexWithTokenAsync(token, accountId, null, email).ConfigureAwait(false);
        }

        private async Task<AiQuotaSnapshotItem> FetchCodexWithTokenAsync(string token, string? chatgptAccountId, string? accountId, string? accountLabel)
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, "https://chatgpt.com/backend-api/wham/usage");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            req.Headers.TryAddWithoutValidation("User-Agent", "codex-cli");
            if (!string.IsNullOrWhiteSpace(chatgptAccountId)) req.Headers.TryAddWithoutValidation("ChatGPT-Account-Id", chatgptAccountId);

            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("codex", false, "登录已过期，请重新授权", accountId, accountLabel);
            if ((int)resp.StatusCode == 429) return Unavailable("codex", false, "请求限流 (HTTP 429)，稍后重试", accountId, accountLabel);
            if (!resp.IsSuccessStatusCode) return Unavailable("codex", false, $"HTTP {(int)resp.StatusCode}", accountId, accountLabel);

            using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!body.RootElement.TryGetProperty("rate_limit", out var rl) || rl.ValueKind != JsonValueKind.Object)
                return Unavailable("codex", false, "暂无窗口数据", accountId, accountLabel);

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

            if (five == null && weekly == null) return Unavailable("codex", false, "暂无窗口数据", accountId, accountLabel);
            return new AiQuotaSnapshotItem
            {
                ProviderId = "codex",
                AccountId = accountId,
                AccountLabel = accountLabel,
                Available = true,
                Primary = five ?? weekly,
                Secondary = five != null ? weekly : null,
                PlanLabel = body.RootElement.TryGetProperty("plan_type", out var pt) ? pt.GetString() : "Codex",
                UpdatedEpoch = now
            };
        }

        // MARK: - Antigravity (Gemini Models ONLY · Multi-Account OAuth + Local Daemon)

        private static (AiQuotaWindowInfo Primary, AiQuotaWindowInfo? Secondary)? ParseAntigravityGeminiSummary(JsonElement groups)
        {
            if (groups.ValueKind != JsonValueKind.Array) return null;
            AiQuotaWindowInfo? fiveHour = null;
            AiQuotaWindowInfo? weekly = null;

            foreach (var g in groups.EnumerateArray())
            {
                string gName = (TryReadString(g, "displayName") ?? TryReadString(g, "name") ?? "").ToLowerInvariant();
                if (gName.Contains("claude") || gName.Contains("gpt") || gName.Contains("3p")) continue;
                if (!g.TryGetProperty("buckets", out var bs) || bs.ValueKind != JsonValueKind.Array) continue;
                bool isGeminiGroup = gName.Contains("gemini");

                foreach (var b in bs.EnumerateArray())
                {
                    string bid = (TryReadString(b, "bucketId") ?? TryReadString(b, "bucket_id") ?? TryReadString(b, "id") ?? "").ToLowerInvariant();
                    if (bid.StartsWith("3p") || bid.Contains("claude") || bid.Contains("gpt")) continue;
                    if (!isGeminiGroup && !bid.StartsWith("gemini")) continue;

                    string winStr = (TryReadString(b, "window") ?? "").ToLowerInvariant();
                    string? resetStr = TryReadString(b, "resetTime") ?? TryReadString(b, "reset_time");
                    double? resetEpoch = ParseIsoEpoch(resetStr);
                    double frac;
                    if (TryReadDouble(b, "remainingFraction", out double f1)) frac = f1;
                    else if (TryReadDouble(b, "remaining_fraction", out double f2)) frac = f2;
                    else frac = (resetEpoch.HasValue && resetEpoch.Value > 0) ? 0.0 : 1.0;

                    double pct = Math.Clamp(frac * 100.0, 0, 100);
                    if (winStr == "5h" || bid.Contains("5h") || bid.Contains("session"))
                        fiveHour = new AiQuotaWindowInfo { Label = "5小时", RemainingPercent = pct, ResetEpoch = resetEpoch };
                    else if (winStr == "weekly" || bid.Contains("week"))
                        weekly = new AiQuotaWindowInfo { Label = "7天", RemainingPercent = pct, ResetEpoch = resetEpoch };
                    else if (fiveHour == null)
                        fiveHour = new AiQuotaWindowInfo { Label = "Gemini", RemainingPercent = pct, ResetEpoch = resetEpoch };
                    else if (weekly == null)
                        weekly = new AiQuotaWindowInfo { Label = "备用", RemainingPercent = pct, ResetEpoch = resetEpoch };
                }
            }

            // Always keep 5h window as primary (outer big ring) and 7d weekly window as secondary (inner ring).
            if (fiveHour != null) return (fiveHour, weekly);
            if (weekly != null) return (weekly, null);
            return null;
        }

        private async Task<List<AiQuotaSnapshotItem>> FetchAntigravityAllAsync()
        {
            var accounts = GetAntigravityAccountsSnapshot();
            if (accounts.Count == 0)
            {
                return new List<AiQuotaSnapshotItem> { await FetchAntigravityLocalAsync().ConfigureAwait(false) };
            }

            var tasks = accounts.Select(FetchAntigravityOAuthAccountAsync).ToArray();
            var list = (await Task.WhenAll(tasks).ConfigureAwait(false)).ToList();

            var configuredEmailById = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            var accountByEmail = new Dictionary<string, AntigravityAccountRecord>(StringComparer.OrdinalIgnoreCase);
            foreach (var acct in accounts)
            {
                string norm = (acct.Email ?? "").Trim().ToLowerInvariant();
                if (!string.IsNullOrEmpty(norm))
                {
                    configuredEmailById[acct.Id] = norm;
                    if (!accountByEmail.ContainsKey(norm))
                        accountByEmail[norm] = acct;
                }
            }

            var localSnap = await FetchAntigravityLocalAsync().ConfigureAwait(false);
            if (localSnap.Available)
            {
                string localEmail = (localSnap.AccountLabel ?? "").Trim().ToLowerInvariant();
                bool MatchesLocalEmail(AiQuotaSnapshotItem x)
                {
                    if (string.IsNullOrEmpty(localEmail)) return false;
                    if (!string.IsNullOrWhiteSpace(x.AccountId) &&
                        configuredEmailById.TryGetValue(x.AccountId!, out var email) &&
                        string.Equals(email, localEmail, StringComparison.OrdinalIgnoreCase))
                        return true;
                    return string.Equals((x.AccountLabel ?? "").Trim(), localEmail, StringComparison.OrdinalIgnoreCase);
                }

                if (!string.IsNullOrEmpty(localEmail))
                {
                    int failedIdx = list.FindIndex(x => !x.Available && MatchesLocalEmail(x));
                    if (failedIdx >= 0)
                    {
                        localSnap.AccountId = list[failedIdx].AccountId;
                        localSnap.AccountLabel = list[failedIdx].AccountLabel ?? localSnap.AccountLabel;
                        list[failedIdx] = localSnap;
                    }
                    else if (!list.Any(MatchesLocalEmail) && accountByEmail.TryGetValue(localEmail, out var configuredAcct))
                    {
                        // Repair a missing configured account under its UUID, never under "local:<email>".
                        localSnap.AccountId = configuredAcct.Id;
                        localSnap.AccountLabel = string.IsNullOrWhiteSpace(configuredAcct.Label) ? localSnap.AccountLabel : configuredAcct.Label.Trim();
                        list.Add(localSnap);
                    }
                }
            }
            return list;
        }

        private async Task<AiQuotaSnapshotItem> FetchAntigravityOAuthAccountAsync(AntigravityAccountRecord acct)
        {
            string credRaw;
            lock (StateLock) credRaw = GetSecretLocked($"antigravity_acct_{acct.Id}");
            if (string.IsNullOrWhiteSpace(credRaw))
                return Unavailable("antigravity", false, "凭据缺失", acct.Id, acct.Email);

            Dictionary<string, JsonElement>? dict;
            try
            {
                dict = JsonSerializer.Deserialize<Dictionary<string, JsonElement>>(credRaw);
            }
            catch
            {
                return Unavailable("antigravity", false, "凭据损坏", acct.Id, acct.Email);
            }
            if (dict == null) return Unavailable("antigravity", false, "凭据损坏", acct.Id, acct.Email);

            string accessToken = GetDictStr(dict, "access_token") ?? GetDictStr(dict, "accessToken") ?? "";
            string refreshToken = GetDictStr(dict, "refresh_token") ?? GetDictStr(dict, "refreshToken") ?? "";
            string clientId = GetDictStr(dict, "client_id") ?? GetDictStr(dict, "clientId") ?? "";
            string clientSecret = GetDictStr(dict, "client_secret") ?? GetDictStr(dict, "clientSecret") ?? "";
            string projectId = GetDictStr(dict, "project_id") ?? GetDictStr(dict, "projectId") ?? "";
            double expiryMs = GetDictDouble(dict, "expiry_date") ?? GetDictDouble(dict, "expiresAt") ?? 0;

            double nowMs = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
            if (string.IsNullOrWhiteSpace(accessToken) || (expiryMs > 0 && expiryMs - nowMs <= 120_000))
            {
                string? refreshed = await RefreshGoogleAccessTokenAsync(clientId, clientSecret, refreshToken).ConfigureAwait(false);
                if (!string.IsNullOrWhiteSpace(refreshed))
                {
                    accessToken = refreshed!;
                }
                else if (string.IsNullOrWhiteSpace(accessToken))
                {
                    return Unavailable("antigravity", false, "登录已过期，请重新导入账号", acct.Id, acct.Email);
                }
            }

            const string ua = "antigravity/hub/2.40.0 windows/amd64";
            if (string.IsNullOrWhiteSpace(projectId))
            {
                try
                {
                    using var lcReq = new HttpRequestMessage(HttpMethod.Post, "https://cloudcode-pa.googleapis.com/v1internal:loadCodeAssist")
                    {
                        Content = new StringContent("{\"metadata\":{\"ideType\":\"ANTIGRAVITY\",\"platform\":\"PLATFORM_UNSPECIFIED\",\"pluginType\":\"GEMINI\"}}", Encoding.UTF8, "application/json")
                    };
                    lcReq.Headers.Authorization = new AuthenticationHeaderValue("Bearer", accessToken);
                    lcReq.Headers.TryAddWithoutValidation("User-Agent", ua);
                    using var lcResp = await Http.SendAsync(lcReq).ConfigureAwait(false);
                    if (lcResp.IsSuccessStatusCode)
                    {
                        using var lcDoc = JsonDocument.Parse(await lcResp.Content.ReadAsStringAsync().ConfigureAwait(false));
                        if (lcDoc.RootElement.TryGetProperty("cloudaicompanionProject", out var pEl))
                        {
                            if (pEl.ValueKind == JsonValueKind.String) projectId = pEl.GetString() ?? "";
                            else if (pEl.ValueKind == JsonValueKind.Object)
                                projectId = TryReadString(pEl, "id") ?? TryReadString(pEl, "projectId") ?? "";
                        }
                    }
                }
                catch { }
            }

            string payload = string.IsNullOrWhiteSpace(projectId) ? "{}" : JsonSerializer.Serialize(new { project = projectId });
            using var req = new HttpRequestMessage(HttpMethod.Post, "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary")
            {
                Content = new StringContent(payload, Encoding.UTF8, "application/json")
            };
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", accessToken);
            req.Headers.TryAddWithoutValidation("User-Agent", ua);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403)
                return Unavailable("antigravity", false, "授权失效，请重新导入", acct.Id, acct.Email);
            if ((int)resp.StatusCode == 429)
                return Unavailable("antigravity", false, "请求限流 (HTTP 429)，稍后重试", acct.Id, acct.Email);

            if (resp.IsSuccessStatusCode)
            {
                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                JsonElement groupsEl = default;
                bool hasGroups = doc.RootElement.TryGetProperty("groups", out groupsEl) ||
                    (doc.RootElement.TryGetProperty("response", out var rEl) && rEl.TryGetProperty("groups", out groupsEl));
                if (hasGroups)
                {
                    var parsed = ParseAntigravityGeminiSummary(groupsEl);
                    if (parsed.HasValue)
                    {
                        return new AiQuotaSnapshotItem
                        {
                            ProviderId = "antigravity",
                            AccountId = acct.Id,
                            AccountLabel = acct.Email,
                            Available = true,
                            Primary = parsed.Value.Primary,
                            Secondary = parsed.Value.Secondary,
                            PlanLabel = "Gemini",
                            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        };
                    }
                }
            }

            return Unavailable("antigravity", false, "未能获取 Gemini 配额", acct.Id, acct.Email);
        }

        private static async Task<string?> RefreshGoogleAccessTokenAsync(string clientId, string clientSecret, string refreshToken)
        {
            if (string.IsNullOrWhiteSpace(clientId) || string.IsNullOrWhiteSpace(clientSecret) || string.IsNullOrWhiteSpace(refreshToken))
                return null;
            try
            {
                using var req = new HttpRequestMessage(HttpMethod.Post, "https://oauth2.googleapis.com/token")
                {
                    Content = new FormUrlEncodedContent(new Dictionary<string, string>
                    {
                        ["client_id"] = clientId,
                        ["client_secret"] = clientSecret,
                        ["refresh_token"] = refreshToken,
                        ["grant_type"] = "refresh_token"
                    })
                };
                using var resp = await Http.SendAsync(req).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode) return null;
                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                return TryReadString(doc.RootElement, "access_token");
            }
            catch { return null; }
        }

        private async Task<AiQuotaSnapshotItem> FetchAntigravityLocalAsync()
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
                        string baseScheme = tls ? "https" : "http";
                        string url = $"{baseScheme}://127.0.0.1:{port}/exa.language_server_pb.LanguageServerService/RetrieveUserQuotaSummary";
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
                        if (!body.RootElement.TryGetProperty("response", out var rEl) ||
                            !rEl.TryGetProperty("groups", out var groups)) continue;

                        var parsed = ParseAntigravityGeminiSummary(groups);
                        if (!parsed.HasValue) continue;

                        // Best-effort GetUserStatus for email
                        string? email = null;
                        try
                        {
                            using var sReq = new HttpRequestMessage(HttpMethod.Post, $"{baseScheme}://127.0.0.1:{port}/exa.language_server_pb.LanguageServerService/GetUserStatus")
                            {
                                Version = new Version(2, 0),
                                VersionPolicy = HttpVersionPolicy.RequestVersionOrLower,
                                Content = new StringContent(payload, Encoding.UTF8, "application/json")
                            };
                            sReq.Headers.TryAddWithoutValidation("Connect-Protocol-Version", "1");
                            sReq.Headers.TryAddWithoutValidation("X-Codeium-Csrf-Token", csrf);
                            using var sResp = await LocalInsecureHttp.SendAsync(sReq).ConfigureAwait(false);
                            if (sResp.IsSuccessStatusCode)
                            {
                                using var sDoc = JsonDocument.Parse(await sResp.Content.ReadAsStringAsync().ConfigureAwait(false));
                                if (sDoc.RootElement.TryGetProperty("userStatus", out var us))
                                    email = TryReadString(us, "email");
                            }
                        }
                        catch { }

                        return new AiQuotaSnapshotItem
                        {
                            ProviderId = "antigravity",
                            AccountId = !string.IsNullOrWhiteSpace(email) ? $"local:{email!.ToLowerInvariant()}" : "local",
                            AccountLabel = email,
                            Available = true,
                            Primary = parsed.Value.Primary,
                            Secondary = parsed.Value.Secondary,
                            PlanLabel = "Gemini",
                            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        };
                    }
                    catch { }
                }
            }

            return Unavailable("antigravity", false, "本地服务未响应");
        }

        // MARK: - Gemini Web App (gemini.google.com/usage)

        private async Task<AiQuotaSnapshotItem> FetchGeminiWebAsync(string manualCookie)
        {
            string cookie = (manualCookie ?? "").Trim();
            if (cookie.StartsWith("Cookie:", StringComparison.OrdinalIgnoreCase))
                cookie = cookie[7..].Trim();
            if (string.IsNullOrWhiteSpace(cookie))
                return Unavailable("gemini_web", false, "请在设置粘贴 gemini.google.com 的 Cookie");

            const string signature = "2/5lDNmBrHIZkSoin7wYb4bP/STTnKMgWgTsrorauoKeg=";
            const string variables = "{\"g1Request\":{\"entrypoints\":[\"GEMINI_USAGE_SETTINGS_UPGRADE_BANNER\"]},\"workspaceRequest\":{\"recommendationsForSurfaceRequests\":[]},\"includeUsageLimits\":true}";
            string sigEnc = Uri.EscapeDataString(signature);
            string varEnc = Uri.EscapeDataString(variables);

            foreach (string prefix in new[] { "", "/u/1", "/u/2", "/u/3" })
            {
                string url = $"https://gemini.google.com{prefix}/_/BardChatUi/graphql/schemas/GEMINI_WEB_GRAPHQL/executeQuery?query_signature={sigEnc}&variables={varEnc}";
                using var req = new HttpRequestMessage(HttpMethod.Get, url);
                req.Headers.TryAddWithoutValidation("Cookie", cookie);
                req.Headers.TryAddWithoutValidation("Referer", "https://gemini.google.com/usage");
                req.Headers.TryAddWithoutValidation("Origin", "https://gemini.google.com");
                req.Headers.TryAddWithoutValidation("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36");

                using var resp = await NoRedirectHttp.SendAsync(req).ConfigureAwait(false);
                int code = (int)resp.StatusCode;
                if (code is >= 300 and <= 399)
                {
                    string loc = (resp.Headers.Location?.ToString() ?? "").ToLowerInvariant();
                    if (loc.Contains("google.com/sorry"))
                        return Unavailable("gemini_web", false, "需在浏览器打开 gemini.google.com/usage 验证");
                    if (loc.Contains("accounts.google.com"))
                        break;
                }
                if (code is 401 or 403) break;
                if (code == 429) return Unavailable("gemini_web", false, "请求频繁，稍后重试");
                if (code != 200) continue;

                string text = (await resp.Content.ReadAsStringAsync().ConfigureAwait(false)).Trim();
                if (text.StartsWith("<")) break;
                if (text.StartsWith(")]}'")) text = text[4..].TrimStart();

                try
                {
                    using var doc = JsonDocument.Parse(text);
                    if (doc.RootElement.ValueKind != JsonValueKind.Array) continue;

                    JsonElement? usageEl = null;
                    bool sawNullViewer = false;
                    foreach (var entry in doc.RootElement.EnumerateArray())
                    {
                        if (!entry.TryGetProperty("data", out var dataEl) || dataEl.ValueKind != JsonValueKind.Object) continue;
                        if (!dataEl.TryGetProperty("viewer", out var viewerEl)) continue;
                        if (viewerEl.ValueKind == JsonValueKind.Null) { sawNullViewer = true; continue; }
                        if (viewerEl.ValueKind != JsonValueKind.Object) continue;

                        if (viewerEl.TryGetProperty("if_can_see_usage_limits", out var limEl) &&
                            limEl.ValueKind == JsonValueKind.Object &&
                            limEl.TryGetProperty("rpcs", out var rpcs1) &&
                            rpcs1.TryGetProperty("getUsageInfo", out var info1) &&
                            info1.ValueKind == JsonValueKind.Object)
                        {
                            usageEl = info1;
                            break;
                        }
                        if (viewerEl.TryGetProperty("rpcs", out var rpcs2) &&
                            rpcs2.TryGetProperty("getUsageInfo", out var info2) &&
                            info2.ValueKind == JsonValueKind.Object)
                        {
                            usageEl = info2;
                            break;
                        }
                    }

                    if (usageEl.HasValue &&
                        usageEl.Value.TryGetProperty("pools", out var poolsEl) &&
                        poolsEl.ValueKind == JsonValueKind.Array)
                    {
                        AiQuotaWindowInfo? five = null;
                        AiQuotaWindowInfo? weekly = null;

                        foreach (var pool in poolsEl.EnumerateArray())
                        {
                            string pType = TryReadString(pool, "poolType") ?? "";
                            if (!TryReadDouble(pool, "percentageUsed", out double usedFrac) || usedFrac < 0) continue;
                            double remPct = Math.Clamp((1.0 - usedFrac) * 100.0, 0, 100);
                            double? resetEpoch = null;
                            if (pool.TryGetProperty("gxu", out var gxuEl) && gxuEl.ValueKind == JsonValueKind.Object)
                                resetEpoch = ParseIsoEpoch(TryReadString(gxuEl, "windowRefreshesAt"));

                            if (pType == "GXU_FIVE_HOURLY")
                                five = new AiQuotaWindowInfo { Label = "5小时", RemainingPercent = remPct, ResetEpoch = resetEpoch };
                            else if (pType == "GXU_WEEKLY")
                                weekly = new AiQuotaWindowInfo { Label = "7天", RemainingPercent = remPct, ResetEpoch = resetEpoch };
                        }

                        if (five != null || weekly != null)
                        {
                            string tier = TryReadString(usageEl.Value, "subscriptionTier") ?? "";
                            string plan = tier == "TIER1" ? "Pro" : (tier == "TIER2" ? "Ultra" : "网页端");
                            return new AiQuotaSnapshotItem
                            {
                                ProviderId = "gemini_web",
                                Available = true,
                                Primary = five ?? weekly,
                                Secondary = five != null ? weekly : null,
                                PlanLabel = plan,
                                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                            };
                        }
                    }

                    if (sawNullViewer) break;
                }
                catch { }
            }

            return Unavailable("gemini_web", false, "Cookie 已失效或未开通 Gemini 额度页");
        }

        private async Task<List<AiQuotaSnapshotItem>> FetchGeminiCliAllAsync()
        {
            var accounts = GetProviderAccountsSnapshot("gemini");
            if (accounts.Count == 0)
                return new List<AiQuotaSnapshotItem> { await FetchGeminiCliAsync().ConfigureAwait(false) };
            var tasks = accounts.Select(FetchGeminiCliAccountAsync).ToArray();
            return (await Task.WhenAll(tasks).ConfigureAwait(false)).ToList();
        }

        private async Task<AiQuotaSnapshotItem> FetchGeminiCliAccountAsync(AntigravityAccountRecord acct)
        {
            string credRaw;
            lock (StateLock) credRaw = GetSecretLocked(AccountSecretKey("gemini", acct.Id));
            if (string.IsNullOrWhiteSpace(credRaw))
                return Unavailable("gemini", false, "凭据缺失", acct.Id, acct.Email);

            string? token = null;
            string? refreshToken = null;
            string? clientId = null;
            string? clientSecret = null;
            try
            {
                using var doc = JsonDocument.Parse(credRaw);
                token = TryReadString(doc.RootElement, "access_token") ?? TryReadString(doc.RootElement, "accessToken");
                refreshToken = TryReadString(doc.RootElement, "refresh_token") ?? TryReadString(doc.RootElement, "refreshToken");
                clientId = TryReadString(doc.RootElement, "client_id") ?? TryReadString(doc.RootElement, "clientId");
                clientSecret = TryReadString(doc.RootElement, "client_secret") ?? TryReadString(doc.RootElement, "clientSecret");
            }
            catch { }

            if (string.IsNullOrWhiteSpace(token) && string.IsNullOrWhiteSpace(refreshToken))
                return Unavailable("gemini", false, "凭据无效", acct.Id, acct.Email);

            AiQuotaSnapshotItem res = !string.IsNullOrWhiteSpace(token)
                ? await FetchGeminiCliWithTokenAsync(token, acct.Id, acct.Email).ConfigureAwait(false)
                : Unavailable("gemini", false, "令牌已过期", acct.Id, acct.Email);

            if (!res.Available && !string.IsNullOrWhiteSpace(refreshToken) && !string.IsNullOrWhiteSpace(clientId) && !string.IsNullOrWhiteSpace(clientSecret))
            {
                try
                {
                    using var form = new FormUrlEncodedContent(new[]
                    {
                        new KeyValuePair<string, string>("client_id", clientId),
                        new KeyValuePair<string, string>("client_secret", clientSecret),
                        new KeyValuePair<string, string>("refresh_token", refreshToken),
                        new KeyValuePair<string, string>("grant_type", "refresh_token")
                    });
                    using var resp = await Http.PostAsync("https://oauth2.googleapis.com/token", form).ConfigureAwait(false);
                    if (resp.IsSuccessStatusCode)
                    {
                        using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                        string? newAccess = TryReadString(doc.RootElement, "access_token");
                        if (!string.IsNullOrWhiteSpace(newAccess))
                        {
                            double expIn = TryReadDouble(doc.RootElement, "expires_in", out double ei) ? ei : 3600;
                            string updatedJson = JsonSerializer.Serialize(new Dictionary<string, object>
                            {
                                ["access_token"] = newAccess,
                                ["refresh_token"] = refreshToken,
                                ["client_id"] = clientId,
                                ["client_secret"] = clientSecret,
                                ["expiry_date"] = (DateTimeOffset.UtcNow.ToUnixTimeSeconds() + expIn) * 1000.0,
                                ["email"] = acct.Email
                            });
                            lock (StateLock)
                            {
                                if (GetProviderAccountListLocked("gemini", false)?.Any(a => a.Id == acct.Id) == true)
                            StoreCredentialLocked(AccountSecretKey("gemini", acct.Id), updatedJson);
                            }
                            res = await FetchGeminiCliWithTokenAsync(newAccess, acct.Id, acct.Email).ConfigureAwait(false);
                        }
                    }
                }
                catch { }
            }
            return res;
        }

        private async Task<AiQuotaSnapshotItem> FetchGeminiCliAsync()
        {
            string path = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".gemini", "oauth_creds.json");
            if (!File.Exists(path)) return Unavailable("gemini", false, "未检测到 Gemini CLI 登录");

            string? token = null;
            string? email = null;
            try
            {
                using var doc = JsonDocument.Parse(File.ReadAllText(path));
                if (doc.RootElement.TryGetProperty("access_token", out var t)) token = t.GetString();
                email = TryReadString(doc.RootElement, "email") ?? ExtractEmailFromJwt(TryReadString(doc.RootElement, "id_token"));
            }
            catch { }
            if (string.IsNullOrWhiteSpace(token)) return Unavailable("gemini", false, "未检测到 Gemini 凭据");
            return await FetchGeminiCliWithTokenAsync(token, null, email).ConfigureAwait(false);
        }

        private async Task<AiQuotaSnapshotItem> FetchGeminiCliWithTokenAsync(string token, string? accountId, string? accountLabel)
        {
            using var req = new HttpRequestMessage(HttpMethod.Post, "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")
            {
                Content = new StringContent("{}", Encoding.UTF8, "application/json")
            };
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", token);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("gemini", false, "令牌已过期，运行 gemini 续期", accountId, accountLabel);
            if ((int)resp.StatusCode == 429) return Unavailable("gemini", false, "请求限流 (HTTP 429)，稍后重试", accountId, accountLabel);
            if (!resp.IsSuccessStatusCode) return Unavailable("gemini", false, $"HTTP {(int)resp.StatusCode}", accountId, accountLabel);

            using var body = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!body.RootElement.TryGetProperty("buckets", out var bs) || bs.ValueKind != JsonValueKind.Array)
                return Unavailable("gemini", false, "暂无配额数据", accountId, accountLabel);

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
            if (count == 0) return Unavailable("gemini", false, "暂无配额数据", accountId, accountLabel);

            return new AiQuotaSnapshotItem
            {
                ProviderId = "gemini",
                AccountId = accountId,
                AccountLabel = accountLabel,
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

        private static string ProtectDpapi(string value) => UserSecrets.ProtectDpapi(value);
        private static string UnprotectDpapi(string value) => UserSecrets.UnprotectDpapi(value);

        // MARK: - Helpers & Persistence

        private static string? TryReadString(JsonElement el, string prop)
        {
            if (el.ValueKind == JsonValueKind.Object &&
                el.TryGetProperty(prop, out var p) &&
                p.ValueKind == JsonValueKind.String)
                return p.GetString();
            return null;
        }

        private static string? GetDictStr(Dictionary<string, JsonElement> dict, string key) =>
            dict.TryGetValue(key, out var el) && el.ValueKind == JsonValueKind.String ? el.GetString() : null;

        private static double? GetDictDouble(Dictionary<string, JsonElement> dict, string key)
        {
            if (!dict.TryGetValue(key, out var el)) return null;
            if (el.ValueKind == JsonValueKind.Number && el.TryGetDouble(out double d)) return d;
            return null;
        }

        private static string? ExtractEmailFromJwt(string? jwt)
        {
            if (string.IsNullOrWhiteSpace(jwt)) return null;
            var parts = jwt.Split('.');
            if (parts.Length < 2) return null;
            try
            {
                string payload = parts[1].Replace('-', '+').Replace('_', '/');
                int rem = payload.Length % 4;
                if (rem > 0) payload += new string('=', 4 - rem);
                byte[] bytes = Convert.FromBase64String(payload);
                using var doc = JsonDocument.Parse(bytes);
                string? direct = TryReadString(doc.RootElement, "email");
                if (!string.IsNullOrWhiteSpace(direct)) return direct;
                if (doc.RootElement.TryGetProperty("https://api.openai.com/profile", out var prof) && prof.ValueKind == JsonValueKind.Object)
                    return TryReadString(prof, "email");
                return null;
            }
            catch { return null; }
        }

        private static string? ExtractCodexAccountIdFromJwt(string? jwt)
        {
            if (string.IsNullOrWhiteSpace(jwt)) return null;
            var parts = jwt.Split('.');
            if (parts.Length < 2) return null;
            try
            {
                string payload = parts[1].Replace('-', '+').Replace('_', '/');
                int rem = payload.Length % 4;
                if (rem > 0) payload += new string('=', 4 - rem);
                byte[] bytes = Convert.FromBase64String(payload);
                using var doc = JsonDocument.Parse(bytes);
                if (doc.RootElement.TryGetProperty("https://api.openai.com/auth", out var auth) && auth.ValueKind == JsonValueKind.Object)
                    return TryReadString(auth, "chatgpt_account_id");
                return null;
            }
            catch { return null; }
        }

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
                    var item = new AiQuotaProviderConfig
                    {
                        ProviderId = meta.ProviderId,
                        Enabled = !meta.RequiresApiKey,
                        Region = "cn",
                        BudgetReference = meta.DefaultBudgetReference
                    };
                    if (meta.ProviderId == "gemini_web")
                    {
                        int agIdx = loaded.FindIndex(x => string.Equals(x.ProviderId, "antigravity", StringComparison.OrdinalIgnoreCase));
                        if (agIdx >= 0) loaded.Insert(agIdx + 1, item);
                        else loaded.Add(item);
                    }
                    else
                    {
                        loaded.Add(item);
                    }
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

        private void LoadAntigravityAccountsFromDisk()
        {
            try
            {
                if (!File.Exists(AccountsPath)) return;
                var list = JsonSerializer.Deserialize<List<AntigravityAccountRecord>>(File.ReadAllText(AccountsPath));
                if (list == null) return;
                lock (StateLock)
                {
                    _antigravityAccounts.Clear();
                    _antigravityAccounts.AddRange(list);
                }
            }
            catch { }
        }

        private void SaveAntigravityAccountsToDiskLocked()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                File.WriteAllText(AccountsPath, JsonSerializer.Serialize(_antigravityAccounts, JsonOpts));
            }
            catch { }
        }

        private void LoadProviderAccountsFromDisk()
        {
            try
            {
                if (!File.Exists(ProviderAccountsPath)) return;
                var map = JsonSerializer.Deserialize<Dictionary<string, List<AntigravityAccountRecord>>>(File.ReadAllText(ProviderAccountsPath));
                if (map == null) return;
                lock (StateLock)
                {
                    _providerAccounts.Clear();
                    foreach (var (k, v) in map)
                    {
                        if (v != null) _providerAccounts[k] = v;
                    }
                }
            }
            catch { }
        }

        private void SaveProviderAccountsToDiskLocked()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                File.WriteAllText(ProviderAccountsPath, JsonSerializer.Serialize(_providerAccounts, JsonOpts));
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

        private bool StoreCredentialLocked(string key, string value)
        {
            string encrypted = ProtectDpapi(value);
            if (string.IsNullOrEmpty(encrypted)) return false;
            _encryptedKeys.TryGetValue(key, out var previous);
            _encryptedKeys[key] = encrypted;
            if (SaveSecretsToDiskLocked()) return true;
            if (previous == null) _encryptedKeys.Remove(key); else _encryptedKeys[key] = previous;
            return false;
        }

        private bool SaveSecretsToDiskLocked()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                var pending = SecretsPath + ".tmp";
                File.WriteAllText(pending, JsonSerializer.Serialize(_encryptedKeys, JsonOpts));
                File.Move(pending, SecretsPath, true);
                return true;
            }
            catch { return false; }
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
                    var seenKeys = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                    _snapshots.Clear();
                    foreach (var snap in dto.Results.OrderByDescending(x => x.UpdatedEpoch))
                    {
                        var acctList = GetProviderAccountListLocked(snap.ProviderId, createIfMissing: false);
                        if (acctList != null && acctList.Count > 0 &&
                            (string.IsNullOrWhiteSpace(snap.AccountId) ||
                             !acctList.Any(a => string.Equals(a.Id, snap.AccountId, StringComparison.OrdinalIgnoreCase))))
                        {
                            continue;
                        }
                        if (seenKeys.Add(snap.SnapshotKey))
                            _snapshots.Add(snap);
                    }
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

        // MARK: - Phase 2 Providers (7 New Providers)

        private async Task<AiQuotaSnapshotItem> FetchMiniMaxAsync(string key, string region)
        {
            if (string.IsNullOrWhiteSpace(key)) key = Environment.GetEnvironmentVariable("MINIMAX_API_KEY") ?? "";
            if (string.IsNullOrWhiteSpace(key)) return Unavailable("minimax", false, "请填写 MiniMax API Key");

            bool isGlobal = string.Equals(region, "global", StringComparison.OrdinalIgnoreCase);
            string host = isGlobal ? "https://api.minimax.io" : "https://api.minimaxi.com";
            string[] endpoints = { $"{host}/v1/api/openplatform/coding_plan/remains", $"{host}/v1/token_plan/remains" };

            int lastStatus = 0;
            foreach (string ep in endpoints)
            {
                try
                {
                    using var req = new HttpRequestMessage(HttpMethod.Get, ep);
                    req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
                    req.Headers.Accept.Add(new MediaTypeWithQualityHeaderValue("application/json"));
                    using var resp = await Http.SendAsync(req).ConfigureAwait(false);
                    lastStatus = (int)resp.StatusCode;
                    if (!resp.IsSuccessStatusCode) continue;

                    using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                    var root = doc.RootElement;
                    var payload = root.TryGetProperty("data", out var dEl) && dEl.ValueKind == JsonValueKind.Object ? dEl : root;
                    if (!payload.TryGetProperty("model_remains", out var remains) || remains.ValueKind != JsonValueKind.Array) continue;

                    AiQuotaWindowInfo? fiveHour = null;
                    AiQuotaWindowInfo? weekly = null;
                    foreach (var row in remains.EnumerateArray())
                    {
                        if (TryReadDouble(row, "current_interval_total_count", out double tot) && tot > 0 &&
                            TryReadDouble(row, "current_interval_usage_count", out double rem) && rem >= 0)
                        {
                            double pct = Math.Clamp(rem / tot * 100.0, 0, 100);
                            double? reset = TryReadDouble(row, "remains_time", out double ms) && ms > 0
                                ? DateTimeOffset.UtcNow.ToUnixTimeSeconds() + ms / 1000.0 : null;
                            if (fiveHour == null || pct < fiveHour.RemainingPercent)
                                fiveHour = new AiQuotaWindowInfo { Label = "5小时", RemainingPercent = pct, ResetEpoch = reset };
                        }
                        if (TryReadDouble(row, "current_weekly_total_count", out double wTot) && wTot > 0 &&
                            TryReadDouble(row, "current_weekly_usage_count", out double wRem) && wRem >= 0)
                        {
                            double pct = Math.Clamp(wRem / wTot * 100.0, 0, 100);
                            double? reset = TryReadDouble(row, "weekly_remains_time", out double ms) && ms > 0
                                ? DateTimeOffset.UtcNow.ToUnixTimeSeconds() + ms / 1000.0 : null;
                            if (weekly == null || pct < weekly.RemainingPercent)
                                weekly = new AiQuotaWindowInfo { Label = "7天", RemainingPercent = pct, ResetEpoch = reset };
                        }
                    }

                    if (fiveHour != null || weekly != null)
                    {
                        return new AiQuotaSnapshotItem
                        {
                            ProviderId = "minimax",
                            Available = true,
                            Primary = fiveHour ?? weekly,
                            Secondary = fiveHour != null ? weekly : null,
                            PlanLabel = isGlobal ? "MiniMax Global" : "MiniMax 国内",
                            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        };
                    }
                }
                catch { }
            }

            if (lastStatus is 401 or 403) return Unavailable("minimax", false, "API Key 无效或无 Coding Plan 权限");
            return Unavailable("minimax", false, lastStatus > 0 ? $"HTTP {lastStatus}" : "网络请求失败");
        }

        private async Task<AiQuotaSnapshotItem> FetchQwenAsync(string key, string region)
        {
            if (string.IsNullOrWhiteSpace(key)) key = Environment.GetEnvironmentVariable("DASHSCOPE_API_KEY") ?? "";
            bool isCli = false;
            if (string.IsNullOrWhiteSpace(key))
            {
                try
                {
                    string cliPath = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".qwen", "oauth_creds.json");
                    if (File.Exists(cliPath))
                    {
                        using var doc = JsonDocument.Parse(File.ReadAllText(cliPath));
                        key = TryReadString(doc.RootElement, "access_token") ?? TryReadString(doc.RootElement, "accessToken") ?? "";
                        isCli = !string.IsNullOrWhiteSpace(key);
                    }
                }
                catch { }
            }
            if (string.IsNullOrWhiteSpace(key)) return Unavailable("qwen", false, "请填写阿里云百炼 API Key 或登录 Qwen CLI");

            bool isGlobal = string.Equals(region, "global", StringComparison.OrdinalIgnoreCase);
            string host = isGlobal ? "https://dashscope-intl.aliyuncs.com" : "https://dashscope.aliyuncs.com";
            using var req = new HttpRequestMessage(HttpMethod.Get, $"{host}/compatible-mode/v1/models");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("qwen", false, "API Key 无效或已过期");
            if (!resp.IsSuccessStatusCode) return Unavailable("qwen", false, $"HTTP {(int)resp.StatusCode}");

            int count = 0;
            try
            {
                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                if (doc.RootElement.TryGetProperty("data", out var arr) && arr.ValueKind == JsonValueKind.Array)
                    count = arr.GetArrayLength();
            }
            catch { }

            string hint = isCli ? "Qwen CLI 已授权" : (count > 0 ? $"百炼可用 ({count}模型)" : "百炼 Key 有效");
            return new AiQuotaSnapshotItem
            {
                ProviderId = "qwen",
                Available = true,
                Primary = new AiQuotaWindowInfo { Label = "可用", RemainingPercent = 100, ResetText = hint },
                PlanLabel = isGlobal ? "百炼国际" : "阿里云百炼",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchSiliconFlowAsync(string key, string region, double budgetRef)
        {
            if (string.IsNullOrWhiteSpace(key)) key = Environment.GetEnvironmentVariable("SILICONFLOW_API_KEY") ?? "";
            if (string.IsNullOrWhiteSpace(key)) return Unavailable("siliconflow", true, "请填写硅基流动 API Key");

            bool isGlobal = string.Equals(region, "global", StringComparison.OrdinalIgnoreCase);
            string host = isGlobal ? "https://api.siliconflow.com" : "https://api.siliconflow.cn";
            using var req = new HttpRequestMessage(HttpMethod.Get, $"{host}/v1/user/info");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("siliconflow", true, "API Key 无效");
            if (!resp.IsSuccessStatusCode) return Unavailable("siliconflow", true, $"HTTP {(int)resp.StatusCode}");

            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            if (!doc.RootElement.TryGetProperty("data", out var d)) return Unavailable("siliconflow", true, "响应格式异常");

            double charge = TryReadDouble(d, "chargeBalance", out double c) ? c : 0;
            double gift = TryReadDouble(d, "balance", out double g) ? g : 0;
            double total = TryReadDouble(d, "totalBalance", out double t) ? t : (charge + gift);
            double refVal = Math.Max(1.0, budgetRef);
            double pct = Math.Clamp(total / refVal * 100.0, 0, 100);
            string sym = isGlobal ? "$" : "¥";
            string detail = gift > 0.005 ? $"充值 {sym}{charge:0.0} · 赠 {sym}{gift:0.0}" : "余额可用";

            return new AiQuotaSnapshotItem
            {
                ProviderId = "siliconflow",
                AccountLabel = TryReadString(d, "email") ?? TryReadString(d, "name"),
                Available = true,
                IsBalanceBased = true,
                Primary = new AiQuotaWindowInfo { Label = "余额", RemainingPercent = pct, ResetText = detail },
                BalanceAmount = total,
                BalanceCurrency = isGlobal ? "USD" : "CNY",
                BalanceTotalReference = refVal,
                PlanLabel = isGlobal ? "SiliconFlow Global" : "硅基流动",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchDoubaoAsync(string key, double budgetRef)
        {
            if (string.IsNullOrWhiteSpace(key)) key = Environment.GetEnvironmentVariable("ARK_API_KEY") ?? "";
            if (string.IsNullOrWhiteSpace(key)) return Unavailable("doubao", false, "请填写火山方舟 ARK API Key");

            using var req = new HttpRequestMessage(HttpMethod.Get, "https://ark.cn-beijing.volces.com/api/v3/models");
            req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("doubao", false, "ARK API Key 无效");
            if (!resp.IsSuccessStatusCode) return Unavailable("doubao", false, $"HTTP {(int)resp.StatusCode}");

            int count = 0;
            try
            {
                using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
                if (doc.RootElement.TryGetProperty("data", out var arr) && arr.ValueKind == JsonValueKind.Array)
                    count = arr.GetArrayLength();
            }
            catch { }

            return new AiQuotaSnapshotItem
            {
                ProviderId = "doubao",
                Available = true,
                Primary = new AiQuotaWindowInfo { Label = "可用", RemainingPercent = 100, ResetText = count > 0 ? $"方舟可用 ({count}模型)" : "方舟 Key 有效" },
                BalanceTotalReference = Math.Max(1, budgetRef),
                PlanLabel = "火山方舟",
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private static string ResolveLocalCopilotToken()
        {
            string token = Environment.GetEnvironmentVariable("COPILOT_API_TOKEN") ?? "";
            if (!string.IsNullOrEmpty(token)) return token;
            string[] paths =
            {
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "github-copilot", "apps.json"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "github-copilot", "hosts.json"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config", "github-copilot", "apps.json"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".config", "github-copilot", "hosts.json")
            };
            foreach (string p in paths)
            {
                if (!File.Exists(p)) continue;
                try
                {
                    using var doc = JsonDocument.Parse(File.ReadAllText(p));
                    foreach (var prop in doc.RootElement.EnumerateObject())
                    {
                        if (prop.Value.ValueKind == JsonValueKind.Object)
                        {
                            string? tok = TryReadString(prop.Value, "oauth_token");
                            if (!string.IsNullOrWhiteSpace(tok)) return tok;
                        }
                    }
                }
                catch { }
            }
            return "";
        }

        private async Task<List<AiQuotaSnapshotItem>> FetchCopilotAllAsync(string manualKey)
        {
            var accounts = GetProviderAccountsSnapshot("copilot");
            if (accounts.Count == 0)
                return new List<AiQuotaSnapshotItem> { await FetchCopilotAsync(manualKey).ConfigureAwait(false) };

            var tasks = accounts.Select(async acct =>
            {
                string raw;
                lock (StateLock) raw = GetSecretLocked(AccountSecretKey("copilot", acct.Id));
                string tok = (raw ?? "").Trim();
                if (tok.StartsWith("{"))
                {
                    try
                    {
                        using var d = JsonDocument.Parse(tok);
                        tok = TryReadString(d.RootElement, "token") ?? TryReadString(d.RootElement, "oauth_token") ?? tok;
                    }
                    catch { }
                }
                return await FetchCopilotAsync(tok, acct.Id, acct.Email).ConfigureAwait(false);
            }).ToArray();
            return (await Task.WhenAll(tasks).ConfigureAwait(false)).ToList();
        }

        private async Task<AiQuotaSnapshotItem> FetchCopilotAsync(string manualKey, string? accountId = null, string? accountLabel = null)
        {
            string token = (manualKey ?? "").Trim();
            if (string.IsNullOrEmpty(token) && accountId == null) token = ResolveLocalCopilotToken();
            if (string.IsNullOrEmpty(token)) return Unavailable("copilot", false, "未检测到本机 Copilot 令牌", accountId, accountLabel);

            using var req = new HttpRequestMessage(HttpMethod.Get, "https://api.github.com/copilot_internal/user");
            req.Headers.TryAddWithoutValidation("Authorization", $"token {token}");
            req.Headers.TryAddWithoutValidation("Accept", "application/json");
            req.Headers.TryAddWithoutValidation("Editor-Version", "vscode/1.96.2");
            req.Headers.TryAddWithoutValidation("Editor-Plugin-Version", "copilot-chat/0.26.7");
            req.Headers.TryAddWithoutValidation("User-Agent", "GitHubCopilotChat/0.26.7");
            req.Headers.TryAddWithoutValidation("X-Github-Api-Version", "2025-04-01");
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("copilot", false, "Copilot 令牌无效或无订阅", accountId, accountLabel);
            if (!resp.IsSuccessStatusCode) return Unavailable("copilot", false, $"HTTP {(int)resp.StatusCode}", accountId, accountLabel);

            using var doc2 = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            var json = doc2.RootElement;
            string plan = TryReadString(json, "copilot_plan") ?? "Copilot";
            double? resetEpoch = ParseIsoEpoch(TryReadString(json, "quota_reset_date_utc") ?? TryReadString(json, "quota_reset_date"));

            AiQuotaWindowInfo? primary = null;
            AiQuotaWindowInfo? secondary = null;
            if (json.TryGetProperty("quota_snapshots", out var snaps) && snaps.ValueKind == JsonValueKind.Object)
            {
                if (snaps.TryGetProperty("premium_interactions", out var prem) && prem.ValueKind == JsonValueKind.Object)
                {
                    if (prem.TryGetProperty("unlimited", out var u) && u.ValueKind == JsonValueKind.True)
                        primary = new AiQuotaWindowInfo { Label = "高级", RemainingPercent = 100, ResetEpoch = resetEpoch, ResetText = "无限制" };
                    else if (TryReadDouble(prem, "percent_remaining", out double rem))
                        primary = new AiQuotaWindowInfo { Label = "高级", RemainingPercent = Math.Clamp(rem, 0, 100), ResetEpoch = resetEpoch };
                }
                if (snaps.TryGetProperty("chat", out var ch) && ch.ValueKind == JsonValueKind.Object)
                {
                    if (TryReadDouble(ch, "percent_remaining", out double rem))
                    {
                        var w = new AiQuotaWindowInfo { Label = "Chat", RemainingPercent = Math.Clamp(rem, 0, 100), ResetEpoch = resetEpoch };
                        if (primary == null) primary = w; else secondary = w;
                    }
                }
            }
            if (primary == null) return Unavailable("copilot", false, "未返回配额信息", accountId, accountLabel);

            return new AiQuotaSnapshotItem
            {
                ProviderId = "copilot",
                AccountId = accountId,
                AccountLabel = accountLabel ?? TryReadString(json, "login"),
                Available = true,
                Primary = primary,
                Secondary = secondary,
                PlanLabel = plan,
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<List<AiQuotaSnapshotItem>> FetchCursorAllAsync(string manualCookie)
        {
            var accounts = GetProviderAccountsSnapshot("cursor");
            if (accounts.Count == 0)
                return new List<AiQuotaSnapshotItem> { await FetchCursorAsync(manualCookie).ConfigureAwait(false) };

            var tasks = accounts.Select(async acct =>
            {
                string raw;
                lock (StateLock) raw = GetSecretLocked(AccountSecretKey("cursor", acct.Id));
                string cookie = (raw ?? "").Trim();
                if (cookie.StartsWith("{"))
                {
                    try
                    {
                        using var d = JsonDocument.Parse(cookie);
                        cookie = TryReadString(d.RootElement, "cookie") ?? cookie;
                    }
                    catch { }
                }
                return await FetchCursorAsync(cookie, acct.Id, acct.Email).ConfigureAwait(false);
            }).ToArray();
            return (await Task.WhenAll(tasks).ConfigureAwait(false)).ToList();
        }

        private async Task<AiQuotaSnapshotItem> FetchCursorAsync(string manualCookie, string? accountId = null, string? accountLabel = null)
        {
            string raw = (manualCookie ?? "").Trim();
            if (string.IsNullOrEmpty(raw)) return Unavailable("cursor", false, "请粘贴 Cursor Cookie", accountId, accountLabel);
            string cookie = raw.StartsWith("cookie:", StringComparison.OrdinalIgnoreCase) ? raw[7..].Trim() : raw;
            if (!cookie.Contains('=')) cookie = $"WorkosCursorSessionToken={cookie}";

            using var req = new HttpRequestMessage(HttpMethod.Get, "https://cursor.com/api/usage-summary");
            req.Headers.TryAddWithoutValidation("Cookie", cookie);
            req.Headers.TryAddWithoutValidation("Accept", "application/json");
            req.Headers.TryAddWithoutValidation("Referer", "https://cursor.com/dashboard?tab=usage");
            using var resp = await Http.SendAsync(req).ConfigureAwait(false);
            if ((int)resp.StatusCode is 401 or 403) return Unavailable("cursor", false, "Cursor 会话已过期", accountId, accountLabel);
            if (!resp.IsSuccessStatusCode) return Unavailable("cursor", false, $"HTTP {(int)resp.StatusCode}", accountId, accountLabel);

            using var doc = JsonDocument.Parse(await resp.Content.ReadAsStringAsync().ConfigureAwait(false));
            var json = doc.RootElement;
            string plan = TryReadString(json, "membershipType") ?? "Cursor";
            double? resetEpoch = ParseIsoEpoch(TryReadString(json, "billingCycleEnd"));
            double? usedPct = null;
            if (json.TryGetProperty("individualUsage", out var ind) && ind.TryGetProperty("plan", out var pObj))
            {
                if (TryReadDouble(pObj, "totalPercentUsed", out double tp)) usedPct = tp;
                else if (TryReadDouble(pObj, "used", out double u) && TryReadDouble(pObj, "limit", out double lim) && lim > 0)
                    usedPct = u / lim * 100.0;
            }
            if (!usedPct.HasValue) return Unavailable("cursor", false, "未解析到套餐配额", accountId, accountLabel);

            return new AiQuotaSnapshotItem
            {
                ProviderId = "cursor",
                AccountId = accountId,
                AccountLabel = accountLabel,
                Available = true,
                Primary = new AiQuotaWindowInfo { Label = "月度", RemainingPercent = Math.Clamp(100.0 - usedPct.Value, 0, 100), ResetEpoch = resetEpoch },
                PlanLabel = plan,
                UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private async Task<AiQuotaSnapshotItem> FetchCustomRelayAsync(string key, string? baseUrl, double budgetRef)
        {
            string rawBase = (baseUrl ?? "").Trim();
            if (string.IsNullOrEmpty(rawBase)) return Unavailable("custom_relay", true, "请填写中转站 Base URL");
            if (string.IsNullOrWhiteSpace(key)) return Unavailable("custom_relay", true, "请填写中转站 API Key");

            string cleanBase = rawBase.TrimEnd('/');
            if (cleanBase.EndsWith("/v1", StringComparison.OrdinalIgnoreCase)) cleanBase = cleanBase[..^3];
            if (!cleanBase.StartsWith("http://", StringComparison.OrdinalIgnoreCase) &&
                !cleanBase.StartsWith("https://", StringComparison.OrdinalIgnoreCase))
                cleanBase = "https://" + cleanBase;

            string hostLabel = Uri.TryCreate(cleanBase, UriKind.Absolute, out var uObj) ? uObj.Host : "中转站";

            // 1. Standard billing subscription + usage
            try
            {
                using var subReq = new HttpRequestMessage(HttpMethod.Get, $"{cleanBase}/v1/dashboard/billing/subscription");
                subReq.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
                using var subResp = await Http.SendAsync(subReq).ConfigureAwait(false);
                if (subResp.IsSuccessStatusCode)
                {
                    using var doc = JsonDocument.Parse(await subResp.Content.ReadAsStringAsync().ConfigureAwait(false));
                    if (TryReadDouble(doc.RootElement, "hard_limit_usd", out double hardLimit) ||
                        TryReadDouble(doc.RootElement, "system_hard_limit_usd", out hardLimit))
                    {
                        double usedUsd = 0;
                        try
                        {
                            string start = DateTime.UtcNow.AddDays(-99).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                            string end = DateTime.UtcNow.AddDays(1).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                            using var uReq = new HttpRequestMessage(HttpMethod.Get, $"{cleanBase}/v1/dashboard/billing/usage?start_date={start}&end_date={end}");
                            uReq.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
                            using var uResp = await Http.SendAsync(uReq).ConfigureAwait(false);
                            if (uResp.IsSuccessStatusCode)
                            {
                                using var uDoc = JsonDocument.Parse(await uResp.Content.ReadAsStringAsync().ConfigureAwait(false));
                                if (TryReadDouble(uDoc.RootElement, "total_usage", out double cents)) usedUsd = cents / 100.0;
                            }
                        }
                        catch { }

                        bool unlimited = hardLimit >= 99_999_999;
                        double remaining = unlimited ? Math.Max(1, budgetRef) : Math.Max(0, hardLimit - usedUsd);
                        double refVal = unlimited ? Math.Max(1, budgetRef) : Math.Max(0.01, hardLimit);
                        double pct = unlimited ? 100 : Math.Clamp(remaining / refVal * 100.0, 0, 100);
                        return new AiQuotaSnapshotItem
                        {
                            ProviderId = "custom_relay",
                            AccountLabel = hostLabel,
                            Available = true,
                            IsBalanceBased = true,
                            Primary = new AiQuotaWindowInfo { Label = "余额", RemainingPercent = pct, ResetText = unlimited ? "无限额" : $"已用 ${usedUsd:0.00}" },
                            BalanceAmount = remaining,
                            BalanceCurrency = "USD",
                            BalanceTotalReference = refVal,
                            PlanLabel = hostLabel,
                            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        };
                    }
                }
            }
            catch { }

            // 2. Fallback: One-API / New-API /api/user/self
            try
            {
                using var selfReq = new HttpRequestMessage(HttpMethod.Get, $"{cleanBase}/api/user/self");
                selfReq.Headers.Authorization = new AuthenticationHeaderValue("Bearer", key);
                using var selfResp = await Http.SendAsync(selfReq).ConfigureAwait(false);
                if (selfResp.IsSuccessStatusCode)
                {
                    using var doc = JsonDocument.Parse(await selfResp.Content.ReadAsStringAsync().ConfigureAwait(false));
                    if (doc.RootElement.TryGetProperty("data", out var u) && TryReadDouble(u, "quota", out double qRaw))
                    {
                        double remaining = qRaw / 500_000.0;
                        double usedUsd = TryReadDouble(u, "used_quota", out double uq) ? uq / 500_000.0 : 0;
                        double refVal = Math.Max(1.0, budgetRef);
                        double pct = Math.Clamp(remaining / refVal * 100.0, 0, 100);
                        return new AiQuotaSnapshotItem
                        {
                            ProviderId = "custom_relay",
                            AccountLabel = TryReadString(u, "username") ?? hostLabel,
                            Available = true,
                            IsBalanceBased = true,
                            Primary = new AiQuotaWindowInfo { Label = "余额", RemainingPercent = pct, ResetText = $"已用 ${usedUsd:0.00}" },
                            BalanceAmount = remaining,
                            BalanceCurrency = "USD",
                            BalanceTotalReference = refVal,
                            PlanLabel = hostLabel,
                            UpdatedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                        };
                    }
                }
            }
            catch { }

            return Unavailable("custom_relay", true, "查询失败，请检查 Base URL 与 Key");
        }

        // MARK: - Phase 2 Total Billing Engine (Today / 30 Days / All-Time + Persistent Ledger)

        public async Task RefreshBillingAsync(bool forceRescan = false)
        {
            if (!IsEnabled) return;
            if (Interlocked.CompareExchange(ref _isRefreshingBillingFlag, 1, 0) != 0) return;
            RaiseStateChanged();
            try
            {
                var summary = await Task.Run(() => ComputeBillingSummary(forceRescan)).ConfigureAwait(false);
                lock (StateLock)
                {
                    _billingSummary = summary;
                    SaveBillingCacheLocked(summary);
                }
            }
            catch { }
            finally
            {
                Interlocked.Exchange(ref _isRefreshingBillingFlag, 0);
                RaiseStateChanged();
            }
        }

        private AiBillingSummary ComputeBillingSummary(bool forceRescan)
        {
            var today = DateTime.Now.Date;
            string todayKey = today.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
            string start30Key = today.AddDays(-29).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

            var state = LoadBillingLedger();
            bool needsFullRebuild = forceRescan;
            if (state.Version < 3)
            {
                state = new BillingLedgerFile { Version = 3 };
                needsFullRebuild = true;
            }
            if (needsFullRebuild) state.FileCache.Clear();

            var claudeDaily = ScanClaudeBilling(state.FileCache);
            var codexDaily = ScanCodexBilling(state.FileCache);

            MergeBillingProvider("claude", claudeDaily, needsFullRebuild, start30Key, state.Ledger);
            MergeBillingProvider("codex", codexDaily, needsFullRebuild, start30Key, state.Ledger);
            SaveBillingLedger(state);

            AiBillingPeriodTotals Aggregate(Func<string, bool> pred)
            {
                var tot = new AiBillingPeriodTotals();
                foreach (string pid in new[] { "claude", "codex", "antigravity" })
                {
                    if (!state.Ledger.TryGetValue(pid, out var days)) continue;
                    double pCost = 0;
                    long pTok = 0;
                    foreach (var kv in days)
                    {
                        if (!pred(kv.Key)) continue;
                        pCost += kv.Value.CostUsd;
                        pTok += kv.Value.Tokens;
                    }
                    if (pCost > 0.0001 || pTok > 0)
                    {
                        tot.ByProvider.Add(new AiBillingProviderItem { ProviderId = pid, CostUsd = pCost, Tokens = pTok });
                        tot.CostUsd += pCost;
                        tot.Tokens += pTok;
                    }
                }
                tot.ByProvider.Sort((a, b) => b.CostUsd.CompareTo(a.CostUsd));
                return tot;
            }

            var daily30 = new List<AiBillingDailyBucket>(30);
            var daily30ByProvider = new Dictionary<string, List<AiBillingDailyBucket>>(StringComparer.OrdinalIgnoreCase);
            foreach (var pid in state.Ledger.Keys)
            {
                daily30ByProvider[pid] = new List<AiBillingDailyBucket>(30);
            }
            for (int d = -29; d <= 0; d++)
            {
                string key = today.AddDays(d).ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);
                double cost = 0;
                long toks = 0;
                foreach (var kv in state.Ledger)
                {
                    double pCost = 0;
                    long pToks = 0;
                    if (kv.Value.TryGetValue(key, out var st))
                    {
                        pCost = st.CostUsd;
                        pToks = st.Tokens;
                        cost += pCost;
                        toks += pToks;
                    }
                    daily30ByProvider[kv.Key].Add(new AiBillingDailyBucket { Date = key, CostUsd = pCost, Tokens = pToks });
                }
                daily30.Add(new AiBillingDailyBucket { Date = key, CostUsd = cost, Tokens = toks });
            }

            return new AiBillingSummary
            {
                Today = Aggregate(d => d == todayKey),
                Last30Days = Aggregate(d => string.CompareOrdinal(d, start30Key) >= 0 && string.CompareOrdinal(d, todayKey) <= 0),
                AllTime = Aggregate(_ => true),
                Daily30 = daily30,
                Daily30ByProvider = daily30ByProvider,
                ScannedEpoch = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };
        }

        private static void MergeBillingProvider(string pid, Dictionary<string, BillingDayStat> scanned, bool overwrite, string recentCutoffDay, Dictionary<string, Dictionary<string, BillingDayStat>> ledger)
        {
            if (overwrite)
            {
                ledger[pid] = new Dictionary<string, BillingDayStat>(scanned);
                return;
            }
            if (!ledger.TryGetValue(pid, out var existing))
            {
                existing = new Dictionary<string, BillingDayStat>();
                ledger[pid] = existing;
            }
            foreach (var staleKey in existing.Keys.Where(k => string.CompareOrdinal(k, recentCutoffDay) >= 0 && !scanned.ContainsKey(k)).ToList())
            {
                existing.Remove(staleKey);
            }
            foreach (var kv in scanned)
            {
                if (string.CompareOrdinal(kv.Key, recentCutoffDay) >= 0)
                {
                    existing[kv.Key] = kv.Value;
                }
                else if (existing.TryGetValue(kv.Key, out var prev))
                {
                    existing[kv.Key] = new BillingDayStat
                    {
                        Tokens = Math.Max(prev.Tokens, kv.Value.Tokens),
                        CostUsd = Math.Max(prev.CostUsd, kv.Value.CostUsd)
                    };
                }
                else
                {
                    existing[kv.Key] = kv.Value;
                }
            }
        }

        private static void AccumulateDaily(Dictionary<string, BillingDayStat> src, Dictionary<string, BillingDayStat> dst)
        {
            foreach (var kv in src)
            {
                if (!dst.TryGetValue(kv.Key, out var cur))
                {
                    cur = new BillingDayStat();
                    dst[kv.Key] = cur;
                }
                cur.Tokens += kv.Value.Tokens;
                cur.CostUsd += kv.Value.CostUsd;
            }
        }

        private static Dictionary<string, BillingDayStat> ScanClaudeBilling(Dictionary<string, BillingFileCacheEntry> cache)
        {
            var total = new Dictionary<string, BillingDayStat>();
            string root = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), ".claude", "projects");
            if (!Directory.Exists(root)) return total;

            IEnumerable<string> files;
            try { files = Directory.EnumerateFiles(root, "*.jsonl", SearchOption.AllDirectories); }
            catch { return total; }

            foreach (string path in files)
            {
                try
                {
                    var fi = new FileInfo(path);
                    long ticks = fi.LastWriteTimeUtc.Ticks;
                    long size = fi.Length;
                    if (cache.TryGetValue(path, out var hit) && hit.LastWriteTicks == ticks && hit.Size == size)
                    {
                        AccumulateDaily(hit.Daily, total);
                        continue;
                    }

                    var perFile = ParseClaudeJsonl(path, fi.LastWriteTime.Date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture));
                    cache[path] = new BillingFileCacheEntry { LastWriteTicks = ticks, Size = size, Daily = perFile };
                    AccumulateDaily(perFile, total);
                }
                catch { }
            }
            return total;
        }

        private static Dictionary<string, BillingDayStat> ParseClaudeJsonl(string path, string fallbackDay)
        {
            var daily = new Dictionary<string, BillingDayStat>();
            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (string line in File.ReadLines(path))
            {
                if (!line.Contains("\"input_tokens\"", StringComparison.Ordinal)) continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var obj = doc.RootElement;
                    if (!obj.TryGetProperty("message", out var msg) || !msg.TryGetProperty("usage", out var usage)) continue;

                    string msgId = TryReadString(msg, "id") ?? "";
                    string reqId = TryReadString(obj, "requestId") ?? "";
                    if (!string.IsNullOrEmpty(msgId) || !string.IsNullOrEmpty(reqId))
                    {
                        if (!seen.Add($"{msgId}|{reqId}")) continue;
                    }

                    long inp = TryReadDouble(usage, "input_tokens", out double v1) ? (long)v1 : 0;
                    long cCreate = TryReadDouble(usage, "cache_creation_input_tokens", out double v2) ? (long)v2 : 0;
                    long cRead = TryReadDouble(usage, "cache_read_input_tokens", out double v3) ? (long)v3 : 0;
                    long outp = TryReadDouble(usage, "output_tokens", out double v4) ? (long)v4 : 0;
                    long sum = inp + cCreate + cRead + outp;
                    if (sum <= 0) continue;

                    string model = (TryReadString(msg, "model") ?? "claude-sonnet-4").ToLowerInvariant();
                    double rIn, rOut, rCr, rRd;
                    if (model.Contains("synthetic")) { rIn = rOut = rCr = rRd = 0; }
                    else if (model.Contains("fable") || model.Contains("mythos")) { rIn = 10e-6; rOut = 50e-6; rCr = 12.5e-6; rRd = 1e-6; }
                    else if (model.Contains("opus-4-1") || model.Contains("opus-4.1") || model.Contains("opus-3")) { rIn = 15e-6; rOut = 75e-6; rCr = 18.75e-6; rRd = 1.5e-6; }
                    else if (model.Contains("opus")) { rIn = 5e-6; rOut = 25e-6; rCr = 6.25e-6; rRd = 5e-7; }
                    else if (model.Contains("haiku-4") || model.Contains("haiku-5")) { rIn = 1e-6; rOut = 5e-6; rCr = 1.25e-6; rRd = 1e-7; }
                    else if (model.Contains("haiku")) { rIn = 8e-7; rOut = 4e-6; rCr = 1e-6; rRd = 8e-8; }
                    else { rIn = 3e-6; rOut = 15e-6; rCr = 3.75e-6; rRd = 3e-7; }

                    double cost = inp * rIn + cCreate * rCr + cRead * rRd + outp * rOut;
                    string day = fallbackDay;
                    if (ParseIsoEpoch(TryReadString(obj, "timestamp")) is double ep)
                        day = DateTimeOffset.FromUnixTimeSeconds((long)ep).ToLocalTime().ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

                    if (!daily.TryGetValue(day, out var st)) { st = new BillingDayStat(); daily[day] = st; }
                    st.Tokens += sum;
                    st.CostUsd += cost;
                }
                catch { }
            }
            return daily;
        }

        private static Dictionary<string, BillingDayStat> ScanCodexBilling(Dictionary<string, BillingFileCacheEntry> cache)
        {
            var total = new Dictionary<string, BillingDayStat>();
            string userHome = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            foreach (string sub in new[] { "sessions", "archived_sessions" })
            {
                string root = Path.Combine(userHome, ".codex", sub);
                if (!Directory.Exists(root)) continue;
                IEnumerable<string> files;
                try { files = Directory.EnumerateFiles(root, "*.jsonl", SearchOption.AllDirectories); }
                catch { continue; }

                foreach (string path in files)
                {
                    try
                    {
                        var fi = new FileInfo(path);
                        long ticks = fi.LastWriteTimeUtc.Ticks;
                        long size = fi.Length;
                        if (cache.TryGetValue(path, out var hit) && hit.LastWriteTicks == ticks && hit.Size == size)
                        {
                            AccumulateDaily(hit.Daily, total);
                            continue;
                        }
                        var perFile = ParseCodexJsonl(path, fi.LastWriteTime.Date.ToString("yyyy-MM-dd", CultureInfo.InvariantCulture));
                        cache[path] = new BillingFileCacheEntry { LastWriteTicks = ticks, Size = size, Daily = perFile };
                        AccumulateDaily(perFile, total);
                    }
                    catch { }
                }
            }
            return total;
        }

        private static Dictionary<string, BillingDayStat> ParseCodexJsonl(string path, string fallbackDay)
        {
            var daily = new Dictionary<string, BillingDayStat>();
            string model = "gpt-5.2-codex";
            long prevIn = 0, prevCached = 0, prevOut = 0;

            foreach (string line in File.ReadLines(path))
            {
                bool isTurn = line.Contains("\"turn_context\"", StringComparison.Ordinal);
                bool isTok = line.Contains("\"token_count\"", StringComparison.Ordinal);
                if (!isTurn && !isTok) continue;
                try
                {
                    using var doc = JsonDocument.Parse(line);
                    var obj = doc.RootElement;
                    if (!obj.TryGetProperty("payload", out var payload)) continue;
                    if (isTurn)
                    {
                        string? m = TryReadString(payload, "model");
                        if (!string.IsNullOrWhiteSpace(m)) model = m;
                        continue;
                    }
                    if (!payload.TryGetProperty("info", out var info) || info.ValueKind != JsonValueKind.Object) continue;

                    long dIn = 0, dCached = 0, dOut = 0;
                    if (info.TryGetProperty("total_token_usage", out var tot) && tot.ValueKind == JsonValueKind.Object)
                    {
                        long ti = TryReadDouble(tot, "input_tokens", out double a) ? (long)a : 0;
                        long tc = TryReadDouble(tot, "cached_input_tokens", out double b) ? (long)b : 0;
                        long to = TryReadDouble(tot, "output_tokens", out double c) ? (long)c : 0;
                        if (ti >= prevIn && to >= prevOut)
                        {
                            dIn = ti - prevIn; dCached = Math.Max(0, tc - prevCached); dOut = to - prevOut;
                        }
                        else if (info.TryGetProperty("last_token_usage", out var last) && last.ValueKind == JsonValueKind.Object)
                        {
                            dIn = TryReadDouble(last, "input_tokens", out double la) ? (long)la : 0;
                            dCached = TryReadDouble(last, "cached_input_tokens", out double lb) ? (long)lb : 0;
                            dOut = TryReadDouble(last, "output_tokens", out double lc) ? (long)lc : 0;
                        }
                        prevIn = ti; prevCached = tc; prevOut = to;
                    }
                    else if (info.TryGetProperty("last_token_usage", out var last) && last.ValueKind == JsonValueKind.Object)
                    {
                        dIn = TryReadDouble(last, "input_tokens", out double la) ? (long)la : 0;
                        dCached = TryReadDouble(last, "cached_input_tokens", out double lb) ? (long)lb : 0;
                        dOut = TryReadDouble(last, "output_tokens", out double lc) ? (long)lc : 0;
                    }

                    long sum = dIn + dOut;
                    if (sum <= 0) continue;
                    string lm = model.ToLowerInvariant();
                    double rIn, rOut, rRd;
                    if (lm.Contains("nano")) { rIn = 5e-8; rOut = 4e-7; rRd = 5e-9; }
                    else if (lm.Contains("mini")) { rIn = 2.5e-7; rOut = 2e-6; rRd = 2.5e-8; }
                    else if (lm.Contains("5.2-pro") || lm.Contains("5.4-pro")) { rIn = 2.1e-5; rOut = 1.68e-4; rRd = 2.1e-6; }
                    else if (lm.Contains("5-pro")) { rIn = 1.5e-5; rOut = 1.2e-4; rRd = 1.5e-6; }
                    else if (lm.Contains("5.2") || lm.Contains("5.3") || lm.Contains("5.4")) { rIn = 1.75e-6; rOut = 1.4e-5; rRd = 1.75e-7; }
                    else if (lm.Contains("gpt-5") || lm.Contains("codex")) { rIn = 1.25e-6; rOut = 1e-5; rRd = 1.25e-7; }
                    else { rIn = 1.75e-6; rOut = 1.4e-5; rRd = 1.75e-7; }

                    long uncached = Math.Max(0, dIn - dCached);
                    double cost = uncached * rIn + dCached * rRd + dOut * rOut;
                    string day = fallbackDay;
                    if (ParseIsoEpoch(TryReadString(obj, "timestamp")) is double ep)
                        day = DateTimeOffset.FromUnixTimeSeconds((long)ep).ToLocalTime().ToString("yyyy-MM-dd", CultureInfo.InvariantCulture);

                    if (!daily.TryGetValue(day, out var st)) { st = new BillingDayStat(); daily[day] = st; }
                    st.Tokens += sum;
                    st.CostUsd += cost;
                }
                catch { }
            }
            return daily;
        }

        private static BillingLedgerFile LoadBillingLedger()
        {
            try
            {
                if (File.Exists(BillingLedgerPath))
                {
                    var loaded = JsonSerializer.Deserialize<BillingLedgerFile>(File.ReadAllText(BillingLedgerPath));
                    if (loaded != null) return loaded;
                }
            }
            catch { }
            return new BillingLedgerFile { Version = 2 };
        }

        private static void SaveBillingLedger(BillingLedgerFile ledger)
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                File.WriteAllText(BillingLedgerPath, JsonSerializer.Serialize(ledger));
            }
            catch { }
        }

        private void LoadBillingCacheFromDisk()
        {
            try
            {
                if (!File.Exists(BillingCachePath)) return;
                var loaded = JsonSerializer.Deserialize<AiBillingSummary>(File.ReadAllText(BillingCachePath));
                if (loaded != null)
                {
                    lock (StateLock) _billingSummary = loaded;
                }
            }
            catch { }
        }

        private static void SaveBillingCacheLocked(AiBillingSummary summary)
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                File.WriteAllText(BillingCachePath, JsonSerializer.Serialize(summary, JsonOpts));
            }
            catch { }
        }

        public void Dispose()
        {
            _disposed = true;
            SettingsService.Shared.SettingsChanged -= OnSettingsChanged;
            StopPolling();
        }
    }

    internal static class UserSecrets
    {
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

        internal static string ProtectDpapi(string plain)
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

        internal static string UnprotectDpapi(string base64)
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
    }
}
