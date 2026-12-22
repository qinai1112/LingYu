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
    public partial class SettingsWindow
    {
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
    }
}
