using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Media;
using System.Text.Json;
using System.Threading;
using System.Windows.Media;

namespace BoringNotchWin.Services
{
    public enum LingYuTimerMode
    {
        Countdown = 0,
        Stopwatch = 1
    }

    public enum CountdownPhase
    {
        Idle = 0,
        Running = 1,
        Paused = 2,
        Completed = 3
    }

    public enum StopwatchPhase
    {
        Idle = 0,
        Running = 1,
        Paused = 2
    }

    public sealed class StopwatchLapItem
    {
        public string Id { get; set; } = Guid.NewGuid().ToString("N");
        public int Index { get; set; }
        public double LapSeconds { get; set; }
        public double TotalSeconds { get; set; }
        public DateTimeOffset TimestampUtc { get; set; } = DateTimeOffset.UtcNow;
    }

    internal sealed class TimerPersistedState
    {
        public LingYuTimerMode ActiveMode { get; set; } = LingYuTimerMode.Countdown;
        public double CountdownTotalSeconds { get; set; } = 300;
        public double CountdownRemainingSnapshot { get; set; } = 300;
        public long? CountdownTargetUtcMs { get; set; }
        public CountdownPhase CountdownPhase { get; set; } = CountdownPhase.Idle;
        public StopwatchPhase StopwatchPhase { get; set; } = StopwatchPhase.Idle;
        public double StopwatchAccumulatedSeconds { get; set; }
        public long? StopwatchStartUtcMs { get; set; }
        public List<StopwatchLapItem>? Laps { get; set; }
    }

    public sealed class TimerService
    {
        // IMPORTANT: All static readonly fields MUST be declared BEFORE `Shared` to prevent TypeInitializationException!
        private static readonly JsonSerializerOptions JsonOpts = new() { WriteIndented = true };
        private static readonly object StateLock = new();
        private static readonly string PersistPath = Path.Combine(AppPaths.LocalDataDir, "timer_state.json");

        public static readonly (string Label, double Seconds)[] Presets =
        {
            ("1分", 60),
            ("3分", 180),
            ("5分", 300),
            ("10分", 600),
            ("15分", 900),
            ("25分", 1500)
        };

        public static TimerService Shared { get; } = new TimerService();

        public event Action? StateChanged;
        public event Action? PresetSelected;

        private LingYuTimerMode _activeMode = LingYuTimerMode.Countdown;
        private double _countdownTotalSeconds = 300;
        private double _countdownRemainingSnapshot = 300;
        private DateTimeOffset? _countdownTargetUtc;
        private CountdownPhase _countdownPhase = CountdownPhase.Idle;

        private StopwatchPhase _stopwatchPhase = StopwatchPhase.Idle;
        private double _stopwatchAccumulatedSeconds;
        private DateTimeOffset? _stopwatchStartUtc;
        private readonly List<StopwatchLapItem> _laps = new();

        private Timer? _watchTimer;
        private Timer? _alarmTimer;
        private int _alarmRingsRemaining;
        private int _lastVisualBucket;

        private TimerService()
        {
            LoadFromDisk();
            UpdateWatchTimerLocked();
        }

        public LingYuTimerMode ActiveMode
        {
            get { lock (StateLock) return _activeMode; }
            set
            {
                bool changed = false;
                lock (StateLock)
                {
                    if (_activeMode != value)
                    {
                        _activeMode = value;
                        changed = true;
                        SaveToDiskLocked();
                    }
                }
                if (changed) RaiseStateChanged();
            }
        }

        public CountdownPhase CountdownPhase { get { lock (StateLock) return _countdownPhase; } }
        public StopwatchPhase StopwatchPhase { get { lock (StateLock) return _stopwatchPhase; } }
        public double CountdownTotalSeconds { get { lock (StateLock) return _countdownTotalSeconds; } }

        public bool IsCountdownRunning { get { lock (StateLock) return _countdownPhase == CountdownPhase.Running; } }
        public bool IsCountdownPaused { get { lock (StateLock) return _countdownPhase == CountdownPhase.Paused; } }
        public bool IsCountdownCompleted { get { lock (StateLock) return _countdownPhase == CountdownPhase.Completed; } }
        public bool IsCountdownActive { get { lock (StateLock) return _countdownPhase != CountdownPhase.Idle; } }

        public bool IsStopwatchRunning { get { lock (StateLock) return _stopwatchPhase == StopwatchPhase.Running; } }
        public bool IsStopwatchPaused { get { lock (StateLock) return _stopwatchPhase == StopwatchPhase.Paused; } }
        public bool IsStopwatchActive { get { lock (StateLock) return _stopwatchPhase != StopwatchPhase.Idle; } }

        public bool HasRunningTimer
        {
            get
            {
                lock (StateLock)
                {
                    return _countdownPhase == CountdownPhase.Running
                        || _countdownPhase == CountdownPhase.Completed
                        || _stopwatchPhase == StopwatchPhase.Running;
                }
            }
        }

        public bool HasActiveTimer
        {
            get
            {
                lock (StateLock)
                {
                    return _countdownPhase != CountdownPhase.Idle || _stopwatchPhase != StopwatchPhase.Idle;
                }
            }
        }

        public bool HasBothActive
        {
            get
            {
                lock (StateLock)
                {
                    return _countdownPhase != CountdownPhase.Idle && _stopwatchPhase != StopwatchPhase.Idle;
                }
            }
        }

        public IReadOnlyList<StopwatchLapItem> GetLapsSnapshot()
        {
            lock (StateLock)
            {
                return _laps.ToList();
            }
        }

        public double GetCountdownRemainingSeconds(DateTimeOffset? nowUtc = null)
        {
            var now = nowUtc ?? DateTimeOffset.UtcNow;
            lock (StateLock)
            {
                return GetCountdownRemainingLocked(now);
            }
        }

        public double GetCountdownProgress(DateTimeOffset? nowUtc = null)
        {
            var now = nowUtc ?? DateTimeOffset.UtcNow;
            lock (StateLock)
            {
                if (_countdownTotalSeconds <= 0) return 0;
                if (_countdownPhase == CountdownPhase.Completed) return 0;
                double rem = GetCountdownRemainingLocked(now);
                return Math.Clamp(rem / _countdownTotalSeconds, 0, 1);
            }
        }

        public bool IsCountdownCritical(DateTimeOffset? nowUtc = null)
        {
            var now = nowUtc ?? DateTimeOffset.UtcNow;
            lock (StateLock)
            {
                if (_countdownPhase != CountdownPhase.Running) return false;
                double rem = GetCountdownRemainingLocked(now);
                return rem > 0 && rem <= 10.0;
            }
        }

        public bool IsCountdownWarning(DateTimeOffset? nowUtc = null)
        {
            var now = nowUtc ?? DateTimeOffset.UtcNow;
            lock (StateLock)
            {
                if (_countdownPhase != CountdownPhase.Running) return false;
                double rem = GetCountdownRemainingLocked(now);
                double threshold = Math.Max(10.0, Math.Min(60.0, _countdownTotalSeconds * 0.2));
                return rem > 10.0 && rem <= threshold;
            }
        }

        public double GetStopwatchElapsedSeconds(DateTimeOffset? nowUtc = null)
        {
            var now = nowUtc ?? DateTimeOffset.UtcNow;
            lock (StateLock)
            {
                return GetStopwatchElapsedLocked(now);
            }
        }

        public double GetStopwatchRingProgress(DateTimeOffset? nowUtc = null)
        {
            double elapsed = GetStopwatchElapsedSeconds(nowUtc);
            if (elapsed <= 0) return 0;
            return (elapsed % 60.0) / 60.0;
        }

        public LingYuTimerMode GetPrimaryClosedMode(DateTimeOffset? nowUtc = null)
        {
            var now = nowUtc ?? DateTimeOffset.UtcNow;
            lock (StateLock)
            {
                if (_countdownPhase == CountdownPhase.Completed) return LingYuTimerMode.Countdown;
                if (_countdownPhase == CountdownPhase.Running && GetCountdownRemainingLocked(now) <= 10.0)
                    return LingYuTimerMode.Countdown;
                bool cdRun = _countdownPhase == CountdownPhase.Running;
                bool swRun = _stopwatchPhase == StopwatchPhase.Running;
                if (cdRun && !swRun) return LingYuTimerMode.Countdown;
                if (swRun && !cdRun) return LingYuTimerMode.Stopwatch;
                if (cdRun && swRun) return _activeMode;
                if (_countdownPhase != CountdownPhase.Idle && _stopwatchPhase == StopwatchPhase.Idle)
                    return LingYuTimerMode.Countdown;
                if (_stopwatchPhase != StopwatchPhase.Idle && _countdownPhase == CountdownPhase.Idle)
                    return LingYuTimerMode.Stopwatch;
                return _activeMode;
            }
        }

        public Color GetSemanticAccentColor(LingYuTimerMode mode, DateTimeOffset? nowUtc = null)
        {
            var now = nowUtc ?? DateTimeOffset.UtcNow;
            if (mode == LingYuTimerMode.Countdown)
            {
                var phase = CountdownPhase;
                if (phase == CountdownPhase.Completed || IsCountdownCritical(now))
                    return Color.FromRgb(239, 68, 68);   // Coral Red
                if (phase == CountdownPhase.Paused || IsCountdownWarning(now))
                    return Color.FromRgb(245, 158, 11);  // Warm Amber
                return Color.FromRgb(56, 189, 248);      // Sky Cyan
            }
            else
            {
                return StopwatchPhase == StopwatchPhase.Paused
                    ? Color.FromRgb(245, 158, 11)
                    : Color.FromRgb(52, 211, 153);       // Emerald Mint
            }
        }

        public Color GetTabIndicatorColor()
        {
            var now = DateTimeOffset.UtcNow;
            if (IsCountdownCompleted || IsCountdownCritical(now))
                return Color.FromRgb(239, 68, 68);
            if (IsCountdownWarning(now))
                return Color.FromRgb(245, 158, 11);
            if (IsCountdownRunning)
                return Color.FromRgb(56, 189, 248);
            if (IsStopwatchRunning)
                return Color.FromRgb(52, 211, 153);
            return Color.FromRgb(245, 158, 11);
        }

        public string GetClosedDisplayText(DateTimeOffset? nowUtc = null)
        {
            var now = nowUtc ?? DateTimeOffset.UtcNow;
            var mode = GetPrimaryClosedMode(now);
            if (mode == LingYuTimerMode.Countdown)
            {
                if (IsCountdownCompleted) return "时间到";
                return FormatCountdown(GetCountdownRemainingSeconds(now));
            }
            return FormatStopwatch(GetStopwatchElapsedSeconds(now), includeCentiseconds: false);
        }

        public static string FormatCountdown(double seconds)
        {
            int clamped = Math.Max(0, (int)Math.Ceiling(seconds - 0.001));
            int h = clamped / 3600;
            int m = (clamped % 3600) / 60;
            int s = clamped % 60;
            return h > 0 ? $"{h}:{m:D2}:{s:D2}" : $"{m:D2}:{s:D2}";
        }

        public static string FormatStopwatch(double seconds, bool includeCentiseconds = true)
        {
            double clamped = Math.Max(0, seconds);
            long totalCentis = (long)(clamped * 100.0);
            int centis = (int)(totalCentis % 100);
            long totalSecs = totalCentis / 100;
            long h = totalSecs / 3600;
            long m = (totalSecs % 3600) / 60;
            long s = totalSecs % 60;
            if (!includeCentiseconds || h > 0)
            {
                return h > 0 ? $"{h}:{m:D2}:{s:D2}" : $"{m:D2}:{s:D2}";
            }
            return $"{m:D2}:{s:D2}.{centis:D2}";
        }

        // MARK: - Countdown Actions

        public void SelectPreset(double seconds, bool autoStart = false)
        {
            double clamped = Math.Clamp(seconds, 1, 86399);
            lock (StateLock)
            {
                StopAlarmLocked();
                _countdownTotalSeconds = clamped;
                _countdownRemainingSnapshot = clamped;
                _countdownTargetUtc = null;
                _countdownPhase = CountdownPhase.Idle;
                if (autoStart)
                {
                    _countdownTargetUtc = DateTimeOffset.UtcNow.AddSeconds(clamped);
                    _countdownPhase = CountdownPhase.Running;
                }
                UpdateWatchTimerLocked();
                SaveToDiskLocked();
            }
            PresetSelected?.Invoke();
            RaiseStateChanged();
        }

        public void SetCustomDuration(int hours, int minutes, int seconds, bool autoStart = false)
        {
            double total = Math.Max(0, hours) * 3600.0 + Math.Max(0, minutes) * 60.0 + Math.Max(0, seconds);
            if (total < 1) return;
            SelectPreset(total, autoStart);
        }

        public void ToggleCountdown()
        {
            lock (StateLock)
            {
                if (_countdownPhase == CountdownPhase.Running)
                {
                    _countdownRemainingSnapshot = GetCountdownRemainingLocked(DateTimeOffset.UtcNow);
                    _countdownTargetUtc = null;
                    _countdownPhase = CountdownPhase.Paused;
                }
                else
                {
                    StopAlarmLocked();
                    double rem = (_countdownPhase == CountdownPhase.Completed || _countdownRemainingSnapshot <= 0.05)
                        ? Math.Max(1, _countdownTotalSeconds)
                        : _countdownRemainingSnapshot;
                    _countdownRemainingSnapshot = rem;
                    _countdownTargetUtc = DateTimeOffset.UtcNow.AddSeconds(rem);
                    _countdownPhase = CountdownPhase.Running;
                }
                UpdateWatchTimerLocked();
                SaveToDiskLocked();
            }
            RaiseStateChanged();
        }

        public void ResetCountdown()
        {
            lock (StateLock)
            {
                StopAlarmLocked();
                _countdownTargetUtc = null;
                _countdownRemainingSnapshot = Math.Max(1, _countdownTotalSeconds);
                _countdownPhase = CountdownPhase.Idle;
                UpdateWatchTimerLocked();
                SaveToDiskLocked();
            }
            RaiseStateChanged();
        }

        public void ExtendCountdown(double extraSeconds = 60)
        {
            double add = Math.Max(1, extraSeconds);
            bool triggerPresetPulse = false;
            lock (StateLock)
            {
                StopAlarmLocked();
                var now = DateTimeOffset.UtcNow;
                switch (_countdownPhase)
                {
                    case CountdownPhase.Running:
                    {
                        double rem = GetCountdownRemainingLocked(now) + add;
                        _countdownTotalSeconds = Math.Max(_countdownTotalSeconds, rem);
                        _countdownRemainingSnapshot = rem;
                        _countdownTargetUtc = now.AddSeconds(rem);
                        break;
                    }
                    case CountdownPhase.Paused:
                    {
                        double rem = _countdownRemainingSnapshot + add;
                        _countdownTotalSeconds = Math.Max(_countdownTotalSeconds, rem);
                        _countdownRemainingSnapshot = rem;
                        break;
                    }
                    case CountdownPhase.Completed:
                    {
                        _countdownTotalSeconds = Math.Max(_countdownTotalSeconds, add);
                        _countdownRemainingSnapshot = add;
                        _countdownTargetUtc = now.AddSeconds(add);
                        _countdownPhase = CountdownPhase.Running;
                        break;
                    }
                    case CountdownPhase.Idle:
                    {
                        _countdownTotalSeconds = Math.Min(86399, _countdownTotalSeconds + add);
                        _countdownRemainingSnapshot = _countdownTotalSeconds;
                        triggerPresetPulse = true;
                        break;
                    }
                }
                UpdateWatchTimerLocked();
                SaveToDiskLocked();
            }
            if (triggerPresetPulse) PresetSelected?.Invoke();
            RaiseStateChanged();
        }

        public void DismissCompletedCountdown()
        {
            lock (StateLock)
            {
                StopAlarmLocked();
                _countdownTargetUtc = null;
                _countdownRemainingSnapshot = Math.Max(1, _countdownTotalSeconds);
                _countdownPhase = CountdownPhase.Idle;
                UpdateWatchTimerLocked();
                SaveToDiskLocked();
            }
            RaiseStateChanged();
        }

        // MARK: - Stopwatch Actions

        public void ToggleStopwatch()
        {
            lock (StateLock)
            {
                if (_stopwatchPhase == StopwatchPhase.Running)
                {
                    _stopwatchAccumulatedSeconds = GetStopwatchElapsedLocked(DateTimeOffset.UtcNow);
                    _stopwatchStartUtc = null;
                    _stopwatchPhase = StopwatchPhase.Paused;
                }
                else
                {
                    _stopwatchStartUtc = DateTimeOffset.UtcNow;
                    _stopwatchPhase = StopwatchPhase.Running;
                }
                UpdateWatchTimerLocked();
                SaveToDiskLocked();
            }
            RaiseStateChanged();
        }

        public void ResetStopwatch()
        {
            lock (StateLock)
            {
                _stopwatchAccumulatedSeconds = 0;
                _stopwatchStartUtc = null;
                _stopwatchPhase = StopwatchPhase.Idle;
                _laps.Clear();
                UpdateWatchTimerLocked();
                SaveToDiskLocked();
            }
            RaiseStateChanged();
        }

        public void RecordLap()
        {
            bool recorded = false;
            lock (StateLock)
            {
                if (_stopwatchPhase == StopwatchPhase.Running || _stopwatchPhase == StopwatchPhase.Paused)
                {
                    double total = GetStopwatchElapsedLocked(DateTimeOffset.UtcNow);
                    double prevTotal = _laps.Count > 0 ? _laps[0].TotalSeconds : 0;
                    double delta = Math.Max(0, total - prevTotal);
                    int nextIdx = _laps.Count > 0 ? _laps[0].Index + 1 : 1;
                    _laps.Insert(0, new StopwatchLapItem
                    {
                        Index = nextIdx,
                        LapSeconds = delta,
                        TotalSeconds = total,
                        TimestampUtc = DateTimeOffset.UtcNow
                    });
                    if (_laps.Count > 50)
                    {
                        _laps.RemoveRange(50, _laps.Count - 50);
                    }
                    SaveToDiskLocked();
                    recorded = true;
                }
            }
            if (recorded) RaiseStateChanged();
        }

        // MARK: - Watchdog & Gentle Chime

        private double GetCountdownRemainingLocked(DateTimeOffset nowUtc)
        {
            return _countdownPhase switch
            {
                CountdownPhase.Running when _countdownTargetUtc.HasValue =>
                    Math.Max(0, (_countdownTargetUtc.Value - nowUtc).TotalSeconds),
                CountdownPhase.Completed => 0,
                _ => Math.Max(0, _countdownRemainingSnapshot)
            };
        }

        private double GetStopwatchElapsedLocked(DateTimeOffset nowUtc)
        {
            return _stopwatchPhase switch
            {
                StopwatchPhase.Running when _stopwatchStartUtc.HasValue =>
                    Math.Max(0, _stopwatchAccumulatedSeconds + (nowUtc - _stopwatchStartUtc.Value).TotalSeconds),
                StopwatchPhase.Paused => Math.Max(0, _stopwatchAccumulatedSeconds),
                _ => 0
            };
        }

        private void UpdateWatchTimerLocked()
        {
            bool needsWatch = _countdownPhase == CountdownPhase.Running || _stopwatchPhase == StopwatchPhase.Running;
            if (needsWatch)
            {
                _watchTimer ??= new Timer(OnWatchTick, null, 250, 250);
            }
            else
            {
                _watchTimer?.Dispose();
                _watchTimer = null;
            }
        }

        private void OnWatchTick(object? state)
        {
            try
            {
                bool shouldNotify = false;
                var now = DateTimeOffset.UtcNow;
                lock (StateLock)
                {
                    if (_countdownPhase == CountdownPhase.Running)
                    {
                        double rem = GetCountdownRemainingLocked(now);
                        if (rem <= 0.02)
                        {
                            _countdownRemainingSnapshot = 0;
                            _countdownTargetUtc = null;
                            _countdownPhase = CountdownPhase.Completed;
                            UpdateWatchTimerLocked();
                            SaveToDiskLocked();
                            StartGentleAlarmLocked();
                            shouldNotify = true;
                        }
                        else
                        {
                            double warnThreshold = Math.Max(10.0, Math.Min(60.0, _countdownTotalSeconds * 0.2));
                            int bucket = rem <= 10.0 ? 2 : (rem <= warnThreshold ? 1 : 0);
                            if (bucket != _lastVisualBucket)
                            {
                                _lastVisualBucket = bucket;
                                shouldNotify = true;
                            }
                        }
                    }
                }
                if (shouldNotify) RaiseStateChanged();
            }
            catch { }
        }

        private void StartGentleAlarmLocked()
        {
            StopAlarmLocked();
            _alarmRingsRemaining = 3;
            PlayChimeSafe();
            _alarmRingsRemaining--;
            if (_alarmRingsRemaining > 0)
            {
                _alarmTimer = new Timer(_ =>
                {
                    try
                    {
                        lock (StateLock)
                        {
                            if (_countdownPhase != CountdownPhase.Completed || _alarmRingsRemaining <= 0)
                            {
                                StopAlarmLocked();
                                return;
                            }
                            _alarmRingsRemaining--;
                        }
                        PlayChimeSafe();
                    }
                    catch { }
                }, null, 1650, 1650);
            }
        }

        private void StopAlarmLocked()
        {
            try { _alarmTimer?.Dispose(); } catch { }
            _alarmTimer = null;
            _alarmRingsRemaining = 0;
        }

        private static void PlayChimeSafe()
        {
            try { SystemSounds.Asterisk.Play(); } catch { }
        }

        private void RaiseStateChanged()
        {
            try { StateChanged?.Invoke(); } catch { }
        }

        // MARK: - Persistence

        private void SaveToDiskLocked()
        {
            try
            {
                string? dir = Path.GetDirectoryName(PersistPath);
                if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
                var dto = new TimerPersistedState
                {
                    ActiveMode = _activeMode,
                    CountdownTotalSeconds = _countdownTotalSeconds,
                    CountdownRemainingSnapshot = _countdownRemainingSnapshot,
                    CountdownTargetUtcMs = _countdownTargetUtc?.ToUnixTimeMilliseconds(),
                    CountdownPhase = _countdownPhase,
                    StopwatchPhase = _stopwatchPhase,
                    StopwatchAccumulatedSeconds = _stopwatchAccumulatedSeconds,
                    StopwatchStartUtcMs = _stopwatchStartUtc?.ToUnixTimeMilliseconds(),
                    Laps = _laps.ToList()
                };
                string json = JsonSerializer.Serialize(dto, JsonOpts);
                File.WriteAllText(PersistPath, json);
            }
            catch { }
        }

        private void LoadFromDisk()
        {
            try
            {
                if (!File.Exists(PersistPath)) return;
                string json = File.ReadAllText(PersistPath);
                var dto = JsonSerializer.Deserialize<TimerPersistedState>(json);
                if (dto == null) return;

                var now = DateTimeOffset.UtcNow;
                lock (StateLock)
                {
                    _activeMode = Enum.IsDefined(typeof(LingYuTimerMode), dto.ActiveMode)
                        ? dto.ActiveMode
                        : LingYuTimerMode.Countdown;
                    _countdownTotalSeconds = Math.Clamp(dto.CountdownTotalSeconds <= 0 ? 300 : dto.CountdownTotalSeconds, 1, 86399);
                    _countdownRemainingSnapshot = Math.Clamp(dto.CountdownRemainingSnapshot, 0, _countdownTotalSeconds);
                    _stopwatchAccumulatedSeconds = Math.Max(0, dto.StopwatchAccumulatedSeconds);
                    _laps.Clear();
                    if (dto.Laps != null)
                    {
                        _laps.AddRange(dto.Laps.Take(50));
                    }

                    switch (dto.CountdownPhase)
                    {
                        case CountdownPhase.Running when dto.CountdownTargetUtcMs.HasValue:
                        {
                            var target = DateTimeOffset.FromUnixTimeMilliseconds(dto.CountdownTargetUtcMs.Value);
                            double rem = (target - now).TotalSeconds;
                            if (rem > 0.2)
                            {
                                _countdownTargetUtc = target;
                                _countdownRemainingSnapshot = rem;
                                _countdownPhase = CountdownPhase.Running;
                            }
                            else
                            {
                                _countdownTargetUtc = null;
                                _countdownRemainingSnapshot = 0;
                                _countdownPhase = CountdownPhase.Completed;
                            }
                            break;
                        }
                        case CountdownPhase.Paused when _countdownRemainingSnapshot > 0.05:
                            _countdownTargetUtc = null;
                            _countdownPhase = CountdownPhase.Paused;
                            break;
                        case CountdownPhase.Completed:
                            _countdownTargetUtc = null;
                            _countdownRemainingSnapshot = 0;
                            _countdownPhase = CountdownPhase.Completed;
                            break;
                        default:
                            _countdownTargetUtc = null;
                            _countdownRemainingSnapshot = _countdownTotalSeconds;
                            _countdownPhase = CountdownPhase.Idle;
                            break;
                    }

                    switch (dto.StopwatchPhase)
                    {
                        case StopwatchPhase.Running when dto.StopwatchStartUtcMs.HasValue:
                            _stopwatchStartUtc = DateTimeOffset.FromUnixTimeMilliseconds(dto.StopwatchStartUtcMs.Value);
                            _stopwatchPhase = StopwatchPhase.Running;
                            break;
                        case StopwatchPhase.Paused when _stopwatchAccumulatedSeconds > 0:
                            _stopwatchStartUtc = null;
                            _stopwatchPhase = StopwatchPhase.Paused;
                            break;
                        default:
                            _stopwatchStartUtc = null;
                            _stopwatchPhase = StopwatchPhase.Idle;
                            break;
                    }
                }
            }
            catch { }
        }
    }
}
