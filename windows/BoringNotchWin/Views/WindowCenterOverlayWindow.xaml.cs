using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using BoringNotchWin.Interop;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class WindowCenterOverlayWindow : Window
    {
        private IntPtr _hwnd;
        private List<WindowCandidate> _candidates = new();
        private WindowCandidate? _hovered;

        public WindowCenterOverlayWindow()
        {
            InitializeComponent();

            Left = SystemParameters.VirtualScreenLeft;
            Top = SystemParameters.VirtualScreenTop;
            Width = SystemParameters.VirtualScreenWidth;
            Height = SystemParameters.VirtualScreenHeight;

            SourceInitialized += (_, _) =>
            {
                _hwnd = new WindowInteropHelper(this).Handle;
                if (_hwnd != IntPtr.Zero)
                {
                    Win32Native.SetWindowDisplayAffinity(_hwnd, Win32Native.WDA_EXCLUDEFROMCAPTURE);
                }
            };

            Loaded += (_, _) =>
            {
                _candidates = WindowCenterService.Shared.EnumerateTopLevelWindows(_hwnd);
                PositionGuideBanner();
                Activate();
                Focus();
                UpdateHoverFromCursor();
            };
        }

        private void PositionGuideBanner()
        {
            try
            {
                // Center guide banner horizontally on the primary monitor
                GuideBanner.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));
                double bannerW = GuideBanner.DesiredSize.Width;
                double primaryCenterDipX = (SystemParameters.PrimaryScreenWidth / 2.0) - Left;
                double primaryTopDipY = 46.0 - Top;
                Canvas.SetLeft(GuideBanner, Math.Max(16, primaryCenterDipX - bannerW / 2.0));
                Canvas.SetTop(GuideBanner, Math.Max(16, primaryTopDipY));
            }
            catch { }
        }

        private void UpdateHoverFromCursor()
        {
            if (!Win32Native.GetCursorPos(out var pt)) return;
            var hit = WindowCenterService.HitTestAtPhysicalPoint(_candidates, pt.X, pt.Y);
            if (hit == null)
            {
                _hovered = null;
                HighlightBox.Visibility = Visibility.Collapsed;
                TargetBadge.Visibility = Visibility.Collapsed;
                return;
            }

            _hovered = hit;
            bool shift = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;

            try
            {
                Point topLeft = PointFromScreen(new Point(hit.BoundsPx.Left, hit.BoundsPx.Top));
                Point bottomRight = PointFromScreen(new Point(hit.BoundsPx.Right, hit.BoundsPx.Bottom));
                double w = Math.Max(20, bottomRight.X - topLeft.X);
                double h = Math.Max(20, bottomRight.Y - topLeft.Y);

                Canvas.SetLeft(HighlightBox, topLeft.X);
                Canvas.SetTop(HighlightBox, topLeft.Y);
                HighlightBox.Width = w;
                HighlightBox.Height = h;
                HighlightBox.Visibility = Visibility.Visible;

                TargetBadgeText.Text = hit.DisplayLabel;
                TargetHintText.Text = shift ? "  · Shift+点击 调适大小并居中" : "  · 点击居中";
                TargetBadge.Visibility = Visibility.Visible;
                TargetBadge.Measure(new Size(double.PositiveInfinity, double.PositiveInfinity));

                double badgeX = topLeft.X + (w - TargetBadge.DesiredSize.Width) / 2.0;
                double badgeY = topLeft.Y + (h - TargetBadge.DesiredSize.Height) / 2.0;
                badgeX = Math.Clamp(badgeX, 12, Math.Max(12, ActualWidth - TargetBadge.DesiredSize.Width - 12));
                badgeY = Math.Clamp(badgeY, 12, Math.Max(12, ActualHeight - TargetBadge.DesiredSize.Height - 12));

                Canvas.SetLeft(TargetBadge, badgeX);
                Canvas.SetTop(TargetBadge, badgeY);
            }
            catch { }
        }

        private void OnOverlayMouseMove(object sender, MouseEventArgs e)
        {
            UpdateHoverFromCursor();
        }

        private void OnOverlayLeftClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            UpdateHoverFromCursor();
            var target = _hovered;
            bool shiftHeld = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;

            Hide();
            if (target != null)
            {
                WindowCenterService.Shared.CenterWindow(target, resizeComfortable: shiftHeld);
            }
            Close();
        }

        private void OnOverlayRightClick(object sender, MouseButtonEventArgs e)
        {
            e.Handled = true;
            Close();
        }

        private void OnOverlayKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                Close();
            }
            else if (e.Key == Key.LeftShift || e.Key == Key.RightShift)
            {
                UpdateHoverFromCursor();
            }
        }
    }
}
