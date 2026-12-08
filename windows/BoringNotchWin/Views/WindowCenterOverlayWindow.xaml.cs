using System;
using System.Collections.Generic;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using BoringNotchWin.Interop;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class WindowCenterOverlayWindow : Window
    {
        private IntPtr _hwnd;
        private List<WindowCandidate> _candidates = new();
        private WindowCandidate? _hovered;
        private bool _isPinMode;

        public WindowCenterOverlayWindow(bool startInPinMode = false)
        {
            InitializeComponent();
            _isPinMode = startInPinMode;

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
                UpdateModeBannerUi();
                PositionGuideBanner();
                Activate();
                Focus();
                UpdateHoverFromCursor();
            };
        }

        private void UpdateModeBannerUi()
        {
            if (_isPinMode)
            {
                ModeCenterBtn.Background = Brushes.Transparent;
                ModeCenterBtn.Foreground = new SolidColorBrush(Color.FromArgb(190, 255, 255, 255));
                ModePinBtn.Background = new SolidColorBrush(Color.FromRgb(245, 158, 11));
                ModePinBtn.Foreground = new SolidColorBrush(Color.FromRgb(18, 12, 4));
                GuideHintText.Text = "点击任意窗口切换置顶状态（橙框 = 已置顶） · Tab 切居中 · 右键/Esc 取消";
            }
            else
            {
                ModeCenterBtn.Background = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                ModeCenterBtn.Foreground = new SolidColorBrush(Color.FromRgb(4, 19, 29));
                ModePinBtn.Background = Brushes.Transparent;
                ModePinBtn.Foreground = new SolidColorBrush(Color.FromArgb(190, 255, 255, 255));
                GuideHintText.Text = "左键居中 · Shift+点调适大小 · Ctrl+点/中键置顶 · Tab 切模式 · 右键/Esc 取消";
            }
            PositionGuideBanner();
        }

        private void PositionGuideBanner()
        {
            try
            {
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
            if (GuideBanner.IsMouseOver)
            {
                _hovered = null;
                HighlightBox.Visibility = Visibility.Collapsed;
                TargetBadge.Visibility = Visibility.Collapsed;
                return;
            }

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
            bool ctrl = (Keyboard.Modifiers & ModifierKeys.Control) != 0;
            bool pinAction = _isPinMode || ctrl;
            bool isPinned = hit.IsTopmost;

            try
            {
                Point topLeft = PointFromScreen(new Point(hit.BoundsPx.Left, hit.BoundsPx.Top));
                Point bottomRight = PointFromScreen(new Point(hit.BoundsPx.Right, hit.BoundsPx.Bottom));
                double w = Math.Max(20, bottomRight.X - topLeft.X);
                double h = Math.Max(20, bottomRight.Y - topLeft.Y);

                // Amber glow for already-pinned or pin-mode targets; Cyan glow for normal centering
                Color accent = isPinned
                    ? Color.FromRgb(245, 158, 11)
                    : (pinAction ? Color.FromRgb(251, 146, 60) : Color.FromRgb(56, 189, 248));

                HighlightBox.Background = new SolidColorBrush(Color.FromArgb(36, accent.R, accent.G, accent.B));
                HighlightBox.BorderBrush = new SolidColorBrush(accent);
                HighlightShadow.Color = accent;
                TargetBadge.BorderBrush = new SolidColorBrush(Color.FromArgb(148, accent.R, accent.G, accent.B));
                TargetBadgeDot.Fill = new SolidColorBrush(accent);

                Canvas.SetLeft(HighlightBox, topLeft.X);
                Canvas.SetTop(HighlightBox, topLeft.Y);
                HighlightBox.Width = w;
                HighlightBox.Height = h;
                HighlightBox.Visibility = Visibility.Visible;

                TargetPinTag.Visibility = isPinned ? Visibility.Visible : Visibility.Collapsed;
                TargetBadgeText.Text = hit.DisplayLabel;

                if (pinAction)
                {
                    TargetHintText.Text = isPinned ? "  · 点击取消置顶" : "  · 点击置顶窗口";
                    TargetHintText.Foreground = new SolidColorBrush(Color.FromRgb(253, 186, 116));
                }
                else
                {
                    TargetHintText.Text = shift ? "  · Shift+点击 调适大小并居中" : "  · 点击居中";
                    TargetHintText.Foreground = new SolidColorBrush(Color.FromRgb(125, 211, 252));
                }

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

        private void OnGuideBannerPreviewMouseDown(object sender, MouseButtonEventArgs e)
        {
            if (e.ChangedButton == MouseButton.Right)
            {
                e.Handled = true;
                Close();
            }
        }

        private void OnSelectCenterModeClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            _isPinMode = false;
            UpdateModeBannerUi();
            UpdateHoverFromCursor();
        }

        private void OnSelectPinModeClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            _isPinMode = true;
            UpdateModeBannerUi();
            UpdateHoverFromCursor();
        }

        private void OnOverlayMouseMove(object sender, MouseEventArgs e)
        {
            UpdateHoverFromCursor();
        }

        private void OnOverlayMouseDown(object sender, MouseButtonEventArgs e)
        {
            if (GuideBanner.IsMouseOver) return;

            if (e.ChangedButton == MouseButton.Right)
            {
                e.Handled = true;
                Close();
                return;
            }

            if (e.ChangedButton != MouseButton.Left && e.ChangedButton != MouseButton.Middle)
                return;

            e.Handled = true;
            UpdateHoverFromCursor();
            var target = _hovered;
            bool shiftHeld = (Keyboard.Modifiers & ModifierKeys.Shift) != 0;
            bool ctrlHeld = (Keyboard.Modifiers & ModifierKeys.Control) != 0;
            bool doPin = e.ChangedButton == MouseButton.Middle || _isPinMode || ctrlHeld;

            Hide();
            if (target != null)
            {
                if (doPin)
                {
                    WindowCenterService.Shared.ToggleWindowTopmost(target);
                }
                else
                {
                    WindowCenterService.Shared.CenterWindow(target, resizeComfortable: shiftHeld);
                }
            }
            Close();
        }

        private void OnOverlayKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                Close();
            }
            else if (e.Key == Key.Tab)
            {
                e.Handled = true;
                _isPinMode = !_isPinMode;
                UpdateModeBannerUi();
                UpdateHoverFromCursor();
            }
            else if (e.Key == Key.LeftShift || e.Key == Key.RightShift || e.Key == Key.LeftCtrl || e.Key == Key.RightCtrl)
            {
                UpdateHoverFromCursor();
            }
        }

        private void OnOverlayKeyUp(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.LeftShift || e.Key == Key.RightShift || e.Key == Key.LeftCtrl || e.Key == Key.RightCtrl)
            {
                UpdateHoverFromCursor();
            }
        }
    }
}
