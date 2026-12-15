using System;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class AiUsageStatisticsWindow : Window
    {
        private static AiUsageStatisticsWindow? _instance;
        private readonly Action _stateHandler;

        public static void ShowOrActivate()
        {
            if (_instance != null)
            {
                if (_instance.WindowState == WindowState.Minimized)
                    _instance.WindowState = WindowState.Normal;
                _instance.Activate();
                _ = AiQuotaService.Shared.RefreshBillingAsync(forceRescan: false);
                return;
            }
            _instance = new AiUsageStatisticsWindow();
            _instance.Closed += (_, _) => _instance = null;
            _instance.Show();
            _instance.Activate();
        }

        public AiUsageStatisticsWindow()
        {
            InitializeComponent();
            _stateHandler = () => Dispatcher.BeginInvoke(RenderAll);
            Loaded += (_, _) =>
            {
                AiQuotaService.Shared.StateChanged += _stateHandler;
                RenderAll();
                _ = AiQuotaService.Shared.RefreshBillingAsync(forceRescan: false);
                _ = AiQuotaService.Shared.RefreshNowAsync(force: false);
            };
            Closed += (_, _) => AiQuotaService.Shared.StateChanged -= _stateHandler;
        }

        private void RenderAll()
        {
            var svc = AiQuotaService.Shared;
            var period = svc.BillingPeriod;

            StylePeriodBtn(PeriodTodayBtn, period == AiBillingPeriod.Today);
            StylePeriodBtn(Period30Btn, period == AiBillingPeriod.Last30Days);
            StylePeriodBtn(PeriodAllBtn, period == AiBillingPeriod.AllTime);

            CurrencyBtn.Content = svc.BillingCurrencyCny ? "人民币 (¥)" : "美元 ($)";
            RescanBtn.IsEnabled = !svc.IsRefreshingBilling;
            RescanBtn.Content = svc.IsRefreshingBilling ? "扫描中…" : "重新扫描";

            string pTitle = period switch
            {
                AiBillingPeriod.Today => "今日",
                AiBillingPeriod.Last30Days => "近30天",
                _ => "全部"
            };
            ProviderDistTitle.Text = $"按厂商消费分布（{pTitle}）";

            var summary = svc.BillingSummary;
            KpiGrid.Children.Clear();
            HeatmapGrid.Children.Clear();
            HeatmapGrid.ColumnDefinitions.Clear();
            DailyBarsGrid.Children.Clear();
            DailyBarsGrid.ColumnDefinitions.Clear();
            ProviderDistPanel.Children.Clear();

            if (summary != null)
            {
                var totals = summary.GetTotals(period);
                int activeDays = summary.Daily30.Count(x => x.Tokens > 0 || x.CostUsd > 0);
                double avgDaily = activeDays > 0 ? summary.Last30Days.CostUsd / activeDays : 0;
                double maxDaily = Math.Max(0.01, summary.Daily30.Count > 0 ? summary.Daily30.Max(x => x.CostUsd) : 0.01);

                KpiGrid.Children.Add(BuildKpiCard($"{pTitle}估算花费", svc.FormatBillingCost(totals.CostUsd), Colors.White, 0));
                KpiGrid.Children.Add(BuildKpiCard($"{pTitle} Token 总量", AiQuotaService.FormatTokenCount(totals.Tokens), Color.FromRgb(56, 189, 248), 8));
                KpiGrid.Children.Add(BuildKpiCard("近 30 日活跃天数", $"{activeDays} 天", Color.FromRgb(46, 204, 113), 8));
                KpiGrid.Children.Add(BuildKpiCard("活跃日均估算", svc.FormatBillingCost(avgDaily), Color.FromRgb(245, 158, 11), 8));

                for (int i = 0; i < summary.Daily30.Count; i++)
                {
                    var b = summary.Daily30[i];
                    HeatmapGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    DailyBarsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

                    double intensity = b.CostUsd > 0 ? Math.Max(0.18, Math.Min(1.0, b.CostUsd / maxDaily)) : 0;
                    var cell = new Border
                    {
                        CornerRadius = new CornerRadius(3.5),
                        Margin = new Thickness(1.5, 0, 1.5, 0),
                        Background = new SolidColorBrush(intensity > 0
                            ? Color.FromArgb((byte)(intensity * 255), 56, 189, 248)
                            : Color.FromArgb(20, 255, 255, 255)),
                        Cursor = Cursors.Hand
                    };
                    var captured = b;
                    cell.MouseEnter += (_, _) => UpdateHoverBucket(captured);
                    cell.MouseLeave += (_, _) => ResetHoverBucket();
                    Grid.SetColumn(cell, i);
                    HeatmapGrid.Children.Add(cell);

                    double ratio = b.CostUsd > 0 ? Math.Max(0.06, Math.Min(1.0, b.CostUsd / maxDaily)) : 0.03;
                    bool isToday = i == summary.Daily30.Count - 1;
                    var bar = new Border
                    {
                        Height = Math.Max(4, 88 * ratio),
                        VerticalAlignment = VerticalAlignment.Bottom,
                        CornerRadius = new CornerRadius(3),
                        Margin = new Thickness(1.5, 0, 1.5, 0),
                        Background = new SolidColorBrush(isToday
                            ? Color.FromRgb(56, 189, 248)
                            : (b.CostUsd > 0 ? Color.FromArgb(155, 56, 189, 248) : Color.FromArgb(22, 255, 255, 255))),
                        Cursor = Cursors.Hand
                    };
                    bar.MouseEnter += (_, _) => UpdateHoverBucket(captured);
                    bar.MouseLeave += (_, _) => ResetHoverBucket();
                    Grid.SetColumn(bar, i);
                    DailyBarsGrid.Children.Add(bar);
                }

                if (totals.ByProvider.Count == 0)
                {
                    ProviderDistPanel.Children.Add(new TextBlock
                    {
                        Text = "该周期暂无本地扫描记录",
                        FontSize = 11,
                        Foreground = new SolidColorBrush(Color.FromArgb(120, 255, 255, 255)),
                        Margin = new Thickness(0, 14, 0, 0)
                    });
                }
                else
                {
                    double maxProv = Math.Max(0.001, totals.ByProvider.First().CostUsd);
                    foreach (var p in totals.ByProvider.Take(6))
                    {
                        var meta = AiQuotaService.GetMeta(p.ProviderId);
                        Color col = AiQuotaService.GetBrandColor(p.ProviderId);
                        int share = totals.CostUsd > 0 ? (int)Math.Round(p.CostUsd / totals.CostUsd * 100) : 0;

                        var row = new StackPanel { Margin = new Thickness(0, 0, 0, 8) };
                        var hdr = new Grid { Margin = new Thickness(0, 0, 0, 3) };
                        var left = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                        var ico = AiQuotaService.BuildProviderIconElement(p.ProviderId, col, 12);
                        ico.Margin = new Thickness(0, 0, 6, 0);
                        left.Children.Add(ico);
                        left.Children.Add(new TextBlock
                        {
                            Text = meta?.DisplayName ?? p.ProviderId,
                            FontSize = 11,
                            FontWeight = FontWeights.SemiBold,
                            Foreground = Brushes.White
                        });
                        hdr.Children.Add(left);
                        hdr.Children.Add(new TextBlock
                        {
                            Text = $"{share}% · {AiQuotaService.FormatTokenCount(p.Tokens)} · {svc.FormatBillingCost(p.CostUsd)}",
                            FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                            FontSize = 10,
                            Foreground = new SolidColorBrush(Color.FromArgb(190, 255, 255, 255)),
                            HorizontalAlignment = HorizontalAlignment.Right
                        });
                        row.Children.Add(hdr);

                        var track = new Border { Height = 5, CornerRadius = new CornerRadius(2.5), Background = new SolidColorBrush(Color.FromArgb(22, 255, 255, 255)) };
                        track.Child = new Border
                        {
                            HorizontalAlignment = HorizontalAlignment.Left,
                            Width = Math.Max(6, 340 * Math.Min(1, p.CostUsd / maxProv)),
                            CornerRadius = new CornerRadius(2.5),
                            Background = new SolidColorBrush(col)
                        };
                        row.Children.Add(track);
                        ProviderDistPanel.Children.Add(row);
                    }
                }
            }

            // Live Quotas Sidebar
            LiveQuotasPanel.Children.Clear();
            bool showRem = SettingsService.Shared.Current.AiQuotaShowRemaining;
            foreach (var item in svc.GetVisibleSnapshots())
            {
                Color brand = AiQuotaService.GetBrandColor(item.ProviderId);
                double used = 100.0 - item.LowestRemainingPercent;
                Color valColor = !item.Available ? Color.FromArgb(110, 255, 255, 255)
                    : (used >= 90 ? Color.FromRgb(239, 68, 68) : (used >= 70 ? Color.FromRgb(245, 158, 11) : brand));

                var row = new Border
                {
                    CornerRadius = new CornerRadius(8),
                    Background = new SolidColorBrush(Color.FromArgb(12, 255, 255, 255)),
                    Padding = new Thickness(8, 5, 8, 5),
                    Margin = new Thickness(0, 0, 0, 5)
                };
                var g = new Grid();
                var l = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                var ic = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, 12);
                ic.Margin = new Thickness(0, 0, 6, 0);
                l.Children.Add(ic);
                l.Children.Add(new TextBlock
                {
                    Text = item.CardTitle,
                    FontSize = 11,
                    Foreground = Brushes.White,
                    MaxWidth = 105,
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                g.Children.Add(l);
                g.Children.Add(new TextBlock
                {
                    Text = item.FormatCenterText(showRem),
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = 11,
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(valColor),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Center
                });
                row.Child = g;
                LiveQuotasPanel.Children.Add(row);
            }
        }

        private void UpdateHoverBucket(AiBillingDailyBucket b)
        {
            HoverBucketLabel.Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248));
            HoverBucketLabel.Text = $"{b.Date} · {AiQuotaService.Shared.FormatBillingCost(b.CostUsd)} · {AiQuotaService.FormatTokenCount(b.Tokens)} tokens";
        }

        private void ResetHoverBucket()
        {
            HoverBucketLabel.Foreground = new SolidColorBrush(Color.FromArgb(128, 255, 255, 255));
            HoverBucketLabel.Text = "悬停任意方块或柱条查看单日明细";
        }

        private static Border BuildKpiCard(string title, string value, Color tint, double leftMargin)
        {
            var sp = new StackPanel();
            sp.Children.Add(new TextBlock
            {
                Text = title,
                FontSize = 10.5,
                Foreground = new SolidColorBrush(Color.FromArgb(145, 255, 255, 255)),
                Margin = new Thickness(0, 0, 0, 4)
            });
            sp.Children.Add(new TextBlock
            {
                Text = value,
                FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                FontSize = 19,
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(tint),
                TextTrimming = TextTrimming.CharacterEllipsis
            });
            return new Border
            {
                Background = new SolidColorBrush(Color.FromArgb(13, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(28, 255, 255, 255)),
                BorderThickness = new Thickness(0.9),
                CornerRadius = new CornerRadius(11),
                Padding = new Thickness(12, 9, 12, 9),
                Margin = new Thickness(leftMargin, 0, 0, 0),
                Child = sp
            };
        }

        private static void StylePeriodBtn(Button btn, bool active)
        {
            btn.Background = new SolidColorBrush(active ? Color.FromRgb(56, 189, 248) : Colors.Transparent);
            btn.Foreground = new SolidColorBrush(active ? Colors.Black : Color.FromArgb(195, 255, 255, 255));
            btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
        }

        private void OnTitleBarDrag(object sender, MouseButtonEventArgs e)
        {
            if (e.ChangedButton == MouseButton.Left)
            {
                try { DragMove(); } catch { }
            }
        }

        private void OnPeriodTodayClick(object sender, RoutedEventArgs e) => AiQuotaService.Shared.BillingPeriod = AiBillingPeriod.Today;
        private void OnPeriod30Click(object sender, RoutedEventArgs e) => AiQuotaService.Shared.BillingPeriod = AiBillingPeriod.Last30Days;
        private void OnPeriodAllClick(object sender, RoutedEventArgs e) => AiQuotaService.Shared.BillingPeriod = AiBillingPeriod.AllTime;
        private void OnCurrencyToggleClick(object sender, RoutedEventArgs e) => AiQuotaService.Shared.BillingCurrencyCny = !AiQuotaService.Shared.BillingCurrencyCny;
        private void OnRescanClick(object sender, RoutedEventArgs e)
        {
            _ = AiQuotaService.Shared.RefreshBillingAsync(forceRescan: true);
            _ = AiQuotaService.Shared.RefreshNowAsync(force: true);
        }
        private void OnCloseClick(object sender, RoutedEventArgs e) => Close();
    }
}
