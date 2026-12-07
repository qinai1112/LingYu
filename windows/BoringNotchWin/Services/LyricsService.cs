using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Net.Http;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Dual-source synced lyrics fetcher (LRCLIB + NetEase Cloud Music).
    /// Strictly displays original lyrics only (never appends Chinese translations on foreign tracks).
    /// </summary>
    public sealed class LyricsService
    {
        public static LyricsService Shared { get; } = new LyricsService();

        private static readonly HttpClient Http = new HttpClient
        {
            Timeout = TimeSpan.FromSeconds(6)
        };

        private static readonly Regex LrcTagRegex = new Regex(
            @"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]",
            RegexOptions.Compiled);

        private readonly ConcurrentDictionary<string, List<LyricLine>> _cache = new();
        private CancellationTokenSource? _activeFetchCts;
        private string _currentTrackKey = "";
        private List<LyricLine> _currentLines = new();

        public event Action<List<LyricLine>>? LyricsLoaded;

        static LyricsService()
        {
            Http.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "BoringNotchWin/1.0");
        }

        private LyricsService() { }

        public void RequestLyricsForTrack(MusicTrackInfo track)
        {
            if (!track.HasTrack)
            {
                _currentTrackKey = "";
                _currentLines = new List<LyricLine>();
                LyricsLoaded?.Invoke(_currentLines);
                return;
            }

            string key = track.TrackKey;
            if (string.Equals(key, _currentTrackKey, StringComparison.Ordinal))
                return;

            _currentTrackKey = key;

            if (_cache.TryGetValue(key, out var cached))
            {
                _currentLines = cached;
                LyricsLoaded?.Invoke(cached);
                return;
            }

            _currentLines = new List<LyricLine>();
            LyricsLoaded?.Invoke(_currentLines);

            _activeFetchCts?.Cancel();
            _activeFetchCts?.Dispose();
            var cts = new CancellationTokenSource();
            _activeFetchCts = cts;

            _ = FetchAsync(track.Title, track.Artist, track.Album, track.DurationSeconds, key, cts.Token);
        }

        public string GetActiveLine(double positionSeconds)
        {
            var lines = _currentLines;
            if (lines.Count == 0) return "";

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

            if (idx < 0) return "";
            return lines[idx].Text;
        }

        public List<LyricLine> CurrentLines => _currentLines;

        private async Task FetchAsync(string title, string artist, string album, double duration, string key, CancellationToken ct)
        {
            List<LyricLine>? lines = null;

            // 1. Try LRCLIB first (clean original synced lyrics)
            lines = await TryFetchFromLrcLibAsync(title, artist, album, duration, ct);

            // 2. Fallback to NetEase Cloud Music original `lrc.lyric` (ignore `tlyric` translation)
            if ((lines == null || lines.Count == 0) && !ct.IsCancellationRequested)
            {
                lines = await TryFetchFromNetEaseAsync(title, artist, ct);
            }

            if (ct.IsCancellationRequested) return;

            lines ??= new List<LyricLine>();
            _cache[key] = lines;

            if (string.Equals(_currentTrackKey, key, StringComparison.Ordinal))
            {
                _currentLines = lines;
                LyricsLoaded?.Invoke(lines);
            }
        }

        private static async Task<List<LyricLine>?> TryFetchFromLrcLibAsync(
            string title, string artist, string album, double duration, CancellationToken ct)
        {
            try
            {
                string query = $"https://lrclib.net/api/search?track_name={Uri.EscapeDataString(title)}";
                if (!string.IsNullOrWhiteSpace(artist))
                {
                    query += $"&artist_name={Uri.EscapeDataString(artist)}";
                }

                using var resp = await Http.GetAsync(query, ct);
                if (!resp.IsSuccessStatusCode) return null;

                string json = await resp.Content.ReadAsStringAsync(ct);
                using var doc = JsonDocument.Parse(json);
                if (doc.RootElement.ValueKind != JsonValueKind.Array) return null;

                string? bestSynced = null;
                double bestDiff = double.MaxValue;

                foreach (var item in doc.RootElement.EnumerateArray())
                {
                    if (!item.TryGetProperty("syncedLyrics", out var syncProp) ||
                        syncProp.ValueKind != JsonValueKind.String)
                    {
                        continue;
                    }

                    string synced = syncProp.GetString() ?? "";
                    if (string.IsNullOrWhiteSpace(synced)) continue;

                    if (duration > 1 && item.TryGetProperty("duration", out var durProp) && durProp.ValueKind == JsonValueKind.Number)
                    {
                        double diff = Math.Abs(durProp.GetDouble() - duration);
                        if (diff < bestDiff)
                        {
                            bestDiff = diff;
                            bestSynced = synced;
                        }
                    }
                    else if (bestSynced == null)
                    {
                        bestSynced = synced;
                    }
                }

                if (!string.IsNullOrWhiteSpace(bestSynced))
                {
                    return ParseLrc(bestSynced);
                }
            }
            catch
            {
                // Ignore network errors
            }
            return null;
        }

        private static async Task<List<LyricLine>?> TryFetchFromNetEaseAsync(
            string title, string artist, CancellationToken ct)
        {
            try
            {
                string keyword = string.IsNullOrWhiteSpace(artist) ? title : $"{title} {artist}";
                string searchUrl = $"https://music.163.com/api/search/get/web?s={Uri.EscapeDataString(keyword)}&type=1&limit=5";
                using var searchReq = new HttpRequestMessage(HttpMethod.Get, searchUrl);
                searchReq.Headers.TryAddWithoutValidation("Referer", "https://music.163.com/");

                using var searchResp = await Http.SendAsync(searchReq, ct);
                if (!searchResp.IsSuccessStatusCode) return null;

                string searchJson = await searchResp.Content.ReadAsStringAsync(ct);
                using var searchDoc = JsonDocument.Parse(searchJson);
                if (!searchDoc.RootElement.TryGetProperty("result", out var resEl) ||
                    !resEl.TryGetProperty("songs", out var songsEl) ||
                    songsEl.ValueKind != JsonValueKind.Array)
                {
                    return null;
                }

                long songId = 0;
                foreach (var song in songsEl.EnumerateArray())
                {
                    if (song.TryGetProperty("id", out var idEl) && idEl.TryGetInt64(out long id))
                    {
                        songId = id;
                        break;
                    }
                }
                if (songId <= 0) return null;

                // Request original lrc only (lv=1, tv=0)
                string lyricUrl = $"https://music.163.com/api/song/lyric?id={songId}&lv=1&kv=-1&tv=0";
                using var lrcReq = new HttpRequestMessage(HttpMethod.Get, lyricUrl);
                lrcReq.Headers.TryAddWithoutValidation("Referer", "https://music.163.com/");

                using var lrcResp = await Http.SendAsync(lrcReq, ct);
                if (!lrcResp.IsSuccessStatusCode) return null;

                string lrcJson = await lrcResp.Content.ReadAsStringAsync(ct);
                using var lrcDoc = JsonDocument.Parse(lrcJson);
                if (lrcDoc.RootElement.TryGetProperty("lrc", out var lrcEl) &&
                    lrcEl.TryGetProperty("lyric", out var textEl) &&
                    textEl.ValueKind == JsonValueKind.String)
                {
                    string raw = textEl.GetString() ?? "";
                    return ParseLrc(raw);
                }
            }
            catch
            {
                // Ignore network errors
            }
            return null;
        }

        public static List<LyricLine> ParseLrc(string raw)
        {
            var list = new List<LyricLine>();
            if (string.IsNullOrWhiteSpace(raw)) return list;

            foreach (string rawLine in raw.Split(new[] { "\r\n", "\n" }, StringSplitOptions.RemoveEmptyEntries))
            {
                var matches = LrcTagRegex.Matches(rawLine);
                if (matches.Count == 0) continue;

                string text = LrcTagRegex.Replace(rawLine, "").Trim();
                if (string.IsNullOrWhiteSpace(text)) continue;

                // Skip metadata credits lines
                if (text.StartsWith("作词", StringComparison.Ordinal) ||
                    text.StartsWith("作曲", StringComparison.Ordinal) ||
                    text.StartsWith("编曲", StringComparison.Ordinal))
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
                        TimeSeconds = min * 60.0 + sec + frac,
                        Text = text
                    });
                }
            }

            // Deduplicate identical timestamps (keeps first = original language if mixed)
            return list
                .OrderBy(l => l.TimeSeconds)
                .GroupBy(l => Math.Round(l.TimeSeconds, 2))
                .Select(g => g.First())
                .ToList();
        }
    }
}
