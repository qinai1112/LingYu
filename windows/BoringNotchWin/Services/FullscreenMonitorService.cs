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
            // 1. Fast Shell check (D3D exclusive fullscreen / presentation mode)
            if (Win32Native.SHQueryUserNotificationState(out var state) == 0)
            {
                if (state == Win32Native.QUERY_USER_NOTIFICATION_STATE.QUNS_RUNNING_D3D_FULL_SCREEN ||
                    state == Win32Native.QUERY_USER_NOTIFICATION_STATE.QUNS_PRESENTATION_MODE)
                {
                    return true;
                }
            }

            // 2. Borderless fullscreen game / fullscreen browser video check
            IntPtr fg = Win32Native.GetForegroundWindow();
            if (fg == IntPtr.Zero || fg == notchHwnd)
                return false;

            Win32Native.GetWindowThreadProcessId(fg, out uint pid);
            if (pid == _ownProcessId)
                return false;

            var classBuilder = new StringBuilder(128);
            Win32Native.GetClassName(fg, classBuilder, classBuilder.Capacity);
            string cls = classBuilder.ToString();
            if (cls == "Progman" || cls == "WorkerW" || cls == "Shell_TrayWnd" ||
                cls == "Shell_SecondaryTrayWnd" || cls == "Windows.UI.Core.CoreWindow")
            {
                return false;
            }

            if (!Win32Native.GetWindowRect(fg, out var winRect))
                return false;

            IntPtr fgMonitor = Win32Native.MonitorFromWindow(fg, Win32Native.MONITOR_DEFAULTTONEAREST);
            IntPtr primaryMonitor = Win32Native.MonitorFromPoint(new Win32Native.POINT { X = 0, Y = 0 }, Win32Native.MONITOR_DEFAULTTOPRIMARY);
            if (fgMonitor != primaryMonitor)
                return false;

            var mi = new Win32Native.MONITORINFO { cbSize = Marshal.SizeOf<Win32Native.MONITORINFO>() };
            if (!Win32Native.GetMonitorInfo(primaryMonitor, ref mi))
                return false;

            // Window covers the entire monitor (including taskbar area)
            bool coversFull =
                winRect.Left <= mi.rcMonitor.Left + 2 &&
                winRect.Top <= mi.rcMonitor.Top + 2 &&
                winRect.Right >= mi.rcMonitor.Right - 2 &&
                winRect.Bottom >= mi.rcMonitor.Bottom - 2;

            return coversFull;
        }
    }
}
