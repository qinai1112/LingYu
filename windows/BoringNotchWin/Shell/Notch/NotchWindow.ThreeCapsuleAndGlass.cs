using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Threading;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class NotchWindow
    {
        // MARK: - iOS 26 Liquid Glass Materials, 3-Capsule Symmetrical Mode, Micro-Widgets & Header Controls

        private bool IsFloatingClosedStyle =>
            !string.Equals(SettingsService.Shared.Current.ClosedNotchCenterStyle, "topNotch", StringComparison.OrdinalIgnoreCase);

        private bool ShouldUseThreeCapsuleMusicMode(MusicTrackInfo track)
        {
            var s = SettingsService.Shared.Current;
            return track.HasTrack
                && track.IsPlaying
                && track.IsDedicatedMusic
                && !string.Equals(s.ClosedLyricsDisplayMode, "merged", StringComparison.OrdinalIgnoreCase);
        }

        private Brush CreateSurfaceBrush(bool expanded)
        {
            string mat = (SettingsService.Shared.Current.NotchSurfaceMaterial ?? "smoked").ToLowerInvariant();
            return mat switch
            {
                "pure" => new SolidColorBrush(Color.FromRgb(0, 0, 0)),
                "liquid" => new LinearGradientBrush(new GradientStopCollection
                {
                    new GradientStop(expanded ? Color.FromArgb(230, 36, 41, 53) : Color.FromArgb(226, 29, 34, 45), 0),
                    new GradientStop(Color.FromArgb(230, 19, 23, 32), .26),
                    new GradientStop(Color.FromArgb(238, 10, 13, 20), .78),
                    new GradientStop(Color.FromArgb(236, 19, 22, 30), 1)
                }, new Point(0,0), new Point(.74,1)) ,
                _ => new LinearGradientBrush(
                    expanded ? Color.FromArgb(245, 17, 19, 25) : Color.FromArgb(244, 14, 16, 22),
                    expanded ? Color.FromArgb(250, 10, 11, 15) : Color.FromArgb(248, 8, 9, 13),
                    90)
            };
        }

        private static Brush CreateFresnelBorderBrush(bool liquid)
        {
            return new LinearGradientBrush(
                new GradientStopCollection
                {
                    new GradientStop(Color.FromArgb(liquid ? (byte)112 : (byte)64, 255, 255, 255), 0.0),
                    new GradientStop(Color.FromArgb(liquid ? (byte)20 : (byte)12, 255, 255, 255), 0.48),
                    new GradientStop(Color.FromArgb(liquid ? (byte)54 : (byte)32, 255, 255, 255), 1.0)
                },
                new Point(0, 0),
                new Point(1, 1));
        }

        private void ApplySurfaceMaterialToShell()
        {
            bool liquid = string.Equals(SettingsService.Shared.Current.NotchSurfaceMaterial, "liquid", StringComparison.OrdinalIgnoreCase);
            Brush surface = SystemParameters.HighContrast ? Brushes.Black : CreateSurfaceBrush(_isExpanded);
            IslandShell.Background = surface;
            LeftMusicCapsule.Background = CreateSurfaceBrush(false);
            RightMicroCapsule.Background = CreateSurfaceBrush(false);
            if (!(_ambientOpacity > 0.05))
            {
                var border = CreateFresnelBorderBrush(liquid);
                IslandShell.BorderBrush = border;
                LeftMusicCapsule.BorderBrush = border;
                RightMicroCapsule.BorderBrush = border;
            }
        }

        private void UpdateDetachedMusicCapsules(bool peek, double centerW, double pillH, double topMargin)
        {
            var track = MusicService.Shared.CurrentTrack;
            bool show = !_isExpanded
                && !_isHiddenForFullscreen
                && !peek
                && ShouldUseThreeCapsuleMusicMode(track);

            if (!show)
            {
                LeftMusicCapsule.Visibility = Visibility.Collapsed;
                RightMicroCapsule.Visibility = Visibility.Collapsed;
                return;
            }

            double gap = 8.0;
            double sideH = pillH;
            double sideR = Math.Min(18, sideH / 2.0);
            double leftW = 172.0;

            LeftMusicCapsule.Height = sideH;
            LeftMusicCapsule.CornerRadius = new CornerRadius(sideR);
            LeftMusicCapsuleArt.Source = track.AlbumArt ?? track.AppIcon;
            LeftMusicCapsuleArt.Effect = SettingsService.Shared.Current.EnableAlbumGlow && track.IsPlaying
                ? new DropShadowEffect { Color = track.AccentColor, ShadowDepth = 0, BlurRadius = 10, Opacity = .62 } : null;
            LeftMusicCapsuleTitle.Text = string.IsNullOrWhiteSpace(track.Title) ? "正在播放" : track.Title;
            LeftMusicCapsuleTranslate.X = -(centerW / 2.0 + gap + leftW / 2.0);
            LeftMusicCapsuleTranslate.Y = topMargin;
            LeftMusicCapsule.Visibility = Visibility.Visible;

            var s = SettingsService.Shared.Current;
            string rLeft = s.ClosedNotchRightCapsuleIndependent ? s.ClosedNotchRightCapsuleLeftWidget : s.ClosedNotchLeftMicroWidget;
            string rRight = s.ClosedNotchRightCapsuleIndependent ? s.ClosedNotchRightCapsuleRightWidget : s.ClosedNotchRightMicroWidget;
            if (IsMicroWidgetNone(rLeft) && IsMicroWidgetNone(rRight))
            {
                rLeft = "clock";
                rRight = "none";
            }
            RenderMicroWidgetSlots(RightMicroCapsulePanel, rLeft, rRight);
            RightMicroCapsule.Height = sideH;
            RightMicroCapsule.CornerRadius = new CornerRadius(sideR);
            RightMicroCapsule.Measure(new Size(220, sideH));
            double rightW = Math.Clamp(RightMicroCapsule.DesiredSize.Width, 126, 196);
            RightMicroCapsuleTranslate.X = centerW / 2.0 + gap + rightW / 2.0;
            RightMicroCapsuleTranslate.Y = topMargin;
            RightMicroCapsule.Visibility = Visibility.Visible;
        }

        private static bool IsMicroWidgetNone(string? key) =>
            string.IsNullOrWhiteSpace(key) || string.Equals(key, "none", StringComparison.OrdinalIgnoreCase);

        private bool HasAnyIdleMicroWidget()
        {
            var s = SettingsService.Shared.Current;
            return !IsMicroWidgetNone(s.ClosedNotchLeftMicroWidget) || !IsMicroWidgetNone(s.ClosedNotchRightMicroWidget);
        }

        private void SampleMicroMetrics()
        {
            long nowMs = Environment.TickCount64;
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
                if (_lastNetSampleMs > 0 && nowMs > _lastNetSampleMs && rx >= _lastNetRxBytes && tx >= _lastNetTxBytes)
                {
                    double dt = (nowMs - _lastNetSampleMs) / 1000.0;
                    _cachedNetRxBps = (rx - _lastNetRxBytes) / dt;
                    _cachedNetTxBps = (tx - _lastNetTxBytes) / dt;
                }
                _lastNetRxBytes = rx;
                _lastNetTxBytes = tx;
                _lastNetSampleMs = nowMs;
            }
            catch { }

            try
            {
                using var proc = Process.GetCurrentProcess();
                var cpu = proc.TotalProcessorTime;
                if (_lastCpuSampleMs > 0 && nowMs > _lastCpuSampleMs)
                {
                    double dtMs = nowMs - _lastCpuSampleMs;
                    _cachedCpuPct = Math.Clamp((cpu - _lastProcCpu).TotalMilliseconds / (dtMs * Environment.ProcessorCount) * 100.0, 0, 100);
                }
                _lastProcCpu = cpu;
                _lastCpuSampleMs = nowMs;
            }
            catch { }
        }

        private static string FormatCompactSpeed(double bps)
        {
            if (bps < 1024) return $"{Math.Round(bps):0}B";
            if (bps < 1024 * 1024) return $"{bps / 1024.0:0.0}K";
            return $"{bps / (1024.0 * 1024.0):0.1}M";
        }

        private (string Text, Color Color) BuildMicroWidgetToken(string? key)
        {
            string k = (key ?? "none").Trim().ToLowerInvariant();
            switch (k)
            {
                case "aitodaytokens":
                    {
                        long tok = AiQuotaService.Shared.BillingSummary?.Today.Tokens ?? 0;
                        return ($"✦ {AiQuotaService.FormatTokenCount(tok)}", Color.FromRgb(125, 211, 252));
                    }
                case "aitodaycost":
                    {
                        double cost = AiQuotaService.Shared.BillingSummary?.Today.CostUsd ?? 0;
                        return (AiQuotaService.Shared.FormatBillingCost(cost), Color.FromRgb(74, 222, 128));
                    }
                case "ailowestquota":
                    {
                        var snaps = AiQuotaService.Shared.GetVisibleSnapshots().Where(x => x.Available).ToList();
                        if (snaps.Count == 0) return ("AI --", Color.FromArgb(170, 255, 255, 255));
                        double min = snaps.Min(x => x.LowestRemainingPercent);
                        Color col = min <= 15 ? Color.FromRgb(248, 113, 113) : (min <= 35 ? Color.FromRgb(251, 191, 36) : Color.FromRgb(74, 222, 128));
                        return ($"⚡ {Math.Round(min):0}%", col);
                    }
                case "clock":
                    return (DateTime.Now.ToString("HH:mm"), Colors.White);
                case "dateclock":
                    return (DateTime.Now.ToString("M/d HH:mm"), Colors.White);
                case "netspeed":
                    return ($"↑{FormatCompactSpeed(_cachedNetTxBps)} ↓{FormatCompactSpeed(_cachedNetRxBps)}", Color.FromRgb(125, 211, 252));
                case "cpuusage":
                    return ($"CPU {_cachedCpuPct:0.0}%", Color.FromRgb(251, 191, 36));
                case "memoryusage":
                    {
                        double mb = Process.GetCurrentProcess().WorkingSet64 / (1024.0 * 1024.0);
                        return ($"MEM {mb:0}M", Color.FromRgb(192, 132, 252));
                    }
                case "clipboardcount":
                    return ($"📋 {ClipboardService.Shared.Entries.Count}", Color.FromRgb(226, 232, 240));
                case "pendingnotes":
                    return ($"📝 {QuickNotesService.Shared.ActiveCount}", Color.FromRgb(252, 194, 76));
                case "pomodoro":
                    {
                        var svc = TimerService.Shared;
                        return ($"🍅 {TimerService.FormatCountdown(svc.GetCountdownRemainingSeconds())}", Color.FromRgb(251, 146, 60));
                    }
                case "dayprogress":
                    {
                        var now = DateTime.Now;
                        double pct = (now.Hour * 60 + now.Minute) / 14.4;
                        return ($"今日 {pct:0}%", Color.FromRgb(56, 189, 248));
                    }
                default:
                    return ("", Colors.White);
            }
        }

        private void RenderMicroWidgetSlots(StackPanel panel, string? leftKey, string? rightKey)
        {
            panel.Children.Clear();
            var (lTxt, lCol) = IsMicroWidgetNone(leftKey) ? ("", Colors.White) : BuildMicroWidgetToken(leftKey);
            var (rTxt, rCol) = IsMicroWidgetNone(rightKey) ? ("", Colors.White) : BuildMicroWidgetToken(rightKey);

            if (!string.IsNullOrEmpty(lTxt))
            {
                panel.Children.Add(new TextBlock
                {
                    Text = lTxt,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(lCol),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            if (!string.IsNullOrEmpty(lTxt) && !string.IsNullOrEmpty(rTxt))
            {
                panel.Children.Add(new TextBlock
                {
                    Text = " · ",
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(95, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            if (!string.IsNullOrEmpty(rTxt))
            {
                panel.Children.Add(new TextBlock
                {
                    Text = rTxt,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(rCol),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
        }

        private void OnHomeEditWidgetsClick(object sender, RoutedEventArgs e)
        {
            HomeView.ToggleEditMode();
        }

        private void UpdateHomeEditButtonVisual(bool editing)
        {
            HomeEditWidgetsIcon.Visibility = editing ? Visibility.Collapsed : Visibility.Visible;
            HomeEditWidgetsLabel.Visibility = editing ? Visibility.Visible : Visibility.Collapsed;
            HomeEditWidgetsBtn.Background = new SolidColorBrush(editing ? Color.FromRgb(51, 212, 153) : Colors.Transparent);
            HomeEditWidgetsBtn.Foreground = editing ? new SolidColorBrush(Color.FromRgb(8, 16, 12)) : Brushes.White;
            HomeEditWidgetsBtn.Padding = editing ? new Thickness(9, 0, 9, 0) : new Thickness(7, 0, 7, 0);
            HomeEditWidgetsBtn.ToolTip = editing ? "完成首页组件编辑" : "编辑首页 3 槽位组件布局";
        }

        private void OnExpandedLockClick(object sender, RoutedEventArgs e)
        {
            _isExpandedLocked = !_isExpandedLocked;
            UpdateExpandedLockButtonVisual();
        }

        private void UpdateExpandedLockButtonVisual()
        {
            ExpandedLockBtn.Background = new SolidColorBrush(_isExpandedLocked ? Color.FromArgb(72, 56, 189, 248) : Colors.Transparent);
            ExpandedLockIcon.Stroke = new SolidColorBrush(_isExpandedLocked ? Color.FromRgb(125, 211, 252) : Color.FromArgb(216, 255, 255, 255));
            ExpandedLockBtn.ToolTip = _isExpandedLocked ? "已锁定展开态 · 点击解除自动收起限制" : "锁定展开态（防止鼠标移开自动收起）";
        }

        private ContextMenu CreateMicroMenu()
        {
            var menu = new ContextMenu();
            foreach (bool left in new[] { true, false })
            {
                var side = new MenuItem { Header = left ? "左侧内容" : "右侧内容" };
                foreach (var (key, title) in new[] { ("aiTodayTokens","今日 Token"), ("aiTodayCost","今日费用"),
                    ("aiLowestQuota","最低额度"), ("clock","时间"), ("none","隐藏") })
                {
                    var option = new MenuItem { Header = title };
                    option.Click += (_, _) =>
                    {
                        var s = SettingsService.Shared.Current;
                        if (!s.ClosedNotchRightCapsuleIndependent)
                        {
                            s.ClosedNotchRightCapsuleLeftWidget = s.ClosedNotchLeftMicroWidget;
                            s.ClosedNotchRightCapsuleRightWidget = s.ClosedNotchRightMicroWidget;
                        }
                        s.ClosedNotchRightCapsuleIndependent = true;
                        if (left) s.ClosedNotchRightCapsuleLeftWidget = key;
                        else s.ClosedNotchRightCapsuleRightWidget = key;
                        SettingsService.Shared.Save();
                    };
                    side.Items.Add(option);
                }
                menu.Items.Add(side);
            }
            return menu;
        }

        private void OnDetachedMusicCapsuleClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            var s = SettingsService.Shared.Current;
            var left = s.ClosedNotchRightCapsuleIndependent ? s.ClosedNotchRightCapsuleLeftWidget : s.ClosedNotchLeftMicroWidget;
            var right = s.ClosedNotchRightCapsuleIndependent ? s.ClosedNotchRightCapsuleRightWidget : s.ClosedNotchRightMicroWidget;
            var target = IsMicroWidgetNone(left) || (!IsMicroWidgetNone(right) && e.GetPosition(RightMicroCapsule).X > RightMicroCapsule.ActualWidth/2) ? right : left;
            if (sender == RightMicroCapsule && target?.StartsWith("ai",StringComparison.OrdinalIgnoreCase) == true && AiQuotaService.Shared.IsEnabled)
            {
                AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                AiQuotaService.Shared.DeckViewMode = target.Equals("aiLowestQuota",StringComparison.OrdinalIgnoreCase) ? AiQuotaDeckViewMode.Rings : AiQuotaDeckViewMode.Billing;
                SelectTab(NotchTab.MediaDeck);
                MediaDeckView.RenderAiQuotaPanel();
            }
            else SelectTab(NotchTab.Home);
            SetExpanded(true);
        }
    }
}
