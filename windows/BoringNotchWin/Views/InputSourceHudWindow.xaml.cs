using System;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Threading;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Views
{
    public partial class InputSourceHudWindow : Window
    {
        private readonly DispatcherTimer _hideTimer;
        private readonly DispatcherTimer _afterFadeTimer;
        private IntPtr _hwnd;

        public InputSourceHudWindow()
        {
            InitializeComponent();
            SourceInitialized += OnSourceInitialized;

            _hideTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(550) };
            _hideTimer.Tick += (_, _) =>
            {
                _hideTimer.Stop();
                BeginFadeOut();
            };

            _afterFadeTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(220) };
            _afterFadeTimer.Tick += (_, _) =>
            {
                _afterFadeTimer.Stop();
                try { Hide(); } catch { }
            };
        }

        private void OnSourceInitialized(object? sender, EventArgs e)
        {
            _hwnd = new WindowInteropHelper(this).Handle;
            if (_hwnd == IntPtr.Zero) return;

            long exStyle = Win32Native.GetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE);
            exStyle |= Win32Native.WS_EX_TOOLWINDOW | Win32Native.WS_EX_NOACTIVATE | Win32Native.WS_EX_TRANSPARENT | Win32Native.WS_EX_TOPMOST;
            Win32Native.SetWindowLongPtr(_hwnd, Win32Native.GWL_EXSTYLE, exStyle);

            try
            {
                Win32Native.SetWindowDisplayAffinity(_hwnd, Win32Native.WDA_EXCLUDEFROMCAPTURE);
            }
            catch { }
        }

        internal void ShowLanguagePill(InputTargetLanguage language, Win32Native.POINT? screenCaretPt)
        {
            _hideTimer.Stop();
            _afterFadeTimer.Stop();

            bool isZh = language == InputTargetLanguage.Chinese;
            var accent = isZh ? Color.FromRgb(245, 158, 11) : Color.FromRgb(56, 189, 248);
            var border = Color.FromArgb(165, accent.R, accent.G, accent.B);

            BadgeText.Text = isZh ? "中" : "EN";
            StatusDot.Fill = new SolidColorBrush(accent);
            PillBorder.BorderBrush = new SolidColorBrush(border);

            if (!IsVisible)
            {
                Opacity = 1;
                Show();
            }

            PositionNearPoint(screenCaretPt);

            if (_hwnd != IntPtr.Zero)
            {
                Win32Native.SetWindowPos(
                    _hwnd,
                    Win32Native.HWND_TOPMOST,
                    0, 0, 0, 0,
                    Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOACTIVATE);
            }

            PillBorder.BeginAnimation(OpacityProperty, null);
            var fadeIn = new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(110))
            {
                EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseOut }
            };
            PillBorder.BeginAnimation(OpacityProperty, fadeIn);

            _hideTimer.Start();
        }

        public void HideImmediately()
        {
            _hideTimer.Stop();
            _afterFadeTimer.Stop();
            PillBorder.BeginAnimation(OpacityProperty, null);
            PillBorder.Opacity = 0;
            try { Hide(); } catch { }
        }

        private void BeginFadeOut()
        {
            var fadeOut = new DoubleAnimation(0.0, TimeSpan.FromMilliseconds(200))
            {
                EasingFunction = new QuadraticEase { EasingMode = EasingMode.EaseIn }
            };
            PillBorder.BeginAnimation(OpacityProperty, fadeOut);
            _afterFadeTimer.Start();
        }

        private void PositionNearPoint(Win32Native.POINT? caretPt)
        {
            double dpiX = 1.0, dpiY = 1.0;
            var src = PresentationSource.FromVisual(this);
            if (src?.CompositionTarget != null)
            {
                var m = src.CompositionTarget.TransformToDevice;
                if (m.M11 > 0.1) dpiX = m.M11;
                if (m.M22 > 0.1) dpiY = m.M22;
            }

            int pxW = (int)Math.Round(Width * dpiX);
            int pxH = (int)Math.Round(Height * dpiY);

            int targetPxX;
            int targetPxY;

            if (caretPt.HasValue)
            {
                targetPxX = caretPt.Value.X - pxW / 2;
                targetPxY = caretPt.Value.Y - pxH - (int)Math.Round(4 * dpiY);
            }
            else if (Win32Native.GetCursorPos(out var cur))
            {
                targetPxX = cur.X + (int)Math.Round(10 * dpiX);
                targetPxY = cur.Y - pxH - (int)Math.Round(6 * dpiY);
            }
            else
            {
                return;
            }

            // Clamp inside the containing monitor working area
            var probe = new Win32Native.POINT { X = targetPxX + pxW / 2, Y = targetPxY + pxH / 2 };
            IntPtr mon = Win32Native.MonitorFromPoint(probe, Win32Native.MONITOR_DEFAULTTONEAREST);
            var mi = new Win32Native.MONITORINFO { cbSize = Marshal.SizeOf<Win32Native.MONITORINFO>() };
            if (Win32Native.GetMonitorInfo(mon, ref mi))
            {
                int padX = (int)Math.Round(6 * dpiX);
                int padY = (int)Math.Round(6 * dpiY);
                int minX = mi.rcWork.Left + padX;
                int maxX = Math.Max(minX, mi.rcWork.Right - pxW - padX);
                int minY = mi.rcWork.Top + padY;
                int maxY = Math.Max(minY, mi.rcWork.Bottom - pxH - padY);
                targetPxX = Math.Clamp(targetPxX, minX, maxX);
                targetPxY = Math.Clamp(targetPxY, minY, maxY);
            }

            Left = targetPxX / dpiX;
            Top = targetPxY / dpiY;
        }
    }
}
