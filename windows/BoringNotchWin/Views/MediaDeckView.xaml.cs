using System;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Controls;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class MediaDeckView : UserControl
    {
        private readonly DispatcherTimer _refreshTimer;
        private readonly Action _kvmStateHandler;
        private readonly Action _aiQuotaStateHandler;
        private readonly Action<int, bool> _ddcVolumeHandler;

        public event Action<string?>? OpenSettingsRequested;
        private bool _draggingBrightness;
        private bool _draggingContrast;
        private bool _draggingMaster;
        private string? _draggingAppKey;
        private bool _isRefreshingAudio;
        private bool _isRefreshingDisplay;
        private bool _scheduledDdcRetry;
        private bool _userPickedInputLocally;
        private string _selectedKvmPeerId = "";

        private sealed record DeckKvmEntry(
            string PeerId,
            string DeviceName,
            bool IsPaired,
            bool IsOnline,
            KvmTrustedPeerRecord? Trusted,
            KvmDiscoveredPeerRecord? Discovered);

        public MediaDeckView()
        {
            InitializeComponent();

            BrightnessSlider.EditingChanged += e => _draggingBrightness = e;
            BrightnessSlider.UserValueChanged += v =>
            {
                int p = (int)Math.Round(v);
                BrightnessValueText.Text = $"{p}%";
                DisplayControlService.Shared.SetBrightness(p);
            };

            ContrastSlider.EditingChanged += e => _draggingContrast = e;
            ContrastSlider.UserValueChanged += v =>
            {
                int p = (int)Math.Round(v);
                ContrastValueText.Text = $"{p}%";
                DisplayControlService.Shared.SetContrast(p);
            };

            MasterVolumeSlider.EditingChanged += e => _draggingMaster = e;
            MasterVolumeSlider.UserValueChanged += v =>
            {
                int p = (int)Math.Round(v);
                MasterVolumeText.Text = $"{p}%";
                AudioControlService.Shared.SetMasterVolume(p);
            };

            _refreshTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1400) };
            // Only poll audio on timer; DDC I2C refresh runs on open & explicit actions to avoid 4x I2C roundtrips every 1.4s
            _refreshTimer.Tick += async (_, _) => await RefreshAudioOnlyAsync();

            IsVisibleChanged += async (_, e) =>
            {
                if ((bool)e.NewValue)
                {
                    _scheduledDdcRetry = false;
                    RenderDeckSubModeChrome();
                    if (AiQuotaService.Shared.IsEnabled && AiQuotaService.Shared.ActiveDeckSubMode == MediaDeckSubMode.AiQuota)
                    {
                        RenderAiQuotaPanel();
                        _ = AiQuotaService.Shared.RefreshNowAsync(force: false);
                    }
                    else
                    {
                        RenderDisplayState(DisplayControlService.Shared.GetStateSnapshot());
                        RenderKvmStrip();
                        await RefreshAllAsync();
                        _refreshTimer.Start();
                    }
                }
                else
                {
                    _refreshTimer.Stop();
                }
            };

            _kvmStateHandler = () => Dispatcher.BeginInvoke(RenderKvmStrip);
            KvmService.Shared.StateChanged += _kvmStateHandler;
            _aiQuotaStateHandler = () => Dispatcher.BeginInvoke(() =>
            {
                RenderDeckSubModeChrome();
                if (IsVisible && AiQuotaService.Shared.IsEnabled && AiQuotaService.Shared.ActiveDeckSubMode == MediaDeckSubMode.AiQuota)
                {
                    RenderAiQuotaPanel();
                }
            });
            AiQuotaService.Shared.StateChanged += _aiQuotaStateHandler;
            RenderDeckSubModeChrome();
            _ddcVolumeHandler = (vol, muted) => Dispatcher.BeginInvoke(() =>
            {
                if (_draggingMaster) return;
                bool mutedOrZero = muted || vol == 0;
                MasterVolumeIcon.Data = (Geometry)FindResource(mutedOrZero ? "IconMute" : "IconVolume");
                MasterVolumeIcon.Stroke = new SolidColorBrush(mutedOrZero ? Color.FromRgb(248, 113, 113) : Color.FromArgb(240, 255, 255, 255));
                MasterVolumeSlider.Value = muted ? 0 : vol;
                MasterVolumeText.Text = $"DDC {(muted ? 0 : vol)}%";
            });
            AudioControlService.Shared.DdcVolumeChanged += _ddcVolumeHandler;
            Unloaded += (_, _) =>
            {
                _refreshTimer.Stop();
                KvmService.Shared.StateChanged -= _kvmStateHandler;
                AiQuotaService.Shared.StateChanged -= _aiQuotaStateHandler;
                AudioControlService.Shared.DdcVolumeChanged -= _ddcVolumeHandler;
            };
            RenderDisplayState(DisplayControlService.Shared.GetStateSnapshot());
            RenderKvmStrip();
        }

        public async Task RefreshAudioOnlyAsync()
        {
            if (_isRefreshingAudio) return;
            _isRefreshingAudio = true;
            try
            {
                var audio = await AudioControlService.Shared.RefreshAsync();
                RenderAudioState(audio);
            }
            catch { }
            finally
            {
                _isRefreshingAudio = false;
            }
        }

        public async Task RefreshDisplayOnlyAsync()
        {
            if (_isRefreshingDisplay) return;
            _isRefreshingDisplay = true;
            try
            {
                var display = await DisplayControlService.Shared.RefreshAsync();
                RenderDisplayState(display);

                // If monitor I2C was still settling (e.g. just switched back from Mac or woke from sleep),
                // automatically run one delayed re-probe while MediaDeck remains open.
                if (!display.SupportsDdc && IsVisible && !_scheduledDdcRetry)
                {
                    _scheduledDdcRetry = true;
                    _ = Task.Run(async () =>
                    {
                        await Task.Delay(1600).ConfigureAwait(false);
                        _ = Dispatcher.BeginInvoke(async () =>
                        {
                            if (IsVisible) await RefreshDisplayOnlyAsync();
                        });
                    });
                }
            }
            catch { }
            finally
            {
                _isRefreshingDisplay = false;
            }
        }

        public async Task RefreshAllAsync()
        {
            await Task.WhenAll(RefreshDisplayOnlyAsync(), RefreshAudioOnlyAsync());
        }

        private async void OnDdcBadgeClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            DdcBadgeText.Text = "检测中";
            DdcBadgeText.Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252));
            DdcBadgeBorder.Background = new SolidColorBrush(Color.FromArgb(46, 56, 189, 248));
            _scheduledDdcRetry = true;
            await RefreshDisplayOnlyAsync();
        }

        internal int InputButtonsCount => InputButtonsPanel.Children.Count;

        internal bool AreAllInputButtonsEnabled =>
            InputButtonsPanel.Children.Count > 0 &&
            InputButtonsPanel.Children.OfType<Button>().All(b => b.IsEnabled);

        private void RenderDisplayState(DisplayState d)
        {
            DisplayNameText.Text = d.DisplayName;
            DdcBadgeText.Text = d.SupportsDdc ? "DDC" : "软调";
            DdcBadgeText.Foreground = new SolidColorBrush(d.SupportsDdc ? Color.FromRgb(74, 222, 128) : Color.FromRgb(251, 146, 60));
            DdcBadgeBorder.Background = new SolidColorBrush(d.SupportsDdc ? Color.FromArgb(40, 34, 197, 94) : Color.FromArgb(40, 245, 158, 11));

            if (!_draggingBrightness)
            {
                BrightnessSlider.Value = d.Brightness;
                BrightnessValueText.Text = $"{d.Brightness}%";
            }

            ContrastRow.Opacity = d.SupportsDdc ? 1.0 : 0.35;
            ContrastSlider.IsEnabled = d.SupportsDdc;
            if (!_draggingContrast)
            {
                ContrastSlider.Value = d.Contrast;
                ContrastValueText.Text = $"{d.Contrast}%";
            }

            // Night & KeepAwake visual states
            NightBtnLabel.Text = DisplayState.NightPresetLabel(d.NightPreset);
            NightBtnLabel.Visibility = d.NightModeEnabled ? Visibility.Visible : Visibility.Collapsed;
            NightIconPath.Fill = new SolidColorBrush(d.NightModeEnabled ? Color.FromRgb(251, 191, 36) : Color.FromRgb(142, 142, 147));
            NightToggleBtn.Background = new SolidColorBrush(d.NightModeEnabled ? Color.FromArgb(46, 245, 158, 11) : Color.FromArgb(18, 255, 255, 255));
            NightToggleBtn.Foreground = new SolidColorBrush(d.NightModeEnabled ? Color.FromRgb(251, 191, 36) : Color.FromArgb(190, 255, 255, 255));
            NightCycleBtn.Visibility = d.NightModeEnabled ? Visibility.Visible : Visibility.Collapsed;

            KeepAwakeBtn.Background = new SolidColorBrush(d.KeepAwakeEnabled ? Color.FromArgb(46, 250, 204, 21) : Color.FromArgb(18, 255, 255, 255));
            KeepAwakeIconPath.Stroke = new SolidColorBrush(d.KeepAwakeEnabled ? Color.FromRgb(253, 224, 71) : Color.FromRgb(142, 142, 147));

            // Input Source Buttons (ALWAYS crisp, visible & clickable even if VCP 0x10 brightness probe transiently failed / HDR active!)
            InputSourceRow.Opacity = 1.0;
            InputButtonsPanel.Children.Clear();
            foreach (var opt in DisplayState.StandardInputs)
            {
                bool active = (d.SupportsDdc || _userPickedInputLocally) && d.InputSource == opt.VcpCode;
                var btn = new Button
                {
                    Content = opt.Label,
                    Style = (Style)FindResource("NotchSegmentButton"),
                    Height = 21,
                    Padding = new Thickness(7, 0, 7, 0),
                    FontSize = 9.5,
                    Margin = new Thickness(3, 0, 0, 0),
                    IsEnabled = true,
                    Background = new SolidColorBrush(active ? Color.FromArgb(78, 56, 189, 248) : Color.FromArgb(36, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(active ? Color.FromArgb(180, 56, 189, 248) : Color.FromArgb(44, 255, 255, 255)),
                    BorderThickness = new Thickness(active ? 0.9 : 0.7),
                    Foreground = new SolidColorBrush(active ? Colors.White : Color.FromArgb(228, 255, 255, 255)),
                    FontWeight = active ? FontWeights.SemiBold : FontWeights.Medium,
                    ToolTip = d.SupportsDdc
                        ? $"切换显示器信号源到 {opt.Label}"
                        : $"尝试通过 DDC/CI 切换显示器信号源到 {opt.Label}"
                };
                int code = opt.VcpCode;
                btn.Click += (_, _) =>
                {
                    _userPickedInputLocally = true;
                    DisplayControlService.Shared.SetInputSource(code);
                    RenderDisplayState(DisplayControlService.Shared.GetStateSnapshot());
                };
                InputButtonsPanel.Children.Add(btn);
            }
            RenderKvmStrip();
        }

        private System.Collections.Generic.List<DeckKvmEntry> BuildKvmEntries()
        {
            var kvm = KvmService.Shared;
            var cfg = kvm.Config;
            string pref = cfg.PreferredPeerId ?? "";
            var discoveredList = kvm.DiscoveredPeers;
            var result = new System.Collections.Generic.List<DeckKvmEntry>();

            var sortedTrusted = cfg.TrustedPeers.Values
                .OrderByDescending(p => string.Equals(p.PeerId, pref, StringComparison.OrdinalIgnoreCase))
                .ThenByDescending(p => kvm.IsPeerOnline(p.PeerId))
                .ThenBy(p => p.DeviceName, StringComparer.OrdinalIgnoreCase);

            foreach (var tp in sortedTrusted)
            {
                var disc = discoveredList.FirstOrDefault(d => string.Equals(d.PeerId, tp.PeerId, StringComparison.OrdinalIgnoreCase));
                result.Add(new DeckKvmEntry(tp.PeerId, tp.DeviceName, true, kvm.IsPeerOnline(tp.PeerId), tp, disc));
            }

            foreach (var up in discoveredList
                         .Where(d => !kvm.IsPeerTrusted(d.PeerId))
                         .OrderBy(d => d.DeviceName, StringComparer.OrdinalIgnoreCase))
            {
                result.Add(new DeckKvmEntry(up.PeerId, up.DeviceName, false, true, null, up));
            }
            return result;
        }

        private DeckKvmEntry? ResolveSelectedKvmEntry(System.Collections.Generic.List<DeckKvmEntry> entries)
        {
            if (!string.IsNullOrWhiteSpace(_selectedKvmPeerId))
            {
                var matched = entries.FirstOrDefault(e => string.Equals(e.PeerId, _selectedKvmPeerId, StringComparison.OrdinalIgnoreCase));
                if (matched != null) return matched;
            }
            var primary = KvmService.Shared.PrimaryTargetPeer;
            if (primary != null)
            {
                var matched = entries.FirstOrDefault(e => string.Equals(e.PeerId, primary.PeerId, StringComparison.OrdinalIgnoreCase));
                if (matched != null) return matched;
            }
            return entries.FirstOrDefault();
        }

        private void RenderKvmStrip()
        {
            var kvm = KvmService.Shared;
            var cfg = kvm.Config;
            KvmStripRow.Visibility = cfg.Enabled ? Visibility.Visible : Visibility.Collapsed;
            if (!cfg.Enabled) return;

            var entries = BuildKvmEntries();
            var selected = ResolveSelectedKvmEntry(entries);

            // Show multi-peer horizontal selector whenever >= 2 LAN peers exist (paired + unpaired roommates!)
            if (!kvm.IsActiveSession && entries.Count >= 2)
            {
                KvmPeersScroll.Visibility = Visibility.Visible;
                KvmPeersPanel.Children.Clear();
                foreach (var entry in entries)
                {
                    bool isSel = selected != null && string.Equals(selected.PeerId, entry.PeerId, StringComparison.OrdinalIgnoreCase);
                    var dotColor = entry.IsPaired
                        ? (entry.IsOnline ? Color.FromRgb(34, 197, 94) : Color.FromRgb(142, 142, 147))
                        : Color.FromRgb(245, 158, 11);

                    var content = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                    content.Children.Add(new Ellipse
                    {
                        Width = 5,
                        Height = 5,
                        Fill = new SolidColorBrush(dotColor),
                        Margin = new Thickness(0, 0, 3.5, 0),
                        VerticalAlignment = VerticalAlignment.Center
                    });
                    content.Children.Add(new TextBlock
                    {
                        Text = entry.IsPaired ? entry.DeviceName : $"{entry.DeviceName} · 未配",
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 8.8,
                        FontWeight = isSel ? FontWeights.SemiBold : FontWeights.Medium,
                        VerticalAlignment = VerticalAlignment.Center
                    });

                    var btn = new Button
                    {
                        Content = content,
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 18,
                        Padding = new Thickness(6.5, 0, 6.5, 0),
                        Margin = new Thickness(0, 0, 4, 0),
                        Background = new SolidColorBrush(isSel
                            ? (entry.IsPaired ? Color.FromArgb(72, 56, 189, 248) : Color.FromArgb(72, 245, 158, 11))
                            : Color.FromArgb(18, 255, 255, 255)),
                        BorderBrush = new SolidColorBrush(isSel
                            ? (entry.IsPaired ? Color.FromArgb(165, 56, 189, 248) : Color.FromArgb(165, 245, 158, 11))
                            : Colors.Transparent),
                        BorderThickness = new Thickness(isSel ? 0.75 : 0),
                        Foreground = new SolidColorBrush(isSel
                            ? Colors.White
                            : (entry.IsPaired ? Color.FromArgb(195, 255, 255, 255) : Color.FromRgb(251, 191, 36))),
                        ToolTip = entry.IsPaired
                            ? $"选择已配对设备：{entry.DeviceName}"
                            : $"选择未配对设备：{entry.DeviceName}（点下方配对）"
                    };

                    var captured = entry;
                    btn.Click += (_, _) =>
                    {
                        _selectedKvmPeerId = captured.PeerId;
                        if (captured.IsPaired)
                        {
                            KvmService.Shared.SetPreferredPeer(captured.PeerId);
                        }
                        RenderKvmStrip();
                    };
                    KvmPeersPanel.Children.Add(btn);
                }
            }
            else
            {
                KvmPeersScroll.Visibility = Visibility.Collapsed;
                KvmPeersPanel.Children.Clear();
            }

            // Status dot & short text
            if (kvm.State == KvmSessionState.ControllingRemote)
            {
                KvmStatusDot.Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94));
                KvmStatusText.Text = $"正控 {kvm.ActivePeerName}";
            }
            else if (kvm.State == KvmSessionState.WaitingBoot)
            {
                KvmStatusDot.Fill = new SolidColorBrush(Color.FromRgb(250, 204, 21));
                KvmStatusText.Text = $"等待 {kvm.ActivePeerName} 上线…";
            }
            else if (kvm.State == KvmSessionState.ControlledByRemote)
            {
                KvmStatusDot.Fill = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                KvmStatusText.Text = $"{kvm.ActivePeerName} 控中";
            }
            else if (selected != null && selected.IsPaired)
            {
                KvmStatusDot.Fill = new SolidColorBrush(selected.IsOnline ? Color.FromRgb(34, 197, 94) : Color.FromRgb(142, 142, 147));
                KvmStatusText.Text = selected.IsOnline ? $"键鼠 · {selected.DeviceName}" : $"{selected.DeviceName} (离线)";
            }
            else if (selected != null)
            {
                KvmStatusDot.Fill = new SolidColorBrush(Color.FromRgb(245, 158, 11));
                KvmStatusText.Text = $"未配对 · {selected.DeviceName}";
            }
            else
            {
                KvmStatusDot.Fill = new SolidColorBrush(Color.FromArgb(110, 255, 255, 255));
                KvmStatusText.Text = "跨机键鼠 · 待发现";
            }

            // Action button — explicit Tag separates "release" vs "control:<id>" vs "pair:<id>"
            if (kvm.IsActiveSession)
            {
                KvmActionBtn.Visibility = Visibility.Visible;
                KvmActionBtn.Tag = "release";
                KvmActionBtn.Content = kvm.IsControllingRemote ? "归还" : "释放";
                KvmActionBtn.Foreground = new SolidColorBrush(Colors.White);
                KvmActionBtn.Background = new SolidColorBrush(Color.FromArgb(190, 34, 197, 94));
            }
            else if (selected != null && selected.Trusted != null)
            {
                KvmActionBtn.Visibility = Visibility.Visible;
                KvmActionBtn.Tag = $"control:{selected.PeerId}";
                KvmActionBtn.Content = "接管";
                KvmActionBtn.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                KvmActionBtn.Background = new SolidColorBrush(Color.FromArgb(46, 34, 197, 94));
            }
            else if (selected != null && selected.Discovered != null)
            {
                KvmActionBtn.Visibility = Visibility.Visible;
                KvmActionBtn.Tag = $"pair:{selected.PeerId}";
                KvmActionBtn.Content = "配对";
                KvmActionBtn.Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60));
                KvmActionBtn.Background = new SolidColorBrush(Color.FromArgb(46, 245, 158, 11));
            }
            else
            {
                KvmActionBtn.Visibility = Visibility.Collapsed;
            }

            // Display-switch link pill
            bool linked = cfg.LinkDisplaySwitch;
            KvmLinkToggleBtn.Background = new SolidColorBrush(linked ? Color.FromArgb(46, 56, 189, 248) : Color.FromArgb(16, 255, 255, 255));
            KvmLinkToggleBtn.Foreground = new SolidColorBrush(linked ? Color.FromRgb(56, 189, 248) : Color.FromRgb(142, 142, 147));
            KvmLinkIcon.Stroke = new SolidColorBrush(linked ? Color.FromRgb(56, 189, 248) : Color.FromRgb(142, 142, 147));
        }

        private void OnKvmActionClick(object sender, RoutedEventArgs e)
        {
            string tag = KvmActionBtn.Tag as string ?? "";
            if (string.Equals(tag, "release", StringComparison.Ordinal))
            {
                KvmService.Shared.ReleaseControlOnly();
            }
            else if (tag.StartsWith("control:", StringComparison.Ordinal))
            {
                string id = tag.Substring("control:".Length);
                if (KvmService.Shared.Config.TrustedPeers.TryGetValue(id, out var tp))
                {
                    KvmService.Shared.StartControllingPeer(tp, waitForBoot: !KvmService.Shared.IsPeerOnline(tp.PeerId), switchDisplayIfLinked: true);
                }
                else
                {
                    KvmService.Shared.StartPrimaryControl();
                }
            }
            else if (tag.StartsWith("pair:", StringComparison.Ordinal))
            {
                string id = tag.Substring("pair:".Length);
                var disc = KvmService.Shared.DiscoveredPeers.FirstOrDefault(p => string.Equals(p.PeerId, id, StringComparison.OrdinalIgnoreCase));
                if (disc != null)
                {
                    _ = KvmService.Shared.PairWithPeerAsync(disc);
                }
                else
                {
                    KvmService.Shared.StartPrimaryControl();
                }
            }
            else
            {
                KvmService.Shared.StartPrimaryControl();
            }
        }

        private void OnKvmLinkToggleClick(object sender, RoutedEventArgs e)
        {
            var cfg = KvmService.Shared.Config;
            cfg.LinkDisplaySwitch = !cfg.LinkDisplaySwitch;
            KvmService.Shared.SaveConfigAndNotify();
            RenderKvmStrip();
        }

        private void RenderAudioState(AudioState a)
        {
            // Output Device Pills (exact macOS MediaDeckView pills with subtle active border)
            OutputDevicesPanel.Children.Clear();
            foreach (var dev in a.Devices)
            {
                var btn = new Button
                {
                    Content = dev.ShortName,
                    Style = (Style)FindResource("NotchPillButton"),
                    MinHeight = 21,
                    Padding = new Thickness(9, 2, 9, 2),
                    FontSize = 10,
                    Margin = new Thickness(0, 0, 5, 0),
                    Background = new SolidColorBrush(dev.IsDefault ? Color.FromArgb(46, 255, 255, 255) : Color.FromArgb(15, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(dev.IsDefault ? Color.FromArgb(72, 255, 255, 255) : Colors.Transparent),
                    BorderThickness = new Thickness(dev.IsDefault ? 0.7 : 0),
                    Foreground = new SolidColorBrush(dev.IsDefault ? Colors.White : Color.FromRgb(142, 142, 147)),
                    FontWeight = dev.IsDefault ? FontWeights.SemiBold : FontWeights.Normal,
                    ToolTip = $"切换默认输出到：{dev.Name}"
                };
                string id = dev.Id;
                btn.Click += async (_, _) =>
                {
                    AudioControlService.Shared.SelectOutputDevice(id);
                    await Task.Delay(180);
                    await RefreshAllAsync();
                };
                OutputDevicesPanel.Children.Add(btn);
            }

            // Master Volume
            bool mutedOrZero = a.IsMuted || a.MasterVolume == 0;
            MasterVolumeIcon.Data = (Geometry)FindResource(mutedOrZero ? "IconMute" : "IconVolume");
            MasterVolumeIcon.Stroke = new SolidColorBrush(mutedOrZero ? Color.FromRgb(248, 113, 113) : Color.FromArgb(240, 255, 255, 255));
            if (!_draggingMaster)
            {
                MasterVolumeSlider.Value = a.MasterVolume;
                MasterVolumeText.Text = a.UsingDdcVolumeBridge ? $"DDC {a.MasterVolume}%" : $"{a.MasterVolume}%";
            }

            // Per-App Volume Sessions (avoid rebuilding while dragging a slider!)
            if (_draggingAppKey != null) return;

            if (a.AppSessions.Count == 0)
            {
                EmptyAppsHint.Visibility = Visibility.Visible;
                AppSessionsScroll.Visibility = Visibility.Collapsed;
                return;
            }

            EmptyAppsHint.Visibility = Visibility.Collapsed;
            AppSessionsScroll.Visibility = Visibility.Visible;
            AppSessionsPanel.Children.Clear();

            foreach (var session in a.AppSessions)
            {
                var row = new Grid { Margin = new Thickness(0, 1.5, 4, 1.5), Height = 21 };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(80) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(32) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(22) });

                // App icon (rounded 3.5px like macOS AppVolumeRow, zero emoji fallback)
                if (session.Icon != null)
                {
                    var iconFrame = new Border
                    {
                        Width = 15,
                        Height = 15,
                        CornerRadius = new CornerRadius(3.5),
                        ClipToBounds = true,
                        VerticalAlignment = VerticalAlignment.Center,
                        HorizontalAlignment = HorizontalAlignment.Left,
                        Opacity = session.IsMuted ? 0.35 : 1.0,
                        Child = new Image { Source = session.Icon, Stretch = Stretch.Uniform }
                    };
                    Grid.SetColumn(iconFrame, 0);
                    row.Children.Add(iconFrame);
                }
                else
                {
                    var notePath = new Path
                    {
                        Data = (Geometry)FindResource("IconMusicNote"),
                        Stroke = new SolidColorBrush(session.IsMuted ? Color.FromRgb(142, 142, 147) : Color.FromRgb(56, 189, 248)),
                        StrokeThickness = 1.8,
                        Stretch = Stretch.Uniform,
                        Width = 11,
                        Height = 11,
                        VerticalAlignment = VerticalAlignment.Center,
                        HorizontalAlignment = HorizontalAlignment.Left
                    };
                    Grid.SetColumn(notePath, 0);
                    row.Children.Add(notePath);
                }

                var nameTxt = new TextBlock
                {
                    Text = session.AppName,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(session.IsMuted ? Color.FromRgb(142, 142, 147) : Color.FromArgb(232, 255, 255, 255)),
                    FontWeight = session.VolumePercent < 100 && !session.IsMuted ? FontWeights.SemiBold : FontWeights.Normal,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(2, 0, 6, 0),
                    ToolTip = session.AppName
                };
                Grid.SetColumn(nameTxt, 1);
                row.Children.Add(nameTxt);

                bool adjusted = session.VolumePercent < 100 && !session.IsMuted;
                var pctTxt = new TextBlock
                {
                    Text = session.IsMuted ? "0%" : $"{session.VolumePercent}%",
                    FontFamily = new FontFamily("Consolas"),
                    FontSize = 10,
                    Foreground = new SolidColorBrush(session.IsMuted
                        ? Color.FromRgb(142, 142, 147)
                        : (adjusted ? Color.FromRgb(56, 189, 248) : Color.FromArgb(180, 255, 255, 255))),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Center,
                    Cursor = Cursors.Hand,
                    ToolTip = "双击恢复 100%"
                };

                var slider = new SlimSlider
                {
                    Minimum = 0,
                    Maximum = 100,
                    Value = session.IsMuted ? 0 : session.VolumePercent,
                    ShowThumb = true,
                    FillBrush = new SolidColorBrush(session.IsMuted
                        ? Color.FromRgb(142, 142, 147)
                        : (adjusted ? Color.FromRgb(56, 189, 248) : Color.FromArgb(215, 255, 255, 255))),
                    Height = 15
                };

                string appKey = session.Key;
                slider.EditingChanged += editing => _draggingAppKey = editing ? appKey : null;
                slider.UserValueChanged += v =>
                {
                    int p = (int)Math.Round(v);
                    pctTxt.Text = $"{p}%";
                    AudioControlService.Shared.SetAppVolume(appKey, p);
                };

                pctTxt.MouseLeftButtonDown += (_, ev) =>
                {
                    if (ev.ClickCount == 2)
                    {
                        slider.Value = 100;
                        pctTxt.Text = "100%";
                        AudioControlService.Shared.SetAppVolume(appKey, 100);
                    }
                };

                // Right-side dedicated mute toggle vector button (1:1 macOS AppVolumeRow)
                var muteBtn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 18,
                    Height = 18,
                    Background = Brushes.Transparent,
                    HorizontalAlignment = HorizontalAlignment.Right,
                    ToolTip = session.IsMuted ? "取消静音" : "仅静音此应用",
                    Content = new Path
                    {
                        Data = (Geometry)FindResource(session.IsMuted ? "IconMute" : "IconVolume"),
                        Stroke = new SolidColorBrush(session.IsMuted ? Color.FromRgb(239, 68, 68) : Color.FromRgb(142, 142, 147)),
                        StrokeThickness = 1.8,
                        Stretch = Stretch.Uniform,
                        Width = 10.5,
                        Height = 9.5
                    }
                };
                muteBtn.Click += async (_, _) =>
                {
                    AudioControlService.Shared.ToggleAppMute(appKey);
                    await RefreshAllAsync();
                };

                Grid.SetColumn(slider, 2);
                Grid.SetColumn(pctTxt, 3);
                Grid.SetColumn(muteBtn, 4);
                row.Children.Add(slider);
                row.Children.Add(pctTxt);
                row.Children.Add(muteBtn);
                AppSessionsPanel.Children.Add(row);
            }
        }

        private void OnNightToggleClick(object sender, RoutedEventArgs e)
        {
            var next = DisplayControlService.Shared.ToggleNightMode();
            RenderDisplayState(next);
        }

        private void OnNightCycleClick(object sender, RoutedEventArgs e)
        {
            var next = DisplayControlService.Shared.CycleNightPreset();
            RenderDisplayState(next);
        }

        private void OnKeepAwakeClick(object sender, RoutedEventArgs e)
        {
            var next = DisplayControlService.Shared.ToggleKeepAwake();
            RenderDisplayState(next);
        }

        private async void OnMasterMuteClick(object sender, RoutedEventArgs e)
        {
            AudioControlService.Shared.ToggleMasterMute();
            await RefreshAllAsync();
        }

        // MARK: - AI Quota Sub-Mode UI (1:1 macOS MediaDeckView + AiQuotaView)

        public void RenderDeckSubModeChrome()
        {
            var svc = AiQuotaService.Shared;
            bool enabled = svc.IsEnabled;
            DeckSubModeBar.Visibility = enabled ? Visibility.Visible : Visibility.Collapsed;

            bool showAi = enabled && svc.ActiveDeckSubMode == MediaDeckSubMode.AiQuota;
            ControlsBodyGrid.Visibility = showAi ? Visibility.Collapsed : Visibility.Visible;
            AiQuotaBodyGrid.Visibility = showAi ? Visibility.Visible : Visibility.Collapsed;
            AiQuotaTopActions.Visibility = showAi ? Visibility.Visible : Visibility.Collapsed;

            DeckModeControlsBtn.Background = new SolidColorBrush(!showAi ? Color.FromArgb(46, 255, 255, 255) : Colors.Transparent);
            DeckModeControlsBtn.Foreground = new SolidColorBrush(!showAi ? Colors.White : Color.FromRgb(142, 142, 147));
            DeckModeControlsBtn.FontWeight = !showAi ? FontWeights.SemiBold : FontWeights.Normal;

            DeckModeAiQuotaBtn.Background = new SolidColorBrush(showAi ? Color.FromArgb(46, 255, 255, 255) : Colors.Transparent);
            DeckModeAiQuotaBtn.Foreground = new SolidColorBrush(showAi ? Colors.White : Color.FromRgb(142, 142, 147));
            DeckModeAiQuotaBtn.FontWeight = showAi ? FontWeights.SemiBold : FontWeights.Normal;

            DeckAiWarnDot.Visibility = (enabled && svc.HasAnyLowQuotaWarning()) ? Visibility.Visible : Visibility.Collapsed;
        }

        public void RenderAiQuotaPanel()
        {
            var svc = AiQuotaService.Shared;
            var s = SettingsService.Shared.Current;
            bool showRemaining = s.AiQuotaShowRemaining;
            double threshold = Math.Clamp(s.AiQuotaAlertThreshold, 5, 50);

            AiQuotaRefreshBtn.IsEnabled = !svc.IsRefreshing;
            AiQuotaRefreshLabel.Text = svc.IsRefreshing ? "刷新中" : "刷新";
            AiQuotaUpdatedText.Text = svc.LastUpdatedUtc.HasValue
                ? svc.LastUpdatedUtc.Value.ToLocalTime().ToString("HH:mm")
                : "";

            var items = svc.GetVisibleSnapshots();
            if (items.Count == 0)
            {
                AiQuotaEmptyTitle.Text = svc.IsRefreshing ? "正在探测本机 AI 额度…" : "暂未探测到可用 AI 额度";
                AiQuotaEmptyCard.Visibility = Visibility.Visible;
                AiQuotaCardsScroll.Visibility = Visibility.Collapsed;
                return;
            }

            AiQuotaEmptyCard.Visibility = Visibility.Collapsed;
            AiQuotaCardsScroll.Visibility = Visibility.Visible;
            AiQuotaCardsPanel.Children.Clear();

            double cardWidth = items.Count <= 4 ? Math.Max(148, (648.0 - (items.Count - 1) * 8.0) / items.Count) : 152;
            for (int i = 0; i < items.Count; i++)
            {
                AiQuotaCardsPanel.Children.Add(BuildAiQuotaCard(items[i], showRemaining, threshold, cardWidth, i < items.Count - 1));
            }
        }

        private Border BuildAiQuotaCard(AiQuotaSnapshotItem item, bool showRemaining, double alertThreshold, double width, bool addRightMargin)
        {
            var meta = AiQuotaService.GetMeta(item.ProviderId);
            string name = item.CardTitle;
            Color brand = AiQuotaService.GetBrandColor(item.ProviderId);
            bool lowWarn = item.Available && item.LowestRemainingPercent <= alertThreshold;
            bool secLowWarn = item.Available && (item.Secondary?.RemainingPercent ?? 100) <= alertThreshold;
            Color coral = Color.FromRgb(239, 68, 68);
            Color ringColor = !item.Available ? Color.FromArgb(64, 255, 255, 255) : (lowWarn ? coral : brand);

            double primaryPct = item.Available ? (showRemaining ? item.PrimaryRemainingPercent : 100.0 - item.PrimaryRemainingPercent) : 0;
            double? secPct = (item.Available && item.Secondary != null)
                ? (showRemaining ? item.Secondary.RemainingPercent : item.Secondary.UsedPercent)
                : null;

            string centerText = item.FormatCenterText(showRemaining);
            string subtitle;
            if (!item.Available)
            {
                subtitle = item.StatusMessage ?? "暂无数据";
            }
            else if (item.Secondary != null && item.PrimaryRemainingPercent >= 99.5 && item.Secondary.RemainingPercent < 99.5 &&
                     !string.IsNullOrWhiteSpace(item.Secondary.FormatResetCountdown()))
            {
                subtitle = $"{item.Secondary.Label} · {item.Secondary.FormatResetCountdown()}";
            }
            else if (!string.IsNullOrWhiteSpace(item.Primary?.FormatResetCountdown()))
            {
                subtitle = item.Primary!.FormatResetCountdown();
            }
            else
            {
                subtitle = item.PlanLabel ?? "实时监测中";
            }

            string tooltipText = !string.IsNullOrWhiteSpace(item.AccountLabel)
                ? $"{meta?.DisplayName ?? item.ProviderId} · {item.AccountLabel}"
                : (meta?.DisplayName ?? item.ProviderId);

            var root = new StackPanel { VerticalAlignment = VerticalAlignment.Center };

            // Header row: CodexBar-style brand vector icon + name + optional secondary badge
            var header = new Grid { Margin = new Thickness(0, 0, 0, 5) };
            header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var titleStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var iconEl = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, 12.5);
            iconEl.Margin = new Thickness(0, 0, 5, 0);
            titleStack.Children.Add(iconEl);
            titleStack.Children.Add(new TextBlock
            {
                Text = name,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromArgb(236, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis
            });
            Grid.SetColumn(titleStack, 0);
            header.Children.Add(titleStack);

            if (item.Available && item.Secondary != null && secPct.HasValue)
            {
                var secText = new TextBlock
                {
                    Text = $"{item.Secondary.Label} {Math.Round(secPct.Value):0}%",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 8.5,
                    FontWeight = secLowWarn ? FontWeights.SemiBold : FontWeights.Normal,
                    Foreground = new SolidColorBrush(secLowWarn ? Color.FromRgb(248, 113, 113) : Color.FromArgb(148, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(4, 0, 0, 0)
                };
                Grid.SetColumn(secText, 1);
                header.Children.Add(secText);
            }
            root.Children.Add(header);

            // Dual Apple Battery Ring (52x52)
            var ringHost = new Grid { Width = 52, Height = 52, HorizontalAlignment = HorizontalAlignment.Center };
            var canvas = new Canvas { Width = 52, Height = 52 };
            canvas.Children.Add(new Ellipse
            {
                Width = 44,
                Height = 44,
                Stroke = new SolidColorBrush(Color.FromArgb(28, 255, 255, 255)),
                StrokeThickness = 4.4
            });
            Canvas.SetLeft(canvas.Children[0], 4);
            Canvas.SetTop(canvas.Children[0], 4);

            if (item.Available && primaryPct > 0.5)
            {
                canvas.Children.Add(new Path
                {
                    Stroke = new SolidColorBrush(ringColor),
                    StrokeThickness = 4.4,
                    StrokeStartLineCap = PenLineCap.Round,
                    StrokeEndLineCap = PenLineCap.Round,
                    Data = CalculatorTabView.BuildArcGeometry(26, 26, 22, 0, Math.Min(0.9999, primaryPct / 100.0))
                });
            }

            if (secPct.HasValue)
            {
                var innerTrack = new Ellipse
                {
                    Width = 31,
                    Height = 31,
                    Stroke = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255)),
                    StrokeThickness = 2.2
                };
                Canvas.SetLeft(innerTrack, 10.5);
                Canvas.SetTop(innerTrack, 10.5);
                canvas.Children.Add(innerTrack);

                if (item.Available && secPct.Value > 0.5)
                {
                    Color secCol = secPct.Value <= 20 ? coral : Color.FromArgb(185, ringColor.R, ringColor.G, ringColor.B);
                    canvas.Children.Add(new Path
                    {
                        Stroke = new SolidColorBrush(secCol),
                        StrokeThickness = 2.2,
                        StrokeStartLineCap = PenLineCap.Round,
                        StrokeEndLineCap = PenLineCap.Round,
                        Data = CalculatorTabView.BuildArcGeometry(26, 26, 15.5, 0, Math.Min(0.9999, secPct.Value / 100.0))
                    });
                }
            }

            ringHost.Children.Add(canvas);
            ringHost.Children.Add(new TextBlock
            {
                Text = centerText,
                FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                FontSize = centerText.Length >= 5 ? 10 : 11.5,
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(!item.Available ? Color.FromArgb(115, 255, 255, 255) : (lowWarn ? coral : Colors.White)),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center
            });
            root.Children.Add(ringHost);

            root.Children.Add(new TextBlock
            {
                Text = subtitle,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 9.5,
                Foreground = new SolidColorBrush(lowWarn ? Color.FromRgb(248, 113, 113) : Color.FromArgb(152, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 5, 0, 0)
            });

            return new Border
            {
                Width = width,
                Height = 114,
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(lowWarn ? Color.FromArgb(145, 239, 68, 68) : Color.FromArgb(28, 255, 255, 255)),
                BorderThickness = new Thickness(lowWarn ? 1.15 : 0.9),
                Padding = new Thickness(9, 7, 9, 7),
                Margin = new Thickness(0, 0, addRightMargin ? 8 : 0, 0),
                ToolTip = tooltipText,
                Child = root
            };
        }

        private async void OnDeckModeControlsClick(object sender, RoutedEventArgs e)
        {
            AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.Controls;
            RenderDeckSubModeChrome();
            RenderDisplayState(DisplayControlService.Shared.GetStateSnapshot());
            RenderKvmStrip();
            await RefreshAllAsync();
            if (IsVisible) _refreshTimer.Start();
        }

        private void OnDeckModeAiQuotaClick(object sender, RoutedEventArgs e)
        {
            _refreshTimer.Stop();
            AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
            RenderDeckSubModeChrome();
            RenderAiQuotaPanel();
            _ = AiQuotaService.Shared.RefreshNowAsync(force: false);
        }

        private void OnAiQuotaRefreshClick(object sender, RoutedEventArgs e)
        {
            _ = AiQuotaService.Shared.RefreshNowAsync(force: true);
        }

        private void OnAiQuotaSettingsClick(object sender, RoutedEventArgs e)
        {
            OpenSettingsRequested?.Invoke("AiQuota");
        }
    }
}
