using System;
using System.IO;
using System.Linq;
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
        internal static bool IsSmokeTestMode { get; set; }
        internal static int SmokeTestExitCode { get; private set; }
        private Exception? _smokeTestError;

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

            if (!IsSmokeTestMode)
            {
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
            }
            _isPrimaryInstance = true;

            if (!IsSmokeTestMode)
            {
                MediaActions.Cleanup();
                StartActivateListener();
            }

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
                _tray.ToggleNotchRequested += () => Dispatcher.BeginInvoke(() => _notchWindow?.ToggleExpandedFromUser());
                _tray.CenterWindowRequested += () => Dispatcher.BeginInvoke(() => _notchWindow?.StartWindowCenterPicker());
                _tray.PinWindowPickerRequested += () => Dispatcher.BeginInvoke(() =>
                {
                    _notchWindow?.SetExpanded(false);
                    WindowCenterService.Shared.StartPicker(startInPinMode: true);
                });
                _tray.UnpinAllWindowsRequested += () => Dispatcher.BeginInvoke(() => WindowCenterService.Shared.UnpinAllTopmostWindows());
                _tray.OpenSettingsRequested += () => Dispatcher.BeginInvoke(() => ShowSettings(null));
                _tray.DockPositionChanged += pos => Dispatcher.BeginInvoke(() =>
                {
                    SettingsService.Shared.Current.DockPosition = pos;
                    SettingsService.Shared.Save();
                    _notchWindow?.RepositionToDock();
                });
                _tray.PeekModeToggled += peek => Dispatcher.BeginInvoke(() =>
                {
                    SettingsService.Shared.Current.PeekModeEnabled = peek;
                    SettingsService.Shared.Save();
                    _notchWindow?.ApplyCollapsedAppearance();
                });
                _tray.ExitRequested += () => Dispatcher.BeginInvoke(Shutdown);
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
            // Phase 2 Live Activity Local HTTP API & GitHub CI Monitor (Default OFF on Windows -> 0 overhead)
            if (SettingsService.Shared.Current.LiveActivityApiEnabled)
            {
                try { LocalLiveActivityServer.Shared.StartIfEnabled(); } catch (Exception ex) { WriteCrashLog("LiveActivityApiStart", ex); }
            }
            if (SettingsService.Shared.Current.GitHubCiMonitorEnabled)
            {
                try { GitHubCiMonitorService.Shared.StartIfEnabled(); } catch (Exception ex) { WriteCrashLog("GitHubCiStart", ex); }
            }
            if (SettingsService.Shared.Current.CodingAgentMonitorEnabled)
            {
                try { CodingAgentMonitorService.Shared.StartIfEnabled(); } catch (Exception ex) { WriteCrashLog("CodingAgentStart", ex); }
            }
            try { QuickNotesService.Shared.Start(); } catch (Exception ex) { WriteCrashLog("QuickNotesStart", ex); }
            if (!IsSmokeTestMode)
            {
                try { DownloadCenter.Shared.Start(); } catch (Exception ex) { WriteCrashLog("Downloads", ex); }
                try { AiEdgeHudManager.Start(); } catch (Exception ex) { WriteCrashLog("AiEdgeHudStart", ex); }
            }
            try { SystemAnomalyMonitorService.Shared.StartIfEnabled(); } catch (Exception ex) { WriteCrashLog("AnomalyMonitorStart", ex); }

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
            if (!IsSmokeTestMode)
            {
                UpdateCheckerService.Shared.CheckOnLaunchIfNeeded();
                // Start audio endpoint watcher (HDMI/DP DDC bridge + on-demand per-app session guard)
                AudioControlService.Shared.Start();
                // Pre-warm DDC monitor detection in background so MediaDeck opens with live input-source state
                DisplayControlService.Shared.RefreshInBackground(1200);
            }
            else
            {
                _ = Dispatcher.BeginInvoke(async () => await RunSmokeTestAsync(), DispatcherPriority.ApplicationIdle);
            }
        }

        private async Task RunSmokeTestAsync()
        {
            var sb = new System.Text.StringBuilder();
            void Log(string line) => sb.AppendLine($"[{DateTime.Now:HH:mm:ss.fff}] {line}");

            try
            {
                Log("Smoke test starting...");
                await MusicControlSmokeTests.RunAsync();
                Log("Music controls passed");
                await WorkspaceSmokeTests.RunAsync();
                Log("Downloads, batch chain and diagnostics passed");
                await SystemScreenshotSmokeTests.RunAsync();
                Log("System screenshot import passed");
                if(!string.IsNullOrEmpty(Environment.GetEnvironmentVariable("LINGYU_DATA_DIR")))
                {
                    LibraryWindow.Open();InboxWindow.Open();
                    await Task.Delay(450);
                    foreach(var win in Windows.OfType<Window>().Where(w=>w is LibraryWindow or InboxWindow).ToArray())
                    {
                        win.UpdateLayout();win.Close();
                    }
                    Log("Media library and inbox windows opened and closed");
                }
                await Task.Delay(350);

                Log("Step 1: ShowSettings(null)");
                ShowSettings(null);
                await Task.Delay(300);
                if (_settingsWindow == null || !_settingsWindow.IsLoaded)
                    throw new InvalidOperationException("SettingsWindow failed to load after ShowSettings(null).");

                Log("Step 2: Sweep all SettingsWindow sections");
                _settingsWindow.SmokeTestSweepAllSections();

                await Task.Delay(200);
                Log("Step 3: Close and reopen SettingsWindow('InputSource')");
                _settingsWindow.Close();
                await Task.Delay(150);
                ShowSettings("InputSource");
                if (_settingsWindow == null)
                    throw new InvalidOperationException("SettingsWindow failed to reopen on InputSource.");
                _settingsWindow.UpdateLayout();
                await Task.Delay(200);
                _settingsWindow.Close();

                Log("Step 4: MediaDeckView + DisplayControlService smoke test");
                if (_notchWindow != null)
                {
                    await _notchWindow.SmokeTestMediaDeckAsync();
                }

                await Task.Delay(200);
                if (_smokeTestError != null)
                {
                    throw new InvalidOperationException("Captured unhandled exception during smoke test.", _smokeTestError);
                }

                Log("SMOKE TEST PASSED (0 errors).");
                SmokeTestExitCode = 0;
            }
            catch (Exception ex)
            {
                Log($"SMOKE TEST FAILED: {ex}");
                WriteCrashLog("SmokeTestFailure", ex);
                SmokeTestExitCode = 1;
            }
            finally
            {
                string? logFile = Environment.GetEnvironmentVariable("LINGYU_SMOKE_LOG");
                if (!string.IsNullOrWhiteSpace(logFile))
                {
                    try { File.WriteAllText(logFile, sb.ToString()); } catch { }
                }
                Shutdown(SmokeTestExitCode);
            }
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
                try { GitHubCiMonitorService.Shared.SetSuspended(true); } catch { }
                AiEdgeHudManager.Pause(true,false);
                try { CodingAgentMonitorService.Shared.SetSuspended(true); } catch { }
                try { SystemAnomalyMonitorService.Shared.SetSuspended(true); } catch { }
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
                    try { GitHubCiMonitorService.Shared.SetSuspended(false); } catch { }
                    AiEdgeHudManager.Pause(false,false);
                    try { CodingAgentMonitorService.Shared.SetSuspended(false); } catch { }
                    try { SystemAnomalyMonitorService.Shared.SetSuspended(false); } catch { }
                    try { DisplayControlService.Shared.RefreshInBackground(400); } catch { }
                    _ = Dispatcher.BeginInvoke(() =>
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
                try { GitHubCiMonitorService.Shared.SetSuspended(true); } catch { }
                AiEdgeHudManager.Pause(true,true);
                try { CodingAgentMonitorService.Shared.SetSuspended(true); } catch { }
                try { SystemAnomalyMonitorService.Shared.SetSuspended(true); } catch { }
                try { InputSourceService.Shared.SetScreenLocked(true); } catch { }
            }
            else if (e.Reason == SessionSwitchReason.SessionUnlock)
            {
                try { KvmService.Shared.RefreshAfterWake(); } catch { }
                try { InputSourceService.Shared.SetScreenLocked(false); } catch { }
                try { GitHubCiMonitorService.Shared.SetSuspended(false); } catch { }
                AiEdgeHudManager.Pause(false,true);
                try { CodingAgentMonitorService.Shared.SetSuspended(false); } catch { }
                try { SystemAnomalyMonitorService.Shared.SetSuspended(false); } catch { }
                try { DisplayControlService.Shared.RefreshInBackground(1200); } catch { }
            }
        }

        private void OnDisplaySettingsChanged(object? sender, EventArgs e)
        {
            DisplayControlService.Shared.RefreshInBackground(1200);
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
            if (IsSmokeTestMode)
            {
                _smokeTestError ??= e.Exception;
            }
            e.Handled = true;
        }

        private void OnDomainUnhandledException(object sender, UnhandledExceptionEventArgs e)
        {
            if (e.ExceptionObject is Exception ex)
            {
                WriteCrashLog("DomainUnhandledException", ex);
                if (IsSmokeTestMode)
                {
                    string? logFile = Environment.GetEnvironmentVariable("LINGYU_SMOKE_LOG");
                    if (!string.IsNullOrWhiteSpace(logFile))
                    {
                        try { File.AppendAllText(logFile, $"\r\n[DomainUnhandledException] {ex}\r\n"); } catch { }
                    }
                }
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
            try
            {
                if (_settingsWindow != null && _settingsWindow.IsLoaded)
                {
                    if (!string.IsNullOrWhiteSpace(sectionKey))
                    {
                        _settingsWindow.SelectSection(sectionKey);
                    }
                    if (_settingsWindow.WindowState == WindowState.Minimized)
                    {
                        _settingsWindow.WindowState = WindowState.Normal;
                    }
                    _settingsWindow.Show();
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
            catch (Exception ex)
            {
                WriteCrashLog("ShowSettings", ex);
                try { _settingsWindow?.Close(); } catch { }
                _settingsWindow = null;

                if (IsSmokeTestMode)
                {
                    throw;
                }

                try
                {
                    MessageBox.Show(
                        $"打开偏好设置失败：\n{ex.Message}\n\n详细日志已写入 %LocalAppData%\\LingYu\\crash.log",
                        "灵屿偏好设置",
                        MessageBoxButton.OK,
                        MessageBoxImage.Warning);
                }
                catch { }
            }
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
                try { AiEdgeHudManager.Shutdown(); } catch { }
                try { AiQuotaService.Shared.Dispose(); } catch { }
                try { GitHubCiMonitorService.Shared.Dispose(); } catch { }
                try { CodingAgentMonitorService.Shared.Dispose(); } catch { }
                try { QuickNotesService.Shared.Dispose(); } catch { }
                try { DownloadCenter.Shared.Dispose(); } catch { }
                try { SystemAnomalyMonitorService.Shared.Dispose(); } catch { }
                try { LocalLiveActivityServer.Shared.Dispose(); } catch { }
                try { InputSourceService.Shared.Stop(); } catch { }
                try { KvmService.Shared.Stop(); } catch { }
                try { ScreenRecorderService.Shared.Dispose(); } catch { }
                try { ScreenshotService.Shared.CloseAllPins(); } catch { }
                try { TranslationService.Shared.Dispose(); } catch { }
                try { ConverterService.Shared.CancelActive(); } catch { }
                try { LanTransferService.Shared.StopServer(); } catch { }
                try { AudioControlService.Shared.Dispose(); } catch { }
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
