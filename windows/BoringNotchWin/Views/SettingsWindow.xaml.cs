using System.Windows;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class SettingsWindow : Window
    {
        private bool _loading = true;

        public SettingsWindow()
        {
            InitializeComponent();
            LoadValues();
            _loading = false;
        }

        private void LoadValues()
        {
            var s = SettingsService.Shared.Current;
            DockCombo.SelectedIndex = (int)s.DockPosition;
            PeekModeCheck.IsChecked = s.PeekModeEnabled;
            AutoHideFullscreenCheck.IsChecked = s.AutoHideInFullscreen;
            HoverToOpenCheck.IsChecked = s.HoverToOpen;
            EnableLyricsCheck.IsChecked = s.EnableLyrics;
            ShowClosedLyricsCheck.IsChecked = s.ShowClosedLyrics;
            ShowCalendarCheck.IsChecked = s.ShowCalendar;
            DeviceNameBox.Text = s.DeviceName;
            BgLanReceiveCheck.IsChecked = s.AllowBackgroundLanReceive;
            StartWithWindowsCheck.IsChecked = s.StartWithWindows;
            SaveDirText.Text = $"接收目录：{SettingsService.Shared.EnsureTransferSaveDirectory()}";
        }

        private void OnSettingChanged(object sender, RoutedEventArgs e)
        {
            if (_loading) return;
            var s = SettingsService.Shared.Current;
            s.DockPosition = (DockPosition)DockCombo.SelectedIndex;
            s.PeekModeEnabled = PeekModeCheck.IsChecked == true;
            s.AutoHideInFullscreen = AutoHideFullscreenCheck.IsChecked == true;
            s.HoverToOpen = HoverToOpenCheck.IsChecked == true;
            s.EnableLyrics = EnableLyricsCheck.IsChecked == true;
            s.ShowClosedLyrics = ShowClosedLyricsCheck.IsChecked == true;
            s.ShowCalendar = ShowCalendarCheck.IsChecked == true;
            s.AllowBackgroundLanReceive = BgLanReceiveCheck.IsChecked == true;
            s.StartWithWindows = StartWithWindowsCheck.IsChecked == true;
            SettingsService.Shared.Save();

            if (s.AllowBackgroundLanReceive && !LanTransferService.Shared.IsRunning)
            {
                LanTransferService.Shared.StartServer(out _);
            }
        }

        private void OnDeviceNameLostFocus(object sender, RoutedEventArgs e)
        {
            if (_loading) return;
            string name = DeviceNameBox.Text?.Trim() ?? "";
            if (!string.IsNullOrWhiteSpace(name))
            {
                SettingsService.Shared.Current.DeviceName = name;
                SettingsService.Shared.Save();
            }
        }

        private void OnOpenTransferDirClick(object sender, RoutedEventArgs e)
        {
            LanTransferService.Shared.OpenSaveDirectory();
        }
    }
}
