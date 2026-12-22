using BoringNotchWin.Interop;
using System.Runtime.InteropServices;
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Controls;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;
using Drawing = System.Drawing;
using Path = System.Windows.Shapes.Path;

namespace BoringNotchWin.Views
{
    public partial class HomeTabView
    {
        // MARK: - 7. Frameless 2x3 Quick App Launcher Card

        private static List<string> ResolveLauncherAppPaths()
        {
            var saved = SettingsService.Shared.Current.HomeLauncherAppPaths;
            var valid = (saved ?? new List<string>()).Where(File.Exists).Take(6).ToList();
            if (valid.Count > 0) return valid;

            string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            string pf86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
            string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string win = Environment.GetFolderPath(Environment.SpecialFolder.Windows);

            string[] candidates =
            {
                System.IO.Path.Combine(pf, "Google", "Chrome", "Application", "chrome.exe"),
                System.IO.Path.Combine(pf86, "Microsoft", "Edge", "Application", "msedge.exe"),
                System.IO.Path.Combine(pf, "Tencent", "WeChat", "WeChat.exe"),
                System.IO.Path.Combine(pf, "Tencent", "Weixin", "Weixin.exe"),
                System.IO.Path.Combine(pf86, "Netease", "CloudMusic", "cloudmusic.exe"),
                System.IO.Path.Combine(local, "Programs", "Microsoft VS Code", "Code.exe"),
                System.IO.Path.Combine(local, "Programs", "cursor", "Cursor.exe"),
                System.IO.Path.Combine(win, "explorer.exe"),
                System.IO.Path.Combine(win, "System32", "notepad.exe"),
                System.IO.Path.Combine(win, "System32", "calc.exe"),
                System.IO.Path.Combine(win, "System32", "cmd.exe")
            };

            var found = new List<string>();
            foreach (var p in candidates)
            {
                if (File.Exists(p))
                {
                    found.Add(p);
                    if (found.Count >= 6) break;
                }
            }
            return found;
        }

        private static ImageSource? GetCachedExeIcon(string path)
        {
            if (LauncherIconCache.TryGetValue(path, out var cached)) return cached;
            try
            {
                using var ico = Drawing.Icon.ExtractAssociatedIcon(path);
                if (ico != null)
                {
                    var src = Imaging.CreateBitmapSourceFromHIcon(ico.Handle, Int32Rect.Empty, BitmapSizeOptions.FromWidthAndHeight(64, 64));
                    src.Freeze();
                    LauncherIconCache[path] = src;
                    return src;
                }
            }
            catch { }
            LauncherIconCache[path] = null;
            return null;
        }

        private UIElement BuildFramelessLauncherCard()
        {
            double iconSz = SizePreset switch { "large" => 44, "extralarge" => 52, _ => 38 };
            var paths = ResolveLauncherAppPaths();
            var grid = new UniformGrid
            {
                Columns = 3,
                Rows = 2,
                Margin = new Thickness(4),
                VerticalAlignment = VerticalAlignment.Center
            };

            foreach (var path in paths)
            {
                string capturedPath = path;
                string name = System.IO.Path.GetFileNameWithoutExtension(path);
                var imgSrc = GetCachedExeIcon(path);

                var btn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = iconSz + 6,
                    Height = iconSz + 6,
                    Background = Brushes.Transparent,
                    Margin = new Thickness(3),
                    ToolTip = $"启动 {name}（右键可替换应用）"
                };

                if (imgSrc != null)
                {
                    var img = new Image { Source = imgSrc, Width = iconSz, Height = iconSz, Stretch = Stretch.Uniform };
                    RenderOptions.SetBitmapScalingMode(img, BitmapScalingMode.HighQuality);
                    btn.Content = img;
                }
                else
                {
                    btn.Content = new TextBlock { Text = name.Length > 0 ? name[..1].ToUpperInvariant() : "?", FontSize = 14, FontWeight = FontWeights.Bold, Foreground = Brushes.White };
                }

                btn.Click += (_, _) =>
                {
                    try { Process.Start(new ProcessStartInfo(capturedPath) { UseShellExecute = true }); } catch { }
                    CloseNotchRequested?.Invoke();
                };

                var menu = new ContextMenu();
                var replaceItem = new MenuItem { Header = "替换此位置的应用…" };
                replaceItem.Click += (_, _) =>
                {
                    var dlg = new OpenFileDialog { Title = "选择快捷启动应用", Filter = "应用程序 (*.exe)|*.exe|所有文件 (*.*)|*.*" };
                    if (dlg.ShowDialog() == true && File.Exists(dlg.FileName))
                    {
                        var list = ResolveLauncherAppPaths();
                        int idx = list.FindIndex(x => string.Equals(x, capturedPath, StringComparison.OrdinalIgnoreCase));
                        if (idx >= 0) list[idx] = dlg.FileName;
                        else list.Add(dlg.FileName);
                        SettingsService.Shared.Current.HomeLauncherAppPaths = list.Take(6).ToList();
                        SettingsService.Shared.Save();
                        RebuildSlots(force: true);
                    }
                };
                var resetItem = new MenuItem { Header = "恢复默认应用列表" };
                resetItem.Click += (_, _) =>
                {
                    SettingsService.Shared.Current.HomeLauncherAppPaths = new List<string>();
                    SettingsService.Shared.Save();
                    RebuildSlots(force: true);
                };
                menu.Items.Add(replaceItem);
                menu.Items.Add(resetItem);
                btn.ContextMenu = menu;

                grid.Children.Add(btn);
            }

            return grid;
        }

        // MARK: - 8. System Monitor Card (CPU / Memory / Horizontal NetSpeed, 1:1 macOS)

        private UIElement BuildSystemMonitorCard(double cardRadius)
        {
            double sc = SizeScale;
            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 34),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(242, 18, 28, 36),
                    Color.FromArgb(246, 11, 15, 22),
                    45)
            };

            var root = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            var hdr = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            hdr.Children.Add(new Ellipse { Width = 5.5, Height = 5.5, Fill = new SolidColorBrush(Color.FromRgb(56, 189, 248)), Margin = new Thickness(0, 0, 5, 0) });
            hdr.Children.Add(new TextBlock
            {
                Text = "系统状态",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White
            });
            Grid.SetRow(hdr, 0);
            root.Children.Add(hdr);

            var metrics = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            _sysCpuText = new TextBlock { Text = "CPU   --%", FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = Math.Round(12 * sc, 1), FontWeight = FontWeights.Bold, Foreground = new SolidColorBrush(Color.FromRgb(251, 191, 36)), Margin = new Thickness(0, 2, 0, 4) };
            _sysMemText = new TextBlock { Text = "MEM   -- MB", FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = Math.Round(11.5 * sc, 1), FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromRgb(192, 132, 252)), Margin = new Thickness(0, 0, 0, 4) };
            _sysNetText = new TextBlock { Text = "↑0B  ↓0B", FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = Math.Round(11 * sc, 1), FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252)) };
            metrics.Children.Add(_sysCpuText);
            metrics.Children.Add(_sysMemText);
            metrics.Children.Add(_sysNetText);
            Grid.SetRow(metrics, 1);
            root.Children.Add(metrics);

            card.Child = root;
            UpdateSystemMonitorLive();
            return card;
        }

        private double SampleNormalizedSystemCpuPercent()
        {
            if (!Win32Native.GetSystemTimes(out var idleFt, out var kernelFt, out var userFt))
                return 0;

            ulong idle = idleFt.ToUInt64();
            ulong total = kernelFt.ToUInt64() + userFt.ToUInt64();
            double pct = 0;
            if (_prevIdleTicks.HasValue && _prevTotalTicks.HasValue && total > _prevTotalTicks.Value)
            {
                ulong dTotal = total - _prevTotalTicks.Value;
                ulong dIdle = idle >= _prevIdleTicks.Value ? (idle - _prevIdleTicks.Value) : 0;
                if (dTotal > 0 && dTotal >= dIdle)
                {
                    pct = (double)(dTotal - dIdle) / dTotal * 100.0;
                }
            }
            _prevIdleTicks = idle;
            _prevTotalTicks = total;
            return Math.Clamp(pct, 0, 100);
        }

        private static double SampleSystemMemoryPercent()
        {
            var ms = new Win32Native.MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf<Win32Native.MEMORYSTATUSEX>() };
            return Win32Native.GlobalMemoryStatusEx(ref ms) ? ms.dwMemoryLoad : 0;
        }
        private void UpdateSystemMonitorLive()
        {
            if (_sysCpuText == null) return;
            long nowMs = Environment.TickCount64;
            _sysCpuText.Text = $"CPU   {SampleNormalizedSystemCpuPercent():0.0}%";
            if (_sysMemText != null) _sysMemText.Text = $"MEM   {SampleSystemMemoryPercent():0}%";

            try
            {
                long rx = 0, tx = 0;
                foreach (var ni in System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (ni.OperationalStatus != System.Net.NetworkInformation.OperationalStatus.Up) continue;
                    if (ni.NetworkInterfaceType is System.Net.NetworkInformation.NetworkInterfaceType.Loopback
                        or System.Net.NetworkInformation.NetworkInterfaceType.Tunnel) continue;
                    string desc = $"{ni.Name} {ni.Description}".ToLowerInvariant();
                    if (desc.Contains("wintun") || desc.Contains("tailscale") || desc.Contains("clash") || desc.Contains("mihomo")
                        || desc.Contains("sing-box") || desc.Contains("wireguard") || desc.Contains("zerotier")
                        || desc.Contains("virtual") || desc.Contains("vethernet") || desc.Contains("vmware") || desc.Contains("tap"))
                        continue;
                    var stats = ni.GetIPStatistics();
                    rx += stats.BytesReceived;
                    tx += stats.BytesSent;
                }
                if (_sysLastMs > 0 && nowMs > _sysLastMs && rx >= _sysLastRx && tx >= _sysLastTx && _sysNetText != null)
                {
                    double dt = (nowMs - _sysLastMs) / 1000.0;
                    double rxBps = (rx - _sysLastRx) / dt;
                    double txBps = (tx - _sysLastTx) / dt;
                    static string Fmt(double b) => b < 1024 ? $"{Math.Round(b):0}B" : (b < 1048576 ? $"{b / 1024.0:0.0}K" : $"{b / 1048576.0:0.1}M");
                    _sysNetText.Text = $"↑{Fmt(txBps)}  ↓{Fmt(rxBps)}";
                }
                _sysLastRx = rx;
                _sysLastTx = tx;
                _sysLastMs = nowMs;
            }
            catch { }
        }

        // MARK: - 9. Quick Shortcuts Card (1:1 macOS)

        private UIElement BuildShortcutsCard(double cardRadius)
        {
            double sc = SizeScale;
            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 34),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(242, 24, 24, 34),
                    Color.FromArgb(246, 14, 14, 20),
                    45)
            };

            var grid = new UniformGrid { Columns = 2, Rows = 2, Margin = new Thickness(Math.Round(9 * sc)) };

            Button MakeAction(string label, Color tint, Action onClick)
            {
                var b = new Button
                {
                    Content = label,
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = double.NaN,
                    Margin = new Thickness(3),
                    FontSize = Math.Round(10.5 * sc, 1),
                    FontWeight = FontWeights.SemiBold,
                    Background = new SolidColorBrush(Color.FromArgb(40, tint.R, tint.G, tint.B)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(95, tint.R, tint.G, tint.B)),
                    BorderThickness = new Thickness(0.8),
                    Foreground = Brushes.White
                };
                b.Click += (_, _) => onClick();
                return b;
            }

            var options = new (string Id, string Title, Color Color, Action Run)[] {
                ("shot","框选截屏", Color.FromRgb(56,189,248), () => StartScreenshotRequested?.Invoke()),
                ("scroll","滚动长截", Color.FromRgb(34,197,94), () => StartScrollingCaptureRequested?.Invoke()),
                ("record","一键录屏", Color.FromRgb(239,68,68), () => StartRecordingRequested?.Invoke()),
                ("note","随手速记", Color.FromRgb(252,194,76), () => QuickNoteRequested?.Invoke()),
                ("center","窗口居中", Color.FromRgb(129,140,248), () => CenterRequested?.Invoke()),
                ("transfer","文件快传", Color.FromRgb(45,212,191), () => TransferRequested?.Invoke())
            };
            var actions = (SettingsService.Shared.Current.HomeQuickActions ?? Array.Empty<string>())
                .Where(id => options.Any(x => x.Id == id)).Concat(options.Select(x => x.Id))
                .Distinct().Take(4).ToArray();
            foreach (string id in actions)
            {
                var active = options.First(x => x.Id == id);
                var button = MakeAction(active.Title,active.Color,active.Run);
                button.ToolTip = "右键更换快捷操作";
                var menu = new ContextMenu();
                foreach (var choice in options)
                {
                    var entry = new MenuItem { Header = choice.Title, IsChecked = id == choice.Id };
                    entry.Click += (_, _) =>
                    {
                        int slot = Array.IndexOf(actions,id);
                        int other = Array.IndexOf(actions,choice.Id);
                        if (other >= 0) actions[other] = id;
                        actions[slot] = choice.Id;
                        SettingsService.Shared.Current.HomeQuickActions = actions;
                        SettingsService.Shared.Save();
                        RebuildSlots(true);
                        UpdateTrackUi(_lastTrack);
                    };
                    menu.Items.Add(entry);
                }
                button.ContextMenu = menu;
                grid.Children.Add(button);
            }

            card.Child = grid;
            return card;
        }
    }
}
