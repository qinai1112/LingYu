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
        private string[] providerKeys=Array.Empty<string>();
        private readonly Dictionary<string,string> providerVisuals=new();
        private void RenderAll()
        {
            if(paused)return;
            var s = SettingsService.Shared.Current;
            var items = AiQuotaService.Shared.GetVisibleSnapshots().Take(12).ToList();
            var agents = s.AiEdgeHudShowAgents
                ? LiveActivityHub.Shared.GetExternalActivitiesSnapshot()
                    .Where(a => !string.Equals(a.Id, "local.downloads", StringComparison.OrdinalIgnoreCase))
                    .OrderByDescending(a=>a.Status==LiveActivityStatus.Waiting).ThenByDescending(a=>a.Priority).ToList()
                : new List<LiveActivityItem>();

            bool left = IsLeftDock;
            bool expanded = IsExpandedRail;
            double sc = s.GetAiEdgeHudScaleFactor();
            if (Math.Abs(sc - _lastAppliedHudScale) > 0.001)
            {
                _lastAppliedHudScale = sc;
                providerVisuals.Clear();
                ProviderIconsPanel.Children.Clear();
            }

            // Arrange MainRow children for Left vs Right dock
            if(previousSide!=left || wasBottom!=IsBottomDock)
            {
            previousSide=left;
            MainRow.Children.Clear();
            wasBottom = IsBottomDock;
            MainRow.Orientation = wasBottom ? Orientation.Vertical : Orientation.Horizontal;
            MainRow.VerticalAlignment = wasBottom ? VerticalAlignment.Bottom : VerticalAlignment.Center;
            MainRow.HorizontalAlignment = wasBottom ? HorizontalAlignment.Center : left ? HorizontalAlignment.Left : HorizontalAlignment.Right;
            var direction = wasBottom ? Orientation.Horizontal : Orientation.Vertical;
            ((StackPanel)IconRailShell.Child).Orientation = direction;
            ProviderIconsPanel.Orientation = direction;
            GlowSegmentsPanel.Orientation = direction;
            AgentsDivider.Width = wasBottom ? 1 : 24;
            AgentsDivider.Height = wasBottom ? 24 : 1;
            AgentsDivider.Margin = wasBottom ? new Thickness(5,0,5,0) : new Thickness(0,5,0,5);
            GlowBarShell.Padding = wasBottom ? new Thickness(8,2.5,8,2.5) : new Thickness(2.5,8,2.5,8);
            if (wasBottom)
            {
                MainRow.Children.Add(InwardHost);
                MainRow.Children.Add(IconRailShell);
                MainRow.Children.Add(GlowBarHost);
            }
            else if (left)
            {
                MainRow.Children.Add(GlowBarHost);
                MainRow.Children.Add(IconRailShell);
                MainRow.Children.Add(InwardHost);
            }
            else
            {
                MainRow.Children.Add(InwardHost);
                MainRow.Children.Add(IconRailShell);
                MainRow.Children.Add(GlowBarHost);
            }

            }
            if (IsBottomDock)
            {
                double pad5 = Math.Round(5 * sc);
                double pad8 = Math.Round(8 * sc);
                GlowBarHost.Padding = new Thickness(0, pad5, 0, 0);
                GlowBarShell.CornerRadius = new CornerRadius(pad5, pad5, 0, 0);
                IconRailShell.Padding = new Thickness(pad8, pad5, pad8, pad5);
                DragHandle.Width = Math.Round(12 * sc);
                DragHandle.Height = Math.Round(28 * sc);
                if (DragHandle.Child is Border grip)
                {
                    grip.Width = Math.Round(3 * sc);
                    grip.Height = Math.Round(18 * sc);
                }
            }
            else
            {
                GlowBarHost.Padding = left ? new Thickness(0, 0, Math.Round(6 * sc), 0) : new Thickness(Math.Round(6 * sc), 0, 0, 0);
                GlowBarShell.CornerRadius = left ? new CornerRadius(0, Math.Round(5 * sc), Math.Round(5 * sc), 0) : new CornerRadius(Math.Round(5 * sc), 0, 0, Math.Round(5 * sc));
                IconRailShell.Padding = new Thickness(Math.Round(5 * sc), Math.Round(8 * sc), Math.Round(5 * sc), Math.Round(8 * sc));
                DragHandle.Width = Math.Round(32 * sc);
                DragHandle.Height = Math.Round(12 * sc);
                if (DragHandle.Child is Border grip)
                {
                    grip.Width = Math.Round(18 * sc);
                    grip.Height = Math.Round(3 * sc);
                }
            }
            IconRailShell.CornerRadius = new CornerRadius(Math.Round((s.AiEdgeHudShowPercent ? 18 : 23) * sc));
            IconRailShell.BorderBrush = MakeLiquidGlassBorder(76, 16, 36);
            DetailCardShell.Width = Math.Round(284 * sc);
            DetailCardShell.CornerRadius = new CornerRadius(Math.Round(14 * sc));
            DetailCardShell.Padding = new Thickness(Math.Round(12 * sc));
            DetailCardShell.BorderBrush = MakeLiquidGlassBorder(82, 14, 38);
            AgentsDrawerShell.Width = Math.Round(284 * sc);
            AgentsDrawerShell.CornerRadius = new CornerRadius(Math.Round(14 * sc));
            AgentsDrawerShell.Padding = new Thickness(Math.Round(12 * sc));
            AgentsDrawerShell.BorderBrush = MakeLiquidGlassBorder(82, 14, 38);
            HoverQuickPill.CornerRadius = new CornerRadius(Math.Round(10 * sc));
            HoverQuickPill.Padding = new Thickness(Math.Round(10 * sc), Math.Round(6 * sc), Math.Round(10 * sc), Math.Round(6 * sc));
            AgentsDrawerBtn.Width = Math.Round(30 * sc);
            AgentsDrawerBtn.Height = Math.Round(30 * sc);
            AgentsRingBorder.Width = Math.Round(28 * sc);
            AgentsRingBorder.Height = Math.Round(28 * sc);
            AgentsIconPath.Width = Math.Round(11.5 * sc);
            AgentsIconPath.Height = Math.Round(11.5 * sc);

            GlowBarHost.Visibility = expanded ? Visibility.Collapsed : Visibility.Visible;
            IconRailShell.Visibility = expanded ? Visibility.Visible : Visibility.Collapsed;

            // 1. Render L0 Glow Bar Segments (orientation-aware without post-swap)
            bool bottom = IsBottomDock;
            GlowSegmentsPanel.Children.Clear();
            if (items.Count == 0)
            {
                GlowSegmentsPanel.Children.Add(new Border
                {
                    Width = bottom ? Math.Round(22 * sc) : Math.Round(3.5 * sc, 1),
                    Height = bottom ? Math.Round(3.5 * sc, 1) : Math.Round(22 * sc),
                    CornerRadius = new CornerRadius(2),
                    Background = new SolidColorBrush(Color.FromArgb(180, 56, 189, 248))
                });
            }
            else
            {
                foreach (var it in items)
                {
                    var segColor = GetGlowSegmentColor(it);
                    GlowSegmentsPanel.Children.Add(new Border
                    {
                        Width = bottom ? Math.Round(16 * sc) : Math.Round(3.5 * sc, 1),
                        Height = bottom ? Math.Round(3.5 * sc, 1) : Math.Round(16 * sc),
                        Margin = bottom
                            ? new Thickness(Math.Round(2 * sc), 0, Math.Round(2 * sc), 0)
                            : new Thickness(0, Math.Round(2 * sc), 0, Math.Round(2 * sc)),
                        CornerRadius = new CornerRadius(2),
                        Background = new SolidColorBrush(segColor)
                    });
                }
            }
            if (agents.Count > 0)
            {
                bool waiting = agents.Any(a => a.Status == LiveActivityStatus.Waiting);
                GlowSegmentsPanel.Children.Add(new Ellipse
                {
                    Width = Math.Round(5.5 * sc, 1),
                    Height = Math.Round(5.5 * sc, 1),
                    Margin = bottom
                        ? new Thickness(Math.Round(3 * sc), 0, 0, 0)
                        : new Thickness(0, Math.Round(3 * sc), 0, 0),
                    Fill = new SolidColorBrush(waiting ? Color.FromRgb(245, 158, 11) : Color.FromRgb(56, 189, 248))
                });
            }

            // 2. Render L0/L1 Provider Icons Rail
            var keys=items.Select(x=>x.SnapshotKey).ToArray();
            if(!keys.SequenceEqual(providerKeys))
            {
                providerKeys=keys;providerVisuals.Clear();ProviderIconsPanel.Children.Clear();
            }
            if (items.Count == 0 && ProviderIconsPanel.Children.Count==0)
            {
                var probeBtn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 32,
                    Height = 32,
                    ToolTip = "点击探测 AI 额度",
                    Content = new Path
                    {
                        Data = (Geometry)FindResource("IconGauge"),
                        Stroke = new SolidColorBrush(Color.FromRgb(56, 189, 248)),
                        StrokeThickness = 1.8,
                        Stretch = Stretch.Uniform,
                        Width = 14,
                        Height = 14
                    }
                };
                probeBtn.Click += (_, _) => _ = AiQuotaService.Shared.RefreshNowAsync(force: true);
                ProviderIconsPanel.Children.Add(probeBtn);
            }
            else
            {
                var providerCounts = items
                    .GroupBy(x => x.ProviderId, StringComparer.OrdinalIgnoreCase)
                    .ToDictionary(g => g.Key, g => g.Count(), StringComparer.OrdinalIgnoreCase);
                var providerSeen = new Dictionary<string, int>(StringComparer.OrdinalIgnoreCase);

                foreach (var it in items)
                {
                    int? badgeIndex = null;
                    if (providerCounts.TryGetValue(it.ProviderId, out int pCount) && pCount > 1)
                    {
                        providerSeen.TryGetValue(it.ProviderId, out int seen);
                        seen++;
                        providerSeen[it.ProviderId] = seen;
                        badgeIndex = seen;
                    }
                    string key=it.SnapshotKey;
                    string signature=$"{it.Available}:{it.CachedSince}:{it.PrimaryRemainingPercent}:{it.Secondary?.RemainingPercent}:{s.AiQuotaShowRemaining}:{s.AiEdgeHudShowPercent}:{_selectedKey==key}:{_hoveredKey==key}:{GetHealthColor(it)}:{badgeIndex}:{sc:0.00}";
                    if(providerVisuals.TryGetValue(key,out var previous)&&previous==signature)continue;
                    providerVisuals[key]=signature;
                    int index=Array.IndexOf(keys,key);
                    var refreshed=(Grid)BuildProviderRailButton(it, s.AiQuotaShowRemaining, s.AiEdgeHudShowPercent, badgeIndex, sc);
                    if(index>=ProviderIconsPanel.Children.Count)ProviderIconsPanel.Children.Add(refreshed);
                    else if(ProviderIconsPanel.Children[index] is Grid current)
                    {
                        current.Width = refreshed.Width;
                        current.Height = refreshed.Height;
                        current.Margin = refreshed.Margin;
                        current.Children.Clear();
                        while(refreshed.Children.Count>0)
                        {
                            var child=refreshed.Children[0];
                            refreshed.Children.RemoveAt(0);
                            current.Children.Add(child);
                        }
                    }
                }
            }

            bool animate = agents.Count > 0 && expanded && IsVisible && SystemParameters.ClientAreaAnimation;
            if (animate != agentAnimating)
            {
                agentAnimating = animate;
                var rotation = new RotateTransform();
                AgentsRingBorder.RenderTransformOrigin = new Point(.5,.5);
                AgentsRingBorder.RenderTransform = rotation;
                AgentsRingBorder.StrokeDashArray = animate ? new DoubleCollection { 12, 4, 2, 4 } : null;
                if (animate) rotation.BeginAnimation(RotateTransform.AngleProperty,
                    new DoubleAnimation(0,360,TimeSpan.FromSeconds(2.4)) { RepeatBehavior=RepeatBehavior.Forever });
                AgentsIconPath.BeginAnimation(OpacityProperty, animate ? new DoubleAnimation(.58,1,TimeSpan.FromSeconds(1.1))
                    { AutoReverse=true, RepeatBehavior=RepeatBehavior.Forever } : null);
            }

            // 3. Agents trigger button
            if (agents.Count > 0)
            {
                bool hasWaiting = agents.Any(a => a.Status == LiveActivityStatus.Waiting);
                Color agColor = hasWaiting ? Color.FromRgb(245, 158, 11) : Color.FromRgb(56, 189, 248);
                AgentsDivider.Visibility = Visibility.Visible;
                AgentsDrawerBtn.Visibility = Visibility.Visible;
                AgentsRingBorder.Stroke = new SolidColorBrush(Color.FromArgb(165, agColor.R, agColor.G, agColor.B));
                AgentsIconPath.Stroke = new SolidColorBrush(agColor);
                AgentsCountBadge.Background = new SolidColorBrush(agColor);
                AgentsCountText.Text = agents.Count.ToString();
            }
            else
            {
                AgentsDivider.Visibility = Visibility.Collapsed;
                AgentsDrawerBtn.Visibility = Visibility.Collapsed;
                _showAgentsDrawer = false;
            }

            // 4. Inward Overlay (Detail Card > Agents Drawer > Hover Quick Pill)
            HoverQuickPill.Visibility = Visibility.Collapsed;
            DetailCardShell.Visibility = Visibility.Collapsed;
            AgentsDrawerShell.Visibility = Visibility.Collapsed;

            var selected = _selectedKey != null ? items.FirstOrDefault(x => x.SnapshotKey == _selectedKey) : null;
            if (selected != null)
            {
                RenderDetailCard(selected, s.AiQuotaShowRemaining);
                DetailCardShell.Visibility = Visibility.Visible;
            }
            else if (_showAgentsDrawer && agents.Count > 0)
            {
                RenderAgentsDrawer(agents);
                AgentsDrawerShell.Visibility = Visibility.Visible;
            }
            else if (_hoveredKey != null)
            {
                var hov = items.FirstOrDefault(x => x.SnapshotKey == _hoveredKey);
                if (hov != null)
                {
                    RenderHoverQuickPill(hov, s.AiQuotaShowRemaining);
                    HoverQuickPill.Visibility = Visibility.Visible;
                }
            }

            bool panel=DetailCardShell.Visibility==Visibility.Visible||AgentsDrawerShell.Visibility==Visibility.Visible||HoverQuickPill.Visibility==Visibility.Visible;
            InwardHost.Visibility = panel ? Visibility.Visible : Visibility.Collapsed;
            if(IsVisible && SystemParameters.ClientAreaAnimation)
            {
                void Enter(FrameworkElement element)
                {
                    var shift=new TranslateTransform();
                    element.RenderTransform=shift;
                    var duration=TimeSpan.FromMilliseconds(165);
                    shift.BeginAnimation(IsBottomDock ? TranslateTransform.YProperty : TranslateTransform.XProperty,new System.Windows.Media.Animation.DoubleAnimation(IsBottomDock ? 8 : left?-8:8,0,duration){DecelerationRatio=.8});
                    element.BeginAnimation(OpacityProperty,new System.Windows.Media.Animation.DoubleAnimation(.25,1,duration));
                }
                if(expanded&&!previousExpanded)Enter(IconRailShell);
                if(panel&&!showingPanel)Enter(InwardHost);
            }
            previousExpanded=expanded;showingPanel=panel;
            RepositionWindow(items.Count, agents.Count > 0);
        }

        private UIElement BuildProviderRailButton(AiQuotaSnapshotItem item, bool showRemaining, bool showPercent, int? accountIndexBadge = null, double sc = 1.0)
        {
            string key = item.SnapshotKey;
            bool isSelected = _selectedKey == key;
            bool isHovered = _hoveredKey == key;
            Color health = GetHealthColor(item);
            Color brand = AiQuotaService.GetBrandColor(item.ProviderId);

            double primaryPct = item.Available ? (showRemaining ? item.PrimaryRemainingPercent : (100.0 - item.PrimaryRemainingPercent)) : 0;
            double? secPct = (item.Available && item.Secondary != null)
                ? (showRemaining ? item.Secondary.RemainingPercent : item.Secondary.UsedPercent)
                : null;

            double cell = Math.Round(34.0 * sc);
            double half = cell / 2.0;
            double outerD = Math.Round(30.0 * sc);
            double outerInset = (cell - outerD) / 2.0;
            double innerD = Math.Round(22.5 * sc);
            double innerInset = (cell - innerD) / 2.0;
            double strokeW = Math.Round(2.5 * sc, 1);
            double innerStrokeW = Math.Round(1.8 * sc, 1);

            var grid = new Grid { Background=Brushes.Transparent, Width = cell, Height = cell, Margin = new Thickness(0, Math.Round(2 * sc), 0, Math.Round(2 * sc)), Cursor = Cursors.Hand };

            if (showPercent)
            {
                var bg = new Border
                {
                    CornerRadius = new CornerRadius(Math.Round(9 * sc)),
                    Background = new SolidColorBrush(Color.FromArgb((byte)(isSelected ? 46 : (isHovered ? 28 : 14)), 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(isSelected ? Color.FromArgb(215, health.R, health.G, health.B) : Color.FromArgb(28, 255, 255, 255)),
                    BorderThickness = new Thickness(1)
                };
                var sp = new StackPanel { VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
                var icon = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, Math.Round(10.5 * sc, 1));
                icon.HorizontalAlignment = HorizontalAlignment.Center;
                sp.Children.Add(icon);
                sp.Children.Add(new TextBlock
                {
                    Text = item.FormatCenterText(showRemaining),
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = Math.Round(8.5 * sc, 1),
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(item.Available ? health : Color.FromArgb(140, 255, 255, 255)),
                    HorizontalAlignment = HorizontalAlignment.Center,
                    Margin = new Thickness(0, 1, 0, 0)
                });
                bg.Child = sp;
                grid.Children.Add(bg);
            }
            else
            {
                if (isSelected || isHovered)
                {
                    grid.Children.Add(new Ellipse
                    {
                        Width = cell,
                        Height = cell,
                        Fill = new SolidColorBrush(Color.FromArgb((byte)(isSelected ? 42 : 24), 255, 255, 255))
                    });
                }

                var canvas = new Canvas { Width = cell, Height = cell };
                var outerTrack = new Ellipse
                {
                    Width = outerD,
                    Height = outerD,
                    Stroke = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)),
                    StrokeThickness = strokeW
                };
                Canvas.SetLeft(outerTrack, outerInset);
                Canvas.SetTop(outerTrack, outerInset);
                canvas.Children.Add(outerTrack);

                if (item.Available && primaryPct > 0.5)
                {
                    canvas.Children.Add(new Path
                    {
                        Stroke = new SolidColorBrush(health),
                        StrokeThickness = strokeW,
                        StrokeStartLineCap = PenLineCap.Round,
                        StrokeEndLineCap = PenLineCap.Round,
                        Data = CalculatorTabView.BuildArcGeometry(half, half, outerD / 2.0, 0, Math.Min(0.9999, primaryPct / 100.0))
                    });
                }

                if (secPct.HasValue)
                {
                    var innerTrack = new Ellipse
                    {
                        Width = innerD,
                        Height = innerD,
                        Stroke = new SolidColorBrush(Color.FromArgb(26, 255, 255, 255)),
                        StrokeThickness = innerStrokeW
                    };
                    Canvas.SetLeft(innerTrack, innerInset);
                    Canvas.SetTop(innerTrack, innerInset);
                    canvas.Children.Add(innerTrack);

                    if (secPct.Value > 0.5)
                    {
                        canvas.Children.Add(new Path
                        {
                            Stroke = new SolidColorBrush(Color.FromArgb(210, brand.R, brand.G, brand.B)),
                            StrokeThickness = innerStrokeW,
                            StrokeStartLineCap = PenLineCap.Round,
                            StrokeEndLineCap = PenLineCap.Round,
                            Data = CalculatorTabView.BuildArcGeometry(half, half, innerD / 2.0, 0, Math.Min(0.9999, secPct.Value / 100.0))
                        });
                    }
                }

                grid.Children.Add(canvas);
                var icon = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, Math.Round(11.5 * sc, 1));
                icon.HorizontalAlignment = HorizontalAlignment.Center;
                icon.VerticalAlignment = VerticalAlignment.Center;
                grid.Children.Add(icon);
            }

            if (accountIndexBadge.HasValue)
            {
                double bSize = Math.Round(13 * sc);
                var badge = new Border
                {
                    Width = bSize,
                    Height = bSize,
                    CornerRadius = new CornerRadius(bSize / 2.0),
                    Background = new SolidColorBrush(Color.FromArgb(240, 24, 26, 32)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(145, 255, 255, 255)),
                    BorderThickness = new Thickness(0.8),
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Bottom,
                    Margin = new Thickness(0, 0, -1, -1),
                    Child = new TextBlock
                    {
                        Text = accountIndexBadge.Value.ToString(System.Globalization.CultureInfo.InvariantCulture),
                        FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                        FontSize = Math.Round(8 * sc, 1),
                        FontWeight = FontWeights.Bold,
                        Foreground = Brushes.White,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center
                    }
                };
                grid.Children.Add(badge);
            }

            grid.MouseEnter += (_, _) =>
            {
                _hoverCollapseTimer.Stop();
                if (_selectedKey == null && !_showAgentsDrawer && _hoveredKey != key)
                {
                    _hoveredKey = key;
                    RenderAll();
                }
            };
            grid.MouseLeave += async (_, _) =>
            {
                await System.Threading.Tasks.Task.Delay(205);
                if(IsVisible && !grid.IsMouseOver && !InwardHost.IsMouseOver && _hoveredKey==key && _selectedKey==null && !_showAgentsDrawer)
                {
                    _hoveredKey=null;
                    RenderAll();
                }
            };
            grid.MouseLeftButtonUp += (_, ev) =>
            {
                ev.Handled = true;
                _hoverCollapseTimer.Stop();
                if (_selectedKey == key)
                {
                    _selectedKey = null;
                }
                else
                {
                    _showAgentsDrawer = false;
                    _hoveredKey = null;
                    _selectedKey = key;
                    if (AiQuotaService.Shared.BillingSummary == null)
                    {
                        _ = AiQuotaService.Shared.RefreshBillingAsync(forceRescan: false);
                    }
                }
                RenderAll();
            };

            return grid;
        }
    }
}
