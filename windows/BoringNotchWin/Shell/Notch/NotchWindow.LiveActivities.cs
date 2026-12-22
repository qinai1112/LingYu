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
        private void UpdateIndicators()
        {
            TransferLiveDot.Visibility = LanTransferService.Shared.IsRunning ? Visibility.Visible : Visibility.Collapsed;
            CaptureRecLiveDot.Visibility = ScreenRecorderService.Shared.IsRecording ? Visibility.Visible : Visibility.Collapsed;
            CalcTimerLiveDot.Visibility = TimerService.Shared.HasActiveTimer ? Visibility.Visible : Visibility.Collapsed;
            if (TimerService.Shared.HasActiveTimer)
            {
                CalcTimerLiveDot.Fill = new SolidColorBrush(TimerService.Shared.GetTabIndicatorColor());
            }

            // Header KVM quick switch / live status pill
            var kvm = KvmService.Shared;
            bool showKvmBtn = kvm.Config.Enabled && (kvm.IsActiveSession || kvm.PrimaryTargetPeer != null || kvm.DiscoveredPeers.Count > 0);
            KvmHeaderHost.Visibility = showKvmBtn ? Visibility.Visible : Visibility.Collapsed;
            if (showKvmBtn)
            {
                if (kvm.IsActiveSession)
                {
                    bool controlling = kvm.IsControllingRemote;
                    KvmHeaderIcon.Visibility = Visibility.Collapsed;
                    KvmHeaderActiveDot.Visibility = Visibility.Visible;
                    KvmHeaderActiveDot.Fill = new SolidColorBrush(controlling ? Color.FromRgb(34, 197, 94) : Color.FromRgb(56, 189, 248));
                    KvmHeaderLabel.Visibility = Visibility.Visible;
                    KvmHeaderLabel.Text = controlling ? "正控对方 · 归还" : "被控中 · 释放";
                    KvmHeaderBtn.Tag = "release";
                    KvmHeaderBtn.Padding = new Thickness(8, 0, 8, 0);
                    KvmHeaderBtn.Background = new SolidColorBrush(controlling ? Color.FromArgb(82, 34, 197, 94) : Color.FromArgb(72, 56, 189, 248));
                    KvmHeaderBtn.ToolTip = controlling ? "点击立即归还本机键鼠（也可连按 3 次 Esc）" : "当前正被对方键鼠控制 · 点击立即释放";
                }
                else
                {
                    var primary = kvm.PrimaryTargetPeer;
                    bool online = primary != null && kvm.IsPeerOnline(primary.PeerId);
                    KvmHeaderIcon.Visibility = Visibility.Visible;
                    KvmHeaderIcon.Stroke = new SolidColorBrush(online ? Color.FromRgb(74, 222, 128) : Color.FromArgb(225, 255, 255, 255));
                    KvmHeaderActiveDot.Visibility = Visibility.Collapsed;
                    KvmHeaderLabel.Visibility = Visibility.Collapsed;
                    KvmHeaderBtn.Tag = "start";
                    KvmHeaderBtn.Padding = new Thickness(0);
                    KvmHeaderBtn.Background = Brushes.Transparent;
                    KvmHeaderBtn.ToolTip = primary != null
                        ? $"点击用本机键鼠接管「{primary.DeviceName}」（联动开启时自动切显示器）"
                        : "点击配对局域网跨机键鼠设备";
                }
            }

            UpdateClosedBanner();
        }

        private void HideClosedTimerElements()
        {
            ClosedTimerLeftHost.Visibility = Visibility.Collapsed;
            ClosedTimerCoexistChip.Visibility = Visibility.Collapsed;
            ClosedTimerExtendBtn.Visibility = Visibility.Collapsed;
            ClosedTimerDismissBtn.Visibility = Visibility.Collapsed;
            ClosedAiIdleRingsPanel.Visibility = Visibility.Collapsed;
            ClosedMicroWidgetsPanel.Visibility = Visibility.Collapsed;
            ClosedWaveBarsHost.Visibility = Visibility.Collapsed;
            SetSpectrum(false);
            ClosedStopRecBtn.Visibility = Visibility.Collapsed;
            ClosedKvmBtn.Visibility = Visibility.Collapsed;
            ClosedExternalActionsPanel.Children.Clear();
            ClosedExternalActionsHost.Visibility = Visibility.Collapsed;
            ClosedBannerProgressTrack.Visibility = Visibility.Collapsed;
            ClosedBannerProgressBadge.Visibility = Visibility.Collapsed;
            ClosedBannerText.Visibility = Visibility.Visible;
        }

        private List<LiveActivityItem> CollectBuiltinLiveActivities(DateTimeOffset nowUtc)
        {
            var list = new List<LiveActivityItem>(6);

            var rec = ScreenRecorderService.Shared;
            if (rec.IsRecording || rec.IsFinalizing)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.recording",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Recording,
                    Priority = LiveActivityPriority.Recording,
                    Status = LiveActivityStatus.Running,
                    IsIndeterminate = true,
                    Title = rec.IsFinalizing ? "正在保存录屏…" : rec.IsPaused ? $"已暂停 · {rec.FormattedElapsed}" : $"录屏中 · {rec.FormattedElapsed}",
                    Icon = "record",
                    AccentHex = "#EF4444"
                });
            }

            var kvm = KvmService.Shared;
            if (kvm.IsActiveSession)
            {
                string title = kvm.State switch
                {
                    KvmSessionState.ControllingRemote => $"正控 {kvm.ActivePeerName}",
                    KvmSessionState.WaitingBoot => $"等待 {kvm.ActivePeerName} 上线…",
                    KvmSessionState.ControlledByRemote => $"{kvm.ActivePeerName} 控中",
                    _ => "跨机键鼠"
                };
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.kvm",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Kvm,
                    Priority = LiveActivityPriority.Kvm,
                    Status = LiveActivityStatus.Running,
                    Title = title,
                    Icon = "kvm",
                    AccentHex = kvm.IsControllingRemote ? "#22C55E" : "#38BDF8"
                });
            }

            var arch = ArchiveService.Shared;
            if (arch.ShouldShowClosedBanner)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.archive",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Archive,
                    Priority = LiveActivityPriority.Archive,
                    Status = arch.IsBusy ? LiveActivityStatus.Running : LiveActivityStatus.Success,
                    Progress = arch.IsBusy ? arch.Progress : 1.0,
                    Title = arch.IsBusy ? (string.IsNullOrEmpty(arch.ActiveActionTitle) ? "归档中" : arch.ActiveActionTitle) : (arch.ClosedDoneBanner ?? "归档完成"),
                    CompactText = arch.IsBusy ? $"{(int)Math.Round(arch.Progress * 100)}%" : "",
                    Icon = "archive",
                    AccentHex = arch.IsBusy ? "#38BDF8" : "#22C55E"
                });
            }

            var conv = ConverterService.Shared;
            if (conv.Phase == ConverterPhase.Converting)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.converter",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Converter,
                    Priority = LiveActivityPriority.Converter,
                    Status = LiveActivityStatus.Running,
                    Progress = conv.Progress,
                    Title = $"转 {conv.ActiveTargetTitle}",
                    CompactText = $"{(int)Math.Round(conv.Progress * 100)}%",
                    Icon = "convert",
                    AccentHex = "#38BDF8"
                });
            }

            var timer = TimerService.Shared;
            if (timer.IsCountdownCompleted)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.timerCompleted",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.TimerCompleted,
                    Priority = LiveActivityPriority.TimerCompleted,
                    Status = LiveActivityStatus.Error,
                    Progress = 1.0,
                    Title = "倒计时结束 · 时间到",
                    Icon = "timer",
                    AccentHex = "#EF4444"
                });
            }

            if (_activeAiLowAlert != null)
            {
                bool isRestored = _activeAiLowAlert.Kind == AiQuotaAlertKind.Restored;
                string winPrefix = string.IsNullOrWhiteSpace(_activeAiLowAlert.WindowLabel) ? "" : _activeAiLowAlert.WindowLabel;
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.aiLowQuota",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.AiLowQuota,
                    Priority = LiveActivityPriority.AiLowQuota,
                    Status = isRestored ? LiveActivityStatus.Success : LiveActivityStatus.Error,
                    Progress = Math.Clamp(_activeAiLowAlert.RemainingPercent / 100.0, 0.0, 1.0),
                    Title = isRestored
                        ? $"{_activeAiLowAlert.ProviderName} {winPrefix}额度已回满 100%"
                        : $"{_activeAiLowAlert.ProviderName} 仅剩 {_activeAiLowAlert.RemainingPercent}%",
                    CompactText = $"{_activeAiLowAlert.RemainingPercent}%",
                    Icon = "quota",
                    AccentHex = isRestored ? "#22C55E" : "#EF4444"
                });
            }

            var track = MusicService.Shared.CurrentTrack;
            if (track.HasTrack && track.IsPlaying)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.music",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Music,
                    Priority = LiveActivityPriority.Music,
                    Status = LiveActivityStatus.Running,
                    Title = string.IsNullOrWhiteSpace(track.Title) ? "正在播放" : track.Title,
                    CompactText = track.Artist ?? "",
                    Icon = "music",
                    AccentHex = "#38BDF8"
                });
            }

            if (timer.HasActiveTimer && !timer.IsCountdownCompleted)
            {
                var mode = timer.GetPrimaryClosedMode(nowUtc);
                bool isSw = mode == LingYuTimerMode.Stopwatch;
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.timer",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Timer,
                    Priority = LiveActivityPriority.Timer,
                    Status = LiveActivityStatus.Running,
                    Progress = isSw ? timer.GetStopwatchRingProgress(nowUtc) : timer.GetCountdownProgress(nowUtc),
                    Title = isSw ? $"秒表 {timer.GetClosedDisplayText(nowUtc)}" : $"倒计时 {timer.GetClosedDisplayText(nowUtc)}",
                    CompactText = timer.GetClosedDisplayText(nowUtc),
                    Icon = isSw ? "stopwatch" : "timer",
                    AccentHex = "#38BDF8"
                });
            }

            return list;
        }

        private bool ShouldShowSideBubble() =>
            !_isExpanded
            && !_isHiddenForFullscreen
            && _currentLiveSlots.Secondary != null
            && string.IsNullOrEmpty(_activeToastMessage)
            && !_activeImeBadge.HasValue;

        private static Color ParseLiveActivityColor(LiveActivityItem item, Color fallback)
        {
            switch (item.Status)
            {
                case LiveActivityStatus.Waiting: return Color.FromRgb(245, 158, 11);
                case LiveActivityStatus.Error: return Color.FromRgb(239, 68, 68);
                case LiveActivityStatus.Success: return Color.FromRgb(34, 197, 94);
                default:
                    try
                    {
                        if (!string.IsNullOrWhiteSpace(item.AccentHex) &&
                            ColorConverter.ConvertFromString(item.AccentHex) is Color c)
                        {
                            return c;
                        }
                    }
                    catch { }
                    return fallback;
            }
        }

        private string ResolveIconResourceKey(string key) => (key ?? "").ToLowerInvariant() switch
        {
            "music" or "audio" => "IconMusicNote",
            "timer" or "countdown" => "IconTimer",
            "stopwatch" or "clock" => "IconClock",
            "record" or "recording" => "IconRecord",
            "kvm" or "display" => "IconMonitor",
            "screenshot" or "camera" => "IconCapture",
            "convert" or "converter" => "IconConvert",
            "archive" or "zip" => "IconArchive",
            "transfer" or "send" => "IconWifi",
            "warning" or "alert" or "quota" => "IconWarning",
            "check" or "success" or "done" => "IconCheckCircle",
            "github" or "ci" or "build" => "IconGauge",
            "download" or "upload" or "network" => "IconWifi",
            "bell" or "notify" => "IconBell",
            _ => "IconBolt"
        };

        private void HideSideBubbleImmediate()
        {
            _isSideBubbleVisible = false;
            _lastSideBubbleX = double.NaN;
            _spring.Stop("bubble.x");
            _spring.Stop("bubble.scale");
            _spring.Stop("bubble.opacity");
            SideBubbleHost.Visibility = Visibility.Collapsed;
        }

        private void UpdateSideBubbleVisuals(DateTimeOffset nowUtc, Color fallbackAccent)
        {
            if (!ShouldShowSideBubble() || _currentLiveSlots.Secondary == null)
            {
                if (_isSideBubbleVisible || SideBubbleHost.Visibility == Visibility.Visible)
                {
                    HideSideBubbleImmediate();
                }
                return;
            }

            var item = _currentLiveSlots.Secondary;
            var accent = ParseLiveActivityColor(item, fallbackAccent);
            if (item.BuiltinKind == LiveActivityBuiltinKind.Timer)
            {
                var tMode = TimerService.Shared.GetPrimaryClosedMode(nowUtc);
                accent = TimerService.Shared.GetSemanticAccentColor(tMode, nowUtc);
            }
            var accentBrush = new SolidColorBrush(accent);

            double pillH = GetCollapsedPillHeight();
            double d = Math.Clamp(pillH - 2, 26, 32);
            SideBubbleHost.Width = d;
            SideBubbleHost.Height = d;
            SideBubbleHost.CornerRadius = new CornerRadius(d / 2.0);
            SideBubbleHost.BorderBrush = item.Status switch
            {
                LiveActivityStatus.Waiting => new SolidColorBrush(Color.FromArgb(215, 245, 158, 11)),
                LiveActivityStatus.Error => new SolidColorBrush(Color.FromArgb(215, 239, 68, 68)),
                LiveActivityStatus.Success => new SolidColorBrush(Color.FromArgb(200, 34, 197, 94)),
                _ => new SolidColorBrush(Color.FromArgb(38, 255, 255, 255))
            };

            // Outer progress ring (28x28 canvas)
            double? ringProgress = item.Progress;
            bool isStopwatch = false;
            if (item.BuiltinKind == LiveActivityBuiltinKind.Timer)
            {
                var mode = TimerService.Shared.GetPrimaryClosedMode(nowUtc);
                isStopwatch = mode == LingYuTimerMode.Stopwatch;
                ringProgress = isStopwatch
                    ? TimerService.Shared.GetStopwatchRingProgress(nowUtc)
                    : TimerService.Shared.GetCountdownProgress(nowUtc);
            }

            if (ringProgress.HasValue)
            {
                double clamped = Math.Clamp(ringProgress.Value, 0.03, 0.9999);
                SideBubbleRingTrack.Visibility = Visibility.Visible;
                SideBubbleRingArc.Visibility = Visibility.Visible;
                SideBubblePulseRing.Visibility = Visibility.Collapsed;
                SideBubbleRingArc.Stroke = accentBrush;
                SideBubbleRingArc.Data = isStopwatch
                    ? CalculatorTabView.BuildArcGeometry(14, 14, 12, Math.Max(0, clamped - 0.30), clamped)
                    : CalculatorTabView.BuildArcGeometry(14, 14, 12, 0, clamped);
            }
            else if (item.IsIndeterminate || item.Status == LiveActivityStatus.Waiting || item.BuiltinKind == LiveActivityBuiltinKind.Recording)
            {
                SideBubbleRingTrack.Visibility = Visibility.Collapsed;
                SideBubbleRingArc.Visibility = Visibility.Collapsed;
                SideBubblePulseRing.Visibility = Visibility.Visible;
                double wave = 0.5 + 0.5 * Math.Sin(nowUtc.ToUnixTimeMilliseconds() / 1000.0 * Math.PI * 2.0);
                SideBubblePulseRing.Stroke = new SolidColorBrush(Color.FromArgb((byte)(55 + 115 * wave), accent.R, accent.G, accent.B));
            }
            else
            {
                SideBubbleRingTrack.Visibility = Visibility.Collapsed;
                SideBubbleRingArc.Visibility = Visibility.Collapsed;
                SideBubblePulseRing.Visibility = Visibility.Collapsed;
            }

            // Center mini album art OR semantic vector icon
            var track = MusicService.Shared.CurrentTrack;
            if (item.BuiltinKind == LiveActivityBuiltinKind.Music && (track.AlbumArt ?? track.AppIcon) != null)
            {
                SideBubbleArtImage.Source = track.AlbumArt ?? track.AppIcon;
                SideBubbleArtHost.Visibility = Visibility.Visible;
                SideBubbleIcon.Visibility = Visibility.Collapsed;
            }
            else
            {
                SideBubbleArtHost.Visibility = Visibility.Collapsed;
                SideBubbleIcon.Visibility = Visibility.Visible;
                string iconKey = ResolveIconResourceKey(item.Icon);
                if (TryFindResource(iconKey) is Geometry geo)
                {
                    SideBubbleIcon.Data = geo;
                }
                SideBubbleIcon.Stroke = accentBrush;
            }

            // Overflow numeric badge when >=2 secondary activities are queued
            int queued = _currentLiveSlots.QueuedSecondary.Count;
            if (queued > 1)
            {
                SideBubbleBadge.Visibility = Visibility.Visible;
                SideBubbleBadgeText.Text = Math.Min(queued, 9).ToString();
            }
            else
            {
                SideBubbleBadge.Visibility = Visibility.Collapsed;
            }

            string tip = string.IsNullOrWhiteSpace(item.CompactText) || item.Title.Contains(item.CompactText)
                ? item.Title
                : $"{item.Title} · {item.CompactText}";
            SideBubbleHost.ToolTip = queued > 1
                ? $"{tip}\n单击切换为主胶囊 · 右键/滚轮切换活动（共 {queued} 项）"
                : $"{tip}\n单击切换为主胶囊";
        }

        private void UpdateSideBubblePosition(bool show, double mainPillWidth, double pillH)
        {
            if (!show)
            {
                if (_isSideBubbleVisible || SideBubbleHost.Visibility == Visibility.Visible)
                {
                    HideSideBubbleImmediate();
                }
                return;
            }

            double d = Math.Clamp(pillH - 2, 26, 32);
            double targetX = mainPillWidth / 2.0 + 8.0 + d / 2.0;
            double targetY = Math.Max(0, (pillH - d) / 2.0);
            SideBubbleTranslate.Y = targetY;

            // Ensure no legacy WPF BeginAnimation blocks spring-driven properties
            SideBubbleTranslate.BeginAnimation(TranslateTransform.XProperty, null);
            SideBubbleScale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
            SideBubbleScale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
            SideBubbleHost.BeginAnimation(OpacityProperty, null);

            if (!_isSideBubbleVisible || SideBubbleHost.Visibility != Visibility.Visible)
            {
                _isSideBubbleVisible = true;
                _lastSideBubbleX = targetX;
                SideBubbleHost.Visibility = Visibility.Visible;
                _spring.AnimateTo("bubble.x", targetX - 14.0, targetX, SpringSpec.Bubble,
                    v => SideBubbleTranslate.X = v, posEpsilon: 0.12, velEpsilon: 0.4, forceStartValue: targetX - 14.0);
                _spring.AnimateTo("bubble.scale", 0.65, 1.0, SpringSpec.Bubble,
                    v => { double s = Math.Clamp(v, 0.4, 1.25); SideBubbleScale.ScaleX = s; SideBubbleScale.ScaleY = s; },
                    posEpsilon: 0.002, velEpsilon: 0.01, forceStartValue: 0.65);
                _spring.AnimateTo("bubble.opacity", 0.0, 1.0, SpringSpec.Content,
                    v => SideBubbleHost.Opacity = Math.Clamp(v, 0.0, 1.0),
                    posEpsilon: 0.004, velEpsilon: 0.02, forceStartValue: 0.0);
            }
            else if (double.IsNaN(_lastSideBubbleX) || Math.Abs(_lastSideBubbleX - targetX) > 0.5)
            {
                _lastSideBubbleX = targetX;
                _spring.AnimateTo("bubble.x", SideBubbleTranslate.X, targetX, SpringSpec.Bubble,
                    v => SideBubbleTranslate.X = v, posEpsilon: 0.12, velEpsilon: 0.4);
            }
        }

        private void RenderExternalPrimaryBanner(LiveActivityItem item, Color fallbackAccent)
        {
            var accent = ParseLiveActivityColor(item, fallbackAccent);
            ClosedArtHost.Visibility = Visibility.Collapsed;
            ClosedStatusDot.Visibility = Visibility.Visible;
            ClosedStatusDot.Fill = new SolidColorBrush(accent);
            string badgeText = (item.Status == LiveActivityStatus.Running && item.StartedAt.HasValue)
                ? LiveActivityItem.FormatLiveElapsed(item.StartedAt.Value, DateTimeOffset.UtcNow)
                : item.CompactText;

            bool showProgressBar = item.Status == LiveActivityStatus.Running
                && (item.Progress.HasValue || string.Equals(item.Icon, "download", StringComparison.OrdinalIgnoreCase));

            if (showProgressBar)
            {
                string shortTitle = item.Title.Length > 18 ? item.Title[..16] + "…" : item.Title;
                ClosedBannerText.Text = shortTitle;
                ClosedBannerProgressTrack.Visibility = Visibility.Visible;
                double ratio = item.Progress.HasValue ? Math.Clamp(item.Progress.Value, 0.04, 1.0) : 0.35;
                ClosedBannerProgressFill.Width = Math.Max(6, 64.0 * ratio);
                ClosedBannerProgressFill.Background = new SolidColorBrush(accent);
                if (!string.IsNullOrWhiteSpace(badgeText))
                {
                    ClosedBannerProgressBadge.Text = badgeText;
                    ClosedBannerProgressBadge.Foreground = new SolidColorBrush(accent);
                    ClosedBannerProgressBadge.Visibility = Visibility.Visible;
                }
                else
                {
                    ClosedBannerProgressBadge.Visibility = Visibility.Collapsed;
                }
            }
            else
            {
                ClosedBannerProgressTrack.Visibility = Visibility.Collapsed;
                ClosedBannerProgressBadge.Visibility = Visibility.Collapsed;
                ClosedBannerText.Text = string.IsNullOrWhiteSpace(badgeText) || item.Title.Contains(badgeText)
                    ? item.Title
                    : $"{item.Title} · {badgeText}";
            }
            if (item.Status == LiveActivityStatus.Error)
            {
                ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
            }
            ClosedRightBadge.Visibility = Visibility.Collapsed;

            ClosedExternalActionsPanel.Children.Clear();
            if (item.Actions.Count > 0)
            {
                foreach (var act in item.Actions)
                {
                    Color btnColor = accent;
                    if (!string.IsNullOrWhiteSpace(act.AccentHex))
                    {
                        try
                        {
                            if (ColorConverter.ConvertFromString(act.AccentHex) is Color c) btnColor = c;
                        }
                        catch { }
                    }
                    var btn = new Button
                    {
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 20,
                        Padding = new Thickness(7, 0, 7, 0),
                        Margin = new Thickness(5, 0, 0, 0),
                        FontSize = 9.5,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = Brushes.White,
                        Background = new SolidColorBrush(Color.FromArgb(204, btnColor.R, btnColor.G, btnColor.B)),
                        Content = act.Label
                    };
                    var captured = act;
                    var capturedId = item.Id;
                    btn.Click += (_, ev) =>
                    {
                        ev.Handled = true;
                        SuppressHoverOpenAfterActionClick();
                        LiveActivityHub.Shared.PerformAction(captured, capturedId);
                    };
                    ClosedExternalActionsPanel.Children.Add(btn);
                }
                ClosedExternalActionsHost.Visibility = Visibility.Visible;
            }
        }

        private void OpenActivityDetail(LiveActivityItem item)
        {
            if (item.Source != LiveActivitySource.Builtin)
            {
                if (AiQuotaService.Shared.IsEnabled)
                {
                    AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                    AiQuotaService.Shared.DeckViewMode = AiQuotaDeckViewMode.Live;
                    SelectTab(NotchTab.MediaDeck);
                    MediaDeckView.RenderAiQuotaPanel();
                }
                SetExpanded(true);
                return;
            }

            switch (item.BuiltinKind)
            {
                case LiveActivityBuiltinKind.Recording:
                    SelectTab(NotchTab.Capture);
                    break;
                case LiveActivityBuiltinKind.Kvm:
                    AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.Controls;
                    SelectTab(NotchTab.MediaDeck);
                    break;
                case LiveActivityBuiltinKind.Archive:
                    ArchiveService.Shared.DismissClosedDoneBanner();
                    ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Archive;
                    SelectTab(NotchTab.Convert);
                    break;
                case LiveActivityBuiltinKind.Converter:
                    ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Convert;
                    SelectTab(NotchTab.Convert);
                    break;
                case LiveActivityBuiltinKind.TimerCompleted:
                case LiveActivityBuiltinKind.Timer:
                    SelectTab(NotchTab.Calculator);
                    CalculatorView.SwitchToTimerSubMode();
                    break;
                case LiveActivityBuiltinKind.AiLowQuota:
                    _activeAiLowAlert = null;
                    _aiAlertTimer.Stop();
                    AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                    SelectTab(NotchTab.MediaDeck);
                    break;
                case LiveActivityBuiltinKind.Music:
                    SelectTab(NotchTab.Home);
                    break;
            }
            SetExpanded(true);
        }

        private void OnSideBubbleMouseEnter(object sender, MouseEventArgs e)
        {
            // Strictly isolated from IslandShell hover: hovering side bubble NEVER triggers HoverToOpen!
            _spring.AnimateTo("bubble.scale", SideBubbleScale.ScaleX, 1.07, SpringSpec.Hover,
                v => { double s = Math.Clamp(v, 0.4, 1.25); SideBubbleScale.ScaleX = s; SideBubbleScale.ScaleY = s; },
                posEpsilon: 0.002, velEpsilon: 0.01);
        }

        private void OnSideBubbleMouseLeave(object sender, MouseEventArgs e)
        {
            _spring.AnimateTo("bubble.scale", SideBubbleScale.ScaleX, 1.0, SpringSpec.Hover,
                v => { double s = Math.Clamp(v, 0.4, 1.25); SideBubbleScale.ScaleX = s; SideBubbleScale.ScaleY = s; },
                posEpsilon: 0.002, velEpsilon: 0.01);
        }

        private void OnSideBubbleLeftClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            var secondary = _currentLiveSlots.Secondary;
            if (secondary == null) return;

            bool openDirectly = secondary.Status is LiveActivityStatus.Waiting or LiveActivityStatus.Error or LiveActivityStatus.Success
                || secondary.BuiltinKind is LiveActivityBuiltinKind.AiLowQuota or LiveActivityBuiltinKind.TimerCompleted;
            if (openDirectly)
            {
                OpenActivityDetail(secondary);
            }
            else
            {
                LiveActivityHub.Shared.SwapPrimaryWithSecondary(_currentLiveSlots);
            }
        }

        private void OnSideBubbleRightClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            var secondary = _currentLiveSlots.Secondary;
            if (secondary == null) return;

            var menu = new ContextMenu();
            var swapItem = new MenuItem { Header = "切换至主胶囊" };
            swapItem.Click += (_, _) => LiveActivityHub.Shared.SwapPrimaryWithSecondary(_currentLiveSlots);
            menu.Items.Add(swapItem);

            int queued = _currentLiveSlots.QueuedSecondary.Count;
            if (queued > 1)
            {
                var nextItem = new MenuItem { Header = $"切换下一个活动 ({queued})" };
                nextItem.Click += (_, _) => LiveActivityHub.Shared.CycleSecondary(1, queued);
                menu.Items.Add(nextItem);
            }

            if (secondary.Dismissible)
            {
                menu.Items.Add(new Separator());
                var dismissItem = new MenuItem { Header = "关闭此活动" };
                dismissItem.Click += (_, _) => LiveActivityHub.Shared.DismissActivity(secondary);
                menu.Items.Add(dismissItem);
            }

            menu.PlacementTarget = SideBubbleHost;
            menu.IsOpen = true;
        }

        private void OnSideBubbleMouseWheel(object sender, MouseWheelEventArgs e)
        {
            int queued = _currentLiveSlots.QueuedSecondary.Count;
            if (queued <= 1) return;
            e.Handled = true;
            LiveActivityHub.Shared.CycleSecondary(e.Delta > 0 ? -1 : 1, queued);
        }

        private void RenderClosedTimerMiniRing(bool leftHost, LingYuTimerMode mode, DateTimeOffset now)
        {
            var svc = TimerService.Shared;
            bool isSw = mode == LingYuTimerMode.Stopwatch;
            var accent = svc.GetSemanticAccentColor(mode, now);
            var accentBrush = new SolidColorBrush(accent);
            bool isCompleted = !isSw && svc.IsCountdownCompleted;
            bool isCritical = !isSw && svc.IsCountdownCritical(now);
            double progress = isSw ? svc.GetStopwatchRingProgress(now) : svc.GetCountdownProgress(now);

            double wave = (isCritical || isCompleted)
                ? 0.5 + 0.5 * Math.Sin(now.ToUnixTimeMilliseconds() / 1000.0 * Math.PI * 2.0)
                : 0;

            if (leftHost)
            {
                ClosedTimerLeftArc.Stroke = accentBrush;
                ClosedTimerLeftIcon.Stroke = accentBrush;
                ClosedTimerLeftIcon.Data = (Geometry)FindResource(isSw ? "IconClock" : "IconTimer");
                ClosedTimerLeftArc.Data = isSw
                    ? (progress > 0.002 ? CalculatorTabView.BuildArcGeometry(9, 9, 7.5, Math.Max(0, progress - 0.30), progress) : null)
                    : CalculatorTabView.BuildArcGeometry(9, 9, 7.5, 0, isCompleted ? 0.9999 : Math.Max(0.02, progress));
                ClosedTimerLeftHalo.Fill = new SolidColorBrush(Color.FromArgb(80, accent.R, accent.G, accent.B));
                ClosedTimerLeftHalo.Opacity = (isCritical || isCompleted) ? (0.15 + 0.65 * wave) : 0;
            }
            else
            {
                ClosedTimerMiniArc.Stroke = accentBrush;
                ClosedTimerMiniIcon.Stroke = accentBrush;
                ClosedTimerMiniIcon.Data = (Geometry)FindResource(isSw ? "IconClock" : "IconTimer");
                ClosedTimerMiniArc.Data = isSw
                    ? (progress > 0.002 ? CalculatorTabView.BuildArcGeometry(7.5, 7.5, 6.25, Math.Max(0, progress - 0.30), progress) : null)
                    : CalculatorTabView.BuildArcGeometry(7.5, 7.5, 6.25, 0, Math.Max(0.02, progress));
                ClosedTimerMiniHalo.Fill = new SolidColorBrush(Color.FromArgb(90, accent.R, accent.G, accent.B));
                ClosedTimerMiniHalo.Opacity = isCritical ? (0.15 + 0.65 * wave) : 0;
                ClosedTimerCoexistChip.Background = new SolidColorBrush(isCritical
                    ? Color.FromArgb((byte)(42 + 28 * wave), accent.R, accent.G, accent.B)
                    : Color.FromArgb(24, 255, 255, 255));
                ClosedTimerCoexistText.Foreground = isCritical ? accentBrush : Brushes.White;
                ClosedTimerCoexistText.Text = svc.GetClosedDisplayText(now);
            }
        }

        private void ClearLyricsMarqueeIfUnused(bool keepMarquee)
        {
            if (keepMarquee) return;
            if (_marqueeRenderingAttached || ClosedLyricsMarqueeHost.Visibility == Visibility.Visible || !string.IsNullOrEmpty(_marqueeActiveKey))
            {
                StopLyricsMarquee();
                ClosedLyricsMarqueeHost.Visibility = Visibility.Collapsed;
            }
        }

        private void UpdateClosedBanner()
        {
            double pillH = GetCollapsedPillHeight();
            var accent = ResolveAccentColor();
            var nowUtc = DateTimeOffset.UtcNow;
            HideClosedTimerElements();
            ClosedBannerText.Foreground = Brushes.White;
            bool keepingLyricsMarquee = false;

            // Resolve unified LiveActivityHub slots (preserving Music + Timer embedded coexistence)
            _currentLiveSlots = LiveActivityHub.Shared.ResolveSlots(
                CollectBuiltinLiveActivities(nowUtc),
                hideAiAgents: SettingsService.Shared.Current.AiQuotaEnabled && SettingsService.Shared.Current.AiEdgeHudEnabled && SettingsService.Shared.Current.AiEdgeHudShowAgents,
                preserveMusicTimerCoexistence: true);

            // Ephemeral high-priority toasts & IME flash stay immediately visible without altering activity queue
            if (!string.IsNullOrEmpty(_activeToastMessage))
            {
                ClearLyricsMarqueeIfUnused(false);
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94));
                ClosedBannerText.Text = _activeToastMessage;
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                HideSideBubbleImmediate();
                return;
            }

            if (_activeImeBadge.HasValue)
            {
                ClearLyricsMarqueeIfUnused(false);
                bool isZh = _activeImeBadge.Value == InputTargetLanguage.Chinese;
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(isZh ? Color.FromRgb(245, 158, 11) : Color.FromRgb(56, 189, 248));
                ClosedBannerText.Text = isZh ? "中 · 中文输入" : "EN · English";
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                HideSideBubbleImmediate();
                if (!_isExpanded && !SettingsService.Shared.Current.PeekModeEnabled)
                {
                    AnimateIslandSize(CollapsedPillWidth, pillH, Math.Min(18, pillH / 2.0));
                }
                return;
            }

            var primary = _currentLiveSlots.Primary;
            if (primary != null)
            {
                if (primary.Source != LiveActivitySource.Builtin)
                {
                    RenderExternalPrimaryBanner(primary, accent);
                }
                else
                {
                    switch (primary.BuiltinKind)
                    {
                        case LiveActivityBuiltinKind.Recording:
                            {
                                var rec = ScreenRecorderService.Shared;
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Visible;
                                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(239, 68, 68));
                                ClosedBannerText.Text = rec.IsFinalizing ? "正在保存录屏…" : $"录屏中 · {rec.FormattedElapsed}";
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                ClosedStopRecBtn.Visibility = rec.IsRecording ? Visibility.Visible : Visibility.Collapsed;
                                break;
                            }
                        case LiveActivityBuiltinKind.Kvm:
                            {
                                var kvm = KvmService.Shared;
                                bool controlling = kvm.IsControllingRemote;
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Visible;
                                ClosedStatusDot.Fill = new SolidColorBrush(controlling ? Color.FromRgb(34, 197, 94) : Color.FromRgb(56, 189, 248));
                                ClosedBannerText.Text = kvm.State switch
                                {
                                    KvmSessionState.ControllingRemote => $"正控 {kvm.ActivePeerName}",
                                    KvmSessionState.WaitingBoot => $"等待 {kvm.ActivePeerName} 上线…",
                                    KvmSessionState.ControlledByRemote => $"{kvm.ActivePeerName} 控中",
                                    _ => ""
                                };
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                ClosedKvmBtn.Visibility = Visibility.Visible;
                                ClosedKvmBtnText.Text = controlling ? "归还" : "释放";
                                ClosedKvmBtn.Background = new SolidColorBrush(controlling ? Color.FromArgb(196, 34, 197, 94) : Color.FromArgb(180, 56, 189, 248));
                                break;
                            }
                        case LiveActivityBuiltinKind.Archive:
                            {
                                var arch = ArchiveService.Shared;
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Visible;
                                ClosedStatusDot.Fill = new SolidColorBrush(arch.IsBusy ? accent : Color.FromRgb(34, 197, 94));
                                ClosedBannerText.Text = arch.IsBusy
                                    ? $"{(string.IsNullOrEmpty(arch.ActiveActionTitle) ? "归档中" : arch.ActiveActionTitle)} · {(int)Math.Round(arch.Progress * 100)}%"
                                    : (arch.ClosedDoneBanner ?? "");
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                break;
                            }
                        case LiveActivityBuiltinKind.Converter:
                            {
                                var conv = ConverterService.Shared;
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Visible;
                                ClosedStatusDot.Fill = new SolidColorBrush(accent);
                                ClosedBannerText.Text = $"转 {conv.ActiveTargetTitle} · {(int)Math.Round(conv.Progress * 100)}%";
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                break;
                            }
                        case LiveActivityBuiltinKind.TimerCompleted:
                            {
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Collapsed;
                                ClosedTimerLeftHost.Visibility = Visibility.Visible;
                                RenderClosedTimerMiniRing(leftHost: true, LingYuTimerMode.Countdown, nowUtc);
                                ClosedBannerText.Text = "倒计时结束 · 时间到";
                                ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                ClosedTimerExtendBtn.Visibility = Visibility.Visible;
                                ClosedTimerDismissBtn.Visibility = Visibility.Visible;
                                break;
                            }
                        case LiveActivityBuiltinKind.AiLowQuota:
                            {
                                if (_activeAiLowAlert != null)
                                {
                                    bool isRestored = _activeAiLowAlert.Kind == AiQuotaAlertKind.Restored;
                                    string winPrefix = string.IsNullOrWhiteSpace(_activeAiLowAlert.WindowLabel) ? "" : _activeAiLowAlert.WindowLabel;
                                    ClosedArtHost.Visibility = Visibility.Collapsed;
                                    ClosedStatusDot.Visibility = Visibility.Visible;
                                    ClosedStatusDot.Fill = new SolidColorBrush(isRestored
                                        ? Color.FromRgb(34, 197, 94)
                                        : Color.FromRgb(239, 68, 68));
                                    if (isRestored)
                                    {
                                        ClosedBannerText.Text = $"{_activeAiLowAlert.ProviderName} {winPrefix}额度已回满 100%";
                                        ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                                    }
                                    else
                                    {
                                        string hint = string.IsNullOrWhiteSpace(_activeAiLowAlert.ResetHint) ? "" : $" · {_activeAiLowAlert.ResetHint}";
                                        ClosedBannerText.Text = $"{_activeAiLowAlert.ProviderName} 仅剩 {_activeAiLowAlert.RemainingPercent}%{hint}";
                                        ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
                                    }
                                    ClosedRightBadge.Visibility = Visibility.Collapsed;
                                }
                                break;
                            }
                        case LiveActivityBuiltinKind.Music:
                            {
                                var track = MusicService.Shared.CurrentTrack;
                                var s = SettingsService.Shared.Current;
                                var timer = TimerService.Shared;
                                bool threeCap = ShouldUseThreeCapsuleMusicMode(track);
                                var art = track.AlbumArt ?? track.AppIcon;
                                if (!threeCap && art != null)
                                {
                                    ClosedAlbumArt.Source = art;
                                    ClosedArtHost.Visibility = Visibility.Visible;
                                    ClosedStatusDot.Visibility = Visibility.Collapsed;
                                }
                                else if (threeCap)
                                {
                                    // In 3-capsule mode, album art + title live in LeftMusicCapsule; center shows lyrics + waveform!
                                    ClosedArtHost.Visibility = Visibility.Collapsed;
                                    ClosedStatusDot.Visibility = Visibility.Collapsed;
                                }
                                else
                                {
                                    ClosedArtHost.Visibility = Visibility.Collapsed;
                                    ClosedStatusDot.Visibility = Visibility.Visible;
                                    ClosedStatusDot.Fill = new SolidColorBrush(accent);
                                }

                                string bannerText;
                                bool showingLyricsLine = s.EnableLyrics && s.ShowClosedLyrics
                                    && (!track.PositionUnavailable || LyricsService.Shared.CurrentLines.Count > 0);
                                double lineDur = 4.5;
                                if (showingLyricsLine)
                                {
                                    string line = LyricsService.Shared.GetActiveLine(track.PositionSeconds);
                                    bannerText = string.IsNullOrWhiteSpace(line) ? track.Title : line;
                                    lineDur = LyricsService.Shared.GetActiveLineDurationSeconds(track.PositionSeconds);
                                }
                                else
                                {
                                    bannerText = string.IsNullOrWhiteSpace(track.Artist) ? track.Title : $"{track.Title} · {track.Artist}";
                                }

                                bool timerCoexist = timer.HasActiveTimer && !timer.IsCountdownCompleted;
                                keepingLyricsMarquee = UpdateClosedLyricsDisplay(
                                    bannerText,
                                    enableMarquee: showingLyricsLine && s.EnableLyricsMarquee && track.IsPlaying,
                                    lineDurationSec: lineDur,
                                    timerCoexist: timerCoexist);

                                // Preserve Music + Timer embedded coexistence chip on the right side
                                if (timerCoexist)
                                {
                                    var mode = timer.GetPrimaryClosedMode(nowUtc);
                                    ClosedRightBadge.Visibility = Visibility.Collapsed;
                                    ClosedWaveBarsHost.Visibility = Visibility.Collapsed;
                                    SetSpectrum(false);
                                    ClosedTimerCoexistChip.Visibility = Visibility.Visible;
                                    RenderClosedTimerMiniRing(leftHost: false, mode, nowUtc);
                                }
                                else
                                {
                                    ClosedRightBadge.Visibility = Visibility.Collapsed;
                                    ClosedWaveBarsHost.Visibility = Visibility.Visible;
                                    SetSpectrum(track.IsPlaying);
                                }
                                break;
                            }
                        case LiveActivityBuiltinKind.Timer:
                            {
                                var timer = TimerService.Shared;
                                var mode = timer.GetPrimaryClosedMode(nowUtc);
                                bool isSw = mode == LingYuTimerMode.Stopwatch;
                                bool isCrit = !isSw && timer.IsCountdownCritical(nowUtc);
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Collapsed;
                                ClosedTimerLeftHost.Visibility = Visibility.Visible;
                                RenderClosedTimerMiniRing(leftHost: true, mode, nowUtc);
                                string label = isSw ? "秒表" : (timer.IsCountdownPaused ? "已暂停" : "倒计时");
                                ClosedBannerText.Text = $"{label}  {timer.GetClosedDisplayText(nowUtc)}";
                                if (isCrit)
                                {
                                    ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
                                }
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                break;
                            }
                    }
                }

                ClearLyricsMarqueeIfUnused(keepingLyricsMarquee);
                UpdateSideBubbleVisuals(nowUtc, accent);
                if (!_isExpanded) ApplyCollapsedAppearance();
                UpdateClosedTimerLoop();
                UpdateAlbumAmbientGlow();
                return;
            }

            ClearLyricsMarqueeIfUnused(false);
            HideSideBubbleImmediate();
            UpdateAlbumAmbientGlow();

            var idleAiItems = AiQuotaService.Shared.GetIdleMiniRingSnapshots();
            if (idleAiItems.Count > 0)
            {
                var s = SettingsService.Shared.Current;
                double thresh = Math.Clamp(s.AiQuotaAlertThreshold, 5, 50);
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Collapsed;
                ClosedBannerText.Visibility = Visibility.Collapsed;
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                ClosedAiIdleRingsPanel.Children.Clear();
                ClosedAiIdleRingsPanel.Visibility = Visibility.Visible;

                foreach (var ai in idleAiItems)
                {
                    bool low = ai.LowestRemainingPercent <= thresh;
                    Color col = low ? Color.FromRgb(239, 68, 68) : AiQuotaService.GetBrandColor(ai.ProviderId);
                    var chip = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(4, 0, 4, 0) };
                    var miniCanvas = new Canvas { Width = 14, Height = 14, Margin = new Thickness(0, 0, 3, 0) };
                    var trk = new System.Windows.Shapes.Ellipse { Width = 12, Height = 12, Stroke = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)), StrokeThickness = 1.8 };
                    Canvas.SetLeft(trk, 1);
                    Canvas.SetTop(trk, 1);
                    miniCanvas.Children.Add(trk);
                    miniCanvas.Children.Add(new System.Windows.Shapes.Path
                    {
                        Stroke = new SolidColorBrush(col),
                        StrokeThickness = 2.0,
                        StrokeStartLineCap = PenLineCap.Round,
                        StrokeEndLineCap = PenLineCap.Round,
                        Data = CalculatorTabView.BuildArcGeometry(7, 7, 6, 0, Math.Clamp(ai.LowestRemainingPercent / 100.0, 0.04, 0.9999))
                    });
                    chip.Children.Add(miniCanvas);
                    chip.Children.Add(new TextBlock
                    {
                        Text = $"{Math.Round(ai.LowestRemainingPercent):0}%",
                        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                        FontSize = 9.5,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = new SolidColorBrush(low ? Color.FromRgb(248, 113, 113) : Color.FromArgb(220, 255, 255, 255)),
                        VerticalAlignment = VerticalAlignment.Center
                    });
                    ClosedAiIdleRingsPanel.Children.Add(chip);
                }

                if (!_isExpanded && !s.PeekModeEnabled)
                {
                    AnimateIslandSize(Math.Max(CollapsedPillWidth, idleAiItems.Count * 54 + 28), pillH, Math.Min(18, pillH / 2.0));
                }
                UpdateClosedTimerLoop();
                return;
            }

            if (HasAnyIdleMicroWidget())
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Collapsed;
                ClosedBannerText.Visibility = Visibility.Collapsed;
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                var sMicro = SettingsService.Shared.Current;
                RenderMicroWidgetSlots(ClosedMicroWidgetsPanel, sMicro.ClosedNotchLeftMicroWidget, sMicro.ClosedNotchRightMicroWidget);
                ClosedMicroWidgetsPanel.Visibility = Visibility.Visible;
                if (!_isExpanded) ApplyCollapsedAppearance();
                UpdateClosedTimerLoop();
                return;
            }

            ClosedArtHost.Visibility = Visibility.Collapsed;
            ClosedStatusDot.Visibility = LanTransferService.Shared.IsRunning ? Visibility.Visible : Visibility.Collapsed;
            ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94));
            ClosedBannerText.Text = "";
            ClosedRightBadge.Visibility = Visibility.Collapsed;

            if (!_isExpanded) ApplyCollapsedAppearance();
            UpdateClosedTimerLoop();
        }
    }
}
