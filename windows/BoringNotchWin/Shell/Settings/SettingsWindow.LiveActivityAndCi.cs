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
