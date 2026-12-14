using System;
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

            CheckTransportStrip();
            await CheckPlayerWindowAsync();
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
