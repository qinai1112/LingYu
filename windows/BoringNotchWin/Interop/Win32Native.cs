using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace BoringNotchWin.Interop
{
    internal static class Win32Native
    {
        public const int GWL_STYLE = -16;
        public const int GWL_EXSTYLE = -20;
        public const long WS_CAPTION = 0x00C00000L;
        public const long WS_THICKFRAME = 0x00040000L;
        public const long WS_CHILD = 0x40000000L;
        public const int WS_EX_TRANSPARENT = 0x00000020;
        public const int WS_EX_TOOLWINDOW = 0x00000080;
        public const int WS_EX_TOPMOST = 0x00000008;
        public const int WS_EX_NOACTIVATE = 0x08000000;
        public const int WS_EX_LAYERED = 0x00080000;
        public const int WS_EX_APPWINDOW = 0x00040000;

        public const int SM_CXSCREEN = 0;
        public const int SM_CYSCREEN = 1;
        public const int SM_XVIRTUALSCREEN = 76;
        public const int SM_YVIRTUALSCREEN = 77;
        public const int SM_CXVIRTUALSCREEN = 78;
        public const int SM_CYVIRTUALSCREEN = 79;

        public const uint GA_ROOT = 2;
        public const uint GA_ROOTOWNER = 3;
        public const int SW_RESTORE = 9;
        public const uint SWP_NOSIZE = 0x0001;
        public const uint SWP_NOMOVE = 0x0002;
        public const uint SWP_NOZORDER = 0x0004;
        public const uint SWP_NOACTIVATE = 0x0010;
        public const uint SWP_FRAMECHANGED = 0x0020;
        public const uint WM_MOUSEWHEEL = 0x020A;
        public static readonly IntPtr HWND_TOPMOST = new IntPtr(-1);
        public static readonly IntPtr HWND_NOTOPMOST = new IntPtr(-2);
        public const int DWMWA_EXTENDED_FRAME_BOUNDS = 9;
        public const int DWMWA_CLOAKED = 14;

        public const int VK_LBUTTON = 0x01;
        public const int VK_RBUTTON = 0x02;

        public const int WM_CLIPBOARDUPDATE = 0x031D;
        public const int WM_MOUSEACTIVATE = 0x0021;
        public const int WM_HOTKEY = 0x0312;
        public const int MA_ACTIVATE = 1;
        public const int MA_NOACTIVATE = 3;

        public const uint MOD_ALT = 0x0001;
        public const uint MOD_CONTROL = 0x0002;
        public const uint MOD_SHIFT = 0x0004;
        public const uint MOD_WIN = 0x0008;
        public const uint MOD_NOREPEAT = 0x4000;

        public const byte VK_CONTROL = 0x11;
        public const byte VK_MENU = 0x12;
        public const byte VK_SHIFT = 0x10;
        public const byte VK_C = 0x43;

        public const uint WDA_NONE = 0x00000000;
        public const uint WDA_EXCLUDEFROMCAPTURE = 0x00000011;

        public const uint MONITOR_DEFAULTTOPRIMARY = 0x00000001;
        public const uint MONITOR_DEFAULTTONEAREST = 0x00000002;
        public const uint MONITORINFOF_PRIMARY = 0x00000001;

        public const uint ES_CONTINUOUS = 0x80000000;
        public const uint ES_SYSTEM_REQUIRED = 0x00000001;
        public const uint ES_DISPLAY_REQUIRED = 0x00000002;

        public const byte VK_MEDIA_NEXT_TRACK = 0xB0;
        public const byte VK_MEDIA_PREV_TRACK = 0xB1;
        public const byte VK_MEDIA_PLAY_PAUSE = 0xB3;
        public const uint KEYEVENTF_EXTENDEDKEY = 0x0001;
        public const uint KEYEVENTF_KEYUP = 0x0002;

        public const uint SHGFI_ICON = 0x000000100;
        public const uint SHGFI_LARGEICON = 0x000000000;
        public const uint SHGFI_SMALLICON = 0x000000001;
        public const uint SHGFI_USEFILEATTRIBUTES = 0x000000010;
        public const uint FILE_ATTRIBUTE_NORMAL = 0x00000080;
        private const uint LCMAP_SIMPLIFIED_CHINESE = 0x02000000;

        [StructLayout(LayoutKind.Sequential)]
        public struct RECT
        {
            public int Left;
            public int Top;
            public int Right;
            public int Bottom;
            public int Width => Right - Left;
            public int Height => Bottom - Top;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct POINT
        {
            public int X;
            public int Y;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
        public struct MONITORINFO
        {
            public int cbSize;
            public RECT rcMonitor;
            public RECT rcWork;
            public uint dwFlags;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Auto)]
        public struct MONITORINFOEX
        {
            public int cbSize;
            public RECT rcMonitor;
            public RECT rcWork;
            public uint dwFlags;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)]
            public string szDevice;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct FILETIME
        {
            public uint dwLowDateTime;
            public uint dwHighDateTime;
            public ulong ToUInt64() => ((ulong)dwHighDateTime << 32) | dwLowDateTime;
        }

        [StructLayout(LayoutKind.Sequential)]
        public struct MEMORYSTATUSEX
        {
            public uint dwLength;
            public uint dwMemoryLoad;
            public ulong ullTotalPhys;
            public ulong ullAvailPhys;
            public ulong ullTotalPageFile;
            public ulong ullAvailPageFile;
            public ulong ullTotalVirtual;
            public ulong ullAvailVirtual;
            public ulong ullAvailExtendedVirtual;
        }

        public readonly record struct MonitorDescriptor(
            IntPtr Handle,
            string DeviceName,
            string FriendlyName,
            RECT MonitorRect,
            bool IsPrimary,
            uint DpiX);

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct PHYSICAL_MONITOR
        {
            public IntPtr hPhysicalMonitor;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
            public string szPhysicalMonitorDescription;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        public struct SHFILEINFO
        {
            public IntPtr hIcon;
            public int iIcon;
            public uint dwAttributes;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 260)]
            public string szDisplayName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 80)]
            public string szTypeName;
        }

        public enum QUERY_USER_NOTIFICATION_STATE
        {
            QUNS_NOT_PRESENT = 1,
            QUNS_BUSY = 2,
            QUNS_RUNNING_D3D_FULL_SCREEN = 3,
            QUNS_PRESENTATION_MODE = 4,
            QUNS_ACCEPTS_NOTIFICATIONS = 5,
            QUNS_QUIET_TIME = 6,
            QUNS_APP = 7
        }

        [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW", SetLastError = true)]
        private static extern IntPtr GetWindowLongPtr64(IntPtr hWnd, int nIndex);

        [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW", SetLastError = true)]
        private static extern IntPtr SetWindowLongPtr64(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

        [DllImport("user32.dll", EntryPoint = "GetWindowLongW", SetLastError = true)]
        private static extern int GetWindowLong32(IntPtr hWnd, int nIndex);

        [DllImport("user32.dll", EntryPoint = "SetWindowLongW", SetLastError = true)]
        private static extern int SetWindowLong32(IntPtr hWnd, int nIndex, int dwNewLong);

        public static long GetWindowLongPtr(IntPtr hWnd, int nIndex) =>
            IntPtr.Size == 8 ? GetWindowLongPtr64(hWnd, nIndex).ToInt64() : GetWindowLong32(hWnd, nIndex);

        public static long SetWindowLongPtr(IntPtr hWnd, int nIndex, long dwNewLong) =>
            IntPtr.Size == 8
                ? SetWindowLongPtr64(hWnd, nIndex, new IntPtr(dwNewLong)).ToInt64()
                : SetWindowLong32(hWnd, nIndex, (int)dwNewLong);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);

        [DllImport("user32.dll")]
        public static extern IntPtr GetForegroundWindow();

        [DllImport("user32.dll")]
        public static extern bool SetForegroundWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

        [DllImport("user32.dll")]
        public static extern bool GetCursorPos(out POINT lpPoint);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern int GetClassName(IntPtr hWnd, StringBuilder lpClassName, int nMaxCount);

        [DllImport("user32.dll")]
        public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint lpdwProcessId);

        [DllImport("user32.dll")]
        public static extern IntPtr MonitorFromWindow(IntPtr hwnd, uint dwFlags);

        [DllImport("user32.dll")]
        public static extern IntPtr MonitorFromPoint(POINT pt, uint dwFlags);

        [DllImport("user32.dll", CharSet = CharSet.Auto)]
        public static extern bool GetMonitorInfo(IntPtr hMonitor, ref MONITORINFO lpmi);

        [DllImport("user32.dll", EntryPoint = "GetMonitorInfoW", CharSet = CharSet.Unicode)]
        public static extern bool GetMonitorInfoEx(IntPtr hMonitor, ref MONITORINFOEX lpmi);

        [DllImport("shcore.dll")]
        private static extern int GetDpiForMonitor(IntPtr hmonitor, int dpiType, out uint dpiX, out uint dpiY);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GetSystemTimes(out FILETIME lpIdleTime, out FILETIME lpKernelTime, out FILETIME lpUserTime);

        [DllImport("kernel32.dll", SetLastError = true)]
        public static extern bool GlobalMemoryStatusEx(ref MEMORYSTATUSEX lpBuffer);

        public static uint SafeGetMonitorDpiX(IntPtr hMonitor)
        {
            try
            {
                if (hMonitor != IntPtr.Zero && GetDpiForMonitor(hMonitor, 0, out uint dpiX, out _) == 0 && dpiX >= 72 && dpiX <= 480)
                    return dpiX;
            }
            catch { }
            return 96;
        }

        public static List<MonitorDescriptor> GetMonitorDescriptors()
        {
            var list = new List<MonitorDescriptor>();
            try
            {
                int idx = 0;
                EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr hMon, IntPtr _, ref RECT _, IntPtr _) =>
                {
                    try
                    {
                        var mi = new MONITORINFOEX { cbSize = Marshal.SizeOf<MONITORINFOEX>() };
                        if (GetMonitorInfoEx(hMon, ref mi))
                        {
                            idx++;
                            bool isPrimary = (mi.dwFlags & MONITORINFOF_PRIMARY) != 0;
                            uint dpiX = SafeGetMonitorDpiX(hMon);
                            int pct = (int)Math.Round(dpiX * 100.0 / 96.0);
                            string label = isPrimary
                                ? $"主显示器 ({mi.rcMonitor.Width}×{mi.rcMonitor.Height} · {pct}%)"
                                : $"副显示器 {idx} ({mi.rcMonitor.Width}×{mi.rcMonitor.Height} · {pct}%)";
                            list.Add(new MonitorDescriptor(hMon, mi.szDevice ?? $"DISPLAY{idx}", label, mi.rcMonitor, isPrimary, dpiX));
                        }
                    }
                    catch { }
                    return true;
                }, IntPtr.Zero);
            }
            catch { }

            list.Sort((a, b) => b.IsPrimary.CompareTo(a.IsPrimary));
            return list;
        }

        public delegate bool MonitorEnumProc(IntPtr hMonitor, IntPtr hdcMonitor, ref RECT lprcMonitor, IntPtr dwData);

        [DllImport("user32.dll")]
        public static extern bool EnumDisplayMonitors(IntPtr hdc, IntPtr lprcClip, MonitorEnumProc lpfnEnum, IntPtr dwData);

        public static List<IntPtr> GetActiveMonitorsPrimaryFirst()
        {
            var primary = new List<IntPtr>();
            var others = new List<IntPtr>();
            try
            {
                EnumDisplayMonitors(IntPtr.Zero, IntPtr.Zero, (IntPtr hMon, IntPtr _, ref RECT _, IntPtr _) =>
                {
                    try
                    {
                        if (hMon != IntPtr.Zero)
                        {
                            var mi = new MONITORINFO { cbSize = Marshal.SizeOf<MONITORINFO>() };
                            if (GetMonitorInfo(hMon, ref mi) && (mi.dwFlags & MONITORINFOF_PRIMARY) != 0)
                                primary.Add(hMon);
                            else
                                others.Add(hMon);
                        }
                    }
                    catch { }
                    return true;
                }, IntPtr.Zero);
            }
            catch { }

            var list = new List<IntPtr>(primary.Count + others.Count);
            list.AddRange(primary);
            list.AddRange(others);

            if (list.Count == 0)
            {
                IntPtr fallback = MonitorFromPoint(new POINT { X = 0, Y = 0 }, MONITOR_DEFAULTTOPRIMARY);
                if (fallback != IntPtr.Zero) list.Add(fallback);
            }
            return list;
        }

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool AddClipboardFormatListener(IntPtr hwnd);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool RemoveClipboardFormatListener(IntPtr hwnd);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

        [DllImport("user32.dll")]
        public static extern void keybd_event(byte bVk, byte bScan, uint dwFlags, UIntPtr dwExtraInfo);

        [DllImport("user32.dll")]
        public static extern short GetAsyncKeyState(int vKey);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool DestroyIcon(IntPtr hIcon);

        [DllImport("gdi32.dll", SetLastError = true)]
        public static extern bool DeleteObject(IntPtr hObject);

        [DllImport("user32.dll")]
        public static extern int GetSystemMetrics(int nIndex);

        [DllImport("user32.dll")]
        public static extern uint GetClipboardSequenceNumber();

        public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern bool IsWindow(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool IsWindowVisible(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool IsIconic(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool IsZoomed(IntPtr hWnd);

        [DllImport("user32.dll")]
        public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool SetWindowPos(IntPtr hWnd, IntPtr hWndInsertAfter, int X, int Y, int cx, int cy, uint uFlags);

        [DllImport("user32.dll")]
        public static extern IntPtr GetAncestor(IntPtr hWnd, uint gaFlags);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        public static extern int GetWindowTextLength(IntPtr hWnd);

        [DllImport("dwmapi.dll")]
        public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out RECT pvAttribute, int cbAttribute);

        [DllImport("dwmapi.dll")]
        public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out int pvAttribute, int cbAttribute);

        public static RECT GetVisibleWindowBounds(IntPtr hWnd)
        {
            if (DwmGetWindowAttribute(hWnd, DWMWA_EXTENDED_FRAME_BOUNDS, out RECT dwmRect, Marshal.SizeOf<RECT>()) == 0 &&
                dwmRect.Width > 0 && dwmRect.Height > 0)
            {
                return dwmRect;
            }
            GetWindowRect(hWnd, out RECT rect);
            return rect;
        }

        public static bool IsWindowCloaked(IntPtr hWnd)
        {
            return DwmGetWindowAttribute(hWnd, DWMWA_CLOAKED, out int cloaked, Marshal.SizeOf<int>()) == 0 && cloaked != 0;
        }

        [DllImport("shell32.dll")]
        public static extern int SHQueryUserNotificationState(out QUERY_USER_NOTIFICATION_STATE pquns);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        public static extern IntPtr SHGetFileInfo(string pszPath, uint dwFileAttributes, ref SHFILEINFO psfi, uint cbFileInfo, uint uFlags);

        [DllImport("kernel32.dll")]
        public static extern uint SetThreadExecutionState(uint esFlags);

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern int LCMapStringEx(
            string? lpLocaleName,
            uint dwMapFlags,
            string lpSrcStr,
            int cchSrc,
            StringBuilder? lpDestStr,
            int cchDest,
            IntPtr lpVersionInformation,
            IntPtr lpReserved,
            IntPtr sortHandle);

        public static string ToSimplifiedChinese(string input)
        {
            if (string.IsNullOrEmpty(input)) return input;
            try
            {
                int len = LCMapStringEx("zh-CN", LCMAP_SIMPLIFIED_CHINESE, input, input.Length, null, 0, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
                if (len <= 0) return input;
                var sb = new StringBuilder(len);
                int written = LCMapStringEx("zh-CN", LCMAP_SIMPLIFIED_CHINESE, input, input.Length, sb, len, IntPtr.Zero, IntPtr.Zero, IntPtr.Zero);
                return written > 0 ? sb.ToString() : input;
            }
            catch
            {
                return input;
            }
        }

        [DllImport("dxva2.dll", SetLastError = true)]
        public static extern bool GetNumberOfPhysicalMonitorsFromHMONITOR(IntPtr hMonitor, out uint pdwNumberOfPhysicalMonitors);

        [DllImport("dxva2.dll", SetLastError = true)]
        public static extern bool GetPhysicalMonitorsFromHMONITOR(
            IntPtr hMonitor,
            uint dwPhysicalMonitorArraySize,
            [Out] PHYSICAL_MONITOR[] pPhysicalMonitorArray);

        [DllImport("dxva2.dll", SetLastError = true)]
        public static extern bool DestroyPhysicalMonitors(
            uint dwPhysicalMonitorArraySize,
            [In] PHYSICAL_MONITOR[] pPhysicalMonitorArray);

        [DllImport("dxva2.dll", SetLastError = true)]
        public static extern bool GetVCPFeatureAndVCPFeatureReply(
            IntPtr hMonitor,
            byte bVCPCode,
            out uint pvct,
            out uint pdwCurrentValue,
            out uint pdwMaximumValue);

        [DllImport("dxva2.dll", SetLastError = true)]
        public static extern bool SetVCPFeature(
            IntPtr hMonitor,
            byte bVCPCode,
            uint dwNewValue);

        // DisplayConfig for friendly external monitor model name (e.g. Q27G2SG4B+)
        private const uint QDC_ONLY_ACTIVE_PATHS = 0x00000002;
        private const uint DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME = 2;

        [StructLayout(LayoutKind.Sequential)]
        private struct LUID
        {
            public uint LowPart;
            public int HighPart;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct DISPLAYCONFIG_RATIONAL
        {
            public uint Numerator;
            public uint Denominator;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct DISPLAYCONFIG_PATH_SOURCE_INFO
        {
            public LUID adapterId;
            public uint id;
            public uint modeInfoIdx;
            public uint statusFlags;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct DISPLAYCONFIG_PATH_TARGET_INFO
        {
            public LUID adapterId;
            public uint id;
            public uint modeInfoIdx;
            public uint outputTechnology;
            public uint rotation;
            public uint scaling;
            public DISPLAYCONFIG_RATIONAL refreshRate;
            public uint scanLineOrdering;
            [MarshalAs(UnmanagedType.Bool)]
            public bool targetAvailable;
            public uint statusFlags;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct DISPLAYCONFIG_PATH_INFO
        {
            public DISPLAYCONFIG_PATH_SOURCE_INFO sourceInfo;
            public DISPLAYCONFIG_PATH_TARGET_INFO targetInfo;
            public uint flags;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct DISPLAYCONFIG_MODE_INFO
        {
            public uint infoType;
            public uint id;
            public LUID adapterId;
            // 48-byte union payload
            public ulong Data0;
            public ulong Data1;
            public ulong Data2;
            public ulong Data3;
            public ulong Data4;
            public ulong Data5;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct DISPLAYCONFIG_DEVICE_INFO_HEADER
        {
            public uint type;
            public uint size;
            public LUID adapterId;
            public uint id;
        }

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct DISPLAYCONFIG_TARGET_DEVICE_NAME
        {
            public DISPLAYCONFIG_DEVICE_INFO_HEADER header;
            public uint flags;
            public uint outputTechnology;
            public ushort edidManufactureId;
            public ushort edidProductCodeId;
            public uint connectorInstance;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
            public string monitorFriendlyDeviceName;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
            public string monitorDevicePath;
        }

        [DllImport("user32.dll")]
        private static extern int GetDisplayConfigBufferSizes(
            uint flags,
            out uint numPathArrayElements,
            out uint numModeInfoArrayElements);

        [DllImport("user32.dll")]
        private static extern int QueryDisplayConfig(
            uint flags,
            ref uint numPathArrayElements,
            [Out] DISPLAYCONFIG_PATH_INFO[] pathArray,
            ref uint numModeInfoArrayElements,
            [Out] DISPLAYCONFIG_MODE_INFO[] modeInfoArray,
            IntPtr currentTopologyId);

        [DllImport("user32.dll")]
        private static extern int DisplayConfigGetDeviceInfo(ref DISPLAYCONFIG_TARGET_DEVICE_NAME deviceName);

        public static List<string> GetActiveMonitorFriendlyNames()
        {
            var result = new List<string>();
            try
            {
                if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out uint pathCount, out uint modeCount) != 0)
                    return result;

                var paths = new DISPLAYCONFIG_PATH_INFO[pathCount];
                var modes = new DISPLAYCONFIG_MODE_INFO[modeCount];
                if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref pathCount, paths, ref modeCount, modes, IntPtr.Zero) != 0)
                    return result;

                for (int i = 0; i < pathCount; i++)
                {
                    var nameInfo = new DISPLAYCONFIG_TARGET_DEVICE_NAME
                    {
                        header = new DISPLAYCONFIG_DEVICE_INFO_HEADER
                        {
                            type = DISPLAYCONFIG_DEVICE_INFO_GET_TARGET_NAME,
                            size = (uint)Marshal.SizeOf<DISPLAYCONFIG_TARGET_DEVICE_NAME>(),
                            adapterId = paths[i].targetInfo.adapterId,
                            id = paths[i].targetInfo.id
                        }
                    };
                    if (DisplayConfigGetDeviceInfo(ref nameInfo) == 0 &&
                        !string.IsNullOrWhiteSpace(nameInfo.monitorFriendlyDeviceName))
                    {
                        result.Add(nameInfo.monitorFriendlyDeviceName.Trim());
                    }
                }
            }
            catch
            {
                // Best effort only
            }
            return result;
        }

        public const uint WM_APPCOMMAND = 0x0319;
        public const int APPCOMMAND_MEDIA_NEXTTRACK = 11;
        public const int APPCOMMAND_MEDIA_PREVIOUSTRACK = 12;
        public const int APPCOMMAND_MEDIA_PLAY_PAUSE = 14;
        private const uint INPUT_KEYBOARD = 1;

        [DllImport("user32.dll")]
        private static extern uint MapVirtualKey(uint uCode, uint uMapType);

        [DllImport("user32.dll")]
        private static extern bool EnumChildWindows(IntPtr hwndParent, EnumWindowsProc lpEnumFunc, IntPtr lParam);

        public static void SendMediaKey(byte vk)
        {
            // Send KeyDown -> brief 28ms hold -> KeyUp so Chromium/Electron (NetEase 3.x) never drops 0ms synthetic pairs
            ushort scan = (ushort)MapVirtualKey(vk, 0);
            var down = new SCROLL_INPUT[1];
            down[0] = new SCROLL_INPUT
            {
                type = INPUT_KEYBOARD,
                U = new SCROLL_INPUT_UNION
                {
                    ki = new SCROLL_KEYBDINPUT { wVk = vk, wScan = scan, dwFlags = KEYEVENTF_EXTENDEDKEY }
                }
            };
            var up = new SCROLL_INPUT[1];
            up[0] = new SCROLL_INPUT
            {
                type = INPUT_KEYBOARD,
                U = new SCROLL_INPUT_UNION
                {
                    ki = new SCROLL_KEYBDINPUT { wVk = vk, wScan = scan, dwFlags = KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP }
                }
            };

            uint sentDown = SendInput(1, down, Marshal.SizeOf<SCROLL_INPUT>());
            if (sentDown == 0)
            {
                keybd_event(vk, (byte)scan, KEYEVENTF_EXTENDEDKEY, UIntPtr.Zero);
                System.Threading.Thread.Sleep(28);
                keybd_event(vk, (byte)scan, KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP, UIntPtr.Zero);
                return;
            }
            System.Threading.Thread.Sleep(28);
            if (SendInput(1, up, Marshal.SizeOf<SCROLL_INPUT>()) == 0)
            {
                keybd_event(vk, (byte)scan, KEYEVENTF_EXTENDEDKEY | KEYEVENTF_KEYUP, UIntPtr.Zero);
            }
        }

        /// <summary>
        /// Dispatches Ctrl+Alt+&lt;vk&gt; (NetEase Cloud Music's built-in default global shortcuts:
        /// Ctrl+Alt+P = Play/Pause, Ctrl+Alt+Right = Next, Ctrl+Alt+Left = Prev) as a verified last resort.
        /// </summary>
        public static void SendCtrlAltHotkey(byte vk)
        {
            const byte VK_LCONTROL = 0xA2;
            const byte VK_LMENU = 0xA4;
            bool isExt = vk == 0x25 || vk == 0x27; // VK_LEFT / VK_RIGHT
            uint extFlag = isExt ? KEYEVENTF_EXTENDEDKEY : 0;
            keybd_event(VK_LCONTROL, 0, 0, UIntPtr.Zero);
            keybd_event(VK_LMENU, 0, 0, UIntPtr.Zero);
            System.Threading.Thread.Sleep(12);
            keybd_event(vk, 0, extFlag, UIntPtr.Zero);
            System.Threading.Thread.Sleep(30);
            keybd_event(vk, 0, extFlag | KEYEVENTF_KEYUP, UIntPtr.Zero);
            System.Threading.Thread.Sleep(10);
            keybd_event(VK_LMENU, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
            keybd_event(VK_LCONTROL, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
        }

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr FindWindowW(string? lpClassName, string? lpWindowName);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern int GetClassNameW(IntPtr hWnd, System.Text.StringBuilder lpClassName, int nMaxCount);

        [DllImport("user32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr SendMessageTimeoutW(
            IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam,
            uint fuFlags, uint uTimeout, out IntPtr lpdwResult);

        /// <summary>
        /// Dispatches WM_APPCOMMAND directly to the target media player's REAL main window (e.g. OrpheusBrowserHost
        /// for NetEase Cloud Music, skipping DesktopLyrics/hidden Chromium utility windows).
        /// </summary>
        public static bool SendAppCommandToProcess(string[] processNames, int appCommand)
        {
            if (processNames == null || processNames.Length == 0) return false;

            IntPtr lParam = new IntPtr(appCommand << 16);

            // Fast exact match for known main window classes (works even when minimized to tray)
            // Also notify inner Chromium/CEF child window if present (NetEase 3.x OrpheusBrowserHost -> Chrome_WidgetWin_0/1)
            foreach (string name in processNames)
            {
                if (name.Equals("cloudmusic", StringComparison.OrdinalIgnoreCase))
                {
                    IntPtr orpheus = FindWindowW("OrpheusBrowserHost", null);
                    if (orpheus != IntPtr.Zero)
                    {
                        SendMessageTimeoutW(orpheus, WM_APPCOMMAND, orpheus, lParam, 0x0002, 220, out _);
                        EnumChildWindows(orpheus, (child, _) =>
                        {
                            var cb = new System.Text.StringBuilder(64);
                            GetClassNameW(child, cb, cb.Capacity);
                            string c = cb.ToString();
                            if (c.Contains("Chrome", StringComparison.OrdinalIgnoreCase) ||
                                c.Contains("CefBrowser", StringComparison.OrdinalIgnoreCase))
                            {
                                SendMessageTimeoutW(child, WM_APPCOMMAND, child, lParam, 0x0002, 180, out _);
                                return false;
                            }
                            return true;
                        }, IntPtr.Zero);
                        return true;
                    }
                }
            }

            var pids = new HashSet<uint>();
            foreach (string name in processNames)
            {
                System.Diagnostics.Process[]? procs = null;
                try
                {
                    procs = System.Diagnostics.Process.GetProcessesByName(name);
                    foreach (var p in procs)
                    {
                        try { pids.Add((uint)p.Id); } catch { }
                    }
                }
                catch { }
                finally
                {
                    if (procs != null)
                    {
                        foreach (var p in procs) { try { p.Dispose(); } catch { } }
                    }
                }
            }
            if (pids.Count == 0) return false;

            IntPtr targetHwnd = IntPtr.Zero;
            IntPtr fallbackHwnd = IntPtr.Zero;
            var clsBuf = new System.Text.StringBuilder(128);
            try
            {
                EnumWindows((hwnd, _) =>
                {
                    try
                    {
                        GetWindowThreadProcessId(hwnd, out uint pid);
                        if (!pids.Contains(pid)) return true;

                        clsBuf.Clear();
                        GetClassNameW(hwnd, clsBuf, clsBuf.Capacity);
                        string cls = clsBuf.ToString();
                        // Never target desktop lyrics overlays or invisible Chromium message-only helper windows
                        if (cls.Contains("Lyric", StringComparison.OrdinalIgnoreCase) ||
                            cls.Contains("Tooltip", StringComparison.OrdinalIgnoreCase) ||
                            cls.StartsWith("Chrome_WidgetWin_0", StringComparison.OrdinalIgnoreCase))
                        {
                            return true;
                        }

                        if (fallbackHwnd == IntPtr.Zero) fallbackHwnd = hwnd;
                        if (IsWindowVisible(hwnd) && GetWindowTextLength(hwnd) > 0)
                        {
                            targetHwnd = hwnd;
                            return false;
                        }
                    }
                    catch { }
                    return true;
                }, IntPtr.Zero);
            }
            catch { }

            IntPtr dest = targetHwnd != IntPtr.Zero ? targetHwnd : fallbackHwnd;
            if (dest == IntPtr.Zero) return false;

            SendMessageTimeoutW(dest, WM_APPCOMMAND, dest, lParam, 0x0002, 250, out _);
            return true;
        }

        /// <summary>
        /// Safely releases modifier keys (Alt/Shift) and dispatches Ctrl+C to grab selected text in the active app.
        /// </summary>
        public static void SimulateCtrlC()
        {
            keybd_event(VK_MENU, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
            keybd_event(VK_SHIFT, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
            keybd_event(VK_CONTROL, 0, 0, UIntPtr.Zero);
            keybd_event(VK_C, 0, 0, UIntPtr.Zero);
            keybd_event(VK_C, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
            keybd_event(VK_CONTROL, 0, KEYEVENTF_KEYUP, UIntPtr.Zero);
        }

        public static ImageSource? ExtractSmallIcon(string filePath) => ExtractIconInternal(filePath, 20, large: false);

        public static ImageSource? ExtractLargeIcon(string filePath) => ExtractIconInternal(filePath, 32, large: true);

        public const int WM_DROPFILES = 0x0233;
        public const int WM_COPYDATA = 0x004A;
        public const int WM_COPYGLOBALDATA = 0x0049;
        private const uint MSGFLT_ALLOW = 1;

        [DllImport("user32.dll", SetLastError = true)]
        [return: MarshalAs(UnmanagedType.Bool)]
        private static extern bool ChangeWindowMessageFilterEx(IntPtr hWnd, uint msg, uint action, IntPtr pChangeFilterStruct);

        [DllImport("shell32.dll")]
        public static extern void DragAcceptFiles(IntPtr hWnd, [MarshalAs(UnmanagedType.Bool)] bool fAccept);

        [DllImport("shell32.dll", CharSet = CharSet.Unicode)]
        private static extern uint DragQueryFile(IntPtr hDrop, uint iFile, System.Text.StringBuilder? lpszFile, uint cch);

        [DllImport("shell32.dll")]
        private static extern void DragFinish(IntPtr hDrop);

        public static void AllowDragDropAcrossUIPI(IntPtr hwnd)
        {
            if (hwnd == IntPtr.Zero) return;
            try
            {
                ChangeWindowMessageFilterEx(hwnd, WM_DROPFILES, MSGFLT_ALLOW, IntPtr.Zero);
                ChangeWindowMessageFilterEx(hwnd, WM_COPYDATA, MSGFLT_ALLOW, IntPtr.Zero);
                ChangeWindowMessageFilterEx(hwnd, WM_COPYGLOBALDATA, MSGFLT_ALLOW, IntPtr.Zero);
                DragAcceptFiles(hwnd, true);
            }
            catch { }
        }

        public static string[] ExtractDropFiles(IntPtr hDrop)
        {
            if (hDrop == IntPtr.Zero) return Array.Empty<string>();
            try
            {
                uint count = DragQueryFile(hDrop, 0xFFFFFFFF, null, 0);
                if (count == 0) return Array.Empty<string>();
                var list = new System.Collections.Generic.List<string>((int)Math.Min(count, 256));
                for (uint i = 0; i < count; i++)
                {
                    uint len = DragQueryFile(hDrop, i, null, 0);
                    if (len == 0) continue;
                    var sb = new System.Text.StringBuilder((int)len + 2);
                    if (DragQueryFile(hDrop, i, sb, len + 1) > 0)
                    {
                        string p = sb.ToString();
                        if (!string.IsNullOrWhiteSpace(p)) list.Add(p);
                    }
                }
                return list.ToArray();
            }
            catch
            {
                return Array.Empty<string>();
            }
            finally
            {
                try { DragFinish(hDrop); } catch { }
            }
        }

        // MARK: - Smart Input Source (WinEventHook + IMM32 + Caret Rect, ZERO WH_KEYBOARD_LL/WH_MOUSE_LL)

        public const uint EVENT_SYSTEM_FOREGROUND = 0x0003;
        public const uint WINEVENT_OUTOFCONTEXT = 0x0000;
        public const uint WINEVENT_SKIPOWNPROCESS = 0x0002;

        public const uint WM_IME_CONTROL = 0x0283;
        public const uint WM_INPUTLANGCHANGEREQUEST = 0x0050;
        public const int IMC_GETCONVERSIONMODE = 0x0001;
        public const int IMC_SETCONVERSIONMODE = 0x0002;
        public const int IMC_GETOPENSTATUS = 0x0005;
        public const int IMC_SETOPENSTATUS = 0x0006;
        public const int IME_CMODE_NATIVE = 0x0001;
        public const uint SMTO_ABORTIFHUNG = 0x0002;

        public delegate void WinEventDelegate(
            IntPtr hWinEventHook,
            uint eventType,
            IntPtr hwnd,
            int idObject,
            int idChild,
            uint dwEventThread,
            uint dwmsEventTime);

        [DllImport("user32.dll")]
        public static extern IntPtr SetWinEventHook(
            uint eventMin,
            uint eventMax,
            IntPtr hmodWinEventProc,
            WinEventDelegate lpfnWinEventProc,
            uint idProcess,
            uint idThread,
            uint dwFlags);

        [DllImport("user32.dll")]
        public static extern bool UnhookWinEvent(IntPtr hWinEventHook);

        [DllImport("imm32.dll")]
        public static extern IntPtr ImmGetDefaultIMEWnd(IntPtr hWnd);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern IntPtr SendMessageTimeout(
            IntPtr hWnd,
            uint msg,
            IntPtr wParam,
            IntPtr lParam,
            uint fuFlags,
            uint uTimeout,
            out IntPtr lpdwResult);

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool PostMessage(IntPtr hWnd, uint msg, IntPtr wParam, IntPtr lParam);

        [DllImport("user32.dll")]
        public static extern IntPtr GetKeyboardLayout(uint idThread);

        [DllImport("user32.dll")]
        public static extern int GetKeyboardLayoutList(int nBuff, [Out] IntPtr[]? lpList);

        [StructLayout(LayoutKind.Sequential)]
        public struct GUITHREADINFO
        {
            public int cbSize;
            public uint flags;
            public IntPtr hwndActive;
            public IntPtr hwndFocus;
            public IntPtr hwndCapture;
            public IntPtr hwndMenuOwner;
            public IntPtr hwndMoveSize;
            public IntPtr hwndCaret;
            public RECT rcCaret;
        }

        [DllImport("user32.dll", SetLastError = true)]
        public static extern bool GetGUIThreadInfo(uint idThread, ref GUITHREADINFO lpgui);

        [DllImport("user32.dll")]
        public static extern bool ClientToScreen(IntPtr hWnd, ref POINT lpPoint);

        public static string ReadWindowTitle(IntPtr hwnd)
        {
            if (hwnd == IntPtr.Zero) return "";
            try
            {
                int len = GetWindowTextLength(hwnd);
                if (len <= 0) return "";
                var sb = new StringBuilder(Math.Min(len + 2, 512));
                GetWindowText(hwnd, sb, sb.Capacity);
                return sb.ToString();
            }
            catch
            {
                return "";
            }
        }

        // MARK: - Scrolling Screenshot Wheel Pulse (SendInput, ZERO global hooks)

        public const int VK_ESCAPE = 0x1B;
        public const int VK_RETURN = 0x0D;
        public const int VK_SPACE = 0x20;
        private const uint INPUT_MOUSE = 0;
        private const uint MOUSEEVENTF_WHEEL = 0x0800;

        [DllImport("user32.dll")]
        public static extern bool SetCursorPos(int X, int Y);

        [DllImport("user32.dll")]
        public static extern IntPtr WindowFromPoint(POINT Point);

        [StructLayout(LayoutKind.Sequential)]
        private struct SCROLL_INPUT
        {
            public uint type;
            public SCROLL_INPUT_UNION U;
        }

        [StructLayout(LayoutKind.Explicit)]
        private struct SCROLL_INPUT_UNION
        {
            [FieldOffset(0)] public SCROLL_MOUSEINPUT mi;
            [FieldOffset(0)] public SCROLL_KEYBDINPUT ki;
            [FieldOffset(0)] public SCROLL_HARDWAREINPUT hi;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct SCROLL_MOUSEINPUT
        {
            public int dx;
            public int dy;
            public uint mouseData;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct SCROLL_KEYBDINPUT
        {
            public ushort wVk;
            public ushort wScan;
            public uint dwFlags;
            public uint time;
            public IntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct SCROLL_HARDWAREINPUT
        {
            public uint uMsg;
            public ushort wParamL;
            public ushort wParamH;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern uint SendInput(uint nInputs, [In] SCROLL_INPUT[] pInputs, int cbSize);

        public static bool SendScrollWheel(int wheelDelta)
        {
            if (wheelDelta == 0) return true;
            var inputs = new SCROLL_INPUT[1];
            inputs[0] = new SCROLL_INPUT
            {
                type = INPUT_MOUSE,
                U = new SCROLL_INPUT_UNION
                {
                    mi = new SCROLL_MOUSEINPUT
                    {
                        mouseData = unchecked((uint)wheelDelta),
                        dwFlags = MOUSEEVENTF_WHEEL
                    }
                }
            };
            return SendInput(1, inputs, Marshal.SizeOf<SCROLL_INPUT>()) == 1;
        }

        public static bool SendScrollWheelToPoint(int screenX, int screenY, int wheelDelta)
        {
            if (wheelDelta == 0) return true;
            if (SendScrollWheel(wheelDelta))
            {
                return true;
            }
            // Fallback: post WM_MOUSEWHEEL directly to window under point when SendInput is blocked
            IntPtr target = WindowFromPoint(new POINT { X = screenX, Y = screenY });
            if (target == IntPtr.Zero) return false;
            IntPtr wParam = (IntPtr)((wheelDelta << 16) & unchecked((int)0xFFFF0000));
            IntPtr lParam = (IntPtr)(((screenY & 0xFFFF) << 16) | (screenX & 0xFFFF));
            return PostMessage(target, WM_MOUSEWHEEL, wParam, lParam);
        }

        public static void FocusExternalWindowAtPoint(int screenX, int screenY, IntPtr fallbackHwnd)
        {
            try
            {
                uint ownPid = (uint)Environment.ProcessId;
                IntPtr atPt = WindowFromPoint(new POINT { X = screenX, Y = screenY });
                if (atPt != IntPtr.Zero)
                {
                    IntPtr root = GetAncestor(atPt, GA_ROOT);
                    if (root == IntPtr.Zero) root = atPt;
                    GetWindowThreadProcessId(root, out uint pid);
                    if (pid != 0 && pid != ownPid && IsWindow(root) && IsWindowVisible(root))
                    {
                        SetForegroundWindow(root);
                        return;
                    }
                }
                if (fallbackHwnd != IntPtr.Zero && IsWindow(fallbackHwnd))
                {
                    GetWindowThreadProcessId(fallbackHwnd, out uint fbPid);
                    if (fbPid != 0 && fbPid != ownPid)
                    {
                        SetForegroundWindow(fallbackHwnd);
                    }
                }
            }
            catch { }
        }

        private static ImageSource? ExtractIconInternal(string filePath, int pixelSize, bool large)
        {
            if (string.IsNullOrWhiteSpace(filePath)) return null;
            try
            {
                var shfi = new SHFILEINFO();
                uint flags = SHGFI_ICON | (large ? SHGFI_LARGEICON : SHGFI_SMALLICON);
                if (!System.IO.File.Exists(filePath) && !System.IO.Directory.Exists(filePath))
                {
                    flags |= SHGFI_USEFILEATTRIBUTES;
                }
                IntPtr res = SHGetFileInfo(filePath, FILE_ATTRIBUTE_NORMAL, ref shfi, (uint)Marshal.SizeOf<SHFILEINFO>(), flags);
                if (res == IntPtr.Zero || shfi.hIcon == IntPtr.Zero) return null;
                try
                {
                    var bmp = Imaging.CreateBitmapSourceFromHIcon(
                        shfi.hIcon,
                        Int32Rect.Empty,
                        BitmapSizeOptions.FromWidthAndHeight(pixelSize, pixelSize));
                    bmp.Freeze();
                    return bmp;
                }
                finally
                {
                    DestroyIcon(shfi.hIcon);
                }
            }
            catch
            {
                return null;
            }
        }
    }
}
