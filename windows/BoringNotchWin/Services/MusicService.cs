using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using Windows.Media.Control;
using Windows.Storage.Streams;

namespace BoringNotchWin.Services
{
    public sealed partial class MusicService : IDisposable
    {
        private static readonly (string ProcessName, string DisplayName)[] DomesticPlayers =
        {
            ("cloudmusic", "网易云音乐"),
            ("QQMusic", "QQ音乐"),
            ("KuGou", "酷狗音乐"),
            ("kugou", "酷狗音乐")
        };

        private static readonly string[] DedicatedMusicAppTokens =
        {
            "cloudmusic", "orpheus", "网易云",
            "qqmusic", "qq音乐",
            "kugou", "酷狗",
            "kuwo", "酷我",
            "spotify",
            "applemusic", "apple music", "com.apple.music", "itunes",
            "sodamusic", "汽水音乐", "bytedance.luna",
            "tidal", "qobuz", "deezer", "amazon.music", "amazonmusic",
            "lx-music", "lxmusic", "yesplaymusic", "youtube-music", "ytmdesktop",
            "foobar2000", "musicbee", "aimp", "dopamine", "cider", "plexamp",
            "roon", "migu", "saltplayer", "audirvana"
        };

        public static MusicService Shared { get; } = new MusicService();

        private GlobalSystemMediaTransportControlsSessionManager? _sessionManager;
        private GlobalSystemMediaTransportControlsSession? _activeSession;
        private Timer? _pollTimer;
        private long _interactiveUntil;
        private void BoostSampling()
        {
            Interlocked.Exchange(ref _interactiveUntil, Environment.TickCount64 + 3000);
            ScheduleNextRead();
        }

        // One-shot scheduling avoids overlapping WinRT/NetEase reads on slow machines.
        private void ScheduleNextRead()
        {
            if (_disposed) return;
            var t = CurrentTrack;
            int delay = Environment.TickCount64 < Interlocked.Read(ref _interactiveUntil) ? 200
                : !t.HasTrack ? 2000 : !t.IsPlaying ? 900
                : t.HasExactTimeline && !_usingFallbackWindowPlayer ? 500 : 250;
            try { _pollTimer?.Change(delay, Timeout.Infinite); }
            catch (ObjectDisposedException) { }
        }
        private int _pollingGate;
        private int _playPauseGate;
        private bool _windowPaused;
        private readonly NetEaseProgress _netease = new();
        private readonly PlaybackTimeline _timeline = new();
        private int _seekGeneration;
        private bool _disposed;

        private string _lastArtKey = "";
        private ImageSource? _cachedArt;
        private Color _cachedAccent = Color.FromRgb(56, 189, 248);
        private readonly ConcurrentDictionary<string, ImageSource?> _appIconCache = new();

        private string _lastTrackKey = "";
        private double _estimatedPosition;
        private DateTime _lastTickUtc = DateTime.UtcNow;
        private bool _usingFallbackWindowPlayer;

        // Multi-source selection state (Strategy B: Music App Priority + Auto-Fallback + Manual Pin)
        private readonly object _sourceLock = new();
        private readonly List<string> _sessionOrder = new();
        private readonly Dictionary<string, long> _lastPlayingTickById = new(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, string> _recentObservedApps = new(StringComparer.OrdinalIgnoreCase);
        private string? _selectedSessionId;
        private string? _pinnedSessionId;
        private bool _pinnedWasPlaying;

        public IReadOnlyList<(string Key, string DisplayName)> GetRecentObservedApps()
        {
            lock (_sourceLock)
            {
                return _recentObservedApps.Select(kv => (kv.Key, kv.Value)).ToList();
            }
        }

        internal static string NormalizeMediaAppKey(string? sourceAppId, string? sourceApp)
        {
            string id = (sourceAppId ?? "").Trim().ToLowerInvariant();
            if (!string.IsNullOrEmpty(id)) return id;
            return (sourceApp ?? "").Trim().ToLowerInvariant();
        }

        internal static bool IsIgnoredMediaApp(string? sourceAppId, string? sourceApp, IReadOnlyList<string>? ignoredList)
        {
            if (ignoredList == null || ignoredList.Count == 0) return false;
            string id = (sourceAppId ?? "").Trim().ToLowerInvariant();
            string name = (sourceApp ?? "").Trim().ToLowerInvariant();
            for (int i = 0; i < ignoredList.Count; i++)
            {
                string key = (ignoredList[i] ?? "").Trim().ToLowerInvariant();
                if (string.IsNullOrEmpty(key)) continue;
                if (!string.IsNullOrEmpty(id) && string.Equals(id, key, StringComparison.Ordinal)) return true;
                if (!string.IsNullOrEmpty(name) && string.Equals(name, key, StringComparison.Ordinal)) return true;
            }
            return false;
        }

        private void RecordObservedApp(string? sourceAppId, string? sourceApp)
        {
            string key = NormalizeMediaAppKey(sourceAppId, sourceApp);
            if (string.IsNullOrEmpty(key)) return;
            string label = string.IsNullOrWhiteSpace(sourceApp) ? key : sourceApp.Trim();
            lock (_sourceLock)
            {
                _recentObservedApps[key] = label;
            }
        }

        public async Task IgnoreMediaAppAsync(string? sourceAppId, string? sourceApp)
        {
            string key = NormalizeMediaAppKey(sourceAppId, sourceApp);
            if (string.IsNullOrEmpty(key)) return;
            string label = string.IsNullOrWhiteSpace(sourceApp) ? key : sourceApp.Trim();
            var settings = SettingsService.Shared.Current;
            settings.IgnoredMediaApps ??= new List<string>();
            settings.IgnoredMediaAppLabels ??= new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            if (!settings.IgnoredMediaApps.Any(x => string.Equals(x, key, StringComparison.OrdinalIgnoreCase)))
                settings.IgnoredMediaApps.Add(key);
            settings.IgnoredMediaAppLabels[key] = label;
            SettingsService.Shared.Save();
            OperationFeedback.Post($"已忽略 {label}（不再在灵动岛显示）", "撤销", () => _ = UnignoreMediaAppAsync(key));
            BoostSampling();
            await RefreshOnceAsync();
        }

        public async Task UnignoreMediaAppAsync(string key)
        {
            string norm = (key ?? "").Trim().ToLowerInvariant();
            if (string.IsNullOrEmpty(norm)) return;
            var settings = SettingsService.Shared.Current;
            settings.IgnoredMediaApps?.RemoveAll(x => string.Equals(x, norm, StringComparison.OrdinalIgnoreCase));
            settings.IgnoredMediaAppLabels?.Remove(norm);
            SettingsService.Shared.Save();
            BoostSampling();
            await RefreshOnceAsync();
        }

        public async Task ClearIgnoredMediaAppsAsync()
        {
            var settings = SettingsService.Shared.Current;
            settings.IgnoredMediaApps?.Clear();
            settings.IgnoredMediaAppLabels?.Clear();
            SettingsService.Shared.Save();
            BoostSampling();
            await RefreshOnceAsync();
        }

        internal readonly record struct SessionCandidate(
            string Id,
            string SourceAppId,
            string SourceApp,
            string Title,
            bool IsPlaying,
            bool IsMusicApp,
            long LastPlayingTick);

        internal static bool IsDedicatedMusicApp(string? sourceAppId, string? sourceApp)
        {
            string combined = $"{sourceAppId ?? ""} {sourceApp ?? ""}".ToLowerInvariant();
            if (string.IsNullOrWhiteSpace(combined)) return false;
            foreach (var token in DedicatedMusicAppTokens)
            {
                if (combined.Contains(token, StringComparison.Ordinal)) return true;
            }
            return false;
        }

        internal static string? SelectSessionId(
            IReadOnlyList<SessionCandidate> candidates,
            string? systemCurrentId,
            string? previousSelectedId,
            ref string? pinnedId,
            ref bool pinnedWasPlaying)
        {
            if (candidates.Count == 0)
            {
                pinnedId = null;
                pinnedWasPlaying = false;
                return null;
            }

            // 1. Evaluate manual pin
            if (!string.IsNullOrEmpty(pinnedId))
            {
                int pinIdx = -1;
                for (int i = 0; i < candidates.Count; i++)
                {
                    if (string.Equals(candidates[i].Id, pinnedId, StringComparison.OrdinalIgnoreCase))
                    {
                        pinIdx = i;
                        break;
                    }
                }

                if (pinIdx >= 0)
                {
                    var pinned = candidates[pinIdx];
                    if (pinned.IsPlaying)
                    {
                        pinnedWasPlaying = true;
                        return pinned.Id;
                    }

                    bool anotherPlaying = false;
                    for (int i = 0; i < candidates.Count; i++)
                    {
                        if (i != pinIdx && candidates[i].IsPlaying)
                        {
                            anotherPlaying = true;
                            break;
                        }
                    }

                    if (pinnedWasPlaying && anotherPlaying)
                    {
                        // Pinned session transitioned from playing -> paused while another media is playing
                        pinnedId = null;
                        pinnedWasPlaying = false;
                    }
                    else
                    {
                        // User explicitly switched to a paused session (or nothing else is playing)
                        return pinned.Id;
                    }
                }
                else
                {
                    pinnedId = null;
                    pinnedWasPlaying = false;
                }
            }

            // 2. Automatic Strategy B selection:
            //    - Playing dedicated music (tier 0) beats playing video/browser (tier 1)
            //    - Any playing source beats any paused source
            //    - All paused sources share tier 2 ranked strictly by most recent playback so pausing a video
            //      while NetEase is already paused stays on the paused video instead of flashing 3-capsule music!
            static int TierOf(SessionCandidate c) => (c.IsPlaying, c.IsMusicApp) switch
            {
                (true, true) => 0,
                (true, false) => 1,
                _ => 2
            };

            int bestTier = int.MaxValue;
            foreach (var c in candidates)
            {
                int t = TierOf(c);
                if (t < bestTier) bestTier = t;
            }

            // Prefer system active session if it belongs to the winning tier
            if (!string.IsNullOrEmpty(systemCurrentId))
            {
                foreach (var c in candidates)
                {
                    if (TierOf(c) == bestTier &&
                        string.Equals(c.Id, systemCurrentId, StringComparison.OrdinalIgnoreCase))
                    {
                        return c.Id;
                    }
                }
            }

            // Otherwise prefer most recently playing, then previousSelectedId for stability
            SessionCandidate? winner = null;
            foreach (var c in candidates)
            {
                if (TierOf(c) != bestTier) continue;
                if (winner == null)
                {
                    winner = c;
                    continue;
                }
                if (c.LastPlayingTick > winner.Value.LastPlayingTick)
                {
                    winner = c;
                }
                else if (c.LastPlayingTick == winner.Value.LastPlayingTick &&
                         !string.IsNullOrEmpty(previousSelectedId) &&
                         string.Equals(c.Id, previousSelectedId, StringComparison.OrdinalIgnoreCase))
                {
                    winner = c;
                }
            }

            return winner?.Id ?? candidates[0].Id;
        }

        public async Task SelectSourceAsync(string sessionId)
        {
            if (string.IsNullOrWhiteSpace(sessionId)) return;
            lock (_sourceLock)
            {
                _pinnedSessionId = sessionId;
                var existing = CurrentTrack.AvailableSources
                    .FirstOrDefault(s => string.Equals(s.Id, sessionId, StringComparison.OrdinalIgnoreCase));
                _pinnedWasPlaying = existing?.IsPlaying ?? false;
                _selectedSessionId = sessionId;
            }
            BoostSampling();
            await RefreshOnceAsync();
        }

        public MusicTrackInfo CurrentTrack { get; private set; } = new MusicTrackInfo();
        public event Action<MusicTrackInfo>? TrackUpdated;

        private MusicService()
        {
            LyricsService.Shared.FallbackCoverLoaded += (trackKey, bmp) =>
            {
                if (string.Equals(CurrentTrack.TrackKey, trackKey, StringComparison.Ordinal) &&
                    CurrentTrack.AlbumArt == null)
                {
                    _cachedArt = bmp;
                    _cachedAccent = ExtractAccentColor(bmp);
                    CurrentTrack.AlbumArt = bmp;
                    CurrentTrack.AccentColor = _cachedAccent;
                    TrackUpdated?.Invoke(CurrentTrack);
                }
            };

            LyricsService.Shared.FallbackDurationLoaded += (trackKey, durSec) =>
            {
                if (string.Equals(CurrentTrack.TrackKey, trackKey, StringComparison.Ordinal) &&
                    CurrentTrack.DurationSeconds <= 1 && durSec > 1)
                {
                    CurrentTrack.DurationSeconds = durSec;
                    if (CurrentTrack.PlayerFraction is double fraction)
                    {
                        CurrentTrack.PositionSeconds = fraction * durSec;
                        CurrentTrack.PositionUnavailable = false;
                    }
                    TrackUpdated?.Invoke(CurrentTrack);
                }
            };
        }

        public async Task StartAsync()
        {
            try
            {
                _sessionManager = await GlobalSystemMediaTransportControlsSessionManager.RequestAsync();
                if (_sessionManager != null)
                {
                    _sessionManager.CurrentSessionChanged += (_, _) => _ = RefreshOnceAsync();
                    _sessionManager.SessionsChanged += (_, _) => _ = RefreshOnceAsync();
                }
            }
            catch
            {
                _sessionManager = null;
            }

            await RefreshOnceAsync();
            _pollTimer = new Timer(state => { _ = RefreshOnceAsync(); }, null, Timeout.Infinite, Timeout.Infinite);
            ScheduleNextRead();
        }

        public async Task RefreshOnceAsync()
        {
            if (_disposed || Interlocked.Exchange(ref _pollingGate, 1) == 1)
                return;

            try
            {
                var now = DateTime.UtcNow;
                double dt = Math.Clamp((now - _lastTickUtc).TotalSeconds, 0.0, 2.0);
                _lastTickUtc = now;

                MusicTrackInfo? next = await TryReadSmtcAsync(dt);
                bool shouldCheckDomestic = next == null || !next.HasTrack;
                if (shouldCheckDomestic)
                {
                    // Throttle domestic player process-table scanning to once every 4s when idle!
                    if (_usingFallbackWindowPlayer || (now - _lastDomesticScanUtc).TotalSeconds >= 4.0)
                    {
                        _lastDomesticScanUtc = now;
                        next = TryReadDomesticWindowFallback(dt);
                        if (next == null) _usingFallbackWindowPlayer = false;
                    }
                }
                else
                {
                    _usingFallbackWindowPlayer = false;
                }

                next ??= new MusicTrackInfo();

                if (_lastTrackKey != next.PlaybackKey)
                {
                    _lastTrackKey = next.PlaybackKey;
                    _estimatedPosition = 0;
                    Interlocked.Increment(ref _seekGeneration);
                }
                if (_usingFallbackWindowPlayer || !next.HasTrack) _timeline.Reset();

                // Attach cached NetEase fallback cover / duration if SMTC/window lacked them
                if (next.HasTrack && next.AlbumArt == null)
                {
                    var fallback = LyricsService.Shared.GetCachedFallbackCover(next.TrackKey);
                    if (fallback != null)
                    {
                        next.AlbumArt = fallback;
                        next.AccentColor = ExtractAccentColor(fallback);
                    }
                    // NotchWindow requests missing artwork/lyrics once on the UI thread.
                }
                if (next.HasTrack && next.DurationSeconds <= 1)
                {
                    double fallbackDur = LyricsService.Shared.GetCachedFallbackDuration(next.TrackKey);
                    if (CurrentTrack.TrackKey == next.TrackKey && CurrentTrack.SourceAppId == next.SourceAppId &&
                        CurrentTrack.DurationSeconds > 1)
                        next.DurationSeconds = CurrentTrack.DurationSeconds;
                    else if (fallbackDur > 1)
                        next.DurationSeconds = fallbackDur;
                }

                if (next.HasTrack && IsNetEase(next))
                {
                    // CEF may publish only the title via SMTC. Read its real slider even
                    // when SMTC claims to be seekable but keeps returning an old position.
                    var ui = _netease.Poll(next.PlaybackKey, next.Title, next.IsPlaying, next.HasExactTimeline, next.DurationSeconds);
                    if (ui is NetEaseProgress.Sample sample)
                    {
                        if (sample.Duration > 1) next.DurationSeconds = sample.Duration;
                        next.PlayerFraction = sample.Fraction;
                        next.PositionSeconds = sample.Fraction * next.DurationSeconds;
                        _estimatedPosition = next.PositionSeconds;
                        next.PositionUnavailable = next.DurationSeconds <= 1;
                        next.HasExactTimeline = !next.PositionUnavailable;
                    }
                    else if (!next.HasExactTimeline)
                    {
                        // When NetEase is minimized to tray and UIA cannot read its slider, keep advancing
                        // estimated playback time smoothly so synced lyrics never freeze or vanish!
                        if (next.IsPlaying)
                        {
                            _estimatedPosition = PlaybackTimeline.Bound(_estimatedPosition + dt, next.DurationSeconds);
                        }
                        next.PositionSeconds = _estimatedPosition;
                        next.PositionUnavailable = false;
                    }
                }

                // Diff before firing TrackUpdated (0.25s granularity while playing for smooth lyrics sync, 0Hz when idle)
                var prev = CurrentTrack;
                bool changed = prev.HasTrack != next.HasTrack
                    || prev.IsPlaying != next.IsPlaying
                    || prev.PositionUnavailable != next.PositionUnavailable
                    || prev.PlayerFraction != next.PlayerFraction
                    || !string.Equals(prev.TrackKey, next.TrackKey, StringComparison.Ordinal)
                    || !string.Equals(prev.SourceApp, next.SourceApp, StringComparison.Ordinal)
                    || !string.Equals(prev.ActiveSessionId, next.ActiveSessionId, StringComparison.Ordinal)
                    || !SourcesEqual(prev.AvailableSources, next.AvailableSources)
                    || (int)prev.DurationSeconds != (int)next.DurationSeconds
                    || (prev.AlbumArt == null) != (next.AlbumArt == null)
                    || (int)(prev.PositionSeconds * 4.0) != (int)(next.PositionSeconds * 4.0);

                CurrentTrack = next;
                if (changed)
                {
                    TrackUpdated?.Invoke(next);
                }
            }
            catch
            {
                // Ignore transient WinRT COM disconnects when player exits
            }
            finally
            {
                Interlocked.Exchange(ref _pollingGate, 0);
                ScheduleNextRead();
            }
        }

        private static bool SourcesEqual(List<MediaSourceSessionInfo> a, List<MediaSourceSessionInfo> b)
        {
            if (a.Count != b.Count) return false;
            for (int i = 0; i < a.Count; i++)
            {
                if (!string.Equals(a[i].Id, b[i].Id, StringComparison.OrdinalIgnoreCase)
                    || a[i].IsPlaying != b[i].IsPlaying
                    || a[i].IsSelected != b[i].IsSelected
                    || a[i].IsPinned != b[i].IsPinned
                    || !string.Equals(a[i].Title, b[i].Title, StringComparison.Ordinal))
                    return false;
            }
            return true;
        }


        public void Dispose()
        {
            _disposed = true;
            _pollTimer?.Dispose();
            _pollTimer = null;
        }
    }
}
