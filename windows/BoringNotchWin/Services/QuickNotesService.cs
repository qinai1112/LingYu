using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Media;
using System.Text;
using System.Text.Json;
using System.Threading;
using BoringNotchWin.Models;
using Microsoft.Win32;

namespace BoringNotchWin.Services
{
    public sealed class QuickNoteItem
    {
        public string Id { get; set; } = Guid.NewGuid().ToString("N");
        public string Text { get; set; } = "";
        public bool IsPinned { get; set; }
        public bool IsCompleted { get; set; }
        public DateTimeOffset CreatedAt { get; set; } = DateTimeOffset.UtcNow;
        public DateTimeOffset UpdatedAt { get; set; } = DateTimeOffset.UtcNow;
        public DateTimeOffset? ReminderAt { get; set; }
        public bool ReminderFired { get; set; }
    }

    public sealed class QuickNotesService : IDisposable
    {
        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            WriteIndented = true,
            PropertyNameCaseInsensitive = true
        };

        // Windows red line: Shared MUST be declared AFTER all static readonly fields.
        public static readonly QuickNotesService Shared = new();

        private readonly object _lock = new();
        private readonly List<QuickNoteItem> _notes = new();
        private readonly string _storagePath;
        private Timer? _reminderTimer;
        private bool _disposed;

        public event Action? NotesChanged;

        private QuickNotesService()
        {
            _storagePath = Path.Combine(AppPaths.LocalDataDir, "quick_notes.json");
            LoadFromDisk();
            RegisterLiveActivityCallbacks();
            SystemEvents.PowerModeChanged += OnPowerModeChanged;
        }

        public void Start()
        {
            CheckDueRemindersAndReschedule();
        }

        public List<QuickNoteItem> GetSortedNotes()
        {
            lock (_lock)
            {
                return _notes
                    .OrderBy(n => n.IsCompleted ? 1 : 0)
                    .ThenByDescending(n => n.IsPinned)
                    .ThenByDescending(n => n.UpdatedAt)
                    .ToList();
            }
        }

        public int ActiveCount
        {
            get { lock (_lock) { return _notes.Count(n => !n.IsCompleted); } }
        }

        public int CompletedCount
        {
            get { lock (_lock) { return _notes.Count(n => n.IsCompleted); } }
        }

        public void AddNote(string rawText, DateTimeOffset? reminderAt = null)
        {
            string trimmed = (rawText ?? "").Trim();
            if (string.IsNullOrEmpty(trimmed)) return;
            if (trimmed.Length > 500) trimmed = trimmed[..500];

            var now = DateTimeOffset.UtcNow;
            var item = new QuickNoteItem
            {
                Id = Guid.NewGuid().ToString("N"),
                Text = trimmed,
                CreatedAt = now,
                UpdatedAt = now,
                ReminderAt = reminderAt?.ToUniversalTime(),
                ReminderFired = false
            };

            lock (_lock)
            {
                _notes.Insert(0, item);
                if (_notes.Count > 120) _notes.RemoveRange(120, _notes.Count - 120);
                SaveToDiskLocked();
            }

            CheckDueRemindersAndReschedule();
            NotesChanged?.Invoke();
        }

        public void AddFromClipboard(string rawText) => AddNote(rawText, null);

        public void TogglePin(string id)
        {
            bool changed = false;
            lock (_lock)
            {
                var item = _notes.FirstOrDefault(n => string.Equals(n.Id, id, StringComparison.Ordinal));
                if (item != null)
                {
                    item.IsPinned = !item.IsPinned;
                    item.UpdatedAt = DateTimeOffset.UtcNow;
                    SaveToDiskLocked();
                    changed = true;
                }
            }
            if (changed) NotesChanged?.Invoke();
        }

        public void ToggleCompleted(string id)
        {
            bool completedNow = false;
            bool changed = false;
            lock (_lock)
            {
                var item = _notes.FirstOrDefault(n => string.Equals(n.Id, id, StringComparison.Ordinal));
                if (item != null)
                {
                    item.IsCompleted = !item.IsCompleted;
                    item.UpdatedAt = DateTimeOffset.UtcNow;
                    completedNow = item.IsCompleted;
                    SaveToDiskLocked();
                    changed = true;
                }
            }
            if (completedNow) LiveActivityHub.Shared.RemoveExternal(ReminderActivityId(id));
            if (changed)
            {
                CheckDueRemindersAndReschedule();
                NotesChanged?.Invoke();
            }
        }

        public void MarkCompleted(string id)
        {
            bool changed = false;
            lock (_lock)
            {
                var item = _notes.FirstOrDefault(n => string.Equals(n.Id, id, StringComparison.Ordinal));
                if (item != null)
                {
                    item.IsCompleted = true;
                    item.ReminderFired = true;
                    item.UpdatedAt = DateTimeOffset.UtcNow;
                    SaveToDiskLocked();
                    changed = true;
                }
            }
            LiveActivityHub.Shared.RemoveExternal(ReminderActivityId(id));
            if (changed)
            {
                CheckDueRemindersAndReschedule();
                NotesChanged?.Invoke();
            }
        }

        public void DeleteNote(string id)
        {
            bool removed;
            lock (_lock)
            {
                removed = _notes.RemoveAll(n => string.Equals(n.Id, id, StringComparison.Ordinal)) > 0;
                if (removed) SaveToDiskLocked();
            }
            LiveActivityHub.Shared.RemoveExternal(ReminderActivityId(id));
            if (removed)
            {
                CheckDueRemindersAndReschedule();
                NotesChanged?.Invoke();
            }
        }

        public void ClearCompleted()
        {
            List<string> removedIds;
            lock (_lock)
            {
                removedIds = _notes.Where(n => n.IsCompleted).Select(n => n.Id).ToList();
                if (removedIds.Count == 0) return;
                _notes.RemoveAll(n => n.IsCompleted);
                SaveToDiskLocked();
            }
            foreach (string id in removedIds)
            {
                LiveActivityHub.Shared.RemoveExternal(ReminderActivityId(id));
            }
            CheckDueRemindersAndReschedule();
            NotesChanged?.Invoke();
        }

        public void SetReminder(string id, DateTimeOffset? dueAt)
        {
            bool changed = false;
            lock (_lock)
            {
                var item = _notes.FirstOrDefault(n => string.Equals(n.Id, id, StringComparison.Ordinal));
                if (item != null)
                {
                    item.ReminderAt = dueAt?.ToUniversalTime();
                    item.ReminderFired = false;
                    item.IsCompleted = false;
                    item.UpdatedAt = DateTimeOffset.UtcNow;
                    SaveToDiskLocked();
                    changed = true;
                }
            }
            LiveActivityHub.Shared.RemoveExternal(ReminderActivityId(id));
            if (changed)
            {
                CheckDueRemindersAndReschedule();
                NotesChanged?.Invoke();
            }
        }

        public void SnoozeReminder(string id, int minutes = 10)
        {
            SetReminder(id, DateTimeOffset.UtcNow.AddMinutes(minutes));
        }

        public void CheckDueRemindersAndReschedule()
        {
            if (_disposed) return;

            var now = DateTimeOffset.UtcNow;
            var toFire = new List<QuickNoteItem>();
            DateTimeOffset? earliestFuture = null;

            lock (_lock)
            {
                bool changed = false;
                foreach (var n in _notes)
                {
                    if (n.IsCompleted || !n.ReminderAt.HasValue || n.ReminderFired) continue;
                    if (n.ReminderAt.Value <= now.AddSeconds(1))
                    {
                        n.ReminderFired = true;
                        changed = true;
                        toFire.Add(n);
                    }
                    else if (!earliestFuture.HasValue || n.ReminderAt.Value < earliestFuture.Value)
                    {
                        earliestFuture = n.ReminderAt.Value;
                    }
                }
                if (changed) SaveToDiskLocked();

                _reminderTimer?.Dispose();
                _reminderTimer = null;
                if (earliestFuture.HasValue)
                {
                    double ms = Math.Clamp((earliestFuture.Value - now).TotalMilliseconds, 1000, int.MaxValue - 1000);
                    _reminderTimer = new Timer(_ => CheckDueRemindersAndReschedule(), null, (int)ms, Timeout.Infinite);
                }
            }

            foreach (var note in toFire)
            {
                FireReminderCapsule(note, now);
            }
            if (toFire.Count > 0) NotesChanged?.Invoke();
        }

        private void FireReminderCapsule(QuickNoteItem note, DateTimeOffset nowUtc)
        {
            try { SystemSounds.Asterisk.Play(); } catch { }

            int overdueMin = note.ReminderAt.HasValue ? Math.Max(0, (int)(nowUtc - note.ReminderAt.Value).TotalMinutes) : 0;
            string compact = overdueMin >= 1 ? $"超时{overdueMin}m" : "到点";
            string snippet = (note.Text ?? "").Replace('\r', ' ').Replace('\n', ' ').Trim();
            if (snippet.Length > 34) snippet = snippet[..34];

            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
            {
                Id = ReminderActivityId(note.Id),
                Source = LiveActivitySource.LocalApi,
                Priority = 98,
                Status = LiveActivityStatus.Waiting,
                IsIndeterminate = true,
                Title = $"提醒 · {snippet}",
                CompactText = compact,
                Icon = "bell",
                AccentHex = "#F59E0B",
                Actions = new[]
                {
                    new LiveActivityAction
                    {
                        Label = "推迟 10m",
                        Type = LiveActivityActionType.Callback,
                        CallbackId = $"note_snooze:{note.Id}",
                        Decision = "snooze",
                        AccentHex = "#64748B"
                    },
                    new LiveActivityAction
                    {
                        Label = "已完成",
                        Type = LiveActivityActionType.Callback,
                        CallbackId = $"note_done:{note.Id}",
                        Decision = "done",
                        AccentHex = "#22C55E"
                    }
                },
                UpdatedAt = nowUtc,
                ExpiresAt = nowUtc.AddMinutes(30),
                Dismissible = true
            });
        }

        private void RegisterLiveActivityCallbacks()
        {
            LiveActivityHub.Shared.RegisterCallbackHandler("note_snooze:", (cbId, _) =>
            {
                string id = cbId["note_snooze:".Length..];
                SnoozeReminder(id, 10);
            });
            LiveActivityHub.Shared.RegisterCallbackHandler("note_done:", (cbId, _) =>
            {
                string id = cbId["note_done:".Length..];
                MarkCompleted(id);
            });
        }

        private void OnPowerModeChanged(object? sender, PowerModeChangedEventArgs e)
        {
            if (e.Mode == PowerModes.Resume)
            {
                CheckDueRemindersAndReschedule();
            }
        }

        private static string ReminderActivityId(string noteId) => $"note.reminder.{noteId}";

        private void LoadFromDisk()
        {
            try
            {
                if (!File.Exists(_storagePath)) return;
                string json = File.ReadAllText(_storagePath, Encoding.UTF8);
                var items = JsonSerializer.Deserialize<List<QuickNoteItem>>(json, JsonOpts);
                if (items != null)
                {
                    lock (_lock)
                    {
                        _notes.Clear();
                        _notes.AddRange(items);
                    }
                }
            }
            catch { }
        }

        private void SaveToDiskLocked()
        {
            try
            {
                Directory.CreateDirectory(Path.GetDirectoryName(_storagePath)!);
                string tmp = _storagePath + ".tmp";
                File.WriteAllText(tmp, JsonSerializer.Serialize(_notes, JsonOpts), new UTF8Encoding(false));
                File.Move(tmp, _storagePath, overwrite: true);
            }
            catch { }
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            SystemEvents.PowerModeChanged -= OnPowerModeChanged;
            lock (_lock)
            {
                _reminderTimer?.Dispose();
                _reminderTimer = null;
            }
        }
    }
}
