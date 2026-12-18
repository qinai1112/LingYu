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
    /// <summary>
    /// Dual-engine Windows music controller:
    /// 1) Primary: WinRT SMTC (Edge, Spotify, NetEase Cloud Music 3.x, QQ Music, Apple Music, PotPlayer)
    /// 2) Fallback: Domestic player window-title detector (NetEase / QQ Music / Kugou) + global media keys
    /// - Extracts real player app icon badge (e.g. cloudmusic.exe) just like macOS AppIcon overlay.
    /// - Automatically falls back to NetEase Cloud Music album cover when SMTC omits artwork.
    /// </summary>
    public sealed class MusicService : IDisposable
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

        private async Task<MusicTrackInfo?> TryReadSmtcAsync(double dt)
        {
            if (_sessionManager == null) return null;

            var rawSessions = _sessionManager.GetSessions();
            var currentSystem = _sessionManager.GetCurrentSession();

            var sessionEntries = new List<(string Id, GlobalSystemMediaTransportControlsSession Session,
                GlobalSystemMediaTransportControlsSessionMediaProperties? Props, bool IsPlaying,
                string SourceFriendly, bool IsMusicApp)>();

            if (rawSessions != null && rawSessions.Count > 0)
            {
                var seenCounts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
                foreach (var s in rawSessions)
                {
                    if (s == null) continue;
                    string aumid = s.SourceAppUserModelId ?? "";
                    seenCounts.TryGetValue(aumid, out int count);
                    seenCounts[aumid] = count + 1;
                    string id = count == 0 ? aumid : $"{aumid}#{count}";

                    bool playing = false;
                    try
                    {
                        playing = s.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
                    }
                    catch { }

                    GlobalSystemMediaTransportControlsSessionMediaProperties? p = null;
                    try { p = await s.TryGetMediaPropertiesAsync(); }
                    catch { }

                    string friendly = FriendlySourceName(aumid);
                    bool isMusic = IsDedicatedMusicApp(aumid, friendly);
                    sessionEntries.Add((id, s, p, playing, friendly, isMusic));
                }
            }
            else if (currentSystem != null)
            {
                string aumid = currentSystem.SourceAppUserModelId ?? "";
                bool playing = false;
                try
                {
                    playing = currentSystem.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
                }
                catch { }
                GlobalSystemMediaTransportControlsSessionMediaProperties? p = null;
                try { p = await currentSystem.TryGetMediaPropertiesAsync(); }
                catch { }
                string friendly = FriendlySourceName(aumid);
                sessionEntries.Add((aumid, currentSystem, p, playing, friendly, IsDedicatedMusicApp(aumid, friendly)));
            }

            if (sessionEntries.Count == 0)
            {
                _activeSession = null;
                lock (_sourceLock)
                {
                    _sessionOrder.Clear();
                    _selectedSessionId = null;
                    _pinnedSessionId = null;
                    _pinnedWasPlaying = false;
                }
                return null;
            }

            // Record all seen apps before filtering so Settings can offer 1-click ignore/restore
            foreach (var e in sessionEntries)
            {
                RecordObservedApp(e.Session.SourceAppUserModelId, e.SourceFriendly);
            }

            var ignoredApps = SettingsService.Shared.Current.IgnoredMediaApps;

            // Filter meaningful non-ignored sessions (has title or is playing)
            var meaningful = sessionEntries
                .Where(e => (!string.IsNullOrWhiteSpace(e.Props?.Title) || e.IsPlaying)
                    && !IsIgnoredMediaApp(e.Session.SourceAppUserModelId, e.SourceFriendly, ignoredApps))
                .ToList();
            if (meaningful.Count == 0)
            {
                _activeSession = null;
                return null;
            }

            // Identify which entry matches Windows' GetCurrentSession()
            string? systemCurrentId = null;
            if (currentSystem != null)
            {
                foreach (var e in meaningful)
                {
                    if (ReferenceEquals(e.Session, currentSystem) ||
                        string.Equals(e.Session.SourceAppUserModelId, currentSystem.SourceAppUserModelId, StringComparison.OrdinalIgnoreCase))
                    {
                        systemCurrentId = e.Id;
                        break;
                    }
                }
            }

            long nowTick = Environment.TickCount64;
            string? chosenId;
            string? pinnedSnapshot;
            List<string> orderSnapshot;
            lock (_sourceLock)
            {
                var liveIds = new HashSet<string>(meaningful.Select(e => e.Id), StringComparer.OrdinalIgnoreCase);
                foreach (var e in meaningful)
                {
                    if (!_sessionOrder.Any(x => string.Equals(x, e.Id, StringComparison.OrdinalIgnoreCase)))
                        _sessionOrder.Add(e.Id);
                    if (e.IsPlaying)
                        _lastPlayingTickById[e.Id] = nowTick;
                }
                _sessionOrder.RemoveAll(id => !liveIds.Contains(id));

                var candidates = new List<SessionCandidate>(meaningful.Count);
                foreach (var e in meaningful)
                {
                    _lastPlayingTickById.TryGetValue(e.Id, out long lastTick);
                    candidates.Add(new SessionCandidate(
                        e.Id,
                        e.Session.SourceAppUserModelId ?? "",
                        e.SourceFriendly,
                        (e.Props?.Title ?? "").Trim(),
                        e.IsPlaying,
                        e.IsMusicApp,
                        lastTick));
                }

                chosenId = SelectSessionId(candidates, systemCurrentId, _selectedSessionId, ref _pinnedSessionId, ref _pinnedWasPlaying);
                _selectedSessionId = chosenId;
                pinnedSnapshot = _pinnedSessionId;
                orderSnapshot = new List<string>(_sessionOrder);
            }

            var chosen = meaningful.FirstOrDefault(e => string.Equals(e.Id, chosenId, StringComparison.OrdinalIgnoreCase));
            if (chosen.Session == null) chosen = meaningful[0];

            var session = chosen.Session;
            _activeSession = session;
            var props = chosen.Props;
            if (props == null || string.IsNullOrWhiteSpace(props.Title))
                return null;

            var playback = session.GetPlaybackInfo();
            bool isPlaying = chosen.IsPlaying;
            bool canSeek = playback?.Controls?.IsPlaybackPositionEnabled == true;

            GlobalSystemMediaTransportControlsSessionTimelineProperties? timeline;
            try { timeline = session.GetTimelineProperties(); }
            catch { timeline = null; }
            double startSec = timeline != null ? Math.Max(0, timeline.StartTime.TotalSeconds) : 0;
            double endSec = timeline != null ? Math.Max(0, timeline.EndTime.TotalSeconds) : 0;
            double duration = TimelineDuration(startSec, endSec,
                timeline?.MinSeekTime.TotalSeconds ?? 0, timeline?.MaxSeekTime.TotalSeconds ?? 0);
            if (timeline != null && endSec <= startSec && duration > 1)
                startSec = Math.Max(startSec, timeline.MinSeekTime.TotalSeconds);
            double rawPos = timeline == null ? 0 : Math.Max(0, timeline.Position.TotalSeconds - startSec);

            string title = props.Title.Trim();
            string artist = (props.Artist ?? "").Trim();
            if (string.IsNullOrEmpty(artist) && title.Contains(" - "))
            {
                var split = SplitTitleArtist(title);
                title = split.Title;
                artist = split.Artist;
            }

            string artKey = $"{title}|{artist}|{session.SourceAppUserModelId}";
            bool hasExactTimeline = timeline != null && (rawPos > 0 ||
                timeline.LastUpdatedTime.Year > 2000 || (duration > 1 && canSeek));
            double pos = 0;
            if (hasExactTimeline)
            {
                double rate = playback?.PlaybackRate ?? 1;
                pos = _timeline.Observe(artKey, rawPos, duration, timeline!.LastUpdatedTime,
                    isPlaying, rate > 0 && rate <= 8 ? rate : 1, Environment.TickCount64, DateTimeOffset.UtcNow);
            }
            else
            {
                _timeline.Reset();
                if (CurrentTrack.PlaybackKey == artKey)
                    pos = CurrentTrack.PositionSeconds + (isPlaying ? dt : 0);
            }

            ImageSource? art = _cachedArt;
            Color accent = _cachedAccent;
            bool trackChanged = !string.Equals(artKey, _lastArtKey, StringComparison.Ordinal);
            if (trackChanged)
            {
                _lastArtKey = artKey;
                _artRetryCount = 0;
                _lastArtRetryUtc = DateTime.MinValue;
                _cachedArt = null;
                art = null;
            }

            // NetEase 3.x / Electron often attaches SMTC props.Thumbnail 300ms-1500ms AFTER Title changes;
            // keep retrying while _cachedArt is null instead of locking null for the entire track!
            if (_cachedArt == null && props.Thumbnail != null &&
                _artRetryCount < 6 &&
                (DateTime.UtcNow - _lastArtRetryUtc).TotalSeconds >= 1.1)
            {
                _lastArtRetryUtc = DateTime.UtcNow;
                _artRetryCount++;
                art = await ReadThumbnailAsync(props.Thumbnail);
                if (art != null)
                {
                    _cachedArt = art;
                    _cachedAccent = ExtractAccentColor(art);
                    accent = _cachedAccent;
                }
            }
            else if (trackChanged)
            {
                _cachedAccent = Color.FromRgb(56, 189, 248);
                accent = _cachedAccent;
            }

            string sourceFriendly = chosen.SourceFriendly;
            ImageSource? appIcon = ResolvePlayerAppIcon(session.SourceAppUserModelId, sourceFriendly);

            // Build stable multi-source switcher list (music apps first, then arrival order)
            var availableSources = meaningful
                .OrderByDescending(e => e.IsMusicApp)
                .ThenBy(e =>
                {
                    int idx = orderSnapshot.FindIndex(x => string.Equals(x, e.Id, StringComparison.OrdinalIgnoreCase));
                    return idx < 0 ? int.MaxValue : idx;
                })
                .Take(4)
                .Select(e => new MediaSourceSessionInfo
                {
                    Id = e.Id,
                    SourceApp = e.SourceFriendly,
                    SourceAppId = e.Session.SourceAppUserModelId ?? "",
                    Title = (e.Props?.Title ?? "").Trim(),
                    IsPlaying = e.IsPlaying,
                    IsMusicApp = e.IsMusicApp,
                    IsSelected = string.Equals(e.Id, chosen.Id, StringComparison.OrdinalIgnoreCase),
                    IsPinned = string.Equals(e.Id, pinnedSnapshot, StringComparison.OrdinalIgnoreCase),
                    AppIcon = ResolvePlayerAppIcon(e.Session.SourceAppUserModelId, e.SourceFriendly)
                })
                .ToList();

            return new MusicTrackInfo
            {
                Title = title,
                Artist = artist,
                Album = props.AlbumTitle ?? "",
                SourceApp = sourceFriendly,
                SourceAppId = session.SourceAppUserModelId ?? "",
                ActiveSessionId = chosen.Id,
                AvailableSources = availableSources,
                IsPlaying = isPlaying,
                PositionSeconds = pos,
                DurationSeconds = duration,
                HasExactTimeline = hasExactTimeline,
                CanSeek = canSeek,
                AlbumArt = art,
                AppIcon = appIcon,
                AccentColor = accent
            };
        }

        private static GlobalSystemMediaTransportControlsSession? PickBestSession(
            GlobalSystemMediaTransportControlsSessionManager manager)
        {
            var current = manager.GetCurrentSession();
            if (current != null &&
                current.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing)
            {
                return current;
            }

            var sessions = manager.GetSessions();
            if (sessions != null)
            {
                foreach (var s in sessions)
                {
                    if (s.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing)
                    {
                        return s;
                    }
                }
                if (current != null) return current;
                if (sessions.Count > 0) return sessions[0];
            }

            return current;
        }

        private DateTime _lastDomesticScanUtc = DateTime.MinValue;
        private int _artRetryCount;
        private DateTime _lastArtRetryUtc = DateTime.MinValue;

        private MusicTrackInfo? TryReadDomesticWindowFallback(double dt)
        {
            var ignoredApps = SettingsService.Shared.Current.IgnoredMediaApps;
            foreach (var (procName, displayName) in DomesticPlayers)
            {
                if (IsIgnoredMediaApp(procName, displayName, ignoredApps)) continue;
                Process[]? procs = null;
                try
                {
                    procs = Process.GetProcessesByName(procName);
                    MusicTrackInfo? found = null;
                    foreach (var p in procs)
                    {
                        if (found != null) continue;
                        try
                        {
                            string raw = p.MainWindowTitle?.Trim() ?? "";
                            if (string.IsNullOrWhiteSpace(raw) || IsGenericPlayerWindowTitle(raw)) continue;

                            var (title, artist) = SplitTitleArtist(raw);
                            if (string.IsNullOrWhiteSpace(title)) continue;

                            _usingFallbackWindowPlayer = true;
                            string key = $"{title}|{artist}|{procName}";
                            if (!string.Equals(key, _lastTrackKey, StringComparison.Ordinal) || CurrentTrack.SourceAppId != procName)
                            {
                                _estimatedPosition = 0;
                                _windowPaused = false;
                            }
                            else if (!_windowPaused && procName != "cloudmusic")
                            {
                                _estimatedPosition = PlaybackTimeline.Bound(CurrentTrack.PositionSeconds + dt, CurrentTrack.DurationSeconds);
                            }

                            string exePath = "";
                            try { exePath = p.MainModule?.FileName ?? ""; } catch { }
                            ImageSource? appIcon = !string.IsNullOrWhiteSpace(exePath)
                                ? _appIconCache.GetOrAdd(exePath, Win32Native.ExtractLargeIcon)
                                : ResolvePlayerAppIcon(procName, displayName);

                            found = new MusicTrackInfo
                            {
                                Title = title,
                                Artist = artist,
                                SourceApp = displayName,
                                SourceAppId = procName,
                                IsPlaying = !_windowPaused,
                                PositionSeconds = _estimatedPosition,
                                DurationSeconds = 0,
                                HasExactTimeline = false,
                                AlbumArt = null,
                                AppIcon = appIcon,
                                AccentColor = Color.FromRgb(239, 68, 68)
                            };
                        }
                        catch { }
                    }
                    if (found != null) return found;
                }
                catch { }
                finally
                {
                    if (procs != null)
                    {
                        foreach (var p in procs) { try { p.Dispose(); } catch { } }
                    }
                }
            }
            return null;
        }

        private ImageSource? ResolvePlayerAppIcon(string? aumid, string friendly)
        {
            string cacheKey = $"{aumid}|{friendly}".ToLowerInvariant();
            return _appIconCache.GetOrAdd(cacheKey, _ =>
            {
                string[] candidateProcs = friendly switch
                {
                    "网易云音乐" => new[] { "cloudmusic" },
                    "QQ音乐" => new[] { "QQMusic" },
                    "酷狗音乐" => new[] { "KuGou", "kugou" },
                    "Spotify" => new[] { "Spotify" },
                    "Edge" => new[] { "msedge" },
                    "Chrome" => new[] { "chrome" },
                    "PotPlayer" => new[] { "PotPlayerMini64", "PotPlayerMini" },
                    _ => Array.Empty<string>()
                };

                foreach (string procName in candidateProcs)
                {
                    Process[]? procs = null;
                    try
                    {
                        procs = Process.GetProcessesByName(procName);
                        ImageSource? icon = null;
                        foreach (var p in procs)
                        {
                            if (icon != null) continue;
                            try
                            {
                                string? exe = p.MainModule?.FileName;
                                if (!string.IsNullOrWhiteSpace(exe) && File.Exists(exe))
                                {
                                    icon = Win32Native.ExtractLargeIcon(exe);
                                }
                            }
                            catch { }
                        }
                        if (icon != null) return icon;
                    }
                    catch { }
                    finally
                    {
                        if (procs != null)
                        {
                            foreach (var p in procs) { try { p.Dispose(); } catch { } }
                        }
                    }
                }

                // Fallback: if AUMID is an exe path directly
                if (!string.IsNullOrWhiteSpace(aumid) && File.Exists(aumid))
                {
                    return Win32Native.ExtractLargeIcon(aumid);
                }

                return null;
            });
        }

        private static Color ExtractAccentColor(ImageSource img)
        {
            var fallback = Color.FromRgb(92, 184, 245);
            try
            {
                if (img is not BitmapSource bmp) return fallback;
                int w = bmp.PixelWidth;
                int h = bmp.PixelHeight;
                if (w <= 0 || h <= 0) return fallback;

                // Downsample to 16x16 on the worker thread for minimal memory/CPU cost
                BitmapSource sampled = bmp;
                if (w > 24 || h > 24)
                {
                    var scaled = new TransformedBitmap(bmp, new ScaleTransform(16.0 / w, 16.0 / h));
                    sampled = new FormatConvertedBitmap(scaled, PixelFormats.Bgra32, null, 0);
                }
                else
                {
                    sampled = new FormatConvertedBitmap(bmp, PixelFormats.Bgra32, null, 0);
                }

                int sw = sampled.PixelWidth;
                int sh = sampled.PixelHeight;
                if (sw <= 0 || sh <= 0) return fallback;

                int stride = sw * 4;
                byte[] pixels = new byte[stride * sh];
                sampled.CopyPixels(pixels, stride, 0);

                const int binCount = 24;
                double[] binWeight = new double[binCount];
                double[] binCos = new double[binCount];
                double[] binSin = new double[binCount];
                double[] binSat = new double[binCount];
                double[] binVal = new double[binCount];

                for (int i = 0; i < pixels.Length; i += 4)
                {
                    double a = pixels[i + 3] / 255.0;
                    if (a < 0.25) continue;
                    double b = pixels[i] / 255.0;
                    double g = pixels[i + 1] / 255.0;
                    double r = pixels[i + 2] / 255.0;

                    double maxC = Math.Max(r, Math.Max(g, b));
                    double minC = Math.Min(r, Math.Min(g, b));
                    double delta = maxC - minC;
                    double v = maxC;
                    double s = maxC > 0.001 ? (delta / maxC) : 0.0;

                    // Filter dark, muddy-gray, and blinding near-white pixels
                    if (v < 0.18 || s < 0.16 || (v > 0.94 && s < 0.22)) continue;

                    double hue = 0;
                    if (delta > 0.0001)
                    {
                        if (maxC == r) hue = ((g - b) / delta) % 6.0;
                        else if (maxC == g) hue = ((b - r) / delta) + 2.0;
                        else hue = ((r - g) / delta) + 4.0;
                        hue /= 6.0;
                        if (hue < 0) hue += 1.0;
                    }

                    double weight = s * s * (0.4 + 0.6 * v);
                    int idx = Math.Min(binCount - 1, (int)(hue * binCount));
                    double angle = hue * Math.PI * 2.0;
                    binWeight[idx] += weight;
                    binCos[idx] += Math.Cos(angle) * weight;
                    binSin[idx] += Math.Sin(angle) * weight;
                    binSat[idx] += s * weight;
                    binVal[idx] += v * weight;
                }

                int bestIdx = -1;
                double bestW = 0;
                for (int i = 0; i < binCount; i++)
                {
                    if (binWeight[i] > bestW)
                    {
                        bestW = binWeight[i];
                        bestIdx = i;
                    }
                }
                if (bestIdx < 0 || bestW <= 0.01) return fallback;

                double avgAngle = Math.Atan2(binSin[bestIdx], binCos[bestIdx]);
                if (avgAngle < 0) avgAngle += Math.PI * 2.0;
                double finalH = avgAngle / (Math.PI * 2.0);
                double finalS = Math.Clamp(binSat[bestIdx] / bestW, 0.48, 0.88);
                double finalV = Math.Clamp(binVal[bestIdx] / bestW, 0.62, 0.92);
                return HsvToColor(finalH, finalS, finalV);
            }
            catch
            {
                return fallback;
            }
        }

        private static Color HsvToColor(double h, double s, double v)
        {
            double c = v * s;
            double hPrime = (h * 6.0) % 6.0;
            double x = c * (1.0 - Math.Abs((hPrime % 2.0) - 1.0));
            double m = v - c;
            (double r1, double g1, double b1) = hPrime switch
            {
                < 1 => (c, x, 0.0),
                < 2 => (x, c, 0.0),
                < 3 => (0.0, c, x),
                < 4 => (0.0, x, c),
                < 5 => (x, 0.0, c),
                _ => (c, 0.0, x)
            };
            return Color.FromRgb(
                (byte)Math.Clamp(Math.Round((r1 + m) * 255.0), 0, 255),
                (byte)Math.Clamp(Math.Round((g1 + m) * 255.0), 0, 255),
                (byte)Math.Clamp(Math.Round((b1 + m) * 255.0), 0, 255));
        }

        private static bool IsGenericPlayerWindowTitle(string title)
        {
            string t = title.Trim();
            return t == "网易云音乐" || t == "QQ音乐" || t == "酷狗音乐" ||
                   t == "KuGou" || t == "CloudMusic" || t.StartsWith("酷狗音乐 ", StringComparison.OrdinalIgnoreCase);
        }

        private static (string Title, string Artist) SplitTitleArtist(string raw)
        {
            string cleaned = raw
                .Replace(" - 网易云音乐", "", StringComparison.OrdinalIgnoreCase)
                .Replace(" - QQ音乐", "", StringComparison.OrdinalIgnoreCase)
                .Replace(" - 酷狗音乐", "", StringComparison.OrdinalIgnoreCase)
                .Trim();

            int sep = cleaned.IndexOf(" - ", StringComparison.Ordinal);
            if (sep > 0)
            {
                string left = cleaned.Substring(0, sep).Trim();
                string right = cleaned.Substring(sep + 3).Trim();
                return (left, right);
            }
            return (cleaned, "");
        }

        private static string FriendlySourceName(string? aumid)
        {
            if (string.IsNullOrWhiteSpace(aumid)) return "系统媒体";
            string lower = aumid.ToLowerInvariant();
            if (lower.Contains("cloudmusic")) return "网易云音乐";
            if (lower.Contains("qqmusic")) return "QQ音乐";
            if (lower.Contains("kugou")) return "酷狗音乐";
            if (lower.Contains("spotify")) return "Spotify";
            if (lower.Contains("msedge") || lower.Contains("edge")) return "Edge";
            if (lower.Contains("chrome")) return "Chrome";
            if (lower.Contains("applemusic")) return "Apple Music";
            if (lower.Contains("potplayer")) return "PotPlayer";
            return aumid.Split('!')[0];
        }

        private static async Task<ImageSource?> ReadThumbnailAsync(IRandomAccessStreamReference? thumbRef)
        {
            if (thumbRef == null) return null;
            try
            {
                using var stream = await thumbRef.OpenReadAsync();
                byte[] bytes;
                if (stream.Size > 0 && stream.Size <= 8 * 1024 * 1024)
                {
                    using var reader = new DataReader(stream.GetInputStreamAt(0));
                    uint loaded = await reader.LoadAsync((uint)stream.Size);
                    bytes = new byte[loaded];
                    reader.ReadBytes(bytes);
                }
                else
                {
                    using var netStream = stream.AsStreamForRead();
                    using var copyMs = new MemoryStream();
                    await netStream.CopyToAsync(copyMs);
                    if (copyMs.Length == 0 || copyMs.Length > 8 * 1024 * 1024) return null;
                    bytes = copyMs.ToArray();
                }

                // Primary fast decode via WPF BitmapImage (JPEG/PNG/BMP)
                try
                {
                    using var ms = new MemoryStream(bytes);
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.DecodePixelWidth = 240;
                    bmp.StreamSource = ms;
                    bmp.EndInit();
                    bmp.Freeze();
                    return bmp;
                }
                catch
                {
                    // Fallback via WinRT BitmapDecoder (natively decodes WebP/HEIF thumbnails from Chromium/NetEase 3.x)
                    stream.Seek(0);
                    var decoder = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(stream);
                    var pixelData = await decoder.GetPixelDataAsync(
                        Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8,
                        Windows.Graphics.Imaging.BitmapAlphaMode.Premultiplied,
                        new Windows.Graphics.Imaging.BitmapTransform(),
                        Windows.Graphics.Imaging.ExifOrientationMode.RespectExifOrientation,
                        Windows.Graphics.Imaging.ColorManagementMode.DoNotColorManage);
                    byte[] pixels = pixelData.DetachPixelData();
                    int pw = (int)decoder.OrientedPixelWidth;
                    int ph = (int)decoder.OrientedPixelHeight;
                    if (pw <= 0 || ph <= 0) return null;
                    var wb = BitmapSource.Create(pw, ph, 96, 96, PixelFormats.Pbgra32, null, pixels, pw * 4);
                    wb.Freeze();
                    return wb;
                }
            }
            catch
            {
                return null;
            }
        }

        private static bool IsDomesticOrElectronPlayer(string? aumid, string? friendly)
        {
            string combined = $"{aumid} {friendly}".ToLowerInvariant();
            return combined.Contains("cloudmusic")
                || combined.Contains("qqmusic")
                || combined.Contains("kugou")
                || combined.Contains("kuwo")
                || combined.Contains("网易云")
                || combined.Contains("qq音乐")
                || combined.Contains("酷狗")
                || combined.Contains("酷我");
        }

        private string[] GetFallbackProcessNames()
        {
            string combined = $"{CurrentTrack.SourceAppId} {CurrentTrack.SourceApp}".ToLowerInvariant();
            if (combined.Contains("cloudmusic") || combined.Contains("网易云")) return new[] { "cloudmusic" };
            if (combined.Contains("qqmusic") || combined.Contains("qq音乐")) return new[] { "QQMusic" };
            if (combined.Contains("kugou") || combined.Contains("酷狗")) return new[] { "KuGou", "kugou" };
            return new[] { "cloudmusic", "QQMusic", "KuGou", "kugou" };
        }

        private GlobalSystemMediaTransportControlsSession? ResolveFreshSession()
        {
            if (_sessionManager != null)
            {
                var sessions = _sessionManager.GetSessions();
                if (sessions != null)
                {
                    string activeId = CurrentTrack.ActiveSessionId;
                    if (!string.IsNullOrWhiteSpace(activeId))
                    {
                        var seenCounts = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);
                        foreach (var s in sessions)
                        {
                            string aumid = s.SourceAppUserModelId ?? "";
                            seenCounts.TryGetValue(aumid, out int count);
                            seenCounts[aumid] = count + 1;
                            string id = count == 0 ? aumid : $"{aumid}#{count}";
                            if (string.Equals(id, activeId, StringComparison.OrdinalIgnoreCase))
                                return s;
                        }
                    }
                    if (!string.IsNullOrWhiteSpace(CurrentTrack.SourceAppId))
                    {
                        foreach (var s in sessions)
                        {
                            if (string.Equals(s.SourceAppUserModelId, CurrentTrack.SourceAppId, StringComparison.OrdinalIgnoreCase))
                                return s;
                        }
                    }
                }
                return PickBestSession(_sessionManager);
            }
            return _activeSession;
        }

        private static bool IsNetEase(MusicTrackInfo track)
        {
            string combined = $"{track.SourceAppId} {track.SourceApp}".ToLowerInvariant();
            return combined.Contains("cloudmusic") || combined.Contains("网易云") || combined.Contains("orpheus");
        }

        private bool IsNetEaseActive() => IsNetEase(CurrentTrack);

        private async Task DispatchReliableMediaFallbackAsync(
            int appCommand,
            byte vk,
            byte neteaseCtrlAltVk,
            Func<Task<bool>> verifyEffectAsync)
        {
            // Step 1: Hardware global media key with 28ms hold (works even when minimized to tray)
            await Task.Run(() => Win32Native.SendMediaKey(vk)).ConfigureAwait(false);
            await Task.Delay(220).ConfigureAwait(false);
            if (await verifyEffectAsync().ConfigureAwait(false)) return;

            // Step 2: Targeted WM_APPCOMMAND to OrpheusBrowserHost + inner Chromium/CEF child window
            Win32Native.SendAppCommandToProcess(GetFallbackProcessNames(), appCommand);
            await Task.Delay(220).ConfigureAwait(false);
            if (await verifyEffectAsync().ConfigureAwait(false)) return;

            // Step 3 (Verified last resort for NetEase Cloud Music 3.x when SMTC + media key + WM_APPCOMMAND all failed):
            // Dispatch NetEase's built-in default global hotkey (Ctrl+Alt+P / Right / Left)
            if (IsNetEaseActive() && neteaseCtrlAltVk != 0)
            {
                await Task.Run(() => Win32Native.SendCtrlAltHotkey(neteaseCtrlAltVk)).ConfigureAwait(false);
            }
        }

        // EndTime is optional in several desktop players. A bounded seek range is useful
        // even when playback position is not currently advertised as writable.
        internal static double TimelineDuration(double start, double end, double minSeek, double maxSeek)
        {
            if (end - start > 1 && end - start <= TimeSpan.FromDays(7).TotalSeconds) return end - start;
            double span = maxSeek - Math.Max(start, minSeek);
            return span > 1 && span <= TimeSpan.FromDays(7).TotalSeconds ? span : 0;
        }

        // A delayed status notification cannot tell us whether a toggle was delivered.
        // Select a single transport before dispatch. Never retry an ambiguous toggle.
        internal static async Task<bool> SendPlayPauseOnceAsync(
            Func<Task<bool>>? explicitCommand, Func<Task<bool>>? toggleCommand, Func<Task<bool>> mediaKey)
        {
            var command = explicitCommand ?? toggleCommand ?? mediaKey;
            return await command();
        }

        public async Task TogglePlayPauseAsync()
        {
            BoostSampling();
            if (Interlocked.Exchange(ref _playPauseGate, 1) != 0) return;
            try
            {
                var track = CurrentTrack;
                var session = _usingFallbackWindowPlayer ? null : ResolveFreshSession();
                if (session != null && track.HasTrack && !string.Equals(session.SourceAppUserModelId,
                        track.SourceAppId, StringComparison.OrdinalIgnoreCase)) return;

                var info = session?.GetPlaybackInfo();
                var controls = info?.Controls;
                bool playing = info == null ? track.IsPlaying :
                    info.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
                Func<Task<bool>>? direct = null;
                Func<Task<bool>>? toggle = null;
                if (session != null && controls != null)
                {
                    if (playing && controls.IsPauseEnabled) direct = async () => await session.TryPauseAsync();
                    if (!playing && controls.IsPlayEnabled) direct = async () => await session.TryPlayAsync();
                    if (controls.IsPlayPauseToggleEnabled) toggle = async () => await session.TryTogglePlayPauseAsync();
                }
                bool sent = await SendPlayPauseOnceAsync(direct, toggle, () => Task.Run(() =>
                {
                    Win32Native.SendMediaKey(Win32Native.VK_MEDIA_PLAY_PAUSE);
                    return true;
                }));
                if (sent && session == null && _usingFallbackWindowPlayer && track.TrackKey == CurrentTrack.TrackKey)
                    _windowPaused = playing;
                await RefreshOnceAsync();
            }
            catch { /* A disconnected session could already have accepted the command. */ }
            finally { Interlocked.Exchange(ref _playPauseGate, 0); }
        }

        public async Task NextTrackAsync()
        {
            BoostSampling();
            string prevTitle = CurrentTrack.Title;
            var session = ResolveFreshSession();

            async Task<bool> HasTrackChangedAsync()
            {
                if (session == null || _usingFallbackWindowPlayer) return true;
                try
                {
                    var props = await session.TryGetMediaPropertiesAsync();
                    string nowTitle = (props?.Title ?? "").Trim();
                    return !string.Equals(nowTitle, prevTitle, StringComparison.OrdinalIgnoreCase);
                }
                catch { return false; }
            }

            try
            {
                if (session != null && !_usingFallbackWindowPlayer)
                {
                    bool ok = await session.TrySkipNextAsync();
                    if (!ok)
                    {
                        await DispatchReliableMediaFallbackAsync(
                            Win32Native.APPCOMMAND_MEDIA_NEXTTRACK,
                            Win32Native.VK_MEDIA_NEXT_TRACK,
                            0x27, // VK_RIGHT -> Ctrl+Alt+Right
                            HasTrackChangedAsync);
                    }
                    else
                    {
                        await Task.Delay(250);
                        if (!await HasTrackChangedAsync())
                        {
                            await DispatchReliableMediaFallbackAsync(
                                Win32Native.APPCOMMAND_MEDIA_NEXTTRACK,
                                Win32Native.VK_MEDIA_NEXT_TRACK,
                                0x27,
                                HasTrackChangedAsync);
                        }
                    }

                    _ = Task.Run(async () => { await Task.Delay(150); await RefreshOnceAsync(); });
                    return;
                }
            }
            catch { }

            await DispatchReliableMediaFallbackAsync(
                Win32Native.APPCOMMAND_MEDIA_NEXTTRACK,
                Win32Native.VK_MEDIA_NEXT_TRACK,
                0x27,
                () => Task.FromResult(false));
            _ = Task.Run(async () => { await Task.Delay(220); await RefreshOnceAsync(); });
        }

        public async Task PreviousTrackAsync()
        {
            BoostSampling();
            string prevTitle = CurrentTrack.Title;
            double prevPos = CurrentTrack.PositionSeconds;
            var session = ResolveFreshSession();

            async Task<bool> HasPrevEffectAsync()
            {
                if (session == null || _usingFallbackWindowPlayer) return true;
                try
                {
                    var props = await session.TryGetMediaPropertiesAsync();
                    string nowTitle = (props?.Title ?? "").Trim();
                    var tl = session.GetTimelineProperties();
                    double nowPos = tl != null ? Math.Max(0, (tl.Position - tl.StartTime).TotalSeconds) : prevPos;
                    bool trackChanged = !string.Equals(nowTitle, prevTitle, StringComparison.OrdinalIgnoreCase);
                    bool restartedTrack = prevPos > 4.0 && nowPos < 3.0;
                    return trackChanged || restartedTrack;
                }
                catch { return false; }
            }

            try
            {
                if (session != null && !_usingFallbackWindowPlayer)
                {
                    bool ok = await session.TrySkipPreviousAsync();
                    if (!ok)
                    {
                        await DispatchReliableMediaFallbackAsync(
                            Win32Native.APPCOMMAND_MEDIA_PREVIOUSTRACK,
                            Win32Native.VK_MEDIA_PREV_TRACK,
                            0x25, // VK_LEFT -> Ctrl+Alt+Left
                            HasPrevEffectAsync);
                    }
                    else
                    {
                        await Task.Delay(250);
                        if (!await HasPrevEffectAsync())
                        {
                            await DispatchReliableMediaFallbackAsync(
                                Win32Native.APPCOMMAND_MEDIA_PREVIOUSTRACK,
                                Win32Native.VK_MEDIA_PREV_TRACK,
                                0x25,
                                HasPrevEffectAsync);
                        }
                    }

                    _ = Task.Run(async () => { await Task.Delay(150); await RefreshOnceAsync(); });
                    return;
                }
            }
            catch { }

            await DispatchReliableMediaFallbackAsync(
                Win32Native.APPCOMMAND_MEDIA_PREVIOUSTRACK,
                Win32Native.VK_MEDIA_PREV_TRACK,
                0x25,
                () => Task.FromResult(false));
            _ = Task.Run(async () => { await Task.Delay(220); await RefreshOnceAsync(); });
        }

        internal static long SeekTicks(double fraction, double duration, long start, long minimum, long maximum)
        {
            long target = checked(start + TimeSpan.FromSeconds(Math.Clamp(fraction, 0, 1) * duration).Ticks);
            return maximum > minimum ? Math.Clamp(target, minimum, maximum) : target;
        }

        internal static async Task<bool> VerifySeekAsync(Func<Task<bool>> send, Func<double?> read,
            double target, Func<bool> current, Func<Task> wait)
        {
            double? before = read();
            if (!current() || !await send()) return false;
            for (int i = 0; i < 6 && current(); i++)
            {
                await wait();
                if (!current()) return false;
                // Read the provider directly, never our interpolated clock or the drag preview.
                if (PlaybackTimeline.Confirmed(before, read(), target, 1.6)) return true;
            }
            return false;
        }

        public async Task<(bool Success, string? Message)> SeekFractionAsync(double fraction)
        {
            BoostSampling();
            var track = CurrentTrack;
            if (!track.HasTrack || !double.IsFinite(fraction)) return (false, "没有可跳转的歌曲");
            fraction = Math.Clamp(fraction, 0, 1);
            int generation = Interlocked.Increment(ref _seekGeneration);
            bool StillCurrent() => !_disposed && generation == Volatile.Read(ref _seekGeneration) &&
                track.PlaybackKey == CurrentTrack.PlaybackKey;
            bool sent = false;
            double duration = track.DurationSeconds;
            try
            {
                var session = _usingFallbackWindowPlayer ? null : ResolveFreshSession();
                bool skipUnsupportedNetEaseSmtc = IsNetEase(track) &&
                    session?.GetPlaybackInfo()?.Controls?.IsPlaybackPositionEnabled != true;
                if (session != null && !skipUnsupportedNetEaseSmtc &&
                    string.Equals(session.SourceAppUserModelId, track.SourceAppId, StringComparison.OrdinalIgnoreCase))
                {
                    var timeline = session.GetTimelineProperties();
                    long start = timeline?.StartTime.Ticks ?? 0;
                    long min = timeline?.MinSeekTime.Ticks ?? 0;
                    long max = timeline?.MaxSeekTime.Ticks ?? 0;
                    double span = TimelineDuration(TimeSpan.FromTicks(start).TotalSeconds,
                        timeline?.EndTime.TotalSeconds ?? 0, TimeSpan.FromTicks(min).TotalSeconds, TimeSpan.FromTicks(max).TotalSeconds);
                    if (span > 1) duration = span;
                    if (duration > 1 && StillCurrent())
                    {
                        if (timeline != null && timeline.EndTime <= timeline.StartTime && max > min)
                            start = Math.Max(start, min);
                        long target = SeekTicks(fraction, duration, start, min, max);
                        double? ReadPosition()
                        {
                            var value = session.GetTimelineProperties();
                            if (value == null) return null;
                            return TimeSpan.FromTicks(value.Position.Ticks - start).TotalSeconds;
                        }
                        async Task<bool> Attempt(long ticks) => await VerifySeekAsync(
                            async () => await session.TryChangePlaybackPositionAsync(ticks).AsTask()
                                .WaitAsync(TimeSpan.FromSeconds(2)),
                            ReadPosition, TimeSpan.FromTicks(target - start).TotalSeconds, StillCurrent, () => Task.Delay(150));
                        sent = await Attempt(target);
                        if (!sent && start != 0 && StillCurrent())
                        {
                            long relative = SeekTicks(fraction, duration, 0, min, max);
                            if (relative != target) sent = await Attempt(relative);
                        }
                    }
                }
            }
            catch { /* A provider may reject position changes even while exposing playback controls. */ }

            if (!sent && StillCurrent() && IsNetEase(track))
            {
                using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(4));
                try
                {
                    sent = await _netease.SeekAsync(track.PlaybackKey, track.Title, fraction, duration,
                        () => !timeout.IsCancellationRequested && StillCurrent()).WaitAsync(timeout.Token);
                }
                catch (OperationCanceledException) { return (false, "网易云进度控件响应超时"); }
            }
            if (!StillCurrent()) return (false, "歌曲或拖动目标已切换");
            await RefreshOnceAsync();
            if (!sent) return (false, IsNetEase(track) ? _netease.FailureHint :
                $"{track.SourceApp} 未确认进度跳转");
            return (true, null);
        }

        public void Dispose()
        {
            _disposed = true;
            _pollTimer?.Dispose();
            _pollTimer = null;
        }
    }
}
