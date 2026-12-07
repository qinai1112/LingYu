using System;
using System.Threading;
using System.Windows;
using BoringNotchWin.Services;
using BoringNotchWin.Views;

namespace BoringNotchWin
{
    public partial class App : Application
    {
        private Mutex? _singleInstanceMutex;
        private TrayIconService? _tray;
        private NotchWindow? _notchWindow;
        private SettingsWindow? _settingsWindow;

        protected override async void OnStartup(StartupEventArgs e)
        {
            base.OnStartup(e);

            _singleInstanceMutex = new Mutex(true, @"Global\BoringNotchWin_SingleInstance_v1", out bool createdNew);
            if (!createdNew)
            {
                Shutdown();
                return;
            }

            _notchWindow = new NotchWindow();
            _notchWindow.OpenSettingsRequested += ShowSettings;
            _notchWindow.Show();

            _tray = new TrayIconService();
            _tray.ToggleNotchRequested += () => Dispatcher.Invoke(() => _notchWindow?.ToggleExpandedFromUser());
            _tray.OpenSettingsRequested += () => Dispatcher.Invoke(ShowSettings);
            _tray.DockPositionChanged += pos => Dispatcher.Invoke(() =>
            {
                SettingsService.Shared.Current.DockPosition = pos;
                SettingsService.Shared.Save();
                _notchWindow?.RepositionToDock();
            });
            _tray.PeekModeToggled += peek => Dispatcher.Invoke(() =>
            {
                SettingsService.Shared.Current.PeekModeEnabled = peek;
                SettingsService.Shared.Save();
                _notchWindow?.ApplyCollapsedAppearance();
            });
            _tray.ExitRequested += () => Dispatcher.Invoke(Shutdown);

            if (SettingsService.Shared.Current.AllowBackgroundLanReceive)
            {
                LanTransferService.Shared.StartServer(out _);
            }

            await MusicService.Shared.StartAsync();
        }

        private void ShowSettings()
        {
            if (_settingsWindow != null && _settingsWindow.IsLoaded)
            {
                _settingsWindow.Activate();
                return;
            }
            _settingsWindow = new SettingsWindow();
            _settingsWindow.Closed += (_, _) => _settingsWindow = null;
            _settingsWindow.Show();
            _settingsWindow.Activate();
        }

        protected override void OnExit(ExitEventArgs e)
        {
            try { LanTransferService.Shared.StopServer(); } catch { }
            try { DisplayControlService.Shared.Dispose(); } catch { }
            try { MusicService.Shared.Dispose(); } catch { }
            try { _tray?.Dispose(); } catch { }
            try { _singleInstanceMutex?.ReleaseMutex(); } catch { }
            try { _singleInstanceMutex?.Dispose(); } catch { }
            base.OnExit(e);
        }
    }
}
