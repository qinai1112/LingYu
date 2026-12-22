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
    }
}
