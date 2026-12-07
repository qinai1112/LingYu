using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace BoringNotchWin.Controls
{
    /// <summary>
    /// Sleek macOS-style slim pill slider matching Mac MediaDeck's DeckSlimSlider:
    /// supports instant click-to-seek and smooth drag without focus stealing.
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
            new FrameworkPropertyMetadata(new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)), FrameworkPropertyMetadataOptions.AffectsRender));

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

        public event Action<double>? UserValueChanged;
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

            double trackHeight = _isDragging ? 7.0 : 5.5;
            double trackY = (h - trackHeight) / 2.0;
            double radius = trackHeight / 2.0;

            // Hit area transparent fill
            dc.DrawRectangle(Brushes.Transparent, null, new Rect(0, 0, w, h));

            // Track background
            dc.DrawRoundedRectangle(TrackBrush, null, new Rect(0, trackY, w, trackHeight), radius, radius);

            double span = Math.Max(0.0001, Maximum - Minimum);
            double ratio = Math.Clamp((Value - Minimum) / span, 0.0, 1.0);
            double fillW = Math.Max(trackHeight, w * ratio);
            if (ratio <= 0.001) fillW = 0;

            if (fillW > 0)
            {
                dc.DrawRoundedRectangle(FillBrush, null, new Rect(0, trackY, Math.Min(w, fillW), trackHeight), radius, radius);
            }

            // Subtle thumb dot on hover or drag
            if (IsMouseOver || _isDragging)
            {
                double thumbR = _isDragging ? 5.5 : 4.5;
                double cx = Math.Clamp(w * ratio, thumbR, w - thumbR);
                dc.DrawEllipse(Brushes.White, new Pen(new SolidColorBrush(Color.FromArgb(70, 0, 0, 0)), 1.0), new Point(cx, h / 2.0), thumbR, thumbR);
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
            _isDragging = false;
            ReleaseMouseCapture();
            EditingChanged?.Invoke(false);
            InvalidateVisual();
            e.Handled = true;
        }

        protected override void OnLostMouseCapture(MouseEventArgs e)
        {
            base.OnLostMouseCapture(e);
            if (_isDragging)
            {
                _isDragging = false;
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
