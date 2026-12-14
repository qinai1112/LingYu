using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Interop;

namespace BoringNotchWin.Services
{
    // Independent of the Chromium accessibility provider, which can stop responding.
    internal sealed class NetEaseWindowBar
    {
        [DllImport("user32.dll")] private static extern bool GetClientRect(IntPtr hwnd, out Win32Native.RECT rect);
        [DllImport("user32.dll")] private static extern uint GetDpiForWindow(IntPtr hwnd);
        [DllImport("user32.dll")] private static extern IntPtr WindowFromPoint(Win32Native.POINT point);
        [DllImport("user32.dll")] private static extern bool ScreenToClient(IntPtr hwnd, ref Win32Native.POINT point);
        [DllImport("user32.dll")] private static extern IntPtr SendMessageTimeoutW(IntPtr hwnd, uint msg,
            IntPtr wParam, IntPtr lParam, uint flags, uint timeout, out IntPtr result);

        private const uint WM_MOUSEMOVE = 0x0200;
        private const uint WM_LBUTTONDOWN = 0x0201;
        private const uint WM_LBUTTONUP = 0x0202;
        private const uint WM_MOUSELEAVE = 0x02A3;
        private const uint SMTO_ABORTIFHUNG = 2;

        private sealed record Reading(string Key, IntPtr Root, int X, int Y, int Width, double Fraction, long Tick);
        private volatile Reading? _last;
        private int _reading;
        private long _nextRead;
        private IntPtr _window;
        private long _nextLookup;
        internal string LastFailure { get; private set; } = "请显示网易云底部进度条";

        private static bool BelongsToPlayer(IntPtr hwnd, string title)
        {
            try
            {
                if (hwnd == IntPtr.Zero || !Win32Native.IsWindowVisible(hwnd) || Win32Native.IsIconic(hwnd)) return false;
                Win32Native.GetWindowThreadProcessId(hwnd, out var pid);
                if (pid == 0) return false;
                using var process = Process.GetProcessById((int)pid);
                if (!process.ProcessName.Equals("cloudmusic", StringComparison.OrdinalIgnoreCase) ||
                    process.MainWindowHandle != hwnd) return false;
                string name = process.MainWindowTitle.Trim();
                return name.Contains(title, StringComparison.OrdinalIgnoreCase) ||
                       name.Contains("网易云音乐", StringComparison.Ordinal) ||
                       name.Contains("CloudMusic", StringComparison.OrdinalIgnoreCase);
            }
            catch { return false; }
        }

        private IntPtr Locate(string title, bool force = false)
        {
            if (string.IsNullOrWhiteSpace(title)) return IntPtr.Zero;
            var hwnd = _window;
            if (hwnd != IntPtr.Zero && Win32Native.IsWindow(hwnd) && BelongsToPlayer(hwnd, title)) return hwnd;
            if (!force && Environment.TickCount64 < _nextLookup) return IntPtr.Zero;
            _nextLookup = Environment.TickCount64 + 2500;
            var players = Process.GetProcessesByName("cloudmusic");
            try
            {
                foreach (var process in players)
                {
                    try
                    {
                        hwnd = process.MainWindowHandle;
                        if (BelongsToPlayer(hwnd, title)) return _window = hwnd;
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

        private Reading? Read(string key, string title, bool forceLocate = false)
        {
            try
            {
                IntPtr hwnd = Locate(title, forceLocate);
                if (hwnd == IntPtr.Zero || !GetClientRect(hwnd, out var rect))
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
                if (visibleTop < 7 || visibleBottom < 7)
                {
                    LastFailure = "请显示网易云底部进度条（当前被遮挡）";
                    return null;
                }
                // Sample only the visible transport strip, entirely in memory. Never
                // save it, put it on the clipboard or send it to the screenshot gallery.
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
                        var bar = NetEaseBarDetector.Find(bytes, width, height, bits.Stride, dpi);
                        if (bar is { } b)
                            return new Reading(key, hwnd, x, y + b.Y, width, b.Fraction, Environment.TickCount64);
                        LastFailure = "请显示网易云底部进度条";
                        return null;
                    }
                    finally { System.Buffers.ArrayPool<byte>.Shared.Return(bytes, clearArray: true); }
                }
                finally { pixels.UnlockBits(bits); }
            }
            catch { return null; }
        }

        internal NetEaseProgress.Sample? Poll(string key, string title)
        {
            long now = Environment.TickCount64;
            if (now >= _nextRead && Interlocked.CompareExchange(ref _reading, 1, 0) == 0)
            {
                _nextRead = now + 700;
                _ = Task.Run(() =>
                {
                    try { _last = Read(key, title); }
                    finally { Volatile.Write(ref _reading, 0); }
                });
            }
            var last = _last;
            return last?.Key == key && now - last.Tick < 1500
                ? new NetEaseProgress.Sample(last.Fraction, 0, last.Tick) : null;
        }

        internal async Task<bool> SeekAsync(string key, string title, double fraction, double duration, Func<bool> current)
        {
            if (!double.IsFinite(fraction) || fraction < 0 || fraction > 1) return false;
            // A seek always takes a fresh measurement, never a cached screen coordinate.
            var bar = Read(key, title, forceLocate: true);
            if (bar == null && current())
            {
                // Self-heal if NetEase's progress bar was stuck in hover/tooltip state: clear hover and re-read once.
                var hwnd = Locate(title, force: true);
                if (hwnd != IntPtr.Zero && GetClientRect(hwnd, out var rect))
                {
                    var origin = new Win32Native.POINT();
                    if (Win32Native.ClientToScreen(hwnd, ref origin))
                    {
                        var probeChild = Hit(hwnd, origin.X + rect.Width / 2, origin.Y + Math.Max(4, rect.Height - 40));
                        ClearHover(hwnd, probeChild);
                        await Task.Delay(90).ConfigureAwait(false);
                        if (current()) bar = Read(key, title, forceLocate: true);
                    }
                }
            }
            if (bar == null || !current()) return false;

            int x = bar.X + Math.Clamp((int)Math.Round(fraction * bar.Width), 4, bar.Width - 5);
            var point = new Win32Native.POINT { X = x, Y = bar.Y };
            var child = Hit(bar.Root, x, bar.Y);
            if (child == IntPtr.Zero || !BelongsToPlayer(bar.Root, title) ||
                !ScreenToClient(child, ref point) || point.X < 0 || point.Y < 0)
            {
                LastFailure = "请显示网易云底部进度条（目标位置被遮挡）";
                return false;
            }
            var coords = new IntPtr((point.Y << 16) | (point.X & 0xffff));
            try
            {
                // The CEF player expands this thin bar on hover. Route only to the hit-tested
                // player child, without changing foreground, global cursor position or focus.
                SendMessageTimeoutW(child, WM_MOUSEMOVE, IntPtr.Zero, coords, SMTO_ABORTIFHUNG, 100, out _);
                await Task.Delay(65).ConfigureAwait(false);
                var check = new Win32Native.POINT { X = x, Y = bar.Y };
                if (!current() || Hit(bar.Root, x, bar.Y) != child || !ScreenToClient(child, ref check) ||
                    check.X != point.X || check.Y != point.Y || !BelongsToPlayer(bar.Root, title))
                {
                    LastFailure = "网易云窗口位置已变化，请重试";
                    return false;
                }
                SendMessageTimeoutW(child, WM_LBUTTONDOWN, new IntPtr(1), coords, SMTO_ABORTIFHUNG, 120, out _);
                await Task.Delay(25).ConfigureAwait(false);
                SendMessageTimeoutW(child, WM_LBUTTONUP, IntPtr.Zero, coords, SMTO_ABORTIFHUNG, 120, out _);
            }
            finally
            {
                // Always release synthetic hover immediately after click so the expanded bar,
                // circular thumb, and hover tooltip collapse cleanly before re-reading and next seeks.
                ClearHover(bar.Root, child);
            }

            double tolerance = duration > 1 ? Math.Max(0.025, 3.0 / duration) : 0.025;
            for (int i = 0; i < 6 && current(); i++)
            {
                await Task.Delay(145).ConfigureAwait(false);
                var actual = Read(key, title);
                if (actual == null || actual.Root != bar.Root || !current()) continue;
                _last = actual;
                if (PlaybackTimeline.Confirmed(bar.Fraction, actual.Fraction, fraction, tolerance)) return true;
            }
            LastFailure = "网易云未确认进度跳转，请重试";
            return false;
        }
    }
}
