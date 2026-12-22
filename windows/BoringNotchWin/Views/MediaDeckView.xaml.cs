using System;
using System.Collections.Generic;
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
        private readonly Action<bool> _ddcBridgeStateHandler;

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
                bool usingDdc = AudioControlService.Shared.IsUsingDdcBridge;
                bool canToggle = AudioControlService.Shared.CanToggleDdcBridge;
                MasterVolumeText.Text = usingDdc ? $"DDC {p}%" : (canToggle ? $"系统 {p}%" : $"{p}%");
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
                int shownVol = muted ? 0 : vol;
                MasterVolumeIcon.Data = (Geometry)FindResource(mutedOrZero ? "IconMute" : "IconVolume");
                MasterVolumeIcon.Stroke = new SolidColorBrush(mutedOrZero ? Color.FromRgb(248, 113, 113) : Color.FromArgb(240, 255, 255, 255));
                MasterVolumeSlider.Value = shownVol;
                bool usingDdc = AudioControlService.Shared.IsUsingDdcBridge;
                bool canToggle = AudioControlService.Shared.CanToggleDdcBridge;
                MasterVolumeText.Text = usingDdc ? $"DDC {shownVol}%" : (canToggle ? $"系统 {shownVol}%" : $"{shownVol}%");
                MasterVolumeText.Cursor = canToggle ? Cursors.Hand : Cursors.Arrow;
                MasterVolumeText.ToolTip = canToggle
                    ? (usingDdc ? "当前：显示器 DDC 音量 · 点击切为 Windows 系统音量" : "当前：Windows 系统音量 · 点击切回显示器 DDC 音量")
                    : null;
            });
            AudioControlService.Shared.DdcVolumeChanged += _ddcVolumeHandler;
            _ddcBridgeStateHandler = _ => Dispatcher.BeginInvoke(async () =>
            {
                if (IsVisible) await RefreshAudioOnlyAsync();
            });
            AudioControlService.Shared.DdcBridgeStateChanged += _ddcBridgeStateHandler;
            Unloaded += (_, _) =>
            {
                _refreshTimer.Stop();
                KvmService.Shared.StateChanged -= _kvmStateHandler;
                AiQuotaService.Shared.StateChanged -= _aiQuotaStateHandler;
                AudioControlService.Shared.DdcVolumeChanged -= _ddcVolumeHandler;
                AudioControlService.Shared.DdcBridgeStateChanged -= _ddcBridgeStateHandler;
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

        public async Task RefreshDisplayOnlyAsync(bool resetWriteFailures = false)
        {
            if (_isRefreshingDisplay) return;
            _isRefreshingDisplay = true;
            try
            {
                var display = await DisplayControlService.Shared.RefreshAsync(resetWriteFailures);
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
            // Refresh display DDC first so AudioControlService immediately sees live SupportsDdcVolume
            await RefreshDisplayOnlyAsync();
            await RefreshAudioOnlyAsync();
        }

        private async void OnDdcBadgeClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            DdcBadgeText.Text = "检测中";
            DdcBadgeText.Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252));
            DdcBadgeBorder.Background = new SolidColorBrush(Color.FromArgb(46, 56, 189, 248));
            _scheduledDdcRetry = true;
            AudioControlService.Shared.ResetDdcVolumeFallback();
            await RefreshDisplayOnlyAsync(resetWriteFailures: true);
            await RefreshAudioOnlyAsync();
        }

        internal int InputButtonsCount => InputButtonsPanel.Children.Count;

        internal bool AreAllInputButtonsEnabled =>
            InputButtonsPanel.Children.Count > 0 &&
            InputButtonsPanel.Children.OfType<Button>().All(b => b.IsEnabled);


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

        private async void OnMasterVolumeModeClick(object sender, MouseButtonEventArgs e)
        {
            if (!AudioControlService.Shared.CanToggleDdcBridge) return;
            e.Handled = true;
            AudioControlService.Shared.CycleVolumeBridgeMode();
            await RefreshAudioOnlyAsync();
        }
    }
}
