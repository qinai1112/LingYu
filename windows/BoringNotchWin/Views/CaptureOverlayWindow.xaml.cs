using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using BoringNotchWin.Interop;
using BoringNotchWin.Services;
using Drawing = System.Drawing;
using DrawingImaging = System.Drawing.Imaging;

namespace BoringNotchWin.Views
{
    public partial class CaptureOverlayWindow : Window
    {
        private readonly Drawing.Bitmap _frozenBitmap;
        private readonly Drawing.Rectangle _virtualPxBounds;
        private readonly bool _regionPickOnly;
        private Point _startDip;
        private Point _currentDip;
        private bool _isDragging;

        public event Action<bool>? CaptureCompleted;
        public event Action<Drawing.Rectangle?>? RegionSelected;

        public CaptureOverlayWindow(bool regionPickOnly = false, string? customGuideText = null)
        {
            InitializeComponent();
            _regionPickOnly = regionPickOnly;
            if (!string.IsNullOrWhiteSpace(customGuideText))
            {
                GuideLabel.Text = customGuideText;
            }
            else if (_regionPickOnly)
            {
                GuideLabel.Text = "拖动框选录屏区域 · 松手立即开始硬件加速录制（右键或 Esc 取消）";
            }

            _virtualPxBounds = new Drawing.Rectangle(
                Win32Native.GetSystemMetrics(Win32Native.SM_XVIRTUALSCREEN),
                Win32Native.GetSystemMetrics(Win32Native.SM_YVIRTUALSCREEN),
                Math.Max(1, Win32Native.GetSystemMetrics(Win32Native.SM_CXVIRTUALSCREEN)),
                Math.Max(1, Win32Native.GetSystemMetrics(Win32Native.SM_CYVIRTUALSCREEN)));
            _frozenBitmap = new Drawing.Bitmap(_virtualPxBounds.Width, _virtualPxBounds.Height, DrawingImaging.PixelFormat.Format32bppArgb);
            using (var g = Drawing.Graphics.FromImage(_frozenBitmap))
            {
                g.CopyFromScreen(_virtualPxBounds.Left, _virtualPxBounds.Top, 0, 0, _virtualPxBounds.Size, Drawing.CopyPixelOperation.SourceCopy);
            }

            Left = SystemParameters.VirtualScreenLeft;
            Top = SystemParameters.VirtualScreenTop;
            Width = SystemParameters.VirtualScreenWidth;
            Height = SystemParameters.VirtualScreenHeight;

            FrozenImage.Source = ToBitmapSource(_frozenBitmap);
            Loaded += (_, _) =>
            {
                UpdateDimMask(Rect.Empty);
                Activate();
                Focus();
            };
            Closed += (_, _) => _frozenBitmap.Dispose();
        }

        private static BitmapSource ToBitmapSource(Drawing.Bitmap bmp)
        {
            IntPtr hBitmap = bmp.GetHbitmap();
            try
            {
                var src = Imaging.CreateBitmapSourceFromHBitmap(
                    hBitmap,
                    IntPtr.Zero,
                    Int32Rect.Empty,
                    BitmapSizeOptions.FromEmptyOptions());
                src.Freeze();
                return src;
            }
            finally
            {
                Win32Native.DeleteObject(hBitmap);
            }
        }

        private void UpdateDimMask(Rect selection)
        {
            var full = new RectangleGeometry(new Rect(0, 0, ActualWidth > 0 ? ActualWidth : Width, ActualHeight > 0 ? ActualHeight : Height));
            if (selection.IsEmpty || selection.Width < 2 || selection.Height < 2)
            {
                DimOverlay.Data = full;
                return;
            }
            var hole = new RectangleGeometry(selection);
            DimOverlay.Data = new CombinedGeometry(GeometryCombineMode.Exclude, full, hole);
        }

        private void OnMouseDown(object sender, MouseButtonEventArgs e)
        {
            _isDragging = true;
            _startDip = e.GetPosition(RootGrid);
            _currentDip = _startDip;
            RootGrid.CaptureMouse();
            UpdateSelectionVisual();
        }

        private void OnMouseMove(object sender, MouseEventArgs e)
        {
            if (!_isDragging) return;
            _currentDip = e.GetPosition(RootGrid);
            UpdateSelectionVisual();
        }

        private void OnMouseUp(object sender, MouseButtonEventArgs e)
        {
            if (!_isDragging) return;
            _isDragging = false;
            RootGrid.ReleaseMouseCapture();
            _currentDip = e.GetPosition(RootGrid);

            var sel = GetSelectionRectDip();
            if (sel.Width < 16 || sel.Height < 16)
            {
                if (_regionPickOnly) RegionSelected?.Invoke(null);
                else CaptureCompleted?.Invoke(false);
                Close();
                return;
            }

            // Convert DIP rect to exact physical pixels of frozen bitmap
            double scaleX = _virtualPxBounds.Width / Math.Max(1.0, ActualWidth);
            double scaleY = _virtualPxBounds.Height / Math.Max(1.0, ActualHeight);

            int pxX = Math.Clamp((int)Math.Round(sel.X * scaleX), 0, _virtualPxBounds.Width - 1);
            int pxY = Math.Clamp((int)Math.Round(sel.Y * scaleY), 0, _virtualPxBounds.Height - 1);
            int pxW = Math.Clamp((int)Math.Round(sel.Width * scaleX), 1, _virtualPxBounds.Width - pxX);
            int pxH = Math.Clamp((int)Math.Round(sel.Height * scaleY), 1, _virtualPxBounds.Height - pxY);

            if (_regionPickOnly)
            {
                var absRect = new Drawing.Rectangle(
                    _virtualPxBounds.Left + pxX,
                    _virtualPxBounds.Top + pxY,
                    pxW,
                    pxH);
                RegionSelected?.Invoke(absRect);
                Close();
                return;
            }

            bool ok = false;
            try
            {
                using var cropped = _frozenBitmap.Clone(new Drawing.Rectangle(pxX, pxY, pxW, pxH), _frozenBitmap.PixelFormat);
                ok = ScreenshotService.Shared.SaveCapturedBitmap(cropped) != null;
            }
            catch { }

            CaptureCompleted?.Invoke(ok);
            Close();
        }

        private Rect GetSelectionRectDip()
        {
            double x = Math.Min(_startDip.X, _currentDip.X);
            double y = Math.Min(_startDip.Y, _currentDip.Y);
            double w = Math.Abs(_currentDip.X - _startDip.X);
            double h = Math.Abs(_currentDip.Y - _startDip.Y);
            return new Rect(x, y, w, h);
        }

        private void UpdateSelectionVisual()
        {
            var sel = GetSelectionRectDip();
            UpdateDimMask(sel);

            if (sel.Width < 2 || sel.Height < 2)
            {
                SelectionBorder.Visibility = Visibility.Collapsed;
                SizeBadge.Visibility = Visibility.Collapsed;
                return;
            }

            SelectionBorder.Visibility = Visibility.Visible;
            Canvas.SetLeft(SelectionBorder, sel.X);
            Canvas.SetTop(SelectionBorder, sel.Y);
            SelectionBorder.Width = sel.Width;
            SelectionBorder.Height = sel.Height;

            double scaleX = _virtualPxBounds.Width / Math.Max(1.0, ActualWidth);
            double scaleY = _virtualPxBounds.Height / Math.Max(1.0, ActualHeight);
            int pxW = Math.Max(1, (int)Math.Round(sel.Width * scaleX));
            int pxH = Math.Max(1, (int)Math.Round(sel.Height * scaleY));

            SizeBadgeText.Text = $"{pxW} × {pxH}";
            SizeBadge.Visibility = Visibility.Visible;
            Canvas.SetLeft(SizeBadge, sel.X);
            Canvas.SetTop(SizeBadge, sel.Y >= 30 ? sel.Y - 26 : sel.Y + 6);
        }

        private void OnRightMouseDown(object sender, MouseButtonEventArgs e)
        {
            if (_regionPickOnly) RegionSelected?.Invoke(null);
            else CaptureCompleted?.Invoke(false);
            Close();
        }

        private void OnKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Escape)
            {
                if (_regionPickOnly) RegionSelected?.Invoke(null);
                else CaptureCompleted?.Invoke(false);
                Close();
            }
        }
    }
}
