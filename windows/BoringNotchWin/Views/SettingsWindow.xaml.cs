using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;

namespace BoringNotchWin.Views
{
    public partial class SettingsWindow : Window
    {
        private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;

        [DllImport("dwmapi.dll", PreserveSig = true)]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        private static readonly (string Name, string Hex)[] AccentPresets =
        {
            ("青蓝", "#FF38BDF8"),
            ("苹果蓝", "#FF007AFF"),
            ("紫罗兰", "#FFAF52DE"),
            ("玫粉", "#FFFF2D55"),
            ("珊瑚红", "#FFFF453A"),
            ("活力橙", "#FFFF9500"),
            ("翡翠绿", "#FF30D158"),
            ("石墨灰", "#FF8E8E93")
        };

        private bool _isLoading = true;
        private string _activeSection = "General";
        private (string Verifier, string State)? _claudeOAuthSession;

        public event Action? QuitAppRequested;

        private void ArrangeNavigation()
        {
            var metrics=NavigationList.Children.OfType<Button>().First(b=>b.Content is string label && label.Contains("诊断"));
            NavigationList.Children.Clear();
            var list=new List<(TextBlock title,List<(Button button,string words)> rows)>();
            void Group(string label)
            {
                var title=new TextBlock{Text=label,FontSize=10.5,Foreground=Brushes.DarkGray,Margin=new Thickness(9,10,0,5)};
                NavigationList.Children.Add(title);list.Add((title,new()));
            }
            void Add(Button button,string words)
            {
                NavigationList.Children.Add(button);list[^1].rows.Add((button,words));
            }
            void Open(string text,string words,Action launch)
            {
                var b=new Button{Content=text+" ↗",Style=(Style)FindResource("NotchSidebarButton")};
                b.Click+=(_,_)=>launch();Add(b,text+" "+words);
            }
            Group("灵动岛");
            Add(NavGeneral,"通用 常规 启动 悬停 自动 开机 托盘");
            Add(NavAppearance,"外观 样式 颜色 动画 位置 显示器 尺寸 大号 超大 液态玻璃 材质 三胶囊 悬浮胶囊 微状态 磁带 土星");
            Open("顶部功能","排序 默认 隐藏 标签 页签",()=>IslandPreferences.Edit(this));
            Add(NavShortcuts,"快捷键 热键");
            Group("媒体与文件");
            Add(NavMedia,"音乐 媒体 歌词 播放器 网易云");
            Add(NavCapture,"截图 截屏 录屏 截录 捕捉 录制");
            Open("智能素材库","恢复 删除 收藏 文字 OCR 对比 查重 标签",LibraryWindow.Open);
            Add(NavShelf,"暂存架 文件 快传 局域网");
            Add(NavClipboard,"剪贴板 剪切板 历史");
            Open("下载与操作链","下载中心 文件 操作链",()=>WorkspaceWindow.Open(0));
            Group("工具与设备");
            Add(NavKvm,"KVM 跨机 键鼠 设备 延迟 备注 剪贴板");
            Add(NavCalendar,"日历 日期 月历");Add(NavTranslation,"翻译 划词");
            Add(NavInputSource,"输入法 切换 输入源 HUD");
            Group("AI 与系统");
            Add(NavAiQuota,"AI 额度 Token HUD 模型 悬浮");
            Add(NavLiveActivity,"实时动态 Agent 监控 CI");
            Open("Agent 收件箱","历史 消息 完成",InboxWindow.Open);
            Add(metrics,"性能 诊断 内存 CPU 清理缓存 采样");
            Add(NavAbout,"版本 关于 更新");
            SettingsSearch.TextChanged+=(_,_)=>{
                string q=SettingsSearch.Text.Trim();
                foreach(var group in list)
                {
                    bool show=false;
                    foreach(var row in group.rows)
                    {
                        bool hit=(group.title.Text+" "+row.words).Contains(q,StringComparison.OrdinalIgnoreCase);
                        row.button.Visibility=hit?Visibility.Visible:Visibility.Collapsed;show|=hit;
                    }
                    group.title.Visibility=show?Visibility.Visible:Visibility.Collapsed;
                }
            };
        }

        private void OnOpenPerformance(object sender, RoutedEventArgs e) => WorkspaceWindow.Open(2);

        public SettingsWindow()
        {
            InitializeComponent();
            SourceInitialized += OnSourceInitialized;

            ArrangeNavigation();
            var diagnostics=new System.Windows.Threading.DispatcherTimer{Interval=TimeSpan.FromSeconds(2)};
            diagnostics.Tick+=(_,_)=>KvmDiagnostics.Text=KvmService.Shared.Diagnostics;
            SectionKvm.IsVisibleChanged+=(_,_)=>diagnostics.IsEnabled=SectionKvm.IsVisible;
            Closed+=(_,_)=>diagnostics.Stop();
            PopulateHotkeyCombos();
            LoadFromSettings();
            SelectSection("General");

            ScreenshotService.Shared.ItemsChanged += OnStatsSourceChanged;
            ScreenshotService.Shared.PinnedChanged += OnStatsSourceChanged;
            ClipboardService.Shared.EntriesChanged += OnStatsSourceChanged;
            KvmService.Shared.StateChanged += OnKvmStateChanged;
            UpdateCheckerService.Shared.StateChanged += OnUpdateStateChanged;
            Closed += (_, _) =>
            {
                ScreenshotService.Shared.ItemsChanged -= OnStatsSourceChanged;
                ScreenshotService.Shared.PinnedChanged -= OnStatsSourceChanged;
                ClipboardService.Shared.EntriesChanged -= OnStatsSourceChanged;
                KvmService.Shared.StateChanged -= OnKvmStateChanged;
                UpdateCheckerService.Shared.StateChanged -= OnUpdateStateChanged;
            };
        }

        private void OnStatsSourceChanged() => Dispatcher.BeginInvoke(() =>
        {
            if (!IsLoaded) return;
            RefreshStats();
        });
        private void OnKvmStateChanged() => Dispatcher.BeginInvoke(() =>
        {
            if (!IsLoaded) return;
            if (string.Equals(_activeSection, "Kvm", StringComparison.OrdinalIgnoreCase))
            {
                RefreshKvmSection();
            }
        });
        private void OnUpdateStateChanged() => Dispatcher.BeginInvoke(() =>
        {
            if (!IsLoaded) return;
            RefreshUpdateStatusUi();
        });

        private void OnSourceInitialized(object? sender, EventArgs e)
        {
            try
            {
                var hwnd = new WindowInteropHelper(this).Handle;
                if (hwnd != IntPtr.Zero)
                {
                    int useDark = 1;
                    DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref useDark, sizeof(int));
                }
            }
            catch { }
        }

        private void PopulateHotkeyCombos()
        {
            _isLoading = true;
            foreach (string item in GlobalHotkeyService.ToggleNotchPresets) HotkeyToggleCombo.Items.Add(item);
            foreach (string item in GlobalHotkeyService.ScreenshotPresets) HotkeyScreenshotCombo.Items.Add(item);
            foreach (string item in GlobalHotkeyService.ScrollingScreenshotPresets) HotkeyScrollingScreenshotCombo.Items.Add(item);
            foreach (string item in GlobalHotkeyService.TranslatePresets) HotkeyTranslateCombo.Items.Add(item);
            foreach (string item in GlobalHotkeyService.CenterWindowPresets) HotkeyCenterWindowCombo.Items.Add(item);
            foreach (string item in GlobalHotkeyService.PinWindowPresets) HotkeyPinWindowCombo.Items.Add(item);
            _isLoading = false;
        }

        private Dictionary<string, (Button Nav, StackPanel Panel)> Sections =>
            new Dictionary<string, (Button Nav, StackPanel Panel)>(StringComparer.OrdinalIgnoreCase)
            {
                ["General"] = (NavGeneral, SectionGeneral),
                ["Appearance"] = (NavAppearance, SectionAppearance),
                ["Media"] = (NavMedia, SectionMedia),
                ["Calendar"] = (NavCalendar, SectionCalendar),
                ["Shelf"] = (NavShelf, SectionShelf),
                ["Capture"] = (NavCapture, SectionCapture),
                ["Translation"] = (NavTranslation, SectionTranslation),
                ["Clipboard"] = (NavClipboard, SectionClipboard),
                ["Kvm"] = (NavKvm, SectionKvm),
                ["InputSource"] = (NavInputSource, SectionInputSource),
                ["AiQuota"] = (NavAiQuota, SectionAiQuota),
                ["LiveActivity"] = (NavLiveActivity, SectionLiveActivity),
                ["Shortcuts"] = (NavShortcuts, SectionShortcuts),
                ["About"] = (NavAbout, SectionAbout)
            };

        public void SelectSection(string? sectionKey)
        {
            string key = string.IsNullOrWhiteSpace(sectionKey) ? "General" : sectionKey;
            var sections = Sections;

            if (!sections.ContainsKey(key)) key = "General";
            _activeSection = key;

            var accentBrush = ResolveAccentBrush();
            StackPanel? activePanel = null;
            foreach (var (k, pair) in sections)
            {
                bool active = string.Equals(k, key, StringComparison.OrdinalIgnoreCase);
                pair.Panel.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
                if (active) activePanel = pair.Panel;
                pair.Nav.Background = active ? new SolidColorBrush(Color.FromArgb(46, accentBrush.Color.R, accentBrush.Color.G, accentBrush.Color.B)) : Brushes.Transparent;
                pair.Nav.Foreground = active ? Brushes.White : new SolidColorBrush(Color.FromArgb(184, 255, 255, 255));
                pair.Nav.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }

            if (activePanel != null && IsLoaded)
            {
                if (activePanel.RenderTransform is not TranslateTransform tt)
                {
                    tt = new TranslateTransform();
                    activePanel.RenderTransform = tt;
                }
                var ease = new System.Windows.Media.Animation.CubicEase { EasingMode = System.Windows.Media.Animation.EasingMode.EaseOut };
                var dur = TimeSpan.FromMilliseconds(160);
                activePanel.BeginAnimation(OpacityProperty, new System.Windows.Media.Animation.DoubleAnimation(0.0, 1.0, dur) { EasingFunction = ease });
                tt.BeginAnimation(TranslateTransform.YProperty, new System.Windows.Media.Animation.DoubleAnimation(5.0, 0.0, dur) { EasingFunction = ease });
            }

            DetailScroll.ScrollToTop();
            RefreshStats();
            if (string.Equals(key, "Kvm", StringComparison.OrdinalIgnoreCase))
            {
                KvmService.Shared.RefreshPeersNow();
                RefreshKvmSection();
            }
            else if (string.Equals(key, "InputSource", StringComparison.OrdinalIgnoreCase))
            {
                RefreshInputSourceSection();
            }
            else if (string.Equals(key, "Media", StringComparison.OrdinalIgnoreCase))
            {
                RefreshIgnoredMediaAppsSection();
            }
            else if (string.Equals(key, "AiQuota", StringComparison.OrdinalIgnoreCase))
            {
                RefreshAiQuotaSection();
            }
            else if (string.Equals(key, "LiveActivity", StringComparison.OrdinalIgnoreCase))
            {
                RefreshLiveActivitySection();
            }
        }

        private static SolidColorBrush ResolveAccentBrush()
        {
            try
            {
                if (ColorConverter.ConvertFromString(SettingsService.Shared.Current.AccentColorHex) is Color c)
                    return new SolidColorBrush(c);
            }
            catch { }
            return new SolidColorBrush(Color.FromRgb(56, 189, 248));
        }

        private void LoadFromSettings()
        {
            _isLoading = true;
            try
            {
                var s = SettingsService.Shared.Current;

                // General
                StartWithWindowsToggle.IsChecked = s.StartWithWindows;
                DockCombo.SelectedIndex = Math.Clamp((int)s.DockPosition, 0, 2);
                DisplayFollowModeCombo.SelectedIndex = Math.Clamp((int)s.DisplayFollowMode, 0, 2);
                PopulateMonitorChoices(s.LockedMonitorDeviceName);
                LockedMonitorRow.Visibility = s.DisplayFollowMode == MultiDisplayMode.LockSpecific ? Visibility.Visible : Visibility.Collapsed;
                PeekModeToggle.IsChecked = s.PeekModeEnabled;
                SelectComboByTag(ClosedHeightCombo, s.ClosedNotchHeight.ToString(CultureInfo.InvariantCulture), fallbackIndex: 1);
                HoverToOpenToggle.IsChecked = s.HoverToOpen;
                SelectHoverDelay(s.HoverDelaySeconds);
                RememberLastTabToggle.IsChecked = s.RememberLastTab;
                SmartPageToggle.IsChecked = s.SmartResultPage;
                AutoHideFullscreenToggle.IsChecked = s.AutoHideInFullscreen;
                HideFromCaptureToggle.IsChecked = s.HideFromScreenRecording;

                // Appearance
                BuildAccentSwatches(s.AccentColorHex ?? "#FF38BDF8");
                SelectComboByTag(NotchExpandedSizeCombo, s.NotchExpandedSize ?? "standard", fallbackIndex: 0);
                SelectComboByTag(NotchSurfaceMaterialCombo, s.NotchSurfaceMaterial ?? "smoked", fallbackIndex: 1);
                SelectComboByTag(ClosedCenterStyleCombo, s.ClosedNotchCenterStyle ?? "floatingCapsule", fallbackIndex: 0);
                SelectComboByTag(ClosedLyricsModeCombo, s.ClosedLyricsDisplayMode ?? "detached", fallbackIndex: 0);
                SelectComboByTag(ClosedMicroLeftCombo, s.ClosedNotchLeftMicroWidget ?? "aiTodayTokens", fallbackIndex: 0);
                SelectComboByTag(ClosedMicroRightCombo, s.ClosedNotchRightMicroWidget ?? "aiTodayCost", fallbackIndex: 0);
                ClosedRightCapIndepToggle.IsChecked = s.ClosedNotchRightCapsuleIndependent;
                ClosedRightCapIndepGroup.Visibility = s.ClosedNotchRightCapsuleIndependent ? Visibility.Visible : Visibility.Collapsed;
                SelectComboByTag(ClosedRightCapLeftCombo, s.ClosedNotchRightCapsuleLeftWidget ?? "aiTodayTokens", fallbackIndex: 0);
                SelectComboByTag(ClosedRightCapRightCombo, s.ClosedNotchRightCapsuleRightWidget ?? "aiTodayCost", fallbackIndex: 0);
                SelectComboByTag(HomePlayerSkinCombo, s.HomePlayerSkin ?? "cassette", fallbackIndex: 0);
                SelectComboByTag(HomeClockSkinCombo, s.HomeClockSkin ?? "saturn", fallbackIndex: 0);
                ShowSettingsIconToggle.IsChecked = s.ShowSettingsIconInNotch;
                EnableAlbumGlowToggle.IsChecked = s.EnableAlbumGlow;
                PlayerColorTintingToggle.IsChecked = s.PlayerColorTinting;
                SliderColorModeCombo.SelectedIndex = Math.Clamp((int)s.SliderColorMode, 0, 2);
                EnableWindowShadowToggle.IsChecked = s.EnableWindowShadow;

                // Media & Lyrics
                EnableLyricsToggle.IsChecked = s.EnableLyrics;
                ShowClosedLyricsToggle.IsChecked = s.ShowClosedLyrics;
                EnableAlbumAmbientGlowToggle.IsChecked = s.EnableAlbumAmbientGlow;
                EnableLyricsMarqueeToggle.IsChecked = s.EnableLyricsMarquee;
                SelectComboByTag(ClosedLyricsWidthCombo, s.ClosedLyricsWidth.ToString(CultureInfo.InvariantCulture), fallbackIndex: 1);
                UpdateLyricsOffsetText();

                // Calendar
                ShowCalendarToggle.IsChecked = s.ShowCalendar;
                CalendarStartDayCombo.SelectedIndex = s.CalendarStartsSunday ? 1 : 0;
                ShowClockSecondsToggle.IsChecked = s.ShowClockSeconds;

                // Shelf & Transfer
                AutoRemoveShelfToggle.IsChecked = s.AutoRemoveShelfAfterDrag;
                DeviceNameBox.Text = s.DeviceName ?? "";
                BgLanReceiveToggle.IsChecked = s.AllowBackgroundLanReceive;
                TransferOnlyPairedToggle.IsChecked = s.TransferOnlyPairedPeers;
                TransferPortBox.Text = s.TransferPreferredPort.ToString(CultureInfo.InvariantCulture);
                SaveDirText.Text = SettingsService.Shared.EnsureTransferSaveDirectory();

                // Capture
                ImportSystemScreenshotsToggle.IsChecked = s.ImportSystemScreenshots;
                ScreenshotAutoCopyToggle.IsChecked = s.ScreenshotAutoCopy;
                ScreenshotRemoveAfterDragToggle.IsChecked = s.ScreenshotRemoveAfterDrag;
                SelectComboByTag(ScreenshotMaxCombo, s.ScreenshotMaxCount.ToString(CultureInfo.InvariantCulture), fallbackIndex: 1);
                SelectComboByTag(RecordingFpsCombo, s.RecordingFPS.ToString(CultureInfo.InvariantCulture), fallbackIndex: 0);
                RecSysAudioToggle.IsChecked = s.RecordingCaptureSystemAudio;
                RecMicToggle.IsChecked = s.RecordingCaptureMicrophone;
                RecClickHighlightToggle.IsChecked = s.RecordingClickHighlight;

                // Translation
                TranslationEngineCombo.SelectedIndex = Math.Clamp((int)s.TranslationEngine, 0, 1);
                TranslationDirCombo.SelectedIndex = Math.Clamp((int)s.TranslationDirection, 0, 2);
                KeepOpenTranslateToggle.IsChecked = s.KeepNotchOpenInTranslation;
                AiBaseUrlBox.Text = s.TranslationAIBaseUrl ?? "";
                AiModelBox.Text = s.TranslationAIModel ?? "";
                SaveTranslationsToggle.IsChecked = s.SaveTranslationHistory;
                TranslationKeyWarning.Visibility = SettingsService.Shared.TranslationKeyError ? Visibility.Visible : Visibility.Collapsed;
                AiApiKeyBox.Password = s.TranslationAIApiKey ?? "";

                // Clipboard
                EnableClipboardToggle.IsChecked = s.EnableClipboardHistory;
                SelectComboByTag(ClipboardMaxCombo, s.ClipboardHistoryMaxCount.ToString(CultureInfo.InvariantCulture), fallbackIndex: 2);

                // Smart Input Source
                SmartInputEnabledToggle.IsChecked = s.SmartInputEnabled;
                SmartInputHudModeCombo.SelectedIndex = Math.Clamp((int)s.SmartInputHudMode, 0, 3);
                SmartInputManualHudToggle.IsChecked = s.SmartInputShowHudOnManualSwitch;
                SmartInputAutoRememberToggle.IsChecked = s.SmartInputAutoRemember;
                SmartInputBrowserDomainToggle.IsChecked = s.SmartInputEnableBrowserDomains;

                // AI Quota Dashboard
                AiQuotaEnabledToggle.IsChecked = s.AiQuotaEnabled;
                AiQuotaDisplayModeCombo.SelectedIndex = s.AiQuotaShowRemaining ? 0 : 1;
                SelectComboByTag(AiQuotaRefreshCombo, s.AiQuotaRefreshIntervalMinutes.ToString(CultureInfo.InvariantCulture), fallbackIndex: 1);
                AiQuotaAlertToggle.IsChecked = s.AiQuotaAlertEnabled;
                AiQuotaRestoredAlertToggle.IsChecked = s.AiQuotaRestoredAlertEnabled;
                SelectComboByTag(AiQuotaThresholdCombo, s.AiQuotaAlertThreshold.ToString(CultureInfo.InvariantCulture), fallbackIndex: 0);
                AiQuotaIdleRingsToggle.IsChecked = s.AiQuotaShowIdleMiniRings;
                AiQuotaOptionsGroup.Visibility = s.AiQuotaEnabled ? Visibility.Visible : Visibility.Collapsed;

                // AI Edge HUD
                AiEdgeHudEnabledToggle.IsChecked = s.AiEdgeHudEnabled;
                AiEdgeHudOptionsGroup.Visibility = s.AiEdgeHudEnabled ? Visibility.Visible : Visibility.Collapsed;
                SelectComboByTag(AiEdgeHudStyleCombo, s.AiEdgeHudStyle, fallbackIndex: 0);
                SelectComboByTag(AiEdgeHudSideCombo, s.AiEdgeHudSide, fallbackIndex: 0);
                SelectComboByTag(AiEdgeHudSizeCombo, s.AiEdgeHudSize ?? "standard", fallbackIndex: 0);
                AiEdgeHudShowPercentToggle.IsChecked = s.AiEdgeHudShowPercent;
                AiEdgeHudShowAgentsToggle.IsChecked = s.AiEdgeHudShowAgents;
                AiEdgeHudHideFullscreenToggle.IsChecked = s.AiEdgeHudHideInFullscreen;

                // Live Activity Local API & GitHub CI Monitor (Default OFF on Windows)
                LiveActivityApiEnabledToggle.IsChecked = s.LiveActivityApiEnabled;
                LiveActivityApiOptionsGroup.Visibility = s.LiveActivityApiEnabled ? Visibility.Visible : Visibility.Collapsed;
                GitHubCiEnabledToggle.IsChecked = s.GitHubCiMonitorEnabled;
                GitHubCiOptionsGroup.Visibility = s.GitHubCiMonitorEnabled ? Visibility.Visible : Visibility.Collapsed;
                CodingAgentEnabledToggle.IsChecked = s.CodingAgentMonitorEnabled;
                ClaudeApprovalToggle.IsChecked = s.ClaudeInlineApprovalEnabled;

                // Shortcuts
                SelectStringItem(HotkeyToggleCombo, s.HotkeyToggleNotch);
                SelectStringItem(HotkeyScreenshotCombo, s.HotkeyScreenshot);
                SelectStringItem(HotkeyScrollingScreenshotCombo, s.HotkeyScrollingScreenshot);
                SelectStringItem(HotkeyTranslateCombo, s.HotkeyTranslate);
                SelectStringItem(HotkeyCenterWindowCombo, s.HotkeyCenterWindow);
                SelectStringItem(HotkeyPinWindowCombo, s.HotkeyPinWindow);

                // About & Updates
                string ver = UpdateCheckerService.Shared.CurrentVersion;
                VersionSidebarText.Text = $"v{ver} · 灵屿";
                AboutVersionText.Text = $"Windows 桌面灵动岛 · v{ver}";
                AutoCheckUpdatesToggle.IsChecked = s.AutoCheckUpdates;
                RefreshUpdateStatusUi();
            }
            finally
            {
                _isLoading = false;
            }
            RefreshStats();
        }

        private void BuildAccentSwatches(string activeHex)
        {
            AccentSwatchPanel.Children.Clear();
            foreach (var (name, hex) in AccentPresets)
            {
                string capturedHex = hex;
                bool selected = string.Equals(activeHex, hex, StringComparison.OrdinalIgnoreCase);
                Color color = (Color)ColorConverter.ConvertFromString(hex);

                var grid = new Grid { Width = 28, Height = 28 };
                if (selected)
                {
                    grid.Children.Add(new Ellipse
                    {
                        Width = 28,
                        Height = 28,
                        Stroke = Brushes.White,
                        StrokeThickness = 2
                    });
                }
                grid.Children.Add(new Ellipse
                {
                    Width = 20,
                    Height = 20,
                    Fill = new SolidColorBrush(color)
                });

                var btn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 30,
                    Height = 30,
                    Margin = new Thickness(0, 0, 8, 0),
                    Background = Brushes.Transparent,
                    ToolTip = name,
                    Content = grid
                };
                btn.Click += (_, _) =>
                {
                    SettingsService.Shared.Current.AccentColorHex = capturedHex;
                    SettingsService.Shared.Save();
                    BuildAccentSwatches(capturedHex);
                    SelectSection(_activeSection);
                };
                AccentSwatchPanel.Children.Add(btn);
            }
        }

        private void RefreshStats()
        {
            try
            {
                int shotCount = ScreenshotService.Shared.Items.Count;
                int pinCount = ScreenshotService.Shared.PinnedCount;
                ScreenshotStatsText.Text = pinCount > 0
                    ? $"当前已存 {shotCount} 张截图 · {pinCount} 个悬浮贴图"
                    : $"当前已存 {shotCount} 张截图";

                var clipList = ClipboardService.Shared.Entries.ToList();
                int clipTotal = clipList.Count;
                int clipPinned = clipList.Count(e => e.IsPinned);
                ClipboardStatsText.Text = $"共 {clipTotal} 条记录（含 {clipPinned} 条星标收藏）";
            }
            catch { }
        }

        private void UpdateLyricsOffsetText()
        {
            double v = SettingsService.Shared.Current.LyricsOffsetSeconds;
            LyricsOffsetText.Text = v > 0.001 ? $"+{v:0.0}s" : $"{v:0.0}s";
        }

        private void RefreshIgnoredMediaAppsSection()
        {
            var s = SettingsService.Shared.Current;
            var ignored = s.IgnoredMediaApps ?? new List<string>();
            var labels = s.IgnoredMediaAppLabels ?? new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);

            IgnoredMediaAppsPanel.Children.Clear();
            if (ignored.Count == 0)
            {
                IgnoredMediaAppsPanel.Children.Add(new TextBlock
                {
                    Text = "当前没有忽略的媒体应用。",
                    FontSize = 11.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(140, 255, 255, 255))
                });
            }
            else
            {
                foreach (var appKey in ignored.ToList())
                {
                    string display = labels.TryGetValue(appKey, out var lbl) && !string.IsNullOrWhiteSpace(lbl) ? lbl : appKey;
                    var row = new Grid { Margin = new Thickness(0, 3, 0, 3) };
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                    var titleStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                    titleStack.Children.Add(new TextBlock
                    {
                        Text = display,
                        FontSize = 12,
                        FontWeight = FontWeights.Medium,
                        Foreground = Brushes.White
                    });
                    if (!string.Equals(display, appKey, StringComparison.OrdinalIgnoreCase))
                    {
                        titleStack.Children.Add(new TextBlock
                        {
                            Text = appKey,
                            FontSize = 10,
                            Foreground = new SolidColorBrush(Color.FromArgb(120, 255, 255, 255))
                        });
                    }
                    Grid.SetColumn(titleStack, 0);
                    row.Children.Add(titleStack);

                    string capturedKey = appKey;
                    var restoreBtn = new Button
                    {
                        Content = "恢复",
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 22,
                        Padding = new Thickness(9, 0, 9, 0),
                        FontSize = 10.5
                    };
                    restoreBtn.Click += async (_, _) =>
                    {
                        await MusicService.Shared.UnignoreMediaAppAsync(capturedKey);
                        RefreshIgnoredMediaAppsSection();
                    };
                    Grid.SetColumn(restoreBtn, 1);
                    row.Children.Add(restoreBtn);
                    IgnoredMediaAppsPanel.Children.Add(row);
                }

                var clearBtn = new Button
                {
                    Content = "清空忽略名单",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = 22,
                    Padding = new Thickness(10, 0, 10, 0),
                    FontSize = 10.5,
                    Margin = new Thickness(0, 6, 0, 0),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    Background = new SolidColorBrush(Color.FromArgb(32, 239, 68, 68)),
                    Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113))
                };
                clearBtn.Click += async (_, _) =>
                {
                    await MusicService.Shared.ClearIgnoredMediaAppsAsync();
                    RefreshIgnoredMediaAppsSection();
                };
                IgnoredMediaAppsPanel.Children.Add(clearBtn);
            }

            var recent = MusicService.Shared.GetRecentObservedApps()
                .Where(a => !ignored.Any(ig => string.Equals(ig, a.Key, StringComparison.OrdinalIgnoreCase)))
                .ToList();
            RecentMediaAppsPanel.Children.Clear();
            if (recent.Count > 0)
            {
                RecentMediaAppsHost.Visibility = Visibility.Visible;
                foreach (var app in recent)
                {
                    string capturedKey = app.Key;
                    string capturedName = app.DisplayName;
                    var chip = new Button
                    {
                        Content = $"忽略 {app.DisplayName}",
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 22,
                        Padding = new Thickness(9, 0, 9, 0),
                        FontSize = 10.5,
                        Margin = new Thickness(0, 0, 6, 6)
                    };
                    chip.Click += async (_, _) =>
                    {
                        await MusicService.Shared.IgnoreMediaAppAsync(capturedKey, capturedName);
                        RefreshIgnoredMediaAppsSection();
                    };
                    RecentMediaAppsPanel.Children.Add(chip);
                }
            }
            else
            {
                RecentMediaAppsHost.Visibility = Visibility.Collapsed;
            }
        }

        private static void SelectComboByTag(ComboBox combo, string tagValue, int fallbackIndex)
        {
            for (int i = 0; i < combo.Items.Count; i++)
            {
                if (combo.Items[i] is ComboBoxItem item && string.Equals(item.Tag?.ToString(), tagValue, StringComparison.OrdinalIgnoreCase))
                {
                    combo.SelectedIndex = i;
                    return;
                }
            }
            combo.SelectedIndex = Math.Clamp(fallbackIndex, 0, Math.Max(0, combo.Items.Count - 1));
        }

        private void SelectHoverDelay(double seconds)
        {
            int bestIdx = 1;
            double bestDiff = double.MaxValue;
            for (int i = 0; i < HoverDelayCombo.Items.Count; i++)
            {
                if (HoverDelayCombo.Items[i] is ComboBoxItem item &&
                    double.TryParse(item.Tag?.ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out double val))
                {
                    double diff = Math.Abs(val - seconds);
                    if (diff < bestDiff)
                    {
                        bestDiff = diff;
                        bestIdx = i;
                    }
                }
            }
            HoverDelayCombo.SelectedIndex = bestIdx;
        }

        private static void SelectStringItem(ComboBox combo, string? value)
        {
            for (int i = 0; i < combo.Items.Count; i++)
            {
                if (string.Equals(combo.Items[i]?.ToString(), value, StringComparison.OrdinalIgnoreCase))
                {
                    combo.SelectedIndex = i;
                    return;
                }
            }
            if (combo.Items.Count > 0) combo.SelectedIndex = 0;
        }

        private static int ReadIntTag(ComboBox combo, int fallback)
        {
            if (combo.SelectedItem is ComboBoxItem item && int.TryParse(item.Tag?.ToString(), out int v))
                return v;
            return fallback;
        }

        private static double ReadDoubleTag(ComboBox combo, double fallback)
        {
            if (combo.SelectedItem is ComboBoxItem item &&
                double.TryParse(item.Tag?.ToString(), NumberStyles.Float, CultureInfo.InvariantCulture, out double v))
                return v;
            return fallback;
        }

        private void CommitAllSettings()
        {
            if (_isLoading || !IsLoaded) return;
            var s = SettingsService.Shared.Current;

            // General
            s.StartWithWindows = StartWithWindowsToggle.IsChecked == true;
            s.DockPosition = (DockPosition)Math.Clamp(DockCombo.SelectedIndex, 0, 2);
            s.DisplayFollowMode = (MultiDisplayMode)Math.Clamp(DisplayFollowModeCombo.SelectedIndex, 0, 2);
            if (LockedMonitorCombo.SelectedItem is ComboBoxItem monItem && monItem.Tag is string devName)
            {
                s.LockedMonitorDeviceName = devName;
            }
            s.PeekModeEnabled = PeekModeToggle.IsChecked == true;
            s.ClosedNotchHeight = ReadIntTag(ClosedHeightCombo, 32);
            s.HoverToOpen = HoverToOpenToggle.IsChecked == true;
            s.HoverDelaySeconds = ReadDoubleTag(HoverDelayCombo, 0.14);
            s.RememberLastTab = RememberLastTabToggle.IsChecked == true;
            s.SmartResultPage = SmartPageToggle.IsChecked == true;
            s.AutoHideInFullscreen = AutoHideFullscreenToggle.IsChecked == true;
            s.HideFromScreenRecording = HideFromCaptureToggle.IsChecked == true;

            // Appearance
            if (NotchExpandedSizeCombo.SelectedItem is ComboBoxItem sizeItem && sizeItem.Tag is string sizeTag)
                s.NotchExpandedSize = sizeTag;
            if (NotchSurfaceMaterialCombo.SelectedItem is ComboBoxItem matItem && matItem.Tag is string matTag)
                s.NotchSurfaceMaterial = matTag;
            if (ClosedCenterStyleCombo.SelectedItem is ComboBoxItem centerItem && centerItem.Tag is string centerTag)
                s.ClosedNotchCenterStyle = centerTag;
            if (ClosedLyricsModeCombo.SelectedItem is ComboBoxItem lyricsModeItem && lyricsModeItem.Tag is string lyricsModeTag)
                s.ClosedLyricsDisplayMode = lyricsModeTag;
            if (ClosedMicroLeftCombo.SelectedItem is ComboBoxItem microLItem && microLItem.Tag is string microLTag)
                s.ClosedNotchLeftMicroWidget = microLTag;
            if (ClosedMicroRightCombo.SelectedItem is ComboBoxItem microRItem && microRItem.Tag is string microRTag)
                s.ClosedNotchRightMicroWidget = microRTag;
            s.ClosedNotchRightCapsuleIndependent = ClosedRightCapIndepToggle.IsChecked == true;
            ClosedRightCapIndepGroup.Visibility = s.ClosedNotchRightCapsuleIndependent ? Visibility.Visible : Visibility.Collapsed;
            if (ClosedRightCapLeftCombo.SelectedItem is ComboBoxItem rCapL && rCapL.Tag is string rCapLTag)
                s.ClosedNotchRightCapsuleLeftWidget = rCapLTag;
            if (ClosedRightCapRightCombo.SelectedItem is ComboBoxItem rCapR && rCapR.Tag is string rCapRTag)
                s.ClosedNotchRightCapsuleRightWidget = rCapRTag;
            if (HomePlayerSkinCombo.SelectedItem is ComboBoxItem pSkinItem && pSkinItem.Tag is string pSkinTag)
                s.HomePlayerSkin = pSkinTag;
            if (HomeClockSkinCombo.SelectedItem is ComboBoxItem cSkinItem && cSkinItem.Tag is string cSkinTag)
                s.HomeClockSkin = cSkinTag;
            s.ShowSettingsIconInNotch = ShowSettingsIconToggle.IsChecked == true;
            s.EnableAlbumGlow = EnableAlbumGlowToggle.IsChecked == true;
            s.PlayerColorTinting = PlayerColorTintingToggle.IsChecked == true;
            s.SliderColorMode = (SliderColorMode)Math.Clamp(SliderColorModeCombo.SelectedIndex, 0, 2);
            s.EnableWindowShadow = EnableWindowShadowToggle.IsChecked == true;

            // Media
            s.EnableLyrics = EnableLyricsToggle.IsChecked == true;
            s.ShowClosedLyrics = ShowClosedLyricsToggle.IsChecked == true;
            s.EnableAlbumAmbientGlow = EnableAlbumAmbientGlowToggle.IsChecked == true;
            s.EnableLyricsMarquee = EnableLyricsMarqueeToggle.IsChecked == true;
            s.ClosedLyricsWidth = ReadIntTag(ClosedLyricsWidthCombo, 360);

            // Calendar
            s.ShowCalendar = ShowCalendarToggle.IsChecked == true;
            s.CalendarStartsSunday = CalendarStartDayCombo.SelectedIndex == 1;
            s.ShowClockSeconds = ShowClockSecondsToggle.IsChecked == true;

            // Shelf & Transfer
            s.AutoRemoveShelfAfterDrag = AutoRemoveShelfToggle.IsChecked == true;
            string name = DeviceNameBox.Text.Trim();
            if (!string.IsNullOrEmpty(name)) s.DeviceName = name;
            s.AllowBackgroundLanReceive = BgLanReceiveToggle.IsChecked == true;
            s.TransferOnlyPairedPeers = TransferOnlyPairedToggle.IsChecked == true;
            if (int.TryParse(TransferPortBox.Text.Trim(), out int port) && port >= 1024 && port <= 65535)
                s.TransferPreferredPort = port;

            // Capture
            s.ImportSystemScreenshots = ImportSystemScreenshotsToggle.IsChecked == true;
            s.ScreenshotAutoCopy = ScreenshotAutoCopyToggle.IsChecked == true;
            s.ScreenshotRemoveAfterDrag = ScreenshotRemoveAfterDragToggle.IsChecked == true;
            s.ScreenshotMaxCount = ReadIntTag(ScreenshotMaxCombo, 50);
            s.RecordingFPS = ReadIntTag(RecordingFpsCombo, 144);
            s.RecordingCaptureSystemAudio = RecSysAudioToggle.IsChecked == true;
            s.RecordingCaptureMicrophone = RecMicToggle.IsChecked == true;
            s.RecordingClickHighlight = RecClickHighlightToggle.IsChecked == true;

            // Translation
            s.TranslationEngine = (TranslationEngine)Math.Clamp(TranslationEngineCombo.SelectedIndex, 0, 1);
            s.TranslationDirection = (TranslationDirection)Math.Clamp(TranslationDirCombo.SelectedIndex, 0, 2);
            s.KeepNotchOpenInTranslation = KeepOpenTranslateToggle.IsChecked == true;
            s.TranslationAIBaseUrl = AiBaseUrlBox.Text.Trim();
            s.TranslationAIModel = AiModelBox.Text.Trim();
            s.TranslationAIApiKey = AiApiKeyBox.Password.Trim();
            bool saveTranslations = SaveTranslationsToggle.IsChecked == true;
            if (s.SaveTranslationHistory && !saveTranslations) TranslationService.Shared.ClearHistory();
            s.SaveTranslationHistory = saveTranslations;

            // Clipboard
            s.EnableClipboardHistory = EnableClipboardToggle.IsChecked == true;
            s.ClipboardHistoryMaxCount = ReadIntTag(ClipboardMaxCombo, 60);

            // Smart Input Source
            s.SmartInputEnabled = SmartInputEnabledToggle.IsChecked == true;
            s.SmartInputHudMode = (InputHudDisplayMode)Math.Clamp(SmartInputHudModeCombo.SelectedIndex, 0, 3);
            s.SmartInputShowHudOnManualSwitch = SmartInputManualHudToggle.IsChecked == true;
            s.SmartInputAutoRemember = SmartInputAutoRememberToggle.IsChecked == true;
            s.SmartInputEnableBrowserDomains = SmartInputBrowserDomainToggle.IsChecked == true;

            // AI Quota Dashboard
            s.AiQuotaEnabled = AiQuotaEnabledToggle.IsChecked == true;
            s.AiQuotaShowRemaining = AiQuotaDisplayModeCombo.SelectedIndex == 0;
            s.AiQuotaRefreshIntervalMinutes = ReadIntTag(AiQuotaRefreshCombo, 3);
            s.AiQuotaAlertEnabled = AiQuotaAlertToggle.IsChecked == true;
            s.AiQuotaRestoredAlertEnabled = AiQuotaRestoredAlertToggle.IsChecked == true;
            s.AiQuotaAlertThreshold = ReadIntTag(AiQuotaThresholdCombo, 10);
            s.AiQuotaShowIdleMiniRings = AiQuotaIdleRingsToggle.IsChecked == true;

            // AI Edge HUD
            s.AiEdgeHudEnabled = AiEdgeHudEnabledToggle.IsChecked == true;
            if (AiEdgeHudStyleCombo.SelectedItem is ComboBoxItem styleItem && styleItem.Tag is string styleTag)
                s.AiEdgeHudStyle = styleTag;
            if (AiEdgeHudSideCombo.SelectedItem is ComboBoxItem sideItem && sideItem.Tag is string sideTag)
                s.AiEdgeHudSide = sideTag;
            if (AiEdgeHudSizeCombo.SelectedItem is ComboBoxItem hudSizeItem && hudSizeItem.Tag is string hudSizeTag)
                s.AiEdgeHudSize = hudSizeTag;
            s.AiEdgeHudShowPercent = AiEdgeHudShowPercentToggle.IsChecked == true;
            s.AiEdgeHudShowAgents = AiEdgeHudShowAgentsToggle.IsChecked == true;
            s.AiEdgeHudHideInFullscreen = AiEdgeHudHideFullscreenToggle.IsChecked == true;

            // Live Activity Local API & GitHub CI Monitor
            s.LiveActivityApiEnabled = LiveActivityApiEnabledToggle.IsChecked == true;
            s.GitHubCiMonitorEnabled = GitHubCiEnabledToggle.IsChecked == true;
            s.CodingAgentMonitorEnabled = CodingAgentEnabledToggle.IsChecked == true;
            s.ClaudeInlineApprovalEnabled = ClaudeApprovalToggle.IsChecked == true;

            // Shortcuts
            if (HotkeyToggleCombo.SelectedItem is string hkToggle) s.HotkeyToggleNotch = hkToggle;
            if (HotkeyScreenshotCombo.SelectedItem is string hkShot) s.HotkeyScreenshot = hkShot;
            if (HotkeyScrollingScreenshotCombo.SelectedItem is string hkScroll) s.HotkeyScrollingScreenshot = hkScroll;
            if (HotkeyTranslateCombo.SelectedItem is string hkTrans) s.HotkeyTranslate = hkTrans;
            if (HotkeyCenterWindowCombo.SelectedItem is string hkCenter) s.HotkeyCenterWindow = hkCenter;
            if (HotkeyPinWindowCombo.SelectedItem is string hkPin) s.HotkeyPinWindow = hkPin;

            // Updates
            s.AutoCheckUpdates = AutoCheckUpdatesToggle.IsChecked == true;

            SettingsService.Shared.Save();

            if (s.AllowBackgroundLanReceive && !LanTransferService.Shared.IsRunning)
            {
                try { LanTransferService.Shared.StartServer(out _); } catch { }
            }
        }

        private void OnNavClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string key)
            {
                SelectSection(key);
            }
        }

        private void PopulateMonitorChoices(string? selectedDevice)
        {
            LockedMonitorCombo.Items.Clear();
            var monitors = Win32Native.GetMonitorDescriptors();
            int selIdx = 0;
            for (int i = 0; i < monitors.Count; i++)
            {
                var m = monitors[i];
                LockedMonitorCombo.Items.Add(new ComboBoxItem { Content = m.FriendlyName, Tag = m.DeviceName });
                if (!string.IsNullOrWhiteSpace(selectedDevice) &&
                    string.Equals(m.DeviceName, selectedDevice, StringComparison.OrdinalIgnoreCase))
                {
                    selIdx = i;
                }
            }
            if (LockedMonitorCombo.Items.Count > 0)
            {
                LockedMonitorCombo.SelectedIndex = selIdx;
            }
        }

        private void OnDisplayFollowModeChanged(object sender, SelectionChangedEventArgs e)
        {
            if (LockedMonitorRow != null)
            {
                LockedMonitorRow.Visibility = DisplayFollowModeCombo.SelectedIndex == (int)MultiDisplayMode.LockSpecific
                    ? Visibility.Visible
                    : Visibility.Collapsed;
            }
            if (_isLoading || !IsLoaded) return;
            CommitAllSettings();
        }

        private void OnSettingChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading || !IsLoaded) return;
            CommitAllSettings();
        }

        private void OnTextFieldLostFocus(object sender, RoutedEventArgs e)
        {
            if (_isLoading || !IsLoaded) return;
            CommitAllSettings();
        }

        private void OnClearTranslationsClick(object sender, RoutedEventArgs e)
        {
            TranslationService.Shared.ClearAll();
            TranslationService.Shared.ClearHistory();
        }

        private void OnAiApiKeyLostFocus(object sender, RoutedEventArgs e)
        {
            if (_isLoading || !IsLoaded) return;
            SettingsService.Shared.Current.TranslationAIApiKey = (AiApiKeyBox.Password ?? "").Trim();
            SettingsService.Shared.Save();
            TranslationKeyWarning.Visibility = SettingsService.Shared.TranslationKeyError ? Visibility.Visible : Visibility.Collapsed;
        }

        internal void SmokeTestSweepAllSections()
        {
            var allSections = Sections.Keys;
            foreach (string sec in allSections)
            {
                SelectSection(sec);
                UpdateLayout();
            }
            CommitAllSettings();
            SelectSection("General");
            UpdateLayout();
        }

        private void OnLyricsOffsetMinusClick(object sender, RoutedEventArgs e)
        {
            var s = SettingsService.Shared.Current;
            s.LyricsOffsetSeconds = Math.Round(Math.Clamp(s.LyricsOffsetSeconds - 0.1, -2.0, 2.0), 1);
            UpdateLyricsOffsetText();
            SettingsService.Shared.Save();
        }

        private void OnLyricsOffsetPlusClick(object sender, RoutedEventArgs e)
        {
            var s = SettingsService.Shared.Current;
            s.LyricsOffsetSeconds = Math.Round(Math.Clamp(s.LyricsOffsetSeconds + 0.1, -2.0, 2.0), 1);
            UpdateLyricsOffsetText();
            SettingsService.Shared.Save();
        }

        private void OnLyricsOffsetResetClick(object sender, RoutedEventArgs e)
        {
            SettingsService.Shared.Current.LyricsOffsetSeconds = 0.0;
            UpdateLyricsOffsetText();
            SettingsService.Shared.Save();
        }

        private void OnOpenTransferDirClick(object sender, RoutedEventArgs e)
        {
            LanTransferService.Shared.OpenSaveDirectory();
        }

        private void OnBrowseTransferDirClick(object sender, RoutedEventArgs e)
        {
            var dlg = new OpenFolderDialog
            {
                Title = "选择局域网快传文件保存目录",
                InitialDirectory = SettingsService.Shared.EnsureTransferSaveDirectory()
            };
            if (dlg.ShowDialog(this) == true && !string.IsNullOrWhiteSpace(dlg.FolderName))
            {
                SettingsService.Shared.Current.TransferSaveDirectory = dlg.FolderName;
                SaveDirText.Text = dlg.FolderName;
                SettingsService.Shared.Save();
            }
        }

        private void OnOpenScreenshotsDirClick(object sender, RoutedEventArgs e) => ScreenshotService.Shared.OpenFolder();

        private void OnClearScreenshotsClick(object sender, RoutedEventArgs e)
        {
            ScreenshotService.Shared.ClearAll();
            RefreshStats();
        }

        private void OnAiPresetClick(object sender, RoutedEventArgs e)
        {
            if (sender is not Button btn || btn.Tag is not string preset) return;
            _isLoading = true;
            switch (preset)
            {
                case "DeepSeek":
                    AiBaseUrlBox.Text = "https://api.deepseek.com/v1";
                    AiModelBox.Text = "deepseek-chat";
                    break;
                case "Gemini":
                    AiBaseUrlBox.Text = "https://generativelanguage.googleapis.com/v1beta/openai";
                    AiModelBox.Text = "gemini-2.0-flash";
                    break;
                case "OpenAI":
                    AiBaseUrlBox.Text = "https://api.openai.com/v1";
                    AiModelBox.Text = "gpt-4o-mini";
                    break;
                case "Ollama":
                    AiBaseUrlBox.Text = "http://127.0.0.1:11434/v1";
                    AiModelBox.Text = "qwen2.5:7b";
                    break;
            }
            TranslationEngineCombo.SelectedIndex = (int)TranslationEngine.CustomAI;
            _isLoading = false;
            CommitAllSettings();
            AiTestStatusText.Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147));
            AiTestStatusText.Text = $"已填入 {preset} 预设，填写 API Key 后可点「测试接口连接」";
        }

        private async void OnTestAiClick(object sender, RoutedEventArgs e)
        {
            CommitAllSettings();
            TestAiBtn.IsEnabled = false;
            AiTestStatusText.Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147));
            AiTestStatusText.Text = "正在发送测试请求…";
            try
            {
                var (ok, msg) = await TranslationService.Shared.TestCustomAiConnectionAsync();
                AiTestStatusText.Foreground = new SolidColorBrush(ok ? Color.FromRgb(34, 197, 94) : Color.FromRgb(245, 158, 11));
                AiTestStatusText.Text = msg;
            }
            finally
            {
                TestAiBtn.IsEnabled = true;
            }
        }

        private void OnClearUnpinnedClipboardClick(object sender, RoutedEventArgs e)
        {
            ClipboardService.Shared.ClearUnpinned();
            RefreshStats();
        }

        private void OnClearAllClipboardClick(object sender, RoutedEventArgs e)
        {
            ClipboardService.Shared.ClearAll();
            RefreshStats();
        }

        private void RefreshUpdateStatusUi()
        {
            string status = UpdateCheckerService.Shared.StatusMessage;
            UpdateStatusText.Text = status;
            UpdateStatusText.Visibility = string.IsNullOrWhiteSpace(status) ? Visibility.Collapsed : Visibility.Visible;
        }

        private async void OnCheckUpdateClick(object sender, RoutedEventArgs e)
        {
            CheckUpdateBtn.IsEnabled = false;
            try
            {
                await UpdateCheckerService.Shared.CheckForUpdatesAsync(interactive: true);
            }
            finally
            {
                CheckUpdateBtn.IsEnabled = true;
                RefreshUpdateStatusUi();
            }
        }

        private void OnOpenGitHubClick(object sender, RoutedEventArgs e)
        {
            try { Process.Start(new ProcessStartInfo("https://github.com/qinai1112/LingYu") { UseShellExecute = true }); } catch { }
        }

        private void OnOpenAppDataClick(object sender, RoutedEventArgs e)
        {
            try
            {
                string dir = AppPaths.LocalDataDir;
                Directory.CreateDirectory(dir);
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
            }
            catch { }
        }

        private void OnQuitAppClick(object sender, RoutedEventArgs e)
        {
            Close();
            QuitAppRequested?.Invoke();
        }

        // MARK: - Cross-Device KVM Settings

        private void RefreshKvmSection()
        {
            _isLoading = true;
            try
            {
                var kvm = KvmService.Shared;
                var cfg = kvm.Config;
                KvmDiagnostics.Text=kvm.Diagnostics;
                KvmEnabledCheck.IsChecked = cfg.Enabled;
                KvmOnlyPairedCheck.IsChecked = cfg.OnlyPairedMode;
                KvmLinkDisplayCheck.IsChecked = cfg.LinkDisplaySwitch;
                KvmSyncClipboardCheck.IsChecked = cfg.SyncClipboard;
                KvmMapCmdCheck.IsChecked = cfg.MapCmdToCtrl;
                KvmInvertScrollCheck.IsChecked = cfg.InvertScroll;

                int selIdx = cfg.LocalInputSource switch
                {
                    0x11 => 1,
                    0x12 => 2,
                    _ => 0
                };
                KvmLocalInputCombo.SelectedIndex = selIdx;

                int remoteIdx = cfg.RemoteInputSource switch
                {
                    0x12 => 1,
                    0x0F => 2,
                    _ => 0
                };
                KvmRemoteInputCombo.SelectedIndex = remoteIdx;

                // Query Windows SCM service status asynchronously off the UI thread (never block UI on sc.exe!)
                ApplyKvmServiceStatusUi(kvm.IsUsingLockScreenService);
                if (!kvm.IsUsingLockScreenService)
                {
                    _ = System.Threading.Tasks.Task.Run(() => KvmLockScreenHost.IsServiceRunning())
                        .ContinueWith(t => Dispatcher.BeginInvoke(() =>
                        {
                            if (!t.IsFaulted && string.Equals(_activeSection, "Kvm", StringComparison.OrdinalIgnoreCase))
                            {
                                ApplyKvmServiceStatusUi(t.Result);
                            }
                        }));
                }

                KvmPeersContainer.Children.Clear();
                var discovered = kvm.DiscoveredPeers;
                var trusted = kvm.TrustedPeers;

                if (discovered.Count == 0 && trusted.Count == 0)
                {
                    KvmPeersContainer.Children.Add(new TextBlock
                    {
                        Text = "暂未发现其他灵屿设备，请确保 Mac 端已升级到灵屿 v4.0 并处于同一局域网。",
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 11,
                        Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                        TextWrapping = TextWrapping.Wrap
                    });
                    return;
                }

                bool firstRow = true;
                foreach (var peer in discovered)
                {
                    if (!firstRow) KvmPeersContainer.Children.Add(new Border { Style = (Style)FindResource("RowDivider") });
                    firstRow = false;

                    bool isTrusted = kvm.IsPeerTrusted(peer.PeerId);
                    var row = new Grid();
                    var left = new StackPanel { Margin = new Thickness(0, 0, 120, 0) };
                    var titleRow = new StackPanel { Orientation = Orientation.Horizontal };
                    titleRow.Children.Add(new Ellipse { Width = 7, Height = 7, Fill = new SolidColorBrush(Color.FromRgb(34, 197, 94)), Margin = new Thickness(0, 0, 6, 0), VerticalAlignment = VerticalAlignment.Center });
                    string alias=SettingsService.Shared.Current.PeerAliases.GetValueOrDefault(peer.PeerId,peer.DeviceName);
                    titleRow.Children.Add(new TextBlock { Text = $"{alias}  ({peer.Platform})", ToolTip=peer.DeviceName,MaxWidth=184,TextTrimming=TextTrimming.CharacterEllipsis,Style = (Style)FindResource("RowTitle") });
                    var rename=new Button{Content="备注",Margin=new Thickness(7,0,0,0),Style=(Style)FindResource("NotchPillButton")};
                    rename.Click+=(_,_)=>{
                        string text=Microsoft.VisualBasic.Interaction.InputBox("仅保存到本机，输入 - 恢复原名","灵屿 · 设备备注",alias).Trim();
                        if(text.Length==0)return;
                        var names=SettingsService.Shared.Current.PeerAliases;
                        if(text=="-")names.Remove(peer.PeerId);else names[peer.PeerId]=text[..Math.Min(32,text.Length)];
                        SettingsService.Shared.SaveSilent();RefreshKvmSection();
                    };
                    titleRow.Children.Add(rename);
                    left.Children.Add(titleRow);
                    left.Children.Add(new TextBlock { Text = $"在线 · {peer.Ip}", Style = (Style)FindResource("RowSubtitle") });
                    row.Children.Add(left);

                    var capturedPeer = peer;
                    if (isTrusted)
                    {
                        bool active = kvm.IsActiveSession;
                        bool controlling = kvm.IsControllingRemote;
                        var btn = new Button
                        {
                            Content = active ? (controlling ? "归还本机" : "释放控制") : "接管键鼠",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 25,
                            Padding = new Thickness(11, 0, 11, 0),
                            HorizontalAlignment = HorizontalAlignment.Right,
                            VerticalAlignment = VerticalAlignment.Center,
                            Background = new SolidColorBrush(active ? Color.FromArgb(190, 34, 197, 94) : Color.FromArgb(46, 34, 197, 94)),
                            Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(74, 222, 128)),
                            FontWeight = FontWeights.SemiBold
                        };
                        bool isReleaseBtn = active;
                        btn.Click += (_, _) =>
                        {
                            if (isReleaseBtn) kvm.ReleaseControlOnly();
                            else if (kvm.Config.TrustedPeers.TryGetValue(capturedPeer.PeerId, out var tp))
                                kvm.StartControllingPeer(tp, waitForBoot: false, switchDisplayIfLinked: true);
                        };
                        row.Children.Add(btn);
                    }
                    else
                    {
                        var pairBtn = new Button
                        {
                            Content = "发起配对",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 25,
                            Padding = new Thickness(11, 0, 11, 0),
                            HorizontalAlignment = HorizontalAlignment.Right,
                            VerticalAlignment = VerticalAlignment.Center,
                            Background = new SolidColorBrush(Color.FromArgb(46, 245, 158, 11)),
                            Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60)),
                            FontWeight = FontWeights.SemiBold
                        };
                        pairBtn.Click += async (_, _) =>
                        {
                            pairBtn.IsEnabled = false;
                            await kvm.PairWithPeerAsync(capturedPeer);
                            RefreshKvmSection();
                        };
                        row.Children.Add(pairBtn);
                    }
                    KvmPeersContainer.Children.Add(row);
                }

                foreach (var tp in trusted)
                {
                    if (!firstRow) KvmPeersContainer.Children.Add(new Border { Style = (Style)FindResource("RowDivider") });
                    firstRow = false;

                    bool isDefault = string.Equals(cfg.PreferredPeerId, tp.PeerId, StringComparison.OrdinalIgnoreCase);
                    bool online = kvm.IsPeerOnline(tp.PeerId);
                    var row = new Grid();
                    var left = new StackPanel { Margin = new Thickness(0, 0, 160, 0) };
                    left.Children.Add(new TextBlock
                    {
                        Text = isDefault ? $"已信任 · {tp.DeviceName}（默认联动目标）" : $"已信任 · {tp.DeviceName}",
                        Style = (Style)FindResource("RowTitle")
                    });
                    left.Children.Add(new TextBlock
                    {
                        Text = $"上次地址：{tp.LastIp} · {(online ? "在线" : "离线")}",
                        Style = (Style)FindResource("RowSubtitle")
                    });
                    row.Children.Add(left);

                    var actions = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
                    string pid = tp.PeerId;
                    if (!isDefault)
                    {
                        var prefBtn = new Button
                        {
                            Content = "设为默认",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 24,
                            Padding = new Thickness(9, 0, 9, 0),
                            Margin = new Thickness(0, 0, 6, 0)
                        };
                        prefBtn.Click += (_, _) => { kvm.SetPreferredPeer(pid); RefreshKvmSection(); };
                        actions.Children.Add(prefBtn);
                    }
                    var rmBtn = new Button
                    {
                        Content = "取消信任",
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 24,
                        Padding = new Thickness(9, 0, 9, 0),
                        Background = new SolidColorBrush(Color.FromArgb(36, 239, 68, 68)),
                        Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113))
                    };
                    rmBtn.Click += (_, _) => { kvm.RemoveTrustedPeer(pid); RefreshKvmSection(); };
                    actions.Children.Add(rmBtn);
                    row.Children.Add(actions);

                    KvmPeersContainer.Children.Add(row);
                }
            }
            finally
            {
                _isLoading = false;
            }
        }

        private void ApplyKvmServiceStatusUi(bool svcRunning)
        {
            if (svcRunning)
            {
                KvmLockServiceTitle.Text = "锁屏键鼠守护服务：运行中 ✓";
                KvmLockServiceTitle.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                KvmLockServiceSubtitle.Text = "已支持 Windows 11 锁屏输密码界面、UAC 提权弹窗与正常桌面全程无缝输入。";
                KvmInstallServiceBtn.Content = "重新修复服务";
            }
            else
            {
                KvmLockServiceTitle.Text = "锁屏键鼠守护服务：未运行（仅桌面态可用）";
                KvmLockServiceTitle.Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60));
                KvmLockServiceSubtitle.Text = "当前为免安装便携模式（登录进桌面后可用）。点击右侧按钮一键注册系统服务，即可支持开机锁屏界面输密码。";
                KvmInstallServiceBtn.Content = "安装并启动锁屏服务";
            }
        }

        private void OnKvmSettingChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading) return;
            var cfg = KvmService.Shared.Config;
            cfg.Enabled = KvmEnabledCheck.IsChecked == true;
            cfg.OnlyPairedMode = KvmOnlyPairedCheck.IsChecked == true;
            cfg.LinkDisplaySwitch = KvmLinkDisplayCheck.IsChecked == true;
            cfg.SyncClipboard = KvmSyncClipboardCheck.IsChecked == true;
            cfg.MapCmdToCtrl = KvmMapCmdCheck.IsChecked == true;
            cfg.InvertScroll = KvmInvertScrollCheck.IsChecked == true;
            cfg.LocalInputSource = KvmLocalInputCombo.SelectedIndex switch
            {
                1 => 0x11,
                2 => 0x12,
                _ => 0x0F
            };
            cfg.RemoteInputSource = KvmRemoteInputCombo.SelectedIndex switch
            {
                1 => 0x12,
                2 => 0x0F,
                _ => 0x11
            };
            KvmService.Shared.SaveConfigAndNotify();
        }

        private void OnRefreshKvmPeersClick(object sender, RoutedEventArgs e)
        {
            KvmService.Shared.RefreshPeersNow();
            RefreshKvmSection();
        }

        private async void OnInstallKvmServiceClick(object sender, RoutedEventArgs e)
        {
            KvmInstallServiceBtn.IsEnabled = false;
            KvmInstallServiceBtn.Content = "正在注册服务…";
            bool ok = await System.Threading.Tasks.Task.Run(() => KvmLockScreenHost.InstallAndStartServiceElevated());
            KvmInstallServiceBtn.IsEnabled = true;
            RefreshKvmSection();
            MessageBox.Show(
                ok ? "锁屏键鼠守护服务已成功安装并启动！\n以后 Windows 开机进入锁屏输密码界面时，即可直接使用 Mac 键鼠输入密码登录。"
                   : "未能完成服务注册（可能取消了管理员授权）。便携模式下仍可在登录桌面后正常使用跨机键鼠。",
                "灵屿跨机键鼠守护服务",
                MessageBoxButton.OK,
                ok ? MessageBoxImage.Information : MessageBoxImage.Warning);
        }

        // MARK: - Smart Input Source Rules UI

        private void RefreshInputSourceSection()
        {
            var s = SettingsService.Shared.Current;
            s.SmartInputAppRules ??= InputAppRule.CreateDefaultRules();
            s.SmartInputDomainRules ??= InputDomainRule.CreateDefaultRules();

            PopulateRunningAppsCombo();

            SmartInputAppRulesCaption.Text = $"应用规则（{s.SmartInputAppRules.Count} 条）";
            SmartInputDomainRulesCaption.Text = $"浏览器域名 / 关键词规则（{s.SmartInputDomainRules.Count} 条）";

            ImeAppRulesContainer.Children.Clear();
            bool firstApp = true;
            foreach (var rule in s.SmartInputAppRules)
            {
                if (!firstApp) ImeAppRulesContainer.Children.Add(new Border { Style = (Style)FindResource("RowDivider") });
                firstApp = false;

                string procKey = rule.ProcessName;
                bool isZh = rule.Target == InputTargetLanguage.Chinese;
                var row = new Grid();
                var left = new StackPanel { Margin = new Thickness(0, 0, 128, 0) };
                left.Children.Add(new TextBlock
                {
                    Text = string.IsNullOrWhiteSpace(rule.DisplayName) ? rule.ProcessName : rule.DisplayName,
                    Style = (Style)FindResource("RowTitle")
                });
                left.Children.Add(new TextBlock
                {
                    Text = $"{rule.ProcessName}.exe",
                    Style = (Style)FindResource("RowSubtitle")
                });
                row.Children.Add(left);

                var actions = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Center
                };
                var langBtn = new Button
                {
                    Content = isZh ? "中文" : "英文",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = 24,
                    Padding = new Thickness(10, 0, 10, 0),
                    Margin = new Thickness(0, 0, 6, 0),
                    Background = new SolidColorBrush(isZh ? Color.FromArgb(46, 245, 158, 11) : Color.FromArgb(46, 56, 189, 248)),
                    Foreground = new SolidColorBrush(isZh ? Color.FromRgb(251, 191, 36) : Color.FromRgb(125, 211, 252)),
                    FontWeight = FontWeights.SemiBold
                };
                langBtn.Click += (_, _) =>
                {
                    var item = s.SmartInputAppRules?.FirstOrDefault(r => string.Equals(r.ProcessName, procKey, StringComparison.OrdinalIgnoreCase));
                    if (item != null)
                    {
                        item.Target = item.Target == InputTargetLanguage.Chinese ? InputTargetLanguage.English : InputTargetLanguage.Chinese;
                        SettingsService.Shared.Save();
                        RefreshInputSourceSection();
                    }
                };
                actions.Children.Add(langBtn);

                var delBtn = new Button
                {
                    Content = "删除",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = 24,
                    Padding = new Thickness(8, 0, 8, 0),
                    Background = new SolidColorBrush(Color.FromArgb(32, 239, 68, 68)),
                    Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113))
                };
                delBtn.Click += (_, _) =>
                {
                    s.SmartInputAppRules?.RemoveAll(r => string.Equals(r.ProcessName, procKey, StringComparison.OrdinalIgnoreCase));
                    SettingsService.Shared.Save();
                    RefreshInputSourceSection();
                };
                actions.Children.Add(delBtn);

                row.Children.Add(actions);
                ImeAppRulesContainer.Children.Add(row);
            }

            ImeDomainRulesContainer.Children.Clear();
            bool firstDom = true;
            foreach (var rule in s.SmartInputDomainRules)
            {
                if (!firstDom) ImeDomainRulesContainer.Children.Add(new Border { Style = (Style)FindResource("RowDivider") });
                firstDom = false;

                string patKey = rule.Pattern;
                bool isZh = rule.Target == InputTargetLanguage.Chinese;
                var row = new Grid();
                row.Children.Add(new TextBlock
                {
                    Text = rule.Pattern,
                    Style = (Style)FindResource("RowTitle"),
                    Margin = new Thickness(0, 0, 128, 0)
                });

                var actions = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Center
                };
                var langBtn = new Button
                {
                    Content = isZh ? "中文" : "英文",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = 24,
                    Padding = new Thickness(10, 0, 10, 0),
                    Margin = new Thickness(0, 0, 6, 0),
                    Background = new SolidColorBrush(isZh ? Color.FromArgb(46, 245, 158, 11) : Color.FromArgb(46, 56, 189, 248)),
                    Foreground = new SolidColorBrush(isZh ? Color.FromRgb(251, 191, 36) : Color.FromRgb(125, 211, 252)),
                    FontWeight = FontWeights.SemiBold
                };
                langBtn.Click += (_, _) =>
                {
                    var item = s.SmartInputDomainRules?.FirstOrDefault(r => string.Equals(r.Pattern, patKey, StringComparison.OrdinalIgnoreCase));
                    if (item != null)
                    {
                        item.Target = item.Target == InputTargetLanguage.Chinese ? InputTargetLanguage.English : InputTargetLanguage.Chinese;
                        SettingsService.Shared.Save();
                        RefreshInputSourceSection();
                    }
                };
                actions.Children.Add(langBtn);

                var delBtn = new Button
                {
                    Content = "删除",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = 24,
                    Padding = new Thickness(8, 0, 8, 0),
                    Background = new SolidColorBrush(Color.FromArgb(32, 239, 68, 68)),
                    Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113))
                };
                delBtn.Click += (_, _) =>
                {
                    s.SmartInputDomainRules?.RemoveAll(r => string.Equals(r.Pattern, patKey, StringComparison.OrdinalIgnoreCase));
                    SettingsService.Shared.Save();
                    RefreshInputSourceSection();
                };
                actions.Children.Add(delBtn);

                row.Children.Add(actions);
                ImeDomainRulesContainer.Children.Add(row);
            }
        }

        private void PopulateRunningAppsCombo()
        {
            string? prev = RunningAppPickerCombo.SelectedItem as string;
            RunningAppPickerCombo.Items.Clear();
            var apps = InputSourceService.Shared.GetRunningVisibleApps();
            foreach (var app in apps)
            {
                RunningAppPickerCombo.Items.Add(app.ProcessName);
            }
            if (!string.IsNullOrEmpty(prev))
            {
                SelectStringItem(RunningAppPickerCombo, prev);
            }
            else if (RunningAppPickerCombo.Items.Count > 0)
            {
                RunningAppPickerCombo.SelectedIndex = 0;
            }
        }

        private void OnPreviewImeZhClick(object sender, RoutedEventArgs e) =>
            InputSourceService.Shared.PreviewHud(InputTargetLanguage.Chinese);

        private void OnPreviewImeEnClick(object sender, RoutedEventArgs e) =>
            InputSourceService.Shared.PreviewHud(InputTargetLanguage.English);

        private void OnRefreshRunningAppsClick(object sender, RoutedEventArgs e) =>
            PopulateRunningAppsCombo();

        private void OnResetImeRulesClick(object sender, RoutedEventArgs e)
        {
            InputSourceService.Shared.ResetDefaultRules();
            RefreshInputSourceSection();
        }

        private void OnAddImeAppRuleClick(object sender, RoutedEventArgs e)
        {
            string? proc = RunningAppPickerCombo.SelectedItem as string;
            if (string.IsNullOrWhiteSpace(proc)) return;
            var target = NewAppTargetCombo.SelectedIndex == 1 ? InputTargetLanguage.Chinese : InputTargetLanguage.English;
            var s = SettingsService.Shared.Current;
            s.SmartInputAppRules ??= InputAppRule.CreateDefaultRules();
            var existing = s.SmartInputAppRules.FirstOrDefault(r => string.Equals(r.ProcessName, proc, StringComparison.OrdinalIgnoreCase));
            if (existing != null)
            {
                existing.Target = target;
            }
            else
            {
                s.SmartInputAppRules.Insert(0, new InputAppRule
                {
                    ProcessName = proc,
                    DisplayName = proc,
                    Target = target
                });
            }
            SettingsService.Shared.Save();
            RefreshInputSourceSection();
        }

        private void OnAddImeDomainRuleClick(object sender, RoutedEventArgs e)
        {
            string pat = NewDomainPatternBox.Text.Trim().ToLowerInvariant();
            if (string.IsNullOrWhiteSpace(pat)) return;
            var target = NewDomainTargetCombo.SelectedIndex == 1 ? InputTargetLanguage.Chinese : InputTargetLanguage.English;
            var s = SettingsService.Shared.Current;
            s.SmartInputDomainRules ??= InputDomainRule.CreateDefaultRules();
            var existing = s.SmartInputDomainRules.FirstOrDefault(r => string.Equals(r.Pattern, pat, StringComparison.OrdinalIgnoreCase));
            if (existing != null)
            {
                existing.Target = target;
            }
            else
            {
                s.SmartInputDomainRules.Insert(0, new InputDomainRule
                {
                    Pattern = pat,
                    Target = target
                });
            }
            NewDomainPatternBox.Text = "";
            SettingsService.Shared.Save();
            RefreshInputSourceSection();
        }

        // MARK: - AI Quota Settings Section

        private void OnAiQuotaMasterToggleChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading || !IsLoaded) return;
            bool enabled = AiQuotaEnabledToggle.IsChecked == true;
            AiQuotaOptionsGroup.Visibility = enabled ? Visibility.Visible : Visibility.Collapsed;
            CommitAllSettings();
            if (enabled)
            {
                RefreshAiQuotaSection();
            }
        }

        private void OnAiEdgeHudToggleChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading || !IsLoaded) return;
            AiEdgeHudOptionsGroup.Visibility = AiEdgeHudEnabledToggle.IsChecked == true ? Visibility.Visible : Visibility.Collapsed;
            CommitAllSettings();
        }

        private void OnOpenAiStatisticsClick(object sender, RoutedEventArgs e)
        {
            AiUsageStatisticsWindow.ShowOrActivate();
        }

        private async void OnAiQuotaRefreshAllSettingsClick(object sender, RoutedEventArgs e)
        {
            AiQuotaRefreshAllBtn.IsEnabled = false;
            AiQuotaSettingsStatusText.Text = "正在刷新全部已启用平台…";
            try
            {
                await AiQuotaService.Shared.RefreshNowAsync(force: true);
            }
            finally
            {
                AiQuotaRefreshAllBtn.IsEnabled = true;
                RefreshAiQuotaSection();
            }
        }

        private void RefreshAiQuotaSection()
        {
            var s = SettingsService.Shared.Current;
            AiQuotaOptionsGroup.Visibility = s.AiQuotaEnabled ? Visibility.Visible : Visibility.Collapsed;
            var last = AiQuotaService.Shared.LastUpdatedUtc;
            AiQuotaSettingsStatusText.Text = last.HasValue
                ? $"上次更新：{last.Value.ToLocalTime():HH:mm:ss}"
                : "尚未刷新";

            AiQuotaProvidersPanel.Children.Clear();
            var configs = AiQuotaService.Shared.GetConfigsSnapshot();

            for (int i = 0; i < configs.Count; i++)
            {
                var cfg = configs[i];
                var meta = AiQuotaService.GetMeta(cfg.ProviderId);
                if (meta == null) continue;
                string pid = cfg.ProviderId;
                int idx = i;

                var block = new StackPanel();
                if (i > 0)
                {
                    block.Children.Add(new Border
                    {
                        Height = 1,
                        Background = new SolidColorBrush(Color.FromArgb(18, 255, 255, 255)),
                        Margin = new Thickness(0, 9, 0, 9)
                    });
                }

                // Header row: Color dot + Name + Category badge + Up/Down + Enable toggle
                var header = new Grid();
                header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var titleStack = new StackPanel();
                var nameRow = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                var brandIcon = AiQuotaService.BuildProviderIconElement(pid, AiQuotaService.GetBrandColor(pid), 14.5);
                brandIcon.Margin = new Thickness(0, 0, 7, 0);
                nameRow.Children.Add(brandIcon);
                nameRow.Children.Add(new TextBlock
                {
                    Text = meta.DisplayName,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 12,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Brushes.White,
                    VerticalAlignment = VerticalAlignment.Center
                });
                nameRow.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(6),
                    Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                    Padding = new Thickness(6, 1, 6, 1),
                    Margin = new Thickness(7, 0, 0, 0),
                    Child = new TextBlock
                    {
                        Text = meta.CategoryLabel,
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 9.5,
                        Foreground = new SolidColorBrush(Color.FromArgb(175, 255, 255, 255))
                    }
                });
                titleStack.Children.Add(nameRow);
                titleStack.Children.Add(new TextBlock
                {
                    Text = meta.SetupHint,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10,
                    Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                    Margin = new Thickness(0, 2, 10, 0),
                    TextWrapping = TextWrapping.Wrap
                });
                Grid.SetColumn(titleStack, 0);
                header.Children.Add(titleStack);

                var rightCtrl = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                var upBtn = new Button
                {
                    Content = "↑",
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 22,
                    Height = 22,
                    FontSize = 10,
                    IsEnabled = idx > 0,
                    ToolTip = "上移"
                };
                upBtn.Click += (_, _) => { AiQuotaService.Shared.MoveProvider(pid, -1); RefreshAiQuotaSection(); };
                var downBtn = new Button
                {
                    Content = "↓",
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 22,
                    Height = 22,
                    FontSize = 10,
                    Margin = new Thickness(4, 0, 8, 0),
                    IsEnabled = idx < configs.Count - 1,
                    ToolTip = "下移"
                };
                downBtn.Click += (_, _) => { AiQuotaService.Shared.MoveProvider(pid, +1); RefreshAiQuotaSection(); };

                var toggle = new CheckBox
                {
                    Style = (Style)FindResource("NotchToggleSwitch"),
                    IsChecked = cfg.Enabled
                };
                toggle.Checked += (_, _) => AiQuotaService.Shared.SetProviderEnabled(pid, true);
                toggle.Unchecked += (_, _) => AiQuotaService.Shared.SetProviderEnabled(pid, false);

                rightCtrl.Children.Add(upBtn);
                rightCtrl.Children.Add(downBtn);
                rightCtrl.Children.Add(toggle);
                Grid.SetColumn(rightCtrl, 1);
                header.Children.Add(rightCtrl);
                block.Children.Add(header);

                var feedbackText = new TextBlock
                {
                    Text = "",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10,
                    Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252)),
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 8, 0)
                };

                if (meta.SupportsMultiAccount)
                {
                    var acctList = AiQuotaService.Shared.GetProviderAccountsSnapshot(pid);
                    for (int ai = 0; ai < acctList.Count; ai++)
                    {
                        var acct = acctList[ai];
                        var acctRow = new Grid { Margin = new Thickness(0, 5, 0, 0) };
                        acctRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                        acctRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                        string displayName = string.IsNullOrWhiteSpace(acct.Label) ? acct.Email : acct.Label;
                        acctRow.Children.Add(new TextBlock
                        {
                            Text = $"{ai + 1}. {displayName}",
                            ToolTip = acct.Email,
                            TextTrimming = TextTrimming.CharacterEllipsis,
                            FontFamily = (FontFamily)FindResource("NotchFont"),
                            FontSize = 10.5,
                            Foreground = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255)),
                            VerticalAlignment = VerticalAlignment.Center
                        });

                        var acctOps = new StackPanel { Orientation = Orientation.Horizontal };
                        string capturedId = acct.Id;
                        string capturedLabel = displayName;
                        var renameBtn = new Button
                        {
                            Content = "改名",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 20,
                            Padding = new Thickness(6, 0, 6, 0),
                            FontSize = 9.5,
                            Margin = new Thickness(0, 0, 3, 0)
                        };
                        renameBtn.Click += (_, _) =>
                        {
                            var dlg = new Window
                            {
                                Title = "重命名账号备注",
                                Width = 320,
                                Height = 140,
                                WindowStartupLocation = WindowStartupLocation.CenterOwner,
                                Owner = this,
                                ResizeMode = ResizeMode.NoResize,
                                Background = new SolidColorBrush(Color.FromRgb(20, 22, 28))
                            };
                            var panel = new StackPanel { Margin = new Thickness(14) };
                            var box = new TextBox { Text = capturedLabel, Margin = new Thickness(0, 0, 0, 10), Padding = new Thickness(6, 4, 6, 4) };
                            var rowBtns = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
                            var cancel = new Button { Content = "取消", Padding = new Thickness(10, 3, 10, 3), Margin = new Thickness(0, 0, 6, 0) };
                            cancel.Click += (_, _) => dlg.Close();
                            var save = new Button { Content = "保存", Padding = new Thickness(10, 3, 10, 3), IsDefault = true };
                            save.Click += (_, _) =>
                            {
                                AiQuotaService.Shared.RenameProviderAccount(pid, capturedId, box.Text);
                                dlg.Close();
                                RefreshAiQuotaSection();
                            };
                            rowBtns.Children.Add(cancel);
                            rowBtns.Children.Add(save);
                            panel.Children.Add(box);
                            panel.Children.Add(rowBtns);
                            dlg.Content = panel;
                            box.SelectAll();
                            box.Focus();
                            dlg.ShowDialog();
                        };
                        acctOps.Children.Add(renameBtn);
                        if (acctList.Count > 1)
                        {
                            var aUp = new Button
                            {
                                Content = "↑",
                                Style = (Style)FindResource("NotchPillButton"),
                                Height = 20,
                                Padding = new Thickness(5, 0, 5, 0),
                                FontSize = 9.5,
                                IsEnabled = ai > 0,
                                Margin = new Thickness(0, 0, 3, 0)
                            };
                            aUp.Click += (_, _) => { AiQuotaService.Shared.MoveProviderAccount(pid, capturedId, -1); RefreshAiQuotaSection(); };
                            acctOps.Children.Add(aUp);

                            var aDown = new Button
                            {
                                Content = "↓",
                                Style = (Style)FindResource("NotchPillButton"),
                                Height = 20,
                                Padding = new Thickness(5, 0, 5, 0),
                                FontSize = 9.5,
                                IsEnabled = ai < acctList.Count - 1,
                                Margin = new Thickness(0, 0, 5, 0)
                            };
                            aDown.Click += (_, _) => { AiQuotaService.Shared.MoveProviderAccount(pid, capturedId, 1); RefreshAiQuotaSection(); };
                            acctOps.Children.Add(aDown);
                        }

                        var rmBtn = new Button
                        {
                            Content = "移除",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 20,
                            Padding = new Thickness(7, 0, 7, 0),
                            FontSize = 9.5,
                            Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113))
                        };
                        rmBtn.Click += (_, _) => { AiQuotaService.Shared.RemoveProviderAccount(pid, capturedId); RefreshAiQuotaSection(); };
                        acctOps.Children.Add(rmBtn);
                        Grid.SetColumn(acctOps, 1);
                        acctRow.Children.Add(acctOps);
                        block.Children.Add(acctRow);
                    }

                    // Action toolbar (Browser OAuth / Local Import)
                    var quickBar = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 6, 0, 0) };
                    if (string.Equals(pid, "codex", StringComparison.OrdinalIgnoreCase))
                    {
                        var oauthBtn = new Button
                        {
                            Content = "浏览器登录添加",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 23,
                            Padding = new Thickness(9, 0, 9, 0),
                            Margin = new Thickness(0, 0, 6, 0)
                        };
                        oauthBtn.Click += async (_, _) =>
                        {
                            oauthBtn.IsEnabled = false;
                            feedbackText.Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252));
                            feedbackText.Text = "请在浏览器完成 OpenAI 授权…";
                            var (ok, msg) = await AiQuotaService.Shared.StartCodexOAuthLoginAsync();
                            oauthBtn.IsEnabled = true;
                            feedbackText.Foreground = new SolidColorBrush(ok ? Color.FromRgb(74, 222, 128) : Color.FromRgb(251, 146, 60));
                            feedbackText.Text = msg;
                            if (ok)
                            {
                                RefreshAiQuotaSection();
                                await AiQuotaService.Shared.TestSingleProviderAsync(pid);
                            }
                        };
                        quickBar.Children.Add(oauthBtn);
                    }
                    else if (string.Equals(pid, "claude", StringComparison.OrdinalIgnoreCase))
                    {
                        var claudeOAuthBtn = new Button
                        {
                            Content = "浏览器登录添加",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 23,
                            Padding = new Thickness(9, 0, 9, 0),
                            Margin = new Thickness(0, 0, 6, 0)
                        };
                        claudeOAuthBtn.Click += (_, _) =>
                        {
                            var sess = AiQuotaService.Shared.BeginClaudeOAuthPkce();
                            if (sess.HasValue)
                            {
                                _claudeOAuthSession = sess.Value;
                                RefreshAiQuotaSection();
                            }
                            else
                            {
                                feedbackText.Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60));
                                feedbackText.Text = "无法打开浏览器";
                            }
                        };
                        quickBar.Children.Add(claudeOAuthBtn);
                    }

                    if (pid is "codex" or "claude" or "gemini" or "copilot")
                    {
                        var importBtn = new Button
                        {
                            Content = "导入本机账号",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 23,
                            Padding = new Thickness(9, 0, 9, 0),
                            Margin = new Thickness(0, 0, 6, 0)
                        };
                        importBtn.Click += async (_, _) =>
                        {
                            var (ok, msg) = await AiQuotaService.Shared.ImportLocalProviderAccountAsync(pid);
                            feedbackText.Foreground = new SolidColorBrush(ok ? Color.FromRgb(74, 222, 128) : Color.FromRgb(251, 146, 60));
                            feedbackText.Text = msg;
                            if (ok)
                            {
                                RefreshAiQuotaSection();
                                await AiQuotaService.Shared.TestSingleProviderAsync(pid);
                            }
                        };
                        quickBar.Children.Add(importBtn);
                    }
                    if (quickBar.Children.Count > 0)
                        block.Children.Add(quickBar);

                    if (string.Equals(pid, "claude", StringComparison.OrdinalIgnoreCase) && _claudeOAuthSession.HasValue)
                    {
                        var sess = _claudeOAuthSession.Value;
                        var codeRow = new Grid { Margin = new Thickness(0, 6, 0, 0) };
                        codeRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(95) });
                        codeRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                        codeRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                        var lblBox = new TextBox
                        {
                            Style = (Style)FindResource("NotchTextBox"),
                            Height = 25,
                            ToolTip = "账号备注（可选）",
                            Margin = new Thickness(0, 0, 5, 0)
                        };
                        var codeBox = new TextBox
                        {
                            Style = (Style)FindResource("NotchTextBox"),
                            Height = 25,
                            ToolTip = "粘贴浏览器返回的 Claude 授权码（code#state）"
                        };
                        var bindBtn = new Button
                        {
                            Content = "确认绑定",
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 25,
                            Padding = new Thickness(9, 0, 9, 0),
                            Margin = new Thickness(6, 0, 0, 0)
                        };
                        bindBtn.Click += async (_, _) =>
                        {
                            bindBtn.IsEnabled = false;
                            var (ok, msg) = await AiQuotaService.Shared.CompleteClaudeOAuthPkceAsync(codeBox.Text ?? "", sess.Verifier, sess.State, lblBox.Text ?? "");
                            bindBtn.IsEnabled = true;
                            feedbackText.Foreground = new SolidColorBrush(ok ? Color.FromRgb(74, 222, 128) : Color.FromRgb(251, 146, 60));
                            feedbackText.Text = msg;
                            if (ok)
                            {
                                _claudeOAuthSession = null;
                                RefreshAiQuotaSection();
                                await AiQuotaService.Shared.TestSingleProviderAsync(pid);
                            }
                        };
                        Grid.SetColumn(lblBox, 0);
                        Grid.SetColumn(codeBox, 1);
                        Grid.SetColumn(bindBtn, 2);
                        codeRow.Children.Add(lblBox);
                        codeRow.Children.Add(codeBox);
                        codeRow.Children.Add(bindBtn);
                        block.Children.Add(codeRow);
                    }

                    // Manual credential add row (label + secret)
                    var addAcctRow = new Grid { Margin = new Thickness(0, 6, 0, 0) };
                    if (!string.Equals(pid, "antigravity", StringComparison.OrdinalIgnoreCase))
                        addAcctRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(95) });
                    addAcctRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    addAcctRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                    TextBox? acctLabelBox = null;
                    int credCol = 0;
                    if (!string.Equals(pid, "antigravity", StringComparison.OrdinalIgnoreCase))
                    {
                        acctLabelBox = new TextBox
                        {
                            Style = (Style)FindResource("NotchTextBox"),
                            Height = 25,
                            ToolTip = "账号名 / 备注（可选）",
                            Margin = new Thickness(0, 0, 5, 0)
                        };
                        Grid.SetColumn(acctLabelBox, 0);
                        addAcctRow.Children.Add(acctLabelBox);
                        credCol = 1;
                    }

                    var jsonBox = new PasswordBox
                    {
                        Style = (Style)FindResource("NotchPasswordBox"),
                        Height = 25,
                        ToolTip = pid switch
                        {
                            "antigravity" => "粘贴 Antigravity OAuth JSON 凭据以添加多个账号",
                            "codex" => "粘贴另一个 Codex 账号的 auth.json",
                            "claude" => "粘贴另一个 Claude OAuth Token 或 .credentials.json",
                            "gemini" => "粘贴另一个 Gemini CLI 的 oauth_creds.json",
                            "copilot" => "粘贴另一个 GitHub Copilot Token",
                            "cursor" => "粘贴另一个 Cursor Cookie 或 WorkosCursorSessionToken",
                            _ => "粘贴账号凭据"
                        }
                    };
                    Grid.SetColumn(jsonBox, credCol);
                    addAcctRow.Children.Add(jsonBox);
                    var addAcctBtn = new Button
                    {
                        Content = "添加账号",
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 25,
                        Padding = new Thickness(9, 0, 9, 0),
                        Margin = new Thickness(6, 0, 0, 0)
                    };
                    addAcctBtn.Click += async (_, _) =>
                    {
                        var (addedOk, addMsg) = AiQuotaService.Shared.AddProviderAccountFromCredential(pid, acctLabelBox?.Text ?? "", jsonBox.Password ?? "");
                        if (!addedOk)
                        {
                            feedbackText.Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60));
                            feedbackText.Text = addMsg;
                            return;
                        }
                        RefreshAiQuotaSection();
                        await AiQuotaService.Shared.TestSingleProviderAsync(pid);
                    };
                    Grid.SetColumn(addAcctBtn, credCol + 1);
                    addAcctRow.Children.Add(addAcctBtn);
                    block.Children.Add(addAcctRow);
                }

                TextBox? baseUrlBox = null;
                if (meta.RequiresBaseUrl)
                {
                    var urlRow = new Grid { Margin = new Thickness(0, 6, 0, 0) };
                    urlRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    urlRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                    baseUrlBox = new TextBox
                    {
                        Style = (Style)FindResource("NotchTextBox"),
                        Height = 25,
                        Text = cfg.BaseUrl ?? "",
                        ToolTip = "填写中转站 Base URL（如 https://api.example.com）"
                    };
                    Grid.SetColumn(baseUrlBox, 0);
                    urlRow.Children.Add(baseUrlBox);

                    var saveUrlBtn = new Button
                    {
                        Content = "保存地址",
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 25,
                        Padding = new Thickness(9, 0, 9, 0),
                        Margin = new Thickness(6, 0, 0, 0)
                    };
                    saveUrlBtn.Click += (_, _) =>
                    {
                        AiQuotaService.Shared.SetProviderBaseUrl(pid, baseUrlBox.Text ?? "");
                        feedbackText.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                        feedbackText.Text = "已保存地址";
                    };
                    Grid.SetColumn(saveUrlBtn, 1);
                    urlRow.Children.Add(saveUrlBtn);
                    block.Children.Add(urlRow);
                }

                PasswordBox? keyBox = null;
                if (meta.RequiresApiKey || meta.SupportsOptionalCookie || meta.SupportsOptionalToken)
                {
                    var keyRow = new Grid { Margin = new Thickness(0, 6, 0, 0) };
                    keyRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    keyRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                    keyBox = new PasswordBox
                    {
                        Style = (Style)FindResource("NotchPasswordBox"),
                        Height = 26,
                        Password = AiQuotaService.Shared.GetApiKey(pid),
                        ToolTip = meta.SupportsOptionalCookie
                            ? $"粘贴 {meta.DisplayName} 的 Cookie"
                            : (meta.SupportsOptionalToken ? "可选：留空自动探测，或粘贴 GitHub Token" : $"粘贴 {meta.DisplayName} API Key")
                    };
                    Grid.SetColumn(keyBox, 0);
                    keyRow.Children.Add(keyBox);

                    var saveKeyBtn = new Button
                    {
                        Content = meta.SupportsOptionalCookie ? "保存 Cookie" : "保存密钥",
                        Style = (Style)FindResource("NotchPillButton"),
                        Height = 26,
                        Padding = new Thickness(10, 0, 10, 0),
                        Margin = new Thickness(6, 0, 0, 0)
                    };
                    saveKeyBtn.Click += async (_, _) =>
                    {
                        if (baseUrlBox != null)
                        {
                            AiQuotaService.Shared.SetProviderBaseUrl(pid, baseUrlBox.Text ?? "");
                        }
                        AiQuotaService.Shared.SetApiKey(pid, keyBox.Password ?? "");
                        feedbackText.Text = "正在验证…";
                        var (ok, msg) = await AiQuotaService.Shared.TestSingleProviderAsync(pid);
                        feedbackText.Foreground = new SolidColorBrush(ok ? Color.FromRgb(74, 222, 128) : Color.FromRgb(251, 146, 60));
                        feedbackText.Text = msg;
                    };
                    Grid.SetColumn(saveKeyBtn, 1);
                    keyRow.Children.Add(saveKeyBtn);
                    block.Children.Add(keyRow);
                }

                // Bottom options row: Region / Budget + Feedback + Test button
                var optRow = new Grid { Margin = new Thickness(0, 6, 0, 0) };
                optRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                optRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var leftOpts = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                if (meta.SupportsRegion)
                {
                    var regionCombo = new ComboBox
                    {
                        Style = (Style)FindResource("NotchComboBox"),
                        Width = 116,
                        Height = 24,
                        Margin = new Thickness(0, 0, 8, 0)
                    };
                    regionCombo.Items.Add(new ComboBoxItem { Content = "中国大陆 (.cn)", Tag = "cn" });
                    regionCombo.Items.Add(new ComboBoxItem { Content = "国际版 (Global)", Tag = "global" });
                    regionCombo.SelectedIndex = string.Equals(cfg.Region, "global", StringComparison.OrdinalIgnoreCase) ? 1 : 0;
                    regionCombo.SelectionChanged += (_, _) =>
                    {
                        AiQuotaService.Shared.SetProviderRegion(pid, regionCombo.SelectedIndex == 1 ? "global" : "cn");
                    };
                    leftOpts.Children.Add(regionCombo);
                }

                if (meta.IsBalanceBased)
                {
                    leftOpts.Children.Add(new TextBlock
                    {
                        Text = "满环参考：",
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 10,
                        Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                        VerticalAlignment = VerticalAlignment.Center
                    });
                    var budgetBox = new TextBox
                    {
                        Style = (Style)FindResource("NotchTextBox"),
                        Width = 58,
                        Height = 24,
                        Text = cfg.BudgetReference.ToString("0", CultureInfo.InvariantCulture)
                    };
                    budgetBox.LostFocus += (_, _) =>
                    {
                        if (double.TryParse(budgetBox.Text.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out double v) && v >= 1)
                            AiQuotaService.Shared.SetProviderBudget(pid, v);
                    };
                    leftOpts.Children.Add(budgetBox);
                }
                Grid.SetColumn(leftOpts, 0);
                optRow.Children.Add(leftOpts);

                var rightOpts = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                rightOpts.Children.Add(feedbackText);
                var testBtn = new Button
                {
                    Content = "测试连接",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = 23,
                    Padding = new Thickness(9, 0, 9, 0),
                    FontSize = 10
                };
                testBtn.Click += async (_, _) =>
                {
                    if (baseUrlBox != null)
                    {
                        AiQuotaService.Shared.SetProviderBaseUrl(pid, baseUrlBox.Text ?? "");
                    }
                    if (keyBox != null)
                    {
                        AiQuotaService.Shared.SetApiKey(pid, keyBox.Password ?? "");
                    }
                    testBtn.IsEnabled = false;
                    feedbackText.Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252));
                    feedbackText.Text = "测试中…";
                    try
                    {
                        var (ok, msg) = await AiQuotaService.Shared.TestSingleProviderAsync(pid);
                        feedbackText.Foreground = new SolidColorBrush(ok ? Color.FromRgb(74, 222, 128) : Color.FromRgb(251, 146, 60));
                        feedbackText.Text = msg;
                    }
                    finally
                    {
                        testBtn.IsEnabled = true;
                    }
                };
                rightOpts.Children.Add(testBtn);
                Grid.SetColumn(rightOpts, 1);
                optRow.Children.Add(rightOpts);

                block.Children.Add(optRow);
                AiQuotaProvidersPanel.Children.Add(block);
            }
        }

        // MARK: - Live Activity Local API & GitHub CI Monitor Settings (Phase 2)

        private void OnLiveActivityApiToggleChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading) return;
            bool enabled = LiveActivityApiEnabledToggle.IsChecked == true;
            SettingsService.Shared.Current.LiveActivityApiEnabled = enabled;
            SettingsService.Shared.Save();
            if (enabled)
            {
                LocalLiveActivityServer.Shared.StartIfEnabled();
            }
            else
            {
                LocalLiveActivityServer.Shared.Stop();
            }
            RefreshLiveActivitySection();
        }

        private void OnLiveActivitySelfTestClick(object sender, RoutedEventArgs e)
        {
            LocalLiveActivityServer.Shared.SendSelfTestActivity();
            RefreshLiveActivitySection();
        }

        private void OnLiveActivityCopyCmdClick(object sender, RoutedEventArgs e)
        {
            try
            {
                Clipboard.SetText(LocalLiveActivityServer.Shared.BuildSamplePowerShellCommand());
                LiveActivityCopyCmdBtn.Content = "已复制 ✓";
            }
            catch { }
        }

        private void OnGitHubCiToggleChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading) return;
            bool enabled = GitHubCiEnabledToggle.IsChecked == true;
            SettingsService.Shared.Current.GitHubCiMonitorEnabled = enabled;
            SettingsService.Shared.Save();
            if (enabled)
            {
                GitHubCiMonitorService.Shared.StartIfEnabled();
            }
            else
            {
                GitHubCiMonitorService.Shared.Stop();
            }
            RefreshLiveActivitySection();
        }

        private void OnGitHubCiSavePatClick(object sender, RoutedEventArgs e)
        {
            string pat = GitHubCiPatBox.Password ?? "";
            if (string.IsNullOrWhiteSpace(pat)) return;
            GitHubCiMonitorService.Shared.SaveCustomPat(pat);
            GitHubCiPatBox.Clear();
            RefreshLiveActivitySection();
        }

        private void OnGitHubCiClearPatClick(object sender, RoutedEventArgs e)
        {
            GitHubCiMonitorService.Shared.ClearCustomPat();
            RefreshLiveActivitySection();
        }

        private void OnGitHubCiAddRepoClick(object sender, RoutedEventArgs e)
        {
            if (GitHubCiMonitorService.Shared.AddRepo(GitHubCiRepoInput.Text ?? ""))
            {
                GitHubCiRepoInput.Text = "";
                RefreshLiveActivitySection();
            }
        }

        private void OnGitHubCiQuickAddLingYuClick(object sender, RoutedEventArgs e)
        {
            GitHubCiMonitorService.Shared.AddRepo("qinai1112/LingYu");
            RefreshLiveActivitySection();
        }

        private async void OnGitHubCiTestClick(object sender, RoutedEventArgs e)
        {
            GitHubCiTestBtn.IsEnabled = false;
            GitHubCiStatusText.Text = "正在检测 GitHub 连接…";
            try
            {
                string result = await GitHubCiMonitorService.Shared.TestConnectionAsync();
                GitHubCiStatusText.Text = result;
            }
            finally
            {
                GitHubCiTestBtn.IsEnabled = true;
                RefreshLiveActivitySection();
            }
        }

        private void OnGitHubCiWakeClick(object sender, RoutedEventArgs e)
        {
            GitHubCiMonitorService.Shared.WakeNow();
            RefreshLiveActivitySection();
        }

        private void OnCodingAgentToggleChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading) return;
            bool enabled = CodingAgentEnabledToggle.IsChecked == true;
            SettingsService.Shared.Current.CodingAgentMonitorEnabled = enabled;
            SettingsService.Shared.Save();
            if (enabled) CodingAgentMonitorService.Shared.StartIfEnabled();
            else CodingAgentMonitorService.Shared.Stop();
            RefreshLiveActivitySection();
        }

        private void OnInstallClaudeHooksClick(object sender, RoutedEventArgs e)
        {
            bool includeApproval = ClaudeApprovalToggle.IsChecked == true;
            SettingsService.Shared.Current.ClaudeInlineApprovalEnabled = includeApproval;
            SettingsService.Shared.Save();
            string msg = CodingAgentMonitorService.Shared.InstallClaudeHooks(includeApproval);
            RefreshLiveActivitySection();
            ClaudeHooksStatusText.Text = msg;
        }

        private void OnUninstallClaudeHooksClick(object sender, RoutedEventArgs e)
        {
            string msg = CodingAgentMonitorService.Shared.UninstallClaudeHooks();
            RefreshLiveActivitySection();
            ClaudeHooksStatusText.Text = msg;
        }

        private void OnCopyLyrunCmdClick(object sender, RoutedEventArgs e)
        {
            try
            {
                Clipboard.SetText(LongTaskWrapperService.SampleUsageCommand);
                CopyLyrunCmdBtn.Content = "已复制 ✓";
                var reset = new System.Windows.Threading.DispatcherTimer { Interval = TimeSpan.FromSeconds(1.8) };
                reset.Tick += (_, _) => { reset.Stop(); CopyLyrunCmdBtn.Content = "复制示例"; };
                reset.Start();
            }
            catch { }
        }

        private void OnInstallLongTaskWrapperClick(object sender, RoutedEventArgs e)
        {
            string msg = LongTaskWrapperService.Install();
            RefreshLiveActivitySection();
            LongTaskWrapperStatusText.Text = msg;
        }

        private void OnUninstallLongTaskWrapperClick(object sender, RoutedEventArgs e)
        {
            string msg = LongTaskWrapperService.Uninstall();
            RefreshLiveActivitySection();
            LongTaskWrapperStatusText.Text = msg;
        }

        private void RefreshLiveActivitySection()
        {
            var s = SettingsService.Shared.Current;
            LiveActivityApiOptionsGroup.Visibility = s.LiveActivityApiEnabled ? Visibility.Visible : Visibility.Collapsed;
            var api = LocalLiveActivityServer.Shared;
            if (!s.LiveActivityApiEnabled)
            {
                LiveActivityApiStatusText.Text = "已关闭（0 占用）";
            }
            else if (api.IsRunning)
            {
                string fileHint = api.DiscoveryFileWritten ? " · ~/.lingyu/api.json 已写入" : "";
                LiveActivityApiStatusText.Text = $"监听中：127.0.0.1:{api.ActivePort}{fileHint}";
            }
            else
            {
                LiveActivityApiStatusText.Text = string.IsNullOrEmpty(api.LastError) ? "未启动" : api.LastError;
            }

            GitHubCiOptionsGroup.Visibility = s.GitHubCiMonitorEnabled ? Visibility.Visible : Visibility.Collapsed;
            var ci = GitHubCiMonitorService.Shared;
            GitHubCiAuthSourceText.Text = ci.AuthSourceLabel;
            GitHubCiClearPatBtn.Visibility = ci.HasCustomPat ? Visibility.Visible : Visibility.Collapsed;
            GitHubCiStatusText.Text = ci.LastStatusMessage;

            GitHubCiReposPanel.Children.Clear();
            foreach (string repo in ci.GetParsedRepos())
            {
                var row = new Grid { Margin = new Thickness(0, 3, 0, 3) };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var txt = new TextBlock
                {
                    Text = repo,
                    Foreground = Brushes.White,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = 11.5,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(txt, 0);
                row.Children.Add(txt);

                var rm = new Button
                {
                    Content = "移除",
                    Style = (Style)FindResource("NotchPillButton"),
                    Height = 22,
                    Padding = new Thickness(8, 0, 8, 0),
                    FontSize = 10
                };
                string captured = repo;
                rm.Click += (_, _) =>
                {
                    GitHubCiMonitorService.Shared.RemoveRepo(captured);
                    RefreshLiveActivitySection();
                };
                Grid.SetColumn(rm, 1);
                row.Children.Add(rm);

                GitHubCiReposPanel.Children.Add(row);
            }

            bool hooksInstalled = CodingAgentMonitorService.Shared.ClaudeHooksInstalled;
            ClaudeHooksStatusText.Text = string.IsNullOrEmpty(CodingAgentMonitorService.Shared.LastHookMessage)
                ? (hooksInstalled ? "Claude Code Hooks 已安装" : "Claude Code Hooks 未安装")
                : CodingAgentMonitorService.Shared.LastHookMessage;
            InstallClaudeHooksBtn.Content = hooksInstalled ? "更新 Hooks" : "一键安装 Hooks";
            UninstallClaudeHooksBtn.Visibility = hooksInstalled ? Visibility.Visible : Visibility.Collapsed;

            bool lyrunInstalled = LongTaskWrapperService.IsInstalled();
            LongTaskWrapperStatusText.Text = lyrunInstalled
                ? "PowerShell 包装命令 lyrun 已安装（仅上报自定义名称、起止与退出码，绝不采集参数）"
                : "PowerShell 包装命令 lyrun 未安装（需同时启用上方本地 Live Activity API）";
            InstallLongTaskBtn.Content = lyrunInstalled ? "更新 lyrun" : "一键安装 lyrun";
            UninstallLongTaskBtn.Visibility = lyrunInstalled ? Visibility.Visible : Visibility.Collapsed;

            bool prevLoading = _isLoading;
            _isLoading = true;
            try
            {
                AnomalyNetToggle.IsChecked = s.AnomalyNetMonitorEnabled;
                AnomalyHighLoadToggle.IsChecked = s.AnomalyHighLoadEnabled;
                SelectComboByTag(AnomalyNetThresholdCombo, ((int)Math.Round(s.AnomalyNetThresholdMBps)).ToString(CultureInfo.InvariantCulture), fallbackIndex: 1);
                AnomalyWhitelistBox.Text = s.AnomalyWhitelistProcesses ?? "";
            }
            finally
            {
                _isLoading = prevLoading;
            }
        }

        private void OnAnomalyMonitorSettingChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading || !IsLoaded) return;
            var s = SettingsService.Shared.Current;
            s.AnomalyNetMonitorEnabled = AnomalyNetToggle.IsChecked == true;
            s.AnomalyHighLoadEnabled = AnomalyHighLoadToggle.IsChecked == true;
            s.AnomalyNetThresholdMBps = ReadDoubleTag(AnomalyNetThresholdCombo, 3.0);
            SettingsService.Shared.Save();
            SystemAnomalyMonitorService.Shared.StartIfEnabled();
        }

        private void OnAnomalyWhitelistLostFocus(object sender, RoutedEventArgs e)
        {
            if (_isLoading || !IsLoaded) return;
            SettingsService.Shared.Current.AnomalyWhitelistProcesses = AnomalyWhitelistBox.Text?.Trim() ?? "";
            SettingsService.Shared.Save();
        }
    }
}
