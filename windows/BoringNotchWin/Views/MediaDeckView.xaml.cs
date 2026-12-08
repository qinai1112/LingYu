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
        private bool _draggingBrightness;
        private bool _draggingContrast;
        private bool _draggingMaster;
        private string? _draggingAppKey;
        private bool _isRefreshing;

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
                    RenderKvmStrip();
                    await RefreshAllAsync();
                    _refreshTimer.Start();
                }
                else
                {
                    _refreshTimer.Stop();
                }
            };

            _kvmStateHandler = () => Dispatcher.BeginInvoke(RenderKvmStrip);
            KvmService.Shared.StateChanged += _kvmStateHandler;
            Unloaded += (_, _) =>
            {
                _refreshTimer.Stop();
                KvmService.Shared.StateChanged -= _kvmStateHandler;
            };
            RenderKvmStrip();
        }

        public async Task RefreshAudioOnlyAsync()
        {
            if (_isRefreshing) return;
            _isRefreshing = true;
            try
            {
                var audio = await AudioControlService.Shared.RefreshAsync();
                RenderAudioState(audio);
            }
            catch { }
            finally
            {
                _isRefreshing = false;
            }
        }

        public async Task RefreshAllAsync()
        {
            if (_isRefreshing) return;
            _isRefreshing = true;
            try
            {
                var displayTask = DisplayControlService.Shared.RefreshAsync();
                var audioTask = AudioControlService.Shared.RefreshAsync();
                await Task.WhenAll(displayTask, audioTask);

                RenderDisplayState(displayTask.Result);
                RenderAudioState(audioTask.Result);
            }
            catch { }
            finally
            {
                _isRefreshing = false;
            }
        }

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

            // Input Source Buttons (matches macOS MediaDeckView cyan border on active)
            InputSourceRow.Opacity = d.SupportsDdc ? 1.0 : 0.4;
            InputButtonsPanel.Children.Clear();
            foreach (var opt in DisplayState.StandardInputs)
            {
                bool active = d.SupportsDdc && d.InputSource == opt.VcpCode;
                var btn = new Button
                {
                    Content = opt.Label,
                    Style = (Style)FindResource("NotchSegmentButton"),
                    Height = 21,
                    Padding = new Thickness(7, 0, 7, 0),
                    FontSize = 9.5,
                    Margin = new Thickness(3, 0, 0, 0),
                    IsEnabled = d.SupportsDdc,
                    Background = new SolidColorBrush(active ? Color.FromArgb(72, 56, 189, 248) : Color.FromArgb(18, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(active ? Color.FromArgb(150, 56, 189, 248) : Colors.Transparent),
                    BorderThickness = new Thickness(active ? 0.8 : 0),
                    Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147)),
                    FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal,
                    ToolTip = $"切换显示器信号源到 {opt.Label}"
                };
                int code = opt.VcpCode;
                btn.Click += (_, _) =>
                {
                    DisplayControlService.Shared.SetInputSource(code);
                    RenderDisplayState(DisplayControlService.Shared.GetStateSnapshot());
                };
                InputButtonsPanel.Children.Add(btn);
            }
            RenderKvmStrip();
        }

        private void RenderKvmStrip()
        {
            var kvm = KvmService.Shared;
            var cfg = kvm.Config;
            KvmStripRow.Visibility = cfg.Enabled ? Visibility.Visible : Visibility.Collapsed;
            if (!cfg.Enabled) return;

            var target = kvm.PrimaryTargetPeer;
            bool targetOnline = target != null && kvm.IsPeerOnline(target.PeerId);
            var unpaired = kvm.DiscoveredPeers.FirstOrDefault(p => !kvm.IsPeerTrusted(p.PeerId));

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
            else if (target != null)
            {
                KvmStatusDot.Fill = new SolidColorBrush(targetOnline ? Color.FromRgb(34, 197, 94) : Color.FromRgb(142, 142, 147));
                KvmStatusText.Text = targetOnline ? $"键鼠 · {target.DeviceName}" : $"{target.DeviceName} (离线)";
            }
            else if (unpaired != null)
            {
                KvmStatusDot.Fill = new SolidColorBrush(Color.FromRgb(245, 158, 11));
                KvmStatusText.Text = $"发现 {unpaired.DeviceName}";
            }
            else
            {
                KvmStatusDot.Fill = new SolidColorBrush(Color.FromArgb(110, 255, 255, 255));
                KvmStatusText.Text = "跨机键鼠 · 待发现";
            }

            // Action button — explicit Tag separates "release" vs "start" so a stale release click NEVER re-engages control!
            if (kvm.IsActiveSession)
            {
                KvmActionBtn.Visibility = Visibility.Visible;
                KvmActionBtn.Tag = "release";
                KvmActionBtn.Content = kvm.IsControllingRemote ? "归还" : "释放";
                KvmActionBtn.Foreground = new SolidColorBrush(Colors.White);
                KvmActionBtn.Background = new SolidColorBrush(Color.FromArgb(190, 34, 197, 94));
            }
            else if (unpaired != null && target == null)
            {
                KvmActionBtn.Visibility = Visibility.Visible;
                KvmActionBtn.Tag = "start";
                KvmActionBtn.Content = "配对";
                KvmActionBtn.Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60));
                KvmActionBtn.Background = new SolidColorBrush(Color.FromArgb(46, 245, 158, 11));
            }
            else if (target != null)
            {
                KvmActionBtn.Visibility = Visibility.Visible;
                KvmActionBtn.Tag = "start";
                KvmActionBtn.Content = "接管";
                KvmActionBtn.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                KvmActionBtn.Background = new SolidColorBrush(Color.FromArgb(46, 34, 197, 94));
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
            if (string.Equals(KvmActionBtn.Tag as string, "release", StringComparison.Ordinal))
            {
                KvmService.Shared.ReleaseControlOnly();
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
    }
}
