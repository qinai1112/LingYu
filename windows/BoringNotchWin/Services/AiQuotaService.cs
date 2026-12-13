using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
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
        string SetupHint);

    public sealed class AiQuotaProviderConfig
    {
        public string ProviderId { get; set; } = "";
        public bool Enabled { get; set; }
        public string Region { get; set; } = "cn";
        public double BudgetReference { get; set; } = 100.0;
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
                if (string.Equals(ProviderId, "antigravity", StringComparison.OrdinalIgnoreCase) &&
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
                if (string.Equals(ProviderId, "antigravity", StringComparison.OrdinalIgnoreCase) &&
                    !string.IsNullOrWhiteSpace(ShortAccountTag))
                {
                    return $"Antigravity ({ShortAccountTag})";
                }
                return AiQuotaService.GetMeta(ProviderId)?.CardDisplayName ?? ProviderId;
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
        private static readonly string AccountsPath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_antigravity_accounts.json");
        private static readonly string CachePath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_cache.json");
        private static readonly string SecretsPath = Path.Combine(AppPaths.LocalDataDir, "ai_quota_keys.dpapi.json");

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
            new("claude", "Claude", "Claude", "本机自动探测", false, false, false, false, false, 100, "#FFF97316", "AiIconClaude", "无需配置 · 自动读取 %USERPROFILE%\\.claude\\.credentials.json"),
            new("codex", "Codex", "Codex", "本机自动探测", false, false, false, false, false, 100, "#FF38BDF8", "AiIconCodex", "无需配置 · 自动读取 %USERPROFILE%\\.codex\\auth.json"),
            new("antigravity", "Antigravity", "Antigravity", "本机自动探测", false, false, true, false, false, 100, "#FF60BA7E", "AiIconAntigravity", "仅监测 Gemini 模型配额（5小时 + 7天），支持本地服务与多账号 OAuth 凭据"),
            new("gemini_web", "Gemini 网页端", "Gemini", "浏览器网页端", false, true, false, false, false, 100, "#FF4285F4", "AiIconGemini", "在浏览器登录 gemini.google.com/usage 后粘贴 Cookie，即可检测 5小时 + 7天网页端额度"),
            new("gemini", "Gemini CLI", "Gemini CLI", "本机自动探测", false, false, false, false, false, 100, "#FF599EFA", "AiIconGemini", "无需配置 · 自动读取 %USERPROFILE%\\.gemini\\oauth_creds.json"),
            new("deepseek", "DeepSeek", "DeepSeek", "国内主流模型", true, false, false, false, true, 100, "#FF4D6BFE", "AiIconDeepSeek", "填写 DeepSeek API Key，查询官方余额并按参考预算显示电量环"),
            new("glm", "智谱 GLM", "智谱 GLM", "国内主流模型", true, false, false, true, false, 100, "#FF2563EB", "AiIconGlm", "填写智谱 Coding Plan / Z.ai API Key，查询 5 小时与工具额度"),
            new("kimi", "Kimi", "Kimi", "国内主流模型", true, false, false, true, true, 100, "#FF06B6D4", "AiIconKimi", "填写 Moonshot (Kimi) API Key，支持国内 .cn / 国际 .ai 节点"),
            new("openrouter", "OpenRouter", "OpenRouter", "聚合网关", true, false, false, false, true, 20, "#FFD946EF", "AiIconOpenRouterArrows", "填写 OpenRouter Management Key 或普通 Key，查询剩余美元额度")
        };

        private static readonly Dictionary<string, AiQuotaProviderMeta> CatalogById =
            ProviderCatalog.ToDictionary(p => p.ProviderId, StringComparer.OrdinalIgnoreCase);

        public static AiQuotaService Shared { get; } = new AiQuotaService();

        public event Action? StateChanged;
        public event Action<AiLowQuotaAlert>? LowQuotaAlertTriggered;

        private readonly List<AiQuotaProviderConfig> _configs = new();
        private readonly List<AntigravityAccountRecord> _antigravityAccounts = new();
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
            LoadAntigravityAccountsFromDisk();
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
            lock (StateLock)
            {
                return _antigravityAccounts.Select(a => new AntigravityAccountRecord
                {
                    Id = a.Id,
                    Email = a.Email,
                    Label = a.Label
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
                    var matches = _snapshots.Where(s => string.Equals(s.ProviderId, cfg.ProviderId, StringComparison.OrdinalIgnoreCase));
                    foreach (var snap in matches)
                    {
                        if (snap.Available)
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
                var batchResults = await Task.WhenAll(tasks).ConfigureAwait(false);
                var results = batchResults.SelectMany(x => x).ToList();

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
                                string.Equals(x.SnapshotKey, fresh.SnapshotKey, StringComparison.OrdinalIgnoreCase) && x.Available);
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

            var items = await FetchSingleSafeAsync(cfg).ConfigureAwait(false);
            lock (StateLock)
            {
                _snapshots.RemoveAll(x => string.Equals(x.ProviderId, providerId, StringComparison.OrdinalIgnoreCase));
                _snapshots.AddRange(items);
                _lastUpdatedUtc = DateTimeOffset.UtcNow;
                SaveCacheToDiskLocked();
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
                        if (_lastAlertUtc.TryGetValue(item.SnapshotKey, out var prev) && (now - prev).TotalMinutes < 30)
                            continue;
                        _lastAlertUtc[item.SnapshotKey] = now;
                    }
                    var tighter = (item.Secondary != null && item.Secondary.RemainingPercent < item.PrimaryRemainingPercent)
                        ? item.Secondary
                        : item.Primary;
                    var alert = new AiLowQuotaAlert
                    {
                        ProviderId = item.ProviderId,
                        ProviderName = item.AlertDisplayName,
                        RemainingPercent = (int)Math.Round(rem),
                        ResetHint = tighter?.FormatResetCountdown() ?? ""
                    };
                    try { LowQuotaAlertTriggered?.Invoke(alert); } catch { }
                    break;
                }
                else if (rem > threshold + 10)
                {
                    lock (StateLock) { _lastAlertUtc.Remove(item.SnapshotKey); }
                }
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
                    string id;
                    if (existing != null)
                    {
                        id = existing.Id;
                    }
                    else
                    {
                        id = Guid.NewGuid().ToString("N");
                        _antigravityAccounts.Add(new AntigravityAccountRecord { Id = id, Email = email, Label = email });
                        SaveAntigravityAccountsToDiskLocked();
                    }
                    _encryptedKeys[$"antigravity_acct_{id}"] = ProtectDpapi(trimmed);
                    SaveSecretsToDiskLocked();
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
            lock (StateLock)
            {
                _antigravityAccounts.RemoveAll(a => string.Equals(a.Id, accountId, StringComparison.OrdinalIgnoreCase));
                _encryptedKeys.Remove($"antigravity_acct_{accountId}");
                _snapshots.RemoveAll(s => string.Equals(s.ProviderId, "antigravity", StringComparison.OrdinalIgnoreCase) &&
                                          string.Equals(s.AccountId, accountId, StringComparison.OrdinalIgnoreCase));
                SaveAntigravityAccountsToDiskLocked();
                SaveSecretsToDiskLocked();
                SaveCacheToDiskLocked();
            }
            RaiseStateChanged();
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
                    "claude" => new List<AiQuotaSnapshotItem> { await FetchClaudeAsync().ConfigureAwait(false) },
                    "codex" => new List<AiQuotaSnapshotItem> { await FetchCodexAsync().ConfigureAwait(false) },
                    "antigravity" => await FetchAntigravityAllAsync().ConfigureAwait(false),
                    "gemini_web" => new List<AiQuotaSnapshotItem> { await FetchGeminiWebAsync(key).ConfigureAwait(false) },
                    "gemini" => new List<AiQuotaSnapshotItem> { await FetchGeminiCliAsync().ConfigureAwait(false) },
                    "deepseek" => new List<AiQuotaSnapshotItem> { await FetchDeepSeekAsync(key, cfg.BudgetReference).ConfigureAwait(false) },
                    "glm" => new List<AiQuotaSnapshotItem> { await FetchGlmAsync(key, cfg.Region).ConfigureAwait(false) },
                    "kimi" => new List<AiQuotaSnapshotItem> { await FetchKimiAsync(key, cfg.Region, cfg.BudgetReference).ConfigureAwait(false) },
                    "openrouter" => new List<AiQuotaSnapshotItem> { await FetchOpenRouterAsync(key, cfg.BudgetReference).ConfigureAwait(false) },
                    _ => new List<AiQuotaSnapshotItem> { Unavailable(cfg.ProviderId, false, "暂不支持") }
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
                    token = TryReadString(tokens, "access_token") ?? TryReadString(tokens, "accessToken");
                    accountId = TryReadString(tokens, "account_id") ?? TryReadString(tokens, "accountId");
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

            if (fiveHour == null && weekly == null) return null;
            if (fiveHour != null && weekly != null && weekly.RemainingPercent < fiveHour.RemainingPercent)
                return (weekly, fiveHour);
            return (fiveHour ?? weekly!, fiveHour != null ? weekly : null);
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

            var localSnap = await FetchAntigravityLocalAsync().ConfigureAwait(false);
            if (localSnap.Available)
            {
                string localEmail = (localSnap.AccountLabel ?? "").Trim().ToLowerInvariant();
                if (!string.IsNullOrEmpty(localEmail))
                {
                    int failedIdx = list.FindIndex(x => !x.Available && string.Equals(x.AccountLabel, localEmail, StringComparison.OrdinalIgnoreCase));
                    if (failedIdx >= 0)
                    {
                        localSnap.AccountId = list[failedIdx].AccountId;
                        list[failedIdx] = localSnap;
                    }
                    else if (!list.Any(x => string.Equals(x.AccountLabel, localEmail, StringComparison.OrdinalIgnoreCase)))
                    {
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
                return TryReadString(doc.RootElement, "email");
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
