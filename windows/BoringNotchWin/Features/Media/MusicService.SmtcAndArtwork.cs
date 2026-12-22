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
    public sealed partial class MusicService
    {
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

    }
}
