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
    public partial class HomeTabView
    {
        // MARK: - 5. Mechanical Tomato Pomodoro Card (Top-Aligned Header + Synced Timer + Responsive Dial)

        private UIElement BuildPomodoroCard(double cardRadius)
        {
            double sc = SizeScale;
            var tomatoRed = Color.FromRgb(242, 82, 46);
            var tomatoDeep = Color.FromRgb(184, 41, 26);
            var stemGreen = Color.FromRgb(71, 199, 112);

            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = new LinearGradientBrush(
                    new GradientStopCollection
                    {
                        new GradientStop(Color.FromArgb(92, tomatoRed.R, tomatoRed.G, tomatoRed.B), 0.0),
                        new GradientStop(Color.FromArgb(16, 255, 255, 255), 0.5),
                        new GradientStop(Color.FromArgb(46, tomatoRed.R, tomatoRed.G, tomatoRed.B), 1.0)
                    },
                    new Point(0, 0),
                    new Point(1, 1)),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Background = new LinearGradientBrush(
                    Color.FromArgb(245, 38, 23, 20),
                    Color.FromArgb(248, 18, 15, 18),
                    45)
            };

            var root = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            // Top-aligned header
            var hdr = new Grid();
            var leftHdr = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            _pomoStatusDot = new Ellipse { Width = 5.5, Height = 5.5, Fill = new SolidColorBrush(stemGreen), Margin = new Thickness(0, 0, 5, 0) };
            leftHdr.Children.Add(_pomoStatusDot);
            leftHdr.Children.Add(new TextBlock
            {
                Text = "番茄专注",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White
            });
            hdr.Children.Add(leftHdr);

            _pomoBadgeText = new TextBlock
            {
                Text = "25m",
                FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                FontSize = 9.5,
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(Color.FromRgb(255, 158, 112))
            };
            var presetBtn = new Button
            {
                Style = (Style)FindResource("NotchPillButton"),
                Height = 18,
                Padding = new Thickness(6, 0, 6, 0),
                Background = new SolidColorBrush(Color.FromArgb(56, tomatoRed.R, tomatoRed.G, tomatoRed.B)),
                HorizontalAlignment = HorizontalAlignment.Right,
                ToolTip = "与计时器最后所选时长自动同步 · 点击快捷切换 25m / 5m",
                Content = _pomoBadgeText
            };
            presetBtn.Click += (_, _) =>
            {
                double next = Math.Abs(TimerService.Shared.CountdownTotalSeconds - 1500) < 10 ? 300 : 1500;
                TimerService.Shared.SelectPreset(next, autoStart: false);
                UpdatePomodoroLive();
            };
            hdr.Children.Add(presetBtn);
            Grid.SetRow(hdr, 0);
            root.Children.Add(hdr);

            // Responsive mechanical tomato dial
            _pomoDialSize = SizePreset switch { "large" => 76, "extralarge" => 94, _ => 60 };
            double d = _pomoDialSize;
            var dialHost = new Grid { Width = d, Height = d + 6, HorizontalAlignment = HorizontalAlignment.Center, Cursor = Cursors.Hand };
            dialHost.MouseLeftButtonUp += (_, _) => TogglePomodoro();

            dialHost.Children.Add(new Border
            {
                Width = Math.Round(10 * sc),
                Height = 4,
                CornerRadius = new CornerRadius(2),
                Background = new SolidColorBrush(stemGreen),
                VerticalAlignment = VerticalAlignment.Top,
                HorizontalAlignment = HorizontalAlignment.Center
            });

            var bodyGrid = new Grid { Width = d, Height = d, VerticalAlignment = VerticalAlignment.Bottom };
            bodyGrid.Children.Add(new Ellipse
            {
                Fill = new LinearGradientBrush(tomatoRed, tomatoDeep, 90)
            });

            var ringCanvas = new Canvas { Width = d, Height = d };
            var track = new Ellipse { Width = d - 4, Height = d - 4, Stroke = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)), StrokeThickness = 2.5 };
            Canvas.SetLeft(track, 2);
            Canvas.SetTop(track, 2);
            ringCanvas.Children.Add(track);
            _pomoProgressArc = new Path
            {
                Stroke = new SolidColorBrush(Color.FromArgb(232, 255, 255, 255)),
                StrokeThickness = 2.5,
                StrokeStartLineCap = PenLineCap.Round,
                StrokeEndLineCap = PenLineCap.Round
            };
            ringCanvas.Children.Add(_pomoProgressArc);
            bodyGrid.Children.Add(ringCanvas);

            var centerStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
            _pomoScaleText = new TextBlock
            {
                Text = "20 · 25 · 30",
                FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                FontSize = SizePreset switch { "large" => 7.5, "extralarge" => 8.5, _ => 6.5 },
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(Color.FromArgb(175, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Center
            };
            _pomoTimeText = new TextBlock
            {
                Text = "25:00",
                FontFamily = new FontFamily("Segoe UI Variable Display, Segoe UI"),
                FontSize = SizePreset switch { "large" => 16.5, "extralarge" => 20, _ => 13.5 },
                FontWeight = FontWeights.ExtraBold,
                Foreground = Brushes.White,
                HorizontalAlignment = HorizontalAlignment.Center
            };
            centerStack.Children.Add(_pomoScaleText);
            centerStack.Children.Add(_pomoTimeText);
            bodyGrid.Children.Add(centerStack);

            dialHost.Children.Add(bodyGrid);
            Grid.SetRow(dialHost, 2);
            root.Children.Add(dialHost);

            // Bottom reset + play/pause controls
            var ctrlRow = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Center };
            var resetBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 22,
                Height = 22,
                Margin = new Thickness(0, 0, 10, 0),
                Background = Brushes.Transparent,
                ToolTip = "重置当前计时时长",
                Content = new Path { Data = (Geometry)FindResource("IconRefresh"), Stroke = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255)), StrokeThickness = 1.8, Stretch = Stretch.Uniform, Width = 10, Height = 10 }
            };
            resetBtn.Click += (_, _) => { TimerService.Shared.ResetCountdown(); UpdatePomodoroLive(); };

            _pomoPlayIcon = new Path { Data = (Geometry)FindResource("IconPlay"), Fill = Brushes.White, Stretch = Stretch.Uniform, Width = 9.5, Height = 9.5 };
            var playBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 22,
                Height = 22,
                Background = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)),
                ToolTip = "开始 / 暂停计时",
                Content = _pomoPlayIcon
            };
            playBtn.Click += (_, _) => TogglePomodoro();

            ctrlRow.Children.Add(resetBtn);
            ctrlRow.Children.Add(playBtn);
            Grid.SetRow(ctrlRow, 4);
            root.Children.Add(ctrlRow);

            card.Child = root;
            return card;
        }

        private void TogglePomodoro()
        {
            var svc = TimerService.Shared;
            if (svc.IsCountdownCompleted) svc.ResetCountdown();
            svc.ActiveMode = LingYuTimerMode.Countdown;
            svc.ToggleCountdown();
            UpdatePomodoroLive();
        }

        private void UpdatePomodoroLive()
        {
            if (_pomoTimeText == null) return;
            var svc = TimerService.Shared;
            var now = DateTimeOffset.UtcNow;
            double total = Math.Max(1, svc.CountdownTotalSeconds);
            double rem = svc.GetCountdownRemainingSeconds(now);
            double prog = Math.Clamp(1.0 - svc.GetCountdownProgress(now), 0.01, 0.9999);
            bool running = svc.IsCountdownRunning;
            bool done = svc.IsCountdownCompleted;

            int totalSec = Math.Max(1, (int)Math.Round(total));
            if (_pomoBadgeText != null)
            {
                _pomoBadgeText.Text = totalSec >= 60 && totalSec % 60 == 0 ? $"{totalSec / 60}m" : (totalSec < 60 ? $"{totalSec}s" : $"{totalSec / 60}m{totalSec % 60}s");
            }
            if (_pomoScaleText != null)
            {
                int mins = Math.Max(1, (int)Math.Round(total / 60.0));
                _pomoScaleText.Text = mins >= 10 ? $"{Math.Max(1, mins - 5)} · {mins} · {mins + 5}" : $"{Math.Max(1, mins - 1)} · {mins} · {mins + 1}";
            }
            _pomoTimeText.Text = done ? "完成" : TimerService.FormatCountdown(rem);
            if (_pomoProgressArc != null)
            {
                double half = _pomoDialSize / 2.0;
                _pomoProgressArc.Data = CalculatorTabView.BuildArcGeometry(half, half, half - 2, 0, prog);
            }
            if (_pomoPlayIcon != null)
            {
                _pomoPlayIcon.Data = (Geometry)FindResource(running ? "IconPause" : "IconPlay");
            }
            if (_pomoStatusDot != null)
            {
                _pomoStatusDot.Fill = new SolidColorBrush(done ? Color.FromRgb(239, 68, 68) : (running ? Color.FromRgb(242, 82, 46) : Color.FromRgb(71, 199, 112)));
            }
        }

        // MARK: - 6. AI Quota Quick Rings Card

        private UIElement BuildAiQuotaCard(double cardRadius)
        {
            double sc = SizeScale;
            var s = SettingsService.Shared.Current;
            var items = AiQuotaService.Shared.GetVisibleSnapshots().Take(3).ToList();
            double todayCost = AiQuotaService.Shared.BillingSummary?.Today.CostUsd ?? 0;

            var card = new Border
            {
                CornerRadius = new CornerRadius(cardRadius),
                BorderBrush = MakeGlassBorder(76, 14, 36),
                BorderThickness = new Thickness(0.95),
                ClipToBounds = true,
                Cursor = Cursors.Hand,
                Background = new LinearGradientBrush(
                    Color.FromArgb(242, 20, 33, 48),
                    Color.FromArgb(245, 15, 20, 31),
                    45)
            };
            card.MouseLeftButtonUp += (_, _) => OpenAiQuotaDeckRequested?.Invoke();

            var root = new Grid { Margin = new Thickness(Math.Round(11 * sc)) };
            root.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            root.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            var hdr = new Grid();
            var leftHdr = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            leftHdr.Children.Add(new TextBlock { Text = "✦ ", Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248)), FontSize = 11 });
            leftHdr.Children.Add(new TextBlock
            {
                Text = "AI 额度",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = Math.Round(11 * sc, 1),
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White
            });
            hdr.Children.Add(leftHdr);

            var rightHdr = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right, VerticalAlignment = VerticalAlignment.Center };
            rightHdr.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(8),
                Background = new SolidColorBrush(Color.FromArgb(36, 56, 189, 248)),
                Padding = new Thickness(6, 1.5, 6, 1.5),
                Margin = new Thickness(0, 0, 5, 0),
                Child = new TextBlock
                {
                    Text = $"今日 {AiQuotaService.Shared.FormatBillingCost(todayCost)}",
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = Math.Round(9.5 * sc, 1),
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252))
                }
            });
            var refBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 19,
                Height = 19,
                Background = Brushes.Transparent,
                ToolTip = "立即刷新 AI 额度",
                Content = new Path { Data = (Geometry)FindResource("IconRefresh"), Stroke = new SolidColorBrush(Color.FromArgb(185, 255, 255, 255)), StrokeThickness = 1.8, Stretch = Stretch.Uniform, Width = 9.5, Height = 9.5 }
            };
            refBtn.Click += (_, ev) => { ev.Handled = true; _ = AiQuotaService.Shared.RefreshNowAsync(force: true); };
            rightHdr.Children.Add(refBtn);
            hdr.Children.Add(rightHdr);
            Grid.SetRow(hdr, 0);
            root.Children.Add(hdr);

            if (items.Count == 0)
            {
                var empty = new TextBlock
                {
                    Text = "点击配置 AI 账号\n支持 Antigravity / Codex / Claude 多账号监控",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = Math.Round(10 * sc, 1),
                    Foreground = new SolidColorBrush(Color.FromArgb(150, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetRow(empty, 1);
                root.Children.Add(empty);
            }
            else
            {
                double ringSz = SizePreset switch { "large" => 48, "extralarge" => 58, _ => 40 };
                double half = ringSz / 2.0;
                var row = new UniformGrid { Columns = items.Count, VerticalAlignment = VerticalAlignment.Center };
                foreach (var it in items)
                {
                    Color col = it.PrimaryRemainingPercent <= 15 ? Color.FromRgb(245, 76, 76)
                        : (it.PrimaryRemainingPercent <= 35 ? Color.FromRgb(250, 166, 36) : AiQuotaService.GetBrandColor(it.ProviderId));
                    var cell = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center };
                    var rg = new Grid { Width = ringSz, Height = ringSz };
                    var canvas = new Canvas { Width = ringSz, Height = ringSz };
                    var trk = new Ellipse { Width = ringSz - 4, Height = ringSz - 4, Stroke = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)), StrokeThickness = 3.2 };
                    Canvas.SetLeft(trk, 2);
                    Canvas.SetTop(trk, 2);
                    canvas.Children.Add(trk);
                    if (it.PrimaryRemainingPercent > 0.5)
                    {
                        canvas.Children.Add(new Path
                        {
                            Stroke = new SolidColorBrush(col),
                            StrokeThickness = 3.2,
                            StrokeStartLineCap = PenLineCap.Round,
                            StrokeEndLineCap = PenLineCap.Round,
                            Data = CalculatorTabView.BuildArcGeometry(half, half, half - 2, 0, Math.Clamp(it.PrimaryRemainingPercent / 100.0, 0.02, 0.9999))
                        });
                    }
                    rg.Children.Add(canvas);
                    var icon = AiQuotaService.BuildProviderIconElement(it.ProviderId, AiQuotaService.GetBrandColor(it.ProviderId), Math.Round(12 * sc, 1));
                    icon.HorizontalAlignment = HorizontalAlignment.Center;
                    icon.VerticalAlignment = VerticalAlignment.Center;
                    rg.Children.Add(icon);
                    cell.Children.Add(rg);
                    cell.Children.Add(new TextBlock
                    {
                        Text = it.FormatCenterText(s.AiQuotaShowRemaining),
                        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                        FontSize = Math.Round(10 * sc, 1),
                        FontWeight = FontWeights.Bold,
                        Foreground = Brushes.White,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        Margin = new Thickness(0, 3, 0, 0)
                    });
                    cell.Children.Add(new TextBlock
                    {
                        Text = it.CardTitle,
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = Math.Round(8.8 * sc, 1),
                        Foreground = new SolidColorBrush(Color.FromArgb(145, 255, 255, 255)),
                        HorizontalAlignment = HorizontalAlignment.Center,
                        TextTrimming = TextTrimming.CharacterEllipsis
                    });
                    row.Children.Add(cell);
                }
                Grid.SetRow(row, 1);
                root.Children.Add(row);
            }

            card.Child = root;
            return card;
        }
    }
}
