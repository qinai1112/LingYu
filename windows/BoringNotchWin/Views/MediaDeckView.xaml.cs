using System;
using System.Collections.Generic;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;
using BoringNotchWin.Controls;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class MediaDeckView : UserControl
    {
        private readonly DispatcherTimer _refreshTimer;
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
            _refreshTimer.Tick += async (_, _) => await RefreshAllAsync();

            IsVisibleChanged += async (_, e) =>
            {
                if ((bool)e.NewValue)
                {
                    await RefreshAllAsync();
                    _refreshTimer.Start();
                }
                else
                {
                    _refreshTimer.Stop();
                }
            };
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
            NightIconPath.Fill = new SolidColorBrush(d.NightModeEnabled ? Color.FromRgb(251, 191, 36) : Color.FromArgb(165, 255, 255, 255));
            NightToggleBtn.Background = new SolidColorBrush(d.NightModeEnabled ? Color.FromArgb(46, 245, 158, 11) : Color.FromArgb(18, 255, 255, 255));
            NightToggleBtn.Foreground = new SolidColorBrush(d.NightModeEnabled ? Color.FromRgb(251, 191, 36) : Color.FromArgb(190, 255, 255, 255));
            NightCycleBtn.Visibility = d.NightModeEnabled ? Visibility.Visible : Visibility.Collapsed;

            KeepAwakeBtn.Background = new SolidColorBrush(d.KeepAwakeEnabled ? Color.FromArgb(46, 250, 204, 21) : Color.FromArgb(18, 255, 255, 255));
            KeepAwakeIconPath.Stroke = new SolidColorBrush(d.KeepAwakeEnabled ? Color.FromRgb(253, 224, 71) : Color.FromArgb(165, 255, 255, 255));

            // Input Source Buttons
            InputSourceRow.Opacity = d.SupportsDdc ? 1.0 : 0.4;
            InputButtonsPanel.Children.Clear();
            foreach (var opt in DisplayState.StandardInputs)
            {
                bool active = d.SupportsDdc && d.InputSource == opt.VcpCode;
                var btn = new Button
                {
                    Content = opt.Label,
                    Style = (Style)FindResource("NotchPillButton"),
                    Padding = new Thickness(7, 2, 7, 2),
                    FontSize = 9.5,
                    Margin = new Thickness(3, 0, 0, 0),
                    IsEnabled = d.SupportsDdc,
                    Background = new SolidColorBrush(active ? Color.FromArgb(72, 56, 189, 248) : Color.FromArgb(18, 255, 255, 255)),
                    Foreground = new SolidColorBrush(active ? Colors.White : Color.FromArgb(165, 255, 255, 255)),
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
        }

        private void RenderAudioState(AudioState a)
        {
            // Output Device Pills (clean Mac style without emoji)
            OutputDevicesPanel.Children.Clear();
            foreach (var dev in a.Devices)
            {
                var btn = new Button
                {
                    Content = dev.ShortName,
                    Style = (Style)FindResource("NotchPillButton"),
                    Padding = new Thickness(9, 2.5, 9, 2.5),
                    FontSize = 10,
                    Margin = new Thickness(0, 0, 5, 0),
                    Background = new SolidColorBrush(dev.IsDefault ? Color.FromArgb(50, 255, 255, 255) : Color.FromArgb(15, 255, 255, 255)),
                    Foreground = new SolidColorBrush(dev.IsDefault ? Colors.White : Color.FromArgb(165, 255, 255, 255)),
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
                var row = new Grid { Margin = new Thickness(0, 1.5, 4, 1.5), Height = 22 };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(18) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(84) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(36) });

                // App icon or mute toggle
                if (session.Icon != null)
                {
                    var img = new Image
                    {
                        Source = session.Icon,
                        Width = 14,
                        Height = 14,
                        VerticalAlignment = VerticalAlignment.Center,
                        Cursor = Cursors.Hand,
                        Opacity = session.IsMuted ? 0.35 : 1.0,
                        ToolTip = "点击静音 / 取消静音此应用"
                    };
                    string key = session.Key;
                    img.MouseLeftButtonUp += async (_, _) =>
                    {
                        AudioControlService.Shared.ToggleAppMute(key);
                        await RefreshAllAsync();
                    };
                    Grid.SetColumn(img, 0);
                    row.Children.Add(img);
                }
                else
                {
                    var dot = new TextBlock
                    {
                        Text = session.IsMuted ? "🔇" : "♪",
                        FontSize = 10,
                        Foreground = new SolidColorBrush(session.IsMuted ? Color.FromRgb(239, 68, 68) : Color.FromRgb(56, 189, 248)),
                        VerticalAlignment = VerticalAlignment.Center
                    };
                    Grid.SetColumn(dot, 0);
                    row.Children.Add(dot);
                }

                var nameTxt = new TextBlock
                {
                    Text = session.AppName,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(session.IsMuted ? Color.FromArgb(110, 255, 255, 255) : Color.FromArgb(230, 255, 255, 255)),
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(2, 0, 6, 0),
                    ToolTip = session.AppName
                };
                Grid.SetColumn(nameTxt, 1);
                row.Children.Add(nameTxt);

                var pctTxt = new TextBlock
                {
                    Text = session.IsMuted ? "静音" : $"{session.VolumePercent}%",
                    FontFamily = new FontFamily("Consolas"),
                    FontSize = 10,
                    Foreground = new SolidColorBrush(session.IsMuted ? Color.FromRgb(248, 113, 113) : Color.FromArgb(200, 255, 255, 255)),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Center,
                    Cursor = Cursors.Hand,
                    ToolTip = "双击重置为 100%"
                };

                var slider = new SlimSlider
                {
                    Minimum = 0,
                    Maximum = 100,
                    Value = session.IsMuted ? 0 : session.VolumePercent,
                    FillBrush = new SolidColorBrush(session.IsMuted ? Color.FromRgb(148, 163, 184) : Color.FromRgb(56, 189, 248)),
                    Height = 14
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

                Grid.SetColumn(slider, 2);
                Grid.SetColumn(pctTxt, 3);
                row.Children.Add(slider);
                row.Children.Add(pctTxt);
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
