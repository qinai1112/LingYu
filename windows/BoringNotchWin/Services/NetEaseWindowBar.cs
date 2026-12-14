using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Interop;

namespace BoringNotchWin.Services
{
    // Independent of the Chromium accessibility provider, which can stop responding.
    // Supports foreground, background (occluded behind other apps via PrintWindow +
    // EnumChildWindows), and tray-hidden NetEase 3.x windows without stealing focus.
    internal sealed class NetEaseWindowBar
    {
        [DllImport("user32.dll")] private static extern bool GetClientRect(IntPtr hwnd, out Win32Native.RECT rect);
        [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Win32Native.POINT point);
        [DllImport("user32.dll")] private static extern bool ScreenToClient(IntPtr hwnd, ref Win32Native.POINT point);
        [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern IntPtr FindWindowW(string? className, string? windowName);
        [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr parent, Win32Native.EnumWindowsProc callback, IntPtr lParam);
        [DllImport("user32.dll", SetLastError = true)] private static extern bool PrintWindow(IntPtr hwnd, IntPtr hdcBlt, uint flags);
        [DllImport("user32.dll")] private static extern bool RedrawWindow(IntPtr hwnd, IntPtr lprcUpdate, IntPtr hrgnUpdate, uint flags);
        [DllImport("user32.dll")] private static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg,
            IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);

        private const uint WM_MOUSEMOVE = 0x0200;
        private const uint WM_LBUTTONDOWN = 0x0201;
        private const uint WM_LBUTTONUP = 0x0202;
        private const uint WM_MOUSELEAVE = 0x02A3;
        private const uint SMTO_ABORTIFHUNG = 2;
        private const uint PW_RENDERFULLCONTENT = 0x00000002;
        private const uint RDW_INVALIDATE = 0x0001;
        private const uint RDW_ALLCHILDREN = 0x0080;
        private const uint RDW_UPDATENOW = 0x0100;
        private const long WS_VISIBLE = 0x10000000L;

        private sealed record Reading(string Key, IntPtr Root, int X, int Y, int Width, double Fraction, long Tick, bool WasOccluded);
        private sealed record CachedLayout(IntPtr Root, int OffsetFromBottom, double Dpi);
        private sealed record ProgressAnchor(string Key, double Fraction, long Tick);

        private volatile Reading? _last;
        private volatile CachedLayout? _layout;
        private volatile ProgressAnchor? _anchor;
        private double _lastObservedFraction = -1;
        private string _lastObservedKey = "";
        private long _lastObservedChangeTick;
        private int _reading;
        private long _nextRead;
        private IntPtr _window;
        private long _nextLookup;
        internal string LastFailure { get; private set; } = "请显示网易云底部进度条";

        private static bool IsCloudMusicWindow(IntPtr hwnd, string title, bool allowHidden)
        {
            try
            {
                if (hwnd == IntPtr.Zero || !Win32Native.IsWindow(hwnd)) return false;
                if (!allowHidden && !Win32Native.IsWindowVisible(hwnd)) return false;
                Win32Native.GetWindowThreadProcessId(hwnd, out var pid);
                if (pid == 0) return false;
                using var process = Process.GetProcessById((int)pid);
                if (!process.ProcessName.Equals("cloudmusic", StringComparison.OrdinalIgnoreCase)) return false;

                var clsBuf = new StringBuilder(64);
                Win32Native.GetClassName(hwnd, clsBuf, clsBuf.Capacity);
                string cls = clsBuf.ToString();
                if (cls.Contains("Lyric", StringComparison.OrdinalIgnoreCase) ||
                    cls.Contains("Tooltip", StringComparison.OrdinalIgnoreCase))
                    return false;

                if (cls.Equals("OrpheusBrowserHost", StringComparison.OrdinalIgnoreCase))
                    return true;

                if (process.MainWindowHandle != hwnd) return false;
                string name = ReadWindowTitle(hwnd);
                return name.Contains(title, StringComparison.OrdinalIgnoreCase) ||
                       name.Contains("网易云音乐", StringComparison.Ordinal) ||
                       name.Contains("CloudMusic", StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }

        private static string ReadWindowTitle(IntPtr hwnd)
        {
            try
            {
                int len = Win32Native.GetWindowTextLength(hwnd);
                if (len <= 0) return "";
                var sb = new StringBuilder(Math.Min(len + 2, 256));
                Win32Native.GetWindowText(hwnd, sb, sb.Capacity);
                return sb.ToString().Trim();
            }
            catch { return ""; }
        }

        private IntPtr Locate(string title, bool force = false, bool allowHidden = false)
        {
            if (string.IsNullOrWhiteSpace(title)) return IntPtr.Zero;
            var hwnd = _window;
            if (hwnd != IntPtr.Zero && IsCloudMusicWindow(hwnd, title, allowHidden)) return hwnd;
            if (!force && Environment.TickCount64 < _nextLookup) return IntPtr.Zero;
            _nextLookup = Environment.TickCount64 + 2000;

            // Fast exact match for NetEase 3.x main host window (works in background AND tray-hidden).
            IntPtr orpheus = FindWindowW("OrpheusBrowserHost", null);
            if (orpheus != IntPtr.Zero && IsCloudMusicWindow(orpheus, title, allowHidden))
                return _window = orpheus;

            var players = Process.GetProcessesByName("cloudmusic");
            try
            {
                foreach (var process in players)
                {
                    try
                    {
                        hwnd = process.MainWindowHandle;
                        if (hwnd != IntPtr.Zero && IsCloudMusicWindow(hwnd, title, allowHidden))
                            return _window = hwnd;
                    }
                    catch { }
                }
            }
            finally { foreach (var process in players) process.Dispose(); }
            return IntPtr.Zero;
        }

        private static IntPtr Hit(IntPtr root, int x, int y)
        {
            IntPtr child = WindowFromPoint(new Win32Native.POINT { X = x, Y = y });
            return child != IntPtr.Zero && Win32Native.GetAncestor(child, 2) == root ? child : IntPtr.Zero;
        }

        // Locate NetEase's input-receiving child HWND at screen coordinates directly inside
        // root's child tree so covering windows (Chrome, IDE, Games) never block targeting.
        internal static IntPtr FindPlayerChildAtPoint(IntPtr root, int screenX, int screenY, bool allowHidden)
        {
            if (root == IntPtr.Zero || !Win32Native.IsWindow(root)) return IntPtr.Zero;
            if (!allowHidden)
            {
                var direct = Hit(root, screenX, screenY);
                if (direct != IntPtr.Zero) return direct;
            }

            IntPtr renderWidget = IntPtr.Zero;
            IntPtr bestChild = IntPtr.Zero;
            long bestArea = long.MaxValue;
            var clsBuf = new StringBuilder(64);
            try
            {
                EnumChildWindows(root, (child, _) =>
                {
                    try
                    {
                        if (!allowHidden)
                        {
                            if (!Win32Native.IsWindowVisible(child)) return true;
                        }
                        else if ((Win32Native.GetWindowLongPtr(child, Win32Native.GWL_STYLE) & WS_VISIBLE) == 0)
                        {
                            return true;
                        }
                        if (!Win32Native.GetWindowRect(child, out var r)) return true;
                        if (r.Width <= 0 || r.Height <= 0) return true;
                        if (screenX < r.Left || screenX >= r.Right || screenY < r.Top || screenY >= r.Bottom) return true;

                        clsBuf.Clear();
                        Win32Native.GetClassName(child, clsBuf, clsBuf.Capacity);
                        string cls = clsBuf.ToString();
                        if (cls.Equals("Chrome_RenderWidgetHostHWND", StringComparison.OrdinalIgnoreCase))
                        {
                            renderWidget = child;
                            return false;
                        }

                        long area = (long)r.Width * r.Height;
                        if (area < bestArea)
                        {
                            bestArea = area;
                            bestChild = child;
                        }
                    }
                    catch { }
                    return true;
                }, IntPtr.Zero);
            }
            catch { }

            if (renderWidget != IntPtr.Zero) return renderWidget;
            if (bestChild != IntPtr.Zero) return bestChild;
            if (Win32Native.GetWindowRect(root, out var rootRect) &&
                screenX >= rootRect.Left && screenX < rootRect.Right &&
                screenY >= rootRect.Top && screenY < rootRect.Bottom)
            {
                return root;
            }
            return IntPtr.Zero;
        }

        private static bool IsRenderWidget(IntPtr hwnd)
        {
            if (hwnd == IntPtr.Zero) return false;
            try
            {
                var sb = new StringBuilder(64);
                Win32Native.GetClassName(hwnd, sb, sb.Capacity);
                string cls = sb.ToString();
                return cls.Equals("Chrome_RenderWidgetHostHWND", StringComparison.OrdinalIgnoreCase) ||
                       cls.StartsWith("Chrome_WidgetWin_", StringComparison.OrdinalIgnoreCase) ||
                       cls.Equals("OrpheusBrowserHost", StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }

        private static void ClearHover(IntPtr root, IntPtr child)
        {
            try
            {
                if (child != IntPtr.Zero && Win32Native.IsWindow(child))
                {
                    // Move synthetic pointer off the progress bar to harmless bottom-left padding,
                    // then dispatch WM_MOUSELEAVE so Chromium/CEF clears :hover, expanded thumb & tooltip.
                    if (GetClientRect(child, out var cr) && cr.Width > 8 && cr.Height > 8)
                    {
                        var park = new IntPtr(((cr.Height - 2) << 16) | (2 & 0xffff));
                        SendMessageTimeoutW(child, WM_MOUSEMOVE, IntPtr.Zero, park, SMTO_ABORTIFHUNG, 80, out _);
                    }
                    SendMessageTimeoutW(child, WM_MOUSELEAVE, IntPtr.Zero, IntPtr.Zero, SMTO_ABORTIFHUNG, 80, out _);
                }
                if (root != IntPtr.Zero && root != child && Win32Native.IsWindow(root))
                {
                    SendMessageTimeoutW(root, WM_MOUSELEAVE, IntPtr.Zero, IntPtr.Zero, SMTO_ABORTIFHUNG, 80, out _);
                }
            }
            catch { }
        }

        internal static bool ComputePrintWindowStripCrop(
            Win32Native.RECT winRect, Win32Native.POINT clientOrigin, Win32Native.RECT clientRect, int stripHeight,
            out int cropX, out int cropY, out int cropW, out int cropH)
        {
            cropX = cropY = cropW = cropH = 0;
            if (winRect.Width < 450 || winRect.Width > 10000 || winRect.Height < 110 || winRect.Height > 8000)
                return false;
            if (clientRect.Width < 450 || clientRect.Height < stripHeight)
                return false;
            int ox = Math.Clamp(clientOrigin.X - winRect.Left, 0, Math.Max(0, winRect.Width - 1));
            int oy = Math.Clamp(clientOrigin.Y - winRect.Top + clientRect.Height - stripHeight, 0, Math.Max(0, winRect.Height - 1));
            int cw = Math.Min(clientRect.Width, winRect.Width - ox);
            int ch = Math.Min(stripHeight, winRect.Height - oy);
            if (cw < 450 || ch < 55) return false;
            cropX = ox;
            cropY = oy;
            cropW = cw;
            cropH = ch;
            return true;
        }

        private static NetEaseBarDetector.Bar? CaptureStripFromScreen(int x, int y, int width, int height, double dpi)
        {
            using var pixels = new Bitmap(width, height, PixelFormat.Format32bppRgb);
            using (var g = Graphics.FromImage(pixels))
                g.CopyFromScreen(x, y, 0, 0, pixels.Size, CopyPixelOperation.SourceCopy);
            var bits = pixels.LockBits(new Rectangle(0, 0, width, height),
                ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            try
            {
                if (bits.Stride <= 0) return null;
                var bytes = System.Buffers.ArrayPool<byte>.Shared.Rent(bits.Stride * height);
                try
                {
                    Marshal.Copy(bits.Scan0, bytes, 0, bits.Stride * height);
                    return NetEaseBarDetector.Find(bytes, width, height, bits.Stride, dpi);
                }
                finally { System.Buffers.ArrayPool<byte>.Shared.Return(bytes, clearArray: true); }
            }
            finally { pixels.UnlockBits(bits); }
        }

        private static NetEaseBarDetector.Bar? CaptureStripViaPrintWindow(
            IntPtr hwnd, Win32Native.RECT winRect, Win32Native.POINT clientOrigin,
            Win32Native.RECT clientRect, int stripHeight, double dpi, out int stripScreenX, out int stripScreenY, out int stripWidth)
        {
            stripScreenX = clientOrigin.X;
            stripScreenY = clientOrigin.Y + clientRect.Height - stripHeight;
            stripWidth = clientRect.Width;

            if (!ComputePrintWindowStripCrop(winRect, clientOrigin, clientRect, stripHeight,
                    out int cropX, out int cropY, out int cropW, out int cropH))
                return null;

            using var full = new Bitmap(winRect.Width, winRect.Height, PixelFormat.Format32bppRgb);
            bool printed;
            using (var g = Graphics.FromImage(full))
            {
                IntPtr hdc = g.GetHdc();
                try { printed = PrintWindow(hwnd, hdc, PW_RENDERFULLCONTENT); }
                finally { g.ReleaseHdc(hdc); }
            }
            if (!printed) return null;

            stripScreenX = winRect.Left + cropX;
            stripScreenY = winRect.Top + cropY;
            stripWidth = cropW;

            var bits = full.LockBits(new Rectangle(cropX, cropY, cropW, cropH),
                ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
            try
            {
                if (bits.Stride <= 0) return null;
                int rowBytes = cropW * 4;
                var bytes = System.Buffers.ArrayPool<byte>.Shared.Rent(rowBytes * cropH);
                try
                {
                    // Copy row-by-row so non-zero cropX never over-reads past the bitmap buffer.
                    for (int row = 0; row < cropH; row++)
                        Marshal.Copy(IntPtr.Add(bits.Scan0, row * bits.Stride), bytes, row * rowBytes, rowBytes);
                    return NetEaseBarDetector.Find(bytes, cropW, cropH, rowBytes, dpi);
                }
                finally { System.Buffers.ArrayPool<byte>.Shared.Return(bytes, clearArray: true); }
            }
            finally { full.UnlockBits(bits); }
        }

        private Reading? Read(string key, string title, bool forceLocate = false)
        {
            try
            {
                IntPtr hwnd = Locate(title, forceLocate, allowHidden: true);
                if (hwnd == IntPtr.Zero)
                {
                    LastFailure = "未检测到网易云主窗口";
                    return null;
                }
                if (Win32Native.IsIconic(hwnd))
                {
                    LastFailure = "网易云已最小化到任务栏，请还原到后台或前台";
                    return null;
                }
                if (!Win32Native.IsWindowVisible(hwnd))
                {
                    LastFailure = "网易云已隐藏到托盘";
                    return null;
                }
                if (!GetClientRect(hwnd, out var rect) || !Win32Native.GetWindowRect(hwnd, out var winRect))
                {
                    LastFailure = "请先展开网易云主窗口";
                    return null;
                }
                var origin = new Win32Native.POINT();
                if (!Win32Native.ClientToScreen(hwnd, ref origin)) return null;
                int width = rect.Width;
                double dpi = Math.Clamp(GetDpiForWindow(hwnd) / 96.0, 1, 4);
                int height = (int)Math.Ceiling(120 * dpi);
                if (width < 450 || width > 10000 || rect.Height < 2 * height)
                {
                    LastFailure = "请展开网易云底部进度条";
                    return null;
                }

                int x = origin.X, y = origin.Y + rect.Height - height;
                int visibleTop = 0, visibleBottom = 0;
                for (int col = 0; col <= 8; col++)
                {
                    int px = x + 8 + (width - 16) * col / 8;
                    if (Hit(hwnd, px, y + height / 3) != IntPtr.Zero) visibleTop++;
                    if (Hit(hwnd, px, y + height * 2 / 3) != IntPtr.Zero) visibleBottom++;
                }

                bool occluded = visibleTop < 7 || visibleBottom < 7;
                NetEaseBarDetector.Bar? bar;
                int barScreenX = x, barScreenY = y, barWidth = width;
                if (!occluded)
                {
                    bar = CaptureStripFromScreen(x, y, width, height, dpi);
                    if (bar == null)
                    {
                        // Fallback to PrintWindow in case a translucent overlay/popup covered the bar.
                        bar = CaptureStripViaPrintWindow(hwnd, winRect, origin, rect, height, dpi,
                            out barScreenX, out barScreenY, out barWidth);
                        if (bar != null) occluded = true;
                    }
                }
                else
                {
                    // Background / covered window: read NetEase's own DWM surface directly without activating it.
                    bar = CaptureStripViaPrintWindow(hwnd, winRect, origin, rect, height, dpi,
                        out barScreenX, out barScreenY, out barWidth);
                }

                if (bar is { } b)
                {
                    int finalY = barScreenY + b.Y;
                    int offsetFromBottom = Math.Clamp((origin.Y + rect.Height) - finalY,
                        (int)Math.Round(55 * dpi), (int)Math.Round(115 * dpi));
                    _layout = new CachedLayout(hwnd, offsetFromBottom, dpi);
                    long now = Environment.TickCount64;
                    if (_lastObservedKey != key || Math.Abs(b.Fraction - _lastObservedFraction) > 0.0005)
                    {
                        _lastObservedKey = key;
                        _lastObservedFraction = b.Fraction;
                        _lastObservedChangeTick = now;
                    }
                    return new Reading(key, hwnd, barScreenX, finalY, barWidth, b.Fraction, now, occluded);
                }

                LastFailure = occluded ? "网易云在后台未渲染进度条，请切出一次或稍后重试" : "请显示网易云底部进度条";
                return null;
            }
            catch { return null; }
        }

        private Reading? BuildBackgroundLayoutFallback(string key, string title)
        {
            IntPtr hwnd = Locate(title, force: true, allowHidden: true);
            if (hwnd == IntPtr.Zero)
            {
                LastFailure = "未检测到网易云主窗口";
                return null;
            }
            if (Win32Native.IsIconic(hwnd))
            {
                LastFailure = "网易云已最小化到任务栏，请还原到后台或前台";
                return null;
            }
            if (!GetClientRect(hwnd, out var rect) || rect.Width < 450 || rect.Height < 240)
            {
                LastFailure = "请展开网易云底部进度条";
                return null;
            }
            var origin = new Win32Native.POINT();
            if (!Win32Native.ClientToScreen(hwnd, ref origin)) return null;
            double dpi = Math.Clamp(GetDpiForWindow(hwnd) / 96.0, 1, 4);
            var layout = _layout;
            int offsetFromBottom = (layout != null && layout.Root == hwnd && Math.Abs(layout.Dpi - dpi) < 0.05)
                ? layout.OffsetFromBottom
                : (int)Math.Round(81 * dpi);
            int barY = origin.Y + rect.Height - offsetFromBottom;
            double currentFrac = _anchor?.Key == key ? _anchor.Fraction : (_last?.Key == key ? _last.Fraction : 0);
            return new Reading(key, hwnd, origin.X, barY, rect.Width, currentFrac, Environment.TickCount64, WasOccluded: true);
        }

        internal NetEaseProgress.Sample? Poll(string key, string title, bool playing = true, double duration = 0)
        {
            long now = Environment.TickCount64;
            if (_anchor != null && _anchor.Key != key) _anchor = null;

            if (now >= _nextRead && Interlocked.CompareExchange(ref _reading, 1, 0) == 0)
            {
                int interval = _last?.WasOccluded == true ? 950 : 700;
                _nextRead = now + interval;
                _ = Task.Run(() =>
                {
                    try
                    {
                        var sample = Read(key, title);
                        if (sample != null)
                        {
                            _last = sample;
                            // Clear optimistic background anchor once live pixel frames resume moving.
                            if (!sample.WasOccluded || (now - _lastObservedChangeTick < 2200 &&
                                (_anchor == null || Math.Abs(sample.Fraction - _anchor.Fraction) < 0.03)))
                            {
                                _anchor = null;
                            }
                        }
                        else if (_last?.Key == key && now - _last.Tick > 2000)
                        {
                            _last = null;
                        }
                    }
                    finally { Volatile.Write(ref _reading, 0); }
                });
            }

            var last = _last;
            var anchor = _anchor;

            // If Chromium paused visual repaints while 100% occluded or tray-hidden, keep
            // smooth monotonic playback tracking from the last confirmed/sought anchor
            // until live pixel movement is observed after the seek.
            bool visualFrozenWhilePlaying = playing && last != null && last.WasOccluded &&
                _lastObservedKey == key && now - _lastObservedChangeTick > 2600;
            if (anchor != null && anchor.Key == key &&
                (last == null || visualFrozenWhilePlaying || _lastObservedChangeTick <= anchor.Tick))
            {
                double frac = anchor.Fraction;
                if (playing && duration > 1)
                    frac = Math.Clamp(frac + Math.Max(0, (now - anchor.Tick) / 1000.0) / duration, 0, 1);
                return new NetEaseProgress.Sample(frac, 0, now);
            }

            if (last?.Key == key && now - last.Tick < 1800)
            {
                double frac = last.Fraction;
                if (playing && duration > 1)
                {
                    double elapsed = visualFrozenWhilePlaying
                        ? Math.Max(0, (now - _lastObservedChangeTick) / 1000.0)
                        : Math.Clamp((now - last.Tick) / 1000.0, 0, 1.8);
                    frac = Math.Clamp(frac + elapsed / duration, 0, 1);
                }
                return new NetEaseProgress.Sample(frac, 0, last.Tick);
            }

            return null;
        }

        internal async Task<bool> SeekAsync(string key, string title, double fraction, double duration, Func<bool> current)
        {
            if (!double.IsFinite(fraction) || fraction < 0 || fraction > 1) return false;
            bool allowHidden = false;
            // A seek always takes a fresh measurement, never a cached screen coordinate.
            var bar = Read(key, title, forceLocate: true);
            if (bar == null && current())
            {
                // Self-heal if NetEase's progress bar was stuck in hover/tooltip state: clear hover and re-read once.
                var hwnd = Locate(title, force: true, allowHidden: true);
                if (hwnd != IntPtr.Zero && !Win32Native.IsIconic(hwnd) && Win32Native.IsWindowVisible(hwnd) &&
                    GetClientRect(hwnd, out var rect))
                {
                    var origin = new Win32Native.POINT();
                    if (Win32Native.ClientToScreen(hwnd, ref origin))
                    {
                        var probeChild = FindPlayerChildAtPoint(hwnd, origin.X + rect.Width / 2,
                            origin.Y + Math.Max(4, rect.Height - 40), allowHidden: false);
                        ClearHover(hwnd, probeChild);
                        await Task.Delay(90).ConfigureAwait(false);
                        if (current()) bar = Read(key, title, forceLocate: true);
                    }
                }
            }

            bool usedLayoutFallback = false;
            if (bar == null && current())
            {
                // If NetEase is tray-hidden or DWM paused compositing its occluded window,
                // fall back to verified OrpheusBrowserHost geometry (never if minimized to 0x0).
                bar = BuildBackgroundLayoutFallback(key, title);
                if (bar != null)
                {
                    usedLayoutFallback = true;
                    allowHidden = !Win32Native.IsWindowVisible(bar.Root);
                }
            }
            if (bar == null || !current()) return false;

            int x = bar.X + Math.Clamp((int)Math.Round(fraction * bar.Width), 4, bar.Width - 5);
            var point = new Win32Native.POINT { X = x, Y = bar.Y };
            var child = FindPlayerChildAtPoint(bar.Root, x, bar.Y, allowHidden);
            if (child == IntPtr.Zero || !IsCloudMusicWindow(bar.Root, title, allowHidden) ||
                !ScreenToClient(child, ref point) || point.X < 0 || point.Y < 0)
            {
                LastFailure = "无法定位网易云进度条控件";
                return false;
            }

            var coords = new IntPtr((point.Y << 16) | (point.X & 0xffff));
            bool dispatched = false;
            try
            {
                // The CEF player expands this thin bar on hover. Route directly to the player's
                // Chrome_RenderWidgetHostHWND without changing foreground, cursor position or focus.
                SendMessageTimeoutW(child, WM_MOUSEMOVE, IntPtr.Zero, coords, SMTO_ABORTIFHUNG, 100, out _);
                await Task.Delay(65).ConfigureAwait(false);
                var check = new Win32Native.POINT { X = x, Y = bar.Y };
                if (!current() || !Win32Native.IsWindow(child) || !ScreenToClient(child, ref check) ||
                    check.X != point.X || check.Y != point.Y || !IsCloudMusicWindow(bar.Root, title, allowHidden))
                {
                    LastFailure = "网易云窗口位置已变化，请重试";
                    return false;
                }
                IntPtr downOk = SendMessageTimeoutW(child, WM_LBUTTONDOWN, new IntPtr(1), coords, SMTO_ABORTIFHUNG, 120, out _);
                await Task.Delay(25).ConfigureAwait(false);
                IntPtr upOk = SendMessageTimeoutW(child, WM_LBUTTONUP, IntPtr.Zero, coords, SMTO_ABORTIFHUNG, 120, out _);
                dispatched = downOk != IntPtr.Zero && upOk != IntPtr.Zero;
            }
            finally
            {
                // Always release synthetic hover immediately after click so the expanded bar,
                // circular thumb, and hover tooltip collapse cleanly before re-reading and next seeks.
                ClearHover(bar.Root, child);
            }

            if (!dispatched)
            {
                LastFailure = "网易云进度控件响应超时，请重试";
                return false;
            }

            if (bar.WasOccluded && !allowHidden)
            {
                try { RedrawWindow(bar.Root, IntPtr.Zero, IntPtr.Zero, RDW_INVALIDATE | RDW_ALLCHILDREN | RDW_UPDATENOW); }
                catch { }
            }

            double tolerance = duration > 1 ? Math.Max(0.025, 3.0 / duration) : 0.025;
            bool sawFrozenBackgroundFrame = true;
            int checks = allowHidden ? 1 : 6;
            for (int i = 0; i < checks && current(); i++)
            {
                await Task.Delay(145).ConfigureAwait(false);
                if (allowHidden) break;
                var actual = Read(key, title);
                if (actual == null || actual.Root != bar.Root || !current()) continue;
                _last = actual;
                if (Math.Abs(actual.Fraction - bar.Fraction) > 0.0005)
                    sawFrozenBackgroundFrame = false;
                if (PlaybackTimeline.Confirmed(bar.Fraction, actual.Fraction, fraction, tolerance))
                {
                    _anchor = null;
                    return true;
                }
            }

            // When NetEase is covered behind other windows or tray-hidden, Chromium's occlusion
            // tracker can pause DWM repaints even after Blink seeks <audio> cleanly.
            if ((bar.WasOccluded || usedLayoutFallback || allowHidden) &&
                sawFrozenBackgroundFrame && IsRenderWidget(child))
            {
                _anchor = new ProgressAnchor(key, fraction, Environment.TickCount64);
                return true;
            }

            LastFailure = "网易云未确认进度跳转，请重试";
            return false;
        }
    }
}
