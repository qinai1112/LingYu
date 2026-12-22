using System.Windows.Media.Animation;
using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class AiEdgeHudWindow
    {
        private void RenderHoverQuickPill(AiQuotaSnapshotItem item, bool showRemaining)
        {
            double sc = SettingsService.Shared.Current.GetAiEdgeHudScaleFactor();
            HoverQuickPillContent.Children.Clear();
            Color health = GetHealthColor(item);
            Color brand = AiQuotaService.GetBrandColor(item.ProviderId);
            HoverQuickPill.BorderBrush = new SolidColorBrush(Color.FromArgb(110, health.R, health.G, health.B));

            var icon = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, Math.Round(12 * sc, 1));
            icon.Margin = new Thickness(0, 0, Math.Round(6 * sc), 0);
            HoverQuickPillContent.Children.Add(icon);

            HoverQuickPillContent.Children.Add(new TextBlock
            {
                Text = item.CardTitle,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White,
                VerticalAlignment = VerticalAlignment.Center
            });

            HoverQuickPillContent.Children.Add(new TextBlock
            {
                Text = " · ",
                FontSize = Math.Round(10.5 * sc, 1),
                Foreground = new SolidColorBrush(Color.FromArgb(95, 255, 255, 255)),
                VerticalAlignment = VerticalAlignment.Center
            });

            if (!item.Available)
            {
                HoverQuickPillContent.Children.Add(new TextBlock
                {
                    Text = item.StatusMessage ?? "暂无数据",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = Math.Round(10.5 * sc, 1),
                    Foreground = new SolidColorBrush(Color.FromArgb(165, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center
                });
                return;
            }

            string mainVal = item.FormatCenterText(showRemaining);
            if (item.IsBalanceBased)
            {
                HoverQuickPillContent.Children.Add(new TextBlock
                {
                    Text = $"余额 {mainVal}",
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = Math.Round(10.5 * sc, 1),
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(health),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            else
            {
                string reset = item.Primary?.FormatResetCountdown() ?? "";
                string detail = $"{(showRemaining ? "剩" : "已用")} {mainVal}";
                if (!string.IsNullOrEmpty(reset)) detail += $" ({reset})";
                if (item.Secondary != null)
                {
                    double sv = showRemaining ? item.Secondary.RemainingPercent : item.Secondary.UsedPercent;
                    detail += $" · 周 {Math.Round(sv):0}%";
                }
                HoverQuickPillContent.Children.Add(new TextBlock
                {
                    Text = detail,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = Math.Round(10.5 * sc, 1),
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(health),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
        }

        private void RenderDetailCard(AiQuotaSnapshotItem item, bool showRemaining)
        {
            double sc = SettingsService.Shared.Current.GetAiEdgeHudScaleFactor();
            DetailCardContent.Children.Clear();
            Color brand = AiQuotaService.GetBrandColor(item.ProviderId);
            Color health = GetHealthColor(item);

            // Header
            var hdr = new Grid { Margin = new Thickness(0, 0, 0, Math.Round(7 * sc)) };
            var leftStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var icon = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, Math.Round(14 * sc, 1));
            icon.Margin = new Thickness(0, 0, Math.Round(6 * sc), 0);
            leftStack.Children.Add(icon);

            var titles = new StackPanel();
            titles.Children.Add(new TextBlock
            {
                Text = item.CardTitle,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(12 * sc, 1),
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White
            });
            string sub = !string.IsNullOrWhiteSpace(item.AccountLabel) ? item.AccountLabel! : (item.PlanLabel ?? "");
            if (!string.IsNullOrWhiteSpace(sub))
            {
                titles.Children.Add(new TextBlock
                {
                    Text = sub,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = Math.Round(9.5 * sc, 1),
                    Foreground = new SolidColorBrush(Color.FromArgb(135, 255, 255, 255)),
                    MaxWidth = Math.Round(148 * sc),
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
            }
            leftStack.Children.Add(titles);
            hdr.Children.Add(leftStack);

            var rightBtns = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
            var refreshBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 22,
                Height = 22,
                Margin = new Thickness(0, 0, 4, 0),
                ToolTip = "立即刷新",
                Content = new Path { Data = (Geometry)FindResource("IconRefresh"), Stroke = Brushes.White, StrokeThickness = 1.8, Stretch = Stretch.Uniform, Width = 10, Height = 10 }
            };
            refreshBtn.Click += (_, _) => _ = AiQuotaService.Shared.RefreshNowAsync(force: true);
            rightBtns.Children.Add(refreshBtn);

            var statsBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 22,
                Height = 22,
                Margin = new Thickness(0, 0, 4, 0),
                ToolTip = "打开完整 AI 用量统计大窗",
                Content = new Path { Data = (Geometry)FindResource("IconChartBar"), Stroke = new SolidColorBrush(Color.FromRgb(56, 189, 248)), StrokeThickness = 1.8, Stretch = Stretch.Uniform, Width = 10, Height = 10 }
            };
            statsBtn.Click += (_, _) =>
            {
                DismissOverlays();
                AiUsageStatisticsWindow.ShowOrActivate();
            };
            rightBtns.Children.Add(statsBtn);

            var closeBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 20,
                Height = 20,
                Content = new TextBlock { Text = "✕", FontSize = 9.5, Foreground = new SolidColorBrush(Color.FromArgb(180, 255, 255, 255)) }
            };
            closeBtn.Click += (_, _) => DismissOverlays();
            rightBtns.Children.Add(closeBtn);
            hdr.Children.Add(rightBtns);
            DetailCardContent.Children.Add(hdr);

            // Quota Box (Click to toggle Remaining <-> Burn Rate)
            var quotaBox = new Border
            {
                CornerRadius = new CornerRadius(10),
                Background = new SolidColorBrush(Color.FromArgb(14, 255, 255, 255)),
                Padding = new Thickness(8),
                Cursor = (item.Available && !item.IsBalanceBased) ? Cursors.Hand : Cursors.Arrow,
                ToolTip = "点击切换「剩余比例 / 消耗速率与预计耗尽时间」"
            };
            var qStack = new StackPanel();
            if (!item.Available)
            {
                qStack.Children.Add(new TextBlock
                {
                    Text = item.StatusMessage ?? "暂未获取到该平台数据",
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(165, 255, 255, 255))
                });
            }
            else if (item.IsBalanceBased)
            {
                var balRow = new Grid { Margin = new Thickness(0, 0, 0, 4) };
                balRow.Children.Add(new TextBlock { Text = "可用余额", FontSize = 10.5, Foreground = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)), VerticalAlignment = VerticalAlignment.Center });
                balRow.Children.Add(new TextBlock
                {
                    Text = item.FormatCenterText(true),
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 17,
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(health),
                    HorizontalAlignment = HorizontalAlignment.Right
                });
                qStack.Children.Add(balRow);
                qStack.Children.Add(BuildProgressBar(item.PrimaryRemainingPercent / 100.0, health, sc));
            }
            else
            {
                if (item.Primary != null)
                {
                    qStack.Children.Add(BuildWindowRow(item.Primary, showRemaining, health));
                }
                if (item.Secondary != null)
                {
                    double su = item.Secondary.UsedPercent;
                    Color secColor = su >= 90 ? Color.FromRgb(239, 68, 68) : (su >= 70 ? Color.FromRgb(245, 158, 11) : Color.FromArgb(215, brand.R, brand.G, brand.B));
                    var secRow = BuildWindowRow(item.Secondary, showRemaining, secColor);
                    secRow.Margin = new Thickness(0, Math.Round(6 * sc), 0, 0);
                    qStack.Children.Add(secRow);
                }
                quotaBox.MouseLeftButtonUp += (_, ev) =>
                {
                    ev.Handled = true;
                    _showBurnRate = !_showBurnRate;
                    RenderAll();
                };
            }
            quotaBox.Child = qStack;
            DetailCardContent.Children.Add(quotaBox);

            if (item.Available && !item.IsBalanceBased)
            {
                DetailCardContent.Children.Add(new TextBlock
                {
                    Text = _showBurnRate ? "当前显示：消耗速率 · 点击上方切回剩余比例" : "点击额度条可切换查看消耗速率",
                    FontSize = 9,
                    Foreground = new SolidColorBrush(Color.FromArgb(110, 255, 255, 255)),
                    Margin = new Thickness(2, 4, 0, 0)
                });
            }

            // Per-Provider Independent Tokens Chart (matching agent-hud-open & macOS)
            var summary = AiQuotaService.Shared.BillingSummary;
            List<AiBillingDailyBucket>? provDaily = null;
            if (summary != null && summary.Daily30ByProvider.TryGetValue(item.ProviderId, out var pd)
                && pd.Any(x => x.Tokens > 0 || x.CostUsd > 0))
            {
                provDaily = pd;
            }
            if (provDaily != null)
            {
                var slice = provDaily.Skip(Math.Max(0, provDaily.Count - 18)).ToList();
                double maxMetric = Math.Max(1.0, slice.Max(x => x.Tokens > 0 ? (double)x.Tokens : x.CostUsd * 100_000.0));
                long totalTok = slice.Sum(x => x.Tokens);
                double totalCost = slice.Sum(x => x.CostUsd);

                var trendBox = new Border
                {
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(Color.FromArgb(12, 255, 255, 255)),
                    Padding = new Thickness(8),
                    Margin = new Thickness(0, 7, 0, 0)
                };
                var ts = new StackPanel();
                var th = new Grid { Margin = new Thickness(0, 0, 0, 4) };
                th.Children.Add(new TextBlock { Text = "Tokens", FontSize = 9.5, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromArgb(165, 255, 255, 255)) });
                th.Children.Add(new TextBlock
                {
                    Text = $"30天 {AiQuotaService.FormatTokenCount(totalTok)} · {AiQuotaService.Shared.FormatBillingCost(totalCost)}",
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = 9.5,
                    Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248)),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                ts.Children.Add(th);

                var bars = new Grid { Height = 30 };
                for (int i = 0; i < slice.Count; i++)
                {
                    bars.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    var b = slice[i];
                    double m = b.Tokens > 0 ? (double)b.Tokens : b.CostUsd * 100_000.0;
                    double r = m > 0 ? Math.Max(0.10, Math.Min(1.0, m / maxMetric)) : 0.05;
                    bool isLast = i == slice.Count - 1;
                    var bar = new Border
                    {
                        Height = Math.Max(3, 28 * r),
                        VerticalAlignment = VerticalAlignment.Bottom,
                        Margin = new Thickness(1, 0, 1, 0),
                        CornerRadius = new CornerRadius(2),
                        ToolTip = $"{b.Date} · {AiQuotaService.FormatTokenCount(b.Tokens)} tokens · {AiQuotaService.Shared.FormatBillingCost(b.CostUsd)}",
                        Background = new SolidColorBrush(isLast ? Color.FromRgb(115, 189, 255) : (m > 0 ? Color.FromArgb(190, 143, 112, 240) : Color.FromArgb(24, 255, 255, 255)))
                    };
                    Grid.SetColumn(bar, i);
                    bars.Children.Add(bar);
                }
                ts.Children.Add(bars);
                trendBox.Child = ts;
                DetailCardContent.Children.Add(trendBox);
            }
            else
            {
                var emptyTok = new Border
                {
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(Color.FromArgb(10, 255, 255, 255)),
                    Padding = new Thickness(8, 6, 8, 6),
                    Margin = new Thickness(0, 7, 0, 0)
                };
                var eg = new Grid();
                eg.Children.Add(new TextBlock { Text = "Tokens", FontSize = 9.5, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromArgb(150, 255, 255, 255)) });
                eg.Children.Add(new TextBlock { Text = "该平台暂无本地 Token 日志", FontSize = 9, Foreground = new SolidColorBrush(Color.FromArgb(110, 255, 255, 255)), HorizontalAlignment = HorizontalAlignment.Right });
                emptyTok.Child = eg;
                DetailCardContent.Children.Add(emptyTok);
            }

            // Footer
            var footer = new Grid { Margin = new Thickness(2, 7, 2, 0) };
            var statsLink = new TextBlock
            {
                Text = "查看完整统计 →",
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248)),
                HorizontalAlignment = HorizontalAlignment.Right,
                Cursor = Cursors.Hand
            };
            statsLink.MouseLeftButtonUp += (_, _) =>
            {
                DismissOverlays();
                AiUsageStatisticsWindow.ShowOrActivate();
            };
            footer.Children.Add(statsLink);
            DetailCardContent.Children.Add(footer);
        }

        private StackPanel BuildWindowRow(AiQuotaWindowInfo win, bool showRemaining, Color tint)
        {
            double sc = SettingsService.Shared.Current.GetAiEdgeHudScaleFactor();
            var sp = new StackPanel();
            var top = new Grid { Margin = new Thickness(0, 0, 0, Math.Round(3 * sc)) };
            top.Children.Add(new TextBlock
            {
                Text = win.Label,
                FontSize = Math.Round(10.5 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255))
            });

            if (_showBurnRate)
            {
                var (rateText, etaText, risky) = ComputeBurnRate(win);
                top.Children.Add(new TextBlock
                {
                    Text = $"{rateText} · {etaText}",
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = Math.Round(9.5 * sc, 1),
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(risky ? Color.FromRgb(245, 158, 11) : Color.FromRgb(56, 189, 248)),
                    HorizontalAlignment = HorizontalAlignment.Right
                });
            }
            else
            {
                double val = showRemaining ? win.RemainingPercent : win.UsedPercent;
                string reset = win.FormatResetCountdown();
                string rightText = $"{(showRemaining ? "剩" : "已用")} {Math.Round(val):0}%";
                if (!string.IsNullOrEmpty(reset)) rightText += $" · {reset}";
                top.Children.Add(new TextBlock
                {
                    Text = rightText,
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = Math.Round(10 * sc, 1),
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(tint),
                    HorizontalAlignment = HorizontalAlignment.Right
                });
            }
            sp.Children.Add(top);
            double ratio = (showRemaining ? win.RemainingPercent : win.UsedPercent) / 100.0;
            sp.Children.Add(BuildProgressBar(ratio, tint, sc));
            return sp;
        }

        private static Border BuildProgressBar(double ratio, Color tint, double sc = 1.0)
        {
            double clamped = Math.Clamp(ratio, 0, 1);
            double h = Math.Round(5.5 * sc, 1);
            var track = new Border
            {
                Height = h,
                CornerRadius = new CornerRadius(h / 2.0),
                Background = new SolidColorBrush(Color.FromArgb(28, 255, 255, 255)),
                ClipToBounds = true
            };
            if (clamped > 0.005)
            {
                track.Child = new Border
                {
                    HorizontalAlignment = HorizontalAlignment.Left,
                    Width = Math.Max(5, Math.Round(232 * sc) * clamped),
                    CornerRadius = new CornerRadius(h / 2.0),
                    Background = new SolidColorBrush(tint)
                };
            }
            return track;
        }

        private void RenderAgentsDrawer(List<LiveActivityItem> agents)
        {
            AgentsDrawerContent.Children.Clear();
            var hdr = new Grid { Margin = new Thickness(0, 0, 0, 7) };
            hdr.Children.Add(new TextBlock
            {
                Text = $"AI Agent 实时动态 ({agents.Count})",
                FontSize = 11.5,
                FontWeight = FontWeights.Bold,
                Foreground = Brushes.White,
                VerticalAlignment = VerticalAlignment.Center
            });
            var closeBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 20,
                Height = 20,
                HorizontalAlignment = HorizontalAlignment.Right,
                Content = new TextBlock { Text = "✕", FontSize = 9.5, Foreground = new SolidColorBrush(Color.FromArgb(180, 255, 255, 255)) }
            };
            closeBtn.Click += (_, _) => DismissOverlays();
            var inbox=new Button{Content="收件箱",Style=(Style)FindResource("NotchPillButton"),HorizontalAlignment=HorizontalAlignment.Right,Margin=new Thickness(0,0,27,0)};
            inbox.Click+=(_,_)=>InboxWindow.Open();
            hdr.Children.Add(inbox);
            hdr.Children.Add(closeBtn);
            AgentsDrawerContent.Children.Add(hdr);

            foreach (var item in agents.Take(4))
            {
                Color accent = item.Status switch
                {
                    LiveActivityStatus.Waiting => Color.FromRgb(245, 158, 11),
                    LiveActivityStatus.Error => Color.FromRgb(239, 68, 68),
                    LiveActivityStatus.Success => Color.FromRgb(34, 197, 94),
                    _ => Color.FromRgb(56, 189, 248)
                };
                string tag = item.Status switch
                {
                    LiveActivityStatus.Waiting => "等待确认",
                    LiveActivityStatus.Error => "异常",
                    LiveActivityStatus.Success => "已完成",
                    _ => "运行中"
                };

                var card = new Border
                {
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(Color.FromArgb(14, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(item.Status == LiveActivityStatus.Waiting ? Color.FromArgb(150, 245, 158, 11) : Color.FromArgb(26, 255, 255, 255)),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(8),
                    Margin = new Thickness(0, 0, 0, 6)
                };
                var cs = new StackPanel();
                var top = new Grid();
                var tagStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                tagStack.Children.Add(new Ellipse { Width = 6, Height = 6, Fill = new SolidColorBrush(accent), Margin = new Thickness(0, 0, 5, 0) });
                tagStack.Children.Add(new TextBlock { Text = tag, FontSize = 9.5, FontWeight = FontWeights.Bold, Foreground = new SolidColorBrush(accent) });
                top.Children.Add(tagStack);

                if (item.Dismissible)
                {
                    var captured = item;
                    var xBtn = new TextBlock
                    {
                        Text = item.Source == LiveActivitySource.AiAgent && item.Status is LiveActivityStatus.Success or LiveActivityStatus.Error ? "稍后查看" : "✕",
                        FontSize = 9,
                        Foreground = new SolidColorBrush(Color.FromArgb(120, 255, 255, 255)),
                        HorizontalAlignment = HorizontalAlignment.Right,
                        Cursor = Cursors.Hand
                    };
                    xBtn.MouseLeftButtonUp += (_, _) =>
                    {
                        if (captured.Source == LiveActivitySource.AiAgent && captured.Status is LiveActivityStatus.Success or LiveActivityStatus.Error)
                            AgentInbox.Add(captured);
                        LiveActivityHub.Shared.DismissActivity(captured);
                        RenderAll();
                    };
                    top.Children.Add(xBtn);
                }
                cs.Children.Add(top);

                cs.Children.Add(new TextBlock
                {
                    Text = item.Title,
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Brushes.White,
                    TextWrapping = TextWrapping.Wrap,
                    MaxHeight = 32,
                    Margin = new Thickness(0, 4, 0, 0)
                });

                if (item.Actions.Count > 0)
                {
                    var actRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 6, 0, 0) };
                    foreach (var act in item.Actions)
                    {
                        var cAct = act;
                        var cId = item.Id;
                        var btn = new Button
                        {
                            Content = act.Label,
                            Style = (Style)FindResource("NotchPillButton"),
                            Height = 20,
                            Padding = new Thickness(9, 0, 9, 0),
                            Margin = new Thickness(0, 0, 5, 0),
                            FontSize = 9.5,
                            FontWeight = FontWeights.SemiBold,
                            Foreground = Brushes.White,
                            Background = new SolidColorBrush(Color.FromArgb(215, accent.R, accent.G, accent.B))
                        };
                        btn.Click += (_, _) =>
                        {
                            LiveActivityHub.Shared.PerformAction(cAct, cId);
                            RenderAll();
                        };
                        actRow.Children.Add(btn);
                    }
                    cs.Children.Add(actRow);
                }

                card.Child = cs;
                AgentsDrawerContent.Children.Add(card);
            }
        }
    }
}
