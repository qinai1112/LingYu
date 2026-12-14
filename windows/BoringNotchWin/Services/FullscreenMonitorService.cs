using System;
using System.Runtime.InteropServices;
using System.Text;
using BoringNotchWin.Interop;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Detects fullscreen games, borderless fullscreen games, and fullscreen videos
    /// without injecting any DLLs or hooks (100% anti-cheat safe).
    /// </summary>
    public sealed class FullscreenMonitorService
    {
        private readonly uint _ownProcessId;

        public FullscreenMonitorService()
        {
            _ownProcessId = (uint)Environment.ProcessId;
        }

        public bool IsFullscreenAppActiveOnPrimaryMonitor(IntPtr notchHwnd)
        {
            IntPtr primaryMonitor = Win32Native.MonitorFromPoint(
                new Win32Native.POINT { X = 0, Y = 0 },
                Win32Native.MONITOR_DEFAULTTOPRIMARY);
            return IsFullscreenAppActiveOnMonitor(notchHwnd, primaryMonitor);
        }

        public bool IsFullscreenAppActiveOnMonitor(IntPtr notchHwnd, IntPtr targetMonitor)
        {
            if (targetMonitor == IntPtr.Zero)
            {
                targetMonitor = Win32Native.MonitorFromPoint(
                    new Win32Native.POINT { X = 0, Y = 0 },
                    Win32Native.MONITOR_DEFAULTTOPRIMARY);
            }

            var mi = new Win32Native.MONITORINFO { cbSize = Marshal.SizeOf<Win32Native.MONITORINFO>() };
            if (!Win32Native.GetMonitorInfo(targetMonitor, ref mi))
                return false;

            // 1. Check foreground window first (fast path)
            IntPtr fg = Win32Native.GetForegroundWindow();
            bool fgOnTarget = fg != IntPtr.Zero &&
                Win32Native.MonitorFromWindow(fg, Win32Native.MONITOR_DEFAULTTONEAREST) == targetMonitor;

            // Fast Shell check (D3D exclusive fullscreen / presentation mode) — scoped to target monitor
            if (fgOnTarget && Win32Native.SHQueryUserNotificationState(out var state) == 0)
            {
                if (state == Win32Native.QUERY_USER_NOTIFICATION_STATE.QUNS_RUNNING_D3D_FULL_SCREEN ||
                    state == Win32Native.QUERY_USER_NOTIFICATION_STATE.QUNS_PRESENTATION_MODE)
                {
                    return true;
                }
            }

            if (fgOnTarget && IsWindowTrueFullscreenOnMonitor(fg, notchHwnd, targetMonitor, mi.rcMonitor))
            {
                return true;
            }

            // 2. Multi-monitor scenario: user alt-tabbed to another monitor while a borderless fullscreen
            //    game/video remains topmost visible on the target monitor. Check top visible non-own window on target!
            if (!fgOnTarget)
            {
                bool foundFullscreenOnTarget = false;
                int inspectedOnTarget = 0;
                Win32Native.EnumWindows((hwnd, _) =>
                {
                    try
                    {
                        if (hwnd == notchHwnd || !Win32Native.IsWindowVisible(hwnd) || Win32Native.IsIconic(hwnd))
                            return true;
                        if (Win32Native.IsWindowCloaked(hwnd))
                            return true;

                        Win32Native.GetWindowThreadProcessId(hwnd, out uint pid);
                        if (pid == _ownProcessId) return true;

                        long exStyle = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE);
                        if ((exStyle & Win32Native.WS_EX_TOOLWINDOW) != 0) return true;

                        IntPtr mon = Win32Native.MonitorFromWindow(hwnd, Win32Native.MONITOR_DEFAULTTONEAREST);
                        if (mon != targetMonitor) return true;

                        if (IsShellOrDesktopClass(hwnd)) return true;

                        inspectedOnTarget++;
                        if (IsWindowTrueFullscreenOnMonitor(hwnd, notchHwnd, targetMonitor, mi.rcMonitor))
                        {
                            foundFullscreenOnTarget = true;
                            return false;
                        }
                        // Only inspect the topmost 2 real app windows on target monitor
                        return inspectedOnTarget < 2;
                    }
                    catch
                    {
                        return true;
                    }
                }, IntPtr.Zero);

                if (foundFullscreenOnTarget) return true;
            }

            return false;
        }

        private bool IsShellOrDesktopClass(IntPtr hwnd)
        {
            var classBuilder = new StringBuilder(128);
            Win32Native.GetClassName(hwnd, classBuilder, classBuilder.Capacity);
            string cls = classBuilder.ToString();
            return cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" ||
                   cls == "Shell_SecondaryTrayWnd" || cls == "Windows.UI.Core.CoreWindow" ||
                   cls == "ApplicationFrameWindow" && Win32Native.IsWindowCloaked(hwnd);
        }

        private bool IsWindowTrueFullscreenOnMonitor(IntPtr hwnd, IntPtr notchHwnd, IntPtr primaryMonitor, Win32Native.RECT monitorRect)
        {
            if (hwnd == IntPtr.Zero || hwnd == notchHwnd) return false;
            if (!Win32Native.IsWindowVisible(hwnd) || Win32Native.IsIconic(hwnd) || Win32Native.IsWindowCloaked(hwnd))
                return false;

            Win32Native.GetWindowThreadProcessId(hwnd, out uint pid);
            if (pid == _ownProcessId) return false;

            if (IsShellOrDesktopClass(hwnd)) return false;

            if (Win32Native.MonitorFromWindow(hwnd, Win32Native.MONITOR_DEFAULTTONEAREST) != primaryMonitor)
                return false;

            // Distinguish regular maximized windows (under auto-hide taskbar) from true borderless fullscreen:
            // True fullscreen windows have NO WS_CAPTION (or are borderless Chrome/UWP/D3D covering exact monitor bounds).
            long style = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_STYLE);
            bool hasCaption = (style & Win32Native.WS_CAPTION) == Win32Native.WS_CAPTION;
            bool hasThickFrame = (style & Win32Native.WS_THICKFRAME) != 0;
            if (Win32Native.IsZoomed(hwnd) && hasCaption && hasThickFrame)
            {
                // Regular maximized desktop app (Word/VS Code/Explorer) with title bar & resize frame — NOT fullscreen!
                return false;
            }

            var bounds = Win32Native.GetVisibleWindowBounds(hwnd);
            if (bounds.Width <= 0 || bounds.Height <= 0) return false;

            bool coversFull =
                bounds.Left <= monitorRect.Left + 2 &&
                bounds.Top <= monitorRect.Top + 2 &&
                bounds.Right >= monitorRect.Right - 2 &&
                bounds.Bottom >= monitorRect.Bottom - 2;

            return coversFull;
        }
    }
}
