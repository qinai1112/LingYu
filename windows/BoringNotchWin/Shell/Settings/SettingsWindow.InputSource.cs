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
    }
}
