using System;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;

namespace BoringNotchWin.Controls
{
    /// <summary>
    /// Sleek macOS-style slim pill slider matching Mac NotchHomeView CustomSlider & MediaDeck DeckSlimSlider:
    /// supports instant click-to-seek, smooth drag without focus stealing, live drag preview, and commit-on-release.
    /// </summary>
    public sealed class SlimSlider : FrameworkElement
    {
        public static readonly DependencyProperty ValueProperty = DependencyProperty.Register(
            nameof(Value), typeof(double), typeof(SlimSlider),
            new FrameworkPropertyMetadata(0.0, FrameworkPropertyMetadataOptions.AffectsRender, OnValueChanged));

        public static readonly DependencyProperty MinimumProperty = DependencyProperty.Register(
            nameof(Minimum), typeof(double), typeof(SlimSlider),
            new FrameworkPropertyMetadata(0.0, FrameworkPropertyMetadataOptions.AffectsRender));

        public static readonly DependencyProperty MaximumProperty = DependencyProperty.Register(
            nameof(Maximum), typeof(double), typeof(SlimSlider),
            new FrameworkPropertyMetadata(100.0, FrameworkPropertyMetadataOptions.AffectsRender));

        public static readonly DependencyProperty FillBrushProperty = DependencyProperty.Register(
            nameof(FillBrush), typeof(Brush), typeof(SlimSlider),
            new FrameworkPropertyMetadata(new SolidColorBrush(Color.FromRgb(56, 189, 248)), FrameworkPropertyMetadataOptions.AffectsRender));

        public static readonly DependencyProperty TrackBrushProperty = DependencyProperty.Register(
            nameof(TrackBrush), typeof(Brush), typeof(SlimSlider),
            new FrameworkPropertyMetadata(new SolidColorBrush(Color.FromArgb(40, 255, 255, 255)), FrameworkPropertyMetadataOptions.AffectsRender));

        public static readonly DependencyProperty ShowThumbProperty = DependencyProperty.Register(
            nameof(ShowThumb), typeof(bool), typeof(SlimSlider),
            new FrameworkPropertyMetadata(true, FrameworkPropertyMetadataOptions.AffectsRender));

        public double Value
        {
            get => (double)GetValue(ValueProperty);
            set => SetValue(ValueProperty, value);
        }

        public double Minimum
        {
            get => (double)GetValue(MinimumProperty);
            set => SetValue(MinimumProperty, value);
        }

        public double Maximum
        {
            get => (double)GetValue(MaximumProperty);
            set => SetValue(MaximumProperty, value);
        }

        public Brush FillBrush
        {
            get => (Brush)GetValue(FillBrushProperty);
            set => SetValue(FillBrushProperty, value);
        }

        public Brush TrackBrush
        {
            get => (Brush)GetValue(TrackBrushProperty);
            set => SetValue(TrackBrushProperty, value);
        }

        public bool ShowThumb
        {
            get => (bool)GetValue(ShowThumbProperty);
            set => SetValue(ShowThumbProperty, value);
        }

        /// <summary>Fires continuously while dragging or clicking (for live UI preview / instant volume).</summary>
        public event Action<double>? UserValueChanged;

        /// <summary>Fires once on mouse release with the final committed value (ideal for SMTC media seeking).</summary>
        public event Action<double>? ValueCommitted;

        /// <summary>Fires true when drag starts and false when drag ends.</summary>
        public event Action<bool>? EditingChanged;

        private bool _isDragging;

        public SlimSlider()
        {
            Height = 16;
            Cursor = Cursors.Hand;
            Focusable = false;
        }

        private static void OnValueChanged(DependencyObject d, DependencyPropertyChangedEventArgs e)
        {
            if (d is SlimSlider slider)
            {
                slider.InvalidateVisual();
            }
        }

        protected override void OnRender(DrawingContext dc)
        {
            double w = ActualWidth;
            double h = ActualHeight;
            if (w <= 2 || h <= 2) return;

            double trackHeight = _isDragging ? 7.5 : (ShowThumb ? 4.5 : 5.0);
            double trackY = (h - trackHeight) / 2.0;
            double radius = trackHeight / 2.0;

            // Full-height transparent hit area
            dc.DrawRectangle(Brushes.Transparent, null, new Rect(0, 0, w, h));

            // Background pill track
            dc.DrawRoundedRectangle(TrackBrush, null, new Rect(0, trackY, w, trackHeight), radius, radius);

            double span = Math.Max(0.0001, Maximum - Minimum);
            double ratio = Math.Clamp((Value - Minimum) / span, 0.0, 1.0);
            double fillW = ratio <= 0.001 ? 0 : Math.Max(trackHeight, w * ratio);

            if (fillW > 0)
            {
                dc.DrawRoundedRectangle(FillBrush, null, new Rect(0, trackY, Math.Min(w, fillW), trackHeight), radius, radius);
            }

            // Crisp Mac DeckSlimSlider white thumb dot (shown for MediaDeck sliders; hidden on Music bar like macOS CustomSlider)
            if (ShowThumb)
            {
                double thumbR = _isDragging ? 5.5 : (IsMouseOver ? 4.8 : 4.2);
                double safeR = Math.Min(thumbR, w / 2.0);
                double cx = w > safeR * 2 ? Math.Clamp(w * ratio, safeR, w - safeR) : w / 2.0;
                dc.DrawEllipse(Brushes.White, new Pen(new SolidColorBrush(Color.FromArgb(95, 0, 0, 0)), 0.9), new Point(cx, h / 2.0), safeR, safeR);
            }
        }

        protected override void OnMouseEnter(MouseEventArgs e)
        {
            base.OnMouseEnter(e);
            InvalidateVisual();
        }

        protected override void OnMouseLeave(MouseEventArgs e)
        {
            base.OnMouseLeave(e);
            InvalidateVisual();
        }

        protected override void OnMouseLeftButtonDown(MouseButtonEventArgs e)
        {
            base.OnMouseLeftButtonDown(e);
            if (!IsEnabled) return;
            _isDragging = true;
            CaptureMouse();
            EditingChanged?.Invoke(true);
            UpdateValueFromPoint(e.GetPosition(this));
            InvalidateVisual();
            e.Handled = true;
        }

        protected override void OnMouseMove(MouseEventArgs e)
        {
            base.OnMouseMove(e);
            if (!_isDragging) return;
            UpdateValueFromPoint(e.GetPosition(this));
            e.Handled = true;
        }

        protected override void OnMouseLeftButtonUp(MouseButtonEventArgs e)
        {
            base.OnMouseLeftButtonUp(e);
            if (!_isDragging) return;
            UpdateValueFromPoint(e.GetPosition(this));
            double finalValue = Value;
            _isDragging = false;
            ReleaseMouseCapture();
            ValueCommitted?.Invoke(finalValue);
            EditingChanged?.Invoke(false);
            InvalidateVisual();
            e.Handled = true;
        }

        protected override void OnLostMouseCapture(MouseEventArgs e)
        {
            base.OnLostMouseCapture(e);
            if (_isDragging)
            {
                double finalValue = Value;
                _isDragging = false;
                ValueCommitted?.Invoke(finalValue);
                EditingChanged?.Invoke(false);
                InvalidateVisual();
            }
        }

        private void UpdateValueFromPoint(Point pt)
        {
            double w = Math.Max(1.0, ActualWidth);
            double ratio = Math.Clamp(pt.X / w, 0.0, 1.0);
            double next = Minimum + (Maximum - Minimum) * ratio;
            Value = next;
            UserValueChanged?.Invoke(next);
        }
    }
}
