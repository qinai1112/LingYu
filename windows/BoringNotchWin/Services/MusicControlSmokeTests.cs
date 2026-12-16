using System;
using System.Collections.Generic;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Automation;
using System.Windows.Controls;
using System.Windows.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    internal static class MusicControlSmokeTests
    {
        internal static async Task RunAsync()
        {
            // Exercise the same routing code as the play button without touching any player or keyboard.
            int direct = 0, toggle = 0, key = 0;
            Task<bool> Toggle() { toggle++; return Task.FromResult(true); }
            Task<bool> Key() { key++; return Task.FromResult(true); }
            await MusicService.SendPlayPauseOnceAsync(async () => {
                direct++;
                await Task.Delay(300);
                return true;
            }, Toggle, Key);
            await MusicService.SendPlayPauseOnceAsync(() => Task.FromResult(false), Toggle, Key);
            if (direct != 1 || toggle != 0 || key != 0)
                throw new InvalidOperationException("Repeated play/pause after delayed or ambiguous response");
            await MusicService.SendPlayPauseOnceAsync(null, Toggle, Key);
            await MusicService.SendPlayPauseOnceAsync(null, null, Key);
            if (toggle != 1 || key != 1) throw new InvalidOperationException("Fallback dispatch count");

            const long second = TimeSpan.TicksPerSecond;
            if (MusicService.TimelineDuration(10, 210, 20, 40) != 200 ||
                MusicService.TimelineDuration(0, 0, 0, 240) != 240 ||
                MusicService.TimelineDuration(10, 0, 10, 250) != 240 ||
                MusicService.TimelineDuration(0, 0, 0, TimeSpan.MaxValue.TotalSeconds) != 0 ||
                MusicService.SeekTicks(0.5, 240, 10 * second, 10 * second, 250 * second) != 130 * second ||
                MusicService.SeekTicks(1, 240, 0, 0, 230 * second) != 230 * second)
                throw new InvalidOperationException("Unexpected timeline range or seek offset");

            using var song = JsonDocument.Parse("[{\"duration\":246000},{\"dt\":242500},{\"dt\":null}]");
            if (LyricsService.ReadSongDuration(song.RootElement[0]) != 246 ||
                LyricsService.ReadSongDuration(song.RootElement[1]) != 242.5 ||
                LyricsService.ReadSongDuration(song.RootElement[2]) != 0 ||
                !NetEaseProgress.IsPlaybackSlider("播放进度", "") ||
                NetEaseProgress.IsPlaybackSlider("音量", "seekbar") ||
                NetEaseProgress.IsPlaybackSlider("", ""))
                throw new InvalidOperationException("Unexpected metadata or progress control match");

            var model = new MusicTrackInfo { PositionSeconds = 245, DurationSeconds = 180 };
            if (model.PositionSeconds != 180) throw new InvalidOperationException("Late duration did not clamp position");
            model.PositionSeconds = 253;
            if (model.PositionSeconds != 180) throw new InvalidOperationException("Position past end");
            var clock = new PlaybackTimeline();
            var now = DateTimeOffset.UtcNow;
            var old = now.AddMinutes(-3);
            clock.Observe("A", 90, 180, old, true, 1, 100, now);
            if (clock.Observe("A", 30, 180, old, true, 1, 200, now) != 30 ||
                clock.Observe("A", 0, 180, old, false, 1, 300, now) != 0 ||
                clock.Observe("B", 7, 180, old, true, 1, 400, now) != 7)
                throw new InvalidOperationException("External seek, pause or track switch lost");

            double actual = 30;
            Task Tick() => Task.CompletedTask;
            if (await MusicService.VerifySeekAsync(() => Task.FromResult(true), () => actual, 90, () => true, Tick))
                throw new InvalidOperationException("Accepted an ignored seek");
            int reads = 0;
            if (!await MusicService.VerifySeekAsync(() => Task.FromResult(true),
                () => ++reads >= 4 ? 90 : 30, 90, () => true, Tick))
                throw new InvalidOperationException("Delayed seek was not confirmed");
            if (NetEaseProgress.ParseTimes("01:30 / 03:00")?.Fraction != 0.5 ||
                NetEaseProgress.ParseTimes("04:11 / 03:00") != null)
                throw new InvalidOperationException("Clock pair validation failed");

            CheckMultiSourceSelection();
            CheckTransportStrip();
            await CheckPlayerWindowAsync();
        }

        private static void CheckMultiSourceSelection()
        {
            if (!MusicService.IsDedicatedMusicApp("cloudmusic.exe", "网易云音乐") ||
                !MusicService.IsDedicatedMusicApp("Spotify.exe", "Spotify") ||
                MusicService.IsDedicatedMusicApp("msedge.exe", "Edge") ||
                MusicService.IsDedicatedMusicApp("douyin.exe", "抖音"))
                throw new InvalidOperationException("Unexpected music-app classification");

            string? pin = null;
            bool pinWasPlaying = false;

            // 1. Both playing: music app wins over video/browser even if browser is system current
            var bothPlaying = new[]
            {
                new MusicService.SessionCandidate("cloudmusic.exe", "cloudmusic.exe", "网易云音乐", "时空交错", true, true, 100),
                new MusicService.SessionCandidate("douyin.exe", "douyin.exe", "抖音", "视频", true, false, 200)
            };
            if (MusicService.SelectSessionId(bothPlaying, "douyin.exe", null, ref pin, ref pinWasPlaying) != "cloudmusic.exe")
                throw new InvalidOperationException("Music app did not take priority over playing video");

            // 2. Music paused, video playing: playing video wins
            var videoOnlyPlaying = new[]
            {
                new MusicService.SessionCandidate("cloudmusic.exe", "cloudmusic.exe", "网易云音乐", "时空交错", false, true, 100),
                new MusicService.SessionCandidate("douyin.exe", "douyin.exe", "抖音", "视频", true, false, 200)
            };
            if (MusicService.SelectSessionId(videoOnlyPlaying, "douyin.exe", "cloudmusic.exe", ref pin, ref pinWasPlaying) != "douyin.exe")
                throw new InvalidOperationException("Playing video did not win over paused music");

            // 3. User pins playing video -> stays on video while playing; once video pauses while music is playing -> auto-falls back to music!
            pin = "douyin.exe";
            pinWasPlaying = true;
            if (MusicService.SelectSessionId(bothPlaying, "douyin.exe", "douyin.exe", ref pin, ref pinWasPlaying) != "douyin.exe")
                throw new InvalidOperationException("Manual pin on playing video was not honored");
            var videoPausedMusicPlaying = new[]
            {
                new MusicService.SessionCandidate("cloudmusic.exe", "cloudmusic.exe", "网易云音乐", "时空交错", true, true, 300),
                new MusicService.SessionCandidate("douyin.exe", "douyin.exe", "抖音", "视频", false, false, 200)
            };
            if (MusicService.SelectSessionId(videoPausedMusicPlaying, "douyin.exe", "douyin.exe", ref pin, ref pinWasPlaying) != "cloudmusic.exe" || pin != null)
                throw new InvalidOperationException("Paused pinned video did not auto-fallback to playing music");

            // 4. User manually clicks a paused music app while video is playing -> stays pinned so user can press Play
            pin = "cloudmusic.exe";
            pinWasPlaying = false;
            if (MusicService.SelectSessionId(videoOnlyPlaying, "douyin.exe", "cloudmusic.exe", ref pin, ref pinWasPlaying) != "cloudmusic.exe")
                throw new InvalidOperationException("Manual pin on paused music app jumped away prematurely");

            // 5. Media ignore list matching
            var ignored = new[] { "douyin.exe", "微信" };
            if (!MusicService.IsIgnoredMediaApp("douyin.exe", "抖音", ignored) ||
                !MusicService.IsIgnoredMediaApp("WeChat.exe", "微信", ignored) ||
                MusicService.IsIgnoredMediaApp("cloudmusic.exe", "网易云音乐", ignored))
                throw new InvalidOperationException("Ignored media app matching failed");

            // 6. AI Quota alert transitions: no cold-start spam, fires on crossing <=10%, and fires on 100% restored
            var obs = new Dictionary<string, double>(StringComparer.OrdinalIgnoreCase);
            var cool = new Dictionary<string, DateTimeOffset>(StringComparer.OrdinalIgnoreCase);
            var t0 = DateTimeOffset.UtcNow;
            var snapStart = new[]
            {
                new AiQuotaSnapshotItem
                {
                    ProviderId = "codex",
                    ProviderName = "Codex",
                    Available = true,
                    Primary = new AiQuotaWindowInfo { Label = "5小时", RemainingPercent = 18 },
                    Secondary = new AiQuotaWindowInfo { Label = "7天", RemainingPercent = 60 }
                }
            };
            if (AiQuotaService.EvaluateAlertTransitions(snapStart, true, true, 10, t0, obs, cool).Count != 0)
                throw new InvalidOperationException("Baseline quota snapshot should not alert");

            var snapLow = new[]
            {
                new AiQuotaSnapshotItem
                {
                    ProviderId = "codex",
                    ProviderName = "Codex",
                    Available = true,
                    Primary = new AiQuotaWindowInfo { Label = "5小时", RemainingPercent = 8 },
                    Secondary = new AiQuotaWindowInfo { Label = "7天", RemainingPercent = 58 }
                }
            };
            var lowAlerts = AiQuotaService.EvaluateAlertTransitions(snapLow, true, true, 10, t0.AddMinutes(3), obs, cool);
            if (lowAlerts.Count != 1 || lowAlerts[0].Kind != AiQuotaAlertKind.Low || lowAlerts[0].RemainingPercent != 8)
                throw new InvalidOperationException("Expected low quota alert on crossing <=10%");

            var snapRestored = new[]
            {
                new AiQuotaSnapshotItem
                {
                    ProviderId = "codex",
                    ProviderName = "Codex",
                    Available = true,
                    Primary = new AiQuotaWindowInfo { Label = "5小时", RemainingPercent = 100 },
                    Secondary = new AiQuotaWindowInfo { Label = "7天", RemainingPercent = 58 }
                }
            };
            var restoredAlerts = AiQuotaService.EvaluateAlertTransitions(snapRestored, true, true, 10, t0.AddMinutes(20), obs, cool);
            if (restoredAlerts.Count != 1 || restoredAlerts[0].Kind != AiQuotaAlertKind.Restored || restoredAlerts[0].RemainingPercent != 100)
                throw new InvalidOperationException("Expected 100% restored quota alert");
        }

        private static void CheckTransportStrip()
        {
            foreach (int scale in new[] { 1, 2 })
            {
                int w = 1059 * scale, h = 120 * scale, stride = w * 4;
                byte[] bgra = new byte[stride * h];
                void Draw(int x, int y, int red, int green, int blue)
                {
                    int i = y * stride + x * 4;
                    bgra[i] = (byte)blue;
                    bgra[i + 1] = (byte)green;
                    bgra[i + 2] = (byte)red;
                }
                for (int x = w / 2 - 18 * scale; x <= w / 2 + 18 * scale; x++)
                    for (int y = 75 * scale; y < 86 * scale; y++) Draw(x, y, 252, 60, 80);
                foreach (int edge in new[] { 218, 418, 123 })
                {
                    for (int x = 0; x < w; x++)
                        for (int y = 38 * scale; y < 41 * scale; y++)
                        {
                            if (x / scale is >= 43 and <= 46) Draw(x, y, 255, 255, 255);
                            else if (x < edge * scale) Draw(x, y, 196, 61, 85);
                            else Draw(x, y, 64, 64, 73);
                        }
                    var bar = NetEaseBarDetector.Find(bgra, w, h, stride, scale);
                    if (bar == null || Math.Abs(bar.Value.Fraction * w - edge * scale) > 1)
                        throw new InvalidOperationException("Transport strip edge mismatch");
                }

                // Simulate post-seek hovered state: expanded 6px bar, circular red thumb with white ring,
                // adjacent hover-shadow row, hover preview / buffered lighter gray, AND a white cue dot in unplayed gray!
                Array.Clear(bgra, stride * 30 * scale, stride * 25 * scale);
                int hoveredEdge = 260 * scale;
                for (int x = 0; x < w; x++)
                {
                    // Adjacent uniform gray border/shadow row right above bar (must NOT poison detection)
                    Draw(x, 35 * scale, 45, 45, 54);
                    for (int y = 36 * scale; y < 42 * scale; y++)
                    {
                        if (x / scale is >= 520 and <= 523) Draw(x, y, 255, 255, 255); // cue dot in UNPLAYED gray
                        else if (Math.Abs(x - hoveredEdge) <= 6 * scale)
                            Draw(x, y, Math.Abs(x - hoveredEdge) <= 2 * scale ? 255 : 236, Math.Abs(x - hoveredEdge) <= 2 * scale ? 255 : 65, Math.Abs(x - hoveredEdge) <= 2 * scale ? 255 : 65);
                        else if (x < hoveredEdge) Draw(x, y, 236, 65, 65);
                        else if (x < 640 * scale) Draw(x, y, 108, 108, 118); // lighter hover-preview / buffered gray
                        else Draw(x, y, 64, 64, 73);
                    }
                }
                var hovered = NetEaseBarDetector.Find(bgra, w, h, stride, scale);
                if (hovered == null || Math.Abs(hovered.Value.Fraction * w - hoveredEdge) > 8 * scale)
                    throw new InvalidOperationException("Hovered transport strip / unplayed cue dot mismatch");

                Array.Clear(bgra, stride * 70 * scale, stride * 20 * scale);
                if (NetEaseBarDetector.Find(bgra, w, h, stride, scale) != null)
                    throw new InvalidOperationException("Accepted unrelated horizontal line");
            }

            // Verify PrintWindow strip crop math for maximized border-offset windows (-8, -8).
            var winRect = new Interop.Win32Native.RECT { Left = -8, Top = -8, Right = 1928, Bottom = 1048 };
            var clientOrigin = new Interop.Win32Native.POINT { X = 0, Y = 0 };
            var clientRect = new Interop.Win32Native.RECT { Left = 0, Top = 0, Right = 1920, Bottom = 1040 };
            if (!NetEaseWindowBar.ComputePrintWindowStripCrop(winRect, clientOrigin, clientRect, 120,
                    out int cx, out int cy, out int cw, out int ch) ||
                cx != 8 || cy != 928 || cw != 1920 || ch != 120)
                throw new InvalidOperationException("PrintWindow strip crop offset mismatch");
        }

        private static async Task CheckPlayerWindowAsync()
        {
            // Use a real, isolated WPF automation provider. No system media command is sent.
            const string title = "LingYu synthetic track";
            var progress = new Slider { Minimum = 0, Maximum = 180, Width = 320, Value = 10 };
            var volume = new Slider { Minimum = 0, Maximum = 100, Width = 140, Value = 70 };
            AutomationProperties.SetName(progress, "播放进度");
            AutomationProperties.SetName(volume, "音量");
            var panel = new StackPanel();
            panel.Children.Add(progress);
            panel.Children.Add(volume);
            var window = new Window { Title = title, Content = panel, ShowActivated = false,
                ShowInTaskbar = false, Width = 380, Height = 140 };
            try
            {
                window.Show();
                window.UpdateLayout();
                var handle = new WindowInteropHelper(window).Handle;
                var target = await Task.Run(() => NetEaseProgress.Discover(AutomationElement.FromHandle(handle), title));
                if (target == null || !await Task.Run(() => target.Write(0.5)))
                    throw new InvalidOperationException("No writable playback control");
                await Task.Delay(150);
                if (Math.Abs(progress.Value - 90) > 0.01 || volume.Value != 70)
                    throw new InvalidOperationException("Player seek failed or changed volume");
                progress.Value = 30;
                var received = await Task.Run(() => target.Read());
                if (received == null || Math.Abs(received.Value.Fraction * 180 - 30) > 0.01)
                    throw new InvalidOperationException("External player seek not read back");
                window.Title = "Another track";
                if (await Task.Run(() => target.Write(0.75)))
                    throw new InvalidOperationException("Stale track accepted a seek");
            }
            finally { window.Close(); }
        }
    }
}
