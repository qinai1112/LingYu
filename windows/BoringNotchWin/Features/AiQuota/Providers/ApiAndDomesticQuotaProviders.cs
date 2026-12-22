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
    public sealed partial class AiQuotaService
    {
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

    }
}
