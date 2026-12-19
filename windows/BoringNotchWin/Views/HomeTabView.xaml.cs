using BoringNotchWin.Interop;
using System.Runtime.InteropServices;
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Controls;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;
using Drawing = System.Drawing;
using Path = System.Windows.Shapes.Path;

namespace BoringNotchWin.Views
{
    public partial class HomeTabView : UserControl
    {
        public event Action? CenterRequested;
        public event Action? TransferRequested;
        public event Action? QuickNoteRequested;
        public event Action? RequestKeyboardActivation;
        public event Action? OpenAiQuotaDeckRequested;
        public event Action? CloseNotchRequested;
        public event Action? StartScreenshotRequested;
        public event Action? StartScrollingCaptureRequested;
        public event Action? StartRecordingRequested;
        public event Action<bool>? EditModeChanged;

        private static readonly (string Id, string Label)[] WidgetCatalog =
        {
            ("player", "播放器"),
            ("lyrics", "实时歌词"),
            ("clock", "星空时钟"),
            ("notes", "随手便签"),
            ("pomodoro", "番茄专注"),
            ("aiQuota", "AI 额度"),
            ("launcher", "快捷启动"),
            ("system", "系统监控"),
            ("shortcuts", "快捷动作")
        };

        private static readonly string[] LunarMonths = { "正月", "二月", "三月", "四月", "五月", "六月", "七月", "八月", "九月", "十月", "冬月", "腊月" };
        private static readonly string[] LunarDays =
        {
            "初一", "初二", "初三", "初四", "初五", "初六", "初七", "初八", "初九", "初十",
            "十一", "十二", "十三", "十四", "十五", "十六", "十七", "十八", "十九", "二十",
            "廿一", "廿二", "廿三", "廿四", "廿五", "廿六", "廿七", "廿八", "廿九", "三十"
        };

        private static readonly Dictionary<string, ImageSource?> LauncherIconCache = new(StringComparer.OrdinalIgnoreCase);

        private readonly DispatcherTimer _tickTimer;
        private bool _isEditMode;
        private bool _isSeeking;
        private string _seekTrackKey = "";
        private int _seekRequest;
        private bool _awaitingPosition;
        private int _selectedNotePage;
        private string _lastLayoutSig = "";
        private MusicTrackInfo _lastTrack = new();

        // Live-updated visual refs inside current rendered slots (zero full-rebuild on 1s ticks!)
        private TextBlock? _playerTitleText;
        private TextBlock? _playerArtistText;
        private TextBlock? _cassetteCounterText;
        private Ellipse? _cassetteLedDot;
        private Border? _cassetteBarFill;
        private double _cassetteBarTrackW = 24;
        private Image? _playerAlbumArt;
        private Path? _playerPlaceholderIcon;
        private Path? _playerPlayIcon;
        private SlimSlider? _playerSeekSlider;
        private StackPanel? _playerSourcesPanel;
        private Border? _playerSourcesHost;
        private string _renderedSourcesSig = "";
        private RotateTransform? _reelRotA;
        private RotateTransform? _reelRotB;
        private bool _reelSpinning;

        private TextBlock? _lyricPrevText;
        private TextBlock? _lyricCurrText;
        private TextBlock? _lyricNextText;
        private Button? _lyricToggleBtn;

        private TextBlock? _clockTimeText;
        private TextBlock? _clockDateText;
        private TextBlock? _clockLunarText;

        private TextBlock? _pomoTimeText;
        private TextBlock? _pomoScaleText;
        private TextBlock? _pomoBadgeText;
        private Path? _pomoProgressArc;
        private double _pomoDialSize = 60;
        private Path? _pomoPlayIcon;
        private Ellipse? _pomoStatusDot;
        private Border? _albumCardAmbientOverlay;
        private TextBlock? _sysCpuText;
        private TextBlock? _sysMemText;
        private TextBlock? _sysNetText;
        private long _sysLastRx;
        private long _sysLastTx;
        private long _sysLastMs;
        private ulong? _prevIdleTicks, _prevTotalTicks;
        private TextBlock? _month;
        private DateTime _calendarDate;

        public bool IsEditMode => _isEditMode;

        public HomeTabView()
        {
            InitializeComponent();
            WidgetScroll.SizeChanged += (_, _) => SizeCards();
            WidgetScroll.PreviewMouseWheel += (_, e) =>
            {
                if (WidgetScroll.ScrollableWidth <= 0 || Keyboard.Modifiers != ModifierKeys.None) return;
                WidgetScroll.ScrollToHorizontalOffset(WidgetScroll.HorizontalOffset - e.Delta);
                e.Handled = true;
            };

            _tickTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(1) };
            _tickTimer.Tick += (_, _) => OnSecondTick();

            Loaded += (_, _) =>
            {
                QuickNotesService.Shared.NotesChanged += OnExternalDataChanged;
                TimerService.Shared.StateChanged += OnTimerStateChanged;
                AiQuotaService.Shared.StateChanged += OnExternalDataChanged;
                RebuildSlots(force: true);
                UpdateTrackUi(MusicService.Shared.CurrentTrack);
                _tickTimer.Start();
            };

            Unloaded += (_, _) =>
            {
                _tickTimer.Stop();
                QuickNotesService.Shared.NotesChanged -= OnExternalDataChanged;
                TimerService.Shared.StateChanged -= OnTimerStateChanged;
                AiQuotaService.Shared.StateChanged -= OnExternalDataChanged;
            };
        }

        public void ToggleEditMode()
        {
            _isEditMode = !_isEditMode;
            EditModeChanged?.Invoke(_isEditMode);
            RebuildSlots(force: true);
            UpdateTrackUi(_lastTrack);
        }

        public void ExitEditMode()
        {
            if (!_isEditMode) return;
            _isEditMode = false;
            EditModeChanged?.Invoke(false);
            RebuildSlots(force: true);
            UpdateTrackUi(_lastTrack);
        }

        public void ApplySettings()
        {
            RebuildSlots(force: false);
            UpdateTrackUi(_lastTrack);
        }

        private void OnExternalDataChanged()
        {
            Dispatcher.BeginInvoke(() =>
            {
                if (!IsLoaded) return;
                RebuildSlots(force: true);
                UpdateTrackUi(_lastTrack);
            });
        }

        private void OnTimerStateChanged()
        {
            Dispatcher.BeginInvoke(() =>
            {
                if (!IsLoaded) return;
                UpdatePomodoroLive();
            });
        }

        private void OnSecondTick()
        {
            if (!IsVisible) return;
            UpdateClockLive();
            UpdatePomodoroLive();
            UpdateSystemMonitorLive();
        }

        private string SizePreset => (SettingsService.Shared.Current.NotchExpandedSize ?? "standard").ToLowerInvariant();
        private double SizeScale => SizePreset switch { "large" => 1.15, "extralarge" => 1.32, _ => 1.0 };

        private static LinearGradientBrush MakeGlassBorder(byte topAlpha = 76, byte midAlpha = 14, byte bottomAlpha = 36)
        {
            return new LinearGradientBrush(
                new GradientStopCollection
                {
                    new GradientStop(Color.FromArgb(topAlpha, 255, 255, 255), 0.0),
                    new GradientStop(Color.FromArgb(midAlpha, 255, 255, 255), 0.48),
                    new GradientStop(Color.FromArgb(bottomAlpha, 255, 255, 255), 1.0)
                },
                new Point(0, 0),
                new Point(1, 1));
        }

        private void ClearLiveRefs()
        {
            _playerTitleText = null;
            _playerArtistText = null;
            _cassetteCounterText = null;
            _cassetteLedDot = null;
            _cassetteBarFill = null;
            _playerAlbumArt = null;
            _playerPlaceholderIcon = null;
            _playerPlayIcon = null;
            _playerSeekSlider = null;
            _playerSourcesPanel = null;
            _playerSourcesHost = null;
            _renderedSourcesSig = "";
            _reelRotA = null;
            _reelRotB = null;
            _reelSpinning = false;
            _lyricPrevText = null;
            _lyricCurrText = null;
            _lyricNextText = null;
            _lyricToggleBtn = null;
            _clockTimeText = null;
            _clockDateText = null;
            _clockLunarText = null;
            _pomoTimeText = null;
            _pomoScaleText = null;
            _pomoBadgeText = null;
            _pomoProgressArc = null;
            _pomoPlayIcon = null;
            _pomoStatusDot = null;
            _albumCardAmbientOverlay = null;
            _sysCpuText = null;
            _sysMemText = null;
            _sysNetText = null;
        }

        private void RebuildSlots(bool force)
        {
            var s = SettingsService.Shared.Current;
            var order = WidgetOrder();
            string sig = $"{string.Join(",", order)}|{s.HomePlayerSkin}|{s.HomeClockSkin}|{s.NotchExpandedSize}|{s.NotchSurfaceMaterial}|{_isEditMode}|{s.EnableLyrics}|{s.AiQuotaShowRemaining}|{s.ShowCalendar}|{s.CalendarStartsSunday}|{s.EnableAlbumGlow}";
            if (!force && sig == _lastLayoutSig) return;
            _lastLayoutSig = sig;
            ClearLiveRefs();
            _month = null;
            WidgetRow.Children.Clear();
            for (int i = 0; i < order.Count; i++)
            {
                var host = new Grid { Margin = new Thickness(4, 0, 4, 0) };
                PopulateSlot(host, i, order[i], s.GetExpandedSizeMetrics().CardRadius);
                if (_isEditMode) host.ContextMenu = WidgetMenu(i);
                WidgetRow.Children.Add(host);
            }
            SizeCards();
            UpdateClockLive();
            UpdatePomodoroLive();
        }

        private void SizeCards()
        {
            int count = Math.Clamp(WidgetRow.Children.Count, 1, 3);
            foreach (FrameworkElement card in WidgetRow.Children)
                card.Width = Math.Max(120, Math.Floor(WidgetScroll.ActualWidth / count) - 8);
        }

        private static List<string> WidgetOrder()
        {
            var s = SettingsService.Shared.Current;
            var order = new List<string>();
            foreach (string id in s.HomeWidgets ?? new[] { s.HomeSlot0, s.HomeSlot1, s.HomeSlot2 })
            {
                var key = WidgetCatalog.FirstOrDefault(w => string.Equals(w.Id, id, StringComparison.OrdinalIgnoreCase)).Id;
                if (key != null && !order.Contains(key)) order.Add(key);
            }
            return order.Count > 0 ? order : new() { "player", "lyrics", "clock" };
        }

        private void SaveOrder(List<string> order)
        {
            SettingsService.Shared.Current.HomeWidgets = order.ToArray();
            SettingsService.Shared.Save();
            RebuildSlots(true);
            UpdateTrackUi(_lastTrack);
        }

        private ContextMenu WidgetMenu(int index)
        {
            var order = WidgetOrder();
            var menu = new ContextMenu();
            void Add(string title, Action action)
            {
                var entry = new MenuItem { Header = title };
                entry.Click += (_, _) => { action(); SaveOrder(order); };
                menu.Items.Add(entry);
            }
            if (index > 0) Add("左移", () => (order[index],order[index-1]) = (order[index-1],order[index]));
            if (index+1 < order.Count) Add("右移", () => (order[index],order[index+1]) = (order[index+1],order[index]));
            if (order.Count > 1) Add("隐藏此组件", () => order.RemoveAt(index));
            foreach (var w in WidgetCatalog.Where(w => !order.Contains(w.Id)))
                Add("添加 · " + w.Label, () => order.Insert(index + 1, w.Id));
            Add("恢复默认布局", () => { order.Clear(); order.AddRange(new[] { "player","lyrics","clock" }); });
            return menu;
        }

        private void PopulateSlot(Grid host, int slotIndex, string widgetId, double cardRadius)
        {
            host.Children.Clear();
            UIElement content = widgetId.ToLowerInvariant() switch
            {
                "player" => BuildPlayerCard(cardRadius),
                "lyrics" => BuildFramelessLyricsCard(),
                "clock" => BuildClockCard(cardRadius),
                "notes" => BuildQuickNotesCard(cardRadius),
                "pomodoro" => BuildPomodoroCard(cardRadius),
                "aiquota" => BuildAiQuotaCard(cardRadius),
                "launcher" => BuildFramelessLauncherCard(),
                "system" => BuildSystemMonitorCard(cardRadius),
                "shortcuts" => BuildShortcutsCard(cardRadius),
                _ => BuildClockCard(cardRadius)
            };
            host.Children.Add(content);

            if (_isEditMode)
            {
                host.Children.Add(BuildSlotEditOverlay(slotIndex, widgetId, cardRadius));
            }
        }

        private UIElement BuildSlotEditOverlay(int slotIndex, string currentId, double cardRadius)
        {
            var overlay = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                Background = new SolidColorBrush(Color.FromArgb(165, 8, 10, 14)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(170, 56, 189, 248)),
                BorderThickness = new Thickness(1.2)
            };

            var sp = new StackPanel { VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center, Margin = new Thickness(8) };
            sp.Children.Add(new TextBlock
            {
                Text = $"槽位 {slotIndex + 1} · 右键排序或添加",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252)),
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 0, 0, 6)
            });

            var wrap = new WrapPanel { HorizontalAlignment = HorizontalAlignment.Center };
            foreach (var (id, label) in WidgetCatalog)
            {
                bool active = string.Equals(id, currentId, StringComparison.OrdinalIgnoreCase);
                string capturedId = id;
                var btn = new Button
                {
                    Content = label,
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = 20,
                    Padding = new Thickness(7, 0, 7, 0),
                    Margin = new Thickness(2.5),
                    FontSize = 9.5,
                    FontWeight = active ? FontWeights.Bold : FontWeights.Normal,
                    Background = new SolidColorBrush(active ? Color.FromArgb(195, 56, 189, 248) : Color.FromArgb(26, 255, 255, 255)),
                    Foreground = active ? new SolidColorBrush(Color.FromRgb(6, 12, 18)) : Brushes.White
                };
                btn.Click += (_, _) =>
                {
                    var order = WidgetOrder();
                    int previous = order.IndexOf(capturedId);
                    if (previous >= 0) order[previous] = order[slotIndex];
                    order[slotIndex] = capturedId;
                    SaveOrder(order);
                };
                wrap.Children.Add(btn);
            }
            sp.Children.Add(wrap);
            overlay.Child = sp;
            return overlay;
        }

        // MARK: - 1. Player Card (Retro Cassette & Minimal Album Skins)

        private UIElement BuildPlayerCard(double cardRadius)
        {
            var s = SettingsService.Shared.Current;
            bool isCassette = !string.Equals(s.HomePlayerSkin, "album", StringComparison.OrdinalIgnoreCase);
            return isCassette ? BuildCassettePlayerCard(cardRadius) : BuildMinimalAlbumPlayerCard(cardRadius);
        }

        private Button BuildPlayerSkinToggleButton(bool isCassette)
        {
            var btn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 22,
                Height = 22,
                Background = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)),
                ToolTip = isCassette ? "切换为极简专辑外观" : "切换为复古磁带机外观",
                Content = new TextBlock
                {
                    Text = isCassette ? "◎" : "▤",
                    FontSize = 10,
                    Foreground = Brushes.White,
                    VerticalAlignment = VerticalAlignment.Center,
                    HorizontalAlignment = HorizontalAlignment.Center
                }
            };
            btn.Click += (_, _) =>
            {
                var cur = SettingsService.Shared.Current;
                cur.HomePlayerSkin = isCassette ? "album" : "cassette";
                SettingsService.Shared.Save();
                RebuildSlots(force: true);
                UpdateTrackUi(_lastTrack);
            };
            return btn;
        }

        private UIElement BuildCassettePlayerCard(double cardRadius)
        {
            double sc = SizeScale;
            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(82, 14, 36),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(245, 38, 41, 51),
                    Color.FromArgb(250, 18, 20, 26),
                    45)
            };

            var outer = new Grid { Margin = new Thickness(Math.Round(10 * sc), Math.Round(9 * sc), Math.Round(10 * sc), Math.Round(9 * sc)) };
            outer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            outer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(8) });
            outer.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(Math.Round(56 * sc)) });

            // Left tape deck body
            var leftGrid = new Grid();
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(6) });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            var titleStack = new StackPanel();
            _playerTitleText = new TextBlock
            {
                Text = "等待播放音乐",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(12 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            _playerArtistText = new TextBlock
            {
                Text = "网易云 / QQ音乐 / Edge",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(9.8 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(165, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 1.5, 0, 0)
            };
            titleStack.Children.Add(_playerTitleText);
            titleStack.Children.Add(_playerArtistText);
            Grid.SetRow(titleStack, 0);
            leftGrid.Children.Add(titleStack);

            // Tape window with dual spinning reels + hover prev/next controls
            double reelDia = Math.Round(24 * sc);
            _cassetteBarTrackW = Math.Round(24 * sc);
            var windowBorder = new Border
            {
                CornerRadius = new CornerRadius(9),
                Background = new SolidColorBrush(Color.FromArgb(128, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(26, 255, 255, 255)),
                BorderThickness = new Thickness(0.8)
            };
            var windowGrid = new Grid();

            var reelsRow = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            reelsRow.Children.Add(BuildReel(reelDia, out _reelRotA));
            var tapeBarTrack = new Border
            {
                Width = _cassetteBarTrackW,
                Height = 3.5,
                CornerRadius = new CornerRadius(1.75),
                Background = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)),
                Margin = new Thickness(Math.Round(10 * sc), 0, Math.Round(10 * sc), 0),
                VerticalAlignment = VerticalAlignment.Center,
                ClipToBounds = true
            };
            _cassetteBarFill = new Border
            {
                Width = 0,
                Height = 3.5,
                CornerRadius = new CornerRadius(1.75),
                HorizontalAlignment = HorizontalAlignment.Left,
                Background = new SolidColorBrush(Color.FromRgb(250, 115, 24))
            };
            tapeBarTrack.Child = _cassetteBarFill;
            reelsRow.Children.Add(tapeBarTrack);
            reelsRow.Children.Add(BuildReel(reelDia, out _reelRotB));
            windowGrid.Children.Add(reelsRow);

            var hoverControls = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed
            };
            var prevBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 26,
                Height = 26,
                Margin = new Thickness(0, 0, 10, 0),
                Background = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)),
                ToolTip = "上一首",
                Content = new Path { Data = (Geometry)FindResource("IconPrev"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = 11, Height = 10 }
            };
            prevBtn.Click += async (_, _) => await MusicService.Shared.PreviousTrackAsync();
            var nextBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 26,
                Height = 26,
                Background = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)),
                ToolTip = "下一首",
                Content = new Path { Data = (Geometry)FindResource("IconNext"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = 11, Height = 10 }
            };
            nextBtn.Click += async (_, _) => await MusicService.Shared.NextTrackAsync();
            hoverControls.Children.Add(prevBtn);
            hoverControls.Children.Add(nextBtn);
            windowGrid.Children.Add(hoverControls);

            windowBorder.Child = windowGrid;
            Grid.SetRow(windowBorder, 2);
            leftGrid.Children.Add(windowBorder);
            Grid.SetColumn(leftGrid, 0);
            outer.Children.Add(leftGrid);

            card.MouseEnter += (_, _) => { reelsRow.Opacity = 0.22; hoverControls.Visibility = Visibility.Visible; };
            card.MouseLeave += (_, _) => { reelsRow.Opacity = 1.0; hoverControls.Visibility = Visibility.Collapsed; };

            // Right brushed-metal side deck (LED + Skin button + Mechanical Counter + Orange Play Button)
            var rightGrid = new Grid();
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(5) });
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            rightGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var topRight = new Grid();
            _cassetteLedDot = new Ellipse
            {
                Width = 5.5,
                Height = 5.5,
                Fill = new SolidColorBrush(Color.FromArgb(72, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Center
            };
            topRight.Children.Add(_cassetteLedDot);
            var skinBtn = BuildPlayerSkinToggleButton(isCassette: true);
            skinBtn.HorizontalAlignment = HorizontalAlignment.Right;
            topRight.Children.Add(skinBtn);
            Grid.SetRow(topRight, 0);
            rightGrid.Children.Add(topRight);

            var counterBox = new Border
            {
                CornerRadius = new CornerRadius(5),
                Background = new SolidColorBrush(Color.FromArgb(195, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)),
                BorderThickness = new Thickness(0.7),
                Padding = new Thickness(4, 3, 4, 3)
            };
            _cassetteCounterText = new TextBlock
            {
                Text = "00:00",
                FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                FontSize = Math.Round(9.5 * sc, 1),
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center
            };
            counterBox.Child = _cassetteCounterText;
            Grid.SetRow(counterBox, 2);
            rightGrid.Children.Add(counterBox);

            _playerPlayIcon = new Path
            {
                Data = (Geometry)FindResource("IconPlay"),
                Fill = Brushes.White,
                Stretch = Stretch.Uniform,
                Width = Math.Round(12 * sc),
                Height = Math.Round(12 * sc)
            };
            var hwPlayBtn = new Button
            {
                Style = (Style)FindResource("NotchPillButton"),
                Height = Math.Round(30 * sc),
                HorizontalAlignment = HorizontalAlignment.Stretch,
                Background = new LinearGradientBrush(Color.FromRgb(252, 128, 38), Color.FromRgb(224, 84, 18), 90),
                ToolTip = "播放 / 暂停",
                Content = _playerPlayIcon
            };
            hwPlayBtn.Click += async (_, _) => await MusicService.Shared.TogglePlayPauseAsync();
            Grid.SetRow(hwPlayBtn, 4);
            rightGrid.Children.Add(hwPlayBtn);

            Grid.SetColumn(rightGrid, 2);
            outer.Children.Add(rightGrid);
            card.Child = outer;
            AttachAlbumIgnoreMenu(card);
            return card;
        }

        private static Grid BuildReel(double diameter, out RotateTransform rot)
        {
            rot = new RotateTransform(0);
            var g = new Grid
            {
                Width = diameter,
                Height = diameter,
                RenderTransformOrigin = new Point(0.5, 0.5),
                RenderTransform = rot
            };
            g.Children.Add(new Ellipse
            {
                Fill = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255)),
                Stroke = new SolidColorBrush(Color.FromArgb(65, 255, 255, 255)),
                StrokeThickness = 1.2
            });
            for (int i = 0; i < 3; i++)
            {
                g.Children.Add(new Border
                {
                    Width = 2.2,
                    Height = diameter * 0.56,
                    CornerRadius = new CornerRadius(1),
                    Background = new SolidColorBrush(Color.FromArgb(190, 255, 255, 255)),
                    RenderTransformOrigin = new Point(0.5, 0.5),
                    RenderTransform = new RotateTransform(i * 60)
                });
            }
            g.Children.Add(new Ellipse
            {
                Width = diameter * 0.34,
                Height = diameter * 0.34,
                Fill = new SolidColorBrush(Color.FromArgb(220, 0, 0, 0)),
                Stroke = new SolidColorBrush(Color.FromRgb(250, 115, 24)),
                StrokeThickness = 1
            });
            return g;
        }

        private UIElement BuildMinimalAlbumPlayerCard(double cardRadius)
        {
            double sc = SizeScale;
            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(82, 14, 36),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(240, 26, 30, 40),
                    Color.FromArgb(248, 12, 14, 19),
                    45)
            };

            var cardHost = new Grid();
            _albumCardAmbientOverlay = new Border
            {
                IsHitTestVisible = false,
                Opacity = 0.0
            };
            cardHost.Children.Add(_albumCardAmbientOverlay);

            var root = new Grid { Margin = new Thickness(Math.Round(11 * sc), Math.Round(9 * sc), Math.Round(11 * sc), Math.Round(9 * sc)) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            // Top row: cover + title/artist + skin switch
            double coverSize = Math.Round(52 * sc);
            var topGrid = new Grid();
            topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(coverSize) });
            topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(9) });
            topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            topGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var artBorder = new Border
            {
                Width = coverSize,
                Height = coverSize,
                CornerRadius = new CornerRadius(Math.Round(11 * sc)),
                Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(62, 255, 255, 255)),
                BorderThickness = new Thickness(0.9),
                ClipToBounds = true
            };
            var artInner = new Grid();
            _playerPlaceholderIcon = new Path
            {
                Data = (Geometry)FindResource("IconMusicNote"),
                Stroke = new SolidColorBrush(Color.FromArgb(80, 255, 255, 255)),
                StrokeThickness = 1.8,
                Stretch = Stretch.Uniform,
                Width = Math.Round(20 * sc),
                Height = Math.Round(20 * sc)
            };
            _playerAlbumArt = new Image { Stretch = Stretch.UniformToFill };
            RenderOptions.SetBitmapScalingMode(_playerAlbumArt, BitmapScalingMode.HighQuality);
            artInner.Children.Add(_playerPlaceholderIcon);
            artInner.Children.Add(_playerAlbumArt);
            artBorder.Child = artInner;
            Grid.SetColumn(artBorder, 0);
            topGrid.Children.Add(artBorder);

            var metaStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            _playerTitleText = new TextBlock
            {
                Text = "等待播放音乐",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(12.5 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            _playerArtistText = new TextBlock
            {
                Text = "未在播放",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                Margin = new Thickness(0, 2, 0, 0)
            };
            _playerSourcesPanel = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            _playerSourcesHost = new Border
            {
                Visibility = Visibility.Collapsed,
                CornerRadius = new CornerRadius(8),
                Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                Padding = new Thickness(3, 1, 3, 1),
                Margin = new Thickness(0, 3, 0, 0),
                HorizontalAlignment = HorizontalAlignment.Left,
                Child = _playerSourcesPanel
            };
            metaStack.Children.Add(_playerTitleText);
            metaStack.Children.Add(_playerArtistText);
            metaStack.Children.Add(_playerSourcesHost);
            Grid.SetColumn(metaStack, 2);
            topGrid.Children.Add(metaStack);

            var skinBtn = BuildPlayerSkinToggleButton(isCassette: false);
            skinBtn.VerticalAlignment = VerticalAlignment.Top;
            Grid.SetColumn(skinBtn, 3);
            topGrid.Children.Add(skinBtn);

            Grid.SetRow(topGrid, 0);
            root.Children.Add(topGrid);

            // Middle transport bar
            var transport = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center };
            double skipSz = Math.Round(24 * sc);
            double playSz = Math.Round(30 * sc);
            var prevBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = skipSz,
                Height = skipSz,
                Background = Brushes.Transparent,
                ToolTip = "上一首",
                Content = new Path { Data = (Geometry)FindResource("IconPrev"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = Math.Round(11 * sc), Height = Math.Round(10 * sc) }
            };
            prevBtn.Click += async (_, _) => await MusicService.Shared.PreviousTrackAsync();

            _playerPlayIcon = new Path { Data = (Geometry)FindResource("IconPlay"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = Math.Round(12 * sc), Height = Math.Round(12 * sc) };
            var playBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = playSz,
                Height = playSz,
                Margin = new Thickness(Math.Round(14 * sc), 0, Math.Round(14 * sc), 0),
                Background = new SolidColorBrush(Color.FromArgb(52, 255, 255, 255)),
                ToolTip = "播放 / 暂停",
                Content = _playerPlayIcon
            };
            playBtn.Click += async (_, _) => await MusicService.Shared.TogglePlayPauseAsync();

            var nextBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = skipSz,
                Height = skipSz,
                Background = Brushes.Transparent,
                ToolTip = "下一首",
                Content = new Path { Data = (Geometry)FindResource("IconNext"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = Math.Round(11 * sc), Height = Math.Round(10 * sc) }
            };
            nextBtn.Click += async (_, _) => await MusicService.Shared.NextTrackAsync();

            transport.Children.Add(prevBtn);
            transport.Children.Add(playBtn);
            transport.Children.Add(nextBtn);
            Grid.SetRow(transport, 2);
            root.Children.Add(transport);

            // Bottom SlimSlider
            _playerSeekSlider = new SlimSlider
            {
                Minimum = 0,
                Maximum = 100,
                Value = 0,
                ShowThumb = false,
                Height = 11,
                FillBrush = new SolidColorBrush(Color.FromArgb(238, 255, 255, 255))
            };
            _playerSeekSlider.EditingChanged += editing =>
            {
                _isSeeking = editing;
                if (editing)
                {
                    _seekRequest++;
                    _awaitingPosition = false;
                    var track = MusicService.Shared.CurrentTrack;
                    _seekTrackKey = $"{track.TrackKey}|{track.SourceAppId}";
                }
            };
            _playerSeekSlider.ValueCommitted += async val =>
            {
                var track = MusicService.Shared.CurrentTrack;
                if (!track.HasTrack || _seekTrackKey != $"{track.TrackKey}|{track.SourceAppId}") return;
                int req = _seekRequest;
                _awaitingPosition = true;
                double frac = Math.Clamp(val / _playerSeekSlider.Maximum, 0, 1);
                await MusicService.Shared.SeekFractionAsync(frac);
                if (req != _seekRequest) return;
                _awaitingPosition = false;
                _ = Dispatcher.BeginInvoke(() => UpdateTrackUi(MusicService.Shared.CurrentTrack));
            };
            Grid.SetRow(_playerSeekSlider, 4);
            root.Children.Add(_playerSeekSlider);

            cardHost.Children.Add(root);
            card.Child = cardHost;
            AttachAlbumIgnoreMenu(card);
            return card;
        }

        private static void AttachAlbumIgnoreMenu(FrameworkElement el)
        {
            el.ContextMenu = new ContextMenu();
            el.ContextMenuOpening += (_, e) =>
            {
                var track = MusicService.Shared.CurrentTrack;
                if (!track.HasTrack || el.ContextMenu == null) { e.Handled = true; return; }
                el.ContextMenu.Items.Clear();
                string appName = string.IsNullOrWhiteSpace(track.SourceApp) ? track.SourceAppId : track.SourceApp;
                var item = new MenuItem { Header = $"忽略「{appName}」（不再在灵动岛显示）" };
                string id = track.SourceAppId;
                string name = appName;
                item.Click += async (_, _) => await MusicService.Shared.IgnoreMediaAppAsync(id, name);
                el.ContextMenu.Items.Add(item);
            };
        }

        // MARK: - 2. Frameless 3-Line Lyrics Card (Zero Outer Box — Floats Directly Over Glass!)

        private UIElement BuildFramelessLyricsCard()
        {
            double sc = SizeScale;
            var root = new Grid { Margin = new Thickness(4, 4, 4, 4), Background = Brushes.Transparent };
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var linesStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            _lyricPrevText = new TextBlock
            {
                Text = "",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10.5 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(95, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 0, 0, Math.Round(4 * sc))
            };
            _lyricCurrText = new TextBlock
            {
                Text = "播放音乐后自动同步歌词",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(13.5 * sc, 1),
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White,
                TextWrapping = TextWrapping.Wrap,
                MaxHeight = Math.Round(42 * sc),
                TextTrimming = TextTrimming.CharacterEllipsis,
                TextAlignment = TextAlignment.Center
            };
            _lyricNextText = new TextBlock
            {
                Text = "",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10.5 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(120, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, Math.Round(4 * sc), 0, 0)
            };
            linesStack.Children.Add(_lyricPrevText);
            linesStack.Children.Add(_lyricCurrText);
            linesStack.Children.Add(_lyricNextText);
            Grid.SetRow(linesStack, 0);
            root.Children.Add(linesStack);

            var tools = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                HorizontalAlignment = HorizontalAlignment.Center,
                Opacity = 0.65
            };
            var minusBtn = new Button { Content = "-0.5", Style = (Style)FindResource("NotchSegmentButton"), Height = 18, Padding = new Thickness(5, 0, 5, 0), FontSize = 9, Foreground = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)), ToolTip = "歌词提前 0.5 秒" };
            minusBtn.Click += (_, _) => { SettingsService.Shared.Current.LyricsOffsetSeconds -= 0.5; SettingsService.Shared.Save(); UpdateTrackUi(_lastTrack); };

            bool enabled = SettingsService.Shared.Current.EnableLyrics;
            _lyricToggleBtn = new Button
            {
                Content = "词",
                Style = (Style)FindResource("NotchSegmentButton"),
                Height = 19,
                Padding = new Thickness(7, 0, 7, 0),
                Margin = new Thickness(3, 0, 3, 0),
                FontSize = 9.5,
                FontWeight = FontWeights.SemiBold,
                Background = new SolidColorBrush(enabled ? Color.FromArgb(46, 56, 189, 248) : Color.FromArgb(22, 255, 255, 255)),
                Foreground = new SolidColorBrush(enabled ? Color.FromRgb(125, 211, 252) : Color.FromArgb(150, 255, 255, 255)),
                ToolTip = "开启 / 关闭实时歌词"
            };
            _lyricToggleBtn.Click += (_, _) => { SettingsService.Shared.Current.EnableLyrics = !SettingsService.Shared.Current.EnableLyrics; SettingsService.Shared.Save(); RebuildSlots(force: true); UpdateTrackUi(_lastTrack); };

            var plusBtn = new Button { Content = "+0.5", Style = (Style)FindResource("NotchSegmentButton"), Height = 18, Padding = new Thickness(5, 0, 5, 0), FontSize = 9, Foreground = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)), ToolTip = "歌词延后 0.5 秒" };
            plusBtn.Click += (_, _) => { SettingsService.Shared.Current.LyricsOffsetSeconds += 0.5; SettingsService.Shared.Save(); UpdateTrackUi(_lastTrack); };

            tools.Children.Add(minusBtn);
            tools.Children.Add(_lyricToggleBtn);
            tools.Children.Add(plusBtn);
            Grid.SetRow(tools, 1);
            root.Children.Add(tools);

            root.MouseEnter += (_, _) => tools.Opacity = 1.0;
            root.MouseLeave += (_, _) => tools.Opacity = 0.65;
            return root;
        }

        // MARK: - 3. Clock Card (Saturn Starfield & Daylight Sky Skins + Responsive Right Orb)

        private UIElement BuildClockCard(double cardRadius)
        {
            double sc = SizeScale;
            bool isSaturn = !string.Equals(SettingsService.Shared.Current.HomeClockSkin, "sky", StringComparison.OrdinalIgnoreCase);
            bool isDay = DateTime.Now.Hour >= 6 && DateTime.Now.Hour < 18;

            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 34),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Cursor = Cursors.Hand,
                ToolTip = "点击切换「星空土星 / 晴朗天空」外观",
                Background = isSaturn
                    ? new LinearGradientBrush(Color.FromRgb(15, 16, 40), Color.FromRgb(8, 10, 24), 45)
                    : (isDay
                        ? new LinearGradientBrush(Color.FromRgb(56, 138, 224), Color.FromRgb(118, 164, 198), 45)
                        : new LinearGradientBrush(Color.FromRgb(20, 36, 86), Color.FromRgb(10, 16, 40), 45))
            };

            var root = new Grid();

            // Responsive trailing-anchored Saturn / Sun-Moon decoration
            if (isSaturn)
            {
                var orb = new Grid
                {
                    Width = Math.Round(80 * sc),
                    Height = Math.Round(80 * sc),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, Math.Round(8 * sc), Math.Round(4 * sc), 0),
                    IsHitTestVisible = false
                };
                orb.Children.Add(new Ellipse
                {
                    Fill = new RadialGradientBrush(Color.FromArgb(72, 252, 210, 138), Colors.Transparent)
                });
                orb.Children.Add(new Ellipse
                {
                    Width = Math.Round(78 * sc),
                    Height = Math.Round(21 * sc),
                    Stroke = new SolidColorBrush(Color.FromArgb(195, 250, 200, 108)),
                    StrokeThickness = 2.2,
                    RenderTransformOrigin = new Point(0.5, 0.5),
                    RenderTransform = new RotateTransform(-20)
                });
                orb.Children.Add(new Ellipse
                {
                    Width = Math.Round(36 * sc),
                    Height = Math.Round(36 * sc),
                    Fill = new RadialGradientBrush(Color.FromRgb(252, 214, 148), Color.FromRgb(118, 72, 46))
                    {
                        GradientOrigin = new Point(0.3, 0.3)
                    }
                });
                root.Children.Add(orb);
            }
            else
            {
                double orbD = Math.Round(68 * sc);
                root.Children.Add(new Ellipse
                {
                    Width = orbD,
                    Height = orbD,
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Top,
                    Margin = new Thickness(0, 8, 8, 0),
                    IsHitTestVisible = false,
                    Fill = new RadialGradientBrush(
                        isDay ? Color.FromRgb(255, 238, 168) : Color.FromArgb(215, 224, 236, 255),
                        Colors.Transparent)
                });
            }

            var content = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            content.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            content.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var top = new Grid();
            _clockDateText = new TextBlock
            {
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10.5 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromArgb(228, 255, 255, 255))
            };
            _clockLunarText = new TextBlock
            {
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(9.8 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(182, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Right
            };
            top.Children.Add(_clockDateText);
            top.Children.Add(_clockLunarText);
            Grid.SetRow(top, 0);
            content.Children.Add(top);

            _clockTimeText = new TextBlock
            {
                Text = DateTime.Now.ToString("HH:mm"),
                FontFamily = new FontFamily("Segoe UI Variable Display, Segoe UI"),
                FontSize = Math.Round(36 * sc, 1),
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White
            };
            Grid.SetRow(_clockTimeText, 2);
            content.Children.Add(_clockTimeText);

            var sub = new TextBlock
            {
                Text = isSaturn ? "✦ 星辰模式" : (isDay ? "☀ 晴朗白昼" : "☾ 静谧夜空"),
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(9.5 * sc, 1),
                Foreground = new SolidColorBrush(isSaturn ? Color.FromRgb(250, 200, 108) : Color.FromArgb(195, 255, 255, 255))
            };
            Grid.SetRow(sub, 3);
            content.Children.Add(sub);

            if (SettingsService.Shared.Current.ShowCalendar)
            {
                _month = new TextBlock { FontFamily = new FontFamily("Consolas"), FontSize = 11,
                    Foreground = Brushes.White, TextAlignment = TextAlignment.Center };
                var combined = new StackPanel();
                combined.Children.Add(content);
                combined.Children.Add(_month);
                root.Children.Add(new Viewbox { Child = combined, StretchDirection = StretchDirection.DownOnly });
                _calendarDate = default;
            }
            else root.Children.Add(content);
            card.Child = root;
            card.MouseLeftButtonUp += (_, _) =>
            {
                var cur = SettingsService.Shared.Current;
                cur.HomeClockSkin = isSaturn ? "sky" : "saturn";
                SettingsService.Shared.Save();
                RebuildSlots(force: true);
            };
            return card;
        }

        private void UpdateClockLive()
        {
            if (_month != null && _calendarDate != DateTime.Today)
            {
                _calendarDate = DateTime.Today;
                bool sun = SettingsService.Shared.Current.CalendarStartsSunday;
                var first = new DateTime(_calendarDate.Year, _calendarDate.Month, 1);
                int offset = ((int)first.DayOfWeek + (sun ? 0 : 6)) % 7;
                string text = sun ? "Su Mo Tu We Th Fr Sa" : "Mo Tu We Th Fr Sa Su";
                text += "\n" + new string(' ', offset * 3);
                for (int day = 1; day <= DateTime.DaysInMonth(first.Year, first.Month); day++)
                    text += $"{day,2}" + ((offset + day) % 7 == 0 ? "\n" : " ");
                _month.Text = text.TrimEnd();
            }
            if (_clockTimeText == null) return;
            var now = DateTime.Now;
            bool showSec = SettingsService.Shared.Current.ShowClockSeconds;
            _clockTimeText.Text = showSec ? now.ToString("HH:mm:ss") : now.ToString("HH:mm");
            if (_clockDateText != null)
            {
                string[] weekdays = { "周日", "周一", "周二", "周三", "周四", "周五", "周六" };
                _clockDateText.Text = $"{now.Month}月{now.Day}日 {weekdays[(int)now.DayOfWeek]}";
            }
            if (_clockLunarText != null)
            {
                _clockLunarText.Text = FormatLunarDate(now);
            }
        }

        private static string FormatLunarDate(DateTime dt)
        {
            try
            {
                var cal = new ChineseLunisolarCalendar();
                int year = cal.GetYear(dt);
                int month = cal.GetMonth(dt);
                int leap = cal.GetLeapMonth(year);
                bool isLeap = leap > 0 && month == leap;
                if (leap > 0 && month >= leap) month--;
                int day = cal.GetDayOfMonth(dt);
                string m = (month >= 1 && month <= 12) ? LunarMonths[month - 1] : "";
                string d = (day >= 1 && day <= 30) ? LunarDays[day - 1] : "";
                return (isLeap ? "闰" : "") + m + d;
            }
            catch
            {
                return "";
            }
        }

        // MARK: - 4. Multi-Page Quick Notes Card (1:1 Pagination Dots, Bottom Copy/Done)

        private UIElement BuildQuickNotesCard(double cardRadius)
        {
            double sc = SizeScale;
            var activeNotes = QuickNotesService.Shared.GetSortedNotes().Where(n => !n.IsCompleted).Take(4).ToList();
            int clamped = activeNotes.Count == 0 ? 0 : Math.Clamp(_selectedNotePage, 0, activeNotes.Count - 1);
            _selectedNotePage = clamped;

            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 34),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(242, 36, 31, 23),
                    Color.FromArgb(245, 20, 18, 15),
                    45)
            };

            var mainCols = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            mainCols.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            mainCols.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var leftGrid = new Grid();
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(6) });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(6) });
            leftGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            // Header
            var hdr = new Grid();
            var titleStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            titleStack.Children.Add(new Path
            {
                Data = (Geometry)FindResource("IconPencil"),
                Stroke = new SolidColorBrush(Color.FromRgb(252, 194, 76)),
                StrokeThickness = 1.8,
                Stretch = Stretch.Uniform,
                Width = 10,
                Height = 10,
                Margin = new Thickness(0, 0, 5, 0)
            });
            titleStack.Children.Add(new TextBlock
            {
                Text = "随手便签",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White
            });
            if (activeNotes.Count > 0)
            {
                titleStack.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(7),
                    Background = new SolidColorBrush(Color.FromArgb(42, 252, 194, 76)),
                    Padding = new Thickness(5, 0.5, 5, 0.5),
                    Margin = new Thickness(5, 0, 0, 0),
                    Child = new TextBlock
                    {
                        Text = activeNotes.Count.ToString(CultureInfo.InvariantCulture),
                        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                        FontSize = 9.5,
                        FontWeight = FontWeights.Bold,
                        Foreground = new SolidColorBrush(Color.FromRgb(252, 194, 76))
                    }
                });
            }
            hdr.Children.Add(titleStack);

            var allBtn = new Button
            {
                Content = "全部",
                Style = (Style)FindResource("NotchSegmentButton"),
                Height = 18,
                Padding = new Thickness(4, 0, 4, 0),
                FontSize = 9.5,
                Foreground = new SolidColorBrush(Color.FromArgb(150, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Right
            };
            allBtn.Click += (_, _) => QuickNoteRequested?.Invoke();
            hdr.Children.Add(allBtn);
            Grid.SetRow(hdr, 0);
            leftGrid.Children.Add(hdr);

            // Inline input composer
            var inputBorder = new Border
            {
                CornerRadius = new CornerRadius(8),
                Background = new SolidColorBrush(Color.FromArgb(100, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(32, 255, 255, 255)),
                BorderThickness = new Thickness(0.9),
                Padding = new Thickness(7, 3, 7, 3)
            };
            var inputGrid = new Grid();
            var placeholder = new TextBlock
            {
                Text = "随手记… 回车保存",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(115, 255, 255, 255)),
                VerticalAlignment = VerticalAlignment.Center,
                IsHitTestVisible = false
            };
            var tb = new TextBox
            {
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Foreground = Brushes.White,
                CaretBrush = Brushes.White,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(10.5 * sc, 1),
                VerticalAlignment = VerticalAlignment.Center
            };
            tb.PreviewMouseLeftButtonDown += (_, _) => RequestKeyboardActivation?.Invoke();
            tb.GotFocus += (_, _) =>
            {
                RequestKeyboardActivation?.Invoke();
                inputBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(190, 252, 194, 76));
            };
            tb.LostFocus += (_, _) => inputBorder.BorderBrush = new SolidColorBrush(Color.FromArgb(32, 255, 255, 255));
            tb.TextChanged += (_, _) => placeholder.Visibility = string.IsNullOrEmpty(tb.Text) ? Visibility.Visible : Visibility.Collapsed;
            tb.KeyDown += (_, e) =>
            {
                if (e.Key == Key.Enter)
                {
                    e.Handled = true;
                    string txt = tb.Text.Trim();
                    if (!string.IsNullOrEmpty(txt))
                    {
                        _selectedNotePage = 0;
                        QuickNotesService.Shared.AddNote(txt);
                    }
                }
            };
            inputGrid.Children.Add(placeholder);
            inputGrid.Children.Add(tb);
            inputBorder.Child = inputGrid;
            Grid.SetRow(inputBorder, 2);
            leftGrid.Children.Add(inputBorder);

            // Focused note body + bottom Copy/Done bar
            if (activeNotes.Count == 0)
            {
                var emptyTxt = new TextBlock
                {
                    Text = "支持中文输入，回车即存 · 随时速记待办与灵感",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = Math.Round(9.8 * sc, 1),
                    Foreground = new SolidColorBrush(Color.FromArgb(110, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetRow(emptyTxt, 4);
                leftGrid.Children.Add(emptyTxt);
            }
            else
            {
                var note = activeNotes[clamped];
                string noteId = note.Id;
                string noteText = note.Text;
                var bodyGrid = new Grid();
                bodyGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
                bodyGrid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

                var noteBlock = new TextBlock
                {
                    Text = "○  " + noteText,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = Math.Round(10.8 * sc, 1),
                    Foreground = new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    Cursor = Cursors.Hand,
                    ToolTip = "点击复制便签"
                };
                noteBlock.MouseLeftButtonUp += (_, _) =>
                {
                    try { Clipboard.SetText(noteText); OperationFeedback.Post("已复制便签内容"); } catch { }
                };
                Grid.SetRow(noteBlock, 0);
                bodyGrid.Children.Add(noteBlock);

                var actRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 4, 0, 0) };
                var copyBtn = new Button
                {
                    Content = "复制",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = Math.Round(19 * sc),
                    Padding = new Thickness(7, 0, 7, 0),
                    FontSize = Math.Round(9.2 * sc, 1),
                    Margin = new Thickness(0, 0, 6, 0),
                    Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                    Foreground = new SolidColorBrush(Color.FromArgb(195, 255, 255, 255))
                };
                copyBtn.Click += (_, _) =>
                {
                    try { Clipboard.SetText(noteText); OperationFeedback.Post("已复制便签内容"); } catch { }
                };
                var doneBtn = new Button
                {
                    Content = "完成",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = Math.Round(19 * sc),
                    Padding = new Thickness(7, 0, 7, 0),
                    FontSize = Math.Round(9.2 * sc, 1),
                    Background = new SolidColorBrush(Color.FromArgb(40, 252, 194, 76)),
                    Foreground = new SolidColorBrush(Color.FromRgb(252, 194, 76))
                };
                doneBtn.Click += (_, _) => QuickNotesService.Shared.ToggleCompleted(noteId);

                actRow.Children.Add(copyBtn);
                actRow.Children.Add(doneBtn);
                Grid.SetRow(actRow, 1);
                bodyGrid.Children.Add(actRow);

                Grid.SetRow(bodyGrid, 4);
                leftGrid.Children.Add(bodyGrid);
            }

            Grid.SetColumn(leftGrid, 0);
            mainCols.Children.Add(leftGrid);

            // Exact 1:1 pagination dots — ONLY shown when >= 2 active notes exist!
            if (activeNotes.Count >= 2)
            {
                var dotsStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                for (int i = 0; i < activeNotes.Count; i++)
                {
                    int idx = i;
                    bool sel = idx == clamped;
                    var dot = new Ellipse
                    {
                        Width = sel ? 7 : 5,
                        Height = sel ? 7 : 5,
                        Margin = new Thickness(0, 3, 0, 3),
                        Fill = new SolidColorBrush(sel ? Color.FromRgb(252, 194, 76) : Color.FromArgb(62, 255, 255, 255)),
                        Cursor = Cursors.Hand,
                        ToolTip = $"第 {idx + 1} 条便签"
                    };
                    dot.MouseLeftButtonUp += (_, _) => { _selectedNotePage = idx; RebuildSlots(force: true); };
                    dotsStack.Children.Add(dot);
                }
                var dotsPill = new Border
                {
                    CornerRadius = new CornerRadius(7),
                    Background = new SolidColorBrush(Color.FromArgb(84, 0, 0, 0)),
                    Padding = new Thickness(4, 5, 4, 5),
                    Margin = new Thickness(6, 0, 0, 0),
                    VerticalAlignment = VerticalAlignment.Center,
                    Child = dotsStack
                };
                Grid.SetColumn(dotsPill, 1);
                mainCols.Children.Add(dotsPill);
            }

            card.Child = mainCols;
            return card;
        }

        // MARK: - 5. Mechanical Tomato Pomodoro Card (Top-Aligned Header + Synced Timer + Responsive Dial)

        private UIElement BuildPomodoroCard(double cardRadius)
        {
            double sc = SizeScale;
            var tomatoRed = Color.FromRgb(242, 82, 46);
            var tomatoDeep = Color.FromRgb(184, 41, 26);
            var stemGreen = Color.FromRgb(71, 199, 112);

            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = new LinearGradientBrush(
                    new GradientStopCollection
                    {
                        new GradientStop(Color.FromArgb(92, tomatoRed.R, tomatoRed.G, tomatoRed.B), 0.0),
                        new GradientStop(Color.FromArgb(16, 255, 255, 255), 0.5),
                        new GradientStop(Color.FromArgb(46, tomatoRed.R, tomatoRed.G, tomatoRed.B), 1.0)
                    },
                    new Point(0, 0),
                    new Point(1, 1)),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(245, 38, 23, 20),
                    Color.FromArgb(248, 18, 15, 18),
                    45)
            };

            var root = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            // Top-aligned header
            var hdr = new Grid();
            var leftHdr = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            _pomoStatusDot = new Ellipse { Width = 5.5, Height = 5.5, Fill = new SolidColorBrush(stemGreen), Margin = new Thickness(0, 0, 5, 0) };
            leftHdr.Children.Add(_pomoStatusDot);
            leftHdr.Children.Add(new TextBlock
            {
                Text = "番茄专注",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White
            });
            hdr.Children.Add(leftHdr);

            _pomoBadgeText = new TextBlock
            {
                Text = "25m",
                FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                FontSize = 9.5,
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(Color.FromRgb(255, 158, 112))
            };
            var presetBtn = new Button
            {
                Style = (Style)FindResource("NotchPillButton"),
                Height = 18,
                Padding = new Thickness(6, 0, 6, 0),
                Background = new SolidColorBrush(Color.FromArgb(56, tomatoRed.R, tomatoRed.G, tomatoRed.B)),
                HorizontalAlignment = HorizontalAlignment.Right,
                ToolTip = "与计时器最后所选时长自动同步 · 点击快捷切换 25m / 5m",
                Content = _pomoBadgeText
            };
            presetBtn.Click += (_, _) =>
            {
                double next = Math.Abs(TimerService.Shared.CountdownTotalSeconds - 1500) < 10 ? 300 : 1500;
                TimerService.Shared.SelectPreset(next, autoStart: false);
                UpdatePomodoroLive();
            };
            hdr.Children.Add(presetBtn);
            Grid.SetRow(hdr, 0);
            root.Children.Add(hdr);

            // Responsive mechanical tomato dial
            _pomoDialSize = SizePreset switch { "large" => 76, "extralarge" => 94, _ => 60 };
            double d = _pomoDialSize;
            var dialHost = new Grid { Width = d, Height = d + 6, HorizontalAlignment = HorizontalAlignment.Center, Cursor = Cursors.Hand };
            dialHost.MouseLeftButtonUp += (_, _) => TogglePomodoro();

            dialHost.Children.Add(new Border
            {
                Width = Math.Round(10 * sc),
                Height = 4,
                CornerRadius = new CornerRadius(2),
                Background = new SolidColorBrush(stemGreen),
                VerticalAlignment = VerticalAlignment.Top,
                HorizontalAlignment = HorizontalAlignment.Center
            });

            var bodyGrid = new Grid { Width = d, Height = d, VerticalAlignment = VerticalAlignment.Bottom };
            bodyGrid.Children.Add(new Ellipse
            {
                Fill = new LinearGradientBrush(tomatoRed, tomatoDeep, 90)
            });

            var ringCanvas = new Canvas { Width = d, Height = d };
            var track = new Ellipse { Width = d - 4, Height = d - 4, Stroke = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)), StrokeThickness = 2.5 };
            Canvas.SetLeft(track, 2);
            Canvas.SetTop(track, 2);
            ringCanvas.Children.Add(track);
            _pomoProgressArc = new Path
            {
                Stroke = new SolidColorBrush(Color.FromArgb(232, 255, 255, 255)),
                StrokeThickness = 2.5,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round
            };
            ringCanvas.Children.Add(_pomoProgressArc);
            bodyGrid.Children.Add(ringCanvas);

            var centerStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
            _pomoScaleText = new TextBlock
            {
                Text = "20 · 25 · 30",
                FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                FontSize = SizePreset switch { "large" => 7.5, "extralarge" => 8.5, _ => 6.5 },
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(Color.FromArgb(175, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Center
            };
            _pomoTimeText = new TextBlock
            {
                Text = "25:00",
                FontFamily = new FontFamily("Segoe UI Variable Display, Segoe UI"),
                FontSize = SizePreset switch { "large" => 16.5, "extralarge" => 20, _ => 13.5 },
                FontWeight = FontWeights.ExtraBold,
                Foreground = Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center
            };
            centerStack.Children.Add(_pomoScaleText);
            centerStack.Children.Add(_pomoTimeText);
            bodyGrid.Children.Add(centerStack);

            dialHost.Children.Add(bodyGrid);
            Grid.SetRow(dialHost, 2);
            root.Children.Add(dialHost);

            // Bottom reset + play/pause controls
            var ctrlRow = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center };
            var resetBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 22,
                Height = 22,
                Margin = new Thickness(0, 0, 10, 0),
                Background = Brushes.Transparent,
                ToolTip = "重置当前计时时长",
                Content = new Path { Data = (Geometry)FindResource("IconRefresh"), Stroke = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)), StrokeThickness = 1.8, Stretch = Stretch.Uniform, Width = 10, Height = 10 }
            };
            resetBtn.Click += (_, _) => { TimerService.Shared.ResetCountdown(); UpdatePomodoroLive(); };

            _pomoPlayIcon = new Path { Data = (Geometry)FindResource("IconPlay"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = 9.5, Height = 9.5 };
            var playBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 22,
                Height = 22,
                Background = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)),
                ToolTip = "开始 / 暂停计时",
                Content = _pomoPlayIcon
            };
            playBtn.Click += (_, _) => TogglePomodoro();

            ctrlRow.Children.Add(resetBtn);
            ctrlRow.Children.Add(playBtn);
            Grid.SetRow(ctrlRow, 4);
            root.Children.Add(ctrlRow);

            card.Child = root;
            return card;
        }

        private void TogglePomodoro()
        {
            var svc = TimerService.Shared;
            if (svc.IsCountdownCompleted) svc.ResetCountdown();
            svc.ActiveMode = LingYuTimerMode.Countdown;
            svc.ToggleCountdown();
            UpdatePomodoroLive();
        }

        private void UpdatePomodoroLive()
        {
            if (_pomoTimeText == null) return;
            var svc = TimerService.Shared;
            var now = DateTimeOffset.UtcNow;
            double total = Math.Max(1, svc.CountdownTotalSeconds);
            double rem = svc.GetCountdownRemainingSeconds(now);
            double prog = Math.Clamp(1.0 - svc.GetCountdownProgress(now), 0.01, 0.9999);
            bool running = svc.IsCountdownRunning;
            bool done = svc.IsCountdownCompleted;

            int totalSec = Math.Max(1, (int)Math.Round(total));
            if (_pomoBadgeText != null)
            {
                _pomoBadgeText.Text = totalSec >= 60 && totalSec % 60 == 0 ? $"{totalSec / 60}m" : (totalSec < 60 ? $"{totalSec}s" : $"{totalSec / 60}m{totalSec % 60}s");
            }
            if (_pomoScaleText != null)
            {
                int mins = Math.Max(1, (int)Math.Round(total / 60.0));
                _pomoScaleText.Text = mins >= 10 ? $"{Math.Max(1, mins - 5)} · {mins} · {mins + 5}" : $"{Math.Max(1, mins - 1)} · {mins} · {mins + 1}";
            }
            _pomoTimeText.Text = done ? "完成" : TimerService.FormatCountdown(rem);
            if (_pomoProgressArc != null)
            {
                double half = _pomoDialSize / 2.0;
                _pomoProgressArc.Data = CalculatorTabView.BuildArcGeometry(half, half, half - 2, 0, prog);
            }
            if (_pomoPlayIcon != null)
            {
                _pomoPlayIcon.Data = (Geometry)FindResource(running ? "IconPause" : "IconPlay");
            }
            if (_pomoStatusDot != null)
            {
                _pomoStatusDot.Fill = new SolidColorBrush(done ? Color.FromRgb(239, 68, 68) : (running ? Color.FromRgb(242, 82, 46) : Color.FromRgb(71, 199, 112)));
            }
        }

        // MARK: - 6. AI Quota Quick Rings Card

        private UIElement BuildAiQuotaCard(double cardRadius)
        {
            double sc = SizeScale;
            var s = SettingsService.Shared.Current;
            var items = AiQuotaService.Shared.GetVisibleSnapshots().Take(3).ToList();
            double todayCost = AiQuotaService.Shared.BillingSummary?.Today.CostUsd ?? 0;

            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 36),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Cursor = Cursors.Hand,
                Background = new LinearGradientBrush(
                    Color.FromArgb(242, 20, 33, 48),
                    Color.FromArgb(245, 15, 20, 31),
                    45)
            };
            card.MouseLeftButtonUp += (_, _) => OpenAiQuotaDeckRequested?.Invoke();

            var root = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            var hdr = new Grid();
            var leftHdr = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            leftHdr.Children.Add(new TextBlock { Text = "✦ ", Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248)), FontSize = 11 });
            leftHdr.Children.Add(new TextBlock
            {
                Text = "AI 额度",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White
            });
            hdr.Children.Add(leftHdr);

            var rightHdr = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
            rightHdr.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(8),
                Background = new SolidColorBrush(Color.FromArgb(36, 56, 189, 248)),
                Padding = new Thickness(6, 1.5, 6, 1.5),
                Margin = new Thickness(0, 0, 5, 0),
                Child = new TextBlock
                {
                    Text = $"今日 {AiQuotaService.Shared.FormatBillingCost(todayCost)}",
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = Math.Round(9.5 * sc, 1),
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252))
                }
            });
            var refBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 19,
                Height = 19,
                Background = Brushes.Transparent,
                ToolTip = "立即刷新 AI 额度",
                Content = new Path { Data = (Geometry)FindResource("IconRefresh"), Stroke = new SolidColorBrush(Color.FromArgb(185, 255, 255, 255)), StrokeThickness = 1.8, Stretch = Stretch.Uniform, Width = 9.5, Height = 9.5 }
            };
            refBtn.Click += (_, ev) => { ev.Handled = true; _ = AiQuotaService.Shared.RefreshNowAsync(force: true); };
            rightHdr.Children.Add(refBtn);
            hdr.Children.Add(rightHdr);
            Grid.SetRow(hdr, 0);
            root.Children.Add(hdr);

            if (items.Count == 0)
            {
                var empty = new TextBlock
                {
                    Text = "点击配置 AI 账号\n支持 Antigravity / Codex / Claude 多账号监控",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = Math.Round(10 * sc, 1),
                    Foreground = new SolidColorBrush(Color.FromArgb(150, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetRow(empty, 1);
                root.Children.Add(empty);
            }
            else
            {
                double ringSz = SizePreset switch { "large" => 48, "extralarge" => 58, _ => 40 };
                double half = ringSz / 2.0;
                var row = new UniformGrid { Columns = items.Count, VerticalAlignment = VerticalAlignment.Center };
                foreach (var it in items)
                {
                    Color col = it.PrimaryRemainingPercent <= 15 ? Color.FromRgb(245, 76, 76)
                        : (it.PrimaryRemainingPercent <= 35 ? Color.FromRgb(250, 166, 36) : AiQuotaService.GetBrandColor(it.ProviderId));
                    var cell = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center };
                    var rg = new Grid { Width = ringSz, Height = ringSz };
                    var canvas = new Canvas { Width = ringSz, Height = ringSz };
                    var trk = new Ellipse { Width = ringSz - 4, Height = ringSz - 4, Stroke = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)), StrokeThickness = 3.2 };
                    Canvas.SetLeft(trk, 2);
                    Canvas.SetTop(trk, 2);
                    canvas.Children.Add(trk);
                    if (it.PrimaryRemainingPercent > 0.5)
                    {
                        canvas.Children.Add(new Path
                        {
                            Stroke = new SolidColorBrush(col),
                            StrokeThickness = 3.2,
                            StrokeStartLineCap = PenLineCap.Round,
                            StrokeEndLineCap = PenLineCap.Round,
                            Data = CalculatorTabView.BuildArcGeometry(half, half, half - 2, 0, Math.Clamp(it.PrimaryRemainingPercent / 100.0, 0.02, 0.9999))
                        });
                    }
                    rg.Children.Add(canvas);
                    var icon = AiQuotaService.BuildProviderIconElement(it.ProviderId, AiQuotaService.GetBrandColor(it.ProviderId), Math.Round(12 * sc, 1));
                    icon.HorizontalAlignment = HorizontalAlignment.Center;
                    icon.VerticalAlignment = VerticalAlignment.Center;
                    rg.Children.Add(icon);
                    cell.Children.Add(rg);
                    cell.Children.Add(new TextBlock
                    {
                        Text = it.FormatCenterText(s.AiQuotaShowRemaining),
                        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                        FontSize = Math.Round(10 * sc, 1),
                        FontWeight = FontWeights.Bold,
                        Foreground = Brushes.White,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        Margin = new Thickness(0, 3, 0, 0)
                    });
                    cell.Children.Add(new TextBlock
                    {
                        Text = it.CardTitle,
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = Math.Round(8.8 * sc, 1),
                        Foreground = new SolidColorBrush(Color.FromArgb(145, 255, 255, 255)),
                        HorizontalAlignment = HorizontalAlignment.Center,
                        TextTrimming = TextTrimming.CharacterEllipsis
                    });
                    row.Children.Add(cell);
                }
                Grid.SetRow(row, 1);
                root.Children.Add(row);
            }

            card.Child = root;
            return card;
        }

        // MARK: - 7. Frameless 2x3 Quick App Launcher Card

        private static List<string> ResolveLauncherAppPaths()
        {
            var saved = SettingsService.Shared.Current.HomeLauncherAppPaths;
            var valid = (saved ?? new List<string>()).Where(File.Exists).Take(6).ToList();
            if (valid.Count > 0) return valid;

            string pf = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles);
            string pf86 = Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86);
            string local = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
            string win = Environment.GetFolderPath(Environment.SpecialFolder.Windows);

            string[] candidates =
            {
                System.IO.Path.Combine(pf, "Google", "Chrome", "Application", "chrome.exe"),
                System.IO.Path.Combine(pf86, "Microsoft", "Edge", "Application", "msedge.exe"),
                System.IO.Path.Combine(pf, "Tencent", "WeChat", "WeChat.exe"),
                System.IO.Path.Combine(pf, "Tencent", "Weixin", "Weixin.exe"),
                System.IO.Path.Combine(pf86, "Netease", "CloudMusic", "cloudmusic.exe"),
                System.IO.Path.Combine(local, "Programs", "Microsoft VS Code", "Code.exe"),
                System.IO.Path.Combine(local, "Programs", "cursor", "Cursor.exe"),
                System.IO.Path.Combine(win, "explorer.exe"),
                System.IO.Path.Combine(win, "System32", "notepad.exe"),
                System.IO.Path.Combine(win, "System32", "calc.exe"),
                System.IO.Path.Combine(win, "System32", "cmd.exe")
            };

            var found = new List<string>();
            foreach (var p in candidates)
            {
                if (File.Exists(p))
                {
                    found.Add(p);
                    if (found.Count >= 6) break;
                }
            }
            return found;
        }

        private static ImageSource? GetCachedExeIcon(string path)
        {
            if (LauncherIconCache.TryGetValue(path, out var cached)) return cached;
            try
            {
                using var ico = Drawing.Icon.ExtractAssociatedIcon(path);
                if (ico != null)
                {
                    var src = Imaging.CreateBitmapSourceFromHIcon(ico.Handle, Int32Rect.Empty, BitmapSizeOptions.FromWidthAndHeight(64, 64));
                    src.Freeze();
                    LauncherIconCache[path] = src;
                    return src;
                }
            }
            catch { }
            LauncherIconCache[path] = null;
            return null;
        }

        private UIElement BuildFramelessLauncherCard()
        {
            double iconSz = SizePreset switch { "large" => 44, "extralarge" => 52, _ => 38 };
            var paths = ResolveLauncherAppPaths();
            var grid = new UniformGrid
            {
                Columns = 3,
                Rows = 2,
                Margin = new Thickness(4),
                VerticalAlignment = VerticalAlignment.Center
            };

            foreach (var path in paths)
            {
                string capturedPath = path;
                string name = System.IO.Path.GetFileNameWithoutExtension(path);
                var imgSrc = GetCachedExeIcon(path);

                var btn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = iconSz + 6,
                    Height = iconSz + 6,
                    Background = Brushes.Transparent,
                    Margin = new Thickness(3),
                    ToolTip = $"启动 {name}（右键可替换应用）"
                };

                if (imgSrc != null)
                {
                    var img = new Image { Source = imgSrc, Width = iconSz, Height = iconSz, Stretch = Stretch.Uniform };
                    RenderOptions.SetBitmapScalingMode(img, BitmapScalingMode.HighQuality);
                    btn.Content = img;
                }
                else
                {
                    btn.Content = new TextBlock { Text = name.Length > 0 ? name[..1].ToUpperInvariant() : "?", FontSize = 14, FontWeight = FontWeights.Bold, Foreground = Brushes.White };
                }

                btn.Click += (_, _) =>
                {
                    try { Process.Start(new ProcessStartInfo(capturedPath) { UseShellExecute = true }); } catch { }
                    CloseNotchRequested?.Invoke();
                };

                var menu = new ContextMenu();
                var replaceItem = new MenuItem { Header = "替换此位置的应用…" };
                replaceItem.Click += (_, _) =>
                {
                    var dlg = new OpenFileDialog { Title = "选择快捷启动应用", Filter = "应用程序 (*.exe)|*.exe|所有文件 (*.*)|*.*" };
                    if (dlg.ShowDialog() == true && File.Exists(dlg.FileName))
                    {
                        var list = ResolveLauncherAppPaths();
                        int idx = list.FindIndex(x => string.Equals(x, capturedPath, StringComparison.OrdinalIgnoreCase));
                        if (idx >= 0) list[idx] = dlg.FileName;
                        else list.Add(dlg.FileName);
                        SettingsService.Shared.Current.HomeLauncherAppPaths = list.Take(6).ToList();
                        SettingsService.Shared.Save();
                        RebuildSlots(force: true);
                    }
                };
                var resetItem = new MenuItem { Header = "恢复默认应用列表" };
                resetItem.Click += (_, _) =>
                {
                    SettingsService.Shared.Current.HomeLauncherAppPaths = new List<string>();
                    SettingsService.Shared.Save();
                    RebuildSlots(force: true);
                };
                menu.Items.Add(replaceItem);
                menu.Items.Add(resetItem);
                btn.ContextMenu = menu;

                grid.Children.Add(btn);
            }

            return grid;
        }

        // MARK: - 8. System Monitor Card (CPU / Memory / Horizontal NetSpeed, 1:1 macOS)

        private UIElement BuildSystemMonitorCard(double cardRadius)
        {
            double sc = SizeScale;
            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 34),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(242, 18, 28, 36),
                    Color.FromArgb(246, 11, 15, 22),
                    45)
            };

            var root = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            var hdr = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            hdr.Children.Add(new Ellipse { Width = 5.5, Height = 5.5, Fill = new SolidColorBrush(Color.FromRgb(56, 189, 248)), Margin = new Thickness(0, 0, 5, 0) });
            hdr.Children.Add(new TextBlock
            {
                Text = "系统状态",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White
            });
            Grid.SetRow(hdr, 0);
            root.Children.Add(hdr);

            var metrics = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            _sysCpuText = new TextBlock { Text = "CPU   --%", FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = Math.Round(12 * sc, 1), FontWeight = FontWeights.Bold, Foreground = new SolidColorBrush(Color.FromRgb(251, 191, 36)), Margin = new Thickness(0, 2, 0, 4) };
            _sysMemText = new TextBlock { Text = "MEM   -- MB", FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = Math.Round(11.5 * sc, 1), FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromRgb(192, 132, 252)), Margin = new Thickness(0, 0, 0, 4) };
            _sysNetText = new TextBlock { Text = "↑0B  ↓0B", FontFamily = new FontFamily("Cascadia Mono, Consolas"), FontSize = Math.Round(11 * sc, 1), FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252)) };
            metrics.Children.Add(_sysCpuText);
            metrics.Children.Add(_sysMemText);
            metrics.Children.Add(_sysNetText);
            Grid.SetRow(metrics, 1);
            root.Children.Add(metrics);

            card.Child = root;
            UpdateSystemMonitorLive();
            return card;
        }

        private double SampleNormalizedSystemCpuPercent()
        {
            if (!Win32Native.GetSystemTimes(out var idleFt, out var kernelFt, out var userFt))
                return 0;

            ulong idle = idleFt.ToUInt64();
            ulong total = kernelFt.ToUInt64() + userFt.ToUInt64();
            double pct = 0;
            if (_prevIdleTicks.HasValue && _prevTotalTicks.HasValue && total > _prevTotalTicks.Value)
            {
                ulong dTotal = total - _prevTotalTicks.Value;
                ulong dIdle = idle >= _prevIdleTicks.Value ? (idle - _prevIdleTicks.Value) : 0;
                if (dTotal > 0 && dTotal >= dIdle)
                {
                    pct = (double)(dTotal - dIdle) / dTotal * 100.0;
                }
            }
            _prevIdleTicks = idle;
            _prevTotalTicks = total;
            return Math.Clamp(pct, 0, 100);
        }

        private static double SampleSystemMemoryPercent()
        {
            var ms = new Win32Native.MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf<Win32Native.MEMORYSTATUSEX>() };
            return Win32Native.GlobalMemoryStatusEx(ref ms) ? ms.dwMemoryLoad : 0;
        }
        private void UpdateSystemMonitorLive()
        {
            if (_sysCpuText == null) return;
            long nowMs = Environment.TickCount64;
            _sysCpuText.Text = $"CPU   {SampleNormalizedSystemCpuPercent():0.0}%";
            if (_sysMemText != null) _sysMemText.Text = $"MEM   {SampleSystemMemoryPercent():0}%";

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
                if (_sysLastMs > 0 && nowMs > _sysLastMs && rx >= _sysLastRx && tx >= _sysLastTx && _sysNetText != null)
                {
                    double dt = (nowMs - _sysLastMs) / 1000.0;
                    double rxBps = (rx - _sysLastRx) / dt;
                    double txBps = (tx - _sysLastTx) / dt;
                    static string Fmt(double b) => b < 1024 ? $"{Math.Round(b):0}B" : (b < 1048576 ? $"{b / 1024.0:0.0}K" : $"{b / 1048576.0:0.1}M");
                    _sysNetText.Text = $"↑{Fmt(txBps)}  ↓{Fmt(rxBps)}";
                }
                _sysLastRx = rx;
                _sysLastTx = tx;
                _sysLastMs = nowMs;
            }
            catch { }
        }

        // MARK: - 9. Quick Shortcuts Card (1:1 macOS)

        private UIElement BuildShortcutsCard(double cardRadius)
        {
            double sc = SizeScale;
            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 34),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(242, 24, 24, 34),
                    Color.FromArgb(246, 14, 14, 20),
                    45)
            };

            var grid = new UniformGrid { Columns = 2, Rows = 2, Margin = new Thickness(Math.Round(9 * sc)) };

            Button MakeAction(string label, Color tint, Action onClick)
            {
                var b = new Button
                {
                    Content = label,
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = double.NaN,
                    Margin = new Thickness(3),
                    FontSize = Math.Round(10.5 * sc, 1),
                    FontWeight = FontWeights.SemiBold,
                    Background = new SolidColorBrush(Color.FromArgb(40, tint.R, tint.G, tint.B)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(95, tint.R, tint.G, tint.B)),
                    BorderThickness = new Thickness(0.8),
                    Foreground = Brushes.White
                };
                b.Click += (_, _) => onClick();
                return b;
            }

            var options = new (string Id, string Title, Color Color, Action Run)[] {
                ("shot","框选截屏", Color.FromRgb(56,189,248), () => StartScreenshotRequested?.Invoke()),
                ("scroll","滚动长截", Color.FromRgb(34,197,94), () => StartScrollingCaptureRequested?.Invoke()),
                ("record","一键录屏", Color.FromRgb(239,68,68), () => StartRecordingRequested?.Invoke()),
                ("note","随手速记", Color.FromRgb(252,194,76), () => QuickNoteRequested?.Invoke()),
                ("center","窗口居中", Color.FromRgb(129,140,248), () => CenterRequested?.Invoke()),
                ("transfer","文件快传", Color.FromRgb(45,212,191), () => TransferRequested?.Invoke())
            };
            var actions = (SettingsService.Shared.Current.HomeQuickActions ?? Array.Empty<string>())
                .Where(id => options.Any(x => x.Id == id)).Concat(options.Select(x => x.Id))
                .Distinct().Take(4).ToArray();
            foreach (string id in actions)
            {
                var active = options.First(x => x.Id == id);
                var button = MakeAction(active.Title,active.Color,active.Run);
                button.ToolTip = "右键更换快捷操作";
                var menu = new ContextMenu();
                foreach (var choice in options)
                {
                    var entry = new MenuItem { Header = choice.Title, IsChecked = id == choice.Id };
                    entry.Click += (_, _) =>
                    {
                        int slot = Array.IndexOf(actions,id);
                        int other = Array.IndexOf(actions,choice.Id);
                        if (other >= 0) actions[other] = id;
                        actions[slot] = choice.Id;
                        SettingsService.Shared.Current.HomeQuickActions = actions;
                        SettingsService.Shared.Save();
                        RebuildSlots(true);
                        UpdateTrackUi(_lastTrack);
                    };
                    menu.Items.Add(entry);
                }
                button.ContextMenu = menu;
                grid.Children.Add(button);
            }

            card.Child = grid;
            return card;
        }

        // MARK: - Live Music & Lyrics Updates

        public void UpdateTrackUi(MusicTrackInfo track)
        {
            _lastTrack = track;
            var s = SettingsService.Shared.Current;

            if (!track.HasTrack)
            {
                if (_playerTitleText != null) _playerTitleText.Text = "等待播放音乐";
                if (_playerArtistText != null) _playerArtistText.Text = "网易云 / QQ音乐 / Edge";
                if (_playerAlbumArt != null) _playerAlbumArt.Source = null;
                if (_playerPlaceholderIcon != null) _playerPlaceholderIcon.Visibility = Visibility.Visible;
                if (_playerPlayIcon != null) _playerPlayIcon.Data = (Geometry)FindResource("IconPlay");
                if (_cassetteCounterText != null) _cassetteCounterText.Text = "00:00";
                if (_cassetteLedDot != null) _cassetteLedDot.Fill = new SolidColorBrush(Color.FromArgb(72, 255, 255, 255));
                if (_cassetteBarFill != null) _cassetteBarFill.Width = 0;
                if (_playerSeekSlider != null && !_isSeeking) _playerSeekSlider.Value = 0;
                if (_lyricPrevText != null) _lyricPrevText.Text = "";
                if (_lyricCurrText != null) _lyricCurrText.Text = "播放音乐后自动同步歌词";
                if (_lyricNextText != null) _lyricNextText.Text = "";
                SetCassetteReelSpin(false);
                UpdateMediaSourceSwitcher(track);
                return;
            }

            if (_playerTitleText != null) _playerTitleText.Text = track.Title;
            if (_playerArtistText != null) _playerArtistText.Text = string.IsNullOrWhiteSpace(track.Artist) ? track.SourceApp : track.Artist;

            var art = track.AlbumArt ?? track.AppIcon;
            if (_playerAlbumArt != null)
            {
                _playerAlbumArt.Source = art;
                _playerAlbumArt.Effect = s.EnableAlbumGlow && art != null
                    ? new System.Windows.Media.Effects.DropShadowEffect { Color = track.AccentColor, ShadowDepth = 0, BlurRadius = 14, Opacity = 0.55 } : null;
            }
            if (_playerPlaceholderIcon != null) _playerPlaceholderIcon.Visibility = art != null ? Visibility.Collapsed : Visibility.Visible;
            if (_albumCardAmbientOverlay != null)
            {
                if (s.PlayerColorTinting && track.HasTrack)
                {
                    var c = track.AccentColor;
                    _albumCardAmbientOverlay.Background = new RadialGradientBrush(
                        Color.FromArgb(92, c.R, c.G, c.B),
                        Colors.Transparent)
                    {
                        Center = new Point(0.22, 0.28),
                        GradientOrigin = new Point(0.22, 0.28),
                        RadiusX = 0.85,
                        RadiusY = 0.85
                    };
                    _albumCardAmbientOverlay.Opacity = track.IsPlaying ? 0.92 : 0.45;
                }
                else
                {
                    _albumCardAmbientOverlay.Opacity = 0.0;
                }
            }
            if (_playerPlayIcon != null) _playerPlayIcon.Data = (Geometry)FindResource(track.IsPlaying ? "IconPause" : "IconPlay");

            int elSec = Math.Max(0, (int)Math.Floor(track.PositionSeconds));
            if (_cassetteCounterText != null) _cassetteCounterText.Text = $"{elSec / 60:00}:{elSec % 60:00}";
            if (_cassetteLedDot != null)
            {
                _cassetteLedDot.Fill = new SolidColorBrush(track.IsPlaying ? Color.FromRgb(250, 115, 24) : Color.FromArgb(72, 255, 255, 255));
            }
            double frac = track.DurationSeconds > 1 ? Math.Clamp(track.PositionSeconds / track.DurationSeconds, 0, 1) : (track.PlayerFraction ?? 0);
            if (_cassetteBarFill != null) _cassetteBarFill.Width = _cassetteBarTrackW * frac;
            if (_playerSeekSlider != null && !_isSeeking && !_awaitingPosition)
            {
                _playerSeekSlider.Value = frac * _playerSeekSlider.Maximum;
                _playerSeekSlider.FillBrush = s.SliderColorMode switch
                {
                    SliderColorMode.White => new SolidColorBrush(Color.FromArgb(242, 255, 255, 255)),
                    _ => new SolidColorBrush(track.AccentColor)
                };
            }

            SetCassetteReelSpin(track.IsPlaying && IsVisible);
            UpdateMediaSourceSwitcher(track);

            if (_lyricCurrText != null)
            {
                if (!s.EnableLyrics)
                {
                    if (_lyricPrevText != null) _lyricPrevText.Text = "";
                    _lyricCurrText.Text = track.Title;
                    if (_lyricNextText != null) _lyricNextText.Text = track.Artist;
                }
                else
                {
                    var (prev, curr, next) = LyricsService.Shared.GetThreeLineLyricState(track.PositionSeconds);
                    if (_lyricPrevText != null) _lyricPrevText.Text = prev;
                    _lyricCurrText.Text = string.IsNullOrWhiteSpace(curr) ? track.Title : curr;
                    if (_lyricNextText != null) _lyricNextText.Text = string.IsNullOrWhiteSpace(next) ? (string.IsNullOrWhiteSpace(curr) ? track.Artist : "") : next;
                }
            }
        }

        private void SetCassetteReelSpin(bool active)
        {
            if (_reelRotA == null || _reelRotB == null) return;
            if (active == _reelSpinning) return;
            _reelSpinning = active;
            if (active)
            {
                var animA = new DoubleAnimation(0, 360, TimeSpan.FromSeconds(4.2)) { RepeatBehavior = RepeatBehavior.Forever };
                var animB = new DoubleAnimation(0, 360, TimeSpan.FromSeconds(4.2)) { RepeatBehavior = RepeatBehavior.Forever };
                _reelRotA.BeginAnimation(RotateTransform.AngleProperty, animA);
                _reelRotB.BeginAnimation(RotateTransform.AngleProperty, animB);
            }
            else
            {
                _reelRotA.BeginAnimation(RotateTransform.AngleProperty, null);
                _reelRotB.BeginAnimation(RotateTransform.AngleProperty, null);
            }
        }

        private void UpdateMediaSourceSwitcher(MusicTrackInfo track)
        {
            if (_playerSourcesHost == null || _playerSourcesPanel == null) return;
            var sources = track.AvailableSources;
            if (sources == null || sources.Count < 2)
            {
                if (_playerSourcesHost.Visibility != Visibility.Collapsed)
                {
                    _playerSourcesHost.Visibility = Visibility.Collapsed;
                    _playerSourcesPanel.Children.Clear();
                    _renderedSourcesSig = "";
                }
                return;
            }

            string sig = string.Join("|", sources.Select(x => $"{x.Id}:{x.IsSelected}:{x.IsPlaying}"));
            if (sig == _renderedSourcesSig) return;
            _renderedSourcesSig = sig;

            _playerSourcesPanel.Children.Clear();
            foreach (var src in sources.Take(4))
            {
                string cid = src.Id;
                var btn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 17,
                    Height = 17,
                    Margin = new Thickness(1.5, 0, 1.5, 0),
                    Background = new SolidColorBrush(src.IsSelected ? Color.FromArgb(65, 56, 189, 248) : Color.FromArgb(20, 255, 255, 255)),
                    ToolTip = $"{src.SourceApp}（点击切换）",
                    Content = src.AppIcon != null
                        ? (UIElement)new Image { Source = src.AppIcon, Width = 11, Height = 11, Stretch = Stretch.Uniform }
                        : new TextBlock { Text = string.IsNullOrEmpty(src.SourceApp) ? "♪" : src.SourceApp[..1], FontSize = 8.5, Foreground = Brushes.White }
                };
                btn.Click += async (_, _) => await MusicService.Shared.SelectSourceAsync(cid);
                _playerSourcesPanel.Children.Add(btn);
            }
            _playerSourcesHost.Visibility = Visibility.Visible;
        }
    }
}
