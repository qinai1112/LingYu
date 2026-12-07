using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Threading;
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

        protected override void OnStartup(StartupEventArgs e)
        {
            base.OnStartup(e);

            DispatcherUnhandledException += OnDispatcherUnhandledException;
            AppDomain.CurrentDomain.UnhandledException += OnDomainUnhandledException;
            TaskScheduler.UnobservedTaskException += (_, ev) =>
            {
                WriteCrashLog("UnobservedTaskException", ev.Exception);
                ev.SetObserved();
            };

            _singleInstanceMutex = new Mutex(true, @"Global\BoringNotchWin_SingleInstance_v1", out bool createdNew);
            if (!createdNew)
            {
                Shutdown();
                return;
            }

            try
            {
                _notchWindow = new NotchWindow();
                _notchWindow.OpenSettingsRequested += ShowSettings;
                _notchWindow.Show();
            }
            catch (Exception ex)
            {
                WriteCrashLog("NotchWindowStartup", ex);
                MessageBox.Show(
                    $"Boring Notch 启动失败：\n{ex.Message}\n\n详细日志已写入 %LocalAppData%\\BoringNotch\\crash.log",
                    "Boring Notch",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
                Shutdown();
                return;
            }

            try
            {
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
            }
            catch (Exception ex)
            {
                WriteCrashLog("TrayInit", ex);
            }

            if (SettingsService.Shared.Current.AllowBackgroundLanReceive)
            {
                try { LanTransferService.Shared.StartServer(out _); } catch { }
            }

            _ = Task.Run(async () =>
            {
                try { await MusicService.Shared.StartAsync(); }
                catch (Exception ex) { WriteCrashLog("MusicServiceStart", ex); }
            });
        }

        private void OnDispatcherUnhandledException(object sender, DispatcherUnhandledExceptionEventArgs e)
        {
            WriteCrashLog("DispatcherUnhandledException", e.Exception);
            e.Handled = true;
        }

        private void OnDomainUnhandledException(object sender, UnhandledExceptionEventArgs e)
        {
            if (e.ExceptionObject is Exception ex)
            {
                WriteCrashLog("DomainUnhandledException", ex);
            }
        }

        private static void WriteCrashLog(string tag, Exception ex)
        {
            try
            {
                string dir = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "BoringNotch");
                Directory.CreateDirectory(dir);
                string logPath = Path.Combine(dir, "crash.log");
                File.AppendAllText(logPath, $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss}] [{tag}] {ex}\r\n\r\n");
            }
            catch { }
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
