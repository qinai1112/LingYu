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
        IntPtr Monitor)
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
        public static WindowCenterService Shared { get; } = new WindowCenterService();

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

        private WindowCenterOverlayWindow? _overlay;

        public bool IsPicking => _overlay != null;
        public event Action<string>? StatusToast;

        private WindowCenterService() { }

        public void StartPicker()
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
                    var win = new WindowCenterOverlayWindow();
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

                IntPtr mon = Win32Native.MonitorFromWindow(hwnd, Win32Native.MONITOR_DEFAULTTONEAREST);
                result.Add(new WindowCandidate(hwnd, title, procName, bounds, mon));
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

                string shortName = !string.IsNullOrWhiteSpace(candidate.ProcessName)
                    ? candidate.ProcessName
                    : candidate.Title;
                if (shortName.Length > 18) shortName = shortName.Substring(0, 18) + "…";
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
