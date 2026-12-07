using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Interop;

namespace BoringNotchWin.Views
{
    /// <summary>
    /// Anti-cheat safe (zero mouse hooks) fullscreen click-through overlay that renders smooth expanding
    /// click highlight ripples strictly while screen recording is active.
    /// </summary>
    public partial class MouseRippleOverlayWindow : Window
    {
        private readonly DispatcherTimer _pollTimer;
        private bool _wasLeftDown;
        private bool _wasRightDown;

        public MouseRippleOverlayWindow()
        {
            InitializeComponent();
            Left = SystemParameters.VirtualScreenLeft;
            Top = SystemParameters.VirtualScreenTop;
            Width = SystemParameters.VirtualScreenWidth;
            Height = SystemParameters.VirtualScreenHeight;

            SourceInitialized += OnSourceInitialized;
            Closed += (_, _) => _pollTimer.Stop();

            _pollTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(16) };
            _pollTimer.Tick += OnPollTick;
            _pollTimer.Start();
        }

        private void OnSourceInitialized(object? sender, EventArgs e)
        {
            IntPtr hwnd = new WindowInteropHelper(this).Handle;
            if (hwnd == IntPtr.Zero) return;
            long ex = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE);
            ex |= Win32Native.WS_EX_TRANSPARENT | Win32Native.WS_EX_LAYERED | Win32Native.WS_EX_TOOLWINDOW | Win32Native.WS_EX_NOACTIVATE;
            Win32Native.SetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE, ex);
        }

        private void OnPollTick(object? sender, EventArgs e)
        {
            bool leftDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_LBUTTON) & 0x8000) != 0;
            bool rightDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_RBUTTON) & 0x8000) != 0;

            if (leftDown && !_wasLeftDown)
            {
                SpawnRippleAtCursor(Color.FromRgb(56, 189, 248));
            }
            if (rightDown && !_wasRightDown)
            {
                SpawnRippleAtCursor(Color.FromRgb(251, 146, 60));
            }

            _wasLeftDown = leftDown;
            _wasRightDown = rightDown;
        }

        private void SpawnRippleAtCursor(Color tint)
        {
            if (!Win32Native.GetCursorPos(out var pt)) return;
            Point dip;
            try { dip = PointFromScreen(new Point(pt.X, pt.Y)); }
            catch { return; }

            const double maxSize = 68;
            var ring = new Ellipse
            {
                Width = maxSize,
                Height = maxSize,
                Stroke = new SolidColorBrush(tint),
                StrokeThickness = 3.0,
                Fill = new SolidColorBrush(Color.FromArgb(46, tint.R, tint.G, tint.B)),
                IsHitTestVisible = false,
                RenderTransformOrigin = new Point(0.5, 0.5)
            };
            var scale = new ScaleTransform(0.22, 0.22);
            ring.RenderTransform = scale;

            Canvas.SetLeft(ring, dip.X - maxSize / 2.0);
            Canvas.SetTop(ring, dip.Y - maxSize / 2.0);
            RippleCanvas.Children.Add(ring);

            var dur = TimeSpan.FromMilliseconds(380);
            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };

            var animScale = new DoubleAnimation(0.22, 1.0, dur) { EasingFunction = ease };
            var animFade = new DoubleAnimation(0.95, 0.0, dur) { EasingFunction = ease };
            animFade.Completed += (_, _) => RippleCanvas.Children.Remove(ring);

            scale.BeginAnimation(ScaleTransform.ScaleXProperty, animScale);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, animScale);
            ring.BeginAnimation(OpacityProperty, animFade);
        }
    }
}
