using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Interop;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Pure Win32 Shell_NotifyIconW + WPF ContextMenu tray icon (zero System.Windows.Forms dependency!).
    /// Handles TaskbarCreated recovery if Explorer restarts.
    /// </summary>
    public sealed class TrayIconService : IDisposable
    {
        private const int WM_TRAYICON = 0x8001;
        private const int WM_LBUTTONDBLCLK = 0x0203;
        private const int WM_RBUTTONUP = 0x0205;
        private const int WM_CONTEXTMENU = 0x007B;

        private const uint NIM_ADD = 0x00000000;
        private const uint NIM_DELETE = 0x00000002;
        private const uint NIF_MESSAGE = 0x00000001;
        private const uint NIF_ICON = 0x00000002;
        private const uint NIF_TIP = 0x00000004;

        [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
        private struct NOTIFYICONDATA
        {
            public uint cbSize;
            public IntPtr hWnd;
            public uint uID;
            public uint uFlags;
            public uint uCallbackMessage;
            public IntPtr hIcon;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)]
            public string szTip;
            public uint dwState;
            public uint dwStateMask;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 256)]
            public string szInfo;
            public uint uTimeoutOrVersion;
            [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)]
            public string szInfoTitle;
            public uint dwInfoFlags;
            public Guid guidItem;
            public IntPtr hBalloonIcon;
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        private static extern bool Shell_NotifyIconW(uint dwMessage, ref NOTIFYICONDATA lpData);

        [DllImport("user32.dll", CharSet = CharSet.Unicode)]
        private static extern uint RegisterWindowMessageW(string lpString);

        private readonly HwndSource _msgWindow;
        private readonly uint _taskbarCreatedMsg;
        private readonly Icon _trayIcon;
        private readonly ContextMenu _contextMenu;
        private readonly MenuItem _peekMenuItem;
        private bool _iconAdded;
        private bool _disposed;

        public event Action? ToggleNotchRequested;
        public event Action? CenterWindowRequested;
        public event Action? PinWindowPickerRequested;
        public event Action? UnpinAllWindowsRequested;
        public event Action? OpenSettingsRequested;
        public event Action? ExitRequested;
        public event Action<DockPosition>? DockPositionChanged;
        public event Action<bool>? PeekModeToggled;

        public TrayIconService()
        {
            _trayIcon = CreatePillIcon();
            _taskbarCreatedMsg = RegisterWindowMessageW("TaskbarCreated");

            var p = new HwndSourceParameters("LingYuTrayMessageWindow")
            {
                Width = 0,
                Height = 0,
                WindowStyle = 0
            };
            _msgWindow = new HwndSource(p);
            _msgWindow.AddHook(WndProc);

            (_contextMenu, _peekMenuItem) = BuildMenu();
            AddOrRefreshIcon();
        }

        private void AddOrRefreshIcon()
        {
            if (_disposed || _msgWindow.Handle == IntPtr.Zero) return;
            var nid = new NOTIFYICONDATA
            {
                cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATA>(),
                hWnd = _msgWindow.Handle,
                uID = 1,
                uFlags = NIF_MESSAGE | NIF_ICON | NIF_TIP,
                uCallbackMessage = WM_TRAYICON,
                hIcon = _trayIcon.Handle,
                szTip = "灵屿 LingYu · 桌面灵动岛"
            };
            _iconAdded = Shell_NotifyIconW(NIM_ADD, ref nid);
        }

        private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
        {
            try
            {
                if (msg == WM_TRAYICON)
                {
                    int mouseMsg = (int)(lParam.ToInt64() & 0xFFFF);
                    if (mouseMsg == WM_LBUTTONDBLCLK)
                    {
                        ToggleNotchRequested?.Invoke();
                        handled = true;
                    }
                    else if (mouseMsg == WM_RBUTTONUP || mouseMsg == WM_CONTEXTMENU)
                    {
                        ShowContextMenu();
                        handled = true;
                    }
                }
                else if (_taskbarCreatedMsg != 0 && (uint)msg == _taskbarCreatedMsg)
                {
                    AddOrRefreshIcon();
                }
            }
            catch { }
            return IntPtr.Zero;
        }

        private void ShowContextMenu()
        {
            try
            {
                _peekMenuItem.IsChecked = SettingsService.Shared.Current.PeekModeEnabled;
                Win32Native.SetForegroundWindow(_msgWindow.Handle);
                _contextMenu.Placement = PlacementMode.MousePoint;
                _contextMenu.IsOpen = true;
            }
            catch { }
        }

        private (ContextMenu Menu, MenuItem PeekItem) BuildMenu()
        {
            var menu = new ContextMenu();

            var toggleItem = new MenuItem { Header = "展开 / 收起灵屿" };
            toggleItem.Click += (_, _) => ToggleNotchRequested?.Invoke();
            menu.Items.Add(toggleItem);

            var centerItem = new MenuItem { Header = "点选窗口居中" };
            centerItem.Click += (_, _) => CenterWindowRequested?.Invoke();
            menu.Items.Add(centerItem);

            var pinItem = new MenuItem { Header = "点选窗口置顶 (Always on Top)" };
            pinItem.Click += (_, _) => PinWindowPickerRequested?.Invoke();
            menu.Items.Add(pinItem);

            var unpinAllItem = new MenuItem { Header = "取消所有窗口置顶" };
            unpinAllItem.Click += (_, _) => UnpinAllWindowsRequested?.Invoke();
            menu.Items.Add(unpinAllItem);

            var dockMenu = new MenuItem { Header = "顶部停靠位置" };
            var dockCenter = new MenuItem { Header = "居中（默认）" };
            var dockLeft = new MenuItem { Header = "靠左避让标签页" };
            var dockRight = new MenuItem { Header = "靠右避让标签页" };
            dockCenter.Click += (_, _) => DockPositionChanged?.Invoke(DockPosition.Center);
            dockLeft.Click += (_, _) => DockPositionChanged?.Invoke(DockPosition.Left);
            dockRight.Click += (_, _) => DockPositionChanged?.Invoke(DockPosition.Right);
            dockMenu.Items.Add(dockCenter);
            dockMenu.Items.Add(dockLeft);
            dockMenu.Items.Add(dockRight);
            menu.Items.Add(dockMenu);

            var peekItem = new MenuItem
            {
                Header = "顶部微条隐形模式",
                IsCheckable = true,
                IsChecked = SettingsService.Shared.Current.PeekModeEnabled
            };
            peekItem.Click += (_, _) => PeekModeToggled?.Invoke(peekItem.IsChecked);
            menu.Items.Add(peekItem);

            var openTransferDir = new MenuItem { Header = "打开快传接收文件夹" };
            openTransferDir.Click += (_, _) =>
            {
                string dir = SettingsService.Shared.EnsureTransferSaveDirectory();
                try
                {
                    Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
                }
                catch { }
            };
            menu.Items.Add(openTransferDir);

            menu.Items.Add(new Separator());

            var settingsItem = new MenuItem { Header = "偏好设置…" };
            settingsItem.Click += (_, _) => OpenSettingsRequested?.Invoke();
            menu.Items.Add(settingsItem);

            var exitItem = new MenuItem { Header = "退出灵屿" };
            exitItem.Click += (_, _) => ExitRequested?.Invoke();
            menu.Items.Add(exitItem);

            return (menu, peekItem);
        }

        private static Icon CreatePillIcon()
        {
            try
            {
                var uri = new Uri("pack://application:,,,/Assets/AppIcon.ico");
                var res = Application.GetResourceStream(uri);
                if (res?.Stream != null)
                {
                    using var stream = res.Stream;
                    return new Icon(stream, 32, 32);
                }
            }
            catch { }

            try
            {
                string icoPath = System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico");
                if (System.IO.File.Exists(icoPath))
                {
                    return new Icon(icoPath, 32, 32);
                }
                string? exePath = Environment.ProcessPath;
                if (!string.IsNullOrEmpty(exePath) && System.IO.File.Exists(exePath))
                {
                    var assoc = Icon.ExtractAssociatedIcon(exePath);
                    if (assoc != null) return assoc;
                }
            }
            catch { }

            using var bmp = new Bitmap(32, 32);
            using (var g = Graphics.FromImage(bmp))
            {
                g.SmoothingMode = SmoothingMode.AntiAlias;
                g.Clear(System.Drawing.Color.Transparent);
                using var pillBrush = new SolidBrush(System.Drawing.Color.FromArgb(255, 16, 16, 20));
                using var borderPen = new Pen(System.Drawing.Color.FromArgb(220, 56, 189, 248), 2f);
                using var path = RoundedRect(new Rectangle(2, 8, 28, 16), 8);
                g.FillPath(pillBrush, path);
                g.DrawPath(borderPen, path);

                using var dotBrush = new SolidBrush(System.Drawing.Color.FromArgb(255, 56, 189, 248));
                g.FillEllipse(dotBrush, 8, 13, 6, 6);
                using var barBrush = new SolidBrush(System.Drawing.Color.FromArgb(230, 255, 255, 255));
                g.FillRectangle(barBrush, 17, 14, 8, 4);
            }
            IntPtr hIcon = bmp.GetHicon();
            try
            {
                using var temp = Icon.FromHandle(hIcon);
                return (Icon)temp.Clone();
            }
            finally
            {
                Win32Native.DestroyIcon(hIcon);
            }
        }

        private static GraphicsPath RoundedRect(Rectangle bounds, int radius)
        {
            int d = radius * 2;
            var path = new GraphicsPath();
            path.AddArc(bounds.X, bounds.Y, d, d, 180, 90);
            path.AddArc(bounds.Right - d, bounds.Y, d, d, 270, 90);
            path.AddArc(bounds.Right - d, bounds.Bottom - d, d, d, 0, 90);
            path.AddArc(bounds.X, bounds.Bottom - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            try
            {
                if (_iconAdded && _msgWindow.Handle != IntPtr.Zero)
                {
                    var nid = new NOTIFYICONDATA
                    {
                        cbSize = (uint)Marshal.SizeOf<NOTIFYICONDATA>(),
                        hWnd = _msgWindow.Handle,
                        uID = 1
                    };
                    Shell_NotifyIconW(NIM_DELETE, ref nid);
                }
            }
            catch { }
            try { _msgWindow.RemoveHook(WndProc); } catch { }
            try { _msgWindow.Dispose(); } catch { }
            try { _trayIcon.Dispose(); } catch { }
        }
    }
}
