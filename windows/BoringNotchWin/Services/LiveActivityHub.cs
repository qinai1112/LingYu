using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed class LiveActivityHub
    {
        public const int MaxExternalActivities = 10;
        public const int DefaultExternalTtlSeconds = 300;
        public const int MaxExternalTtlSeconds = 3600;
        public const int UrgentPreemptThreshold = 95;

        // Singleton Shared MUST be declared after all static readonly fields (Windows red line).
        public static readonly LiveActivityHub Shared = new();

        private readonly object _lock = new();
        private readonly List<LiveActivityItem> _externalActivities = new();
        private readonly Dictionary<string, Action<string, string>> _callbackHandlers = new(StringComparer.Ordinal);
        private Timer? _expiryTimer;
        private string? _pinnedPrimaryId;
        private int _secondaryCycleIndex;

        public event Action? StateChanged;

        public void RegisterCallbackHandler(string prefix, Action<string, string> handler)
        {
            lock (_lock)
            {
                _callbackHandlers[prefix] = handler;
            }
        }

        private LiveActivityHub() { }

        public string? PinnedPrimaryId
        {
            get { lock (_lock) { return _pinnedPrimaryId; } }
        }

        public IReadOnlyList<LiveActivityItem> GetExternalActivitiesSnapshot()
        {
            lock (_lock)
            {
                var now = DateTimeOffset.UtcNow;
                return _externalActivities
                    .Where(a => !a.ExpiresAt.HasValue || a.ExpiresAt.Value > now)
                    .ToList();
            }
        }

        public LiveActivitySlotState ResolveSlots(
            IReadOnlyList<LiveActivityItem> builtinItems,
            bool hideAiAgents = false,
            bool preserveMusicTimerCoexistence = true)
        {
            var now = DateTimeOffset.UtcNow;
            List<LiveActivityItem> all;
            string? pinned;
            int cycleIdx;

            lock (_lock)
            {
                var seen = new HashSet<string>(StringComparer.Ordinal);
                all = new List<LiveActivityItem>(builtinItems.Count + _externalActivities.Count);

                foreach (var item in builtinItems)
                {
                    if (seen.Add(item.Id)) all.Add(item);
                }

                foreach (var ext in _externalActivities)
                {
                    if (hideAiAgents && ext.Source == LiveActivitySource.AiAgent) continue;
                    if (ext.ExpiresAt.HasValue && ext.ExpiresAt.Value <= now) continue;
                    if (seen.Add(ext.Id)) all.Add(ext);
                }

                pinned = _pinnedPrimaryId;
                cycleIdx = _secondaryCycleIndex;
            }

            if (all.Count == 0) return LiveActivitySlotState.Empty;

            all.Sort((a, b) =>
            {
                int p = b.Priority.CompareTo(a.Priority);
                if (p != 0) return p;
                int t = b.UpdatedAt.CompareTo(a.UpdatedAt);
                if (t != 0) return t;
                return string.CompareOrdinal(a.Id, b.Id);
            });

            int primaryIndex = 0;
            if (!(all[0].Priority >= UrgentPreemptThreshold && !string.Equals(all[0].Id, pinned, StringComparison.Ordinal)))
            {
                if (!string.IsNullOrEmpty(pinned))
                {
                    int idx = all.FindIndex(a => string.Equals(a.Id, pinned, StringComparison.Ordinal));
                    if (idx >= 0) primaryIndex = idx;
                }
            }

            var primary = all[primaryIndex];
            var remaining = new List<LiveActivityItem>(all.Count - 1);
            for (int i = 0; i < all.Count; i++)
            {
                if (i == primaryIndex) continue;
                var candidate = all[i];
                // Keep user's preferred Music + Timer embedded coexistence when Music is in Main Pill
                if (preserveMusicTimerCoexistence &&
                    primary.BuiltinKind == LiveActivityBuiltinKind.Music &&
                    candidate.BuiltinKind == LiveActivityBuiltinKind.Timer)
                {
                    continue;
                }
                remaining.Add(candidate);
            }

            if (remaining.Count == 0)
            {
                return new LiveActivitySlotState(primary, null, Array.Empty<LiveActivityItem>());
            }

            int safeIdx = ((cycleIdx % remaining.Count) + remaining.Count) % remaining.Count;
            return new LiveActivitySlotState(primary, remaining[safeIdx], remaining);
        }

        public void SwapPrimaryWithSecondary(LiveActivitySlotState slots)
        {
            if (slots.Secondary == null) return;
            lock (_lock)
            {
                _pinnedPrimaryId = string.Equals(_pinnedPrimaryId, slots.Secondary.Id, StringComparison.Ordinal)
                    ? null
                    : slots.Secondary.Id;
                _secondaryCycleIndex = 0;
            }
            StateChanged?.Invoke();
        }

        public void CycleSecondary(int step, int queueCount)
        {
            lock (_lock)
            {
                if (queueCount <= 1)
                {
                    _secondaryCycleIndex = 0;
                }
                else
                {
                    int next = (_secondaryCycleIndex + step) % queueCount;
                    _secondaryCycleIndex = next < 0 ? next + queueCount : next;
                }
            }
            StateChanged?.Invoke();
        }

        // Keep the Claude turn clock independent of notification / pill expiry.
        private readonly Dictionary<string, DateTimeOffset> _claudeStarts = new(StringComparer.Ordinal);

        public void UpsertExternal(LiveActivityItem item)
        {
            if (item.Source == LiveActivitySource.Builtin || string.IsNullOrWhiteSpace(item.Id)) return;

            var now = DateTimeOffset.UtcNow;
            var maxExpiry = now.AddSeconds(MaxExternalTtlSeconds);
            var clampedExpiry = item.ExpiresAt.HasValue
                ? (item.ExpiresAt.Value > maxExpiry ? maxExpiry : item.ExpiresAt.Value)
                : now.AddSeconds(DefaultExternalTtlSeconds);

            string trimmedId = item.Id.Trim();
            DateTimeOffset? resolvedStartedAt = null;
            string? turnKey=item.TurnKey;
            lock (_lock)
            {
                if(item.Source==LiveActivitySource.AiAgent && turnKey==null)
                {
                    var previousItem=_externalActivities.FirstOrDefault(a=>a.Id==trimmedId);
                    var previousStart=previousItem?.StartedAt;
                    turnKey=(item.StartedAt??previousStart)?.ToUnixTimeMilliseconds().ToString();
                    if(turnKey==null && previousItem?.Status==item.Status && previousItem.Title==item.Title) turnKey=previousItem.TurnKey;
                }
                if (item.Source == LiveActivitySource.AiAgent && trimmedId.StartsWith("agent.claude.", StringComparison.Ordinal))
                {
                    foreach (var key in _claudeStarts.Where(p => (now - p.Value).TotalHours >= 24).Select(p => p.Key).ToArray())
                        _claudeStarts.Remove(key);
                    if (item.Status is LiveActivityStatus.Success or LiveActivityStatus.Error)
                        _claudeStarts.Remove(trimmedId);
                    else if (item.Status == LiveActivityStatus.Waiting)
                        resolvedStartedAt = _claudeStarts.TryGetValue(trimmedId, out var previous) ? previous : null;
                    else
                    {
                        var start = item.StartedAt ?? (_claudeStarts.TryGetValue(trimmedId, out var prior) ? prior : now);
                        if (_claudeStarts.Count >= 128 && !_claudeStarts.ContainsKey(trimmedId))
                            _claudeStarts.Remove(_claudeStarts.MinBy(p => p.Value).Key);
                        _claudeStarts[trimmedId] = start;
                        resolvedStartedAt = start;
                    }
                }
                else if (item.Status == LiveActivityStatus.Running)
                {
                    if (item.StartedAt.HasValue)
                    {
                        resolvedStartedAt = item.StartedAt.Value;
                    }
                    else
                    {
                        var existing = _externalActivities.FirstOrDefault(a => string.Equals(a.Id, trimmedId, StringComparison.Ordinal));
                        if (existing != null && existing.Status == LiveActivityStatus.Running && existing.StartedAt.HasValue)
                        {
                            resolvedStartedAt = existing.StartedAt.Value;
                        }
                        else if (item.Source == LiveActivitySource.AiAgent)
                        {
                            resolvedStartedAt = now;
                        }
                    }
                }
            }

            var sanitized = new LiveActivityItem
            {
                Id = trimmedId,
                Source = item.Source,
                BuiltinKind = null,
                Priority = Math.Clamp(item.Priority, 1, 100),
                Status = item.Status,
                Progress = item.Progress.HasValue ? Math.Clamp(item.Progress.Value, 0.0, 1.0) : null,
                IsIndeterminate = item.IsIndeterminate,
                Title = item.Title.Length > 120 ? item.Title[..120] : item.Title,
                CompactText = item.CompactText.Length > 28 ? item.CompactText[..28] : item.CompactText,
                Icon = string.IsNullOrWhiteSpace(item.Icon) ? "bolt" : item.Icon,
                AccentHex = string.IsNullOrWhiteSpace(item.AccentHex) ? "#38BDF8" : item.AccentHex,
                Actions = item.Actions.Take(2).ToList(),
                TurnKey = turnKey ?? resolvedStartedAt?.ToUnixTimeMilliseconds().ToString(),
                StartedAt = resolvedStartedAt,
                UpdatedAt = now,
                ExpiresAt = clampedExpiry,
                Dismissible = item.Dismissible
            };

            lock (_lock)
            {
                int idx = _externalActivities.FindIndex(a => string.Equals(a.Id, sanitized.Id, StringComparison.Ordinal));
                if (idx >= 0)
                {
                    _externalActivities[idx] = sanitized;
                }
                else
                {
                    if (_externalActivities.Count >= MaxExternalActivities)
                    {
                        var evict = _externalActivities
                            .OrderBy(a => a.Priority)
                            .ThenBy(a => a.UpdatedAt)
                            .First();
                        _externalActivities.Remove(evict);
                        if (string.Equals(_pinnedPrimaryId, evict.Id, StringComparison.Ordinal))
                            _pinnedPrimaryId = null;
                    }
                    _externalActivities.Add(sanitized);
                }
                RescheduleExpiryLocked();
            }

            AgentInbox.Add(sanitized);
            StateChanged?.Invoke();
        }

        public bool RenewExternal(string id, double ttlSeconds)
        {
            if (string.IsNullOrWhiteSpace(id)) return false;
            var now = DateTimeOffset.UtcNow;
            double clampedTtl = Math.Clamp(ttlSeconds, 1.0, MaxExternalTtlSeconds);
            bool found = false;
            lock (_lock)
            {
                int idx = _externalActivities.FindIndex(a => string.Equals(a.Id, id, StringComparison.Ordinal));
                if (idx >= 0)
                {
                    var prev = _externalActivities[idx];
                    _externalActivities[idx] = new LiveActivityItem
                    {
                        Id = prev.Id,
                        Source = prev.Source,
                        BuiltinKind = prev.BuiltinKind,
                        Priority = prev.Priority,
                        Status = prev.Status,
                        Progress = prev.Progress,
                        IsIndeterminate = prev.IsIndeterminate,
                        Title = prev.Title,
                        CompactText = prev.CompactText,
                        Icon = prev.Icon,
                        AccentHex = prev.AccentHex,
                        Actions = prev.Actions,
                        TurnKey = prev.TurnKey,
                        StartedAt = prev.StartedAt,
                        UpdatedAt = now,
                        ExpiresAt = now.AddSeconds(clampedTtl),
                        Dismissible = prev.Dismissible
                    };
                    RescheduleExpiryLocked();
                    found = true;
                }
            }
            if (found) StateChanged?.Invoke();
            return found;
        }

        public void RemoveExternal(string id)
        {
            bool changed;
            lock (_lock)
            {
                int removed = _externalActivities.RemoveAll(a => string.Equals(a.Id, id, StringComparison.Ordinal));
                changed = removed > 0;
                if (string.Equals(_pinnedPrimaryId, id, StringComparison.Ordinal))
                {
                    _pinnedPrimaryId = null;
                    changed = true;
                }
                if (changed) RescheduleExpiryLocked();
            }
            if (changed) StateChanged?.Invoke();
        }

        public void RemoveAllExternal(LiveActivitySource source)
        {
            bool changed;
            lock (_lock)
            {
                var removedIds = _externalActivities
                    .Where(a => a.Source == source)
                    .Select(a => a.Id)
                    .ToHashSet(StringComparer.Ordinal);
                changed = removedIds.Count > 0;
                if (changed)
                {
                    _externalActivities.RemoveAll(a => removedIds.Contains(a.Id));
                    if (_pinnedPrimaryId != null && removedIds.Contains(_pinnedPrimaryId))
                        _pinnedPrimaryId = null;
                    RescheduleExpiryLocked();
                }
            }
            if (changed) StateChanged?.Invoke();
        }

        public void DismissActivity(LiveActivityItem item)
        {
            if (!item.Dismissible) return;
            if (item.Id == "local.downloads") System.Windows.Application.Current.Dispatcher.InvokeAsync(() => DownloadCenter.Shared.Mute());
            if (item.Source != LiveActivitySource.Builtin)
            {
                RemoveExternal(item.Id);
            }
        }

        public void PerformAction(LiveActivityAction action, string activityId)
        {
            switch (action.Type)
            {
                case LiveActivityActionType.OpenUrl:
                    if (!string.IsNullOrWhiteSpace(action.Url) &&
                        Uri.TryCreate(action.Url.Trim(), UriKind.Absolute, out var uri) &&
                        (uri.Scheme.Equals("https", StringComparison.OrdinalIgnoreCase) ||
                         uri.Scheme.Equals("http", StringComparison.OrdinalIgnoreCase)))
                    {
                        try
                        {
                            Process.Start(new ProcessStartInfo(uri.AbsoluteUri) { UseShellExecute = true });
                        }
                        catch { }
                    }
                    break;

                case LiveActivityActionType.FocusApp:
                    if (!string.IsNullOrWhiteSpace(action.AppIdentifier))
                    {
                        try
                        {
                            string name = action.AppIdentifier.Trim();
                            if (name.EndsWith(".exe", StringComparison.OrdinalIgnoreCase))
                                name = name[..^4];
                            var proc = Process.GetProcessesByName(name)
                                .FirstOrDefault(p => p.MainWindowHandle != IntPtr.Zero);
                            if (proc != null)
                            {
                                Win32Native.SetForegroundWindow(proc.MainWindowHandle);
                            }
                        }
                        catch { }
                    }
                    break;

                case LiveActivityActionType.Callback:
                    if (!string.IsNullOrEmpty(action.CallbackId) && !string.IsNullOrEmpty(action.Decision))
                    {
                        Action<string, string>? matched = null;
                        lock (_lock)
                        {
                            foreach (var kv in _callbackHandlers)
                            {
                                if (action.CallbackId.StartsWith(kv.Key, StringComparison.Ordinal))
                                {
                                    matched = kv.Value;
                                    break;
                                }
                            }
                        }
                        matched?.Invoke(action.CallbackId, action.Decision);
                    }
                    break;

                case LiveActivityActionType.Dismiss:
                    RemoveExternal(activityId);
                    break;
            }
        }

        private void RescheduleExpiryLocked()
        {
            _expiryTimer?.Dispose();
            _expiryTimer = null;

            var now = DateTimeOffset.UtcNow;
            int expired = _externalActivities.RemoveAll(a => a.ExpiresAt.HasValue && a.ExpiresAt.Value <= now);
            if (expired > 0 && _pinnedPrimaryId != null &&
                !_externalActivities.Any(a => string.Equals(a.Id, _pinnedPrimaryId, StringComparison.Ordinal)))
            {
                // Keep builtin pin intact; only clear if pinned id wasn't builtin
                if (!_pinnedPrimaryId.StartsWith("builtin.", StringComparison.Ordinal))
                    _pinnedPrimaryId = null;
            }

            DateTimeOffset? nextExpiry = _externalActivities
                .Where(a => a.ExpiresAt.HasValue)
                .Select(a => a.ExpiresAt!.Value)
                .OrderBy(t => t)
                .FirstOrDefault();

            if (!nextExpiry.HasValue || nextExpiry.Value == default) return;

            int delayMs = (int)Math.Clamp((nextExpiry.Value - now).TotalMilliseconds + 80, 250, 3_600_000);
            _expiryTimer = new Timer(_ =>
            {
                bool anyRemoved;
                lock (_lock)
                {
                    int before = _externalActivities.Count;
                    RescheduleExpiryLocked();
                    anyRemoved = _externalActivities.Count != before;
                }
                if (anyRemoved) StateChanged?.Invoke();
            }, null, delayMs, Timeout.Infinite);
        }
    }
}
