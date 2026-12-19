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
    /// <summary>
    /// Dual-source synced lyrics + fallback album cover fetcher (NetEase Cloud Music + LRCLIB).
    /// - Prioritizes NetEase for Chinese tracks and converts Traditional Chinese lyrics to Simplified Chinese.
    /// - Strictly preserves original Japanese/Korean/English lyrics (never translates foreign tracks).
    /// - Automatically fetches album cover art for domestic players (NetEase / QQ / Kugou) when SMTC omits artwork.
    /// </summary>
    public sealed class LyricsService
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

        private static string CleanTitleForSearch(string title)
        {
            if (string.IsNullOrWhiteSpace(title)) return "";
            string s = Regex.Replace(title, @"\s*[\(\[（【](?:feat\.?|ft\.?|live|remaster(?:ed)?|version|ver\.?|explicit|official|纯享|现场|伴奏)[^\)\]）】]*[\)\]）】]", "", RegexOptions.IgnoreCase);
            s = Regex.Replace(s, @"\s*-\s*(?:remaster(?:ed)?|live|single|radio edit).*$", "", RegexOptions.IgnoreCase);
            return s.Trim();
        }

        private static async Task<(List<LyricLine>? Lines, string? CoverUrl, double DurationSeconds)> TryFetchFromNetEaseLocalAsync(
            string title, string artist, double targetDuration, CancellationToken ct)
        {
            try
            {
                string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
                string webdataDir = Path.Combine(localAppData, "Netease", "CloudMusic", "webdata");
                if (!Directory.Exists(webdataDir)) return (null, null, 0);

                long matchedId = 0;
                string? matchedCover = null;
                double matchedDuration = 0;
                double bestScore = double.MinValue;

                string[] candidateFiles =
                {
                    Path.Combine(webdataDir, "file", "history"),
                    Path.Combine(webdataDir, "file", "queue")
                };

                string normTitle = (title ?? "").Trim().ToLowerInvariant();
                string cleanTitle = CleanTitleForSearch(title ?? "").ToLowerInvariant();

                foreach (string filePath in candidateFiles)
                {
                    if (!File.Exists(filePath)) continue;
                    try
                    {
                        string rawJson;
                        using (var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                        using (var sr = new StreamReader(fs))
                        {
                            rawJson = sr.ReadToEnd();
                        }
                        if (string.IsNullOrWhiteSpace(rawJson)) continue;
                        using var doc = JsonDocument.Parse(rawJson);
                        if (doc.RootElement.ValueKind != JsonValueKind.Array) continue;

                        int index = 0;
                        foreach (var item in doc.RootElement.EnumerateArray())
                        {
                            if (index++ >= 40) break;
                            JsonElement trackEl = item.TryGetProperty("track", out var t) && t.ValueKind == JsonValueKind.Object ? t : item;
                            if (!trackEl.TryGetProperty("id", out var idEl) || !idEl.TryGetInt64(out long sid) || sid <= 0)
                                continue;

                            string cTitle = trackEl.TryGetProperty("name", out var nEl) && nEl.ValueKind == JsonValueKind.String ? (nEl.GetString() ?? "") : "";
                            string cArtist = "";
                            if ((trackEl.TryGetProperty("artists", out var arEl) || trackEl.TryGetProperty("ar", out arEl)) && arEl.ValueKind == JsonValueKind.Array)
                            {
                                var names = new List<string>();
                                foreach (var a in arEl.EnumerateArray())
                                {
                                    if (a.TryGetProperty("name", out var an) && an.ValueKind == JsonValueKind.String)
                                    {
                                        string n = an.GetString() ?? "";
                                        if (!string.IsNullOrWhiteSpace(n)) names.Add(n);
                                    }
                                }
                                cArtist = string.Join("/", names);
                            }
                            double cDur = ReadSongDuration(trackEl);
                            string? cCover = null;
                            if ((trackEl.TryGetProperty("album", out var alEl) || trackEl.TryGetProperty("al", out alEl)) && alEl.ValueKind == JsonValueKind.Object)
                            {
                                if (alEl.TryGetProperty("picUrl", out var pEl) && pEl.ValueKind == JsonValueKind.String)
                                    cCover = pEl.GetString();
                            }

                            string ctLower = cTitle.Trim().ToLowerInvariant();
                            double score = CandidateMatchScore(title ?? "", artist, targetDuration, cTitle, cArtist, cDur);
                            if (ctLower == normTitle || (!string.IsNullOrEmpty(cleanTitle) && ctLower == cleanTitle)) score += 40;
                            if (index == 1 && filePath.EndsWith("history", StringComparison.OrdinalIgnoreCase)) score += 12;

                            if (score > bestScore && (ctLower == normTitle || ctLower.Contains(normTitle) || normTitle.Contains(ctLower) || (!string.IsNullOrEmpty(cleanTitle) && ctLower.Contains(cleanTitle))))
                            {
                                bestScore = score;
                                matchedId = sid;
                                matchedCover = cCover;
                                matchedDuration = cDur;
                            }
                        }
                        if (matchedId > 0) break;
                    }
                    catch { }
                }

                if (matchedId <= 0) return (null, null, 0);

                // Step 1: Check NetEase's own already-downloaded local lyric cache file (0ms, works even offline!)
                string localLyricFile = Path.Combine(webdataDir, "lyric", matchedId.ToString(CultureInfo.InvariantCulture));
                if (File.Exists(localLyricFile))
                {
                    try
                    {
                        string cachedJson;
                        using (var fs = new FileStream(localLyricFile, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
                        using (var sr = new StreamReader(fs))
                        {
                            cachedJson = sr.ReadToEnd();
                        }
                        var localLines = ExtractLrcFromNetEaseJson(cachedJson);
                        if (localLines != null && localLines.Count > 0)
                        {
                            return (localLines, matchedCover, matchedDuration);
                        }
                    }
                    catch { }
                }

                // Step 2: Direct NetEase official lyric API by exact songId
                var apiLines = await FetchNetEaseLyricBySongIdAsync(matchedId, ct);
                return (apiLines, matchedCover, matchedDuration);
            }
            catch
            {
                return (null, null, 0);
            }
        }

        private static List<LyricLine>? ExtractLrcFromNetEaseJson(string json)
        {
            if (string.IsNullOrWhiteSpace(json)) return null;
            try
            {
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("lrc", out var lrcEl) &&
                    lrcEl.TryGetProperty("lyric", out var textEl) &&
                    textEl.ValueKind == JsonValueKind.String)
                {
                    var parsed = ParseLrc(textEl.GetString() ?? "");
                    if (parsed.Count > 0) return parsed;
                }
                if (doc.RootElement.TryGetProperty("lyric", out var directEl) && directEl.ValueKind == JsonValueKind.String)
                {
                    var parsed = ParseLrc(directEl.GetString() ?? "");
                    if (parsed.Count > 0) return parsed;
                }
            }
            catch { }
            return null;
        }

        private static async Task<List<LyricLine>?> FetchNetEaseLyricBySongIdAsync(long songId, CancellationToken ct)
        {
            try
            {
                string lyricUrl = $"https://music.163.com/api/song/lyric?id={songId}&lv=1&kv=-1&tv=0";
                using var lrcReq = new HttpRequestMessage(HttpMethod.Get, lyricUrl);
                lrcReq.Headers.TryAddWithoutValidation("Referer", "https://music.163.com/");
                lrcReq.Headers.TryAddWithoutValidation("Cookie", "appver=2.9.7; os=pc");
                using var lrcResp = await Http.SendAsync(lrcReq, ct);
                if (!lrcResp.IsSuccessStatusCode) return null;
                string lrcJson = await lrcResp.Content.ReadAsStringAsync(ct);
                return ExtractLrcFromNetEaseJson(lrcJson);
            }
            catch
            {
                return null;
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
        private static void NormalizeChineseLinesToSimplified(List<LyricLine> lines)
        {
            if (lines.Count == 0) return;

            bool hasJapaneseOrKorean = false;
            bool hasHan = false;
            foreach (var l in lines)
            {
                foreach (char c in l.Text)
                {
                    if (IsJapaneseKana(c) || IsKoreanHangul(c))
                    {
                        hasJapaneseOrKorean = true;
                        break;
                    }
                    if (IsCjkHan(c)) hasHan = true;
                }
                if (hasJapaneseOrKorean) break;
            }

            if (!hasHan || hasJapaneseOrKorean) return;

            foreach (var l in lines)
            {
                l.Text = Win32Native.ToSimplifiedChinese(l.Text);
            }
        }

        private static bool ContainsChineseOnly(string text)
        {
            bool hasHan = false;
            foreach (char c in text)
            {
                if (IsJapaneseKana(c) || IsKoreanHangul(c)) return false;
                if (IsCjkHan(c)) hasHan = true;
            }
            return hasHan;
        }

        private static bool IsCjkHan(char c) => (c >= 0x4E00 && c <= 0x9FFF) || (c >= 0x3400 && c <= 0x4DBF);
        private static bool IsJapaneseKana(char c) => (c >= 0x3040 && c <= 0x30FF) || (c >= 0x31F0 && c <= 0x31FF);
        private static bool IsKoreanHangul(char c) => (c >= 0xAC00 && c <= 0xD7AF) || (c >= 0x1100 && c <= 0x11FF);

        private static string PrimaryArtistName(string artist)
        {
            if (string.IsNullOrWhiteSpace(artist)) return "";
            string[] parts = artist.Split(new[] { '/', ',', '、', '&', ';', '，' }, StringSplitOptions.RemoveEmptyEntries);
            return parts.Length > 0 ? parts[0].Trim() : artist.Trim();
        }

        private static double CandidateMatchScore(
            string reqTitle, string reqArtist, double reqDuration,
            string candTitle, string candArtist, double candDuration)
        {
            double score = 0;
            string rTitle = (reqTitle ?? "").Trim().ToLowerInvariant();
            string cTitle = (candTitle ?? "").Trim().ToLowerInvariant();
            string rArtist = PrimaryArtistName(reqArtist ?? "").ToLowerInvariant();
            string cArtist = (candArtist ?? "").Trim().ToLowerInvariant();

            if (!string.IsNullOrEmpty(rTitle) && !string.IsNullOrEmpty(cTitle))
            {
                if (cTitle == rTitle) score += 50;
                else if (cTitle.Contains(rTitle) || rTitle.Contains(cTitle)) score += 25;
            }

            if (!string.IsNullOrEmpty(rArtist) && !string.IsNullOrEmpty(cArtist))
            {
                if (cArtist.Contains(rArtist) || rArtist.Contains(cArtist)) score += 35;
            }

            if (reqDuration > 10 && candDuration > 10)
            {
                double diff = Math.Abs(candDuration - reqDuration);
                if (diff <= 2.0) score += 45;
                else if (diff <= 5.0) score += 25;
                else if (diff <= 10.0) score += 8;
                else if (diff <= 20.0) score -= 12;
                else score -= 25;
            }

            string[] variantTokens = { "live", "remix", "dj", "cover", "instrumental", "伴奏", "翻唱", "现场", "演唱会", "纯音乐" };
            foreach (string tok in variantTokens)
            {
                bool candHas = cTitle.Contains(tok, StringComparison.OrdinalIgnoreCase);
                bool reqHas = rTitle.Contains(tok, StringComparison.OrdinalIgnoreCase);
                if (candHas && !reqHas) score -= 35;
            }

            return score;
        }

        private static async Task<List<LyricLine>?> TryFetchFromLrcLibAsync(
            string title, string artist, string album, double duration, CancellationToken ct)
        {
            async Task<(List<LyricLine>? Lines, double Score)> SearchOnceAsync(bool includeArtist)
            {
                try
                {
                    string query = $"https://lrclib.net/api/search?track_name={Uri.EscapeDataString(title)}";
                    if (includeArtist && !string.IsNullOrWhiteSpace(artist))
                    {
                        query += $"&artist_name={Uri.EscapeDataString(PrimaryArtistName(artist))}";
                    }

                    using var resp = await Http.GetAsync(query, ct);
                    if (!resp.IsSuccessStatusCode) return (null, double.MinValue);

                    string json = await resp.Content.ReadAsStringAsync(ct);
                    using var doc = JsonDocument.Parse(json);
                    if (doc.RootElement.ValueKind != JsonValueKind.Array) return (null, double.MinValue);

                    string? bestSynced = null;
                    double bestScore = double.MinValue;

                    foreach (var item in doc.RootElement.EnumerateArray())
                    {
                        if (!item.TryGetProperty("syncedLyrics", out var syncProp) ||
                            syncProp.ValueKind != JsonValueKind.String)
                        {
                            continue;
                        }

                        string synced = syncProp.GetString() ?? "";
                        if (string.IsNullOrWhiteSpace(synced)) continue;

                        string candTitle = item.TryGetProperty("trackName", out var tProp) && tProp.ValueKind == JsonValueKind.String ? (tProp.GetString() ?? "") : "";
                        string candArtist = item.TryGetProperty("artistName", out var aProp) && aProp.ValueKind == JsonValueKind.String ? (aProp.GetString() ?? "") : "";
                        double candDur = item.TryGetProperty("duration", out var durProp) && durProp.ValueKind == JsonValueKind.Number ? durProp.GetDouble() : 0;

                        double score = CandidateMatchScore(title, artist, duration, candTitle, candArtist, candDur);
                        if (score > bestScore)
                        {
                            bestScore = score;
                            bestSynced = synced;
                        }
                    }

                    if (!string.IsNullOrWhiteSpace(bestSynced) && bestScore >= 20)
                    {
                        return (ParseLrc(bestSynced), bestScore);
                    }
                }
                catch { }
                return (null, double.MinValue);
            }

            var first = await SearchOnceAsync(includeArtist: true);
            if (first.Lines != null && first.Lines.Count > 0 && first.Score >= 40)
                return first.Lines;
            if (!string.IsNullOrWhiteSpace(artist) && !ct.IsCancellationRequested)
            {
                var fallback = await SearchOnceAsync(includeArtist: false);
                if (fallback.Lines != null && fallback.Lines.Count > 0 && fallback.Score > first.Score)
                    return fallback.Lines;
            }
            return first.Lines;
        }

        private static async Task<List<LyricLine>?> TryFetchFromKugouAsync(
            string title, string artist, double targetDuration, CancellationToken ct)
        {
            try
            {
                string primaryArtist = PrimaryArtistName(artist);
                string keyword = string.IsNullOrWhiteSpace(primaryArtist) ? title : $"{title} {primaryArtist}";
                string searchUrl = $"https://krcs.kugou.com/search?ver=1&man=yes&client=mobi&keyword={Uri.EscapeDataString(keyword)}";
                if (targetDuration > 10)
                {
                    searchUrl += $"&duration={(long)Math.Round(targetDuration * 1000.0)}";
                }

                using var resp = await Http.GetAsync(searchUrl, ct);
                if (!resp.IsSuccessStatusCode) return null;
                string json = await resp.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(json);
                if (!doc.RootElement.TryGetProperty("candidates", out var candsEl) || candsEl.ValueKind != JsonValueKind.Array)
                    return null;

                var ranked = new List<(string Id, string AccessKey, double Score)>();
                foreach (var item in candsEl.EnumerateArray())
                {
                    string id = item.TryGetProperty("id", out var idEl) && idEl.ValueKind == JsonValueKind.String ? (idEl.GetString() ?? "") : "";
                    string key = item.TryGetProperty("accesskey", out var kEl) && kEl.ValueKind == JsonValueKind.String ? (kEl.GetString() ?? "") : "";
                    if (string.IsNullOrEmpty(id) || string.IsNullOrEmpty(key)) continue;

                    string cTitle = item.TryGetProperty("song", out var sEl) && sEl.ValueKind == JsonValueKind.String ? (sEl.GetString() ?? "") : "";
                    string cArtist = item.TryGetProperty("singer", out var aEl) && aEl.ValueKind == JsonValueKind.String ? (aEl.GetString() ?? "") : "";
                    double cDur = item.TryGetProperty("duration", out var dEl) && dEl.ValueKind == JsonValueKind.Number ? dEl.GetDouble() / 1000.0 : 0;

                    double score = CandidateMatchScore(title ?? "", artist, targetDuration, cTitle, cArtist, cDur);
                    ranked.Add((id, key, score));
                }

                foreach (var cand in ranked.OrderByDescending(x => x.Score).Take(3))
                {
                    if (cand.Score < 20) break;
                    string dlUrl = $"https://krcs.kugou.com/download?ver=1&client=pc&id={Uri.EscapeDataString(cand.Id)}&accesskey={Uri.EscapeDataString(cand.AccessKey)}&fmt=lrc&charset=utf8";
                    using var dlResp = await Http.GetAsync(dlUrl, ct);
                    if (!dlResp.IsSuccessStatusCode) continue;
                    string dlJson = await dlResp.Content.ReadAsStringAsync(ct);
                    using var dlDoc = JsonDocument.Parse(dlJson);
                    if (dlDoc.RootElement.TryGetProperty("content", out var contentEl) && contentEl.ValueKind == JsonValueKind.String)
                    {
                        string b64 = contentEl.GetString() ?? "";
                        if (string.IsNullOrWhiteSpace(b64)) continue;
                        string rawLrc = System.Text.Encoding.UTF8.GetString(Convert.FromBase64String(b64));
                        var parsed = ParseLrc(rawLrc);
                        if (parsed.Count > 0) return parsed;
                    }
                }
            }
            catch { }
            return null;
        }

        internal static double ReadSongDuration(JsonElement song)
        {
            foreach (string name in new[] { "duration", "dt" })
            {
                if (song.TryGetProperty(name, out var value) && value.ValueKind == JsonValueKind.Number &&
                    value.TryGetDouble(out var ms) && ms > 1000 && ms <= 86_400_000) return ms / 1000;
            }
            return 0;
        }

        private static async Task<List<string>> SearchNetEaseSongsJsonMultiAsync(string keyword, CancellationToken ct)
        {
            var results = new List<string>(2);
            // 1. Web search endpoint (most reliable for official catalog tracks)
            try
            {
                string searchUrl = $"https://music.163.com/api/search/get/web?s={Uri.EscapeDataString(keyword)}&type=1&limit=10";
                using var searchReq = new HttpRequestMessage(HttpMethod.Get, searchUrl);
                searchReq.Headers.TryAddWithoutValidation("Referer", "https://music.163.com/");
                searchReq.Headers.TryAddWithoutValidation("Cookie", "appver=2.9.7; os=pc");
                using var searchResp = await Http.SendAsync(searchReq, ct);
                if (searchResp.IsSuccessStatusCode)
                {
                    string body = await searchResp.Content.ReadAsStringAsync(ct);
                    if (body.Contains("\"songs\":[{", StringComparison.Ordinal))
                        results.Add(body);
                }
            }
            catch { }

            // 2. CloudSearch PC endpoint (fills in newer/unindexed catalog tracks)
            if (results.Count == 0)
            {
                try
                {
                    using var postReq = new HttpRequestMessage(HttpMethod.Post, "https://music.163.com/api/cloudsearch/pc");
                    postReq.Headers.TryAddWithoutValidation("Referer", "https://music.163.com/");
                    postReq.Headers.TryAddWithoutValidation("Cookie", "appver=2.9.7; os=pc");
                    postReq.Content = new FormUrlEncodedContent(new[]
                    {
                        new KeyValuePair<string, string>("s", keyword),
                        new KeyValuePair<string, string>("type", "1"),
                        new KeyValuePair<string, string>("limit", "10"),
                        new KeyValuePair<string, string>("offset", "0")
                    });
                    using var postResp = await Http.SendAsync(postReq, ct);
                    if (postResp.IsSuccessStatusCode)
                    {
                        string body = await postResp.Content.ReadAsStringAsync(ct);
                        if (body.Contains("\"songs\":[{", StringComparison.Ordinal))
                            results.Add(body);
                    }
                }
                catch { }
            }
            return results;
        }

        private static async Task<(List<LyricLine>? Lines, string? CoverUrl, double DurationSeconds)> TryFetchFromNetEaseAsync(
            string title, string artist, double targetDuration, CancellationToken ct, bool fetchLyrics = true, bool fetchCover = true)
        {
            try
            {
                string searchTitle = CleanTitleForSearch(title);
                if (string.IsNullOrWhiteSpace(searchTitle)) searchTitle = title;
                string primaryArtist = PrimaryArtistName(artist);
                string keyword = string.IsNullOrWhiteSpace(primaryArtist) ? searchTitle : $"{searchTitle} {primaryArtist}";

                var jsonList = await SearchNetEaseSongsJsonMultiAsync(keyword, ct);
                if (jsonList.Count == 0 && !string.IsNullOrWhiteSpace(primaryArtist))
                {
                    jsonList = await SearchNetEaseSongsJsonMultiAsync(searchTitle, ct);
                }
                if (jsonList.Count == 0) return (null, null, 0);

                var seenIds = new HashSet<long>();
                var ranked = new List<(long SongId, string? CoverUrl, double DurationSeconds, double Score)>();
                foreach (string searchJson in jsonList)
                {
                    using var searchDoc = JsonDocument.Parse(searchJson);
                    if (!searchDoc.RootElement.TryGetProperty("result", out var resEl) ||
                        !resEl.TryGetProperty("songs", out var songsEl) ||
                        songsEl.ValueKind != JsonValueKind.Array)
                    {
                        continue;
                    }

                    foreach (var song in songsEl.EnumerateArray())
                    {
                        if (!song.TryGetProperty("id", out var idEl) || !idEl.TryGetInt64(out long id) || !seenIds.Add(id))
                            continue;

                        string candTitle = song.TryGetProperty("name", out var nameEl) && nameEl.ValueKind == JsonValueKind.String
                            ? (nameEl.GetString() ?? "")
                            : "";
                        string candArtist = "";
                        if ((song.TryGetProperty("ar", out var artistsEl) || song.TryGetProperty("artists", out artistsEl)) && artistsEl.ValueKind == JsonValueKind.Array)
                        {
                            var names = new List<string>();
                            foreach (var a in artistsEl.EnumerateArray())
                            {
                                if (a.TryGetProperty("name", out var an) && an.ValueKind == JsonValueKind.String)
                                {
                                    string s = an.GetString() ?? "";
                                    if (!string.IsNullOrWhiteSpace(s)) names.Add(s);
                                }
                            }
                            candArtist = string.Join("/", names);
                        }

                        double candDur = ReadSongDuration(song);

                        string? candCover = null;
                        if (song.TryGetProperty("al", out var albEl) || song.TryGetProperty("album", out albEl))
                        {
                            if (albEl.TryGetProperty("picUrl", out var picEl) && picEl.ValueKind == JsonValueKind.String)
                            {
                                string? rawPic = picEl.GetString();
                                if (!string.IsNullOrWhiteSpace(rawPic) && !rawPic.Contains("5639395138885805", StringComparison.Ordinal))
                                {
                                    candCover = rawPic;
                                }
                            }
                        }

                        double score = CandidateMatchScore(searchTitle, artist, targetDuration, candTitle, candArtist, candDur);
                        double validDur = score >= 45 && (candTitle.Trim().Equals(title.Trim(), StringComparison.OrdinalIgnoreCase)
                            || candTitle.Trim().Equals(searchTitle.Trim(), StringComparison.OrdinalIgnoreCase)) ? candDur : 0;
                        ranked.Add((id, candCover, validDur, score));
                    }
                }

                if (ranked.Count == 0) return (null, null, 0);
                ranked.Sort((a, b) => b.Score.CompareTo(a.Score));

                var top = ranked[0];
                string? coverUrl = top.CoverUrl;
                double durationSeconds = top.DurationSeconds;

                if (!fetchCover && !fetchLyrics) return (null, null, durationSeconds);

                if (fetchCover && string.IsNullOrWhiteSpace(coverUrl))
                {
                    coverUrl = await TryFetchNetEaseSongCoverAsync(top.SongId, ct);
                }
                if (fetchCover && string.IsNullOrWhiteSpace(coverUrl))
                {
                    coverUrl = await TryFetchItunesCoverAsync(title, artist, ct);
                }

                if (!fetchLyrics) return (null, coverUrl, durationSeconds);

                // Try top 5 ranked candidates in score order (never drop top matches on minor duration diffs)
                foreach (var entry in ranked.Take(5))
                {
                    var parsed = await FetchNetEaseLyricBySongIdAsync(entry.SongId, ct);
                    if (parsed != null && parsed.Count > 0)
                    {
                        return (parsed, coverUrl ?? entry.CoverUrl, durationSeconds > 1 ? durationSeconds : entry.DurationSeconds);
                    }
                }
                return (null, coverUrl, durationSeconds);
            }
            catch
            {
                return (null, null, 0);
            }
        }

        private static async Task<string?> TryFetchNetEaseSongCoverAsync(long songId, CancellationToken ct)
        {
            try
            {
                string detailUrl = $"https://music.163.com/api/song/detail/?id={songId}&ids=%5B{songId}%5D";
                using var req = new HttpRequestMessage(HttpMethod.Get, detailUrl);
                req.Headers.TryAddWithoutValidation("Referer", "https://music.163.com/");
                using var resp = await Http.SendAsync(req, ct);
                if (!resp.IsSuccessStatusCode) return null;

                string json = await resp.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("songs", out var songs) &&
                    songs.ValueKind == JsonValueKind.Array &&
                    songs.GetArrayLength() > 0)
                {
                    var first = songs[0];
                    if (first.TryGetProperty("album", out var alb) &&
                        alb.TryGetProperty("picUrl", out var pic) &&
                        pic.ValueKind == JsonValueKind.String)
                    {
                        return pic.GetString();
                    }
                    if (first.TryGetProperty("al", out var al) &&
                        al.TryGetProperty("picUrl", out var alPic) &&
                        alPic.ValueKind == JsonValueKind.String)
                    {
                        return alPic.GetString();
                    }
                }
            }
            catch { }
            return null;
        }

        private static async Task<string?> TryFetchItunesCoverAsync(string title, string artist, CancellationToken ct)
        {
            try
            {
                string term = string.IsNullOrWhiteSpace(artist) ? title : $"{title} {artist}";
                string url = $"https://itunes.apple.com/search?term={Uri.EscapeDataString(term)}&entity=song&limit=3";
                using var resp = await Http.GetAsync(url, ct);
                if (!resp.IsSuccessStatusCode) return null;
                string json = await resp.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.TryGetProperty("results", out var results) &&
                    results.ValueKind == JsonValueKind.Array)
                {
                    foreach (var item in results.EnumerateArray())
                    {
                        if (item.TryGetProperty("artworkUrl100", out var artProp) && artProp.ValueKind == JsonValueKind.String)
                        {
                            string artUrl = artProp.GetString() ?? "";
                            if (!string.IsNullOrWhiteSpace(artUrl))
                            {
                                return artUrl.Replace("100x100bb", "300x300bb", StringComparison.OrdinalIgnoreCase);
                            }
                        }
                    }
                }
            }
            catch { }
            return null;
        }

        public static List<LyricLine> ParseLrc(string raw)
        {
            var list = new List<LyricLine>();
            if (string.IsNullOrWhiteSpace(raw)) return list;

            double offsetSeconds = 0;
            string[] rawLines = raw.Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries);
            foreach (string rawLine in rawLines)
            {
                var offsetMatch = LrcOffsetRegex.Match(rawLine.Trim());
                if (offsetMatch.Success && double.TryParse(offsetMatch.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out double offsetMs))
                {
                    offsetSeconds = offsetMs / 1000.0;
                    break;
                }
            }

            foreach (string rawLine in rawLines)
            {
                var matches = LrcTagRegex.Matches(rawLine);
                if (matches.Count == 0) continue;

                string text = LrcTagRegex.Replace(rawLine, "").Trim();
                if (string.IsNullOrWhiteSpace(text)) continue;

                if (text.StartsWith("作词", StringComparison.Ordinal) ||
                    text.StartsWith("作曲", StringComparison.Ordinal) ||
                    text.StartsWith("编曲", StringComparison.Ordinal) ||
                    text == "纯音乐，请欣赏" || text == "纯音乐,请欣赏")
                {
                    continue;
                }

                foreach (Match m in matches)
                {
                    int min = int.Parse(m.Groups[1].Value, CultureInfo.InvariantCulture);
                    int sec = int.Parse(m.Groups[2].Value, CultureInfo.InvariantCulture);
                    double frac = 0;
                    if (m.Groups[3].Success)
                    {
                        string fracStr = m.Groups[3].Value;
                        double parsed = double.Parse(fracStr, CultureInfo.InvariantCulture);
                        frac = fracStr.Length switch
                        {
                            1 => parsed / 10.0,
                            2 => parsed / 100.0,
                            _ => parsed / 1000.0
                        };
                    }

                    list.Add(new LyricLine
                    {
                        TimeSeconds = Math.Max(0, min * 60.0 + sec + frac - offsetSeconds),
                        Text = text
                    });
                }
            }

            return list
                .OrderBy(l => l.TimeSeconds)
                .GroupBy(l => Math.Round(l.TimeSeconds, 2))
                .Select(g => g.First())
                .ToList();
        }
    }
}
