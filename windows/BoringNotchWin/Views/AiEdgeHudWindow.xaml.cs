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
    public static class AiEdgeHudManager
    {
        private static AiEdgeHudWindow? _window;
        private static bool _started;

        public static void Start()
        {
            if (_started) return;
            _started = true;
            SettingsService.Shared.SettingsChanged += OnSettingsChanged;
            SyncLifecycle();
        }

        public static void Shutdown()
        {
            SettingsService.Shared.SettingsChanged -= OnSettingsChanged;
            _started = false;
            Application.Current?.Dispatcher.Invoke(() =>
            {
                if (_window != null)
                {
                    try { _window.Close(); } catch { }
                    _window = null;
                }
            });
        }

        private static void OnSettingsChanged()
        {
            Application.Current?.Dispatcher.BeginInvoke(SyncLifecycle);
        }

        private static bool locked,sleeping;
        public static void Pause(bool value,bool session)
        {
            Application.Current?.Dispatcher.BeginInvoke(()=>{
                if(session)locked=value;else sleeping=value;
                if(!_started || _window==null)return;
                _window.SetPaused(locked||sleeping);
            });
        }
        public static void SyncLifecycle()
        {
            var s = SettingsService.Shared.Current;
            bool shouldShow = !App.IsSmokeTestMode && s.AiQuotaEnabled && s.AiEdgeHudEnabled;
            if (!shouldShow)
            {
                if (_window != null)
                {
                    try { _window.Close(); } catch { }
                    _window = null;
                }
                return;
            }

            if (_window == null)
            {
                _window = new AiEdgeHudWindow();
                _window.Show();
                _window.SetPaused(locked||sleeping);
            }
            else
            {
                _window.RefreshFromSettings();
            }
        }
    }

    public partial class AiEdgeHudWindow : Window
    {
        private IntPtr _hwnd;
        private readonly FullscreenMonitorService _fullscreen = new();
        private readonly DispatcherTimer _hoverCollapseTimer;
        private readonly DispatcherTimer _fullscreenTimer;
        private readonly DispatcherTimer _agentAutoHideTimer;
        private readonly Action _quotaHandler;
        private readonly Action _hubHandler;

        private bool _isRailHovered;
        private string? _hoveredKey;
        private string? _selectedKey;
        private bool _showAgentsDrawer;
        private bool _showBurnRate;
        private bool _isDragging;
        private readonly HashSet<string> alerted=new();
        private readonly Queue<string> alertOrder=new();
        private bool previousExpanded;
        private bool? previousSide;
        private bool showingPanel;

        public AiEdgeHudWindow()
        {
            InitializeComponent();

            _hoverCollapseTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(220) };
            _hoverCollapseTimer.Tick += (_, _) =>
            {
                _hoverCollapseTimer.Stop();
                if (_selectedKey == null && !_showAgentsDrawer && !_isDragging && !IsMouseOver)
                {
                    _hoveredKey = null;
                    _isRailHovered = false;
                    RenderAll();
                }
            };

            _fullscreenTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(1500) };
            _fullscreenTimer.Tick += (_, _) => CheckFullscreenVisibility();

            _agentAutoHideTimer = new DispatcherTimer { Interval = TimeSpan.FromSeconds(6) };
            _agentAutoHideTimer.Tick += (_, _) =>
            {
                _agentAutoHideTimer.Stop();
                if (_showAgentsDrawer && !IsMouseOver)
                {
                    _showAgentsDrawer = false;
                    _isRailHovered = false;
                    RenderAll();
                }
            };

            _quotaHandler = () => Dispatcher.BeginInvoke(()=>{if(IsVisible)RenderAll();});
            _hubHandler = () => Dispatcher.BeginInvoke(OnExternalActivitiesUpdated);

            SourceInitialized += OnSourceInitialized;
            Loaded += (_, _) =>
            {
                AiQuotaService.Shared.StateChanged += _quotaHandler;
                LiveActivityHub.Shared.StateChanged += _hubHandler;
                _fullscreenTimer.Start();
                RenderAll();
            };
            Closed += (_, _) =>
            {
                _hoverCollapseTimer.Stop();
                _fullscreenTimer.Stop();
                _agentAutoHideTimer.Stop();
                AiQuotaService.Shared.StateChanged -= _quotaHandler;
                LiveActivityHub.Shared.StateChanged -= _hubHandler;
            };
            PreviewKeyDown += (_, e) =>
            {
                if (e.Key == Key.Escape)
                {
                    DismissOverlays();
                }
            };
        }

        private void OnSourceInitialized(object? sender, EventArgs e)
        {
            _hwnd = new WindowInteropHelper(this).Handle;
            if (_hwnd != IntPtr.Zero)
            {
                long ex = Win32Native.GetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE);
                Win32Native.SetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE, ex | Win32Native.WS_EX_NOACTIVATE | Win32Native.WS_EX_TOOLWINDOW);
                ApplyDisplayAffinity();
            }
            RepositionWindow();
        }

        public void RefreshFromSettings()
        {
            ApplyDisplayAffinity();
            CheckFullscreenVisibility();
            RenderAll();
        }

        private void ApplyDisplayAffinity()
        {
            if (_hwnd == IntPtr.Zero) return;
            uint affinity = SettingsService.Shared.Current.HideFromScreenRecording
                ? Win32Native.WDA_EXCLUDEFROMCAPTURE
                : Win32Native.WDA_NONE;
            Win32Native.SetWindowDisplayAffinity(_hwnd, affinity);
        }

        private bool paused;
        internal void SetPaused(bool value)
        {
            paused=value;
            if(value)
            {
                _fullscreenTimer.Stop();_agentAutoHideTimer.Stop();_hoverCollapseTimer.Stop();
                Visibility=Visibility.Hidden;
                _isRailHovered=false;_showAgentsDrawer=false;_hoveredKey=null;_selectedKey=null;
            }
            else{_fullscreenTimer.Start();CheckFullscreenVisibility();}
        }
        private void CheckFullscreenVisibility()
        {
            if (_hwnd == IntPtr.Zero) return;
            var s = SettingsService.Shared.Current;
            if(paused)return;
            bool hide = s.AiEdgeHudHideInFullscreen && _fullscreen.IsFullscreenAppActiveOnPrimaryMonitor(_hwnd);
            if (hide && Visibility == Visibility.Visible)
            {
                DismissOverlays();
                Visibility = Visibility.Hidden;
            }
            else if (!hide && Visibility != Visibility.Visible)
            {
                Visibility = Visibility.Visible;
                RenderAll();
            }
        }

        private bool IsLeftDock => !string.Equals(SettingsService.Shared.Current.AiEdgeHudSide, "right", StringComparison.OrdinalIgnoreCase);

        private bool IsExpandedRail
        {
            get
            {
                var s = SettingsService.Shared.Current;
                bool alwaysRail = string.Equals(s.AiEdgeHudStyle, "iconRail", StringComparison.OrdinalIgnoreCase);
                return alwaysRail || _isRailHovered || _selectedKey != null || _showAgentsDrawer || _isDragging;
            }
        }

        private string[] providerKeys=Array.Empty<string>();
        private readonly Dictionary<string,string> providerVisuals=new();
        private void RenderAll()
        {
            if(paused)return;
            var s = SettingsService.Shared.Current;
            var items = AiQuotaService.Shared.GetVisibleSnapshots().Take(8).ToList();
            var agents = s.AiEdgeHudShowAgents
                ? LiveActivityHub.Shared.GetExternalActivitiesSnapshot()
                    .Where(a => !string.Equals(a.Id, "local.downloads", StringComparison.OrdinalIgnoreCase))
                    .OrderByDescending(a=>a.Status==LiveActivityStatus.Waiting).ThenByDescending(a=>a.Priority).ToList()
                : new List<LiveActivityItem>();

            bool left = IsLeftDock;
            bool expanded = IsExpandedRail;

            // Arrange MainRow children for Left vs Right dock
            if(previousSide!=left)
            {
            previousSide=left;
            MainRow.Children.Clear();
            MainRow.HorizontalAlignment = left ? HorizontalAlignment.Left : HorizontalAlignment.Right;
            if (left)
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
            GlowBarHost.Padding = left ? new Thickness(0, 0, 6, 0) : new Thickness(6, 0, 0, 0);
            GlowBarShell.CornerRadius = left ? new CornerRadius(0, 5, 5, 0) : new CornerRadius(5, 0, 0, 5);
            IconRailShell.CornerRadius = new CornerRadius(s.AiEdgeHudShowPercent ? 18 : 23);

            GlowBarHost.Visibility = expanded ? Visibility.Collapsed : Visibility.Visible;
            IconRailShell.Visibility = expanded ? Visibility.Visible : Visibility.Collapsed;

            // 1. Render L0 Glow Bar Segments
            GlowSegmentsPanel.Children.Clear();
            if (items.Count == 0)
            {
                GlowSegmentsPanel.Children.Add(new Border
                {
                    Width = 3.5,
                    Height = 22,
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
                        Width = 3.5,
                        Height = 16,
                        Margin = new Thickness(0, 2, 0, 2),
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
                    Width = 5.5,
                    Height = 5.5,
                    Margin = new Thickness(0, 3, 0, 0),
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
                foreach (var it in items)
                {
                    string key=it.SnapshotKey;
                    string signature=$"{it.Available}:{it.PrimaryRemainingPercent}:{it.Secondary?.RemainingPercent}:{s.AiQuotaShowRemaining}:{s.AiEdgeHudShowPercent}:{_selectedKey==key}:{_hoveredKey==key}:{GetHealthColor(it)}";
                    if(providerVisuals.TryGetValue(key,out var previous)&&previous==signature)continue;
                    providerVisuals[key]=signature;
                    int index=Array.IndexOf(keys,key);
                    var refreshed=(Grid)BuildProviderRailButton(it, s.AiQuotaShowRemaining, s.AiEdgeHudShowPercent);
                    if(index>=ProviderIconsPanel.Children.Count)ProviderIconsPanel.Children.Add(refreshed);
                    else if(ProviderIconsPanel.Children[index] is Grid current)
                    {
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
            if(IsVisible && SystemParameters.ClientAreaAnimation)
            {
                void Enter(FrameworkElement element)
                {
                    var shift=new TranslateTransform();
                    element.RenderTransform=shift;
                    var duration=TimeSpan.FromMilliseconds(165);
                    shift.BeginAnimation(TranslateTransform.XProperty,new System.Windows.Media.Animation.DoubleAnimation(left?-8:8,0,duration){DecelerationRatio=.8});
                    element.BeginAnimation(OpacityProperty,new System.Windows.Media.Animation.DoubleAnimation(.25,1,duration));
                }
                if(expanded&&!previousExpanded)Enter(IconRailShell);
                if(panel&&!showingPanel)Enter(InwardHost);
            }
            previousExpanded=expanded;showingPanel=panel;
            RepositionWindow(items.Count, agents.Count > 0);
        }

        private UIElement BuildProviderRailButton(AiQuotaSnapshotItem item, bool showRemaining, bool showPercent)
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

            var grid = new Grid { Background=Brushes.Transparent, Width = 34, Height = 34, Margin = new Thickness(0, 2, 0, 2), Cursor = Cursors.Hand };

            if (showPercent)
            {
                var bg = new Border
                {
                    CornerRadius = new CornerRadius(9),
                    Background = new SolidColorBrush(Color.FromArgb((byte)(isSelected ? 46 : (isHovered ? 28 : 14)), 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(isSelected ? Color.FromArgb(215, health.R, health.G, health.B) : Color.FromArgb(28, 255, 255, 255)),
                    BorderThickness = new Thickness(1)
                };
                var sp = new StackPanel { VerticalAlignment = VerticalAlignment.Center, HorizontalAlignment = HorizontalAlignment.Center };
                var icon = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, 10.5);
                icon.HorizontalAlignment = HorizontalAlignment.Center;
                sp.Children.Add(icon);
                sp.Children.Add(new TextBlock
                {
                    Text = item.FormatCenterText(showRemaining),
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 8.5,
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
                        Width = 34,
                        Height = 34,
                        Fill = new SolidColorBrush(Color.FromArgb((byte)(isSelected ? 42 : 24), 255, 255, 255))
                    });
                }

                var canvas = new Canvas { Width = 34, Height = 34 };
                var outerTrack = new Ellipse
                {
                    Width = 30,
                    Height = 30,
                    Stroke = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)),
                    StrokeThickness = 2.5
                };
                Canvas.SetLeft(outerTrack, 2);
                Canvas.SetTop(outerTrack, 2);
                canvas.Children.Add(outerTrack);

                if (item.Available && primaryPct > 0.5)
                {
                    canvas.Children.Add(new Path
                    {
                        Stroke = new SolidColorBrush(health),
                        StrokeThickness = 2.5,
                        StrokeStartLineCap = PenLineCap.Round,
                        StrokeEndLineCap = PenLineCap.Round,
                        Data = CalculatorTabView.BuildArcGeometry(17, 17, 15, 0, Math.Min(0.9999, primaryPct / 100.0))
                    });
                }

                if (secPct.HasValue)
                {
                    var innerTrack = new Ellipse
                    {
                        Width = 22.5,
                        Height = 22.5,
                        Stroke = new SolidColorBrush(Color.FromArgb(26, 255, 255, 255)),
                        StrokeThickness = 1.8
                    };
                    Canvas.SetLeft(innerTrack, 5.75);
                    Canvas.SetTop(innerTrack, 5.75);
                    canvas.Children.Add(innerTrack);

                    if (secPct.Value > 0.5)
                    {
                        canvas.Children.Add(new Path
                        {
                            Stroke = new SolidColorBrush(Color.FromArgb(210, brand.R, brand.G, brand.B)),
                            StrokeThickness = 1.8,
                            StrokeStartLineCap = PenLineCap.Round,
                            StrokeEndLineCap = PenLineCap.Round,
                            Data = CalculatorTabView.BuildArcGeometry(17, 17, 11.25, 0, Math.Min(0.9999, secPct.Value / 100.0))
                        });
                    }
                }

                grid.Children.Add(canvas);
                var icon = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, 11.5);
                icon.HorizontalAlignment = HorizontalAlignment.Center;
                icon.VerticalAlignment = VerticalAlignment.Center;
                grid.Children.Add(icon);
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

        private void RenderHoverQuickPill(AiQuotaSnapshotItem item, bool showRemaining)
        {
            HoverQuickPillContent.Children.Clear();
            Color health = GetHealthColor(item);
            Color brand = AiQuotaService.GetBrandColor(item.ProviderId);
            HoverQuickPill.BorderBrush = new SolidColorBrush(Color.FromArgb(110, health.R, health.G, health.B));

            var icon = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, 12);
            icon.Margin = new Thickness(0, 0, 6, 0);
            HoverQuickPillContent.Children.Add(icon);

            HoverQuickPillContent.Children.Add(new TextBlock
            {
                Text = item.CardTitle,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = Brushes.White,
                VerticalAlignment = VerticalAlignment.Center
            });

            HoverQuickPillContent.Children.Add(new TextBlock
            {
                Text = " · ",
                Foreground = new SolidColorBrush(Color.FromArgb(95, 255, 255, 255)),
                VerticalAlignment = VerticalAlignment.Center
            });

            if (!item.Available)
            {
                HoverQuickPillContent.Children.Add(new TextBlock
                {
                    Text = item.StatusMessage ?? "暂无数据",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10.5,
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
                    FontSize = 10.5,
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
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(health),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
        }

        private void RenderDetailCard(AiQuotaSnapshotItem item, bool showRemaining)
        {
            DetailCardContent.Children.Clear();
            Color brand = AiQuotaService.GetBrandColor(item.ProviderId);
            Color health = GetHealthColor(item);

            // Header
            var hdr = new Grid { Margin = new Thickness(0, 0, 0, 7) };
            var leftStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
            var icon = AiQuotaService.BuildProviderIconElement(item.ProviderId, brand, 14);
            icon.Margin = new Thickness(0, 0, 6, 0);
            leftStack.Children.Add(icon);

            var titles = new StackPanel();
            titles.Children.Add(new TextBlock
            {
                Text = item.CardTitle,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 12,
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
                    FontSize = 9.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(135, 255, 255, 255)),
                    MaxWidth = 148,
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
                qStack.Children.Add(BuildProgressBar(item.PrimaryRemainingPercent / 100.0, health));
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
                    Color sc = su >= 90 ? Color.FromRgb(239, 68, 68) : (su >= 70 ? Color.FromRgb(245, 158, 11) : Color.FromArgb(215, brand.R, brand.G, brand.B));
                    var secRow = BuildWindowRow(item.Secondary, showRemaining, sc);
                    secRow.Margin = new Thickness(0, 6, 0, 0);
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
            var sp = new StackPanel();
            var top = new Grid { Margin = new Thickness(0, 0, 0, 3) };
            top.Children.Add(new TextBlock
            {
                Text = win.Label,
                FontSize = 10.5,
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
                    FontSize = 9.5,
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
                    FontSize = 10,
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(tint),
                    HorizontalAlignment = HorizontalAlignment.Right
                });
            }
            sp.Children.Add(top);
            double ratio = (showRemaining ? win.RemainingPercent : win.UsedPercent) / 100.0;
            sp.Children.Add(BuildProgressBar(ratio, tint));
            return sp;
        }

        private static Border BuildProgressBar(double ratio, Color tint)
        {
            double clamped = Math.Clamp(ratio, 0, 1);
            var track = new Border
            {
                Height = 5.5,
                CornerRadius = new CornerRadius(3),
                Background = new SolidColorBrush(Color.FromArgb(28, 255, 255, 255)),
                ClipToBounds = true
            };
            if (clamped > 0.005)
            {
                track.Child = new Border
                {
                    HorizontalAlignment = HorizontalAlignment.Left,
                    Width = Math.Max(5, 232 * clamped),
                    CornerRadius = new CornerRadius(3),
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
                        Text = "✕",
                        FontSize = 9,
                        Foreground = new SolidColorBrush(Color.FromArgb(120, 255, 255, 255)),
                        HorizontalAlignment = HorizontalAlignment.Right,
                        Cursor = Cursors.Hand
                    };
                    xBtn.MouseLeftButtonUp += (_, _) =>
                    {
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

        private void OnExternalActivitiesUpdated()
        {
            if(!IsVisible)return;
            var s = SettingsService.Shared.Current;
            if (!s.AiEdgeHudShowAgents) return;

            var list = LiveActivityHub.Shared.GetExternalActivitiesSnapshot()
                .Where(a => !string.Equals(a.Id, "local.downloads", StringComparison.OrdinalIgnoreCase))
                .ToList();
            var urgent = list.OrderByDescending(x=>x.Status==LiveActivityStatus.Waiting)
                .FirstOrDefault(x=>x.Source==LiveActivitySource.AiAgent && (x.Status is LiveActivityStatus.Waiting or LiveActivityStatus.Success or LiveActivityStatus.Error) && !alerted.Contains(AgentInbox.Key(x)));
            if (urgent != null)
            {
                string sig=AgentInbox.Key(urgent);
                if (_selectedKey == null && alerted.Add(sig))
                {
                    alertOrder.Enqueue(sig);
                    if(alertOrder.Count>256)alerted.Remove(alertOrder.Dequeue());
                    _showAgentsDrawer = true;
                    _hoveredKey = null;
                    _agentAutoHideTimer.Stop();
                    if (urgent.Status != LiveActivityStatus.Waiting)
                    {
                        _agentAutoHideTimer.Start();
                    }
                }
            }
            RenderAll();
        }

        private void RepositionWindow(int itemCount = -1, bool hasAgents = false)
        {
            if (itemCount < 0)
            {
                itemCount = Math.Max(1, Math.Min(8, AiQuotaService.Shared.GetVisibleSnapshots().Count));
                hasAgents = SettingsService.Shared.Current.AiEdgeHudShowAgents
                    && LiveActivityHub.Shared.GetExternalActivitiesSnapshot()
                        .Any(a => !string.Equals(a.Id, "local.downloads", StringComparison.OrdinalIgnoreCase));
            }
            int count = Math.Max(1, itemCount);
            double railH = count * 38.0 + (hasAgents ? 42.0 : 0.0) + 64.0;
            double baseH = Math.Clamp(railH, 136.0, 440.0);

            double w;
            double h;
            if (_selectedKey != null || _showAgentsDrawer)
            {
                w = 372;
                h = Math.Max(baseH, 286);
            }
            else if (_hoveredKey != null)
            {
                w = 356;
                h = Math.Max(baseH, 136);
            }
            else if (IsExpandedRail)
            {
                w = 68;
                h = baseH;
            }
            else
            {
                w = 18;
                h = Math.Max(92, count * 22.0 + (hasAgents ? 20.0 : 0.0) + 26.0);
            }

            Width = w;
            Height = h;

            var wa = SystemParameters.WorkArea;
            double ratio = Math.Clamp(SettingsService.Shared.Current.AiEdgeHudVerticalRatio, 0.14, 0.86);
            Left = IsLeftDock ? wa.Left : (wa.Right - w);
            double rawTop = wa.Top + wa.Height * ratio - h / 2.0;
            Top = Math.Clamp(rawTop, wa.Top + 16, Math.Max(wa.Top + 16, wa.Bottom - h - 16));
        }

        private void OnRootMouseEnter(object sender, MouseEventArgs e)
        {
            _hoverCollapseTimer.Stop();
            if (!_isRailHovered)
            {
                _isRailHovered = true;
                RenderAll();
            }
        }

        private void OnRailAreaMouseEnter(object sender, MouseEventArgs e)
        {
            _hoverCollapseTimer.Stop();
            if (!_isRailHovered)
            {
                _isRailHovered = true;
                RenderAll();
            }
        }

        private void OnRootMouseLeave(object sender, MouseEventArgs e)
        {
            if (_selectedKey == null && !_showAgentsDrawer && !_isDragging)
            {
                _hoverCollapseTimer.Stop();
                _hoverCollapseTimer.Start();
            }
        }

        private void OnAgentsDrawerClick(object sender, RoutedEventArgs e)
        {
            _hoverCollapseTimer.Stop();
            _agentAutoHideTimer.Stop();
            _selectedKey = null;
            _hoveredKey = null;
            _showAgentsDrawer = !_showAgentsDrawer;
            RenderAll();
        }

        private void OnOpenStatisticsClick(object sender, RoutedEventArgs e)
        {
            DismissOverlays();
            AiUsageStatisticsWindow.ShowOrActivate();
        }

        private void OnDragHandleMouseDown(object sender, MouseButtonEventArgs e)
        {
            _isDragging = true;
            _selectedKey = null;
            _hoveredKey = null;
            _showAgentsDrawer = false;
            DragHandle.CaptureMouse();
            e.Handled = true;
        }

        private void OnDragHandleMouseMove(object sender, MouseEventArgs e)
        {
            if (!_isDragging) return;
            var screenPt = PointToScreen(e.GetPosition(this));
            var source = PresentationSource.FromVisual(this);
            double dpiX = source?.CompositionTarget?.TransformToDevice.M11 ?? 1.0;
            double dpiY = source?.CompositionTarget?.TransformToDevice.M22 ?? 1.0;
            double dipX = screenPt.X / dpiX;
            double dipY = screenPt.Y / dpiY;

            var wa = SystemParameters.WorkArea;
            string newSide = dipX < (wa.Left + wa.Width / 2.0) ? "left" : "right";
            double ratio = Math.Clamp((dipY - wa.Top) / Math.Max(1, wa.Height), 0.14, 0.86);

            var cur = SettingsService.Shared.Current;
            cur.AiEdgeHudSide = newSide;
            cur.AiEdgeHudVerticalRatio = ratio;
            RenderAll();
        }

        private void OnDragHandleMouseUp(object sender, MouseButtonEventArgs e)
        {
            if (!_isDragging) return;
            _isDragging = false;
            DragHandle.ReleaseMouseCapture();
            SettingsService.Shared.Save();
            RenderAll();
        }

        private void DismissOverlays()
        {
            _agentAutoHideTimer.Stop();
            _selectedKey = null;
            _hoveredKey = null;
            _showAgentsDrawer = false;
            if (!IsMouseOver) _isRailHovered = false;
            RenderAll();
        }

        private static Color GetHealthColor(AiQuotaSnapshotItem item)
        {
            if (!item.Available) return Color.FromArgb(80, 255, 255, 255);
            double used = 100.0 - item.LowestRemainingPercent;
            if (used >= 90) return Color.FromRgb(239, 68, 68);
            if (used >= 70) return Color.FromRgb(245, 158, 11);
            return AiQuotaService.GetBrandColor(item.ProviderId);
        }

        private static Color GetGlowSegmentColor(AiQuotaSnapshotItem item)
        {
            if (!item.Available) return Color.FromArgb(70, 255, 255, 255);
            double used = 100.0 - item.LowestRemainingPercent;
            if (used >= 90) return Color.FromRgb(239, 68, 68);
            if (used >= 70) return Color.FromRgb(245, 158, 11);
            return Color.FromRgb(46, 204, 113);
        }

        private static (string RateText, string EtaText, bool Risky) ComputeBurnRate(AiQuotaWindowInfo win)
        {
            double used = win.UsedPercent;
            if (!win.ResetEpoch.HasValue || win.ResetEpoch.Value <= 0)
                return ("速率待采样", "无重置时间", false);

            double remainingSec = Math.Max(0, win.ResetEpoch.Value - DateTimeOffset.UtcNow.ToUnixTimeSeconds());
            if (remainingSec <= 30)
                return ("即将重置", "准备回满", false);

            string lower = (win.Label ?? "").ToLowerInvariant();
            bool isWeekly = lower.Contains("周") || lower.Contains("7") || lower.Contains("week") || remainingSec > 6 * 3600;
            double totalWin = isWeekly ? 7 * 24 * 3600.0 : 5 * 3600.0;
            double elapsed = Math.Max(300.0, totalWin - remainingSec);
            string unit = isWeekly ? "天" : "h";

            if (used < 0.8)
                return ($"0% / {unit}", "几乎未消耗", false);

            double rate = used / (elapsed / (isWeekly ? 86400.0 : 3600.0));
            string rateText = $"{rate:0.0}% / {unit}";

            if (win.RemainingPercent <= 0.5)
                return (rateText, "已触顶 · 等重置", true);

            double etaSec = win.RemainingPercent * (elapsed / used);
            if (etaSec < remainingSec)
            {
                int mins = Math.Max(1, (int)(etaSec / 60.0));
                string eta = mins < 60
                    ? $"约 {mins}m 耗尽"
                    : (mins < 48 * 60 ? $"约 {mins / 60}h {mins % 60}m 耗尽" : $"约 {mins / (24 * 60)}天 耗尽");
                return (rateText, eta, true);
            }
            return (rateText, "节奏安全 · 有余量", false);
        }
    }
}
