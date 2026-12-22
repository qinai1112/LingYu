using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed partial class LyricsService
    {
        private static readonly HttpClient Http = new HttpClient(new SocketsHttpHandler
        {
            UseCookies = false,
            AutomaticDecompression = DecompressionMethods.All,
            PooledConnectionLifetime = TimeSpan.FromMinutes(3)
        })
        {
            Timeout = TimeSpan.FromSeconds(9)
        };

        private static readonly Regex LrcTagRegex = new Regex(
            @"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]",
            RegexOptions.Compiled);

        private static readonly Regex LrcOffsetRegex = new Regex(
            @"^\[offset:([+-]?\d+)\]$",
            RegexOptions.Compiled | RegexOptions.IgnoreCase);

        private static readonly string[] MusicPlayerAllowTokens =
        {
            "cloudmusic", "qqmusic", "kugou", "kuwo", "spotify", "applemusic",
            "appleinc.applemusicwin", "itunes", "sodamusic", "qishui", "luna",
            "lx-music", "yesplaymusic", "foobar2000", "musicbee", "aimp",
            "tidal", "ytmdesktop", "youtube music", "deezer", "qobuz", "roon",
            "plexamp", "amazonmusic", "migu", "zunemusic",
            "网易云", "qq音乐", "酷狗", "酷我", "汽水音乐", "苹果音乐"
        };

        private static readonly string[] NonMusicBlockTokens =
        {
            "chrome", "msedge", "edge", "firefox", "opera", "brave", "vivaldi", "arc",
            "360se", "360chrome", "qqbrowser", "quark", "safari",
            "douyin", "aweme", "tiktok", "bilibili", "bili", "potplayer", "vlc", "mpv",
            "mpc-hc", "mpc-be", "wmplayer", "video.ui", "zunevideo", "iqiyi", "qqlive",
            "tenvideo", "youku", "kuaishou", "xiaohongshu", "wechat", "weixin", "feishu",
            "dingtalk", "zoom", "teams", "discord", "obs64", "twitch", "netflix", "primevideo",
            "抖音", "哔哩哔哩", "爱奇艺", "腾讯视频", "优酷", "小红书", "快手", "微信"
        };

        public static LyricsService Shared { get; } = new LyricsService();

        private readonly ConcurrentDictionary<string, List<LyricLine>> _cache = new();
        private readonly ConcurrentDictionary<string, ImageSource?> _coverCache = new();
        private readonly ConcurrentDictionary<string, double> _durationCache = new();
        private CancellationTokenSource? _activeFetchCts;
        private string _currentTrackKey = "";
        private readonly ConcurrentDictionary<string, DateTime> _metadataAttempts = new();
        private Task _fetchTask = Task.CompletedTask;
        private double _currentTrackDuration;
        private DateTime _lastEmptyFetchUtc = DateTime.MinValue;
        private List<LyricLine> _currentLines = new();

        public event Action<List<LyricLine>>? LyricsLoaded;
        public event Action<string, ImageSource>? FallbackCoverLoaded;
        public event Action<string, double>? FallbackDurationLoaded;

        static LyricsService()
        {
            Http.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "Mozilla/5.0 (Windows NT 10.0; Win64; x64) BoringNotchWin/1.0");
        }

        private LyricsService() { }

        internal int DerivedCacheCount => _cache.Count + _coverCache.Count + _durationCache.Count;
        internal void ClearDerivedCaches()
        {
            _cache.Clear();
            _coverCache.Clear();
            _durationCache.Clear();
            _metadataAttempts.Clear();
        }

        public ImageSource? GetCachedFallbackCover(string trackKey)
        {
            return _coverCache.TryGetValue(trackKey, out var bmp) ? bmp : null;
        }

        public double GetCachedFallbackDuration(string trackKey)
        {
            return _durationCache.TryGetValue(trackKey, out var sec) ? sec : 0;
        }

        /// <summary>
        /// Only fetches lyrics for genuine music players; strictly skips browsers, short-video apps (Douyin/Bilibili),
        /// and video players so watching videos never triggers unrelated random lyrics.
        /// </summary>
        public static bool ShouldFetchLyrics(MusicTrackInfo track)
        {
            if (!track.HasTrack) return false;

            string appId = (track.SourceAppId ?? "").ToLowerInvariant();
            string appName = (track.SourceApp ?? "").ToLowerInvariant();
            string combined = $"{appId} {appName}";

            // 1. Always allow dedicated music players (check YouTube Music before generic browser/video)
            foreach (string allow in MusicPlayerAllowTokens)
            {
                if (combined.Contains(allow, StringComparison.OrdinalIgnoreCase))
                    return true;
            }

            // 2. Strictly block browsers, Douyin/TikTok/Bilibili, video players, social apps
            foreach (string block in NonMusicBlockTokens)
            {
                if (combined.Contains(block, StringComparison.OrdinalIgnoreCase))
                    return false;
            }

            // 3. Reject obvious web/video metadata even from unknown apps
            string artist = (track.Artist ?? "").ToLowerInvariant();
            string title = (track.Title ?? "").ToLowerInvariant();
            string[] videoHints = { "抖音", "douyin", "tiktok", "哔哩哔哩", "bilibili", "youtube", "小红书", "快手", "http://", "https://", ".com", ".cn", "视频" };
            foreach (string h in videoHints)
            {
                if (artist.Contains(h, StringComparison.OrdinalIgnoreCase) || title.Contains(h, StringComparison.OrdinalIgnoreCase))
                    return false;
            }

            return !string.IsNullOrWhiteSpace(track.Artist) && title.Length is >0 and <= 56;
        }

        public void RequestLyricsForTrack(MusicTrackInfo track, bool needsFallbackCover = false)
        {
            if (!track.HasTrack || !ShouldFetchLyrics(track))
            {
                if (string.IsNullOrEmpty(_currentTrackKey) && _currentLines.Count == 0)
                    return; // Already cleared — do not fire redundant LyricsLoaded events while idle!
                _activeFetchCts?.Cancel();
                _currentTrackKey = "";
                _currentLines = new List<LyricLine>();
                LyricsLoaded?.Invoke(_currentLines);
                return;
            }

            bool lyricsEnabled = SettingsService.Shared.Current.EnableLyrics;
            if (!lyricsEnabled)
            {
                if (needsFallbackCover) RequestMissingMetadata(track, true);
                if (!string.IsNullOrEmpty(_currentTrackKey) || _currentLines.Count > 0)
                {
                    _currentTrackKey = "";
                    _currentLines = new List<LyricLine>();
                    LyricsLoaded?.Invoke(_currentLines);
                }
                return;
            }

            // Cap in-memory cache sizes to prevent unbounded RAM growth
            if (_cache.Count > 60) _cache.Clear();
            if (_coverCache.Count > 40) _coverCache.Clear();
            if (_durationCache.Count > 60) _durationCache.Clear();

            string key = track.TrackKey;
            bool sameTrack = string.Equals(key, _currentTrackKey, StringComparison.Ordinal);
            bool durationArrivedLate = sameTrack && _currentTrackDuration <= 10 && track.DurationSeconds > 10;
            bool retryAfterEmpty = sameTrack && _currentLines.Count == 0 && _fetchTask.IsCompleted
                && (DateTime.UtcNow - _lastEmptyFetchUtc).TotalSeconds >= 12;

            if (sameTrack && !durationArrivedLate && !retryAfterEmpty)
            {
                if (_fetchTask.IsCompleted) RequestMissingMetadata(track, needsFallbackCover);
                return;
            }

            _currentTrackKey = key;
            _currentTrackDuration = track.DurationSeconds;
            if (durationArrivedLate || retryAfterEmpty)
            {
                _cache.TryRemove(key, out _);
            }

            if (_cache.TryGetValue(key, out var cached))
            {
                _currentLines = cached;
                LyricsLoaded?.Invoke(cached);
                RequestMissingMetadata(track, needsFallbackCover);
                return;
            }

            _currentLines = new List<LyricLine>();
            LyricsLoaded?.Invoke(_currentLines);

            _activeFetchCts?.Cancel();
            _activeFetchCts?.Dispose();
            var cts = new CancellationTokenSource();
            _activeFetchCts = cts;

            bool isNetEaseApp = ($"{track.SourceAppId} {track.SourceApp}").Contains("cloudmusic", StringComparison.OrdinalIgnoreCase)
                || ($"{track.SourceAppId} {track.SourceApp}").Contains("orpheus", StringComparison.OrdinalIgnoreCase)
                || ($"{track.SourceAppId} {track.SourceApp}").Contains("网易云", StringComparison.OrdinalIgnoreCase);

            _fetchTask = FetchAsync(track.Title, track.Artist, track.Album, track.DurationSeconds, key, needsFallbackCover, isNetEaseApp, cts.Token);
        }

        public (string Current, string Next) GetLyricState(double positionSeconds)
        {
            var lines = _currentLines;
            if (lines.Count == 0) return ("", "");

            double adjusted = positionSeconds + SettingsService.Shared.Current.LyricsOffsetSeconds;
            int idx = -1;
            for (int i = 0; i < lines.Count; i++)
            {
                if (lines[i].TimeSeconds <= adjusted + 0.15)
                {
                    idx = i;
                }
                else
                {
                    break;
                }
            }

            if (idx < 0)
            {
                return ("", lines[0].Text);
            }
            string current = lines[idx].Text;
            string next = (idx + 1 < lines.Count) ? lines[idx + 1].Text : "";
            return (current, next);
        }

        public (string Prev, string Current, string Next) GetThreeLineLyricState(double positionSeconds)
        {
            var lines = _currentLines;
            if (lines.Count == 0) return ("", "", "");

            double adjusted = positionSeconds + SettingsService.Shared.Current.LyricsOffsetSeconds;
            int idx = -1;
            for (int i = 0; i < lines.Count; i++)
            {
                if (lines[i].TimeSeconds <= adjusted + 0.15) idx = i;
                else break;
            }

            if (idx < 0) return ("", "", lines[0].Text);
            string prev = idx > 0 ? lines[idx - 1].Text : "";
            string current = lines[idx].Text;
            string next = (idx + 1 < lines.Count) ? lines[idx + 1].Text : "";
            return (prev, current, next);
        }

        public string GetActiveLine(double positionSeconds) => GetLyricState(positionSeconds).Current;

        public double GetActiveLineDurationSeconds(double positionSeconds)
        {
            var lines = _currentLines;
            if (lines.Count == 0) return 4.5;
            double adjusted = positionSeconds + SettingsService.Shared.Current.LyricsOffsetSeconds;
            int idx = -1;
            for (int i = 0; i < lines.Count; i++)
            {
                if (lines[i].TimeSeconds <= adjusted + 0.15) idx = i;
                else break;
            }
            if (idx < 0) return Math.Clamp(lines[0].TimeSeconds - adjusted, 2.2, 8.0);
            if (idx + 1 < lines.Count) return Math.Clamp(lines[idx + 1].TimeSeconds - lines[idx].TimeSeconds, 2.0, 10.0);
            return 4.5;
        }

        public List<LyricLine> CurrentLines => _currentLines;

        private async Task FetchAsync(
            string title, string artist, string album, double duration, string key, bool needsFallbackCover, bool isNetEaseApp, CancellationToken ct)
        {
            bool preferChineseSource = ContainsChineseOnly($"{title} {artist}");
            List<LyricLine>? lines = null;
            string? coverUrl = null;
            double fallbackDuration = 0;

            // Priority 0 (1:1 macOS): When NetEase Cloud Music is playing on Windows, read exact songId,
            // official duration, album cover, and already-downloaded local lyric cache directly from
            // %LocalAppData%\Netease\CloudMusic\webdata\file\history + webdata\lyric\<songId>!
            if (isNetEaseApp)
            {
                var localHit = await TryFetchFromNetEaseLocalAsync(title, artist, duration, ct);
                if (string.IsNullOrWhiteSpace(coverUrl)) coverUrl = localHit.CoverUrl;
                if (fallbackDuration <= 1 && localHit.DurationSeconds > 1) fallbackDuration = localHit.DurationSeconds;
                if (fallbackDuration > 1) StoreDuration(key, fallbackDuration);
                if (needsFallbackCover && !string.IsNullOrWhiteSpace(coverUrl) && !_coverCache.ContainsKey(key) && !ct.IsCancellationRequested)
                {
                    await DownloadAndCacheCoverAsync(key, coverUrl, ct);
                }
                if (localHit.Lines != null && localHit.Lines.Count > 0)
                {
                    NormalizeChineseLinesToSimplified(localHit.Lines);
                    _cache[key] = localHit.Lines;
                    if (string.Equals(_currentTrackKey, key, StringComparison.Ordinal))
                    {
                        _currentLines = localHit.Lines;
                        LyricsLoaded?.Invoke(localHit.Lines);
                    }
                    return;
                }
            }

            int[] retryDelaysMs = { 0, 2500, 7000 };
            for (int attempt = 0; attempt < retryDelaysMs.Length; attempt++)
            {
                if (retryDelaysMs[attempt] > 0)
                {
                    try { await Task.Delay(retryDelaysMs[attempt], ct); }
                    catch { return; }
                }
                if (ct.IsCancellationRequested) return;

                if (preferChineseSource)
                {
                    // Chinese songs: query NetEase + Kugou in parallel first, fallback to LRCLIB
                    var neTask = TryFetchFromNetEaseAsync(title, artist, duration > 1 ? duration : fallbackDuration, ct);
                    var kgTask = TryFetchFromKugouAsync(title, artist, duration > 1 ? duration : fallbackDuration, ct);
                    await Task.WhenAll(neTask, kgTask);
                    var ne = neTask.Result;
                    var kg = kgTask.Result;

                    if (string.IsNullOrWhiteSpace(coverUrl)) coverUrl = ne.CoverUrl;
                    if (fallbackDuration <= 1 && ne.DurationSeconds > 1) fallbackDuration = ne.DurationSeconds;

                    lines = (ne.Lines != null && ne.Lines.Count > 0) ? ne.Lines : kg;

                    if ((lines == null || lines.Count == 0) && !ct.IsCancellationRequested)
                    {
                        lines = await TryFetchFromLrcLibAsync(title, artist, album, duration > 1 ? duration : fallbackDuration, ct);
                    }
                }
                else
                {
                    // Foreign tracks: try LRCLIB + NetEase + Kugou
                    var lrcTask = TryFetchFromLrcLibAsync(title, artist, album, duration > 1 ? duration : fallbackDuration, ct);
                    var neTask = TryFetchFromNetEaseAsync(title, artist, duration > 1 ? duration : fallbackDuration, ct);
                    await Task.WhenAll(lrcTask, neTask);
                    var ne = neTask.Result;
                    if (string.IsNullOrWhiteSpace(coverUrl)) coverUrl = ne.CoverUrl;
                    if (fallbackDuration <= 1 && ne.DurationSeconds > 1) fallbackDuration = ne.DurationSeconds;

                    lines = (lrcTask.Result != null && lrcTask.Result.Count > 0) ? lrcTask.Result : ne.Lines;
                    if ((lines == null || lines.Count == 0) && !ct.IsCancellationRequested)
                    {
                        lines = await TryFetchFromKugouAsync(title, artist, duration > 1 ? duration : fallbackDuration, ct);
                    }
                }

                if (ct.IsCancellationRequested) return;

                if (fallbackDuration > 1)
                {
                    StoreDuration(key, fallbackDuration);
                }
                if (needsFallbackCover && !string.IsNullOrWhiteSpace(coverUrl) && !_coverCache.ContainsKey(key) && !ct.IsCancellationRequested)
                {
                    await DownloadAndCacheCoverAsync(key, coverUrl, ct);
                }

                if (lines != null && lines.Count > 0)
                {
                    NormalizeChineseLinesToSimplified(lines);
                    _cache[key] = lines;
                    if (string.Equals(_currentTrackKey, key, StringComparison.Ordinal))
                    {
                        _currentLines = lines;
                        LyricsLoaded?.Invoke(lines);
                    }
                    return;
                }
            }

            if (ct.IsCancellationRequested) return;
            _lastEmptyFetchUtc = DateTime.UtcNow;
            if (string.Equals(_currentTrackKey, key, StringComparison.Ordinal))
            {
                _currentLines = new List<LyricLine>();
                LyricsLoaded?.Invoke(_currentLines);
            }
        }


        private void StoreDuration(string key, double seconds)
        {
            if (seconds <= 1 || !double.IsFinite(seconds)) return;
            if (_durationCache.Count > 60) _durationCache.Clear();
            _durationCache[key] = seconds;
            if (_currentTrackKey == key) _currentTrackDuration = seconds;
            FallbackDurationLoaded?.Invoke(key, seconds);
        }

        private void RequestMissingMetadata(MusicTrackInfo track, bool needsCover)
        {
            string key = track.TrackKey;
            bool cover = needsCover && !_coverCache.ContainsKey(key);
            if (!cover && (track.DurationSeconds > 1 || _durationCache.ContainsKey(key))) return;
            // Several TrackUpdated events per second may see the same missing artwork.
            var now = DateTime.UtcNow;
            if (_metadataAttempts.TryGetValue(key, out var last) && (now - last).TotalSeconds < 60) return;
            if (_metadataAttempts.Count > 60) _metadataAttempts.Clear();
            _metadataAttempts[key] = now;
            _ = FetchMetadataAsync(track.Title, track.Artist, track.DurationSeconds, key, cover);
        }

        private async Task FetchMetadataAsync(string title, string artist, double duration, string key, bool cover)
        {
            try
            {
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(7));
                var ne = await TryFetchFromNetEaseAsync(title, artist, duration, cts.Token,
                    fetchLyrics: false, fetchCover: cover);
                StoreDuration(key, ne.DurationSeconds);
                if (!cover) return;
                if (_coverCache.Count > 40) _coverCache.Clear();
                string? coverUrl = ne.CoverUrl;
                if (string.IsNullOrWhiteSpace(coverUrl))
                    coverUrl = await TryFetchItunesCoverAsync(title, artist, cts.Token);
                if (!string.IsNullOrWhiteSpace(coverUrl))
                    await DownloadAndCacheCoverAsync(key, coverUrl, cts.Token);
            }
            catch { }
        }

        private async Task DownloadAndCacheCoverAsync(string key, string coverUrl, CancellationToken ct)
        {
            try
            {
                string httpsUrl = coverUrl.StartsWith("http://", StringComparison.OrdinalIgnoreCase)
                    ? "https://" + coverUrl[7..]
                    : coverUrl;
                string sizedUrl = httpsUrl.Contains("music.126.net", StringComparison.OrdinalIgnoreCase) && !httpsUrl.Contains('?')
                    ? $"{httpsUrl}?param=260y260"
                    : httpsUrl;
                byte[] bytes = await Http.GetByteArrayAsync(sizedUrl, ct);
                if (bytes.Length == 0 || bytes.Length > 5 * 1024 * 1024) return;

                using var ms = new MemoryStream(bytes);
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.DecodePixelWidth = 260;
                bmp.StreamSource = ms;
                bmp.EndInit();
                bmp.Freeze();

                _coverCache[key] = bmp;
                FallbackCoverLoaded?.Invoke(key, bmp);
            }
            catch
            {
                _coverCache[key] = null;
            }
        }

        /// <summary>
        /// Converts Traditional Chinese lines to Simplified Chinese ONLY when the entire track
        /// does NOT contain Japanese kana or Korean hangul (preserving foreign original lyrics).
        /// </summary>
    }
}
