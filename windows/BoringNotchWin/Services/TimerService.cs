using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Media;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Windows;
using System.Windows.Threading;

namespace BoringNotchWin.Services
{
    public enum TimerMode
    {
        Countdown = 0,
        Stopwatch = 1
    }

    public sealed class StopwatchLapItem
    {
        public string Id { get; set; } = Guid.NewGuid().ToString("N");
        public int Index { get; set; }
        public double SplitSeconds { get; set; }
        public double TotalSeconds { get; set; }
    }

    public sealed class TimerService
    {
        // IMPORTANT: Declare all static readonly fields BEFORE Shared singleton!
        private static readonly string DataFilePath = Path.Combine(AppPaths.LocalDataDir, "timer_state.json");
        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            WriteIndented = true,
            PropertyNameCaseInsensitive = true,
            Converters = { new JsonStringEnumConverter() }
        };
        private static readonly int[] DefaultPresets = new[] { 60, 300, 900, 1500, 2700 };

        public static readonly TimerService Shared = new();

        private readonly DispatcherTimer _tickTimer;
        private DateTime? _countdownEndUtc;
        private DateTime? _stopwatchStartUtc;
        private double _stopwatchAccumulated;
        private double _lastLapTotal;

        public TimerMode Mode { get; private set; } = TimerMode.Countdown;
        public bool SoundEnabled { get; private set; } = true;

        // Countdown state
        public double CountdownDuration { get; private set; } = 300;
        public double CountdownRemaining { get; private set; } = 300;
        public bool IsCountdownRunning { get; private set; }
        public bool IsCountdownCompleted { get; private set; }
        public IReadOnlyList<int> Presets => DefaultPresets;

        // Stopwatch state
        public double StopwatchElapsed { get; private set; }
        public bool IsStopwatchRunning { get; private set; }
        public List<StopwatchLapItem> StopwatchLaps { get; private set; } = new();

        // Derived convenience properties
        public bool IsAnyRunning => IsCountdownRunning || IsStopwatchRunning;
        public bool HasActiveActivity => IsCountdownRunning || IsCountdownCompleted || IsStopwatchRunning;
        public bool ShouldShowClosedBanner => IsCountdownRunning || IsCountdownCompleted || IsStopwatchRunning;
        public bool IsCountdownWarning => IsCountdownRunning && CountdownRemaining > 0 && CountdownRemaining <= 10.0;

        public double CountdownProgress
        {
            get
            {
                if (CountdownDuration <= 0) return 0;
                return Math.Clamp(CountdownRemaining / CountdownDuration, 0.0, 1.0);
            }
        }

        public string HeaderBadgeText
        {
            get
            {
                if (IsCountdownCompleted) return "时间到";
                if (IsCountdownRunning) return FormatCountdown(CountdownRemaining);
                if (IsStopwatchRunning) return FormatStopwatchShort(StopwatchElapsed);
                return "";
            }
        }

        public string ClosedBannerText
        {
            get
            {
                if (IsCountdownCompleted) return "倒计时结束";
                if (IsCountdownRunning) return $"倒计时 · {FormatCountdown(CountdownRemaining)}";
                if (IsStopwatchRunning) return $"秒表 · {FormatStopwatchShort(StopwatchElapsed)}";
                return "";
            }
        }

        public string? FastestLapId
        {
            get
            {
                if (StopwatchLaps.Count < 2) return null;
                return StopwatchLaps.OrderBy(l => l.SplitSeconds).FirstOrDefault()?.Id;
            }
        }

        public string? SlowestLapId
        {
            get
            {
                if (StopwatchLaps.Count < 2) return null;
                return StopwatchLaps.OrderByDescending(l => l.SplitSeconds).FirstOrDefault()?.Id;
            }
        }

        public event Action? StateChanged;
        public event Action? TickUpdated;

        private TimerService()
        {
            _tickTimer = new DispatcherTimer(DispatcherPriority.Render)
            {
                Interval = TimeSpan.FromMilliseconds(50)
            };
            _tickTimer.Tick += OnTick;

            LoadState();
            SyncTimerLoop();
        }

        // MARK: - Mode & Sound

        public void SetMode(TimerMode mode)
        {
            if (Mode == mode) return;
            Mode = mode;
            SaveState();
            RaiseStateChanged();
        }

        public void ToggleSound()
        {
            SoundEnabled = !SoundEnabled;
            SaveState();
            RaiseStateChanged();
        }

        // MARK: - Countdown Actions

        public void SelectPreset(int seconds)
        {
            int clamped = Math.Clamp(seconds, 5, 35999);
            IsCountdownRunning = false;
            IsCountdownCompleted = false;
            _countdownEndUtc = null;
            CountdownDuration = clamped;
            CountdownRemaining = clamped;
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        public void SetCustomDuration(int minutes, int seconds)
        {
            int total = Math.Clamp(minutes * 60 + seconds, 5, 35999);
            SelectPreset(total);
        }

        public void ToggleCountdown()
        {
            if (IsCountdownRunning)
            {
                PauseCountdown();
            }
            else
            {
                StartCountdown();
            }
        }

        public void StartCountdown()
        {
            if (IsCountdownCompleted || CountdownRemaining <= 0.05)
            {
                IsCountdownCompleted = false;
                CountdownRemaining = Math.Max(5, CountdownDuration);
            }
            _countdownEndUtc = DateTime.UtcNow.AddSeconds(CountdownRemaining);
            IsCountdownRunning = true;
            IsCountdownCompleted = false;
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        public void PauseCountdown()
        {
            if (!IsCountdownRunning) return;
            RefreshLiveValues();
            IsCountdownRunning = false;
            _countdownEndUtc = null;
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        public void ResetCountdown()
        {
            IsCountdownRunning = false;
            IsCountdownCompleted = false;
            _countdownEndUtc = null;
            CountdownRemaining = CountdownDuration;
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        public void AddOneMinute()
        {
            if (IsCountdownCompleted)
            {
                IsCountdownCompleted = false;
                CountdownDuration = 60;
                CountdownRemaining = 60;
                _countdownEndUtc = DateTime.UtcNow.AddSeconds(60);
                IsCountdownRunning = true;
            }
            else if (IsCountdownRunning && _countdownEndUtc.HasValue)
            {
                _countdownEndUtc = _countdownEndUtc.Value.AddSeconds(60);
                CountdownDuration += 60;
                RefreshLiveValues();
            }
            else
            {
                CountdownDuration = Math.Min(35999, CountdownDuration + 60);
                CountdownRemaining = Math.Min(35999, CountdownRemaining + 60);
            }
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        public void DismissCompleted()
        {
            IsCountdownCompleted = false;
            IsCountdownRunning = false;
            _countdownEndUtc = null;
            CountdownRemaining = CountdownDuration;
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        // MARK: - Stopwatch Actions

        public void ToggleStopwatch()
        {
            if (IsStopwatchRunning)
            {
                PauseStopwatch();
            }
            else
            {
                StartStopwatch();
            }
        }

        public void StartStopwatch()
        {
            if (IsStopwatchRunning) return;
            _stopwatchStartUtc = DateTime.UtcNow;
            IsStopwatchRunning = true;
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        public void PauseStopwatch()
        {
            if (!IsStopwatchRunning) return;
            RefreshLiveValues();
            _stopwatchAccumulated = StopwatchElapsed;
            _stopwatchStartUtc = null;
            IsStopwatchRunning = false;
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        public void RecordLap()
        {
            RefreshLiveValues();
            if (StopwatchElapsed <= 0.01) return;
            double split = Math.Max(0, StopwatchElapsed - _lastLapTotal);
            _lastLapTotal = StopwatchElapsed;
            StopwatchLaps.Insert(0, new StopwatchLapItem
            {
                Index = StopwatchLaps.Count + 1,
                SplitSeconds = split,
                TotalSeconds = StopwatchElapsed
            });
            if (StopwatchLaps.Count > 100)
            {
                StopwatchLaps.RemoveRange(100, StopwatchLaps.Count - 100);
            }
            SaveState();
            RaiseStateChanged();
        }

        public void ResetStopwatch()
        {
            IsStopwatchRunning = false;
            _stopwatchStartUtc = null;
            _stopwatchAccumulated = 0;
            StopwatchElapsed = 0;
            _lastLapTotal = 0;
            StopwatchLaps.Clear();
            SyncTimerLoop();
            SaveState();
            RaiseStateChanged();
        }

        // MARK: - Zero-Idle Tick Loop

        private void SyncTimerLoop()
        {
            if (IsCountdownRunning || IsStopwatchRunning)
            {
                if (!_tickTimer.IsEnabled)
                {
                    _tickTimer.Start();
                }
            }
            else
            {
                if (_tickTimer.IsEnabled)
                {
                    _tickTimer.Stop();
                }
            }
        }

        private void OnTick(object? sender, EventArgs e)
        {
            bool completedNow = RefreshLiveValues();
            if (completedNow)
            {
                SyncTimerLoop();
                SaveState();
                PlayCompletionSound();
                RaiseStateChanged();
            }
            else
            {
                TickUpdated?.Invoke();
            }
        }

        private bool RefreshLiveValues()
        {
            bool completedNow = false;

            if (IsCountdownRunning && _countdownEndUtc.HasValue)
            {
                double rem = (_countdownEndUtc.Value - DateTime.UtcNow).TotalSeconds;
                if (rem <= 0)
                {
                    CountdownRemaining = 0;
                    IsCountdownRunning = false;
                    IsCountdownCompleted = true;
                    _countdownEndUtc = null;
                    completedNow = true;
                }
                else
                {
                    CountdownRemaining = rem;
                }
            }

            if (IsStopwatchRunning && _stopwatchStartUtc.HasValue)
            {
                StopwatchElapsed = _stopwatchAccumulated + Math.Max(0, (DateTime.UtcNow - _stopwatchStartUtc.Value).TotalSeconds);
            }

            return completedNow;
        }

        private void PlayCompletionSound()
        {
            if (!SoundEnabled) return;
            try
            {
                SystemSounds.Exclamation.Play();
            }
            catch { }
        }

        private void RaiseStateChanged()
        {
            StateChanged?.Invoke();
            TickUpdated?.Invoke();
        }

        // MARK: - Formatting

        public static string FormatCountdown(double seconds)
        {
            int total = Math.Max(0, (int)Math.Ceiling(seconds));
            int h = total / 3600;
            int m = (total % 3600) / 60;
            int s = total % 60;
            return h > 0 ? $"{h}:{m:00}:{s:00}" : $"{m:00}:{s:00}";
        }

        public static string FormatStopwatch(double seconds)
        {
            double clamped = Math.Max(0, seconds);
            int totalCentis = (int)Math.Floor(clamped * 100.0);
            int h = totalCentis / 360000;
            int m = (totalCentis % 360000) / 6000;
            int s = (totalCentis % 6000) / 100;
            int cs = totalCentis % 100;
            return h > 0 ? $"{h}:{m:00}:{s:00}.{cs:00}" : $"{m:00}:{s:00}.{cs:00}";
        }

        public static string FormatStopwatchShort(double seconds)
        {
            int total = Math.Max(0, (int)Math.Floor(seconds));
            int h = total / 3600;
            int m = (total % 3600) / 60;
            int s = total % 60;
            return h > 0 ? $"{h}:{m:00}:{s:00}" : $"{m:00}:{s:00}";
        }

        // MARK: - Persistence

        private sealed class PersistedTimerState
        {
            public TimerMode Mode { get; set; } = TimerMode.Countdown;
            public bool SoundEnabled { get; set; } = true;
            public double CountdownDuration { get; set; } = 300;
            public double CountdownRemaining { get; set; } = 300;
            public bool IsCountdownRunning { get; set; }
            public long? CountdownEndUnixMs { get; set; }
            public double StopwatchAccumulated { get; set; }
            public double LastLapTotal { get; set; }
            public List<StopwatchLapItem> StopwatchLaps { get; set; } = new();
        }

        private void LoadState()
        {
            try
            {
                if (!File.Exists(DataFilePath)) return;
                string json = File.ReadAllText(DataFilePath);
                var data = JsonSerializer.Deserialize<PersistedTimerState>(json, JsonOpts);
                if (data == null) return;

                Mode = data.Mode;
                SoundEnabled = data.SoundEnabled;
                CountdownDuration = Math.Clamp(data.CountdownDuration, 5, 35999);
                _stopwatchAccumulated = Math.Max(0, data.StopwatchAccumulated);
                StopwatchElapsed = _stopwatchAccumulated;
                _lastLapTotal = Math.Max(0, data.LastLapTotal);
                StopwatchLaps = data.StopwatchLaps ?? new List<StopwatchLapItem>();

                if (data.IsCountdownRunning && data.CountdownEndUnixMs.HasValue)
                {
                    var endUtc = DateTimeOffset.FromUnixTimeMilliseconds(data.CountdownEndUnixMs.Value).UtcDateTime;
                    double rem = (endUtc - DateTime.UtcNow).TotalSeconds;
                    if (rem > 0.2)
                    {
                        _countdownEndUtc = endUtc;
                        CountdownRemaining = rem;
                        IsCountdownRunning = true;
                        IsCountdownCompleted = false;
                    }
                    else
                    {
                        CountdownRemaining = 0;
                        IsCountdownRunning = false;
                        IsCountdownCompleted = true;
                    }
                }
                else
                {
                    CountdownRemaining = Math.Clamp(data.CountdownRemaining, 0, CountdownDuration);
                    if (CountdownRemaining <= 0) CountdownRemaining = CountdownDuration;
                }
            }
            catch { }
        }

        private void SaveState()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                var payload = new PersistedTimerState
                {
                    Mode = Mode,
                    SoundEnabled = SoundEnabled,
                    CountdownDuration = CountdownDuration,
                    CountdownRemaining = CountdownRemaining,
                    IsCountdownRunning = IsCountdownRunning,
                    CountdownEndUnixMs = _countdownEndUtc.HasValue
                        ? new DateTimeOffset(_countdownEndUtc.Value, TimeSpan.Zero).ToUnixTimeMilliseconds()
                        : null,
                    StopwatchAccumulated = IsStopwatchRunning ? StopwatchElapsed : _stopwatchAccumulated,
                    LastLapTotal = _lastLapTotal,
                    StopwatchLaps = StopwatchLaps
                };
                string tmp = DataFilePath + ".tmp";
                File.WriteAllText(tmp, JsonSerializer.Serialize(payload, JsonOpts));
                File.Move(tmp, DataFilePath, overwrite: true);
            }
            catch { }
        }
    }
}
