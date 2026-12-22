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

    }
}
