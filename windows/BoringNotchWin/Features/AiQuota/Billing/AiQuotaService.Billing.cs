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
}
