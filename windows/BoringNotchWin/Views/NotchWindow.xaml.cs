using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.Linq;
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
        private const double CollapsedPillWidth = 250;
        private const double PeekWidth = 116;
        private const double PeekHeight = 8;

        private bool _isExpandedLocked;
        private readonly DispatcherTimer _microWidgetTimer;
        private bool waveRunning;
        private int expansionGeneration;
        private NotchTab? beforeDrag;
        private (NotchTab Tab, long Time)? recentDrop;

        private void SetSpectrum(bool play)
        {
            play &= SystemParameters.ClientAreaAnimation && IsVisible && !_isExpanded && !_isHiddenForFullscreen;
            if (play == waveRunning) return;
            waveRunning = play;
            FrameworkElement[] bars = { WaveBar0, WaveBar1, WaveBar2, WaveBar3 };
            double[] periods = { 2.8, 3.5, 4.1, 3.2 };
            double[][] heights = {
                new[] { 5d,13,6,11,6,14,8,12,5,10,5 }, new[] { 5d,9,14,6,12,7,10,6,13,6,5 },
                new[] { 5d,12,6,14,8,10,5,13,7,11,5 }, new[] { 5d,8,12,5,11,13,7,9,6,13,5 }
            };
            for (int i=0; i<bars.Length; i++)
            {
                if (!play) { bars[i].BeginAnimation(HeightProperty,null); continue; }
                var keys = new DoubleAnimationUsingKeyFrames { RepeatBehavior = RepeatBehavior.Forever };
                for (int j=0; j<=10; j++)
                    keys.KeyFrames.Add(new LinearDoubleKeyFrame(heights[i][j], KeyTime.FromTimeSpan(TimeSpan.FromSeconds(periods[i]*j/10))));
                bars[i].BeginAnimation(HeightProperty,keys);
            }
        }
        private long _lastNetRxBytes;
        private long _lastNetTxBytes;
        private long _lastNetSampleMs;
        private double _cachedNetRxBps;
        private double _cachedNetTxBps;
        private TimeSpan _lastProcCpu;
        private long _lastCpuSampleMs;
        private double _cachedCpuPct;

        private readonly FullscreenMonitorService _fullscreenMonitor = new();
        private readonly SystemScreenshotImport _systemShots = new();
        private readonly GlobalHotkeyService _hotkeys = new();
        private readonly SpringAnimator _spring = new();
        private readonly RectangleGeometry _contentClipGeometry = new();
        private readonly LinearGradientBrush _ambientGlowBrush;
        private readonly GradientStop _ambientGlowTopStop;
        private readonly GradientStop _ambientGlowMidStop;
        private readonly GradientStop _ambientGlowBottomStop;
        private readonly SolidColorBrush _ambientBorderBrush = new(Color.FromArgb(22, 255, 255, 255));
        private double _ambientR = 92;
        private double _ambientG = 184;
        private double _ambientB = 245;
        private double _ambientOpacity;
        private static readonly SpringSpec AmbientGlowSpec = new(0.45, 1.0);

        // Phase 2 zero-idle-overhead closed lyrics marquee state
        private readonly Stopwatch _marqueeClock = new();
        private bool _marqueeRenderingAttached;
        private string _marqueeActiveKey = "";
        private double _marqueeStartPad = 12.0;
        private double _marqueeOverflow;
        private double _marqueeDurationSec = 2.0;
        private const double MarqueeHoldSec = 0.60;
        private readonly DispatcherTimer _hoverOpenTimer;
        private readonly DispatcherTimer _hoverCloseTimer;
        private readonly DispatcherTimer _fullscreenTimer;
        private readonly DispatcherTimer _toastTimer;
        private readonly DispatcherTimer _imeFlashTimer;
        private readonly DispatcherTimer _closedTimerTick;
        private readonly DispatcherTimer _liveElapsedTick;
        private readonly DispatcherTimer _cursorFollowTimer;
        private readonly DispatcherTimer _aiAlertTimer;

        private IntPtr _hwnd;
        private HwndSource? _hwndSource;
        private IntPtr _currentMonitorHandle;
        private IntPtr _pendingMonitorHandle;
        private DateTimeOffset _pendingMonitorSinceUtc = DateTimeOffset.MinValue;
        private bool _isMigratingMonitor;
        private bool _isExpanded;
        private bool _isIslandHovered;
        private bool _isHoveringClosedActionButton;
        private DateTimeOffset _suppressHoverOpenUntilUtc = DateTimeOffset.MinValue;
        private double _configuredHoverOpenDelayMs = 140;
        private bool _allowKeyboardActivation;
        private bool _isDragOverNotch;
        private bool _isHiddenForFullscreen;
        private bool _isCapturingScreen;
        private ScrollingCaptureOverlayWindow? _activeScrollingOverlay;
        private string? _activeToastMessage;
        private InputTargetLanguage? _activeImeBadge;
        private AiLowQuotaAlert? _activeAiLowAlert;
        private readonly Queue<AiLowQuotaAlert> _pendingAiAlerts = new();
        private double _lastAnimTargetW = -1;
        private double _lastAnimTargetH = -1;
        private double _lastAnimTargetRadius = -1;
        private NotchTab _currentTab = NotchTab.Home;
        private NotchTab _lastNonDeckTab = NotchTab.Home;
        private Action<bool>? _ddcBridgeChangedHandler;
        private Action<int, bool>? _ddcHardwareKeyAdjustedHandler;
        private Action? _liveActivityChangedHandler;
        private LiveActivitySlotState _currentLiveSlots = LiveActivitySlotState.Empty;
        private bool _isSideBubbleVisible;
        private double _lastSideBubbleX = double.NaN;

        public event Action<string?>? OpenSettingsRequested;

        public NotchWindow()
        {
            InitializeComponent();
            WireIsland();

            _ambientGlowTopStop = new GradientStop(Color.FromArgb(0, 92, 184, 245), 0.0);
            _ambientGlowMidStop = new GradientStop(Color.FromArgb(32, 92, 184, 245), 0.52);
            _ambientGlowBottomStop = new GradientStop(Color.FromArgb(62, 92, 184, 245), 1.0);
            _ambientGlowBrush = new LinearGradientBrush(
                new GradientStopCollection { _ambientGlowTopStop, _ambientGlowMidStop, _ambientGlowBottomStop },
                new Point(0.5, 0),
                new Point(0.5, 1));
            AlbumAmbientGlowOverlay.Background = _ambientGlowBrush;
            IslandShell.BorderBrush = _ambientBorderBrush;

            // Child view hooks
            HomeView.QuickNoteRequested += OpenQuickNoteEntry;
            HomeView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;
            HomeView.OpenAiQuotaDeckRequested += () =>
            {
                AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                SelectTab(NotchTab.MediaDeck);
            };
            HomeView.CloseNotchRequested += () => SetExpanded(false);
            HomeView.CenterRequested += StartWindowCenterPicker;
            HomeView.TransferRequested += () => SelectTab(NotchTab.Transfer);
            HomeView.StartScreenshotRequested += StartInteractiveScreenshot;
            HomeView.StartScrollingCaptureRequested += StartScrollingCapture;
            HomeView.StartRecordingRequested += StartFullscreenRecording;
            HomeView.EditModeChanged += editing => UpdateHomeEditButtonVisual(editing);
            ShelfView.SwitchToTransferRequested += () => SelectTab(NotchTab.Transfer);
            ShelfView.SwitchToArchiveRequested += () =>
            {
                ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Archive;
                SelectTab(NotchTab.Convert);
            };
            ShelfView.SwitchToSmartRequested += () =>
            {
                ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Smart;
                SelectTab(NotchTab.Convert);
            };
            ShelfView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;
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
            _hotkeys.QuickNoteTriggered += OpenQuickNoteEntry;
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
                ShowClosedToast(muted ? "显示器已静音" : $"显示器音量 {vol}%", 1.6);
            });
            AudioControlService.Shared.DdcHardwareKeyAdjusted += _ddcHardwareKeyAdjustedHandler;

            _hoverOpenTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(140) };
            _hoverOpenTimer.Tick += (_, _) =>
            {
                _hoverOpenTimer.Stop();
                var point=Mouse.GetPosition(IslandShell);
                if(IslandShell.IsMouseOver && (point-hoverAnchor).Length>14)
                {
                    hoverAnchor=point;
                    _hoverOpenTimer.Interval=TimeSpan.FromMilliseconds(85);
                    _hoverOpenTimer.Start();return;
                }
                if (!_isExpanded &&
                    IslandShell.IsMouseOver &&
                    !_isHoveringClosedActionButton &&
                    DateTimeOffset.UtcNow >= _suppressHoverOpenUntilUtc &&
                    SettingsService.Shared.Current.HoverToOpen)
                {
                    if (!_isDragOverNotch && SettingsService.Shared.Current.SmartResultPage && OperationFeedback.Consume() is {} result)
                    {
                        SelectTab(result.Tab);
                        if (result.Tab == NotchTab.Capture)
                        {
                            if (result.Recording) CaptureView.SwitchToRecordingSubMode();
                            else CaptureView.SwitchToScreenshots();
                        }
                    }
                    SetExpanded(true);
                }
            };

            _hoverCloseTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(200) };
            _hoverCloseTimer.Tick += (_, _) =>
            {
                _hoverCloseTimer.Stop();
                if (_isExpanded && !IslandShell.IsMouseOver && (Mouse.Captured!=null || Environment.TickCount64<scrollUntil))
                { _hoverCloseTimer.Start();return; }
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

            _liveElapsedTick = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _liveElapsedTick.Tick += (_, _) =>
            {
                var p = _currentLiveSlots.Primary;
                if (_isExpanded || p == null || p.Source == LiveActivitySource.Builtin || p.Status != LiveActivityStatus.Running || !p.StartedAt.HasValue)
                {
                    _liveElapsedTick.Stop();
                    return;
                }
                string liveElapsed = LiveActivityItem.FormatLiveElapsed(p.StartedAt.Value, DateTimeOffset.UtcNow);
                ClosedBannerText.Text = $"{p.Title} · {liveElapsed}";
            };

            _cursorFollowTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(125) };
            _cursorFollowTimer.Tick += (_, _) => EvaluateCursorMonitorFollow();

            _microWidgetTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(2) };
            _microWidgetTimer.Tick += (_, _) =>
            {
                if (_isExpanded || _isHiddenForFullscreen || !IsVisible) return;
                SampleMicroMetrics();
                UpdateClosedBanner();
            };
            _microWidgetTimer.Start();

            RightMicroCapsule.ContextMenu = CreateMicroMenu();
            IsVisibleChanged += (_, _) =>
            {
                if (!IsVisible) SetSpectrum(false);
                else if (IsLoaded && !_isExpanded) UpdateClosedBanner();
            };
            foreach (var button in new[] { TabHome, TabShelf, TabCapture, TabTranslate, TabClipboard,
                TabCalc, TabConvert, TabTransfer })
            {
                var label = (button.Content as StackPanel)?.Children.OfType<TextBlock>().FirstOrDefault();
                if (label == null) continue;
                button.MouseEnter += (_, _) =>
                {
                    if (button == selectedButton || _isDragOverNotch || !SystemParameters.ClientAreaAnimation) return;
                    double free = TabsBar.ActualWidth - TabsBar.Children.OfType<FrameworkElement>().Sum(x => x.ActualWidth + x.Margin.Left + x.Margin.Right);
                    if (free < 46) return;
                    label.Visibility = Visibility.Visible;
                    label.BeginAnimation(OpacityProperty, new DoubleAnimation(0,1,TimeSpan.FromMilliseconds(150)));
                    Dispatcher.BeginInvoke(DispatcherPriority.Loaded,new Action(() => PositionSelection(true)));
                };
                button.MouseLeave += (_, _) =>
                {
                    if (button != selectedButton && label.Visibility == Visibility.Visible)
                    {
                        label.Visibility = Visibility.Collapsed;
                        Dispatcher.BeginInvoke(DispatcherPriority.Loaded,new Action(() => PositionSelection(true)));
                    }
                };
            }
            PreviewKeyDown += (_, e) =>
            {
                if (e.Key != Key.Escape || !_isExpanded || Keyboard.FocusedElement is TextBoxBase || _isDragOverNotch) return;
                if (HomeView.IsEditMode) HomeView.ExitEditMode();
                else SetExpanded(false);
                e.Handled = true;
            };

            _spring.AfterFrameCallback = () =>
            {
                UpdateContentCornerClip();
                if (_ambientGlowDirty)
                {
                    _ambientGlowDirty = false;
                    ApplyAmbientGlowBrushes();
                }
            };

            _aiAlertTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(4.2) };
            _aiAlertTimer.Tick += (_, _) =>
            {
                _aiAlertTimer.Stop();
                if (_pendingAiAlerts.Count > 0)
                {
                    _activeAiLowAlert = _pendingAiAlerts.Dequeue();
                    _aiAlertTimer.Start();
                }
                else
                {
                    _activeAiLowAlert = null;
                }
                UpdateClosedBanner();
                if (!_isExpanded) ApplyCollapsedAppearance();
            };

            SourceInitialized += OnSourceInitialized;
            Loaded += OnLoaded;
            Closed += OnWindowClosed;
            TabsBar.IsVisibleChanged += (_, _) =>
            {
                if (TabsBar.IsVisible) Dispatcher.BeginInvoke(DispatcherPriority.Loaded, new Action(() => PositionSelection(false)));
            };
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
            _liveActivityChangedHandler = () => Dispatcher.BeginInvoke(() =>
            {
                UpdateClosedBanner();
                if (!_isExpanded) ApplyCollapsedAppearance();
            });
            LiveActivityHub.Shared.StateChanged += _liveActivityChangedHandler;
        }

        private static bool IsDropTargetTab(NotchTab tab) =>
            tab == NotchTab.Shelf || tab == NotchTab.Convert || tab == NotchTab.Transfer;

        private bool ShouldKeepOpen() =>
            HomeView.IsEditMode || _isExpandedLocked || Keyboard.FocusedElement is MenuItem ||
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
            NotchTab initialTab = (NotchTab)IslandPreferences.Default;
            if (s.RememberLastTab && Enum.IsDefined(typeof(NotchTab), s.LastTabIndex))
            {
                var candidate = (NotchTab)s.LastTabIndex;
                if (candidate == NotchTab.MediaDeck || (s.IslandHidden & (1 << (int)candidate)) == 0) initialTab = candidate;
            }

            if (s.RememberLastTab && s.LastRecordingMode) CaptureView.SwitchToRecordingSubMode();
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
            _liveElapsedTick.Stop();
            _cursorFollowTimer.Stop();
            _microWidgetTimer.Stop();
            SetSpectrum(false);
            _aiAlertTimer.Stop();
            StopLyricsMarquee();
            _spring.Dispose();

            if (_ddcBridgeChangedHandler != null)
            {
                AudioControlService.Shared.DdcBridgeStateChanged -= _ddcBridgeChangedHandler;
            }
            if (_ddcHardwareKeyAdjustedHandler != null)
            {
                AudioControlService.Shared.DdcHardwareKeyAdjusted -= _ddcHardwareKeyAdjustedHandler;
            }
            if (_liveActivityChangedHandler != null)
            {
                LiveActivityHub.Shared.StateChanged -= _liveActivityChangedHandler;
            }
            _systemShots.Dispose();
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
                    _systemShots.ClipboardChanged();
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
            if (!DisplayControlService.IsValidPhysicalMonitorHandle(IntPtr.Zero) ||
                DisplayControlService.IsValidPhysicalMonitorHandle(new IntPtr(-1)))
            {
                throw new InvalidOperationException("DisplayControlService physical monitor handle validation failed (0 must be valid, -1 invalid).");
            }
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
            ApplyTabs();
            var s = SettingsService.Shared.Current;
            _systemShots.Enable(!App.IsSmokeTestMode && s.ImportSystemScreenshots);
            var accent = ResolveAccentColor();
            Application.Current.Resources["NotchAccentBrush"] = new SolidColorBrush(accent);

            SettingsBtn.Visibility = s.ShowSettingsIconInNotch ? Visibility.Visible : Visibility.Collapsed;
            UpdateIslandShadow();

            _configuredHoverOpenDelayMs = Math.Clamp(s.HoverDelaySeconds * 1000.0, 0, 1000);
            _hoverOpenTimer.Interval = TimeSpan.FromMilliseconds(_configuredHoverOpenDelayMs);

            ApplyWindowDisplayAffinity();
            _hotkeys.ReloadFromSettings();
            RepositionToDock();
            UpdateCursorFollowTimer();
            ApplySurfaceMaterialToShell();
            if (_isExpanded)
            {
                var metrics = s.GetExpandedSizeMetrics();
                AnimateIslandSize(metrics.Width, metrics.Height, metrics.OuterBottomRadius, SpringSpec.Open);
            }
            else
            {
                ApplyCollapsedAppearance();
            }
            HomeView.ApplySettings();
            CaptureView.RefreshResponsiveLayout();
            ShelfView.RefreshResponsiveLayout();
            ClipboardView.RefreshResponsiveLayout();
            UpdateClosedBanner();
            UpdateAlbumAmbientGlow();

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
            IntPtr prevForeground = Win32Native.GetForegroundWindow();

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
                            if (prevForeground != IntPtr.Zero)
                            {
                                Win32Native.FocusExternalWindowAtPoint(0, 0, prevForeground);
                            }
                            _isCapturingScreen = false;
                            return;
                        }

                        // Hand foreground back to the window under the selected capture area BEFORE scrolling starts
                        int cx = chosen.Value.Left + chosen.Value.Width / 2;
                        int cy = chosen.Value.Top + chosen.Value.Height / 2;
                        Win32Native.FocusExternalWindowAtPoint(cx, cy, prevForeground);

                        await Task.Delay(140);
                        var scroller = new ScrollingCaptureOverlayWindow(chosen.Value, prevForeground);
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
            SuppressHoverOpenAfterActionClick();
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

        private IntPtr ResolveTargetMonitorHandle()
        {
            var monitors = Win32Native.GetMonitorDescriptors();
            if (monitors.Count == 0)
            {
                return Win32Native.MonitorFromPoint(new Win32Native.POINT { X = 0, Y = 0 }, Win32Native.MONITOR_DEFAULTTOPRIMARY);
            }

            var s = SettingsService.Shared.Current;
            if (s.DisplayFollowMode == MultiDisplayMode.LockSpecific && !string.IsNullOrWhiteSpace(s.LockedMonitorDeviceName))
            {
                foreach (var m in monitors)
                {
                    if (string.Equals(m.DeviceName, s.LockedMonitorDeviceName, StringComparison.OrdinalIgnoreCase))
                        return m.Handle;
                }
            }
            else if (s.DisplayFollowMode == MultiDisplayMode.FollowCursor)
            {
                if (Win32Native.GetCursorPos(out var pt))
                {
                    IntPtr h = Win32Native.MonitorFromPoint(pt, Win32Native.MONITOR_DEFAULTTONEAREST);
                    if (h != IntPtr.Zero) return h;
                }
                if (_currentMonitorHandle != IntPtr.Zero) return _currentMonitorHandle;
            }

            foreach (var m in monitors)
            {
                if (m.IsPrimary) return m.Handle;
            }
            return monitors[0].Handle;
        }

        private void PositionWindowOnMonitor(IntPtr hMonitor)
        {
            if (hMonitor == IntPtr.Zero)
            {
                hMonitor = Win32Native.MonitorFromPoint(new Win32Native.POINT { X = 0, Y = 0 }, Win32Native.MONITOR_DEFAULTTOPRIMARY);
            }
            _currentMonitorHandle = hMonitor;

            var mi = new Win32Native.MONITORINFO { cbSize = System.Runtime.InteropServices.Marshal.SizeOf<Win32Native.MONITORINFO>() };
            if (!Win32Native.GetMonitorInfo(hMonitor, ref mi))
            {
                double sw = SystemParameters.PrimaryScreenWidth;
                Top = 0;
                Left = (sw - Width) / 2.0;
                return;
            }

            uint dpiX = Win32Native.SafeGetMonitorDpiX(hMonitor);
            double scale = dpiX / 96.0;
            int physW = (int)Math.Round(Width * scale);
            int physH = (int)Math.Round(Height * scale);
            int margin = (int)Math.Round(12.0 * scale);
            var rc = mi.rcMonitor;

            int physX = SettingsService.Shared.Current.DockPosition switch
            {
                DockPosition.Left => Math.Max(rc.Left + margin, rc.Left + (int)Math.Round(rc.Width * 0.16) - physW / 2),
                DockPosition.Right => Math.Min(rc.Right - physW - margin, rc.Left + (int)Math.Round(rc.Width * 0.84) - physW / 2),
                _ => rc.Left + (rc.Width - physW) / 2
            };
            int physY = rc.Top;

            if (_hwnd != IntPtr.Zero)
            {
                // Exact physical-pixel positioning handles negative coordinates and mixed Per-Monitor DPI cleanly
                Win32Native.SetWindowPos(
                    _hwnd,
                    Win32Native.HWND_TOPMOST,
                    physX,
                    physY,
                    physW,
                    physH,
                    Win32Native.SWP_NOACTIVATE);
            }
            else
            {
                Left = physX / scale;
                Top = physY / scale;
            }
        }

        public void RepositionToDock()
        {
            PositionWindowOnMonitor(ResolveTargetMonitorHandle());
        }

        private void UpdateCursorFollowTimer()
        {
            bool shouldRun = SettingsService.Shared.Current.DisplayFollowMode == MultiDisplayMode.FollowCursor
                && Win32Native.GetActiveMonitorsPrimaryFirst().Count > 1;
            if (shouldRun)
            {
                if (!_cursorFollowTimer.IsEnabled) _cursorFollowTimer.Start();
            }
            else
            {
                if (_cursorFollowTimer.IsEnabled) _cursorFollowTimer.Stop();
                _pendingMonitorHandle = IntPtr.Zero;
            }
        }

        private void EvaluateCursorMonitorFollow()
        {
            if (_isMigratingMonitor ||
                _isExpanded ||
                _isDragOverNotch ||
                _allowKeyboardActivation ||
                _isCapturingScreen ||
                ScreenRecorderService.Shared.IsRecording ||
                KvmService.Shared.IsActiveSession ||
                (Win32Native.GetAsyncKeyState(Win32Native.VK_LBUTTON) & 0x8000) != 0)
            {
                _pendingMonitorHandle = IntPtr.Zero;
                return;
            }

            if (SettingsService.Shared.Current.DisplayFollowMode != MultiDisplayMode.FollowCursor)
            {
                _cursorFollowTimer.Stop();
                return;
            }

            if (!Win32Native.GetCursorPos(out var pt)) return;
            IntPtr targetMon = Win32Native.MonitorFromPoint(pt, Win32Native.MONITOR_DEFAULTTONEAREST);
            if (targetMon == IntPtr.Zero || targetMon == _currentMonitorHandle)
            {
                _pendingMonitorHandle = IntPtr.Zero;
                return;
            }

            var now = DateTimeOffset.UtcNow;
            if (_pendingMonitorHandle != targetMon)
            {
                _pendingMonitorHandle = targetMon;
                _pendingMonitorSinceUtc = now;
                return;
            }

            if ((now - _pendingMonitorSinceUtc).TotalMilliseconds < 250) return;

            _pendingMonitorHandle = IntPtr.Zero;
            MigrateToMonitorSmoothly(targetMon);
        }

        private async void MigrateToMonitorSmoothly(IntPtr targetMon)
        {
            if (_isMigratingMonitor) return;
            _isMigratingMonitor = true;
            try
            {
                _spring.AnimateTo("migrate.opacity", IslandShell.Opacity, 0.0, new SpringSpec(0.14, 1.0),
                    v => IslandShell.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.02, velEpsilon: 0.1);
                await Task.Delay(85);
                PositionWindowOnMonitor(targetMon);
                // Re-apply once after WPF processes any Per-Monitor DPI change
                await Task.Delay(25);
                PositionWindowOnMonitor(targetMon);
                CheckFullscreenAutoHide();
                _spring.AnimateTo("migrate.opacity", 0.0, 1.0, SpringSpec.Bubble,
                    v => IslandShell.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.005, velEpsilon: 0.02, forceStartValue: 0.0);
            }
            catch { IslandShell.Opacity = 1.0; }
            finally
            {
                _isMigratingMonitor = false;
            }
        }

        public void OpenQuickNoteEntry()
        {
            SelectTab(NotchTab.Clipboard);
            SetExpanded(true);
            ClipboardView.SwitchToNotesAndFocus();
        }

        public void ToggleExpandedFromUser() => SetExpanded(!_isExpanded);

        public void ApplyCollapsedAppearance()
        {
            if (_isExpanded) return;

            var primary = _currentLiveSlots.Primary;
            bool recActive = ScreenRecorderService.Shared.IsRecording || ScreenRecorderService.Shared.IsFinalizing;
            bool taskActive = ArchiveService.Shared.ShouldShowClosedBanner || ConverterService.Shared.Phase == ConverterPhase.Converting;
            bool timerUrgent = TimerService.Shared.IsCountdownCompleted || TimerService.Shared.IsCountdownCritical();
            bool aiAlertActive = _activeAiLowAlert != null;
            bool externalActive = primary != null && primary.Source != LiveActivitySource.Builtin;
            bool peek = SettingsService.Shared.Current.PeekModeEnabled
                && string.IsNullOrEmpty(_activeToastMessage)
                && !recActive
                && !taskActive
                && !timerUrgent
                && !aiAlertActive
                && !externalActive;
            PeekBar.Visibility = peek ? Visibility.Visible : Visibility.Collapsed;
            ClosedPillContent.Visibility = peek ? Visibility.Collapsed : Visibility.Visible;

            double pillH = GetCollapsedPillHeight();
            double targetW = peek ? PeekWidth : ComputeCollapsedPillWidth();
            bool showSideBubble = !peek && ShouldShowSideBubble();
            if (showSideBubble)
            {
                // Keep MainPill strictly centered while reserving 8px gap + 30px bubble inside 740px window (half = 370px)
                targetW = Math.Min(targetW, 600);
            }
            double targetH = peek ? PeekHeight : pillH;
            bool floating = !peek && IsFloatingClosedStyle;
            double topMargin = floating ? 6.0 : 0.0;
            IslandShell.Margin = new Thickness(0, topMargin, 0, 0);
            IslandShadowBackdrop.Margin = new Thickness(0, topMargin, 0, 0);
            IslandShell.BorderThickness = floating ? new Thickness(0.95) : new Thickness(0.8, 0, 0.8, 0.8);
            ApplySurfaceMaterialToShell();

            AnimateIslandSize(targetW, targetH, peek ? 4 : Math.Min(18, pillH / 2.0));
            UpdateDetachedMusicCapsules(peek, targetW, pillH, topMargin);
            UpdateSideBubblePosition(showSideBubble && RightMicroCapsule.Visibility != Visibility.Visible, targetW, pillH);
            UpdateClosedTimerLoop();
        }

        private double ComputeCollapsedPillWidth()
        {
            if (!string.IsNullOrEmpty(_activeToastMessage)) return Math.Max(320, GetCollapsedLyricsWidth());
            if (_activeImeBadge.HasValue) return CollapsedPillWidth;

            var primary = _currentLiveSlots.Primary;
            if (primary != null)
            {
                if (primary.Source != LiveActivitySource.Builtin)
                {
                    int actionBonus = Math.Min(2, primary.Actions.Count) * 52;
                    int progressBonus = (primary.Status == LiveActivityStatus.Running
                        && (primary.Progress.HasValue || string.Equals(primary.Icon, "download", StringComparison.OrdinalIgnoreCase)))
                        ? 96 : 0;
                    return Math.Clamp(280 + actionBonus + progressBonus, CollapsedPillWidth, 490);
                }

                switch (primary.BuiltinKind)
                {
                    case LiveActivityBuiltinKind.Recording:
                        return 268;
                    case LiveActivityBuiltinKind.Kvm:
                        return Math.Max(CollapsedPillWidth, 276);
                    case LiveActivityBuiltinKind.Archive:
                    case LiveActivityBuiltinKind.Converter:
                        return Math.Max(CollapsedPillWidth, 290);
                    case LiveActivityBuiltinKind.TimerCompleted:
                        return 304;
                    case LiveActivityBuiltinKind.AiLowQuota:
                        return 288;
                    case LiveActivityBuiltinKind.Music:
                        {
                            var s = SettingsService.Shared.Current;
                            var trk = MusicService.Shared.CurrentTrack;
                            bool threeCap = ShouldUseThreeCapsuleMusicMode(trk);
                            if (threeCap)
                            {
                                double centerW = Math.Clamp(GetCollapsedLyricsWidth() - 40, 220, 340);
                                bool timerCoexist = TimerService.Shared.HasActiveTimer && !TimerService.Shared.IsCountdownCompleted;
                                return timerCoexist ? Math.Min(390, centerW + 74) : centerW;
                            }
                            double lyricsW = GetCollapsedLyricsWidth();
                            double baseW = (s.EnableLyrics && s.ShowClosedLyrics) ? lyricsW : CollapsedPillWidth;
                            bool timerCoexist2 = TimerService.Shared.HasActiveTimer && !TimerService.Shared.IsCountdownCompleted;
                            return timerCoexist2 ? Math.Min(540, baseW + 86) : baseW;
                        }
                    case LiveActivityBuiltinKind.Timer:
                        return 236;
                }
            }

            var idleAiItems = AiQuotaService.Shared.GetIdleMiniRingSnapshots();
            if (idleAiItems.Count > 0)
            {
                return Math.Max(CollapsedPillWidth, idleAiItems.Count * 54 + 28);
            }
            if (HasAnyIdleMicroWidget())
            {
                var sIdle = SettingsService.Shared.Current;
                bool hasNet = string.Equals(sIdle.ClosedNotchLeftMicroWidget, "netSpeed", StringComparison.OrdinalIgnoreCase)
                           || string.Equals(sIdle.ClosedNotchRightMicroWidget, "netSpeed", StringComparison.OrdinalIgnoreCase);
                return hasNet ? 268 : 238;
            }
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

            var p = _currentLiveSlots.Primary;
            bool shouldTickLiveElapsed = !_isExpanded
                && p != null
                && p.Source != LiveActivitySource.Builtin
                && p.Status == LiveActivityStatus.Running
                && p.StartedAt.HasValue;
            if (shouldTickLiveElapsed)
            {
                if (!_liveElapsedTick.IsEnabled) _liveElapsedTick.Start();
            }
            else
            {
                if (_liveElapsedTick.IsEnabled) _liveElapsedTick.Stop();
            }
        }

        private void AnimateWings(bool absorb)
        {
            foreach (var wing in new[] { LeftMusicCapsule, RightMicroCapsule })
            {
                var offset = wing == LeftMusicCapsule ? LeftMusicCapsuleTranslate : RightMicroCapsuleTranslate;
                double sign = wing == LeftMusicCapsule ? 1 : -1;
                var duration = TimeSpan.FromMilliseconds(absorb ? 95 : 320);
                IEasingFunction curve = absorb ? new QuadraticEase { EasingMode = EasingMode.EaseIn }
                    : new BackEase { Amplitude = 0.5, EasingMode = EasingMode.EaseOut };
                double x = (double)offset.GetAnimationBaseValue(TranslateTransform.XProperty);
                var move = new DoubleAnimation(absorb ? offset.X : x + sign * 62, absorb ? x + sign * 62 : x, duration)
                    { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
                var fade = new DoubleAnimation(absorb ? wing.Opacity : 0, absorb ? 0 : 1, duration)
                    { FillBehavior = FillBehavior.Stop };
                offset.BeginAnimation(TranslateTransform.XProperty, move);
                wing.BeginAnimation(OpacityProperty, fade);
                var scale = new ScaleTransform();
                wing.RenderTransformOrigin = new Point(.5,.5);
                var transforms = new TransformGroup();
                transforms.Children.Add(scale);
                transforms.Children.Add(offset);
                wing.RenderTransform = transforms;
                var zoom = new DoubleAnimation(absorb ? 1 : .82, absorb ? .82 : 1, duration)
                    { EasingFunction = curve, FillBehavior = FillBehavior.Stop };
                scale.BeginAnimation(ScaleTransform.ScaleXProperty,zoom);
                scale.BeginAnimation(ScaleTransform.ScaleYProperty,zoom);
            }
        }

        public async void SetExpanded(bool expand)
        {
            if (_isExpanded == expand) return;
            if (expand) OperationFeedback.Consume();
            _isExpanded = expand;
            int generation = ++expansionGeneration;
            if (!expand && beforeDrag is { } original) { beforeDrag = null; SelectTab(original); }
            if (!expand)
            {
                _isExpandedLocked = false;
                UpdateExpandedLockButtonVisual();
                HomeView.ExitEditMode();
                Banner.Visibility = Visibility.Collapsed;
                undoFocus = false;
            }
            ApplySurfaceMaterialToShell();

            _isHoveringClosedActionButton = false;
            _hoverOpenTimer.Stop();
            _hoverCloseTimer.Stop();

            if (expand)
            {
                _closedTimerTick.Stop();
                _liveElapsedTick.Stop();
                SetSpectrum(false);
                StopLyricsMarquee();
                HideSideBubbleImmediate();
                if (LeftMusicCapsule.IsVisible && SystemParameters.ClientAreaAnimation && !_isDragOverNotch)
                {
                    AnimateWings(true);
                    await Task.Delay(85);
                    if (!_isExpanded || generation != expansionGeneration || !IsLoaded) return;
                }
                LeftMusicCapsule.Visibility = Visibility.Collapsed;
                RightMicroCapsule.Visibility = Visibility.Collapsed;
                IslandShell.Margin = new Thickness(0);
                IslandShadowBackdrop.Margin = new Thickness(0);
                IslandShell.BorderThickness = new Thickness(0.95, 0, 0.95, 0.95);

                ExpandedHost.Visibility = Visibility.Visible;
                ExpandedHost.IsHitTestVisible = true;
                UpdateIndicators();

                // Synchronized physical spring expansion with dynamic 3-size presets + concentric corner radius
                var metrics = SettingsService.Shared.Current.GetExpandedSizeMetrics();
                AnimateIslandSize(metrics.Width, metrics.Height, metrics.OuterBottomRadius, SpringSpec.Open);
                _spring.AnimateTo("expanded.opacity", ExpandedHost.Opacity, 1.0, SpringSpec.Content,
                    v => ExpandedHost.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.004, velEpsilon: 0.02);
                _spring.AnimateTo("expanded.scale", ExpandedScale.ScaleX, 1.0, SpringSpec.Open,
                    v => { double s = Math.Clamp(v, 0.85, 1.04); ExpandedScale.ScaleX = s; ExpandedScale.ScaleY = s; },
                    posEpsilon: 0.002, velEpsilon: 0.01);
                _spring.AnimateTo("collapsed.opacity", CollapsedHost.Opacity, 0.0, SpringSpec.Content,
                    v => CollapsedHost.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.008, velEpsilon: 0.04,
                    onSettled: () => { if (_isExpanded) CollapsedHost.Visibility = Visibility.Collapsed; });
                _spring.AnimateTo("collapsed.scale", CollapsedScale.ScaleX, 0.96, SpringSpec.Content,
                    v => { double s = Math.Clamp(v, 0.90, 1.04); CollapsedScale.ScaleX = s; CollapsedScale.ScaleY = s; },
                    posEpsilon: 0.003, velEpsilon: 0.02);
            }
            else
            {
                DisableKeyboardActivation();
                _isDragOverNotch = false;

                ExpandedHost.IsHitTestVisible = false;
                CollapsedHost.Visibility = Visibility.Visible;
                UpdateClosedBanner();
                ApplyCollapsedAppearance();
                if (LeftMusicCapsule.IsVisible && SystemParameters.ClientAreaAnimation) AnimateWings(false);

                _spring.AnimateTo("collapsed.opacity", CollapsedHost.Opacity, 1.0, SpringSpec.Content,
                    v => CollapsedHost.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.004, velEpsilon: 0.02);
                _spring.AnimateTo("collapsed.scale", CollapsedScale.ScaleX, 1.0, SpringSpec.Close,
                    v => { double s = Math.Clamp(v, 0.90, 1.04); CollapsedScale.ScaleX = s; CollapsedScale.ScaleY = s; },
                    posEpsilon: 0.002, velEpsilon: 0.01);
                _spring.AnimateTo("expanded.opacity", ExpandedHost.Opacity, 0.0, SpringSpec.Content,
                    v => ExpandedHost.Opacity = Math.Clamp(v, 0.0, 1.0), posEpsilon: 0.008, velEpsilon: 0.04,
                    onSettled: () => { if (!_isExpanded) ExpandedHost.Visibility = Visibility.Collapsed; });
                _spring.AnimateTo("expanded.scale", ExpandedScale.ScaleX, 0.96, SpringSpec.Close,
                    v => { double s = Math.Clamp(v, 0.85, 1.04); ExpandedScale.ScaleX = s; ExpandedScale.ScaleY = s; },
                    posEpsilon: 0.003, velEpsilon: 0.02);
            }
            UpdateIslandShadow();
            UpdateAlbumAmbientGlow();
        }

        // MARK: - Phase 2: Album Ambient Glow (450ms smooth color transition + zero idle overhead)

        private bool _ambientGlowDirty;

        private void ApplyAmbientGlowBrushes()
        {
            byte r = (byte)Math.Clamp(Math.Round(_ambientR), 0, 255);
            byte g = (byte)Math.Clamp(Math.Round(_ambientG), 0, 255);
            byte b = (byte)Math.Clamp(Math.Round(_ambientB), 0, 255);
            double op = Math.Clamp(_ambientOpacity, 0.0, 1.0);

            AlbumAmbientGlowOverlay.Opacity = op;
            double washScale = _isExpanded ? 0.72 : 1.0;
            _ambientGlowTopStop.Color = Color.FromArgb(0, r, g, b);
            _ambientGlowMidStop.Color = Color.FromArgb((byte)Math.Round(34 * washScale), r, g, b);
            _ambientGlowBottomStop.Color = Color.FromArgb((byte)Math.Round(66 * washScale), r, g, b);

            // Blend default #16FFFFFF rim smoothly with album accent rim
            byte br = (byte)Math.Clamp(Math.Round(255 * (1 - op) + r * op), 0, 255);
            byte bg = (byte)Math.Clamp(Math.Round(255 * (1 - op) + g * op), 0, 255);
            byte bb = (byte)Math.Clamp(Math.Round(255 * (1 - op) + b * op), 0, 255);
            byte ba = (byte)Math.Clamp(Math.Round(22 + 98 * op), 22, 130);
            _ambientBorderBrush.Color = Color.FromArgb(ba, br, bg, bb);
            if (op > 0.05)
            {
                IslandShell.BorderBrush = _ambientBorderBrush;
                LeftMusicCapsule.BorderBrush = _ambientBorderBrush;
                RightMicroCapsule.BorderBrush = _ambientBorderBrush;
            }
            else
            {
                bool liquid = string.Equals(SettingsService.Shared.Current.NotchSurfaceMaterial, "liquid", StringComparison.OrdinalIgnoreCase);
                var border = CreateFresnelBorderBrush(liquid);
                IslandShell.BorderBrush = border;
                LeftMusicCapsule.BorderBrush = border;
                RightMicroCapsule.BorderBrush = border;
            }
        }

        private void UpdateAlbumAmbientGlow()
        {
            var s = SettingsService.Shared.Current;
            var track = MusicService.Shared.CurrentTrack;
            bool shouldShow = s.EnableAlbumAmbientGlow
                && track.HasTrack
                && track.IsPlaying
                && (_isExpanded || _currentLiveSlots.Primary?.BuiltinKind == LiveActivityBuiltinKind.Music);

            var targetColor = track.AccentColor;
            double targetOpacity = shouldShow ? 1.0 : 0.0;

            _spring.AnimateTo("glow.r", _ambientR, targetColor.R, AmbientGlowSpec,
                v => { _ambientR = v; _ambientGlowDirty = true; }, posEpsilon: 0.4, velEpsilon: 1.5);
            _spring.AnimateTo("glow.g", _ambientG, targetColor.G, AmbientGlowSpec,
                v => { _ambientG = v; _ambientGlowDirty = true; }, posEpsilon: 0.4, velEpsilon: 1.5);
            _spring.AnimateTo("glow.b", _ambientB, targetColor.B, AmbientGlowSpec,
                v => { _ambientB = v; _ambientGlowDirty = true; }, posEpsilon: 0.4, velEpsilon: 1.5);
            _spring.AnimateTo("glow.opacity", _ambientOpacity, targetOpacity, AmbientGlowSpec,
                v => { _ambientOpacity = v; _ambientGlowDirty = true; }, posEpsilon: 0.004, velEpsilon: 0.02);
        }

        // MARK: - Phase 2: Smooth Fade-Edge Marquee for Overflowing Closed Lyrics

        private void StopLyricsMarquee(bool clearKey = true)
        {
            if (_marqueeRenderingAttached)
            {
                _marqueeRenderingAttached = false;
                CompositionTarget.Rendering -= OnLyricsMarqueeRendering;
            }
            _marqueeClock.Stop();
            ClosedLyricsMarqueeTranslate.X = 0;
            if (clearKey) _marqueeActiveKey = "";
        }

        private void OnLyricsMarqueeRendering(object? sender, EventArgs e)
        {
            if (_isExpanded || ClosedLyricsMarqueeHost.Visibility != Visibility.Visible)
            {
                StopLyricsMarquee(clearKey: false);
                return;
            }

            double elapsed = _marqueeClock.Elapsed.TotalSeconds;
            if (elapsed <= MarqueeHoldSec)
            {
                ClosedLyricsMarqueeTranslate.X = _marqueeStartPad;
                return;
            }

            double t = (elapsed - MarqueeHoldSec) / Math.Max(0.1, _marqueeDurationSec);
            if (t >= 1.0)
            {
                ClosedLyricsMarqueeTranslate.X = _marqueeStartPad - _marqueeOverflow;
                // Reached end of line: rest calmly and detach Rendering for 0% idle overhead
                _marqueeRenderingAttached = false;
                CompositionTarget.Rendering -= OnLyricsMarqueeRendering;
                _marqueeClock.Stop();
                return;
            }

            ClosedLyricsMarqueeTranslate.X = _marqueeStartPad - (_marqueeOverflow * t);
        }

        private double MeasureBannerTextWidth(string text)
        {
            if (string.IsNullOrEmpty(text)) return 0;
            try
            {
                var dpi = VisualTreeHelper.GetDpi(this);
                var typeface = new Typeface(
                    ClosedBannerText.FontFamily,
                    ClosedBannerText.FontStyle,
                    ClosedBannerText.FontWeight,
                    ClosedBannerText.FontStretch);
                var ft = new FormattedText(
                    text,
                    CultureInfo.CurrentUICulture,
                    FlowDirection.LeftToRight,
                    typeface,
                    ClosedBannerText.FontSize,
                    Brushes.White,
                    dpi.PixelsPerDip);
                return Math.Ceiling(ft.WidthIncludingTrailingWhitespace);
            }
            catch
            {
                return text.Length * 11.0;
            }
        }

        private bool UpdateClosedLyricsDisplay(string text, bool enableMarquee, double lineDurationSec, bool timerCoexist)
        {
            if (!enableMarquee || string.IsNullOrWhiteSpace(text))
            {
                StopLyricsMarquee();
                ClosedLyricsMarqueeHost.Visibility = Visibility.Collapsed;
                ClosedBannerText.Visibility = Visibility.Visible;
                ClosedBannerText.Text = text;
                return false;
            }

            double pillWidth = ComputeCollapsedPillWidth();
            if (ShouldShowSideBubble()) pillWidth = Math.Min(pillWidth, 600);
            double rightAllowance = timerCoexist ? 94.0 : 24.0;
            double containerWidth = Math.Max(100.0, pillWidth - 22.0 - 27.0 - rightAllowance);
            double textWidth = MeasureBannerTextWidth(text);

            if (textWidth <= containerWidth - 6.0)
            {
                StopLyricsMarquee();
                ClosedLyricsMarqueeHost.Visibility = Visibility.Collapsed;
                ClosedBannerText.Visibility = Visibility.Visible;
                ClosedBannerText.Text = text;
                return false;
            }

            ClosedBannerText.Visibility = Visibility.Collapsed;
            ClosedLyricsMarqueeHost.Visibility = Visibility.Visible;
            ClosedLyricsMarqueeText.Text = text;

            const double pad = 12.0;
            double overflow = Math.Max(2.0, textWidth - Math.Max(20.0, containerWidth - pad * 2.0));
            string key = $"{text}|{(int)Math.Round(containerWidth)}";
            if (string.Equals(_marqueeActiveKey, key, StringComparison.Ordinal))
            {
                return true;
            }

            _marqueeActiveKey = key;
            _marqueeStartPad = pad;
            _marqueeOverflow = overflow;
            double available = Math.Max(1.2, lineDurationSec - 1.1);
            double speed = Math.Clamp(overflow / available, 28.0, 55.0);
            _marqueeDurationSec = Math.Max(0.9, overflow / speed);

            ClosedLyricsMarqueeTranslate.X = pad;
            _marqueeClock.Restart();
            if (!_marqueeRenderingAttached)
            {
                _marqueeRenderingAttached = true;
                CompositionTarget.Rendering += OnLyricsMarqueeRendering;
            }
            return true;
        }

        private void UpdateIslandShadow()
        {
            // Decoupled sibling shadow backdrop fades smoothly at 144Hz via SpringAnimator without attaching
            // any shader Effect to IslandShell's live visual tree.
            bool showShadow = SettingsService.Shared.Current.EnableWindowShadow && (_isExpanded || _isIslandHovered);
            _spring.AnimateTo("shadow", IslandShadowBackdrop.Opacity, showShadow ? 1.0 : 0.0, SpringSpec.Content, v =>
            {
                IslandShadowBackdrop.Opacity = Math.Clamp(v, 0.0, 1.0);
            }, posEpsilon: 0.006, velEpsilon: 0.03);
        }

        private void AnimateIslandSize(double targetWidth, double targetHeight, double bottomCornerRadius, SpringSpec? specOverride = null)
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

            // Ensure no legacy WPF Storyboard/Animation holds lock over these properties
            IslandShell.BeginAnimation(WidthProperty, null);
            IslandShell.BeginAnimation(HeightProperty, null);

            double curW = double.IsNaN(IslandShell.Width) || IslandShell.Width <= 0 ? CollapsedPillWidth : IslandShell.Width;
            double curH = double.IsNaN(IslandShell.Height) || IslandShell.Height <= 0 ? GetCollapsedPillHeight() : IslandShell.Height;
            double curR = IslandShell.CornerRadius.BottomLeft;

            SpringSpec spec = specOverride ?? ((_isExpanded || targetWidth > curW + 10) ? SpringSpec.Open : SpringSpec.Close);

            _spring.AnimateTo("island.w", curW, targetWidth, spec,
                v => IslandShell.Width = Math.Max(24.0, v), posEpsilon: 0.15, velEpsilon: 0.5);
            _spring.AnimateTo("island.h", curH, targetHeight, spec,
                v => IslandShell.Height = Math.Max(4.0, v), posEpsilon: 0.15, velEpsilon: 0.5);
            _spring.AnimateTo("island.r", curR, bottomCornerRadius, spec,
                v =>
                {
                    double r = Math.Max(0.0, v);
                    bool fullPill = !_isExpanded && IsFloatingClosedStyle && !SettingsService.Shared.Current.PeekModeEnabled;
                    IslandShell.CornerRadius = fullPill ? new CornerRadius(r) : new CornerRadius(0, 0, r, r);
                },
                posEpsilon: 0.12, velEpsilon: 0.4);
        }

        private void UpdateContentCornerClip()
        {
            double w = IslandContentHost.ActualWidth;
            double h = IslandContentHost.ActualHeight;
            if (w <= 0 || h <= 0)
            {
                w = double.IsNaN(IslandShell.Width) ? 0 : IslandShell.Width;
                h = double.IsNaN(IslandShell.Height) ? 0 : IslandShell.Height;
                if (w <= 0 || h <= 0) return;
            }
            double r = Math.Min(IslandShell.CornerRadius.BottomLeft, Math.Min(w / 2.0, h));
            bool fullPill = IslandShell.CornerRadius.TopLeft > 0.5;
            if (r <= 0.5)
            {
                _contentClipGeometry.Rect = new Rect(0, 0, w, h);
                _contentClipGeometry.RadiusX = 0;
                _contentClipGeometry.RadiusY = 0;
            }
            else if (fullPill)
            {
                _contentClipGeometry.Rect = new Rect(0, 0, w, h);
                _contentClipGeometry.RadiusX = r;
                _contentClipGeometry.RadiusY = r;
            }
            else
            {
                // Shift top edge up by r so top corners remain square while bottom corners clip cleanly to exact radius r
                _contentClipGeometry.Rect = new Rect(0, -r, w, h + r);
                _contentClipGeometry.RadiusX = r;
                _contentClipGeometry.RadiusY = r;
            }
            if (!ReferenceEquals(IslandContentHost.Clip, _contentClipGeometry))
            {
                IslandContentHost.Clip = _contentClipGeometry;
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
            undoFocus=false;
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

            bool isFullscreen = _fullscreenMonitor.IsFullscreenAppActiveOnMonitor(_hwnd, _currentMonitorHandle);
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
            ShowClosedToast(muted ? "显示器音量 0%（静音）" : $"显示器音量 {vol}%", 1.6);
        }

        private void HandleDdcMuteKey()
        {
            if (!AudioControlService.Shared.IsUsingDdcBridge) return;
            var (vol, muted) = AudioControlService.Shared.ToggleMasterMuteWithResult();
            ShowClosedToast(muted ? "🔇 显示器已静音" : $"🔊 显示器音量 {vol}%", 1.6);
        }

        private void ShowClosedToast(string message, double durationSeconds = 4.0)
        {
            if (_isExpanded && (Banner.Visibility!=Visibility.Visible || bannerAction==null)) ShowFeedback(message);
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
            if (_activeAiLowAlert != null)
            {
                if (_pendingAiAlerts.Count < 3) _pendingAiAlerts.Enqueue(alert);
                return;
            }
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
            ClosedMicroWidgetsPanel.Visibility = Visibility.Collapsed;
            ClosedWaveBarsHost.Visibility = Visibility.Collapsed;
            SetSpectrum(false);
            ClosedStopRecBtn.Visibility = Visibility.Collapsed;
            ClosedKvmBtn.Visibility = Visibility.Collapsed;
            ClosedExternalActionsPanel.Children.Clear();
            ClosedExternalActionsHost.Visibility = Visibility.Collapsed;
            ClosedBannerProgressTrack.Visibility = Visibility.Collapsed;
            ClosedBannerProgressBadge.Visibility = Visibility.Collapsed;
            ClosedBannerText.Visibility = Visibility.Visible;
        }

        private List<LiveActivityItem> CollectBuiltinLiveActivities(DateTimeOffset nowUtc)
        {
            var list = new List<LiveActivityItem>(6);

            var rec = ScreenRecorderService.Shared;
            if (rec.IsRecording || rec.IsFinalizing)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.recording",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Recording,
                    Priority = LiveActivityPriority.Recording,
                    Status = LiveActivityStatus.Running,
                    IsIndeterminate = true,
                    Title = rec.IsFinalizing ? "正在保存录屏…" : rec.IsPaused ? $"已暂停 · {rec.FormattedElapsed}" : $"录屏中 · {rec.FormattedElapsed}",
                    Icon = "record",
                    AccentHex = "#EF4444"
                });
            }

            var kvm = KvmService.Shared;
            if (kvm.IsActiveSession)
            {
                string title = kvm.State switch
                {
                    KvmSessionState.ControllingRemote => $"正控 {kvm.ActivePeerName}",
                    KvmSessionState.WaitingBoot => $"等待 {kvm.ActivePeerName} 上线…",
                    KvmSessionState.ControlledByRemote => $"{kvm.ActivePeerName} 控中",
                    _ => "跨机键鼠"
                };
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.kvm",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Kvm,
                    Priority = LiveActivityPriority.Kvm,
                    Status = LiveActivityStatus.Running,
                    Title = title,
                    Icon = "kvm",
                    AccentHex = kvm.IsControllingRemote ? "#22C55E" : "#38BDF8"
                });
            }

            var arch = ArchiveService.Shared;
            if (arch.ShouldShowClosedBanner)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.archive",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Archive,
                    Priority = LiveActivityPriority.Archive,
                    Status = arch.IsBusy ? LiveActivityStatus.Running : LiveActivityStatus.Success,
                    Progress = arch.IsBusy ? arch.Progress : 1.0,
                    Title = arch.IsBusy ? (string.IsNullOrEmpty(arch.ActiveActionTitle) ? "归档中" : arch.ActiveActionTitle) : (arch.ClosedDoneBanner ?? "归档完成"),
                    CompactText = arch.IsBusy ? $"{(int)Math.Round(arch.Progress * 100)}%" : "",
                    Icon = "archive",
                    AccentHex = arch.IsBusy ? "#38BDF8" : "#22C55E"
                });
            }

            var conv = ConverterService.Shared;
            if (conv.Phase == ConverterPhase.Converting)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.converter",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Converter,
                    Priority = LiveActivityPriority.Converter,
                    Status = LiveActivityStatus.Running,
                    Progress = conv.Progress,
                    Title = $"转 {conv.ActiveTargetTitle}",
                    CompactText = $"{(int)Math.Round(conv.Progress * 100)}%",
                    Icon = "convert",
                    AccentHex = "#38BDF8"
                });
            }

            var timer = TimerService.Shared;
            if (timer.IsCountdownCompleted)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.timerCompleted",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.TimerCompleted,
                    Priority = LiveActivityPriority.TimerCompleted,
                    Status = LiveActivityStatus.Error,
                    Progress = 1.0,
                    Title = "倒计时结束 · 时间到",
                    Icon = "timer",
                    AccentHex = "#EF4444"
                });
            }

            if (_activeAiLowAlert != null)
            {
                bool isRestored = _activeAiLowAlert.Kind == AiQuotaAlertKind.Restored;
                string winPrefix = string.IsNullOrWhiteSpace(_activeAiLowAlert.WindowLabel) ? "" : _activeAiLowAlert.WindowLabel;
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.aiLowQuota",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.AiLowQuota,
                    Priority = LiveActivityPriority.AiLowQuota,
                    Status = isRestored ? LiveActivityStatus.Success : LiveActivityStatus.Error,
                    Progress = Math.Clamp(_activeAiLowAlert.RemainingPercent / 100.0, 0.0, 1.0),
                    Title = isRestored
                        ? $"{_activeAiLowAlert.ProviderName} {winPrefix}额度已回满 100%"
                        : $"{_activeAiLowAlert.ProviderName} 仅剩 {_activeAiLowAlert.RemainingPercent}%",
                    CompactText = $"{_activeAiLowAlert.RemainingPercent}%",
                    Icon = "quota",
                    AccentHex = isRestored ? "#22C55E" : "#EF4444"
                });
            }

            var track = MusicService.Shared.CurrentTrack;
            if (track.HasTrack && track.IsPlaying)
            {
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.music",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Music,
                    Priority = LiveActivityPriority.Music,
                    Status = LiveActivityStatus.Running,
                    Title = string.IsNullOrWhiteSpace(track.Title) ? "正在播放" : track.Title,
                    CompactText = track.Artist ?? "",
                    Icon = "music",
                    AccentHex = "#38BDF8"
                });
            }

            if (timer.HasActiveTimer && !timer.IsCountdownCompleted)
            {
                var mode = timer.GetPrimaryClosedMode(nowUtc);
                bool isSw = mode == LingYuTimerMode.Stopwatch;
                list.Add(new LiveActivityItem
                {
                    Id = "builtin.timer",
                    Source = LiveActivitySource.Builtin,
                    BuiltinKind = LiveActivityBuiltinKind.Timer,
                    Priority = LiveActivityPriority.Timer,
                    Status = LiveActivityStatus.Running,
                    Progress = isSw ? timer.GetStopwatchRingProgress(nowUtc) : timer.GetCountdownProgress(nowUtc),
                    Title = isSw ? $"秒表 {timer.GetClosedDisplayText(nowUtc)}" : $"倒计时 {timer.GetClosedDisplayText(nowUtc)}",
                    CompactText = timer.GetClosedDisplayText(nowUtc),
                    Icon = isSw ? "stopwatch" : "timer",
                    AccentHex = "#38BDF8"
                });
            }

            return list;
        }

        private bool ShouldShowSideBubble() =>
            !_isExpanded
            && !_isHiddenForFullscreen
            && _currentLiveSlots.Secondary != null
            && string.IsNullOrEmpty(_activeToastMessage)
            && !_activeImeBadge.HasValue;

        private static Color ParseLiveActivityColor(LiveActivityItem item, Color fallback)
        {
            switch (item.Status)
            {
                case LiveActivityStatus.Waiting: return Color.FromRgb(245, 158, 11);
                case LiveActivityStatus.Error: return Color.FromRgb(239, 68, 68);
                case LiveActivityStatus.Success: return Color.FromRgb(34, 197, 94);
                default:
                    try
                    {
                        if (!string.IsNullOrWhiteSpace(item.AccentHex) &&
                            ColorConverter.ConvertFromString(item.AccentHex) is Color c)
                        {
                            return c;
                        }
                    }
                    catch { }
                    return fallback;
            }
        }

        private string ResolveIconResourceKey(string key) => (key ?? "").ToLowerInvariant() switch
        {
            "music" or "audio" => "IconMusicNote",
            "timer" or "countdown" => "IconTimer",
            "stopwatch" or "clock" => "IconClock",
            "record" or "recording" => "IconRecord",
            "kvm" or "display" => "IconMonitor",
            "screenshot" or "camera" => "IconCapture",
            "convert" or "converter" => "IconConvert",
            "archive" or "zip" => "IconArchive",
            "transfer" or "send" => "IconWifi",
            "warning" or "alert" or "quota" => "IconWarning",
            "check" or "success" or "done" => "IconCheckCircle",
            "github" or "ci" or "build" => "IconGauge",
            "download" or "upload" or "network" => "IconWifi",
            "bell" or "notify" => "IconBell",
            _ => "IconBolt"
        };

        private void HideSideBubbleImmediate()
        {
            _isSideBubbleVisible = false;
            _lastSideBubbleX = double.NaN;
            _spring.Stop("bubble.x");
            _spring.Stop("bubble.scale");
            _spring.Stop("bubble.opacity");
            SideBubbleHost.Visibility = Visibility.Collapsed;
        }

        private void UpdateSideBubbleVisuals(DateTimeOffset nowUtc, Color fallbackAccent)
        {
            if (!ShouldShowSideBubble() || _currentLiveSlots.Secondary == null)
            {
                if (_isSideBubbleVisible || SideBubbleHost.Visibility == Visibility.Visible)
                {
                    HideSideBubbleImmediate();
                }
                return;
            }

            var item = _currentLiveSlots.Secondary;
            var accent = ParseLiveActivityColor(item, fallbackAccent);
            if (item.BuiltinKind == LiveActivityBuiltinKind.Timer)
            {
                var tMode = TimerService.Shared.GetPrimaryClosedMode(nowUtc);
                accent = TimerService.Shared.GetSemanticAccentColor(tMode, nowUtc);
            }
            var accentBrush = new SolidColorBrush(accent);

            double pillH = GetCollapsedPillHeight();
            double d = Math.Clamp(pillH - 2, 26, 32);
            SideBubbleHost.Width = d;
            SideBubbleHost.Height = d;
            SideBubbleHost.CornerRadius = new CornerRadius(d / 2.0);
            SideBubbleHost.BorderBrush = item.Status switch
            {
                LiveActivityStatus.Waiting => new SolidColorBrush(Color.FromArgb(215, 245, 158, 11)),
                LiveActivityStatus.Error => new SolidColorBrush(Color.FromArgb(215, 239, 68, 68)),
                LiveActivityStatus.Success => new SolidColorBrush(Color.FromArgb(200, 34, 197, 94)),
                _ => new SolidColorBrush(Color.FromArgb(38, 255, 255, 255))
            };

            // Outer progress ring (28x28 canvas)
            double? ringProgress = item.Progress;
            bool isStopwatch = false;
            if (item.BuiltinKind == LiveActivityBuiltinKind.Timer)
            {
                var mode = TimerService.Shared.GetPrimaryClosedMode(nowUtc);
                isStopwatch = mode == LingYuTimerMode.Stopwatch;
                ringProgress = isStopwatch
                    ? TimerService.Shared.GetStopwatchRingProgress(nowUtc)
                    : TimerService.Shared.GetCountdownProgress(nowUtc);
            }

            if (ringProgress.HasValue)
            {
                double clamped = Math.Clamp(ringProgress.Value, 0.03, 0.9999);
                SideBubbleRingTrack.Visibility = Visibility.Visible;
                SideBubbleRingArc.Visibility = Visibility.Visible;
                SideBubblePulseRing.Visibility = Visibility.Collapsed;
                SideBubbleRingArc.Stroke = accentBrush;
                SideBubbleRingArc.Data = isStopwatch
                    ? CalculatorTabView.BuildArcGeometry(14, 14, 12, Math.Max(0, clamped - 0.30), clamped)
                    : CalculatorTabView.BuildArcGeometry(14, 14, 12, 0, clamped);
            }
            else if (item.IsIndeterminate || item.Status == LiveActivityStatus.Waiting || item.BuiltinKind == LiveActivityBuiltinKind.Recording)
            {
                SideBubbleRingTrack.Visibility = Visibility.Collapsed;
                SideBubbleRingArc.Visibility = Visibility.Collapsed;
                SideBubblePulseRing.Visibility = Visibility.Visible;
                double wave = 0.5 + 0.5 * Math.Sin(nowUtc.ToUnixTimeMilliseconds() / 1000.0 * Math.PI * 2.0);
                SideBubblePulseRing.Stroke = new SolidColorBrush(Color.FromArgb((byte)(55 + 115 * wave), accent.R, accent.G, accent.B));
            }
            else
            {
                SideBubbleRingTrack.Visibility = Visibility.Collapsed;
                SideBubbleRingArc.Visibility = Visibility.Collapsed;
                SideBubblePulseRing.Visibility = Visibility.Collapsed;
            }

            // Center mini album art OR semantic vector icon
            var track = MusicService.Shared.CurrentTrack;
            if (item.BuiltinKind == LiveActivityBuiltinKind.Music && (track.AlbumArt ?? track.AppIcon) != null)
            {
                SideBubbleArtImage.Source = track.AlbumArt ?? track.AppIcon;
                SideBubbleArtHost.Visibility = Visibility.Visible;
                SideBubbleIcon.Visibility = Visibility.Collapsed;
            }
            else
            {
                SideBubbleArtHost.Visibility = Visibility.Collapsed;
                SideBubbleIcon.Visibility = Visibility.Visible;
                string iconKey = ResolveIconResourceKey(item.Icon);
                if (TryFindResource(iconKey) is Geometry geo)
                {
                    SideBubbleIcon.Data = geo;
                }
                SideBubbleIcon.Stroke = accentBrush;
            }

            // Overflow numeric badge when >=2 secondary activities are queued
            int queued = _currentLiveSlots.QueuedSecondary.Count;
            if (queued > 1)
            {
                SideBubbleBadge.Visibility = Visibility.Visible;
                SideBubbleBadgeText.Text = Math.Min(queued, 9).ToString();
            }
            else
            {
                SideBubbleBadge.Visibility = Visibility.Collapsed;
            }

            string tip = string.IsNullOrWhiteSpace(item.CompactText) || item.Title.Contains(item.CompactText)
                ? item.Title
                : $"{item.Title} · {item.CompactText}";
            SideBubbleHost.ToolTip = queued > 1
                ? $"{tip}\n单击切换为主胶囊 · 右键/滚轮切换活动（共 {queued} 项）"
                : $"{tip}\n单击切换为主胶囊";
        }

        private void UpdateSideBubblePosition(bool show, double mainPillWidth, double pillH)
        {
            if (!show)
            {
                if (_isSideBubbleVisible || SideBubbleHost.Visibility == Visibility.Visible)
                {
                    HideSideBubbleImmediate();
                }
                return;
            }

            double d = Math.Clamp(pillH - 2, 26, 32);
            double targetX = mainPillWidth / 2.0 + 8.0 + d / 2.0;
            double targetY = Math.Max(0, (pillH - d) / 2.0);
            SideBubbleTranslate.Y = targetY;

            // Ensure no legacy WPF BeginAnimation blocks spring-driven properties
            SideBubbleTranslate.BeginAnimation(TranslateTransform.XProperty, null);
            SideBubbleScale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
            SideBubbleScale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
            SideBubbleHost.BeginAnimation(OpacityProperty, null);

            if (!_isSideBubbleVisible || SideBubbleHost.Visibility != Visibility.Visible)
            {
                _isSideBubbleVisible = true;
                _lastSideBubbleX = targetX;
                SideBubbleHost.Visibility = Visibility.Visible;
                _spring.AnimateTo("bubble.x", targetX - 14.0, targetX, SpringSpec.Bubble,
                    v => SideBubbleTranslate.X = v, posEpsilon: 0.12, velEpsilon: 0.4, forceStartValue: targetX - 14.0);
                _spring.AnimateTo("bubble.scale", 0.65, 1.0, SpringSpec.Bubble,
                    v => { double s = Math.Clamp(v, 0.4, 1.25); SideBubbleScale.ScaleX = s; SideBubbleScale.ScaleY = s; },
                    posEpsilon: 0.002, velEpsilon: 0.01, forceStartValue: 0.65);
                _spring.AnimateTo("bubble.opacity", 0.0, 1.0, SpringSpec.Content,
                    v => SideBubbleHost.Opacity = Math.Clamp(v, 0.0, 1.0),
                    posEpsilon: 0.004, velEpsilon: 0.02, forceStartValue: 0.0);
            }
            else if (double.IsNaN(_lastSideBubbleX) || Math.Abs(_lastSideBubbleX - targetX) > 0.5)
            {
                _lastSideBubbleX = targetX;
                _spring.AnimateTo("bubble.x", SideBubbleTranslate.X, targetX, SpringSpec.Bubble,
                    v => SideBubbleTranslate.X = v, posEpsilon: 0.12, velEpsilon: 0.4);
            }
        }

        private void RenderExternalPrimaryBanner(LiveActivityItem item, Color fallbackAccent)
        {
            var accent = ParseLiveActivityColor(item, fallbackAccent);
            ClosedArtHost.Visibility = Visibility.Collapsed;
            ClosedStatusDot.Visibility = Visibility.Visible;
            ClosedStatusDot.Fill = new SolidColorBrush(accent);
            string badgeText = (item.Status == LiveActivityStatus.Running && item.StartedAt.HasValue)
                ? LiveActivityItem.FormatLiveElapsed(item.StartedAt.Value, DateTimeOffset.UtcNow)
                : item.CompactText;

            bool showProgressBar = item.Status == LiveActivityStatus.Running
                && (item.Progress.HasValue || string.Equals(item.Icon, "download", StringComparison.OrdinalIgnoreCase));

            if (showProgressBar)
            {
                string shortTitle = item.Title.Length > 18 ? item.Title[..16] + "…" : item.Title;
                ClosedBannerText.Text = shortTitle;
                ClosedBannerProgressTrack.Visibility = Visibility.Visible;
                double ratio = item.Progress.HasValue ? Math.Clamp(item.Progress.Value, 0.04, 1.0) : 0.35;
                ClosedBannerProgressFill.Width = Math.Max(6, 64.0 * ratio);
                ClosedBannerProgressFill.Background = new SolidColorBrush(accent);
                if (!string.IsNullOrWhiteSpace(badgeText))
                {
                    ClosedBannerProgressBadge.Text = badgeText;
                    ClosedBannerProgressBadge.Foreground = new SolidColorBrush(accent);
                    ClosedBannerProgressBadge.Visibility = Visibility.Visible;
                }
                else
                {
                    ClosedBannerProgressBadge.Visibility = Visibility.Collapsed;
                }
            }
            else
            {
                ClosedBannerProgressTrack.Visibility = Visibility.Collapsed;
                ClosedBannerProgressBadge.Visibility = Visibility.Collapsed;
                ClosedBannerText.Text = string.IsNullOrWhiteSpace(badgeText) || item.Title.Contains(badgeText)
                    ? item.Title
                    : $"{item.Title} · {badgeText}";
            }
            if (item.Status == LiveActivityStatus.Error)
            {
                ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
            }
            ClosedRightBadge.Visibility = Visibility.Collapsed;

            ClosedExternalActionsPanel.Children.Clear();
            if (item.Actions.Count > 0)
            {
                foreach (var act in item.Actions)
                {
                    Color btnColor = accent;
                    if (!string.IsNullOrWhiteSpace(act.AccentHex))
                    {
                        try
                        {
                            if (ColorConverter.ConvertFromString(act.AccentHex) is Color c) btnColor = c;
                        }
                        catch { }
                    }
                    var btn = new Button
                    {
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 20,
                        Padding = new Thickness(7, 0, 7, 0),
                        Margin = new Thickness(5, 0, 0, 0),
                        FontSize = 9.5,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = Brushes.White,
                        Background = new SolidColorBrush(Color.FromArgb(204, btnColor.R, btnColor.G, btnColor.B)),
                        Content = act.Label
                    };
                    var captured = act;
                    var capturedId = item.Id;
                    btn.Click += (_, ev) =>
                    {
                        ev.Handled = true;
                        SuppressHoverOpenAfterActionClick();
                        LiveActivityHub.Shared.PerformAction(captured, capturedId);
                    };
                    ClosedExternalActionsPanel.Children.Add(btn);
                }
                ClosedExternalActionsHost.Visibility = Visibility.Visible;
            }
        }

        private void OpenActivityDetail(LiveActivityItem item)
        {
            if (item.Source != LiveActivitySource.Builtin)
            {
                if (AiQuotaService.Shared.IsEnabled)
                {
                    AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                    AiQuotaService.Shared.DeckViewMode = AiQuotaDeckViewMode.Live;
                    SelectTab(NotchTab.MediaDeck);
                    MediaDeckView.RenderAiQuotaPanel();
                }
                SetExpanded(true);
                return;
            }

            switch (item.BuiltinKind)
            {
                case LiveActivityBuiltinKind.Recording:
                    SelectTab(NotchTab.Capture);
                    break;
                case LiveActivityBuiltinKind.Kvm:
                    AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.Controls;
                    SelectTab(NotchTab.MediaDeck);
                    break;
                case LiveActivityBuiltinKind.Archive:
                    ArchiveService.Shared.DismissClosedDoneBanner();
                    ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Archive;
                    SelectTab(NotchTab.Convert);
                    break;
                case LiveActivityBuiltinKind.Converter:
                    ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Convert;
                    SelectTab(NotchTab.Convert);
                    break;
                case LiveActivityBuiltinKind.TimerCompleted:
                case LiveActivityBuiltinKind.Timer:
                    SelectTab(NotchTab.Calculator);
                    CalculatorView.SwitchToTimerSubMode();
                    break;
                case LiveActivityBuiltinKind.AiLowQuota:
                    _activeAiLowAlert = null;
                    _aiAlertTimer.Stop();
                    AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                    SelectTab(NotchTab.MediaDeck);
                    break;
                case LiveActivityBuiltinKind.Music:
                    SelectTab(NotchTab.Home);
                    break;
            }
            SetExpanded(true);
        }

        private void OnSideBubbleMouseEnter(object sender, MouseEventArgs e)
        {
            // Strictly isolated from IslandShell hover: hovering side bubble NEVER triggers HoverToOpen!
            _spring.AnimateTo("bubble.scale", SideBubbleScale.ScaleX, 1.07, SpringSpec.Hover,
                v => { double s = Math.Clamp(v, 0.4, 1.25); SideBubbleScale.ScaleX = s; SideBubbleScale.ScaleY = s; },
                posEpsilon: 0.002, velEpsilon: 0.01);
        }

        private void OnSideBubbleMouseLeave(object sender, MouseEventArgs e)
        {
            _spring.AnimateTo("bubble.scale", SideBubbleScale.ScaleX, 1.0, SpringSpec.Hover,
                v => { double s = Math.Clamp(v, 0.4, 1.25); SideBubbleScale.ScaleX = s; SideBubbleScale.ScaleY = s; },
                posEpsilon: 0.002, velEpsilon: 0.01);
        }

        private void OnSideBubbleLeftClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            var secondary = _currentLiveSlots.Secondary;
            if (secondary == null) return;

            bool openDirectly = secondary.Status is LiveActivityStatus.Waiting or LiveActivityStatus.Error or LiveActivityStatus.Success
                || secondary.BuiltinKind is LiveActivityBuiltinKind.AiLowQuota or LiveActivityBuiltinKind.TimerCompleted;
            if (openDirectly)
            {
                OpenActivityDetail(secondary);
            }
            else
            {
                LiveActivityHub.Shared.SwapPrimaryWithSecondary(_currentLiveSlots);
            }
        }

        private void OnSideBubbleRightClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            var secondary = _currentLiveSlots.Secondary;
            if (secondary == null) return;

            var menu = new ContextMenu();
            var swapItem = new MenuItem { Header = "切换至主胶囊" };
            swapItem.Click += (_, _) => LiveActivityHub.Shared.SwapPrimaryWithSecondary(_currentLiveSlots);
            menu.Items.Add(swapItem);

            int queued = _currentLiveSlots.QueuedSecondary.Count;
            if (queued > 1)
            {
                var nextItem = new MenuItem { Header = $"切换下一个活动 ({queued})" };
                nextItem.Click += (_, _) => LiveActivityHub.Shared.CycleSecondary(1, queued);
                menu.Items.Add(nextItem);
            }

            if (secondary.Dismissible)
            {
                menu.Items.Add(new Separator());
                var dismissItem = new MenuItem { Header = "关闭此活动" };
                dismissItem.Click += (_, _) => LiveActivityHub.Shared.DismissActivity(secondary);
                menu.Items.Add(dismissItem);
            }

            menu.PlacementTarget = SideBubbleHost;
            menu.IsOpen = true;
        }

        private void OnSideBubbleMouseWheel(object sender, MouseWheelEventArgs e)
        {
            int queued = _currentLiveSlots.QueuedSecondary.Count;
            if (queued <= 1) return;
            e.Handled = true;
            LiveActivityHub.Shared.CycleSecondary(e.Delta > 0 ? -1 : 1, queued);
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

        private void ClearLyricsMarqueeIfUnused(bool keepMarquee)
        {
            if (keepMarquee) return;
            if (_marqueeRenderingAttached || ClosedLyricsMarqueeHost.Visibility == Visibility.Visible || !string.IsNullOrEmpty(_marqueeActiveKey))
            {
                StopLyricsMarquee();
                ClosedLyricsMarqueeHost.Visibility = Visibility.Collapsed;
            }
        }

        private void UpdateClosedBanner()
        {
            double pillH = GetCollapsedPillHeight();
            var accent = ResolveAccentColor();
            var nowUtc = DateTimeOffset.UtcNow;
            HideClosedTimerElements();
            ClosedBannerText.Foreground = Brushes.White;
            bool keepingLyricsMarquee = false;

            // Resolve unified LiveActivityHub slots (preserving Music + Timer embedded coexistence)
            _currentLiveSlots = LiveActivityHub.Shared.ResolveSlots(
                CollectBuiltinLiveActivities(nowUtc),
                hideAiAgents: SettingsService.Shared.Current.AiQuotaEnabled && SettingsService.Shared.Current.AiEdgeHudEnabled && SettingsService.Shared.Current.AiEdgeHudShowAgents,
                preserveMusicTimerCoexistence: true);

            // Ephemeral high-priority toasts & IME flash stay immediately visible without altering activity queue
            if (!string.IsNullOrEmpty(_activeToastMessage))
            {
                ClearLyricsMarqueeIfUnused(false);
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94));
                ClosedBannerText.Text = _activeToastMessage;
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                HideSideBubbleImmediate();
                return;
            }

            if (_activeImeBadge.HasValue)
            {
                ClearLyricsMarqueeIfUnused(false);
                bool isZh = _activeImeBadge.Value == InputTargetLanguage.Chinese;
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(isZh ? Color.FromRgb(245, 158, 11) : Color.FromRgb(56, 189, 248));
                ClosedBannerText.Text = isZh ? "中 · 中文输入" : "EN · English";
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                HideSideBubbleImmediate();
                if (!_isExpanded && !SettingsService.Shared.Current.PeekModeEnabled)
                {
                    AnimateIslandSize(CollapsedPillWidth, pillH, Math.Min(18, pillH / 2.0));
                }
                return;
            }

            var primary = _currentLiveSlots.Primary;
            if (primary != null)
            {
                if (primary.Source != LiveActivitySource.Builtin)
                {
                    RenderExternalPrimaryBanner(primary, accent);
                }
                else
                {
                    switch (primary.BuiltinKind)
                    {
                        case LiveActivityBuiltinKind.Recording:
                            {
                                var rec = ScreenRecorderService.Shared;
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Visible;
                                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(239, 68, 68));
                                ClosedBannerText.Text = rec.IsFinalizing ? "正在保存录屏…" : $"录屏中 · {rec.FormattedElapsed}";
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                ClosedStopRecBtn.Visibility = rec.IsRecording ? Visibility.Visible : Visibility.Collapsed;
                                break;
                            }
                        case LiveActivityBuiltinKind.Kvm:
                            {
                                var kvm = KvmService.Shared;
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
                                break;
                            }
                        case LiveActivityBuiltinKind.Archive:
                            {
                                var arch = ArchiveService.Shared;
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Visible;
                                ClosedStatusDot.Fill = new SolidColorBrush(arch.IsBusy ? accent : Color.FromRgb(34, 197, 94));
                                ClosedBannerText.Text = arch.IsBusy
                                    ? $"{(string.IsNullOrEmpty(arch.ActiveActionTitle) ? "归档中" : arch.ActiveActionTitle)} · {(int)Math.Round(arch.Progress * 100)}%"
                                    : (arch.ClosedDoneBanner ?? "");
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                break;
                            }
                        case LiveActivityBuiltinKind.Converter:
                            {
                                var conv = ConverterService.Shared;
                                ClosedArtHost.Visibility = Visibility.Collapsed;
                                ClosedStatusDot.Visibility = Visibility.Visible;
                                ClosedStatusDot.Fill = new SolidColorBrush(accent);
                                ClosedBannerText.Text = $"转 {conv.ActiveTargetTitle} · {(int)Math.Round(conv.Progress * 100)}%";
                                ClosedRightBadge.Visibility = Visibility.Collapsed;
                                break;
                            }
                        case LiveActivityBuiltinKind.TimerCompleted:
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
                                break;
                            }
                        case LiveActivityBuiltinKind.AiLowQuota:
                            {
                                if (_activeAiLowAlert != null)
                                {
                                    bool isRestored = _activeAiLowAlert.Kind == AiQuotaAlertKind.Restored;
                                    string winPrefix = string.IsNullOrWhiteSpace(_activeAiLowAlert.WindowLabel) ? "" : _activeAiLowAlert.WindowLabel;
                                    ClosedArtHost.Visibility = Visibility.Collapsed;
                                    ClosedStatusDot.Visibility = Visibility.Visible;
                                    ClosedStatusDot.Fill = new SolidColorBrush(isRestored
                                        ? Color.FromRgb(34, 197, 94)
                                        : Color.FromRgb(239, 68, 68));
                                    if (isRestored)
                                    {
                                        ClosedBannerText.Text = $"{_activeAiLowAlert.ProviderName} {winPrefix}额度已回满 100%";
                                        ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                                    }
                                    else
                                    {
                                        string hint = string.IsNullOrWhiteSpace(_activeAiLowAlert.ResetHint) ? "" : $" · {_activeAiLowAlert.ResetHint}";
                                        ClosedBannerText.Text = $"{_activeAiLowAlert.ProviderName} 仅剩 {_activeAiLowAlert.RemainingPercent}%{hint}";
                                        ClosedBannerText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
                                    }
                                    ClosedRightBadge.Visibility = Visibility.Collapsed;
                                }
                                break;
                            }
                        case LiveActivityBuiltinKind.Music:
                            {
                                var track = MusicService.Shared.CurrentTrack;
                                var s = SettingsService.Shared.Current;
                                var timer = TimerService.Shared;
                                bool threeCap = ShouldUseThreeCapsuleMusicMode(track);
                                var art = track.AlbumArt ?? track.AppIcon;
                                if (!threeCap && art != null)
                                {
                                    ClosedAlbumArt.Source = art;
                                    ClosedArtHost.Visibility = Visibility.Visible;
                                    ClosedStatusDot.Visibility = Visibility.Collapsed;
                                }
                                else if (threeCap)
                                {
                                    // In 3-capsule mode, album art + title live in LeftMusicCapsule; center shows lyrics + waveform!
                                    ClosedArtHost.Visibility = Visibility.Collapsed;
                                    ClosedStatusDot.Visibility = Visibility.Collapsed;
                                }
                                else
                                {
                                    ClosedArtHost.Visibility = Visibility.Collapsed;
                                    ClosedStatusDot.Visibility = Visibility.Visible;
                                    ClosedStatusDot.Fill = new SolidColorBrush(accent);
                                }

                                string bannerText;
                                bool showingLyricsLine = s.EnableLyrics && s.ShowClosedLyrics
                                    && (!track.PositionUnavailable || LyricsService.Shared.CurrentLines.Count > 0);
                                double lineDur = 4.5;
                                if (showingLyricsLine)
                                {
                                    string line = LyricsService.Shared.GetActiveLine(track.PositionSeconds);
                                    bannerText = string.IsNullOrWhiteSpace(line) ? track.Title : line;
                                    lineDur = LyricsService.Shared.GetActiveLineDurationSeconds(track.PositionSeconds);
                                }
                                else
                                {
                                    bannerText = string.IsNullOrWhiteSpace(track.Artist) ? track.Title : $"{track.Title} · {track.Artist}";
                                }

                                bool timerCoexist = timer.HasActiveTimer && !timer.IsCountdownCompleted;
                                keepingLyricsMarquee = UpdateClosedLyricsDisplay(
                                    bannerText,
                                    enableMarquee: showingLyricsLine && s.EnableLyricsMarquee && track.IsPlaying,
                                    lineDurationSec: lineDur,
                                    timerCoexist: timerCoexist);

                                // Preserve Music + Timer embedded coexistence chip on the right side
                                if (timerCoexist)
                                {
                                    var mode = timer.GetPrimaryClosedMode(nowUtc);
                                    ClosedRightBadge.Visibility = Visibility.Collapsed;
                                    ClosedWaveBarsHost.Visibility = Visibility.Collapsed;
                                    SetSpectrum(false);
                                    ClosedTimerCoexistChip.Visibility = Visibility.Visible;
                                    RenderClosedTimerMiniRing(leftHost: false, mode, nowUtc);
                                }
                                else
                                {
                                    ClosedRightBadge.Visibility = Visibility.Collapsed;
                                    ClosedWaveBarsHost.Visibility = Visibility.Visible;
                                    SetSpectrum(track.IsPlaying);
                                }
                                break;
                            }
                        case LiveActivityBuiltinKind.Timer:
                            {
                                var timer = TimerService.Shared;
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
                                break;
                            }
                    }
                }

                ClearLyricsMarqueeIfUnused(keepingLyricsMarquee);
                UpdateSideBubbleVisuals(nowUtc, accent);
                if (!_isExpanded) ApplyCollapsedAppearance();
                UpdateClosedTimerLoop();
                UpdateAlbumAmbientGlow();
                return;
            }

            ClearLyricsMarqueeIfUnused(false);
            HideSideBubbleImmediate();
            UpdateAlbumAmbientGlow();

            var idleAiItems = AiQuotaService.Shared.GetIdleMiniRingSnapshots();
            if (idleAiItems.Count > 0)
            {
                var s = SettingsService.Shared.Current;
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
                        Data = CalculatorTabView.BuildArcGeometry(7, 7, 6, 0, Math.Clamp(ai.LowestRemainingPercent / 100.0, 0.04, 0.9999))
                    });
                    chip.Children.Add(miniCanvas);
                    chip.Children.Add(new TextBlock
                    {
                        Text = $"{Math.Round(ai.LowestRemainingPercent):0}%",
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
                    AnimateIslandSize(Math.Max(CollapsedPillWidth, idleAiItems.Count * 54 + 28), pillH, Math.Min(18, pillH / 2.0));
                }
                UpdateClosedTimerLoop();
                return;
            }

            if (HasAnyIdleMicroWidget())
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Collapsed;
                ClosedBannerText.Visibility = Visibility.Collapsed;
                ClosedRightBadge.Visibility = Visibility.Collapsed;
                var sMicro = SettingsService.Shared.Current;
                RenderMicroWidgetSlots(ClosedMicroWidgetsPanel, sMicro.ClosedNotchLeftMicroWidget, sMicro.ClosedNotchRightMicroWidget);
                ClosedMicroWidgetsPanel.Visibility = Visibility.Visible;
                if (!_isExpanded) ApplyCollapsedAppearance();
                UpdateClosedTimerLoop();
                return;
            }

            ClosedArtHost.Visibility = Visibility.Collapsed;
            ClosedStatusDot.Visibility = LanTransferService.Shared.IsRunning ? Visibility.Visible : Visibility.Collapsed;
            ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94));
            ClosedBannerText.Text = "";
            ClosedRightBadge.Visibility = Visibility.Collapsed;

            if (!_isExpanded) ApplyCollapsedAppearance();
            UpdateClosedTimerLoop();
        }

        private Button? selectedButton;

        private void PositionSelection(bool animate)
        {
            var button = selectedButton;
            if (button == null || button.Visibility != Visibility.Visible || button.ActualWidth <= 0 ||
                !button.IsDescendantOf(TabsBar))
            {
                SelectionPill.Visibility = Visibility.Collapsed;
                return;
            }
            double target = button.TranslatePoint(new Point(), TabsBar).X;
            double w = button.ActualWidth;
            double oldX = PillOffset.X, oldWidth = SelectionPill.ActualWidth;
            bool slide = animate && SelectionPill.IsVisible && oldWidth > 0 && SystemParameters.ClientAreaAnimation;
            SelectionPill.Visibility = Visibility.Visible;
            SelectionPill.Height = button.ActualHeight;
            SelectionPill.Width = w;
            PillOffset.X = target;
            var duration = TimeSpan.FromMilliseconds(255);
            var curve = new BackEase { Amplitude = .36, EasingMode = EasingMode.EaseOut };
            PillOffset.BeginAnimation(TranslateTransform.XProperty, slide
                ? new DoubleAnimation(oldX,target,duration) { EasingFunction=curve, FillBehavior=FillBehavior.Stop } : null);
            SelectionPill.BeginAnimation(WidthProperty, slide
                ? new DoubleAnimation(oldWidth,w,duration) { EasingFunction=curve, FillBehavior=FillBehavior.Stop } : null);
        }

        private void SelectTab(NotchTab tab)
        {
            if (tab != NotchTab.MediaDeck) _lastNonDeckTab = tab;
            var config = SettingsService.Shared.Current;
            if (beforeDrag == null && config.RememberLastTab && config.LastTabIndex != (int)tab)
            {
                config.LastTabIndex = (int)tab;
                SettingsService.Shared.SaveSilent();
            }
            if (beforeDrag == null && tab is NotchTab.Convert or NotchTab.Transfer)
                recentDrop = (tab, Environment.TickCount64);
            _currentTab = tab;

            DisableKeyboardActivation();

            UIElement activeView = tab switch
            {
                NotchTab.Home => HomeView,
                NotchTab.Shelf => ShelfView,
                NotchTab.Capture => CaptureView,
                NotchTab.Translate => TranslateView,
                NotchTab.Clipboard => ClipboardView,
                NotchTab.Calculator => CalculatorView,
                NotchTab.Convert => ConvertView,
                NotchTab.Transfer => TransferView,
                NotchTab.MediaDeck => MediaDeckView,
                _ => HomeView
            };

            HomeView.Visibility = tab == NotchTab.Home ? Visibility.Visible : Visibility.Collapsed;
            ShelfView.Visibility = tab == NotchTab.Shelf ? Visibility.Visible : Visibility.Collapsed;
            CaptureView.Visibility = tab == NotchTab.Capture ? Visibility.Visible : Visibility.Collapsed;
            TranslateView.Visibility = tab == NotchTab.Translate ? Visibility.Visible : Visibility.Collapsed;
            ClipboardView.Visibility = tab == NotchTab.Clipboard ? Visibility.Visible : Visibility.Collapsed;
            CalculatorView.Visibility = tab == NotchTab.Calculator ? Visibility.Visible : Visibility.Collapsed;
            ConvertView.Visibility = tab == NotchTab.Convert ? Visibility.Visible : Visibility.Collapsed;
            TransferView.Visibility = tab == NotchTab.Transfer ? Visibility.Visible : Visibility.Collapsed;
            MediaDeckView.Visibility = tab == NotchTab.MediaDeck ? Visibility.Visible : Visibility.Collapsed;

            // Smooth macOS-style crossfade + 4px micro-slide on tab change (zero idle cost via SpringAnimator)
            if (_isExpanded)
            {
                if (activeView.RenderTransform is not TranslateTransform tt)
                {
                    tt = new TranslateTransform();
                    activeView.RenderTransform = tt;
                }
                _spring.SetImmediate("tab.fade", 0.18, v => activeView.Opacity = Math.Clamp(v, 0, 1));
                _spring.SetImmediate("tab.slideY", 4.5, v => tt.Y = v);
                _spring.AnimateTo("tab.fade", 0.18, 1.0, SpringSpec.Content, v => activeView.Opacity = Math.Clamp(v, 0, 1), posEpsilon: 0.006, velEpsilon: 0.03);
                _spring.AnimateTo("tab.slideY", 4.5, 0.0, SpringSpec.Open, v => tt.Y = v, posEpsilon: 0.12, velEpsilon: 0.4);
            }
            else
            {
                activeView.Opacity = 1.0;
                if (activeView.RenderTransform is TranslateTransform tt) tt.Y = 0;
            }

            var tabMeta = new Dictionary<NotchTab, (Button Btn, FrameworkElement Icon, TextBlock Label)>
            {
                [NotchTab.Home] = (TabHome, TabHomeIcon, TabHomeText),
                [NotchTab.Shelf] = (TabShelf, TabShelfIcon, TabShelfText),
                [NotchTab.Capture] = (TabCapture, TabCaptureIcon, TabCaptureText),
                [NotchTab.Translate] = (TabTranslate, TabTranslateIcon, TabTranslateText),
                [NotchTab.Clipboard] = (TabClipboard, TabClipboardIcon, TabClipboardText),
                [NotchTab.Calculator] = (TabCalc, TabCalcIcon, TabCalcText),
                [NotchTab.Convert] = (TabConvert, TabConvertIcon, TabConvertText),
                [NotchTab.Transfer] = (TabTransfer, TabTransferIcon, TabTransferText)
            };

            Button? next = tabMeta.TryGetValue(tab, out var info) ? info.Btn : null;
            if (selectedButton != next)
                Dispatcher.BeginInvoke(DispatcherPriority.Loaded, new Action(() => PositionSelection(true)));
            foreach (var (t, meta) in tabMeta)
            {
                bool active = t == tab;
                // 1:1 macOS TabButton: inactive tabs show icon-only; ONLY active tab expands its text inside a Liquid Glass capsule!
                meta.Label.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
                meta.Icon.Margin = active ? new Thickness(0, 0, 4, 0) : new Thickness(0);
                meta.Btn.MinWidth = active ? 0 : 30;
                meta.Btn.Padding = active ? new Thickness(9, 0, 9, 0) : new Thickness(8, 0, 8, 0);
                meta.Btn.Background = Brushes.Transparent;
                meta.Btn.BorderBrush = Brushes.Transparent;
                meta.Btn.BorderThickness = new Thickness(0);
                if (active && selectedButton != meta.Btn && SystemParameters.ClientAreaAnimation)
                    meta.Label.BeginAnimation(OpacityProperty, new DoubleAnimation(.08,1,TimeSpan.FromMilliseconds(180)));
                meta.Btn.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(166, 170, 180));
                meta.Btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }

            HomeEditWidgetsBtn.Visibility = tab == NotchTab.Home ? Visibility.Visible : Visibility.Collapsed;
            selectedButton = next;
            HomeEditDivider.Visibility = tab == NotchTab.Home ? Visibility.Visible : Visibility.Collapsed;
            if (tab != NotchTab.Home) HomeView.ExitEditMode();
            UpdateHomeEditButtonVisual(HomeView.IsEditMode);

            bool deckActive = tab == NotchTab.MediaDeck;
            MediaDeckBtn.Background = new SolidColorBrush(deckActive ? Color.FromArgb(51, 255, 255, 255) : Colors.Transparent);
            MediaDeckIcon.Stroke = new SolidColorBrush(deckActive ? ResolveAccentColor() : Color.FromArgb(245, 255, 255, 255));
        }

        // MARK: - iOS 26 Liquid Glass Materials, 3-Capsule Symmetrical Mode, Micro-Widgets & Header Controls

        private bool IsFloatingClosedStyle =>
            !string.Equals(SettingsService.Shared.Current.ClosedNotchCenterStyle, "topNotch", StringComparison.OrdinalIgnoreCase);

        private bool ShouldUseThreeCapsuleMusicMode(MusicTrackInfo track)
        {
            var s = SettingsService.Shared.Current;
            return track.HasTrack
                && track.IsPlaying
                && track.IsDedicatedMusic
                && !string.Equals(s.ClosedLyricsDisplayMode, "merged", StringComparison.OrdinalIgnoreCase);
        }

        private Brush CreateSurfaceBrush(bool expanded)
        {
            string mat = (SettingsService.Shared.Current.NotchSurfaceMaterial ?? "smoked").ToLowerInvariant();
            return mat switch
            {
                "pure" => new SolidColorBrush(Color.FromRgb(0, 0, 0)),
                "liquid" => new LinearGradientBrush(new GradientStopCollection
                {
                    new GradientStop(expanded ? Color.FromArgb(230, 36, 41, 53) : Color.FromArgb(226, 29, 34, 45), 0),
                    new GradientStop(Color.FromArgb(230, 19, 23, 32), .26),
                    new GradientStop(Color.FromArgb(238, 10, 13, 20), .78),
                    new GradientStop(Color.FromArgb(236, 19, 22, 30), 1)
                }, new Point(0,0), new Point(.74,1)) ,
                _ => new LinearGradientBrush(
                    expanded ? Color.FromArgb(245, 17, 19, 25) : Color.FromArgb(244, 14, 16, 22),
                    expanded ? Color.FromArgb(250, 10, 11, 15) : Color.FromArgb(248, 8, 9, 13),
                    90)
            };
        }

        private static Brush CreateFresnelBorderBrush(bool liquid)
        {
            return new LinearGradientBrush(
                new GradientStopCollection
                {
                    new GradientStop(Color.FromArgb(liquid ? (byte)112 : (byte)64, 255, 255, 255), 0.0),
                    new GradientStop(Color.FromArgb(liquid ? (byte)20 : (byte)12, 255, 255, 255), 0.48),
                    new GradientStop(Color.FromArgb(liquid ? (byte)54 : (byte)32, 255, 255, 255), 1.0)
                },
                new Point(0, 0),
                new Point(1, 1));
        }

        private void ApplySurfaceMaterialToShell()
        {
            bool liquid = string.Equals(SettingsService.Shared.Current.NotchSurfaceMaterial, "liquid", StringComparison.OrdinalIgnoreCase);
            Brush surface = SystemParameters.HighContrast ? Brushes.Black : CreateSurfaceBrush(_isExpanded);
            IslandShell.Background = surface;
            LeftMusicCapsule.Background = CreateSurfaceBrush(false);
            RightMicroCapsule.Background = CreateSurfaceBrush(false);
            if (!(_ambientOpacity > 0.05))
            {
                var border = CreateFresnelBorderBrush(liquid);
                IslandShell.BorderBrush = border;
                LeftMusicCapsule.BorderBrush = border;
                RightMicroCapsule.BorderBrush = border;
            }
        }

        private void UpdateDetachedMusicCapsules(bool peek, double centerW, double pillH, double topMargin)
        {
            var track = MusicService.Shared.CurrentTrack;
            bool show = !_isExpanded
                && !_isHiddenForFullscreen
                && !peek
                && ShouldUseThreeCapsuleMusicMode(track);

            if (!show)
            {
                LeftMusicCapsule.Visibility = Visibility.Collapsed;
                RightMicroCapsule.Visibility = Visibility.Collapsed;
                return;
            }

            double gap = 8.0;
            double sideH = pillH;
            double sideR = Math.Min(18, sideH / 2.0);
            double leftW = 172.0;

            LeftMusicCapsule.Height = sideH;
            LeftMusicCapsule.CornerRadius = new CornerRadius(sideR);
            LeftMusicCapsuleArt.Source = track.AlbumArt ?? track.AppIcon;
            LeftMusicCapsuleArt.Effect = SettingsService.Shared.Current.EnableAlbumGlow && track.IsPlaying
                ? new DropShadowEffect { Color = track.AccentColor, ShadowDepth = 0, BlurRadius = 10, Opacity = .62 } : null;
            LeftMusicCapsuleTitle.Text = string.IsNullOrWhiteSpace(track.Title) ? "正在播放" : track.Title;
            LeftMusicCapsuleTranslate.X = -(centerW / 2.0 + gap + leftW / 2.0);
            LeftMusicCapsuleTranslate.Y = topMargin;
            LeftMusicCapsule.Visibility = Visibility.Visible;

            var s = SettingsService.Shared.Current;
            string rLeft = s.ClosedNotchRightCapsuleIndependent ? s.ClosedNotchRightCapsuleLeftWidget : s.ClosedNotchLeftMicroWidget;
            string rRight = s.ClosedNotchRightCapsuleIndependent ? s.ClosedNotchRightCapsuleRightWidget : s.ClosedNotchRightMicroWidget;
            if (IsMicroWidgetNone(rLeft) && IsMicroWidgetNone(rRight))
            {
                rLeft = "clock";
                rRight = "none";
            }
            RenderMicroWidgetSlots(RightMicroCapsulePanel, rLeft, rRight);
            RightMicroCapsule.Height = sideH;
            RightMicroCapsule.CornerRadius = new CornerRadius(sideR);
            RightMicroCapsule.Measure(new Size(220, sideH));
            double rightW = Math.Clamp(RightMicroCapsule.DesiredSize.Width, 126, 196);
            RightMicroCapsuleTranslate.X = centerW / 2.0 + gap + rightW / 2.0;
            RightMicroCapsuleTranslate.Y = topMargin;
            RightMicroCapsule.Visibility = Visibility.Visible;
        }

        private static bool IsMicroWidgetNone(string? key) =>
            string.IsNullOrWhiteSpace(key) || string.Equals(key, "none", StringComparison.OrdinalIgnoreCase);

        private bool HasAnyIdleMicroWidget()
        {
            var s = SettingsService.Shared.Current;
            return !IsMicroWidgetNone(s.ClosedNotchLeftMicroWidget) || !IsMicroWidgetNone(s.ClosedNotchRightMicroWidget);
        }

        private void SampleMicroMetrics()
        {
            long nowMs = Environment.TickCount64;
            try
            {
                long rx = 0, tx = 0;
                foreach (var ni in System.Net.NetworkInformation.NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (ni.OperationalStatus != System.Net.NetworkInformation.OperationalStatus.Up) continue;
                    if (ni.NetworkInterfaceType is System.Net.NetworkInformation.NetworkInterfaceType.Loopback
                        or System.Net.NetworkInformation.NetworkInterfaceType.Tunnel) continue;
                    string desc = $"{ni.Name} {ni.Description}".ToLowerInvariant();
                    if (desc.Contains("wintun") || desc.Contains("tailscale") || desc.Contains("clash") || desc.Contains("mihomo")
                        || desc.Contains("sing-box") || desc.Contains("wireguard") || desc.Contains("zerotier")
                        || desc.Contains("virtual") || desc.Contains("vethernet") || desc.Contains("vmware") || desc.Contains("tap"))
                        continue;
                    var stats = ni.GetIPStatistics();
                    rx += stats.BytesReceived;
                    tx += stats.BytesSent;
                }
                if (_lastNetSampleMs > 0 && nowMs > _lastNetSampleMs && rx >= _lastNetRxBytes && tx >= _lastNetTxBytes)
                {
                    double dt = (nowMs - _lastNetSampleMs) / 1000.0;
                    _cachedNetRxBps = (rx - _lastNetRxBytes) / dt;
                    _cachedNetTxBps = (tx - _lastNetTxBytes) / dt;
                }
                _lastNetRxBytes = rx;
                _lastNetTxBytes = tx;
                _lastNetSampleMs = nowMs;
            }
            catch { }

            try
            {
                using var proc = Process.GetCurrentProcess();
                var cpu = proc.TotalProcessorTime;
                if (_lastCpuSampleMs > 0 && nowMs > _lastCpuSampleMs)
                {
                    double dtMs = nowMs - _lastCpuSampleMs;
                    _cachedCpuPct = Math.Clamp((cpu - _lastProcCpu).TotalMilliseconds / (dtMs * Environment.ProcessorCount) * 100.0, 0, 100);
                }
                _lastProcCpu = cpu;
                _lastCpuSampleMs = nowMs;
            }
            catch { }
        }

        private static string FormatCompactSpeed(double bps)
        {
            if (bps < 1024) return $"{Math.Round(bps):0}B";
            if (bps < 1024 * 1024) return $"{bps / 1024.0:0.0}K";
            return $"{bps / (1024.0 * 1024.0):0.1}M";
        }

        private (string Text, Color Color) BuildMicroWidgetToken(string? key)
        {
            string k = (key ?? "none").Trim().ToLowerInvariant();
            switch (k)
            {
                case "aitodaytokens":
                    {
                        long tok = AiQuotaService.Shared.BillingSummary?.Today.Tokens ?? 0;
                        return ($"✦ {AiQuotaService.FormatTokenCount(tok)}", Color.FromRgb(125, 211, 252));
                    }
                case "aitodaycost":
                    {
                        double cost = AiQuotaService.Shared.BillingSummary?.Today.CostUsd ?? 0;
                        return (AiQuotaService.Shared.FormatBillingCost(cost), Color.FromRgb(74, 222, 128));
                    }
                case "ailowestquota":
                    {
                        var snaps = AiQuotaService.Shared.GetVisibleSnapshots().Where(x => x.Available).ToList();
                        if (snaps.Count == 0) return ("AI --", Color.FromArgb(170, 255, 255, 255));
                        double min = snaps.Min(x => x.LowestRemainingPercent);
                        Color col = min <= 15 ? Color.FromRgb(248, 113, 113) : (min <= 35 ? Color.FromRgb(251, 191, 36) : Color.FromRgb(74, 222, 128));
                        return ($"⚡ {Math.Round(min):0}%", col);
                    }
                case "clock":
                    return (DateTime.Now.ToString("HH:mm"), Colors.White);
                case "dateclock":
                    return (DateTime.Now.ToString("M/d HH:mm"), Colors.White);
                case "netspeed":
                    return ($"↑{FormatCompactSpeed(_cachedNetTxBps)} ↓{FormatCompactSpeed(_cachedNetRxBps)}", Color.FromRgb(125, 211, 252));
                case "cpuusage":
                    return ($"CPU {_cachedCpuPct:0.0}%", Color.FromRgb(251, 191, 36));
                case "memoryusage":
                    {
                        double mb = Process.GetCurrentProcess().WorkingSet64 / (1024.0 * 1024.0);
                        return ($"MEM {mb:0}M", Color.FromRgb(192, 132, 252));
                    }
                case "clipboardcount":
                    return ($"📋 {ClipboardService.Shared.Entries.Count}", Color.FromRgb(226, 232, 240));
                case "pendingnotes":
                    return ($"📝 {QuickNotesService.Shared.ActiveCount}", Color.FromRgb(252, 194, 76));
                case "pomodoro":
                    {
                        var svc = TimerService.Shared;
                        return ($"🍅 {TimerService.FormatCountdown(svc.GetCountdownRemainingSeconds())}", Color.FromRgb(251, 146, 60));
                    }
                case "dayprogress":
                    {
                        var now = DateTime.Now;
                        double pct = (now.Hour * 60 + now.Minute) / 14.4;
                        return ($"今日 {pct:0}%", Color.FromRgb(56, 189, 248));
                    }
                default:
                    return ("", Colors.White);
            }
        }

        private void RenderMicroWidgetSlots(StackPanel panel, string? leftKey, string? rightKey)
        {
            panel.Children.Clear();
            var (lTxt, lCol) = IsMicroWidgetNone(leftKey) ? ("", Colors.White) : BuildMicroWidgetToken(leftKey);
            var (rTxt, rCol) = IsMicroWidgetNone(rightKey) ? ("", Colors.White) : BuildMicroWidgetToken(rightKey);

            if (!string.IsNullOrEmpty(lTxt))
            {
                panel.Children.Add(new TextBlock
                {
                    Text = lTxt,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(lCol),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            if (!string.IsNullOrEmpty(lTxt) && !string.IsNullOrEmpty(rTxt))
            {
                panel.Children.Add(new TextBlock
                {
                    Text = " · ",
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(95, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            if (!string.IsNullOrEmpty(rTxt))
            {
                panel.Children.Add(new TextBlock
                {
                    Text = rTxt,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(rCol),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
        }

        private void OnHomeEditWidgetsClick(object sender, RoutedEventArgs e)
        {
            HomeView.ToggleEditMode();
        }

        private void UpdateHomeEditButtonVisual(bool editing)
        {
            HomeEditWidgetsIcon.Visibility = editing ? Visibility.Collapsed : Visibility.Visible;
            HomeEditWidgetsLabel.Visibility = editing ? Visibility.Visible : Visibility.Collapsed;
            HomeEditWidgetsBtn.Background = new SolidColorBrush(editing ? Color.FromRgb(51, 212, 153) : Colors.Transparent);
            HomeEditWidgetsBtn.Foreground = editing ? new SolidColorBrush(Color.FromRgb(8, 16, 12)) : Brushes.White;
            HomeEditWidgetsBtn.Padding = editing ? new Thickness(9, 0, 9, 0) : new Thickness(7, 0, 7, 0);
            HomeEditWidgetsBtn.ToolTip = editing ? "完成首页组件编辑" : "编辑首页 3 槽位组件布局";
        }

        private void OnExpandedLockClick(object sender, RoutedEventArgs e)
        {
            _isExpandedLocked = !_isExpandedLocked;
            UpdateExpandedLockButtonVisual();
        }

        private void UpdateExpandedLockButtonVisual()
        {
            ExpandedLockBtn.Background = new SolidColorBrush(_isExpandedLocked ? Color.FromArgb(72, 56, 189, 248) : Colors.Transparent);
            ExpandedLockIcon.Stroke = new SolidColorBrush(_isExpandedLocked ? Color.FromRgb(125, 211, 252) : Color.FromArgb(216, 255, 255, 255));
            ExpandedLockBtn.ToolTip = _isExpandedLocked ? "已锁定展开态 · 点击解除自动收起限制" : "锁定展开态（防止鼠标移开自动收起）";
        }

        private ContextMenu CreateMicroMenu()
        {
            var menu = new ContextMenu();
            foreach (bool left in new[] { true, false })
            {
                var side = new MenuItem { Header = left ? "左侧内容" : "右侧内容" };
                foreach (var (key, title) in new[] { ("aiTodayTokens","今日 Token"), ("aiTodayCost","今日费用"),
                    ("aiLowestQuota","最低额度"), ("clock","时间"), ("none","隐藏") })
                {
                    var option = new MenuItem { Header = title };
                    option.Click += (_, _) =>
                    {
                        var s = SettingsService.Shared.Current;
                        if (!s.ClosedNotchRightCapsuleIndependent)
                        {
                            s.ClosedNotchRightCapsuleLeftWidget = s.ClosedNotchLeftMicroWidget;
                            s.ClosedNotchRightCapsuleRightWidget = s.ClosedNotchRightMicroWidget;
                        }
                        s.ClosedNotchRightCapsuleIndependent = true;
                        if (left) s.ClosedNotchRightCapsuleLeftWidget = key;
                        else s.ClosedNotchRightCapsuleRightWidget = key;
                        SettingsService.Shared.Save();
                    };
                    side.Items.Add(option);
                }
                menu.Items.Add(side);
            }
            return menu;
        }

        private void OnDetachedMusicCapsuleClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            var s = SettingsService.Shared.Current;
            var left = s.ClosedNotchRightCapsuleIndependent ? s.ClosedNotchRightCapsuleLeftWidget : s.ClosedNotchLeftMicroWidget;
            var right = s.ClosedNotchRightCapsuleIndependent ? s.ClosedNotchRightCapsuleRightWidget : s.ClosedNotchRightMicroWidget;
            var target = IsMicroWidgetNone(left) || (!IsMicroWidgetNone(right) && e.GetPosition(RightMicroCapsule).X > RightMicroCapsule.ActualWidth/2) ? right : left;
            if (sender == RightMicroCapsule && target?.StartsWith("ai",StringComparison.OrdinalIgnoreCase) == true && AiQuotaService.Shared.IsEnabled)
            {
                AiQuotaService.Shared.ActiveDeckSubMode = MediaDeckSubMode.AiQuota;
                AiQuotaService.Shared.DeckViewMode = target.Equals("aiLowestQuota",StringComparison.OrdinalIgnoreCase) ? AiQuotaDeckViewMode.Rings : AiQuotaDeckViewMode.Billing;
                SelectTab(NotchTab.MediaDeck);
                MediaDeckView.RenderAiQuotaPanel();
            }
            else SelectTab(NotchTab.Home);
            SetExpanded(true);
        }

        // MARK: - Hover & Spring-Loaded Drag-and-Drop (ONLY Shelf / Convert / Transfer, 1:1 macOS)

        private bool HasClosedInteractiveButtons()
        {
            return ClosedStopRecBtn.Visibility == Visibility.Visible
                || ClosedKvmBtn.Visibility == Visibility.Visible
                || ClosedTimerCoexistChip.Visibility == Visibility.Visible
                || ClosedTimerExtendBtn.Visibility == Visibility.Visible
                || ClosedTimerDismissBtn.Visibility == Visibility.Visible
                || ClosedExternalActionsHost.Visibility == Visibility.Visible;
        }

        private void SuppressHoverOpenAfterActionClick()
        {
            _hoverOpenTimer.Stop();
            _suppressHoverOpenUntilUtc = DateTimeOffset.UtcNow.AddMilliseconds(600);
        }

        private void ScheduleHoverOpenIfEligible()
        {
            _hoverOpenTimer.Stop();
            if (_isExpanded || !_isIslandHovered || _isHoveringClosedActionButton) return;
            if (DateTimeOffset.UtcNow < _suppressHoverOpenUntilUtc) return;
            if (!SettingsService.Shared.Current.HoverToOpen) return;

            hoverAnchor=Mouse.GetPosition(IslandShell);
            // Plan A: relax hover-open delay to >= 480ms when closed pill has interactive buttons
            double delayMs = HasClosedInteractiveButtons()
                ? Math.Max(_configuredHoverOpenDelayMs, 480.0)
                : _configuredHoverOpenDelayMs;
            if (delayMs <= 0)
            {
                SetExpanded(true);
            }
            else
            {
                _hoverOpenTimer.Interval = TimeSpan.FromMilliseconds(delayMs);
                _hoverOpenTimer.Start();
            }
        }

        private void OnClosedActionAreaMouseEnter(object sender, MouseEventArgs e)
        {
            _isHoveringClosedActionButton = true;
            _hoverOpenTimer.Stop();
        }

        private void OnClosedActionAreaMouseLeave(object sender, MouseEventArgs e)
        {
            _isHoveringClosedActionButton = false;
            ScheduleHoverOpenIfEligible();
        }

        private void OnIslandMouseEnter(object sender, MouseEventArgs e)
        {
            if(!_isExpanded && !SettingsService.Shared.Current.RememberLastTab && _currentTab!=(NotchTab)IslandPreferences.Default)SelectTab((NotchTab)IslandPreferences.Default);
            _isIslandHovered = true;
            UpdateIslandShadow();
            _hoverCloseTimer.Stop();
            ScheduleHoverOpenIfEligible();
        }

        private void OnIslandMouseLeave(object sender, MouseEventArgs e)
        {
            if(undoFocus && Keyboard.FocusedElement is not TextBox) DisableKeyboardActivation();
            _isIslandHovered = false;
            _isHoveringClosedActionButton = false;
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
                if (_currentLiveSlots.Primary != null)
                {
                    OpenActivityDetail(_currentLiveSlots.Primary);
                    return;
                }
                if (AiQuotaService.Shared.GetIdleMiniRingSnapshots().Count > 0)
                {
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
                        beforeDrag = _currentTab;
                        SelectTab(recentDrop is { } last && Environment.TickCount64 - last.Time < 90000 ? last.Tab : NotchTab.Shelf);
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
                        beforeDrag = _currentTab;
                        SelectTab(recentDrop is { } last && Environment.TickCount64 - last.Time < 90000 ? last.Tab : NotchTab.Shelf);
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
                    if (beforeDrag is { } previous) { beforeDrag = null; SelectTab(previous); }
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
            beforeDrag = null;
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
            SuppressHoverOpenAfterActionClick();
            KvmService.Shared.ReleaseControlOnly();
        }

        private void OnClosedTimerCoexistClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            SuppressHoverOpenAfterActionClick();
            SelectTab(NotchTab.Calculator);
            CalculatorView.SwitchToTimerSubMode();
            SetExpanded(true);
        }

        private void OnClosedTimerExtendClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            SuppressHoverOpenAfterActionClick();
            TimerService.Shared.ExtendCountdown(60);
        }

        private void OnClosedTimerDismissClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            SuppressHoverOpenAfterActionClick();
            TimerService.Shared.DismissCompletedCountdown();
        }

        private void OnCollapseClick(object sender, RoutedEventArgs e) => SetExpanded(false);

        private void OnSettingsClick(object sender, RoutedEventArgs e) => OpenSettingsRequested?.Invoke(null);
    }
}
