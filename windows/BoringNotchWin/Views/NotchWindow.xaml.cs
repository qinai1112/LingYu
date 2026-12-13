using System;
using System.Collections.Generic;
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
    public partial class NotchWindow : Window
    {
        private const double ExpandedWidth = 690;
        private const double ExpandedHeight = 218;
        private const double CollapsedPillWidth = 250;
        private const double PeekWidth = 116;
        private const double PeekHeight = 8;

        private readonly FullscreenMonitorService _fullscreenMonitor = new();
        private readonly GlobalHotkeyService _hotkeys = new();
        private readonly DispatcherTimer _hoverOpenTimer;
        private readonly DispatcherTimer _hoverCloseTimer;
        private readonly DispatcherTimer _fullscreenTimer;
        private readonly DispatcherTimer _toastTimer;
        private readonly DispatcherTimer _imeFlashTimer;
        private readonly DispatcherTimer _closedTimerTick;
        private readonly DispatcherTimer _aiAlertTimer;

        private IntPtr _hwnd;
        private HwndSource? _hwndSource;
        private bool _isExpanded;
        private bool _isIslandHovered;
        private bool _allowKeyboardActivation;
        private bool _isDragOverNotch;
        private bool _isHiddenForFullscreen;
        private bool _isCapturingScreen;
        private ScrollingCaptureOverlayWindow? _activeScrollingOverlay;
        private string? _activeToastMessage;
        private InputTargetLanguage? _activeImeBadge;
        private AiLowQuotaAlert? _activeAiLowAlert;
        private double _lastAnimTargetW = -1;
        private double _lastAnimTargetH = -1;
        private double _lastAnimTargetRadius = -1;
        private NotchTab _currentTab = NotchTab.Home;
        private NotchTab _lastNonDeckTab = NotchTab.Home;
        private Action<bool>? _ddcBridgeChangedHandler;
        private Action<int, bool>? _ddcHardwareKeyAdjustedHandler;

        public event Action<string?>? OpenSettingsRequested;

        public NotchWindow()
        {
            InitializeComponent();

            // Child view hooks
            ShelfView.SwitchToTransferRequested += () => SelectTab(NotchTab.Transfer);
            ShelfView.SwitchToArchiveRequested += () =>
            {
                ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Archive;
                SelectTab(NotchTab.Convert);
            };
            ConvertView.SwitchToTransferRequested += () => SelectTab(NotchTab.Transfer);
            ConvertView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;
            ClipboardView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;
            CalculatorView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;
            TransferView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;

            // Phase 2 & Phase 3 hooks (Capture / Recording / Translate / Convert)
            CaptureView.StartScreenshotRequested += StartInteractiveScreenshot;
            CaptureView.StartScrollingCaptureRequested += StartScrollingCapture;
            CaptureView.StartFullscreenRecordingRequested += StartFullscreenRecording;
            CaptureView.StartRegionRecordingRequested += StartRegionRecording;
            CaptureView.OcrTranslateRequested += path =>
            {
                SetExpanded(true);
                SelectTab(NotchTab.Translate);
                _ = TranslationService.Shared.RecognizeAndTranslateImageAsync(path);
            };
            TranslateView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;
            TranslateView.OpenSettingsTabRequested += tab => OpenSettingsRequested?.Invoke(tab);
            MediaDeckView.OpenSettingsRequested += tab => OpenSettingsRequested?.Invoke(tab);

            // Global Hotkey hooks
            _hotkeys.ToggleNotchTriggered += ToggleExpandedFromUser;
            _hotkeys.ScreenshotTriggered += StartInteractiveScreenshot;
            _hotkeys.ScrollingScreenshotTriggered += ToggleScrollingCaptureFromHotkey;
            _hotkeys.TranslateTriggered += () => _ = TriggerSelectionTranslateAsync();
            _hotkeys.CenterWindowTriggered += StartWindowCenterPicker;
            _hotkeys.PinWindowTriggered += () => WindowCenterService.Shared.ToggleForegroundWindowTopmost();
            _hotkeys.VolumeUpTriggered += () => HandleDdcVolumeKey(+2);
            _hotkeys.VolumeDownTriggered += () => HandleDdcVolumeKey(-2);
            _hotkeys.VolumeMuteTriggered += HandleDdcMuteKey;

            _ddcBridgeChangedHandler = enabled => Dispatcher.BeginInvoke(() => _hotkeys.SetDdcVolumeHotkeysEnabled(enabled));
            AudioControlService.Shared.DdcBridgeStateChanged += _ddcBridgeChangedHandler;
            _ddcHardwareKeyAdjustedHandler = (vol, muted) => Dispatcher.BeginInvoke(() =>
            {
                ShowClosedToast(muted ? "🔇 显示器已静音" : $"🔊 显示器音量 {vol}%", 1.6);
            });
            AudioControlService.Shared.DdcHardwareKeyAdjusted += _ddcHardwareKeyAdjustedHandler;

            _hoverOpenTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(140) };
            _hoverOpenTimer.Tick += (_, _) =>
            {
                _hoverOpenTimer.Stop();
                if (!_isExpanded && IslandShell.IsMouseOver && SettingsService.Shared.Current.HoverToOpen)
                {
                    SetExpanded(true);
                }
            };

            _hoverCloseTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(420) };
            _hoverCloseTimer.Tick += (_, _) =>
            {
                _hoverCloseTimer.Stop();
                if (_isExpanded && !IslandShell.IsMouseOver && !ShouldKeepOpen())
                {
                    SetExpanded(false);
                }
            };

            _fullscreenTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1100) };
            _fullscreenTimer.Tick += (_, _) => CheckFullscreenAutoHide();

            _toastTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(4.0) };
            _toastTimer.Tick += (_, _) =>
            {
                _toastTimer.Stop();
                _activeToastMessage = null;
                UpdateClosedBanner();
            };

            _imeFlashTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(720) };
            _imeFlashTimer.Tick += (_, _) =>
            {
                _imeFlashTimer.Stop();
                _activeImeBadge = null;
                UpdateClosedBanner();
            };

            _closedTimerTick = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(100) };
            _closedTimerTick.Tick += (_, _) =>
            {
                if (_isExpanded || !TimerService.Shared.HasActiveTimer)
                {
                    _closedTimerTick.Stop();
                    return;
                }
                UpdateClosedBanner();
            };

            _aiAlertTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(4.2) };
            _aiAlertTimer.Tick += (_, _) =>
            {
                _aiAlertTimer.Stop();
                _activeAiLowAlert = null;
                UpdateClosedBanner();
            };

            SourceInitialized += OnSourceInitialized;
            Loaded += OnLoaded;
            Closed += OnWindowClosed;
            IslandContentHost.SizeChanged += (_, _) => UpdateContentCornerClip();
            AddHandler(UIElement.PreviewMouseLeftButtonDownEvent, new MouseButtonEventHandler(OnAnyPreviewMouseDown), handledEventsToo: true);

            MusicService.Shared.TrackUpdated += track => Dispatcher.BeginInvoke(() =>
            {
                bool isMusic = LyricsService.ShouldFetchLyrics(track);
                bool needsCover = isMusic && track.HasTrack && track.AlbumArt == null;
                LyricsService.Shared.RequestLyricsForTrack(track, needsFallbackCover: needsCover);
                HomeView.UpdateTrackUi(track);
                UpdateClosedBanner();
            });

            LyricsService.Shared.LyricsLoaded += _ => Dispatcher.BeginInvoke(() =>
            {
                HomeView.UpdateTrackUi(MusicService.Shared.CurrentTrack);
                UpdateClosedBanner();
            });

            ScreenshotService.Shared.StatusToast += msg => Dispatcher.BeginInvoke(() => ShowClosedToast(msg));
            ScreenRecorderService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdateIndicators);
            ScreenRecorderService.Shared.StatusToast += msg => Dispatcher.BeginInvoke(() => ShowClosedToast(msg));
            LanTransferService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdateIndicators);
            LanTransferService.Shared.IncomingToast += msg => Dispatcher.BeginInvoke(() => ShowClosedToast(msg));
            KvmService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdateIndicators);
            KvmService.Shared.StatusToast += msg => Dispatcher.BeginInvoke(() => ShowClosedToast(msg));
            WindowCenterService.Shared.StatusToast += msg => Dispatcher.BeginInvoke(() => ShowClosedToast(msg));
            ArchiveService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdateClosedBanner);
            ConverterService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdateClosedBanner);
            TimerService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdateIndicators);
            AiQuotaService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdateIndicators);
            AiQuotaService.Shared.LowQuotaAlertTriggered += alert => Dispatcher.BeginInvoke(() => ShowAiLowQuotaAlert(alert));
            InputSourceService.Shared.NotchBadgeFlashed += lang => Dispatcher.BeginInvoke(() => FlashImeBadgeInNotch(lang));
            SettingsService.Shared.SettingsChanged += () => Dispatcher.BeginInvoke(ApplySettingsFromCurrent);
        }

        private static bool IsDropTargetTab(NotchTab tab) =>
            tab == NotchTab.Shelf || tab == NotchTab.Convert || tab == NotchTab.Transfer;

        private bool ShouldKeepOpen() =>
            _allowKeyboardActivation ||
            _isDragOverNotch ||
            ((Win32Native.GetAsyncKeyState(Win32Native.VK_LBUTTON) & 0x8000) != 0 && IsCursorInsideIsland()) ||
            (_currentTab == NotchTab.Transfer && TransferView.IsPickingTarget) ||
            (_currentTab == NotchTab.Translate && SettingsService.Shared.Current.KeepNotchOpenInTranslation);

        private bool IsCursorInsideIsland()
        {
            try
            {
                if (!Win32Native.GetCursorPos(out var screenPt)) return false;
                Point dip = PointFromScreen(new Point(screenPt.X, screenPt.Y));
                var bounds = IslandShell.TransformToAncestor(this).TransformBounds(new Rect(0, 0, IslandShell.ActualWidth, IslandShell.ActualHeight));
                bounds.Inflate(10, 10);
                return bounds.Contains(dip);
            }
            catch
            {
                return false;
            }
        }

        private static double GetCollapsedPillHeight() =>
            Math.Clamp(SettingsService.Shared.Current.ClosedNotchHeight, 26, 40);

        private static double GetCollapsedLyricsWidth() =>
            Math.Clamp(SettingsService.Shared.Current.ClosedLyricsWidth, 260, 460);

        private static Color ResolveAccentColor()
        {
            try
            {
                if (ColorConverter.ConvertFromString(SettingsService.Shared.Current.AccentColorHex) is Color c)
                    return c;
            }
            catch { }
            return Color.FromRgb(56, 189, 248);
        }

        private void OnSourceInitialized(object? sender, EventArgs e)
        {
            _hwnd = new WindowInteropHelper(this).Handle;
            if (_hwnd == IntPtr.Zero) return;

            long exStyle = Win32Native.GetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE);
            exStyle |= Win32Native.WS_EX_TOOLWINDOW | Win32Native.WS_EX_NOACTIVATE;
            Win32Native.SetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE, exStyle);

            _hwndSource = HwndSource.FromHwnd(_hwnd);
            _hwndSource?.AddHook(WndProc);

            Win32Native.AddClipboardFormatListener(_hwnd);
            Win32Native.AllowDragDropAcrossUIPI(_hwnd);
            _hotkeys.Attach(_hwnd);
            if (AudioControlService.Shared.IsUsingDdcBridge)
            {
                _hotkeys.SetDdcVolumeHotkeysEnabled(true);
            }
            ApplyWindowDisplayAffinity();
        }

        private void OnLoaded(object sender, RoutedEventArgs e)
        {
            ApplySettingsFromCurrent();

            var s = SettingsService.Shared.Current;
            NotchTab initialTab = NotchTab.Home;
            if (s.RememberLastTab && Enum.IsDefined(typeof(NotchTab), s.LastTabIndex))
            {
                var candidate = (NotchTab)s.LastTabIndex;
                if (candidate != NotchTab.MediaDeck) initialTab = candidate;
            }

            SelectTab(initialTab);
            UpdateIndicators();
            ShowClosedToast("灵屿已就绪 · 悬停或按 Alt+Space 展开");
            _fullscreenTimer.Start();
        }

        private void OnWindowClosed(object? sender, EventArgs e)
        {
            _fullscreenTimer.Stop();
            _hoverOpenTimer.Stop();
            _hoverCloseTimer.Stop();
            _toastTimer.Stop();
            _imeFlashTimer.Stop();
            _closedTimerTick.Stop();
            _aiAlertTimer.Stop();

            if (_ddcBridgeChangedHandler != null)
            {
                AudioControlService.Shared.DdcBridgeStateChanged -= _ddcBridgeChangedHandler;
            }
            if (_ddcHardwareKeyAdjustedHandler != null)
            {
                AudioControlService.Shared.DdcHardwareKeyAdjusted -= _ddcHardwareKeyAdjustedHandler;
            }
            _hotkeys.UnregisterAll();
            if (_hwnd != IntPtr.Zero)
            {
                Win32Native.RemoveClipboardFormatListener(_hwnd);
            }
            _hwndSource?.RemoveHook(WndProc);
            // Ensure WM_CLOSE (e.g. from Inno Setup installer restart manager) cleanly exits the app rather than leaving a zombie process
            try { Application.Current?.Shutdown(); } catch { }
        }

        private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
        {
            try
            {
                if (msg == Win32Native.WM_CLIPBOARDUPDATE)
                {
                    ClipboardService.Shared.OnClipboardUpdated();
                    KvmService.Shared.OnLocalClipboardUpdated();
                    return IntPtr.Zero;
                }

                if (msg == Win32Native.WM_HOTKEY)
                {
                    if (_hotkeys.HandleHotkeyMessage(wParam.ToInt32()))
                    {
                        handled = true;
                        return IntPtr.Zero;
                    }
                }

                if (msg == Win32Native.WM_DROPFILES)
                {
                    string[] files = Win32Native.ExtractDropFiles(wParam);
                    if (files.Length > 0)
                    {
                        Dispatcher.BeginInvoke(() => _ = RouteFallbackDroppedFilesAsync(files));
                    }
                    handled = true;
                    return IntPtr.Zero;
                }

                if (msg == Win32Native.WM_MOUSEACTIVATE)
                {
                    if (!_allowKeyboardActivation && IsCursorOverTextInput())
                    {
                        EnableKeyboardActivationForCurrentSession();
                    }

                    if (!_allowKeyboardActivation)
                    {
                        handled = true;
                        return new IntPtr(Win32Native.MA_NOACTIVATE);
                    }

                    handled = true;
                    return new IntPtr(Win32Native.MA_ACTIVATE);
                }
            }
            catch { }

            return IntPtr.Zero;
        }

        internal async Task SmokeTestMediaDeckAsync()
        {
            SetExpanded(true);
            SelectTab(NotchTab.Calculator);
            CalculatorView.SwitchToTimerSubMode();
            UpdateLayout();
            SelectTab(NotchTab.MediaDeck);
            UpdateLayout();
            await MediaDeckView.RefreshAllAsync();
            UpdateLayout();
            if (MediaDeckView.InputButtonsCount < 3 || !MediaDeckView.AreAllInputButtonsEnabled)
            {
                throw new InvalidOperationException(
                    $"MediaDeck InputButtons smoke check failed: count={MediaDeckView.InputButtonsCount}, allEnabled={MediaDeckView.AreAllInputButtonsEnabled}");
            }
        }

        private bool IsCursorOverTextInput()
        {
            try
            {
                if (!Win32Native.GetCursorPos(out var screenPt)) return false;
                Point dipPt = PointFromScreen(new Point(screenPt.X, screenPt.Y));
                var hit = InputHitTest(dipPt) as DependencyObject;
                return FindTextInputAncestor(hit) != null;
            }
            catch
            {
                return false;
            }
        }

        private static UIElement? FindTextInputAncestor(DependencyObject? current)
        {
            while (current != null)
            {
                if (current is TextBoxBase or PasswordBox)
                {
                    return (UIElement)current;
                }
                if (current is Visual || current is System.Windows.Media.Media3D.Visual3D)
                {
                    current = VisualTreeHelper.GetParent(current);
                }
                else
                {
                    current = LogicalTreeHelper.GetParent(current);
                }
            }
            return null;
        }

        private void OnAnyPreviewMouseDown(object sender, MouseButtonEventArgs e)
        {
            var inputEl = FindTextInputAncestor(e.OriginalSource as DependencyObject);
            if (inputEl != null)
            {
                EnableKeyboardActivationForCurrentSession();
                if (!inputEl.IsKeyboardFocused)
                {
                    Dispatcher.BeginInvoke(() =>
                    {
                        inputEl.Focus();
                        Keyboard.Focus(inputEl);
                    }, DispatcherPriority.Input);
                }
            }
        }

        private void ApplyWindowDisplayAffinity()
        {
            if (_hwnd == IntPtr.Zero) return;
            uint affinity = SettingsService.Shared.Current.HideFromScreenRecording
                ? Win32Native.WDA_EXCLUDEFROMCAPTURE
                : Win32Native.WDA_NONE;
            Win32Native.SetWindowDisplayAffinity(_hwnd, affinity);
        }

        private void ApplySettingsFromCurrent()
        {
            var s = SettingsService.Shared.Current;
            var accent = ResolveAccentColor();
            Application.Current.Resources["NotchAccentBrush"] = new SolidColorBrush(accent);

            SettingsBtn.Visibility = s.ShowSettingsIconInNotch ? Visibility.Visible : Visibility.Collapsed;
            UpdateIslandShadow();

            _hoverOpenTimer.Interval = TimeSpan.FromMilliseconds(Math.Clamp(s.HoverDelaySeconds * 1000.0, 0, 1000));

            ApplyWindowDisplayAffinity();
            _hotkeys.ReloadFromSettings();
            RepositionToDock();
            ApplyCollapsedAppearance();
            HomeView.ApplySettings();
            UpdateClosedBanner();

            if (_currentTab == NotchTab.MediaDeck)
            {
                MediaDeckIcon.Stroke = new SolidColorBrush(accent);
            }
        }

        // MARK: - Phase 2 Interactive Screenshot & Selection Translation Flows

        public async void StartInteractiveScreenshot()
        {
            if (_isCapturingScreen) return;
            _isCapturingScreen = true;
            bool wasExpanded = _isExpanded;

            try
            {
                SetExpanded(false);
                Visibility = Visibility.Hidden;
                await Task.Delay(180);

                var overlay = new CaptureOverlayWindow();
                bool capturedOk = false;
                overlay.CaptureCompleted += ok => capturedOk = ok;
                overlay.Closed += (_, _) =>
                {
                    Dispatcher.BeginInvoke(() =>
                    {
                        _isCapturingScreen = false;
                        if (!_isHiddenForFullscreen)
                        {
                            Visibility = Visibility.Visible;
                            Topmost = false;
                            Topmost = true;
                        }
                        if (capturedOk)
                        {
                            if (wasExpanded)
                            {
                                SetExpanded(true);
                                SelectTab(NotchTab.Capture);
                            }
                            else
                            {
                                ShowClosedToast("截屏已吸入灵动岛");
                            }
                        }
                    });
                };
                overlay.Show();
                overlay.Activate();
            }
            catch
            {
                _isCapturingScreen = false;
                if (!_isHiddenForFullscreen) Visibility = Visibility.Visible;
            }
        }

        public void ToggleScrollingCaptureFromHotkey()
        {
            if (_activeScrollingOverlay != null)
            {
                _activeScrollingOverlay.TriggerFinishOrCancelFromHotkey();
                return;
            }
            StartScrollingCapture();
        }

        public async void StartScrollingCapture()
        {
            if (_isCapturingScreen || _activeScrollingOverlay != null) return;
            _isCapturingScreen = true;
            bool wasExpanded = _isExpanded;

            try
            {
                SetExpanded(false);
                Visibility = Visibility.Hidden;
                await Task.Delay(180);

                var picker = new CaptureOverlayWindow(
                    regionPickOnly: true,
                    customGuideText: "拖动框选长截图区域 · 松手后自动滚动拼接，动鼠标可切手动（右键或 Esc 取消）");
                System.Drawing.Rectangle? chosen = null;
                picker.RegionSelected += rect => chosen = rect;
                picker.Closed += (_, _) =>
                {
                    _ = Dispatcher.BeginInvoke(async () =>
                    {
                        if (!_isHiddenForFullscreen)
                        {
                            Visibility = Visibility.Visible;
                            Topmost = false;
                            Topmost = true;
                        }

                        if (chosen == null || chosen.Value.Width < 60 || chosen.Value.Height < 80)
                        {
                            _isCapturingScreen = false;
                            return;
                        }

                        await Task.Delay(120);
                        var scroller = new ScrollingCaptureOverlayWindow(chosen.Value);
                        _activeScrollingOverlay = scroller;
                        scroller.SessionCompleted += savedOk =>
                        {
                            _ = Dispatcher.BeginInvoke(() =>
                            {
                                _activeScrollingOverlay = null;
                                _isCapturingScreen = false;
                                if (savedOk)
                                {
                                    if (wasExpanded)
                                    {
                                        SetExpanded(true);
                                        SelectTab(NotchTab.Capture);
                                    }
                                    else
                                    {
                                        ShowClosedToast("长截图已吸入灵动岛并复制");
                                    }
                                }
                            });
                        };
                        scroller.Show();
                    });
                };
                picker.Show();
                picker.Activate();
            }
            catch
            {
                _activeScrollingOverlay = null;
                _isCapturingScreen = false;
                if (!_isHiddenForFullscreen) Visibility = Visibility.Visible;
            }
        }

        public async void StartFullscreenRecording()
        {
            SetExpanded(false);
            await Task.Delay(220);
            await ScreenRecorderService.Shared.StartRecordingAsync(null);
        }

        public async void StartRegionRecording()
        {
            if (_isCapturingScreen) return;
            _isCapturingScreen = true;
            try
            {
                SetExpanded(false);
                Visibility = Visibility.Hidden;
                await Task.Delay(180);

                var overlay = new CaptureOverlayWindow(regionPickOnly: true);
                System.Drawing.Rectangle? chosen = null;
                overlay.RegionSelected += rect => chosen = rect;
                overlay.Closed += (_, _) =>
                {
                    Dispatcher.BeginInvoke(async () =>
                    {
                        _isCapturingScreen = false;
                        if (!_isHiddenForFullscreen)
                        {
                            Visibility = Visibility.Visible;
                            Topmost = false;
                            Topmost = true;
                        }
                        if (chosen != null)
                        {
                            await Task.Delay(120);
                            await ScreenRecorderService.Shared.StartRecordingAsync(chosen);
                        }
                    });
                };
                overlay.Show();
                overlay.Activate();
            }
            catch
            {
                _isCapturingScreen = false;
                if (!_isHiddenForFullscreen) Visibility = Visibility.Visible;
            }
        }

        public void StartWindowCenterPicker()
        {
            SetExpanded(false);
            WindowCenterService.Shared.StartPicker();
        }

        private async void OnClosedStopRecClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            var item = await ScreenRecorderService.Shared.StopRecordingAsync();
            if (item != null)
            {
                SetExpanded(true);
                SelectTab(NotchTab.Capture);
                CaptureView.SwitchToRecordingSubMode();
            }
        }

        private async Task TriggerSelectionTranslateAsync()
        {
            try
            {
                // Fire non-destructive Ctrl+C BEFORE activating/expanding the notch
                var translateTask = TranslationService.Shared.GrabSelectionAndTranslateAsync();
                await Task.Delay(155);
                SetExpanded(true);
                SelectTab(NotchTab.Translate);
                await translateTask;
            }
            catch { }
        }

        public void RepositionToDock()
        {
            double screenWidth = SystemParameters.PrimaryScreenWidth;
            Top = 0;

            Left = SettingsService.Shared.Current.DockPosition switch
            {
                DockPosition.Left => Math.Max(12, screenWidth * 0.16 - Width / 2.0),
                DockPosition.Right => Math.Min(screenWidth - Width - 12, screenWidth * 0.84 - Width / 2.0),
                _ => (screenWidth - Width) / 2.0
            };
        }

        public void ToggleExpandedFromUser() => SetExpanded(!_isExpanded);

        public void ApplyCollapsedAppearance()
        {
            if (_isExpanded) return;

            bool recActive = ScreenRecorderService.Shared.IsRecording || ScreenRecorderService.Shared.IsFinalizing;
            bool taskActive = ArchiveService.Shared.ShouldShowClosedBanner || ConverterService.Shared.Phase == ConverterPhase.Converting;
            bool timerUrgent = TimerService.Shared.IsCountdownCompleted || TimerService.Shared.IsCountdownCritical();
            bool aiAlertActive = _activeAiLowAlert != null;
            bool peek = SettingsService.Shared.Current.PeekModeEnabled && string.IsNullOrEmpty(_activeToastMessage) && !recActive && !taskActive && !timerUrgent && !aiAlertActive;
            PeekBar.Visibility = peek ? Visibility.Visible : Visibility.Collapsed;
            ClosedPillContent.Visibility = peek ? Visibility.Collapsed : Visibility.Visible;

            double pillH = GetCollapsedPillHeight();
            double targetW = peek ? PeekWidth : ComputeCollapsedPillWidth();
            double targetH = peek ? PeekHeight : pillH;
            AnimateIslandSize(targetW, targetH, peek ? 4 : Math.Min(18, pillH / 2.0));
            UpdateClosedTimerLoop();
        }

        private double ComputeCollapsedPillWidth()
        {
            if (ScreenRecorderService.Shared.IsRecording || ScreenRecorderService.Shared.IsFinalizing) return 268;
            if (ArchiveService.Shared.ShouldShowClosedBanner || ConverterService.Shared.Phase == ConverterPhase.Converting)
                return Math.Max(CollapsedPillWidth, 290);
            if (TimerService.Shared.IsCountdownCompleted) return 304;
            if (_activeAiLowAlert != null) return 288;
            double lyricsW = GetCollapsedLyricsWidth();
            if (_activeAiLowAlert != null)
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(239, 68, 68));
                string hint = string.IsNullOrWhiteSpace(_activeAiLowAlert.ResetHint) ? "" : $" · {_activeAiLowAlert.ResetHint}";
                ClosedBannerText.Text = $"{_activeAiLowAlert.ProviderName} 仅剩 {_activeAiLowAlert.RemainingPercent}%{hint}";
                ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                if (!_isExpanded) ApplyCollapsedAppearance();
                return;
            }

            if (!string.IsNullOrEmpty(_activeToastMessage)) return Math.Max(320, lyricsW);
            var track = MusicService.Shared.CurrentTrack;
            var s = SettingsService.Shared.Current;
            bool musicPlaying = track.HasTrack && track.IsPlaying;
            bool timerActive = TimerService.Shared.HasActiveTimer;
            if (musicPlaying)
            {
                double baseW = (s.EnableLyrics && s.ShowClosedLyrics) ? lyricsW : CollapsedPillWidth;
                return timerActive ? Math.Min(540, baseW + 86) : baseW;
            }
            if (timerActive) return 236;
            return CollapsedPillWidth;
        }

        private void UpdateClosedTimerLoop()
        {
            bool shouldTick = !_isExpanded && TimerService.Shared.HasRunningTimer;
            if (shouldTick)
            {
                if (!_closedTimerTick.IsEnabled) _closedTimerTick.Start();
            }
            else
            {
                if (_closedTimerTick.IsEnabled) _closedTimerTick.Stop();
            }
        }

        public void SetExpanded(bool expand)
        {
            if (_isExpanded == expand) return;
            _isExpanded = expand;
            _hoverOpenTimer.Stop();
            _hoverCloseTimer.Stop();

            if (expand)
            {
                _closedTimerTick.Stop();
                CollapsedHost.Visibility = Visibility.Collapsed;
                ExpandedHost.Visibility = Visibility.Visible;
                UpdateIndicators();
                AnimateIslandSize(ExpandedWidth, ExpandedHeight, 22);
            }
            else
            {
                DisableKeyboardActivation();
                _isDragOverNotch = false;
                ExpandedHost.Visibility = Visibility.Collapsed;
                CollapsedHost.Visibility = Visibility.Visible;
                ApplyCollapsedAppearance();
            }
            UpdateIslandShadow();
        }

        private void UpdateIslandShadow()
        {
            // Match macOS ContentView 1:1: zero shadow on idle collapsed notch (razor-sharp hardware-notch edge),
            // symmetric unclipped soft shadow when expanded or hovered.
            bool showShadow = SettingsService.Shared.Current.EnableWindowShadow && (_isExpanded || _isIslandHovered);
            if (showShadow)
            {
                if (IslandShell.Effect == null)
                {
                    IslandShell.Effect = new DropShadowEffect
                    {
                        Color = Colors.Black,
                        Direction = 270,
                        BlurRadius = 20,
                        ShadowDepth = 4,
                        Opacity = 0.68
                    };
                }
            }
            else if (IslandShell.Effect != null)
            {
                IslandShell.Effect = null;
            }
        }

        private void AnimateIslandSize(double targetWidth, double targetHeight, double bottomCornerRadius)
        {
            if (Math.Abs(targetWidth - _lastAnimTargetW) < 0.5 &&
                Math.Abs(targetHeight - _lastAnimTargetH) < 0.5 &&
                Math.Abs(bottomCornerRadius - _lastAnimTargetRadius) < 0.5)
            {
                return;
            }
            _lastAnimTargetW = targetWidth;
            _lastAnimTargetH = targetHeight;
            _lastAnimTargetRadius = bottomCornerRadius;

            if (double.IsNaN(IslandShell.Width)) IslandShell.Width = CollapsedPillWidth;
            if (double.IsNaN(IslandShell.Height)) IslandShell.Height = GetCollapsedPillHeight();

            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
            var duration = TimeSpan.FromMilliseconds(210);

            IslandShell.BeginAnimation(WidthProperty, new DoubleAnimation(targetWidth, duration) { EasingFunction = ease });
            IslandShell.BeginAnimation(HeightProperty, new DoubleAnimation(targetHeight, duration) { EasingFunction = ease });
            IslandShell.CornerRadius = new CornerRadius(0, 0, bottomCornerRadius, bottomCornerRadius);
            UpdateContentCornerClip();
        }

        private void UpdateContentCornerClip()
        {
            double w = IslandContentHost.ActualWidth;
            double h = IslandContentHost.ActualHeight;
            if (w <= 0 || h <= 0) return;
            double r = Math.Min(IslandShell.CornerRadius.BottomLeft, Math.Min(w / 2.0, h));
            if (r <= 0.5)
            {
                IslandContentHost.Clip = new RectangleGeometry(new Rect(0, 0, w, h));
            }
            else
            {
                // Shift top edge up by r so top corners remain square while bottom corners clip cleanly to exact radius r
                IslandContentHost.Clip = new RectangleGeometry(new Rect(0, -r, w, h + r), r, r);
            }
        }

        private void EnableKeyboardActivationForCurrentSession()
        {
            if (_hwnd == IntPtr.Zero) return;
            _allowKeyboardActivation = true;
            long exStyle = Win32Native.GetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE);
            if ((exStyle & Win32Native.WS_EX_NOACTIVATE) != 0)
            {
                exStyle &= ~Win32Native.WS_EX_NOACTIVATE;
                Win32Native.SetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE, exStyle);
            }
            Win32Native.SetForegroundWindow(_hwnd);
            Activate();
        }

        private void DisableKeyboardActivation()
        {
            if (!_allowKeyboardActivation) return;
            _allowKeyboardActivation = false;
            if (_hwnd == IntPtr.Zero) return;
            long exStyle = Win32Native.GetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE);
            exStyle |= Win32Native.WS_EX_NOACTIVATE;
            Win32Native.SetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE, exStyle);
            Keyboard.ClearFocus();
        }

        private void CheckFullscreenAutoHide()
        {
            if (_isCapturingScreen) return;

            if (!SettingsService.Shared.Current.AutoHideInFullscreen)
            {
                if (_isHiddenForFullscreen)
                {
                    _isHiddenForFullscreen = false;
                    Visibility = Visibility.Visible;
                }
                return;
            }

            bool isFullscreen = _fullscreenMonitor.IsFullscreenAppActiveOnPrimaryMonitor(_hwnd);
            if (isFullscreen && !_isHiddenForFullscreen)
            {
                _isHiddenForFullscreen = true;
                SetExpanded(false);
                Visibility = Visibility.Hidden;
            }
            else if (!isFullscreen && _isHiddenForFullscreen)
            {
                _isHiddenForFullscreen = false;
                Visibility = Visibility.Visible;
                Topmost = false;
                Topmost = true;
            }
        }

        private void HandleDdcVolumeKey(int deltaPercent)
        {
            if (!AudioControlService.Shared.IsUsingDdcBridge) return;
            var (vol, muted) = AudioControlService.Shared.StepDdcMasterVolume(deltaPercent);
            ShowClosedToast(muted ? "🔇 显示器音量 0%（静音）" : $"🔊 显示器音量 {vol}%", 1.6);
        }

        private void HandleDdcMuteKey()
        {
            if (!AudioControlService.Shared.IsUsingDdcBridge) return;
            var (vol, muted) = AudioControlService.Shared.ToggleMasterMuteWithResult();
            ShowClosedToast(muted ? "🔇 显示器已静音" : $"🔊 显示器音量 {vol}%", 1.6);
        }

        private void ShowClosedToast(string message, double durationSeconds = 4.0)
        {
            _activeToastMessage = message;
            _toastTimer.Stop();
            _toastTimer.Interval = TimeSpan.FromSeconds(durationSeconds);
            _toastTimer.Start();
            UpdateClosedBanner();
            if (!_isExpanded) ApplyCollapsedAppearance();
        }

        private void FlashImeBadgeInNotch(InputTargetLanguage language)
        {
            if (_isHiddenForFullscreen) return;
            _activeImeBadge = language;
            _imeFlashTimer.Stop();
            _imeFlashTimer.Start();
            UpdateClosedBanner();
        }

        private void ShowAiLowQuotaAlert(AiLowQuotaAlert alert)
        {
            if (_isHiddenForFullscreen || !AiQuotaService.Shared.IsEnabled) return;
            _activeAiLowAlert = alert;
            _aiAlertTimer.Stop();
            _aiAlertTimer.Start();
            UpdateClosedBanner();
            if (!_isExpanded) ApplyCollapsedAppearance();
        }

        private void UpdateIndicators()
        {
            TransferLiveDot.Visibility = LanTransferService.Shared.IsRunning ? Visibility.Visible : Visibility.Collapsed;
            CaptureRecLiveDot.Visibility = ScreenRecorderService.Shared.IsRecording ? Visibility.Visible : Visibility.Collapsed;
            CalcTimerLiveDot.Visibility = TimerService.Shared.HasActiveTimer ? Visibility.Visible : Visibility.Collapsed;
            if (TimerService.Shared.HasActiveTimer)
            {
                CalcTimerLiveDot.Fill = new SolidColorBrush(TimerService.Shared.GetTabIndicatorColor());
            }
            var disp = DisplayControlService.Shared.GetStateSnapshot();
            bool aiLowWarn = AiQuotaService.Shared.HasAnyLowQuotaWarning();
            MediaDeckActiveDot.Visibility = (disp.NightModeEnabled || disp.KeepAwakeEnabled || aiLowWarn) ? Visibility.Visible : Visibility.Collapsed;
            MediaDeckActiveDot.Fill = new SolidColorBrush(aiLowWarn ? Color.FromRgb(239, 68, 68) : Color.FromRgb(245, 158, 11));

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
                    KvmHeaderOnlineDot.Visibility = Visibility.Collapsed;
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
                    KvmHeaderOnlineDot.Visibility = online ? Visibility.Visible : Visibility.Collapsed;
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
            ClosedBannerText.Visibility = Visibility.Visible;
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

        private void UpdateClosedBanner()
        {
            double pillH = GetCollapsedPillHeight();
            double radius = Math.Min(18, pillH / 2.0);
            var accent = ResolveAccentColor();
            HideClosedTimerElements();
            ClosedBannerText.Foreground = Brushes.White;

            var rec = ScreenRecorderService.Shared;
            if (rec.IsRecording || rec.IsFinalizing)
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(239, 68, 68));
                ClosedBannerText.Text = rec.IsFinalizing ? "正在保存录屏…" : $"录屏中 · {rec.FormattedElapsed}";
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                ClosedStopRecBtn.Visibility = rec.IsRecording ? Visibility.Visible : Visibility.Collapsed;
                ClosedKvmBtn.Visibility = Visibility.Collapsed;
                if (!_isExpanded) ApplyCollapsedAppearance();
                return;
            }
            ClosedStopRecBtn.Visibility = Visibility.Collapsed;

            var kvm = KvmService.Shared;
            if (kvm.IsActiveSession)
            {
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
                if (!_isExpanded && !SettingsService.Shared.Current.PeekModeEnabled)
                {
                    AnimateIslandSize(Math.Max(CollapsedPillWidth, 276), pillH, radius);
                }
                return;
            }
            ClosedKvmBtn.Visibility = Visibility.Collapsed;

            var arch = ArchiveService.Shared;
            if (arch.ShouldShowClosedBanner)
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(arch.IsBusy ? accent : Color.FromRgb(34, 197, 94));
                ClosedBannerText.Text = arch.IsBusy
                    ? $"{(string.IsNullOrEmpty(arch.ActiveActionTitle) ? "归档中" : arch.ActiveActionTitle)} · {(int)Math.Round(arch.Progress * 100)}%"
                    : (arch.ClosedDoneBanner ?? "");
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                if (!_isExpanded) ApplyCollapsedAppearance();
                return;
            }

            var conv = ConverterService.Shared;
            if (conv.Phase == ConverterPhase.Converting)
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(accent);
                ClosedBannerText.Text = $"转 {conv.ActiveTargetTitle} · {(int)Math.Round(conv.Progress * 100)}%";
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                if (!_isExpanded) ApplyCollapsedAppearance();
                return;
            }

            var timer = TimerService.Shared;
            var nowUtc = DateTimeOffset.UtcNow;
            if (timer.IsCountdownCompleted)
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
                if (!_isExpanded) ApplyCollapsedAppearance();
                return;
            }

            if (_activeAiLowAlert != null)
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(239, 68, 68));
                string hint = string.IsNullOrWhiteSpace(_activeAiLowAlert.ResetHint) ? "" : $" · {_activeAiLowAlert.ResetHint}";
                ClosedBannerText.Text = $"{_activeAiLowAlert.ProviderName} 仅剩 {_activeAiLowAlert.RemainingPercent}%{hint}";
                ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                if (!_isExpanded) ApplyCollapsedAppearance();
                return;
            }

            if (!string.IsNullOrEmpty(_activeToastMessage))
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94));
                ClosedBannerText.Text = _activeToastMessage;
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                return;
            }

            if (_activeImeBadge.HasValue)
            {
                bool isZh = _activeImeBadge.Value == InputTargetLanguage.Chinese;
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(isZh ? Color.FromRgb(245, 158, 11) : Color.FromRgb(56, 189, 248));
                ClosedBannerText.Text = isZh ? "中 · 中文输入" : "EN · English";
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                if (!_isExpanded && !SettingsService.Shared.Current.PeekModeEnabled)
                {
                    AnimateIslandSize(CollapsedPillWidth, pillH, radius);
                }
                return;
            }

            var track = MusicService.Shared.CurrentTrack;
            var s = SettingsService.Shared.Current;
            if (track.HasTrack && track.IsPlaying)
            {
                var art = track.AlbumArt ?? track.AppIcon;
                if (art != null)
                {
                    ClosedAlbumArt.Source = art;
                    ClosedArtHost.Visibility = Visibility.Visible;
                    ClosedStatusDot.Visibility = Visibility.Collapsed;
                }
                else
                {
                    ClosedArtHost.Visibility = Visibility.Collapsed;
                    ClosedStatusDot.Visibility = Visibility.Visible;
                    ClosedStatusDot.Fill = new SolidColorBrush(accent);
                }

                string bannerText;
                if (s.EnableLyrics && s.ShowClosedLyrics)
                {
                    string line = LyricsService.Shared.GetActiveLine(track.PositionSeconds);
                    bannerText = string.IsNullOrWhiteSpace(line) ? track.Title : line;
                }
                else
                {
                    bannerText = string.IsNullOrWhiteSpace(track.Artist) ? track.Title : $"{track.Title} · {track.Artist}";
                }

                ClosedBannerText.Text = bannerText;

                // Music + Timer Dual Coexistence on right side
                if (timer.HasActiveTimer)
                {
                    var mode = timer.GetPrimaryClosedMode(nowUtc);
                    ClosedRightBadge.Visibility = Visibility.Collapsed;
                    ClosedTimerCoexistChip.Visibility = Visibility.Visible;
                    RenderClosedTimerMiniRing(leftHost: false, mode, nowUtc);
                }
                else
                {
                    ClosedRightBadge.Visibility = Visibility.Visible;
                }

                if (!_isExpanded && (!s.PeekModeEnabled || timer.IsCountdownCritical(nowUtc)))
                {
                    ApplyCollapsedAppearance();
                }
                UpdateClosedTimerLoop();
                return;
            }

            // Standalone Timer in Closed Pill (when no music is playing)
            if (timer.HasActiveTimer)
            {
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
                if (!_isExpanded && (!s.PeekModeEnabled || isCrit))
                {
                    ApplyCollapsedAppearance();
                }
                UpdateClosedTimerLoop();
                return;
            }

            var idleAiItems = AiQuotaService.Shared.GetIdleMiniRingSnapshots();
            if (idleAiItems.Count > 0)
            {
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
                        Data = CalculatorTabView.BuildArcGeometry(7, 7, 6, 0, Math.Clamp(ai.PrimaryRemainingPercent / 100.0, 0.04, 0.9999))
                    });
                    chip.Children.Add(miniCanvas);
                    chip.Children.Add(new TextBlock
                    {
                        Text = $"{Math.Round(ai.PrimaryRemainingPercent):0}%",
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
                    AnimateIslandSize(Math.Max(CollapsedPillWidth, idleAiItems.Count * 54 + 28), pillH, radius);
                }
                UpdateClosedTimerLoop();
                return;
            }

            ClosedArtHost.Visibility = Visibility.Collapsed;
            ClosedStatusDot.Visibility = LanTransferService.Shared.IsRunning ? Visibility.Visible : Visibility.Collapsed;
            ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94));
            ClosedBannerText.Text = "";
            ClosedRightBadge.Visibility = Visibility.Collapsed;

            if (!_isExpanded && !s.PeekModeEnabled)
            {
                AnimateIslandSize(CollapsedPillWidth, pillH, radius);
            }
            UpdateClosedTimerLoop();
        }

        private void SelectTab(NotchTab tab)
        {
            if (tab != NotchTab.MediaDeck)
            {
                _lastNonDeckTab = tab;
                var s = SettingsService.Shared.Current;
                if (s.RememberLastTab && s.LastTabIndex != (int)tab)
                {
                    s.LastTabIndex = (int)tab;
                    SettingsService.Shared.SaveSilent();
                }
            }
            _currentTab = tab;

            DisableKeyboardActivation();

            HomeView.Visibility = tab == NotchTab.Home ? Visibility.Visible : Visibility.Collapsed;
            ShelfView.Visibility = tab == NotchTab.Shelf ? Visibility.Visible : Visibility.Collapsed;
            CaptureView.Visibility = tab == NotchTab.Capture ? Visibility.Visible : Visibility.Collapsed;
            TranslateView.Visibility = tab == NotchTab.Translate ? Visibility.Visible : Visibility.Collapsed;
            ClipboardView.Visibility = tab == NotchTab.Clipboard ? Visibility.Visible : Visibility.Collapsed;
            CalculatorView.Visibility = tab == NotchTab.Calculator ? Visibility.Visible : Visibility.Collapsed;
            ConvertView.Visibility = tab == NotchTab.Convert ? Visibility.Visible : Visibility.Collapsed;
            TransferView.Visibility = tab == NotchTab.Transfer ? Visibility.Visible : Visibility.Collapsed;
            MediaDeckView.Visibility = tab == NotchTab.MediaDeck ? Visibility.Visible : Visibility.Collapsed;

            var tabButtons = new Dictionary<NotchTab, Button>
            {
                [NotchTab.Home] = TabHome,
                [NotchTab.Shelf] = TabShelf,
                [NotchTab.Capture] = TabCapture,
                [NotchTab.Translate] = TabTranslate,
                [NotchTab.Clipboard] = TabClipboard,
                [NotchTab.Calculator] = TabCalc,
                [NotchTab.Convert] = TabConvert,
                [NotchTab.Transfer] = TabTransfer
            };

            foreach (var (t, btn) in tabButtons)
            {
                bool active = t == tab;
                // Matches macOS secondarySystemFill (#2AFFFFFF) + crisp pure white active label
                btn.Background = new SolidColorBrush(active ? Color.FromArgb(42, 255, 255, 255) : Colors.Transparent);
                btn.BorderBrush = Brushes.Transparent;
                btn.BorderThickness = new Thickness(0);
                btn.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147));
                btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }

            bool deckActive = tab == NotchTab.MediaDeck;
            MediaDeckBtn.Background = new SolidColorBrush(deckActive ? Color.FromArgb(51, 255, 255, 255) : Colors.Transparent);
            MediaDeckIcon.Stroke = new SolidColorBrush(deckActive ? ResolveAccentColor() : Color.FromArgb(245, 255, 255, 255));
        }

        // MARK: - Hover & Spring-Loaded Drag-and-Drop (ONLY Shelf / Convert / Transfer, 1:1 macOS)

        private void OnIslandMouseEnter(object sender, MouseEventArgs e)
        {
            _isIslandHovered = true;
            UpdateIslandShadow();
            _hoverCloseTimer.Stop();
            if (!_isExpanded && SettingsService.Shared.Current.HoverToOpen)
            {
                if (_hoverOpenTimer.Interval <= TimeSpan.Zero)
                {
                    SetExpanded(true);
                }
                else
                {
                    _hoverOpenTimer.Start();
                }
            }
        }

        private void OnIslandMouseLeave(object sender, MouseEventArgs e)
        {
            _isIslandHovered = false;
            UpdateIslandShadow();
            _hoverOpenTimer.Stop();
            if (_isExpanded && !ShouldKeepOpen())
            {
                _hoverCloseTimer.Start();
            }
        }

        private void OnIslandMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
        {
            if (!_isExpanded)
            {
                if (ArchiveService.Shared.ShouldShowClosedBanner)
                {
                    ArchiveService.Shared.DismissClosedDoneBanner();
                    ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Archive;
                    SelectTab(NotchTab.Convert);
                }
                else if (ConverterService.Shared.Phase == ConverterPhase.Converting)
                {
                    ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Convert;
                    SelectTab(NotchTab.Convert);
                }
                else if (TimerService.Shared.IsCountdownCompleted ||
                         (TimerService.Shared.HasActiveTimer && !(MusicService.Shared.CurrentTrack.HasTrack && MusicService.Shared.CurrentTrack.IsPlaying)))
                {
                    SelectTab(NotchTab.Calculator);
                    CalculatorView.SwitchToTimerSubMode();
                }
                else if (_activeAiLowAlert != null ||
                         (AiQuotaService.Shared.GetIdleMiniRingSnapshots().Count > 0 && !(MusicService.Shared.CurrentTrack.HasTrack && MusicService.Shared.CurrentTrack.IsPlaying)))
                {
                    _activeAiLowAlert = null;
                    _aiAlertTimer.Stop();
                    AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                    SelectTab(NotchTab.MediaDeck);
                }
                SetExpanded(true);
            }
        }

        private void OnIslandDragEnter(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.UnicodeText))
            {
                _isDragOverNotch = true;
                _hoverCloseTimer.Stop();
                if (!_isExpanded)
                {
                    SetExpanded(true);
                    if (!IsDropTargetTab(_currentTab))
                    {
                        SelectTab(NotchTab.Shelf);
                    }
                }
                e.Effects = DragDropEffects.Copy;
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
        }

        private void OnIslandDragOver(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.UnicodeText))
            {
                _isDragOverNotch = true;
                _hoverCloseTimer.Stop();
                if (!_isExpanded)
                {
                    SetExpanded(true);
                    if (!IsDropTargetTab(_currentTab))
                    {
                        SelectTab(NotchTab.Shelf);
                    }
                }
                e.Effects = DragDropEffects.Copy;
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
        }

        private void OnIslandDragLeave(object sender, DragEventArgs e)
        {
            // Do not instantly drop _isDragOverNotch when moving across child element boundaries inside the island
            Dispatcher.BeginInvoke(async () =>
            {
                await Task.Delay(220);
                if (!IsCursorInsideIsland())
                {
                    _isDragOverNotch = false;
                    if (_isExpanded && !ShouldKeepOpen())
                    {
                        _hoverCloseTimer.Start();
                    }
                }
            });
        }

        private async void OnIslandDrop(object sender, DragEventArgs e)
        {
            _isDragOverNotch = false;
            if (e.Handled) return;

            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                e.Handled = true;
                await RouteFallbackDroppedFilesAsync(files);
            }
            else if (e.Data.GetDataPresent(DataFormats.UnicodeText) &&
                     e.Data.GetData(DataFormats.UnicodeText) is string text && !string.IsNullOrWhiteSpace(text))
            {
                e.Handled = true;
                if (!_isExpanded) SetExpanded(true);
                if (_currentTab == NotchTab.Transfer)
                {
                    await TransferView.HandleDroppedTextFromExternalAsync(text);
                }
            }
        }

        private async Task RouteFallbackDroppedFilesAsync(string[] files)
        {
            if (files.Length == 0) return;
            if (!_isExpanded) SetExpanded(true);

            if (_currentTab == NotchTab.Convert)
            {
                ConvertView.HandleExternalDroppedFiles(files);
            }
            else if (_currentTab == NotchTab.Transfer)
            {
                await TransferView.HandleDroppedFilesFromExternalAsync(files);
            }
            else
            {
                if (_currentTab != NotchTab.Shelf) SelectTab(NotchTab.Shelf);
                ShelfService.Shared.AddPaths(files);
            }
        }

        private void OnTabDragEnter(object sender, DragEventArgs e)
        {
            if (!e.Data.GetDataPresent(DataFormats.FileDrop) && !e.Data.GetDataPresent(DataFormats.UnicodeText))
                return;

            if (sender is not Button btn || btn.Tag is not string tag ||
                !Enum.TryParse<NotchTab>(tag, out var targetTab) || !IsDropTargetTab(targetTab))
            {
                e.Effects = DragDropEffects.None;
                return;
            }

            _isDragOverNotch = true;
            _hoverCloseTimer.Stop();
            if (!_isExpanded) SetExpanded(true);

            if (_currentTab != targetTab)
            {
                SelectTab(targetTab);
            }

            var accent = ResolveAccentColor();
            btn.BorderBrush = new SolidColorBrush(Color.FromArgb(165, accent.R, accent.G, accent.B));
            btn.BorderThickness = new Thickness(1);
            e.Effects = DragDropEffects.Copy;
            e.Handled = true;
        }

        private void OnTabDragOver(object sender, DragEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag &&
                Enum.TryParse<NotchTab>(tag, out var targetTab) && IsDropTargetTab(targetTab) &&
                (e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.UnicodeText)))
            {
                _isDragOverNotch = true;
                _hoverCloseTimer.Stop();
                if (!_isExpanded) SetExpanded(true);
                if (_currentTab != targetTab)
                {
                    SelectTab(targetTab);
                }
                e.Effects = DragDropEffects.Copy;
                e.Handled = true;
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
        }

        private void OnTabDragLeave(object sender, DragEventArgs e)
        {
            if (sender is Button btn)
            {
                btn.BorderBrush = Brushes.Transparent;
                btn.BorderThickness = new Thickness(0);
            }
        }

        private async void OnTabDrop(object sender, DragEventArgs e)
        {
            _isDragOverNotch = false;
            if (sender is not Button btn || btn.Tag is not string tag ||
                !Enum.TryParse<NotchTab>(tag, out var targetTab) || !IsDropTargetTab(targetTab))
            {
                return;
            }

            btn.BorderBrush = Brushes.Transparent;
            btn.BorderThickness = new Thickness(0);
            SelectTab(targetTab);

            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                if (targetTab == NotchTab.Transfer)
                {
                    await TransferView.HandleDroppedFilesFromExternalAsync(files);
                    e.Handled = true;
                }
                else if (targetTab == NotchTab.Convert)
                {
                    ConvertView.HandleExternalDroppedFiles(files);
                    e.Handled = true;
                }
                else if (targetTab == NotchTab.Shelf)
                {
                    ShelfService.Shared.AddPaths(files);
                    e.Handled = true;
                }
            }
        }

        private void OnTabClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag && Enum.TryParse<NotchTab>(tag, out var tab))
            {
                SelectTab(tab);
            }
        }

        private void OnMediaDeckToggleClick(object sender, RoutedEventArgs e)
        {
            SelectTab(_currentTab == NotchTab.MediaDeck ? _lastNonDeckTab : NotchTab.MediaDeck);
        }

        private void OnCenterWindowClick(object sender, RoutedEventArgs e)
        {
            StartWindowCenterPicker();
        }

        private void OnKvmHeaderClick(object sender, RoutedEventArgs e)
        {
            if (string.Equals(KvmHeaderBtn.Tag as string, "release", StringComparison.Ordinal))
            {
                KvmService.Shared.ReleaseControlOnly();
            }
            else
            {
                KvmService.Shared.StartPrimaryControl();
            }
        }

        private void OnClosedKvmBtnClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            KvmService.Shared.ReleaseControlOnly();
        }

        private void OnClosedTimerCoexistClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            SelectTab(NotchTab.Calculator);
            CalculatorView.SwitchToTimerSubMode();
            SetExpanded(true);
        }

        private void OnClosedTimerExtendClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            TimerService.Shared.ExtendCountdown(60);
        }

        private void OnClosedTimerDismissClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            TimerService.Shared.DismissCompletedCountdown();
        }

        private void OnCollapseClick(object sender, RoutedEventArgs e) => SetExpanded(false);

        private void OnSettingsClick(object sender, RoutedEventArgs e) => OpenSettingsRequested?.Invoke(null);
    }
}
