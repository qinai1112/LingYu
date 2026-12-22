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
    internal static partial class Win32Native
    {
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

    }
}
