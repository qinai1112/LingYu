using System;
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
    ///    plus smooth local timeline interpolation for players that omit SMTC TimelineProperties.
    /// </summary>
    public sealed class MusicService : IDisposable
    {
        public static MusicService Shared { get; } = new MusicService();

        private GlobalSystemMediaTransportControlsSessionManager? _sessionManager;
        private GlobalSystemMediaTransportControlsSession? _activeSession;
        private Timer? _pollTimer;
        private int _pollingGate;
        private bool _disposed;

        private string _lastArtKey = "";
        private ImageSource? _cachedArt;

        private string _lastTrackKey = "";
        private double _estimatedPosition;
        private DateTime _lastTickUtc = DateTime.UtcNow;
        private bool _usingFallbackWindowPlayer;

        public MusicTrackInfo CurrentTrack { get; private set; } = new MusicTrackInfo();
        public event Action<MusicTrackInfo>? TrackUpdated;

        private static readonly (string ProcessName, string DisplayName)[] DomesticPlayers =
        {
            ("cloudmusic", "网易云音乐"),
            ("QQMusic", "QQ音乐"),
            ("KuGou", "酷狗音乐"),
            ("kugou", "酷狗音乐")
        };

        private MusicService() { }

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
            _pollTimer = new Timer(_ => _ = RefreshOnceAsync(), null, 500, 500);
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
                if (next == null || !next.HasTrack)
                {
                    next = TryReadDomesticWindowFallback(dt);
                }
                else
                {
                    _usingFallbackWindowPlayer = false;
                }

                next ??= new MusicTrackInfo();

                if (!string.Equals(next.TrackKey, _lastTrackKey, StringComparison.Ordinal))
                {
                    _lastTrackKey = next.TrackKey;
                    if (!next.HasExactTimeline)
                    {
                        _estimatedPosition = 0;
                        next.PositionSeconds = 0;
                    }
                }

                CurrentTrack = next;
                TrackUpdated?.Invoke(next);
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

            var timeline = session.GetTimelineProperties();
            double duration = timeline != null ? Math.Max(0, timeline.EndTime.TotalSeconds) : 0;
            double pos = timeline != null ? Math.Max(0, timeline.Position.TotalSeconds) : 0;
            bool hasExactTimeline = false;

            if (timeline != null && duration > 1.0)
            {
                hasExactTimeline = true;
                if (isPlaying && timeline.LastUpdatedTime.Year > 2000)
                {
                    double elapsed = (DateTimeOffset.UtcNow - timeline.LastUpdatedTime).TotalSeconds;
                    if (elapsed > 0 && elapsed < 3600)
                    {
                        pos = Math.Min(duration, pos + elapsed);
                    }
                }
                _estimatedPosition = pos;
            }
            else
            {
                // Some NetEase / QQ builds expose SMTC metadata without TimelineProperties
                if (isPlaying) _estimatedPosition += dt;
                pos = _estimatedPosition;
            }

            string title = CleanTitle(props.Title);
            string artist = (props.Artist ?? "").Trim();
            if (string.IsNullOrEmpty(artist) && title.Contains(" - "))
            {
                var split = SplitTitleArtist(title);
                title = split.Title;
                artist = split.Artist;
            }

            string artKey = $"{title}|{artist}|{session.SourceAppUserModelId}";
            ImageSource? art = _cachedArt;
            if (!string.Equals(artKey, _lastArtKey, StringComparison.Ordinal))
            {
                _lastArtKey = artKey;
                art = await ReadThumbnailAsync(props.Thumbnail);
                _cachedArt = art;
            }

            return new MusicTrackInfo
            {
                Title = title,
                Artist = artist,
                Album = props.AlbumTitle ?? "",
                SourceApp = FriendlySourceName(session.SourceAppUserModelId),
                IsPlaying = isPlaying,
                PositionSeconds = pos,
                DurationSeconds = duration,
                HasExactTimeline = hasExactTimeline,
                AlbumArt = art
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

        private MusicTrackInfo? TryReadDomesticWindowFallback(double dt)
        {
            foreach (var (procName, displayName) in DomesticPlayers)
            {
                try
                {
                    var procs = Process.GetProcessesByName(procName);
                    foreach (var p in procs)
                    {
                        try
                        {
                            string raw = p.MainWindowTitle?.Trim() ?? "";
                            if (string.IsNullOrWhiteSpace(raw)) continue;
                            if (IsGenericPlayerWindowTitle(raw)) continue;

                            var (title, artist) = SplitTitleArtist(raw);
                            if (string.IsNullOrWhiteSpace(title)) continue;

                            _usingFallbackWindowPlayer = true;
                            bool isPlaying = true; // Window title shows active track
                            string key = $"{title}|{artist}";
                            if (!string.Equals(key, _lastTrackKey, StringComparison.Ordinal))
                            {
                                _estimatedPosition = 0;
                            }
                            else
                            {
                                _estimatedPosition += dt;
                            }

                            return new MusicTrackInfo
                            {
                                Title = title,
                                Artist = artist,
                                SourceApp = displayName,
                                IsPlaying = isPlaying,
                                PositionSeconds = _estimatedPosition,
                                DurationSeconds = 0,
                                HasExactTimeline = false,
                                AlbumArt = null
                            };
                        }
                        finally
                        {
                            p.Dispose();
                        }
                    }
                }
                catch
                {
                    // Skip inaccessible process
                }
            }
            return null;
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
                // Kugou sometimes uses "Artist - Title"
                return (left, right);
            }
            return (cleaned, "");
        }

        private static string CleanTitle(string raw) => raw.Trim();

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
                bmp.DecodePixelWidth = 128;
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

        public async Task TogglePlayPauseAsync()
        {
            try
            {
                if (_activeSession != null && !_usingFallbackWindowPlayer)
                {
                    await _activeSession.TryTogglePlayPauseAsync();
                    _ = RefreshOnceAsync();
                    return;
                }
            }
            catch { }
            Win32Native.SendMediaKey(Win32Native.VK_MEDIA_PLAY_PAUSE);
        }

        public async Task NextTrackAsync()
        {
            try
            {
                if (_activeSession != null && !_usingFallbackWindowPlayer)
                {
                    await _activeSession.TrySkipNextAsync();
                    _ = RefreshOnceAsync();
                    return;
                }
            }
            catch { }
            Win32Native.SendMediaKey(Win32Native.VK_MEDIA_NEXT_TRACK);
        }

        public async Task PreviousTrackAsync()
        {
            try
            {
                if (_activeSession != null && !_usingFallbackWindowPlayer)
                {
                    await _activeSession.TrySkipPreviousAsync();
                    _ = RefreshOnceAsync();
                    return;
                }
            }
            catch { }
            Win32Native.SendMediaKey(Win32Native.VK_MEDIA_PREV_TRACK);
        }

        public async Task SeekAsync(double seconds)
        {
            try
            {
                if (_activeSession != null && !_usingFallbackWindowPlayer)
                {
                    long ticks = TimeSpan.FromSeconds(Math.Max(0, seconds)).Ticks;
                    await _activeSession.TryChangePlaybackPositionAsync(ticks);
                    _estimatedPosition = seconds;
                    _ = RefreshOnceAsync();
                }
            }
            catch { }
        }

        public void Dispose()
        {
            _disposed = true;
            _pollTimer?.Dispose();
            _pollTimer = null;
        }
    }
}
