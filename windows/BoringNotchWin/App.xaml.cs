using System;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media;
using System.Windows.Threading;
using BoringNotchWin.Services;
using BoringNotchWin.Views;
using Microsoft.Win32;

namespace BoringNotchWin
{
    public partial class App : Application
    {
        private const string SingleInstanceMutexName = @"Local\LingYu_SingleInstance_v1";
        private const string ActivateEventName = @"Local\LingYu_Activate_v1";

        private Mutex? _singleInstanceMutex;
        private EventWaitHandle? _activateEvent;
        private CancellationTokenSource? _activateCts;
        private bool _isPrimaryInstance;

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

            _singleInstanceMutex = new Mutex(true, SingleInstanceMutexName, out bool createdNew);
            if (!createdNew)
            {
                // Signal existing instance to expand its notch, then exit cleanly without touching singletons
                try
                {
                    using var wake = EventWaitHandle.OpenExisting(ActivateEventName);
                    wake.Set();
                }
                catch { }
                Shutdown();
                return;
            }
            _isPrimaryInstance = true;

            StartActivateListener();

            ApplyAccentColorResource();
            SettingsService.Shared.SettingsChanged += () => Dispatcher.BeginInvoke(ApplyAccentColorResource);

            try
            {
                _notchWindow = new NotchWindow();
                _notchWindow.OpenSettingsRequested += tab => ShowSettings(tab);
                _notchWindow.Show();
            }
            catch (Exception ex)
            {
                WriteCrashLog("NotchWindowStartup", ex);
                MessageBox.Show(
                    $"灵屿启动失败：\n{ex.Message}\n\n详细日志已写入 %LocalAppData%\\LingYu\\crash.log",
                    "灵屿 LingYu",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
                Shutdown();
                return;
            }

            try
            {
                _tray = new TrayIconService();
                _tray.ToggleNotchRequested += () => Dispatcher.Invoke(() => _notchWindow?.ToggleExpandedFromUser());
                _tray.CenterWindowRequested += () => Dispatcher.Invoke(() => _notchWindow?.StartWindowCenterPicker());
                _tray.PinWindowPickerRequested += () => Dispatcher.Invoke(() =>
                {
                    _notchWindow?.SetExpanded(false);
                    WindowCenterService.Shared.StartPicker(startInPinMode: true);
                });
                _tray.UnpinAllWindowsRequested += () => Dispatcher.Invoke(() => WindowCenterService.Shared.UnpinAllTopmostWindows());
                _tray.OpenSettingsRequested += () => Dispatcher.Invoke(() => ShowSettings(null));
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

            try { KvmService.Shared.StartIfEnabled(); } catch (Exception ex) { WriteCrashLog("KvmServiceStart", ex); }
            try { InputSourceService.Shared.Start(); } catch (Exception ex) { WriteCrashLog("InputSourceServiceStart", ex); }

            // Subscribe system lifecycle events (sleep/wake, lock screen, display DPI/resolution changes)
            SystemEvents.PowerModeChanged += OnPowerModeChanged;
            SystemEvents.SessionSwitch += OnSessionSwitch;
            SystemEvents.DisplaySettingsChanged += OnDisplaySettingsChanged;

            SessionEnding += (_, _) =>
            {
                try { KvmService.Shared.NotifyShutdown(); } catch { }
            };

            _ = Task.Run(async () =>
            {
                try { await MusicService.Shared.StartAsync(); }
                catch (Exception ex) { WriteCrashLog("MusicServiceStart", ex); }
            });

            // Lightweight Option-A GitHub Release update check (once per 24h, zero auto-overwrite)
            UpdateCheckerService.Shared.CheckOnLaunchIfNeeded();
        }

        private void StartActivateListener()
        {
            try
            {
                _activateEvent = new EventWaitHandle(false, EventResetMode.AutoReset, ActivateEventName);
                _activateCts = new CancellationTokenSource();
                var token = _activateCts.Token;
                var ev = _activateEvent;
                var listener = new Thread(() =>
                {
                    WaitHandle[] handles = { ev, token.WaitHandle };
                    while (!token.IsCancellationRequested)
                    {
                        try
                        {
                            int idx = WaitHandle.WaitAny(handles);
                            if (idx == 0)
                            {
                                Dispatcher.BeginInvoke(() => _notchWindow?.SetExpanded(true));
                            }
                            else
                            {
                                break;
                            }
                        }
                        catch
                        {
                            break;
                        }
                    }
                })
                {
                    IsBackground = true,
                    Name = "LingYu.ActivateListener"
                };
                listener.Start();
            }
            catch { }
        }

        private void OnPowerModeChanged(object? sender, PowerModeChangedEventArgs e)
        {
            if (e.Mode == PowerModes.Suspend)
            {
                try { KvmService.Shared.ReleaseForSystemSleepOrLock(); } catch { }
                try
                {
                    if (ScreenRecorderService.Shared.IsRecording)
                    {
                        _ = ScreenRecorderService.Shared.StopRecordingAsync();
                    }
                }
                catch { }
            }
            else if (e.Mode == PowerModes.Resume)
            {
                _ = Task.Run(async () =>
                {
                    await Task.Delay(1200);
                    try { LanTransferService.Shared.RefreshPeersNow(); } catch { }
                    try { KvmService.Shared.RefreshAfterWake(); } catch { }
                    Dispatcher.BeginInvoke(() =>
                    {
                        try { _notchWindow?.RepositionToDock(); } catch { }
                        try { DisplayControlService.Shared.RepositionNightOverlayIfVisible(); } catch { }
                    });
                });
            }
        }

        private void OnSessionSwitch(object? sender, SessionSwitchEventArgs e)
        {
            if (e.Reason == SessionSwitchReason.SessionLock ||
                e.Reason == SessionSwitchReason.ConsoleDisconnect ||
                e.Reason == SessionSwitchReason.RemoteDisconnect)
            {
                try { KvmService.Shared.ReleaseForSystemSleepOrLock(); } catch { }
                try { InputSourceService.Shared.SetScreenLocked(true); } catch { }
            }
            else if (e.Reason == SessionSwitchReason.SessionUnlock)
            {
                try { KvmService.Shared.RefreshAfterWake(); } catch { }
                try { InputSourceService.Shared.SetScreenLocked(false); } catch { }
            }
        }

        private void OnDisplaySettingsChanged(object? sender, EventArgs e)
        {
            Dispatcher.BeginInvoke(() =>
            {
                try { _notchWindow?.RepositionToDock(); } catch { }
                try { DisplayControlService.Shared.RepositionNightOverlayIfVisible(); } catch { }
            });
        }

        private void ApplyAccentColorResource()
        {
            try
            {
                string hex = SettingsService.Shared.Current.AccentColorHex;
                if (ColorConverter.ConvertFromString(hex) is Color c)
                {
                    Resources["NotchAccentBrush"] = new SolidColorBrush(c);
                }
            }
            catch { }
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
                string dir = AppPaths.LocalDataDir;
                Directory.CreateDirectory(dir);
                string logPath = Path.Combine(dir, "crash.log");
                File.AppendAllText(logPath, $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss}] [{tag}] {ex}\r\n\r\n");
            }
            catch { }
        }

        private void ShowSettings(string? sectionKey = null)
        {
            if (_settingsWindow != null && _settingsWindow.IsLoaded)
            {
                if (!string.IsNullOrWhiteSpace(sectionKey))
                {
                    _settingsWindow.SelectSection(sectionKey);
                }
                _settingsWindow.Activate();
                return;
            }
            _settingsWindow = new SettingsWindow();
            _settingsWindow.QuitAppRequested += Shutdown;
            _settingsWindow.Closed += (_, _) => _settingsWindow = null;
            if (!string.IsNullOrWhiteSpace(sectionKey))
            {
                _settingsWindow.SelectSection(sectionKey);
            }
            _settingsWindow.Show();
            _settingsWindow.Activate();
        }

        protected override void OnExit(ExitEventArgs e)
        {
            if (_isPrimaryInstance)
            {
                try { SystemEvents.PowerModeChanged -= OnPowerModeChanged; } catch { }
                try { SystemEvents.SessionSwitch -= OnSessionSwitch; } catch { }
                try { SystemEvents.DisplaySettingsChanged -= OnDisplaySettingsChanged; } catch { }

                try { _activateCts?.Cancel(); } catch { }
                try { _activateEvent?.Dispose(); } catch { }
                try { _activateCts?.Dispose(); } catch { }

                try { WindowCenterService.Shared.CancelPicker(); } catch { }
                try { InputSourceService.Shared.Stop(); } catch { }
                try { KvmService.Shared.Stop(); } catch { }
                try { ScreenRecorderService.Shared.Dispose(); } catch { }
                try { ScreenshotService.Shared.CloseAllPins(); } catch { }
                try { TranslationService.Shared.Dispose(); } catch { }
                try { ConverterService.Shared.CancelActive(); } catch { }
                try { LanTransferService.Shared.StopServer(); } catch { }
                try { DisplayControlService.Shared.Dispose(); } catch { }
                try { MusicService.Shared.Dispose(); } catch { }
                try { _tray?.Dispose(); } catch { }
                try { _singleInstanceMutex?.ReleaseMutex(); } catch { }
            }
            try { _singleInstanceMutex?.Dispose(); } catch { }
            base.OnExit(e);
        }
    }
}
