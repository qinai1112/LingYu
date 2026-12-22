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

    }
}
