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

    }
}
