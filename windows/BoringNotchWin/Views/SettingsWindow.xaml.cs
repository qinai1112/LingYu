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
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Forms = System.Windows.Forms;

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

        private bool _isLoading;
        private string _activeSection = "General";

        public event Action? QuitAppRequested;

        public SettingsWindow()
        {
            InitializeComponent();
            SourceInitialized += OnSourceInitialized;

            PopulateHotkeyCombos();
            LoadFromSettings();
            SelectSection("General");

            ScreenshotService.Shared.ItemsChanged += OnStatsSourceChanged;
            ScreenshotService.Shared.PinnedChanged += OnStatsSourceChanged;
            ClipboardService.Shared.EntriesChanged += OnStatsSourceChanged;
            Closed += (_, _) =>
            {
                ScreenshotService.Shared.ItemsChanged -= OnStatsSourceChanged;
                ScreenshotService.Shared.PinnedChanged -= OnStatsSourceChanged;
                ClipboardService.Shared.EntriesChanged -= OnStatsSourceChanged;
            };
        }

        private void OnStatsSourceChanged() => Dispatcher.BeginInvoke(RefreshStats);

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
            foreach (string item in GlobalHotkeyService.TranslatePresets) HotkeyTranslateCombo.Items.Add(item);
            _isLoading = false;
        }

        public void SelectSection(string? sectionKey)
        {
            string key = string.IsNullOrWhiteSpace(sectionKey) ? "General" : sectionKey;
            var sections = new Dictionary<string, (Button Nav, StackPanel Panel)>(StringComparer.OrdinalIgnoreCase)
            {
                ["General"] = (NavGeneral, SectionGeneral),
                ["Appearance"] = (NavAppearance, SectionAppearance),
                ["Media"] = (NavMedia, SectionMedia),
                ["Calendar"] = (NavCalendar, SectionCalendar),
                ["Shelf"] = (NavShelf, SectionShelf),
                ["Capture"] = (NavCapture, SectionCapture),
                ["Translation"] = (NavTranslation, SectionTranslation),
                ["Clipboard"] = (NavClipboard, SectionClipboard),
                ["Shortcuts"] = (NavShortcuts, SectionShortcuts),
                ["About"] = (NavAbout, SectionAbout)
            };

            if (!sections.ContainsKey(key)) key = "General";
            _activeSection = key;

            var accentBrush = ResolveAccentBrush();
            foreach (var (k, pair) in sections)
            {
                bool active = string.Equals(k, key, StringComparison.OrdinalIgnoreCase);
                pair.Panel.Visibility = active ? Visibility.Visible : Visibility.Collapsed;
                pair.Nav.Background = active ? new SolidColorBrush(Color.FromArgb(46, accentBrush.Color.R, accentBrush.Color.G, accentBrush.Color.B)) : Brushes.Transparent;
                pair.Nav.Foreground = active ? Brushes.White : new SolidColorBrush(Color.FromArgb(184, 255, 255, 255));
                pair.Nav.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }

            DetailScroll.ScrollToTop();
            RefreshStats();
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
            var s = SettingsService.Shared.Current;

            // General
            StartWithWindowsToggle.IsChecked = s.StartWithWindows;
            DockCombo.SelectedIndex = Math.Clamp((int)s.DockPosition, 0, 2);
            PeekModeToggle.IsChecked = s.PeekModeEnabled;
            SelectComboByTag(ClosedHeightCombo, s.ClosedNotchHeight.ToString(CultureInfo.InvariantCulture), fallbackIndex: 1);
            HoverToOpenToggle.IsChecked = s.HoverToOpen;
            SelectHoverDelay(s.HoverDelaySeconds);
            RememberLastTabToggle.IsChecked = s.RememberLastTab;
            AutoHideFullscreenToggle.IsChecked = s.AutoHideInFullscreen;
            HideFromCaptureToggle.IsChecked = s.HideFromScreenRecording;

            // Appearance
            BuildAccentSwatches(s.AccentColorHex);
            ShowSettingsIconToggle.IsChecked = s.ShowSettingsIconInNotch;
            EnableAlbumGlowToggle.IsChecked = s.EnableAlbumGlow;
            PlayerColorTintingToggle.IsChecked = s.PlayerColorTinting;
            SliderColorModeCombo.SelectedIndex = Math.Clamp((int)s.SliderColorMode, 0, 2);
            EnableWindowShadowToggle.IsChecked = s.EnableWindowShadow;

            // Media & Lyrics
            EnableLyricsToggle.IsChecked = s.EnableLyrics;
            ShowClosedLyricsToggle.IsChecked = s.ShowClosedLyrics;
            SelectComboByTag(ClosedLyricsWidthCombo, s.ClosedLyricsWidth.ToString(CultureInfo.InvariantCulture), fallbackIndex: 1);
            UpdateLyricsOffsetText();

            // Calendar
            ShowCalendarToggle.IsChecked = s.ShowCalendar;
            CalendarStartDayCombo.SelectedIndex = s.CalendarStartsSunday ? 1 : 0;
            ShowClockSecondsToggle.IsChecked = s.ShowClockSeconds;

            // Shelf & Transfer
            AutoRemoveShelfToggle.IsChecked = s.AutoRemoveShelfAfterDrag;
            DeviceNameBox.Text = s.DeviceName;
            BgLanReceiveToggle.IsChecked = s.AllowBackgroundLanReceive;
            TransferPortBox.Text = s.TransferPreferredPort.ToString(CultureInfo.InvariantCulture);
            SaveDirText.Text = SettingsService.Shared.EnsureTransferSaveDirectory();

            // Capture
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
            AiBaseUrlBox.Text = s.TranslationAIBaseUrl;
            AiModelBox.Text = s.TranslationAIModel;
            AiApiKeyBox.Password = s.TranslationAIApiKey;

            // Clipboard
            EnableClipboardToggle.IsChecked = s.EnableClipboardHistory;
            SelectComboByTag(ClipboardMaxCombo, s.ClipboardHistoryMaxCount.ToString(CultureInfo.InvariantCulture), fallbackIndex: 2);

            // Shortcuts
            SelectStringItem(HotkeyToggleCombo, s.HotkeyToggleNotch);
            SelectStringItem(HotkeyScreenshotCombo, s.HotkeyScreenshot);
            SelectStringItem(HotkeyTranslateCombo, s.HotkeyTranslate);

            _isLoading = false;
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
            int shotCount = ScreenshotService.Shared.Items.Count;
            int pinCount = ScreenshotService.Shared.PinnedCount;
            ScreenshotStatsText.Text = pinCount > 0
                ? $"当前已存 {shotCount} 张截图 · {pinCount} 个悬浮贴图"
                : $"当前已存 {shotCount} 张截图";

            int clipTotal = ClipboardService.Shared.Entries.Count;
            int clipPinned = ClipboardService.Shared.Entries.Count(e => e.IsPinned);
            ClipboardStatsText.Text = $"共 {clipTotal} 条记录（含 {clipPinned} 条星标收藏）";
        }

        private void UpdateLyricsOffsetText()
        {
            double v = SettingsService.Shared.Current.LyricsOffsetSeconds;
            LyricsOffsetText.Text = v > 0.001 ? $"+{v:0.0}s" : $"{v:0.0}s";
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
            var s = SettingsService.Shared.Current;

            // General
            s.StartWithWindows = StartWithWindowsToggle.IsChecked == true;
            s.DockPosition = (DockPosition)Math.Clamp(DockCombo.SelectedIndex, 0, 2);
            s.PeekModeEnabled = PeekModeToggle.IsChecked == true;
            s.ClosedNotchHeight = ReadIntTag(ClosedHeightCombo, 32);
            s.HoverToOpen = HoverToOpenToggle.IsChecked == true;
            s.HoverDelaySeconds = ReadDoubleTag(HoverDelayCombo, 0.14);
            s.RememberLastTab = RememberLastTabToggle.IsChecked == true;
            s.AutoHideInFullscreen = AutoHideFullscreenToggle.IsChecked == true;
            s.HideFromScreenRecording = HideFromCaptureToggle.IsChecked == true;

            // Appearance
            s.ShowSettingsIconInNotch = ShowSettingsIconToggle.IsChecked == true;
            s.EnableAlbumGlow = EnableAlbumGlowToggle.IsChecked == true;
            s.PlayerColorTinting = PlayerColorTintingToggle.IsChecked == true;
            s.SliderColorMode = (SliderColorMode)Math.Clamp(SliderColorModeCombo.SelectedIndex, 0, 2);
            s.EnableWindowShadow = EnableWindowShadowToggle.IsChecked == true;

            // Media
            s.EnableLyrics = EnableLyricsToggle.IsChecked == true;
            s.ShowClosedLyrics = ShowClosedLyricsToggle.IsChecked == true;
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
            if (int.TryParse(TransferPortBox.Text.Trim(), out int port) && port >= 1024 && port <= 65535)
                s.TransferPreferredPort = port;

            // Capture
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

            // Clipboard
            s.EnableClipboardHistory = EnableClipboardToggle.IsChecked == true;
            s.ClipboardHistoryMaxCount = ReadIntTag(ClipboardMaxCombo, 60);

            // Shortcuts
            if (HotkeyToggleCombo.SelectedItem is string hkToggle) s.HotkeyToggleNotch = hkToggle;
            if (HotkeyScreenshotCombo.SelectedItem is string hkShot) s.HotkeyScreenshot = hkShot;
            if (HotkeyTranslateCombo.SelectedItem is string hkTrans) s.HotkeyTranslate = hkTrans;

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

        private void OnSettingChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading) return;
            CommitAllSettings();
        }

        private void OnTextFieldLostFocus(object sender, RoutedEventArgs e)
        {
            if (_isLoading) return;
            CommitAllSettings();
        }

        private void OnAiApiKeyChanged(object sender, RoutedEventArgs e)
        {
            if (_isLoading) return;
            SettingsService.Shared.Current.TranslationAIApiKey = AiApiKeyBox.Password.Trim();
            SettingsService.Shared.Save();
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
            using var dlg = new Forms.FolderBrowserDialog
            {
                Description = "选择局域网快传文件保存目录",
                SelectedPath = SettingsService.Shared.EnsureTransferSaveDirectory(),
                UseDescriptionForTitle = true
            };
            if (dlg.ShowDialog() == Forms.DialogResult.OK && !string.IsNullOrWhiteSpace(dlg.SelectedPath))
            {
                SettingsService.Shared.Current.TransferSaveDirectory = dlg.SelectedPath;
                SaveDirText.Text = dlg.SelectedPath;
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

        private void OnOpenGitHubClick(object sender, RoutedEventArgs e)
        {
            try { Process.Start(new ProcessStartInfo("https://github.com/qinai1112/boring.notch") { UseShellExecute = true }); } catch { }
        }

        private void OnOpenAppDataClick(object sender, RoutedEventArgs e)
        {
            try
            {
                string dir = System.IO.Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "BoringNotch");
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
    }
}
