using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class NotchWindow : Window
    {
        private const double ExpandedWidth = 684;
        private const double ExpandedHeight = 208;
        private const double CollapsedPillWidth = 250;
        private const double CollapsedLyricsWidth = 360;
        private const double CollapsedPillHeight = 32;
        private const double PeekWidth = 116;
        private const double PeekHeight = 8;

        private readonly FullscreenMonitorService _fullscreenMonitor = new();
        private readonly DispatcherTimer _hoverOpenTimer;
        private readonly DispatcherTimer _hoverCloseTimer;
        private readonly DispatcherTimer _fullscreenTimer;
        private readonly DispatcherTimer _toastTimer;

        private IntPtr _hwnd;
        private HwndSource? _hwndSource;
        private bool _isExpanded;
        private bool _allowKeyboardActivation;
        private bool _isDragOverNotch;
        private bool _isHiddenForFullscreen;
        private string? _activeToastMessage;
        private NotchTab _currentTab = NotchTab.Home;
        private NotchTab _lastNonDeckTab = NotchTab.Home;

        public event Action? OpenSettingsRequested;

        public NotchWindow()
        {
            InitializeComponent();

            CaptureView.Configure("截录分区（Windows 二期 / 三期）",
                "即将上线：无桌面污染极速选区截图、悬浮贴图、Windows 原生离线 OCR、二维码识别/生成、按需 GPU 抠图，以及 WGC 144fps 硬件录屏（兼容 AMD/NVIDIA/Intel）+ 独立精剪浮窗。");
            TranslateView.Configure("翻译分区（Windows 二期）",
                "即将上线：Alt+T 全局无痕划词翻译、AI API 高质量翻译 + 免 Key 在线兜底、20 条历史记录与防自动收起。");
            ConvertView.Configure("万能转换分区（Windows 二期）",
                "即将上线：左右双栏拖拽万能格式转换（图片/PDF/Word/音视频互转，FFmpeg 零配置引导，实时进度条，绝不破坏原文件）。");

            ShelfView.SwitchToTransferRequested += () => SelectTab(NotchTab.Transfer);
            ClipboardView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;
            CalculatorView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;
            TransferView.RequestKeyboardActivation += EnableKeyboardActivationForCurrentSession;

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
                if (_isExpanded && !IslandShell.IsMouseOver && !_allowKeyboardActivation && !_isDragOverNotch)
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

            SourceInitialized += OnSourceInitialized;
            Loaded += OnLoaded;
            Closed += OnWindowClosed;

            MusicService.Shared.TrackUpdated += track => Dispatcher.BeginInvoke(() =>
            {
                bool needsCover = track.HasTrack && track.AlbumArt == null;
                LyricsService.Shared.RequestLyricsForTrack(track, needsFallbackCover: needsCover);
                HomeView.UpdateTrackUi(track);
                UpdateClosedBanner();
            });

            LyricsService.Shared.LyricsLoaded += _ => Dispatcher.BeginInvoke(() =>
            {
                HomeView.UpdateTrackUi(MusicService.Shared.CurrentTrack);
                UpdateClosedBanner();
            });

            LanTransferService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdateIndicators);
            LanTransferService.Shared.IncomingToast += msg => Dispatcher.BeginInvoke(() => ShowClosedToast(msg));
            SettingsService.Shared.SettingsChanged += () => Dispatcher.BeginInvoke(() =>
            {
                RepositionToDock();
                ApplyCollapsedAppearance();
                HomeView.ApplySettings();
                UpdateClosedBanner();
            });
        }

        private static bool IsDropTargetTab(NotchTab tab) =>
            tab == NotchTab.Shelf || tab == NotchTab.Convert || tab == NotchTab.Transfer;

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
        }

        private void OnLoaded(object sender, RoutedEventArgs e)
        {
            RepositionToDock();
            SelectTab(NotchTab.Home);
            UpdateIndicators();
            ApplyCollapsedAppearance();
            ShowClosedToast("Boring Notch 已就绪 · 悬停或点击展开");
            _fullscreenTimer.Start();
        }

        private void OnWindowClosed(object? sender, EventArgs e)
        {
            _fullscreenTimer.Stop();
            _hoverOpenTimer.Stop();
            _hoverCloseTimer.Stop();
            _toastTimer.Stop();

            if (_hwnd != IntPtr.Zero)
            {
                Win32Native.RemoveClipboardFormatListener(_hwnd);
            }
            _hwndSource?.RemoveHook(WndProc);
        }

        private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
        {
            if (msg == Win32Native.WM_CLIPBOARDUPDATE)
            {
                ClipboardService.Shared.OnClipboardUpdated();
                return IntPtr.Zero;
            }

            if (msg == Win32Native.WM_MOUSEACTIVATE && !_allowKeyboardActivation)
            {
                handled = true;
                return new IntPtr(Win32Native.MA_NOACTIVATE);
            }

            return IntPtr.Zero;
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

            bool peek = SettingsService.Shared.Current.PeekModeEnabled && string.IsNullOrEmpty(_activeToastMessage);
            PeekBar.Visibility = peek ? Visibility.Visible : Visibility.Collapsed;
            ClosedPillContent.Visibility = peek ? Visibility.Collapsed : Visibility.Visible;

            double targetW = peek ? PeekWidth : ComputeCollapsedPillWidth();
            double targetH = peek ? PeekHeight : CollapsedPillHeight;
            AnimateIslandSize(targetW, targetH, peek ? 4 : 16);
        }

        private double ComputeCollapsedPillWidth()
        {
            if (!string.IsNullOrEmpty(_activeToastMessage)) return CollapsedLyricsWidth;
            var track = MusicService.Shared.CurrentTrack;
            var s = SettingsService.Shared.Current;
            if (track.HasTrack && track.IsPlaying && s.EnableLyrics && s.ShowClosedLyrics)
            {
                return CollapsedLyricsWidth;
            }
            return CollapsedPillWidth;
        }

        public void SetExpanded(bool expand)
        {
            if (_isExpanded == expand) return;
            _isExpanded = expand;
            _hoverOpenTimer.Stop();
            _hoverCloseTimer.Stop();

            if (expand)
            {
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
        }

        private void AnimateIslandSize(double targetWidth, double targetHeight, double bottomCornerRadius)
        {
            if (double.IsNaN(IslandShell.Width)) IslandShell.Width = CollapsedPillWidth;
            if (double.IsNaN(IslandShell.Height)) IslandShell.Height = CollapsedPillHeight;

            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
            var duration = TimeSpan.FromMilliseconds(210);

            IslandShell.BeginAnimation(WidthProperty, new DoubleAnimation(targetWidth, duration) { EasingFunction = ease });
            IslandShell.BeginAnimation(HeightProperty, new DoubleAnimation(targetHeight, duration) { EasingFunction = ease });
            IslandShell.CornerRadius = new CornerRadius(0, 0, bottomCornerRadius, bottomCornerRadius);
        }

        private void EnableKeyboardActivationForCurrentSession()
        {
            if (_hwnd == IntPtr.Zero) return;
            _allowKeyboardActivation = true;
            long exStyle = Win32Native.GetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE);
            exStyle &= ~Win32Native.WS_EX_NOACTIVATE;
            Win32Native.SetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE, exStyle);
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

        private void ShowClosedToast(string message)
        {
            _activeToastMessage = message;
            _toastTimer.Stop();
            _toastTimer.Start();
            UpdateClosedBanner();
            if (!_isExpanded) ApplyCollapsedAppearance();
        }

        private void UpdateIndicators()
        {
            TransferLiveDot.Visibility = LanTransferService.Shared.IsRunning ? Visibility.Visible : Visibility.Collapsed;
            var disp = DisplayControlService.Shared.GetStateSnapshot();
            MediaDeckActiveDot.Visibility = (disp.NightModeEnabled || disp.KeepAwakeEnabled) ? Visibility.Visible : Visibility.Collapsed;
            UpdateClosedBanner();
        }

        private void UpdateClosedBanner()
        {
            if (!string.IsNullOrEmpty(_activeToastMessage))
            {
                ClosedArtHost.Visibility = Visibility.Collapsed;
                ClosedStatusDot.Visibility = Visibility.Visible;
                ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94));
                ClosedBannerText.Text = _activeToastMessage;
                ClosedRightBadge.Visibility = Visibility.Collapsed;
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
                    ClosedStatusDot.Fill = new SolidColorBrush(Color.FromRgb(56, 189, 248));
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
                ClosedRightBadge.Visibility = Visibility.Visible;
                if (!_isExpanded && !s.PeekModeEnabled)
                {
                    AnimateIslandSize(ComputeCollapsedPillWidth(), CollapsedPillHeight, 16);
                }
                return;
            }

            ClosedArtHost.Visibility = Visibility.Collapsed;
            ClosedStatusDot.Visibility = Visibility.Visible;
            ClosedStatusDot.Fill = new SolidColorBrush(LanTransferService.Shared.IsRunning
                ? Color.FromRgb(34, 197, 94)
                : Color.FromRgb(56, 189, 248));
            ClosedBannerText.Text = LanTransferService.Shared.IsRunning ? "Boring Notch · 快传在线" : "Boring Notch";
            ClosedRightBadge.Visibility = Visibility.Collapsed;

            if (!_isExpanded && !s.PeekModeEnabled)
            {
                AnimateIslandSize(CollapsedPillWidth, CollapsedPillHeight, 16);
            }
        }

        private void SelectTab(NotchTab tab)
        {
            if (tab != NotchTab.MediaDeck)
            {
                _lastNonDeckTab = tab;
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
                // Matches macOS secondarySystemFill (#28FFFFFF) + crisp pure white active label
                btn.Background = new SolidColorBrush(active ? Color.FromArgb(42, 255, 255, 255) : Colors.Transparent);
                btn.BorderBrush = Brushes.Transparent;
                btn.BorderThickness = new Thickness(0);
                btn.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147));
                btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }

            bool deckActive = tab == NotchTab.MediaDeck;
            MediaDeckBtn.Background = new SolidColorBrush(deckActive ? Color.FromArgb(51, 255, 255, 255) : Colors.Transparent);
            MediaDeckIcon.Stroke = new SolidColorBrush(deckActive ? Color.FromRgb(56, 189, 248) : Color.FromArgb(245, 255, 255, 255));
        }

        // MARK: - Hover & Spring-Loaded Drag-and-Drop (ONLY Shelf / Convert / Transfer, 1:1 macOS)

        private void OnIslandMouseEnter(object sender, MouseEventArgs e)
        {
            _hoverCloseTimer.Stop();
            if (!_isExpanded && SettingsService.Shared.Current.HoverToOpen)
            {
                _hoverOpenTimer.Start();
            }
        }

        private void OnIslandMouseLeave(object sender, MouseEventArgs e)
        {
            _hoverOpenTimer.Stop();
            if (_isExpanded && !_allowKeyboardActivation && !_isDragOverNotch)
            {
                _hoverCloseTimer.Start();
            }
        }

        private void OnIslandMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
        {
            if (!_isExpanded)
            {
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
            }
        }

        private void OnIslandDragOver(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.UnicodeText))
            {
                _isDragOverNotch = true;
                _hoverCloseTimer.Stop();
            }
        }

        private void OnIslandDragLeave(object sender, DragEventArgs e)
        {
            _isDragOverNotch = false;
        }

        private void OnIslandDrop(object sender, DragEventArgs e)
        {
            _isDragOverNotch = false;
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

            btn.BorderBrush = new SolidColorBrush(Color.FromArgb(145, 56, 189, 248));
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

        private void OnCollapseClick(object sender, RoutedEventArgs e) => SetExpanded(false);

        private void OnSettingsClick(object sender, RoutedEventArgs e) => OpenSettingsRequested?.Invoke();
    }
}
