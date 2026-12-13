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
                }
                if (next.HasTrack && next.DurationSeconds <= 1)
                {
                    double fallbackDur = LyricsService.Shared.GetCachedFallbackDuration(next.TrackKey);
                    if (fallbackDur > 1)
                    {
                        next.DurationSeconds = fallbackDur;
                    }
                }

                // Diff before firing TrackUpdated (0.25s granularity while playing for smooth lyrics sync, 0Hz when idle)
                var prev = CurrentTrack;
                bool changed = prev.HasTrack != next.HasTrack
                    || prev.IsPlaying != next.IsPlaying
                    || !string.Equals(prev.TrackKey, next.TrackKey, StringComparison.Ordinal)
                    || !string.Equals(prev.SourceApp, next.SourceApp, StringComparison.Ordinal)
                    || (int)prev.DurationSeconds != (int)next.DurationSeconds
                    || (prev.AlbumArt == null) != (next.AlbumArt == null)
                    || (next.IsPlaying && (int)(prev.PositionSeconds * 4.0) != (int)(next.PositionSeconds * 4.0));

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
            double duration = endSec > startSec ? (endSec - startSec) : endSec;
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

            if (DateTime.UtcNow < _seekHoldUntilUtc)
            {
                if (isPlaying) _seekHoldPosition += dt;
                pos = duration > 1 ? Math.Clamp(_seekHoldPosition, 0, duration) : Math.Max(0, _seekHoldPosition);
                _estimatedPosition = pos;
                hasExactTimeline = duration > 1;
            }
            else if (timeline != null && duration > 1.0)
            {
                hasExactTimeline = true;
                if (isPlaying && _timelineStaleAfterResume)
                {
                    _estimatedPosition = Math.Min(duration, _estimatedPosition + dt);
                    pos = _estimatedPosition;
                }
                else if (isPlaying && timeline.LastUpdatedTime.Year > 2000)
                {
                    double elapsed = (DateTimeOffset.UtcNow - timeline.LastUpdatedTime).TotalSeconds;
                    if (elapsed > 0 && elapsed < 3600)
                    {
                        pos = Math.Min(duration, pos + elapsed);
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

            string title = props.Title.Trim();
            string artist = (props.Artist ?? "").Trim();
            if (string.IsNullOrEmpty(artist) && title.Contains(" - "))
            {
                var split = SplitTitleArtist(title);
                title = split.Title;
                artist = split.Artist;
            }

            string artKey = $"{title}|{artist}|{session.SourceAppUserModelId}";
            ImageSource? art = _cachedArt;
            Color accent = _cachedAccent;
            if (!string.Equals(artKey, _lastArtKey, StringComparison.Ordinal))
            {
                _lastArtKey = artKey;
                art = await ReadThumbnailAsync(props.Thumbnail);
                _cachedArt = art;
                _cachedAccent = art != null ? ExtractAccentColor(art) : Color.FromRgb(56, 189, 248);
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
                            if (!string.Equals(key, _lastTrackKey, StringComparison.Ordinal))
                            {
                                _estimatedPosition = 0;
                            }
                            else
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
                                IsPlaying = true,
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
            try
            {
                if (img is not BitmapSource bmp) return Color.FromRgb(56, 189, 248);
                var converted = new FormatConvertedBitmap(bmp, PixelFormats.Bgra32, null, 0);
                int w = converted.PixelWidth;
                int h = converted.PixelHeight;
                if (w <= 0 || h <= 0) return Color.FromRgb(56, 189, 248);

                int stride = w * 4;
                byte[] pixels = new byte[stride * h];
                converted.CopyPixels(pixels, stride, 0);

                long rSum = 0, gSum = 0, bSum = 0, count = 0;
                int stepX = Math.Max(1, w / 16);
                int stepY = Math.Max(1, h / 16);
                for (int y = 0; y < h; y += stepY)
                {
                    for (int x = 0; x < w; x += stepX)
                    {
                        int idx = y * stride + x * 4;
                        byte b = pixels[idx];
                        byte g = pixels[idx + 1];
                        byte r = pixels[idx + 2];
                        int max = Math.Max(r, Math.Max(g, b));
                        if (max < 35) continue;
                        rSum += r;
                        gSum += g;
                        bSum += b;
                        count++;
                    }
                }
                if (count == 0) return Color.FromRgb(56, 189, 248);

                byte avgR = (byte)Math.Clamp(rSum / count + 28, 70, 245);
                byte avgG = (byte)Math.Clamp(gSum / count + 28, 70, 245);
                byte avgB = (byte)Math.Clamp(bSum / count + 28, 70, 245);
                return Color.FromRgb(avgR, avgG, avgB);
            }
            catch
            {
                return Color.FromRgb(56, 189, 248);
            }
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
                ulong size = stream.Size;
                if (size == 0 || size > 8 * 1024 * 1024) return null;

                using var reader = new DataReader(stream.GetInputStreamAt(0));
                uint loaded = await reader.LoadAsync((uint)size);
                byte[] bytes = new byte[loaded];
                reader.ReadBytes(bytes);

                using var ms = new MemoryStream(bytes);
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.DecodePixelWidth = 220;
                bmp.StreamSource = ms;
                bmp.EndInit();
                bmp.Freeze();
                return bmp;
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

        private void DispatchFallbackMediaCommand(int appCommand, byte vk)
        {
            // Prefer targeted WM_APPCOMMAND to the active music player window, then global SendInput media key
            if (!Win32Native.SendAppCommandToProcess(GetFallbackProcessNames(), appCommand))
            {
                Win32Native.SendMediaKey(vk);
            }
        }

        public async Task TogglePlayPauseAsync()
        {
            bool wasPlaying = CurrentTrack.IsPlaying;
            try
            {
                var session = _activeSession ?? (_sessionManager != null ? PickBestSession(_sessionManager) : null);
                if (session != null && !_usingFallbackWindowPlayer)
                {
                    bool ok = wasPlaying
                        ? await session.TryPauseAsync()
                        : await session.TryPlayAsync();
                    if (!ok)
                    {
                        ok = await session.TryTogglePlayPauseAsync();
                    }

                    if (!ok)
                    {
                        DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_PLAY_PAUSE, Win32Native.VK_MEDIA_PLAY_PAUSE);
                    }
                    else if (IsDomesticOrElectronPlayer(session.SourceAppUserModelId, CurrentTrack.SourceApp))
                    {
                        // Some Electron players (e.g. NetEase Cloud Music 3.x) return true from SMTC without toggling
                        await Task.Delay(200);
                        bool stillSame = (session.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing) == wasPlaying;
                        if (stillSame)
                        {
                            DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_PLAY_PAUSE, Win32Native.VK_MEDIA_PLAY_PAUSE);
                        }
                    }

                    _ = Task.Run(async () => { await Task.Delay(120); await RefreshOnceAsync(); });
                    return;
                }
            }
            catch { }
            DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_PLAY_PAUSE, Win32Native.VK_MEDIA_PLAY_PAUSE);
            _ = Task.Run(async () => { await Task.Delay(180); await RefreshOnceAsync(); });
        }

        public async Task NextTrackAsync()
        {
            string prevTitle = CurrentTrack.Title;
            try
            {
                var session = _activeSession ?? (_sessionManager != null ? PickBestSession(_sessionManager) : null);
                if (session != null && !_usingFallbackWindowPlayer)
                {
                    bool ok = await session.TrySkipNextAsync();
                    if (!ok)
                    {
                        DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_NEXTTRACK, Win32Native.VK_MEDIA_NEXT_TRACK);
                    }
                    else if (IsDomesticOrElectronPlayer(session.SourceAppUserModelId, CurrentTrack.SourceApp))
                    {
                        await Task.Delay(240);
                        try
                        {
                            var props = await session.TryGetMediaPropertiesAsync();
                            string nowTitle = (props?.Title ?? "").Trim();
                            if (string.Equals(nowTitle, prevTitle, StringComparison.OrdinalIgnoreCase))
                            {
                                DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_NEXTTRACK, Win32Native.VK_MEDIA_NEXT_TRACK);
                            }
                        }
                        catch { }
                    }

                    _ = Task.Run(async () => { await Task.Delay(150); await RefreshOnceAsync(); });
                    return;
                }
            }
            catch { }
            DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_NEXTTRACK, Win32Native.VK_MEDIA_NEXT_TRACK);
            _ = Task.Run(async () => { await Task.Delay(220); await RefreshOnceAsync(); });
        }

        public async Task PreviousTrackAsync()
        {
            string prevTitle = CurrentTrack.Title;
            double prevPos = CurrentTrack.PositionSeconds;
            try
            {
                var session = _activeSession ?? (_sessionManager != null ? PickBestSession(_sessionManager) : null);
                if (session != null && !_usingFallbackWindowPlayer)
                {
                    bool ok = await session.TrySkipPreviousAsync();
                    if (!ok)
                    {
                        DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_PREVIOUSTRACK, Win32Native.VK_MEDIA_PREV_TRACK);
                    }
                    else if (IsDomesticOrElectronPlayer(session.SourceAppUserModelId, CurrentTrack.SourceApp))
                    {
                        await Task.Delay(240);
                        try
                        {
                            var props = await session.TryGetMediaPropertiesAsync();
                            string nowTitle = (props?.Title ?? "").Trim();
                            var tl = session.GetTimelineProperties();
                            double nowPos = tl != null ? Math.Max(0, (tl.Position - tl.StartTime).TotalSeconds) : prevPos;
                            bool trackChanged = !string.Equals(nowTitle, prevTitle, StringComparison.OrdinalIgnoreCase);
                            bool restartedTrack = prevPos > 4.0 && nowPos < 3.0;
                            if (!trackChanged && !restartedTrack)
                            {
                                DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_PREVIOUSTRACK, Win32Native.VK_MEDIA_PREV_TRACK);
                            }
                        }
                        catch { }
                    }

                    _ = Task.Run(async () => { await Task.Delay(150); await RefreshOnceAsync(); });
                    return;
                }
            }
            catch { }
            DispatchFallbackMediaCommand(Win32Native.APPCOMMAND_MEDIA_PREVIOUSTRACK, Win32Native.VK_MEDIA_PREV_TRACK);
            _ = Task.Run(async () => { await Task.Delay(220); await RefreshOnceAsync(); });
        }

        public async Task<(bool Success, string? Message)> SeekAsync(double seconds)
        {
            try
            {
                double clamped = Math.Max(0, CurrentTrack.DurationSeconds > 1
                    ? Math.Min(seconds, CurrentTrack.DurationSeconds)
                    : seconds);

                if (_activeSession != null && !_usingFallbackWindowPlayer)
                {
                    var timeline = _activeSession.GetTimelineProperties();
                    long startTicks = timeline?.StartTime.Ticks ?? 0;
                    long targetTicks = startTicks + TimeSpan.FromSeconds(clamped).Ticks;

                    if (timeline != null && timeline.MaxSeekTime > timeline.MinSeekTime)
                    {
                        targetTicks = Math.Clamp(targetTicks, timeline.MinSeekTime.Ticks, timeline.MaxSeekTime.Ticks);
                    }

                    bool ok = await _activeSession.TryChangePlaybackPositionAsync(targetTicks);

                    // Some Electron players (e.g. Chromium/NetEase) expect 0-based ticks regardless of StartTime
                    if (!ok && startTicks != 0)
                    {
                        long zeroBasedTicks = TimeSpan.FromSeconds(clamped).Ticks;
                        ok = await _activeSession.TryChangePlaybackPositionAsync(zeroBasedTicks);
                    }

                    if (ok)
                    {
                        _estimatedPosition = clamped;
                        _seekHoldPosition = clamped;
                        _seekHoldUntilUtc = DateTime.UtcNow.AddSeconds(1.5);
                        CurrentTrack.PositionSeconds = clamped;
                        TrackUpdated?.Invoke(CurrentTrack);
                        _ = Task.Run(async () =>
                        {
                            await Task.Delay(260);
                            await RefreshOnceAsync();
                        });
                        return (true, null);
                    }

                    return (false, $"{CurrentTrack.SourceApp} 暂不支持系统进度跳转");
                }

                return (false, "当前播放器未接入系统进度控制");
            }
            catch
            {
                return (false, "进度跳转未生效");
            }
        }

        public void Dispose()
        {
            _disposed = true;
            _pollTimer?.Dispose();
            _pollTimer = null;
        }
    }
}
