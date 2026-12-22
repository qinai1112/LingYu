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
    }
}
