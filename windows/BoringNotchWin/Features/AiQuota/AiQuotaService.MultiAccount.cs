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

    }
}
