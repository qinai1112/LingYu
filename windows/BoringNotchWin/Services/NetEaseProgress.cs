using System;
using System.Diagnostics;
using System.Globalization;
using System.Runtime.InteropServices;
using BoringNotchWin.Interop;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Automation;

namespace BoringNotchWin.Services
{
    // Only the current CloudMusic window. Cache elements, never an entire Chromium tree.
    // UI Automation can block inside a foreign provider, so keep it off the WPF dispatcher.
    internal sealed class NetEaseProgress
    {
        internal readonly record struct Sample(double Fraction, double Duration, long Tick);
        private sealed record Observation(string Key, Sample Value);
        private volatile Observation? _last;
        private long _lastMotion;
        internal string FailureHint { get; private set; } = "网易云未确认跳转";
        private readonly SemaphoreSlim _gate = new(1, 1);
        private readonly NetEaseWindowBar _visibleBar = new();
        private long _lastVisibleTick;
        private long _nextPoll;
        private string _pollKey = "";
        private string _key = "";
        private Target? _target;
        private long _retryDiscovery;
        private static readonly Regex ClockPair = new(
            @"(?<![\d:])((?:\d{1,2}:)?\d{1,2}:\d{2})\s*[/／]\s*((?:\d{1,2}:)?\d{1,2}:\d{2})(?![\d:])",
            RegexOptions.CultureInvariant);

        internal static bool IsPlaybackSlider(string name, string id)
        {
            string label = $"{name} {id}".ToLowerInvariant();
            if (label.Contains("音量") || label.Contains("volume") || label.Contains("缓存") ||
                label.Contains("下载") || label.Contains("速度") || label.Contains("倍速")) return false;
            return label.Contains("播放进度") || label.Contains("歌曲进度") || label.Contains("播放位置") ||
                name.Trim() == "进度条" || name.Trim() == "进度" || label.Contains("playback position") ||
                label.Contains("playback progress") || label.Contains("seekbar") || label.Contains("seek-bar") ||
                label.Contains("player-progress") || label.Contains("player_progress") || label.Contains("playprogress");
        }

        internal static Sample? ParseTimes(string text)
        {
            var m = ClockPair.Match(text);
            if (!m.Success) return null;
            static double Seconds(string s)
            {
                string[] parts = s.Split(':');
                int result = 0;
                for (int i = 0; i < parts.Length; i++)
                {
                    if (!int.TryParse(parts[i], out int n) || (i > 0 && n >= 60)) return -1;
                    result = result * 60 + n;
                }
                return result;
            }
            double elapsed = Seconds(m.Groups[1].Value);
            double duration = Seconds(m.Groups[2].Value);
            if (duration <= 1 || elapsed < 0 || elapsed > duration) return null;
            return new Sample(elapsed / duration, duration, Environment.TickCount64);
        }

        [DllImport("user32.dll")]
        private static extern IntPtr WindowFromPoint(Win32Native.POINT point);
        [DllImport("user32.dll")]
        private static extern bool ScreenToClient(IntPtr window, ref Win32Native.POINT point);
        [DllImport("user32.dll")]
        private static extern IntPtr SendMessageTimeoutW(IntPtr window, uint msg, IntPtr wParam, IntPtr lParam,
            uint flags, uint timeout, out IntPtr result);

        internal sealed class Target
        {
            private readonly AutomationElement? _slider;
            private readonly AutomationElement? _clock;
            private readonly AutomationElement? _total;
            private readonly AutomationElement _root;
            private readonly string _title;
            private readonly AutomationElement? _titleLabel;

            internal Target(AutomationElement root, string title, AutomationElement? slider,
                AutomationElement? clock, AutomationElement? total, AutomationElement? titleLabel = null)
            {
                _root = root;
                _title = title;
                _titleLabel = titleLabel;
                _slider = slider;
                _clock = clock;
                _total = total;
            }

            internal bool Matches()
            {
                string caption = _root.Current.Name;
                return _titleLabel != null
                    ? _titleLabel.Current.Name.Trim().Equals(_title, StringComparison.OrdinalIgnoreCase) &&
                        !_titleLabel.Current.IsOffscreen
                    : caption.Contains(_title, StringComparison.OrdinalIgnoreCase);
            }

            private Sample? Times()
            {
                if (_clock == null) return null;
                string text = _clock.Current.Name;
                return ParseTimes(_total == null ? text : text + "/" + _total.Current.Name);
            }

            internal Sample? Read()
            {
                if (!Matches()) return null;
                var times = Times();
                if (times != null || _slider == null) return times;
                var info = _slider.Current;
                if (ParseTimes(info.Name) is Sample named) return named;
                if (_slider.TryGetCurrentPattern(RangeValuePattern.Pattern, out var raw) &&
                    raw is RangeValuePattern range)
                {
                    var state = range.Current;
                    double span = state.Maximum - state.Minimum;
                    double fraction = (state.Value - state.Minimum) / span;
                    if (span > 0 && double.IsFinite(fraction) && fraction >= 0 && fraction <= 1)
                    {
                        return new Sample(fraction, 0, Environment.TickCount64);
                    }
                }
                if (_slider.TryGetCurrentPattern(ValuePattern.Pattern, out var rawValue) &&
                    rawValue is ValuePattern value)
                {
                    string text = value.Current.Value.Trim();
                    if (ParseTimes(text) is Sample pair) return pair;
                    if (text.EndsWith('%') && double.TryParse(text[..^1], NumberStyles.Float,
                        CultureInfo.InvariantCulture, out double percent) && percent is >= 0 and <= 100)
                        return new Sample(percent / 100, 0, Environment.TickCount64);
                }
                return null;
            }

            // Chromium may expose playback as a read-only progress bar. Only address
            // the actual visible bar after both UIA and Win32 hit tests agree. No cursor move.
            internal bool ClickPlaybackBar(double fraction)
            {
                if (_slider == null || !double.IsFinite(fraction) || fraction < 0 || fraction > 1 ||
                    !_slider.Current.IsEnabled || _slider.Current.IsOffscreen) return false;
                var rect = _slider.Current.BoundingRectangle;
                if (rect.IsEmpty || rect.Width < 120 || rect.Height <= 0 || rect.Height > 60 ||
                    rect.Width < 4 * rect.Height) return false;
                var point = new Win32Native.POINT {
                    X = (int)Math.Clamp(rect.Left + fraction * rect.Width, rect.Left + 1, rect.Right - 1),
                    Y = (int)(rect.Top + rect.Height / 2)
                };
                var hit = AutomationElement.FromPoint(new System.Windows.Point(point.X, point.Y));
                if (hit == null || !Automation.Compare(hit, _slider)) return false;
                var hwnd = WindowFromPoint(point);
                var root = new IntPtr(_root.Current.NativeWindowHandle);
                if (hwnd == IntPtr.Zero || root == IntPtr.Zero || Win32Native.GetAncestor(hwnd, 2) != root ||
                    !Matches() || !ScreenToClient(hwnd, ref point) || point.X < 0 || point.Y < 0) return false;
                var coords = new IntPtr((point.Y << 16) | (point.X & 0xffff));
                SendMessageTimeoutW(hwnd, 0x0201, new IntPtr(1), coords, 2, 120, out _);
                SendMessageTimeoutW(hwnd, 0x0202, IntPtr.Zero, coords, 2, 120, out _);
                return true;
            }

            internal bool Write(double fraction)
            {
                if (_slider == null || !Matches() || !_slider.Current.IsEnabled ||
                    !double.IsFinite(fraction) || fraction < 0 || fraction > 1) return false;
                if (_slider.TryGetCurrentPattern(RangeValuePattern.Pattern, out var raw) && raw is RangeValuePattern range)
                {
                    var info = range.Current;
                    double span = info.Maximum - info.Minimum;
                    if (!info.IsReadOnly && span > 0 && double.IsFinite(span))
                    {
                        range.SetValue(info.Minimum + fraction * span);
                        return true;
                    }
                }
                if (_slider.TryGetCurrentPattern(ValuePattern.Pattern, out var pattern) &&
                    pattern is ValuePattern value && !value.Current.IsReadOnly && value.Current.Value.EndsWith('%'))
                {
                    value.SetValue((fraction * 100).ToString("0.##", CultureInfo.InvariantCulture) + "%");
                    return true;
                }
                return false;
            }
        }

        internal static Target? Discover(AutomationElement root, string title)
        {
            var sliderTypes = new OrCondition(
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Slider),
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.ProgressBar),
                new PropertyCondition(AutomationElement.IsRangeValuePatternAvailableProperty, true));
            AutomationElement? slider = null, clock = null, total = null;
            var controls = root.FindAll(TreeScope.Descendants, sliderTypes);
            foreach (AutomationElement element in controls)
            {
                var el = element.Current;
                if (!IsPlaybackSlider(el.Name, el.AutomationId) && ParseTimes(el.Name) == null) continue;
                if (slider != null) return null;
                slider = element;
            }
            // A single "01:20 / 03:00" readout or two times flanking the same
            // horizontal slider can identify progress even if its accessible name is empty.
            var texts = root.FindAll(TreeScope.Descendants,
                new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Text));
            var labels = new System.Collections.Generic.List<AutomationElement>();
            var bounds = root.Current.BoundingRectangle;
            bool captionMatches = root.Current.Name.Contains(title, StringComparison.OrdinalIgnoreCase);
            AutomationElement? titleLabel = null;
            foreach (AutomationElement text in texts)
            {
                var el = text.Current;
                if (el.IsOffscreen || el.BoundingRectangle.IsEmpty ||
                    el.BoundingRectangle.Top < bounds.Top + bounds.Height * 0.65) continue;
                if (!captionMatches && el.Name.Trim().Equals(title, StringComparison.OrdinalIgnoreCase))
                    titleLabel = text;
                if (ParseTimes(el.Name) != null)
                {
                    if (clock != null) return null;
                    clock = text;
                }
                else if (Regex.IsMatch(el.Name.Trim(), @"^(?:\d{1,2}:)?\d{1,2}:\d{2}$"))
                    labels.Add(text);
            }
            foreach (AutomationElement element in controls)
            {
                var el = element.Current;
                if (slider != null && !Automation.Compare(slider, element)) continue;
                if (slider == null && (!string.IsNullOrWhiteSpace(el.Name) || el.AutomationId.Contains("volume", StringComparison.OrdinalIgnoreCase))) continue;
                var box = el.BoundingRectangle;
                if (box.IsEmpty || box.Width < 120 || box.Height > 50 || box.Width <= 4 * box.Height) continue;
                AutomationElement? left = null, right = null;
                foreach (var text in labels)
                {
                    var rect = text.Current.BoundingRectangle;
                    if (Math.Abs(rect.Top + rect.Height / 2 - box.Top - box.Height / 2) > 18) continue;
                    if (box.Left - rect.Right is >= -3 and < 60) left = text;
                    if (rect.Left - box.Right is >= -3 and < 60) right = text;
                }
                if (left == null || right == null || ParseTimes(left.Current.Name + "/" + right.Current.Name) == null) continue;
                slider = element;
                clock = left;
                total = right;
                break;
            }
            if (!captionMatches && titleLabel == null) return null;
            if (clock == null && labels.Count == 2)
            {
                var a = labels[0];
                var b = labels[1];
                if (a.Current.BoundingRectangle.Left > b.Current.BoundingRectangle.Left) (a, b) = (b, a);
                var first = a.Current.BoundingRectangle;
                var second = b.Current.BoundingRectangle;
                if (Math.Abs(first.Top - second.Top) < 8 && second.Left - first.Right is >= 0 and < 45 &&
                    ParseTimes(a.Current.Name + "/" + b.Current.Name) != null)
                {
                    clock = a;
                    total = b;
                }
            }
            return slider == null && clock == null ? null : new Target(root, title, slider, clock, total, titleLabel);
        }

        private Target? Resolve(string key, string title, bool force)
        {
            if (_key != key) { _key = key; _target = null; _retryDiscovery = 0; }
            if (_target != null && _target.Matches()) return _target;
            if (!force && Environment.TickCount64 < _retryDiscovery) return null;
            _retryDiscovery = Environment.TickCount64 + 10000;
            if (string.IsNullOrWhiteSpace(title)) return null;
            var players = Process.GetProcessesByName("cloudmusic");
            try
            {
                foreach (var player in players)
                {
                    var hwnd = player.MainWindowHandle;
                    if (hwnd == IntPtr.Zero || (!player.MainWindowTitle.Contains(title, StringComparison.OrdinalIgnoreCase)
                        && !player.MainWindowTitle.Contains("网易云音乐", StringComparison.Ordinal)))
                        continue;
                    var match = Discover(AutomationElement.FromHandle(hwnd), title);
                    if (match != null) return _target = match;
                }
                return null;
            }
            finally { foreach (var player in players) player.Dispose(); }
        }

        private void Record(string key, Sample sample)
        {
            var previous = _last;
            if (previous?.Key != key || Math.Abs(previous.Value.Fraction - sample.Fraction) > 0.00001)
                Interlocked.Exchange(ref _lastMotion, sample.Tick);
            _last = new Observation(key, sample);
        }

        internal Sample? Poll(string key, string title, bool playing, bool hasSystemPosition, double duration = 0)
        {
            long now = Environment.TickCount64;
            if (_pollKey != key)
            {
                _pollKey = key;
                _nextPoll = now + 800;
            }
            var visible = _visibleBar.Poll(key, title, playing, duration);
            if (visible.HasValue)
            {
                Volatile.Write(ref _lastVisibleTick, now);
                return visible;
            }
            // Do not immediately launch a slow Chromium UIA tree walk on a single transient frame miss.
            if (now - Volatile.Read(ref _lastVisibleTick) < 3500)
                return null;
            if (now >= _nextPoll && _gate.Wait(0))
            {
                _nextPoll = now + 650;
                _ = Task.Run(() =>
                {
                    try
                    {
                        var sample = Resolve(key, title, false)?.Read();
                        if (sample is Sample s) Record(key, s);
                        else _last = null;
                    }
                    catch { _target = null; _last = null; }
                    finally { _gate.Release(); }
                });
            }
            var last = _last;
            if (playing && hasSystemPosition && now - Interlocked.Read(ref _lastMotion) > 2500) return null;
            return last?.Key == key && now - last.Value.Tick < 1800 ? last.Value : null;
        }

        internal async Task<bool> SeekAsync(string key, string title, double fraction, double duration, Func<bool> current)
        {
            // Never queue a user seek behind an accessibility tree walk.
            FailureHint = "请显示网易云底部进度条";
            try
            {
                if (await Task.Run(() => _visibleBar.SeekAsync(key, title, fraction, duration, current))
                    .ConfigureAwait(false))
                {
                    Volatile.Write(ref _lastVisibleTick, Environment.TickCount64);
                    return true;
                }
                if (!string.IsNullOrWhiteSpace(_visibleBar.LastFailure))
                    FailureHint = _visibleBar.LastFailure;
            }
            catch { /* Continue with semantic controls if the window closed or moved. */ }
            if (!current() || !_gate.Wait(0)) return false;
            try
            {
                return await Task.Run(async () =>
                {
                    var target = Resolve(key, title, true);
                    FailureHint = "未找到进度条，请展开网易云主窗口";
                    if (target == null || !current()) return false;
                    var before = target.Read();
                    async Task<bool> Confirm()
                    {
                        for (int i = 0; i < 6 && current(); i++)
                        {
                            await Task.Delay(150).ConfigureAwait(false);
                            var sample = target.Read();
                            if (sample is not Sample s || !current()) continue;
                            Record(key, s);
                            double seconds = s.Duration > 1 ? s.Duration : duration;
                            if (PlaybackTimeline.Confirmed(before?.Fraction, s.Fraction, fraction,
                                seconds > 1 ? 1.6 / seconds : 0.006)) return true;
                        }
                        return false;
                    }

                    FailureHint = "未读到跳转结果，请检查网易云进度";
                    if (current() && target.Write(fraction) && await Confirm()) return true;
                    if (current() && target.ClickPlaybackBar(fraction)) return await Confirm();
                    FailureHint = before == null ? "未读到网易云进度，请展开主窗口" : "网易云进度只读或被遮挡";
                    return false;
                }).ConfigureAwait(false);
            }
            catch { _target = null; FailureHint = "网易云进度控件已变化，请重试"; return false; }
            finally { _gate.Release(); }
        }
    }
}
