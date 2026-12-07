using System;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using BoringNotchWin.Models;
using Forms = System.Windows.Forms;

namespace BoringNotchWin.Services
{
    public sealed class TrayIconService : IDisposable
    {
        private readonly Forms.NotifyIcon _notifyIcon;
        private readonly Icon _trayIcon;
        private bool _disposed;

        public event Action? ToggleNotchRequested;
        public event Action? OpenSettingsRequested;
        public event Action? ExitRequested;
        public event Action<DockPosition>? DockPositionChanged;
        public event Action<bool>? PeekModeToggled;

        public TrayIconService()
        {
            _trayIcon = CreatePillIcon();
            _notifyIcon = new Forms.NotifyIcon
            {
                Icon = _trayIcon,
                Text = "Boring Notch 灵动岛",
                Visible = true,
                ContextMenuStrip = BuildMenu()
            };

            _notifyIcon.DoubleClick += (_, _) => ToggleNotchRequested?.Invoke();
        }

        private Forms.ContextMenuStrip BuildMenu()
        {
            var menu = new Forms.ContextMenuStrip();

            var toggleItem = new Forms.ToolStripMenuItem("展开 / 收起灵动岛");
            toggleItem.Click += (_, _) => ToggleNotchRequested?.Invoke();
            menu.Items.Add(toggleItem);

            var dockMenu = new Forms.ToolStripMenuItem("顶部停靠位置");
            var dockCenter = new Forms.ToolStripMenuItem("居中（默认）");
            var dockLeft = new Forms.ToolStripMenuItem("靠左避让标签页");
            var dockRight = new Forms.ToolStripMenuItem("靠右避让标签页");
            dockCenter.Click += (_, _) => DockPositionChanged?.Invoke(DockPosition.Center);
            dockLeft.Click += (_, _) => DockPositionChanged?.Invoke(DockPosition.Left);
            dockRight.Click += (_, _) => DockPositionChanged?.Invoke(DockPosition.Right);
            dockMenu.DropDownItems.Add(dockCenter);
            dockMenu.DropDownItems.Add(dockLeft);
            dockMenu.DropDownItems.Add(dockRight);
            menu.Items.Add(dockMenu);

            var peekItem = new Forms.ToolStripMenuItem("顶部微条隐形模式")
            {
                CheckOnClick = true,
                Checked = SettingsService.Shared.Current.PeekModeEnabled
            };
            peekItem.Click += (_, _) => PeekModeToggled?.Invoke(peekItem.Checked);
            menu.Items.Add(peekItem);

            var openTransferDir = new Forms.ToolStripMenuItem("打开快传接收文件夹");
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

            menu.Items.Add(new Forms.ToolStripSeparator());

            var settingsItem = new Forms.ToolStripMenuItem("偏好设置…");
            settingsItem.Click += (_, _) => OpenSettingsRequested?.Invoke();
            menu.Items.Add(settingsItem);

            var exitItem = new Forms.ToolStripMenuItem("退出 Boring Notch");
            exitItem.Click += (_, _) => ExitRequested?.Invoke();
            menu.Items.Add(exitItem);

            return menu;
        }

        private static Icon CreatePillIcon()
        {
            try
            {
                string icoPath = System.IO.Path.Combine(AppContext.BaseDirectory, "Assets", "AppIcon.ico");
                if (System.IO.File.Exists(icoPath))
                {
                    return new Icon(icoPath, 32, 32);
                }
                string? exePath = Process.GetCurrentProcess().MainModule?.FileName;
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
                g.Clear(Color.Transparent);
                using var pillBrush = new SolidBrush(Color.FromArgb(255, 16, 16, 20));
                using var borderPen = new Pen(Color.FromArgb(220, 56, 189, 248), 2f);
                using var path = RoundedRect(new Rectangle(2, 8, 28, 16), 8);
                g.FillPath(pillBrush, path);
                g.DrawPath(borderPen, path);

                using var dotBrush = new SolidBrush(Color.FromArgb(255, 56, 189, 248));
                g.FillEllipse(dotBrush, 8, 13, 6, 6);
                using var barBrush = new SolidBrush(Color.FromArgb(230, 255, 255, 255));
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
                Interop.Win32Native.DestroyIcon(hIcon);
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
            _notifyIcon.Visible = false;
            _notifyIcon.Dispose();
            _trayIcon.Dispose();
        }
    }
}
