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
    }
}
