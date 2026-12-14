using System;
using System.Collections.Concurrent;
using System.Diagnostics;
using System.IO;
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

        public static MusicService Shared { get; } = new MusicService();

        private GlobalSystemMediaTransportControlsSessionManager? _sessionManager;
        private GlobalSystemMediaTransportControlsSession? _activeSession;
        private Timer? _pollTimer;
        private int _pollingGate;
        private int _playPauseGate;
        private bool _windowPaused;
        private string _seekTrack = "";
        private bool _disposed;

        private string _lastArtKey = "";
        private ImageSource? _cachedArt;
        private Color _cachedAccent = Color.FromRgb(56, 189, 248);
        private readonly ConcurrentDictionary<string, ImageSource?> _appIconCache = new();

        private string _lastTrackKey = "";
        private double _estimatedPosition;
        private DateTime _lastTickUtc = DateTime.UtcNow;
        private bool _usingFallbackWindowPlayer;
        private DateTime _seekHoldUntilUtc = DateTime.MinValue;
        private double _seekHoldPosition;
        private bool _wasPlaying;
        private DateTimeOffset _lastRawTimelineUpdated = DateTimeOffset.MinValue;
        private double _lastRawTimelinePos = -1;
        private bool _timelineStaleAfterResume;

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
            _pollTimer = new Timer(_ => _ = RefreshOnceAsync(), null, 250, 250);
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

                if (!string.Equals(next.TrackKey, _lastTrackKey, StringComparison.Ordinal))
                {
                    _lastTrackKey = next.TrackKey;
                    _seekHoldUntilUtc = DateTime.MinValue;
                    _timelineStaleAfterResume = false;
                    _lastRawTimelineUpdated = DateTimeOffset.MinValue;
                    _lastRawTimelinePos = -1;
                    if (!next.HasExactTimeline)
                    {
                        _estimatedPosition = 0;
                        next.PositionSeconds = 0;
                    }
                }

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

                // Diff before firing TrackUpdated (0.25s granularity while playing for smooth lyrics sync, 0Hz when idle)
                var prev = CurrentTrack;
                bool changed = prev.HasTrack != next.HasTrack
                    || prev.IsPlaying != next.IsPlaying
                    || !string.Equals(prev.TrackKey, next.TrackKey, StringComparison.Ordinal)
                    || !string.Equals(prev.SourceApp, next.SourceApp, StringComparison.Ordinal)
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
            }
        }

        private async Task<MusicTrackInfo?> TryReadSmtcAsync(double dt)
        {
            if (_sessionManager == null) return null;

            var session = PickBestSession(_sessionManager);
            _activeSession = session;
            if (session == null) return null;

            GlobalSystemMediaTransportControlsSessionMediaProperties? props;
            try
            {
                props = await session.TryGetMediaPropertiesAsync();
            }
            catch
            {
                return null;
            }

            if (props == null || string.IsNullOrWhiteSpace(props.Title))
                return null;

            var playback = session.GetPlaybackInfo();
            bool isPlaying = playback?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
            bool canSeek = playback?.Controls?.IsPlaybackPositionEnabled == true;

            var timeline = session.GetTimelineProperties();
            double startSec = timeline != null ? Math.Max(0, timeline.StartTime.TotalSeconds) : 0;
            double endSec = timeline != null ? Math.Max(0, timeline.EndTime.TotalSeconds) : 0;
            double duration = TimelineDuration(startSec, endSec,
                timeline?.MinSeekTime.TotalSeconds ?? 0, timeline?.MaxSeekTime.TotalSeconds ?? 0);
            double rawPos = timeline != null ? Math.Max(0, timeline.Position.TotalSeconds - startSec) : 0;
            double pos = rawPos;
            bool hasExactTimeline = false;

            DateTimeOffset rawUpdated = timeline?.LastUpdatedTime ?? DateTimeOffset.MinValue;
            if (isPlaying && !_wasPlaying)
            {
                // Detect players (e.g. NetEase/Electron) that resume without refreshing LastUpdatedTime
                if (rawUpdated != DateTimeOffset.MinValue
                    && rawUpdated == _lastRawTimelineUpdated
                    && Math.Abs(rawPos - _lastRawTimelinePos) < 0.05)
                {
                    _timelineStaleAfterResume = true;
                }
            }
            else if (_timelineStaleAfterResume
                && (rawUpdated != _lastRawTimelineUpdated || Math.Abs(rawPos - _lastRawTimelinePos) >= 0.05))
            {
                _timelineStaleAfterResume = false;
            }
            if (!isPlaying)
            {
                _timelineStaleAfterResume = false;
            }
            _wasPlaying = isPlaying;
            _lastRawTimelineUpdated = rawUpdated;
            _lastRawTimelinePos = rawPos;

            string title = props.Title.Trim();
            string artist = (props.Artist ?? "").Trim();
            if (string.IsNullOrEmpty(artist) && title.Contains(" - "))
            {
                var split = SplitTitleArtist(title);
                title = split.Title;
                artist = split.Artist;
            }

            string artKey = $"{title}|{artist}|{session.SourceAppUserModelId}";
            if (DateTime.UtcNow < _seekHoldUntilUtc && artKey == _seekTrack)
            {
                if (isPlaying) _seekHoldPosition += dt;
                pos = duration > 1 ? Math.Clamp(_seekHoldPosition, 0, duration) : Math.Max(0, _seekHoldPosition);
                _estimatedPosition = pos;
                hasExactTimeline = duration > 1;
            }
            else if (timeline != null && (duration > 1.0 || rawPos > 0))
            {
                hasExactTimeline = true;
                if (isPlaying && _timelineStaleAfterResume)
                {
                    _estimatedPosition += dt;
                    if (duration > 1) _estimatedPosition = Math.Min(duration, _estimatedPosition);
                    pos = _estimatedPosition;
                }
                else if (isPlaying && timeline.LastUpdatedTime.Year > 2000)
                {
                    double elapsed = (DateTimeOffset.UtcNow - timeline.LastUpdatedTime).TotalSeconds;
                    if (elapsed > 0 && elapsed < 3600)
                    {
                        pos += elapsed;
                        if (duration > 1) pos = Math.Min(duration, pos);
                    }
                    _estimatedPosition = pos;
                }
                else
                {
                    _estimatedPosition = pos;
                }
            }
            else
            {
                if (isPlaying) _estimatedPosition += dt;
                pos = _estimatedPosition;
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

            string sourceFriendly = FriendlySourceName(session.SourceAppUserModelId);
            ImageSource? appIcon = ResolvePlayerAppIcon(session.SourceAppUserModelId, sourceFriendly);

            return new MusicTrackInfo
            {
                Title = title,
                Artist = artist,
                Album = props.AlbumTitle ?? "",
                SourceApp = sourceFriendly,
                SourceAppId = session.SourceAppUserModelId ?? "",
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
            foreach (var (procName, displayName) in DomesticPlayers)
            {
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
                            string key = $"{title}|{artist}";
                            if (!string.Equals(key, _lastTrackKey, StringComparison.Ordinal) || CurrentTrack.SourceAppId != procName)
                            {
                                _estimatedPosition = 0;
                                _windowPaused = false;
                            }
                            else if (!_windowPaused)
                            {
                                _estimatedPosition += dt;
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
                if (sessions != null && !string.IsNullOrWhiteSpace(CurrentTrack.SourceAppId))
                {
                    foreach (var s in sessions)
                    {
                        if (string.Equals(s.SourceAppUserModelId, CurrentTrack.SourceAppId, StringComparison.OrdinalIgnoreCase))
                            return s;
                    }
                }
                return PickBestSession(_sessionManager);
            }
            return _activeSession;
        }

        private bool IsNetEaseActive()
        {
            string combined = $"{CurrentTrack.SourceAppId} {CurrentTrack.SourceApp}".ToLowerInvariant();
            return combined.Contains("cloudmusic") || combined.Contains("网易云");
        }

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

        public async Task<(bool Success, string? Message)> SeekFractionAsync(double fraction)
        {
            var track = CurrentTrack;
            string key = $"{track.TrackKey}|{track.SourceAppId}";
            bool StillCurrent() => key == $"{CurrentTrack.TrackKey}|{CurrentTrack.SourceAppId}";
            try
            {
                double duration = track.DurationSeconds;
                bool sent = false;
                try
                {
                    var session = _usingFallbackWindowPlayer ? null : ResolveFreshSession();
                    if (session != null && string.Equals(session.SourceAppUserModelId, track.SourceAppId, StringComparison.OrdinalIgnoreCase))
                    {
                        var timeline = session.GetTimelineProperties();
                        long start = timeline?.StartTime.Ticks ?? 0;
                        long min = timeline?.MinSeekTime.Ticks ?? 0;
                        long max = timeline?.MaxSeekTime.Ticks ?? 0;
                        double span = TimelineDuration(TimeSpan.FromTicks(start).TotalSeconds,
                            timeline?.EndTime.TotalSeconds ?? 0, TimeSpan.FromTicks(min).TotalSeconds, TimeSpan.FromTicks(max).TotalSeconds);
                        if (span > 1) duration = span;
                        if (duration <= 1) duration = LyricsService.Shared.GetCachedFallbackDuration(track.TrackKey);
                        if (duration > 1)
                        {
                            if (timeline != null && timeline.EndTime <= timeline.StartTime && max > min)
                                start = Math.Max(start, min);
                            long target = SeekTicks(fraction, duration, start, min, max);
                            sent = await session.TryChangePlaybackPositionAsync(target);
                            if (!sent && start != 0 && StillCurrent())
                            {
                                long alternate = SeekTicks(fraction, duration, 0, min, max);
                                if (alternate != target) sent = await session.TryChangePlaybackPositionAsync(alternate);
                            }
                        }
                    }
                }
                catch when (StillCurrent() && IsNetEaseActive())
                {
                    // A disabled SMTC seek can also throw instead of returning false.
                }
                if (!sent && StillCurrent() && IsNetEaseActive())
                {
                    // A window-only player may have a writable progress slider but no SMTC duration.
                    sent = await Task.Run(() => NetEaseProgress.TrySeek(track.Title, fraction, StillCurrent));
                }
                if (!StillCurrent()) return (false, "歌曲已切换，请重新拖动");
                if (!sent)
                    return (false, duration <= 1 ? "播放器没有提供可用的进度范围或跳转控件" :
                        $"{track.SourceApp} 未接受跳转，请检查播放器的系统媒体控制设置");

                if (duration > 1)
                {
                    _seekTrack = key;
                    _estimatedPosition = _seekHoldPosition = Math.Clamp(fraction, 0, 1) * duration;
                    _seekHoldUntilUtc = DateTime.UtcNow.AddSeconds(1.5);
                    CurrentTrack.DurationSeconds = duration;
                    CurrentTrack.PositionSeconds = _estimatedPosition;
                    TrackUpdated?.Invoke(CurrentTrack);
                }
                return (true, null);
            }
            catch { return (false, "播放器未能完成进度跳转"); }
        }

        public void Dispose()
        {
            _disposed = true;
            _pollTimer?.Dispose();
            _pollTimer = null;
        }
    }
}
