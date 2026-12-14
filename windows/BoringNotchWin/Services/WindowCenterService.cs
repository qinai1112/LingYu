using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using BoringNotchWin.Interop;
using BoringNotchWin.Views;

namespace BoringNotchWin.Services
{
    internal sealed record WindowCandidate(
        IntPtr Hwnd,
        string Title,
        string ProcessName,
        Win32Native.RECT BoundsPx,
        IntPtr Monitor,
        bool IsTopmost)
    {
        public string DisplayLabel =>
            !string.IsNullOrWhiteSpace(ProcessName) && !string.IsNullOrWhiteSpace(Title)
                ? $"{ProcessName} — {Title}"
                : (!string.IsNullOrWhiteSpace(Title) ? Title : ProcessName);
    }

    /// <summary>
    /// Click-to-Center Any Window service (1:1 macOS WindowCenterManager, zero global hooks, 100% anti-cheat safe):
    /// - Shows a transparent topmost picker overlay across the virtual screen
    /// - Highlights hovered windows via Z-order EnumWindows + DWMWA_EXTENDED_FRAME_BOUNDS
    /// - Left-click centers the window on its current monitor's visible work area (avoiding taskbar, auto-restoring maximized)
    /// - Shift+Left-click resizes to a comfortable 75% x 78% of work area and centers
    /// </summary>
    public sealed class WindowCenterService
    {

        private static readonly HashSet<string> ExcludedClasses = new(StringComparer.Ordinal)
        {
            "Progman",
            "WorkerW",
            "Shell_TrayWnd",
            "Shell_SecondaryTrayWnd",
            "Windows.UI.Core.CoreWindow",
            "MultitaskingViewFrame",
            "NotifyIconOverflowWindow",
            "TaskListThumbnailWnd",
            "ForegroundStaging",
            "Shell_InputSwitchTopLevelWindow"
        };

        public static WindowCenterService Shared { get; } = new WindowCenterService();

        private WindowCenterOverlayWindow? _overlay;
        private readonly HashSet<IntPtr> _pinnedHwnds = new();

        public bool IsPicking => _overlay != null;
        public int PinnedWindowCount
        {
            get
            {
                PrunePinnedHwnds();
                return _pinnedHwnds.Count;
            }
        }
        public event Action<string>? StatusToast;

        private WindowCenterService() { }

        public void StartPicker(bool startInPinMode = false)
        {
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (_overlay != null)
                {
                    CancelPicker();
                    return;
                }

                try
                {
                    var win = new WindowCenterOverlayWindow(startInPinMode);
                    _overlay = win;
                    win.Closed += (_, _) =>
                    {
                        if (ReferenceEquals(_overlay, win))
                        {
                            _overlay = null;
                        }
                    };
                    win.Show();
                    win.Activate();
                }
                catch
                {
                    _overlay = null;
                }
            });
        }

        public void CancelPicker()
        {
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                try { _overlay?.Close(); } catch { }
                _overlay = null;
            });
        }

        internal List<WindowCandidate> EnumerateTopLevelWindows(IntPtr excludeHwnd)
        {
            var result = new List<WindowCandidate>();
            uint ownPid = (uint)Environment.ProcessId;
            var pidNames = new Dictionary<uint, string>();

            Win32Native.EnumWindows((hwnd, _) =>
            {
                if (hwnd == IntPtr.Zero || hwnd == excludeHwnd) return true;
                if (!Win32Native.IsWindowVisible(hwnd) || Win32Native.IsIconic(hwnd)) return true;
                if (Win32Native.IsWindowCloaked(hwnd)) return true;

                Win32Native.GetWindowThreadProcessId(hwnd, out uint pid);
                if (pid == 0 || pid == ownPid) return true;

                long style = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_STYLE);
                if ((style & Win32Native.WS_CHILD) != 0) return true;

                long exStyle = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE);
                bool isTool = (exStyle & Win32Native.WS_EX_TOOLWINDOW) != 0;
                bool isApp = (exStyle & Win32Native.WS_EX_APPWINDOW) != 0;
                if (isTool && !isApp) return true;
                if ((exStyle & Win32Native.WS_EX_NOACTIVATE) != 0 && !isApp) return true;

                var clsBuf = new StringBuilder(128);
                Win32Native.GetClassName(hwnd, clsBuf, clsBuf.Capacity);
                string cls = clsBuf.ToString();
                if (ExcludedClasses.Contains(cls)) return true;

                var bounds = Win32Native.GetVisibleWindowBounds(hwnd);
                if (bounds.Width < 50 || bounds.Height < 36) return true;

                int titleLen = Win32Native.GetWindowTextLength(hwnd);
                string title = "";
                if (titleLen > 0)
                {
                    var tb = new StringBuilder(Math.Min(titleLen + 1, 256));
                    Win32Native.GetWindowText(hwnd, tb, tb.Capacity);
                    title = tb.ToString().Trim();
                }

                if (!pidNames.TryGetValue(pid, out string procName))
                {
                    procName = ResolveFriendlyProcessName(pid);
                    pidNames[pid] = procName;
                }

                if (string.IsNullOrWhiteSpace(title) && string.IsNullOrWhiteSpace(procName))
                    return true;

                bool isTopmost = (exStyle & Win32Native.WS_EX_TOPMOST) != 0;
                IntPtr mon = Win32Native.MonitorFromWindow(hwnd, Win32Native.MONITOR_DEFAULTTONEAREST);
                result.Add(new WindowCandidate(hwnd, title, procName, bounds, mon, isTopmost));
                return true;
            }, IntPtr.Zero);

            return result;
        }

        internal static WindowCandidate? HitTestAtPhysicalPoint(IReadOnlyList<WindowCandidate> windows, int pxX, int pxY)
        {
            foreach (var w in windows)
            {
                var b = w.BoundsPx;
                if (pxX >= b.Left && pxX <= b.Right && pxY >= b.Top && pxY <= b.Bottom)
                {
                    return w;
                }
            }
            return null;
        }

        internal bool CenterWindow(WindowCandidate candidate, bool resizeComfortable)
        {
            if (!Win32Native.IsWindow(candidate.Hwnd)) return false;

            try
            {
                // Auto-restore maximized windows so centering / resizing actually moves the frame
                if (Win32Native.IsZoomed(candidate.Hwnd))
                {
                    Win32Native.ShowWindow(candidate.Hwnd, Win32Native.SW_RESTORE);
                }

                IntPtr monitor = Win32Native.MonitorFromWindow(candidate.Hwnd, Win32Native.MONITOR_DEFAULTTONEAREST);
                var mi = new Win32Native.MONITORINFO { cbSize = Marshal.SizeOf<Win32Native.MONITORINFO>() };
                if (!Win32Native.GetMonitorInfo(monitor, ref mi))
                    return false;

                var work = mi.rcWork;
                if (work.Width <= 0 || work.Height <= 0)
                    return false;

                if (!Win32Native.GetWindowRect(candidate.Hwnd, out var outerRect))
                    return false;
                var visRect = Win32Native.GetVisibleWindowBounds(candidate.Hwnd);

                // Account for Windows 10/11 invisible DWM resize shadow borders so visual centering is pixel-perfect
                int padLeft = Math.Clamp(visRect.Left - outerRect.Left, -32, 32);
                int padTop = Math.Clamp(visRect.Top - outerRect.Top, -32, 32);
                int padRight = Math.Clamp(outerRect.Right - visRect.Right, -32, 32);
                int padBottom = Math.Clamp(outerRect.Bottom - visRect.Bottom, -32, 32);

                int targetVisW;
                int targetVisH;
                if (resizeComfortable)
                {
                    targetVisW = Math.Clamp((int)Math.Round(work.Width * 0.75), 480, work.Width);
                    targetVisH = Math.Clamp((int)Math.Round(work.Height * 0.78), 360, work.Height);
                }
                else
                {
                    targetVisW = Math.Min(Math.Max(100, visRect.Width), work.Width);
                    targetVisH = Math.Min(Math.Max(80, visRect.Height), work.Height);
                }

                int desiredVisX = work.Left + (work.Width - targetVisW) / 2;
                int desiredVisY = work.Top + (work.Height - targetVisH) / 2;

                int finalX = desiredVisX - padLeft;
                int finalY = desiredVisY - padTop;
                int finalW = targetVisW + padLeft + padRight;
                int finalH = targetVisH + padTop + padBottom;

                bool sizeChanged = resizeComfortable || targetVisW != visRect.Width || targetVisH != visRect.Height;
                uint flags = Win32Native.SWP_NOZORDER | (sizeChanged ? 0u : Win32Native.SWP_NOSIZE);

                bool ok = Win32Native.SetWindowPos(candidate.Hwnd, IntPtr.Zero, finalX, finalY, finalW, finalH, flags);
                if (!ok)
                {
                    StatusToast?.Invoke("无法移动该窗口（可能是管理员权限窗口）");
                    return false;
                }

                Win32Native.SetForegroundWindow(candidate.Hwnd);

                string shortName = FormatShortName(candidate);
                StatusToast?.Invoke(resizeComfortable
                    ? $"已调适大小并居中「{shortName}」"
                    : $"已将「{shortName}」居中");
                return true;
            }
            catch
            {
                return false;
            }
        }

        public bool IsWindowTopmost(IntPtr hwnd)
        {
            if (hwnd == IntPtr.Zero || !Win32Native.IsWindow(hwnd)) return false;
            long exStyle = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE);
            return (exStyle & Win32Native.WS_EX_TOPMOST) != 0;
        }

        internal bool ToggleWindowTopmost(WindowCandidate candidate)
        {
            if (candidate.Hwnd == IntPtr.Zero || !Win32Native.IsWindow(candidate.Hwnd)) return false;
            try
            {
                bool wasTopmost = IsWindowTopmost(candidate.Hwnd);
                IntPtr insertAfter = wasTopmost ? Win32Native.HWND_NOTOPMOST : Win32Native.HWND_TOPMOST;
                Win32Native.SetWindowPos(
                    candidate.Hwnd,
                    insertAfter,
                    0, 0, 0, 0,
                    Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOACTIVATE);

                bool nowTopmost = IsWindowTopmost(candidate.Hwnd);
                if (nowTopmost == wasTopmost)
                {
                    StatusToast?.Invoke("无法置顶该窗口（可能是管理员权限窗口）");
                    return false;
                }

                if (nowTopmost)
                {
                    _pinnedHwnds.Add(candidate.Hwnd);
                    Win32Native.SetForegroundWindow(candidate.Hwnd);
                }
                else
                {
                    _pinnedHwnds.Remove(candidate.Hwnd);
                }

                string shortName = FormatShortName(candidate);
                StatusToast?.Invoke(nowTopmost
                    ? $"📌 已置顶「{shortName}」"
                    : $"已取消置顶「{shortName}」");
                return true;
            }
            catch
            {
                return false;
            }
        }

        public bool ToggleForegroundWindowTopmost()
        {
            try
            {
                IntPtr fg = Win32Native.GetForegroundWindow();
                if (fg == IntPtr.Zero) return false;
                IntPtr root = Win32Native.GetAncestor(fg, Win32Native.GA_ROOT);
                if (root != IntPtr.Zero) fg = root;

                if (!Win32Native.IsWindow(fg) || !Win32Native.IsWindowVisible(fg)) return false;
                Win32Native.GetWindowThreadProcessId(fg, out uint pid);
                if (pid == 0 || pid == (uint)Environment.ProcessId)
                {
                    StatusToast?.Invoke("请先点击要置顶的目标应用窗口");
                    return false;
                }

                var clsBuf = new StringBuilder(128);
                Win32Native.GetClassName(fg, clsBuf, clsBuf.Capacity);
                if (ExcludedClasses.Contains(clsBuf.ToString()))
                {
                    StatusToast?.Invoke("桌面和任务栏不支持置顶");
                    return false;
                }

                int titleLen = Win32Native.GetWindowTextLength(fg);
                string title = "";
                if (titleLen > 0)
                {
                    var tb = new StringBuilder(Math.Min(titleLen + 1, 256));
                    Win32Native.GetWindowText(fg, tb, tb.Capacity);
                    title = tb.ToString().Trim();
                }

                string procName = ResolveFriendlyProcessName(pid);
                var bounds = Win32Native.GetVisibleWindowBounds(fg);
                IntPtr mon = Win32Native.MonitorFromWindow(fg, Win32Native.MONITOR_DEFAULTTONEAREST);
                var candidate = new WindowCandidate(fg, title, procName, bounds, mon, IsWindowTopmost(fg));
                return ToggleWindowTopmost(candidate);
            }
            catch
            {
                return false;
            }
        }

        public int UnpinAllTopmostWindows()
        {
            PrunePinnedHwnds();
            int count = 0;
            foreach (var hwnd in new List<IntPtr>(_pinnedHwnds))
            {
                try
                {
                    if (Win32Native.IsWindow(hwnd) && IsWindowTopmost(hwnd))
                    {
                        Win32Native.SetWindowPos(
                            hwnd,
                            Win32Native.HWND_NOTOPMOST,
                            0, 0, 0, 0,
                            Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOACTIVATE);
                        if (!IsWindowTopmost(hwnd))
                        {
                            count++;
                        }
                    }
                }
                catch { }
            }
            _pinnedHwnds.Clear();
            StatusToast?.Invoke(count > 0 ? $"已取消 {count} 个窗口置顶" : "当前没有由灵屿置顶的窗口");
            return count;
        }

        private void PrunePinnedHwnds()
        {
            _pinnedHwnds.RemoveWhere(h => !Win32Native.IsWindow(h) || !IsWindowTopmost(h));
        }

        private static string FormatShortName(WindowCandidate candidate)
        {
            string shortName = !string.IsNullOrWhiteSpace(candidate.ProcessName)
                ? candidate.ProcessName
                : candidate.Title;
            if (string.IsNullOrWhiteSpace(shortName)) shortName = "窗口";
            if (shortName.Length > 18) shortName = shortName.Substring(0, 18) + "…";
            return shortName;
        }

        private static string ResolveFriendlyProcessName(uint pid)
        {
            try
            {
                using var proc = Process.GetProcessById((int)pid);
                return proc.ProcessName ?? "";
            }
            catch
            {
                return "";
            }
        }
    }
}
