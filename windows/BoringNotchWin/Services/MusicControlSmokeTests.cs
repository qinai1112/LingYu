using System;
using System.Text.Json;
using System.Threading.Tasks;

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
        }
    }
}
