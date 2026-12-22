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
