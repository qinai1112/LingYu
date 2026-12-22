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
        private double _dragGrabOffsetY;
        private double _lastAppliedHudScale = 1.0;

        private static LinearGradientBrush MakeLiquidGlassBorder(byte topAlpha = 74, byte midAlpha = 14, byte bottomAlpha = 36)
        {
            return new LinearGradientBrush(
                new GradientStopCollection
                {
                    new GradientStop(Color.FromArgb(topAlpha, 255, 255, 255), 0.0),
                    new GradientStop(Color.FromArgb(midAlpha, 255, 255, 255), 0.48),
                    new GradientStop(Color.FromArgb(bottomAlpha, 255, 255, 255), 1.0)
                },
                new Point(0, 0),
                new Point(1, 1));
        }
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

        private bool wasBottom;
        private bool agentAnimating;
        private bool IsBottomDock => SettingsService.Shared.Current.AiEdgeHudSide == "bottom";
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
    }
}
