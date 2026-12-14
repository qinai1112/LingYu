using System;
using System.Diagnostics;
using System.Windows.Automation;

namespace BoringNotchWin.Services
{
    // Called only on a committed drag, off the UI thread. No focus changes, clicks or keyboard shortcuts.
    internal static class NetEaseProgress
    {
        internal static bool IsPlaybackSlider(string name, string id)
        {
            string label = $"{name} {id}".ToLowerInvariant();
            if (label.Contains("音量") || label.Contains("volume") || label.Contains("缓存") || label.Contains("下载"))
                return false;
            return label.Contains("播放进度") || label.Contains("歌曲进度") ||
                label.Contains("playback position") || label.Contains("playback progress") ||
                label.Contains("seekbar") || label.Contains("seek-bar") || label.Contains("player-progress");
        }

        internal static bool TrySeek(string title, double fraction, Func<bool> stillCurrent)
        {
            if (string.IsNullOrWhiteSpace(title) || !double.IsFinite(fraction)) return false;
            var players = Process.GetProcessesByName("cloudmusic");
            try
            {
                foreach (var player in players)
                {
                    var hwnd = player.MainWindowHandle;
                    if (hwnd == IntPtr.Zero || !player.MainWindowTitle.Contains(title, StringComparison.OrdinalIgnoreCase))
                        continue;

                    var window = AutomationElement.FromHandle(hwnd);
                    var sliders = window.FindAll(TreeScope.Descendants,
                        new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Slider));
                    RangeValuePattern? target = null;
                    foreach (AutomationElement slider in sliders)
                    {
                        var info = slider.Current;
                        if (!info.IsEnabled || !IsPlaybackSlider(info.Name, info.AutomationId)) continue;
                        if (!slider.TryGetCurrentPattern(RangeValuePattern.Pattern, out var raw) ||
                            raw is not RangeValuePattern range || range.Current.IsReadOnly) continue;
                        if (target != null) return false;
                        target = range;
                    }
                    if (target == null) continue;
                    double low = target.Current.Minimum;
                    double high = target.Current.Maximum;
                    if (!double.IsFinite(high - low) || high <= low || !stillCurrent()) return false;
                    player.Refresh();
                    if (player.MainWindowHandle != hwnd ||
                        !player.MainWindowTitle.Contains(title, StringComparison.OrdinalIgnoreCase)) return false;
                    target.SetValue(low + Math.Clamp(fraction, 0, 1) * (high - low));
                    return true;
                }
                return false;
            }
            catch { return false; }
            finally { foreach (var player in players) player.Dispose(); }
        }
    }
}
