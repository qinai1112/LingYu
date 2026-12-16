using System;
using System.Collections.Generic;
using System.Linq;

namespace BoringNotchWin.Models
{
    public enum LiveActivitySource
    {
        Builtin,
        LocalApi,
        GitHubCi,
        AiAgent
    }

    public enum LiveActivityBuiltinKind
    {
        Recording,
        Kvm,
        Archive,
        Converter,
        TimerCompleted,
        AiLowQuota,
        Music,
        Timer
    }

    public enum LiveActivityStatus
    {
        Running,
        Waiting,
        Success,
        Error
    }

    public enum LiveActivityActionType
    {
        OpenUrl,
        FocusApp,
        Callback,
        Dismiss
    }

    public sealed class LiveActivityAction
    {
        public string Id { get; init; } = Guid.NewGuid().ToString("N");
        public string Label { get; init; } = "";
        public LiveActivityActionType Type { get; init; } = LiveActivityActionType.Dismiss;
        public string? Url { get; init; }
        public string? AppIdentifier { get; init; }
        public string? CallbackId { get; init; }
        public string? Decision { get; init; }
        public string? AccentHex { get; init; }
    }

    public sealed class LiveActivityItem
    {
        public string Id { get; init; } = "";
        public LiveActivitySource Source { get; init; } = LiveActivitySource.Builtin;
        public LiveActivityBuiltinKind? BuiltinKind { get; init; }
        public int Priority { get; init; } = LiveActivityPriority.LocalApiDefault;
        public LiveActivityStatus Status { get; init; } = LiveActivityStatus.Running;
        public double? Progress { get; init; }
        public bool IsIndeterminate { get; init; }
        public string Title { get; init; } = "";
        public string CompactText { get; init; } = "";
        public string Icon { get; init; } = "bolt";
        public string AccentHex { get; init; } = "#38BDF8";
        public IReadOnlyList<LiveActivityAction> Actions { get; init; } = Array.Empty<LiveActivityAction>();
        public string? TurnKey {get;init;}
        public DateTimeOffset? StartedAt { get; init; }
        public DateTimeOffset UpdatedAt { get; init; } = DateTimeOffset.UtcNow;
        public DateTimeOffset? ExpiresAt { get; init; }
        public bool Dismissible { get; init; }

        public static string FormatLiveElapsed(DateTimeOffset startedAt, DateTimeOffset nowUtc)
        {
            int total = Math.Max(0, (int)(nowUtc - startedAt).TotalSeconds);
            int hours = total / 3600;
            int mins = (total % 3600) / 60;
            int secs = total % 60;
            return hours > 0
                ? $"{hours}:{mins:00}:{secs:00}"
                : $"{mins:00}:{secs:00}";
        }
    }

    public sealed class LiveActivitySlotState
    {
        public static readonly LiveActivitySlotState Empty = new(null, null, Array.Empty<LiveActivityItem>());

        public LiveActivityItem? Primary { get; }
        public LiveActivityItem? Secondary { get; }
        public IReadOnlyList<LiveActivityItem> QueuedSecondary { get; }
        public int OverflowCount => Math.Max(0, QueuedSecondary.Count - 1);

        public LiveActivitySlotState(
            LiveActivityItem? primary,
            LiveActivityItem? secondary,
            IReadOnlyList<LiveActivityItem> queuedSecondary)
        {
            Primary = primary;
            Secondary = secondary;
            QueuedSecondary = queuedSecondary ?? Array.Empty<LiveActivityItem>();
        }
    }

    public static class LiveActivityPriority
    {
        public const int UrgentApproval = 100;
        public const int TimerCompleted = 100;
        public const int Recording = 92;
        public const int Kvm = 90;
        public const int AiLowQuota = 78;
        public const int Converter = 72;
        public const int Archive = 70;
        public const int GitHubCi = 62;
        public const int CodingAgent = 60;
        public const int LocalApiDefault = 55;
        public const int Timer = 50;
        public const int Music = 40;
    }
}
