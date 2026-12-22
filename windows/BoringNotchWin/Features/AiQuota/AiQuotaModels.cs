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
}
