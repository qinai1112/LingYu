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

    }
}
