using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shapes;
using BoringNotchWin.Services;
using Drawing = System.Drawing;
using Drawing2D = System.Drawing.Drawing2D;
using DrawingImaging = System.Drawing.Imaging;

namespace BoringNotchWin.Views
{
    public partial class ScreenshotAnnotatorWindow : Window
    {
        private enum AnnotTool
        {
            Rect,
            Arrow,
            Pen,
            Highlight,
            Mosaic,
            Step
        }

        private sealed class AnnotStroke
        {
            public AnnotTool Tool { get; init; }
            public Color StrokeColor { get; init; }
            public double ThicknessPx { get; init; }
            public Point StartPx { get; set; }
            public Point EndPx { get; set; }
            public List<Point> PointsPx { get; } = new();
            public int StepNumber { get; init; }
        }

        private static readonly Color[] PaletteColors =
        {
            Color.FromRgb(239, 68, 68),   // Red
            Color.FromRgb(245, 158, 11),  // Amber
            Color.FromRgb(56, 189, 248),  // Sky
            Color.FromRgb(34, 197, 94),   // Green
            Color.FromRgb(255, 255, 255)  // White
        };

        private readonly string _sourcePath;
        private readonly Drawing.Bitmap _originalBitmap;
        private readonly int _imgW;
        private readonly int _imgH;
        private readonly List<AnnotStroke> _strokes = new();

        private AnnotTool _activeTool = AnnotTool.Rect;
        private Color _activeColor = PaletteColors[0];
        private double _sizeLevel = 5.0; // 3 / 5 / 9 base thickness
        private AnnotStroke? _draftStroke;
        private bool _isDrawing;

        public ScreenshotAnnotatorWindow(string imagePath)
        {
            InitializeComponent();
            _sourcePath = imagePath;

            // Load detached copy into memory so file handle is released immediately (safe in-place save!)
            using (var fs = File.OpenRead(imagePath))
            using (var loaded = new Drawing.Bitmap(fs))
            {
                _originalBitmap = new Drawing.Bitmap(loaded.Width, loaded.Height, DrawingImaging.PixelFormat.Format32bppArgb);
                using var g = Drawing.Graphics.FromImage(_originalBitmap);
                g.DrawImage(loaded, 0, 0, loaded.Width, loaded.Height);
            }

            _imgW = Math.Max(1, _originalBitmap.Width);
            _imgH = Math.Max(1, _originalBitmap.Height);

            StageGrid.Width = _imgW;
            StageGrid.Height = _imgH;
            DrawCanvas.Width = _imgW;
            DrawCanvas.Height = _imgH;
            BaseImage.Source = BitmapToWpfSource(_originalBitmap);
            DimensionsText.Text = $"{_imgW} × {_imgH}";

            // Fit window comfortably inside work area
            var work = SystemParameters.WorkArea;
            double maxW = Math.Max(760, work.Width * 0.84);
            double maxH = Math.Max(520, work.Height * 0.84);
            double scale = Math.Min(1.0, Math.Min((maxW - 52) / _imgW, (maxH - 180) / _imgH));
            Width = Math.Clamp(_imgW * scale + 56, 760, maxW);
            Height = Math.Clamp(_imgH * scale + 186, 500, maxH);

            BuildColorSwatches();
            UpdateToolbarUi();

            Closed += (_, _) =>
            {
                try { _originalBitmap.Dispose(); } catch { }
            };
        }

        private double EffectiveThicknessPx()
        {
            // Scale stroke weight naturally relative to image resolution so 4K and tiny crops both look crisp
            double scaleFactor = Math.Clamp(Math.Max(_imgW, _imgH) / 1100.0, 0.75, 2.8);
            return _sizeLevel * scaleFactor;
        }

        private void BuildColorSwatches()
        {
            ColorSwatchesPanel.Children.Clear();
            foreach (var c in PaletteColors)
            {
                var captured = c;
                bool active = c == _activeColor;
                var btn = new Button
                {
                    Width = 22,
                    Height = 22,
                    Margin = new Thickness(0, 0, 5, 0),
                    Cursor = Cursors.Hand,
                    Style = (Style)FindResource("NotchCircleButton"),
                    Background = Brushes.Transparent,
                    Content = new Ellipse
                    {
                        Width = 18,
                        Height = 18,
                        Fill = new SolidColorBrush(captured),
                        Stroke = new SolidColorBrush(active ? Colors.White : Color.FromArgb(95, 255, 255, 255)),
                        StrokeThickness = active ? 2.2 : 1.0
                    }
                };
                btn.Click += (_, _) =>
                {
                    _activeColor = captured;
                    BuildColorSwatches();
                };
                ColorSwatchesPanel.Children.Add(btn);
            }
        }

        private void UpdateToolbarUi()
        {
            void StyleTool(Button btn, AnnotTool t)
            {
                bool active = _activeTool == t;
                btn.Background = new SolidColorBrush(active ? Color.FromArgb(72, 56, 189, 248) : Color.FromArgb(18, 255, 255, 255));
                btn.BorderBrush = new SolidColorBrush(active ? Color.FromRgb(56, 189, 248) : Colors.Transparent);
                btn.BorderThickness = new Thickness(active ? 1.0 : 0);
                btn.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromArgb(195, 255, 255, 255));
                btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }

            StyleTool(ToolRectBtn, AnnotTool.Rect);
            StyleTool(ToolArrowBtn, AnnotTool.Arrow);
            StyleTool(ToolPenBtn, AnnotTool.Pen);
            StyleTool(ToolHighlightBtn, AnnotTool.Highlight);
            StyleTool(ToolMosaicBtn, AnnotTool.Mosaic);
            StyleTool(ToolStepBtn, AnnotTool.Step);

            void StyleSize(Button btn, double sz)
            {
                bool active = Math.Abs(_sizeLevel - sz) < 0.1;
                btn.Background = new SolidColorBrush(active ? Color.FromArgb(52, 255, 255, 255) : Color.FromArgb(16, 255, 255, 255));
                btn.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(156, 163, 175));
                btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }

            StyleSize(SizeThinBtn, 3.0);
            StyleSize(SizeMedBtn, 5.0);
            StyleSize(SizeThickBtn, 9.0);

            UndoBtn.IsEnabled = _strokes.Count > 0;
            UndoBtn.Opacity = _strokes.Count > 0 ? 1.0 : 0.45;
            ClearBtn.IsEnabled = _strokes.Count > 0;
            ClearBtn.Opacity = _strokes.Count > 0 ? 1.0 : 0.45;
        }

        private int NextStepNumber() => _strokes.Count(s => s.Tool == AnnotTool.Step) + 1;

        private Point ClampPoint(Point p) =>
            new Point(Math.Clamp(p.X, 0, _imgW), Math.Clamp(p.Y, 0, _imgH));

        // MARK: - Pointer Drawing

        private void OnCanvasMouseDown(object sender, MouseButtonEventArgs e)
        {
            Point pt = ClampPoint(e.GetPosition(StageGrid));
            if (_activeTool == AnnotTool.Step)
            {
                _strokes.Add(new AnnotStroke
                {
                    Tool = AnnotTool.Step,
                    StrokeColor = _activeColor,
                    ThicknessPx = EffectiveThicknessPx(),
                    StartPx = pt,
                    EndPx = pt,
                    StepNumber = NextStepNumber()
                });
                RedrawAll();
                UpdateToolbarUi();
                return;
            }

            _isDrawing = true;
            StageGrid.CaptureMouse();
            _draftStroke = new AnnotStroke
            {
                Tool = _activeTool,
                StrokeColor = _activeColor,
                ThicknessPx = EffectiveThicknessPx(),
                StartPx = pt,
                EndPx = pt
            };
            _draftStroke.PointsPx.Add(pt);
            RedrawAll();
        }

        private void OnCanvasMouseMove(object sender, MouseEventArgs e)
        {
            if (!_isDrawing || _draftStroke == null) return;
            Point pt = ClampPoint(e.GetPosition(StageGrid));
            _draftStroke.EndPx = pt;
            if (_draftStroke.Tool == AnnotTool.Pen || _draftStroke.Tool == AnnotTool.Highlight)
            {
                var last = _draftStroke.PointsPx[^1];
                if ((pt - last).Length >= 1.5)
                {
                    _draftStroke.PointsPx.Add(pt);
                }
            }
            RedrawAll();
        }

        private void OnCanvasMouseUp(object sender, MouseButtonEventArgs e)
        {
            if (!_isDrawing || _draftStroke == null) return;
            _isDrawing = false;
            StageGrid.ReleaseMouseCapture();

            Point pt = ClampPoint(e.GetPosition(StageGrid));
            _draftStroke.EndPx = pt;

            bool valid = _draftStroke.Tool switch
            {
                AnnotTool.Pen or AnnotTool.Highlight => _draftStroke.PointsPx.Count >= 2,
                _ => Math.Abs(_draftStroke.EndPx.X - _draftStroke.StartPx.X) >= 4 ||
                     Math.Abs(_draftStroke.EndPx.Y - _draftStroke.StartPx.Y) >= 4
            };

            if (valid)
            {
                _strokes.Add(_draftStroke);
            }
            _draftStroke = null;
            RedrawAll();
            UpdateToolbarUi();
        }

        // MARK: - Live WPF Preview Rendering

        private void RedrawAll()
        {
            // Render mosaic strokes directly onto BaseImage preview so user sees REAL pixelated redaction live!
            var all = _draftStroke != null ? _strokes.Concat(new[] { _draftStroke }).ToList() : _strokes;
            bool hasMosaic = all.Any(s => s.Tool == AnnotTool.Mosaic);
            if (hasMosaic)
            {
                using var preview = RenderMosaicOnlyBitmap(all);
                BaseImage.Source = BitmapToWpfSource(preview);
            }
            else
            {
                BaseImage.Source = BitmapToWpfSource(_originalBitmap);
            }

            DrawCanvas.Children.Clear();
            foreach (var s in all)
            {
                AddWpfVisual(s, isDraft: ReferenceEquals(s, _draftStroke));
            }
        }

        private void AddWpfVisual(AnnotStroke s, bool isDraft)
        {
            switch (s.Tool)
            {
                case AnnotTool.Mosaic:
                    if (isDraft)
                    {
                        var r = NormalizeRect(s.StartPx, s.EndPx);
                        var dashRect = new Rectangle
                        {
                            Width = Math.Max(1, r.Width),
                            Height = Math.Max(1, r.Height),
                            Stroke = new SolidColorBrush(Color.FromRgb(56, 189, 248)),
                            StrokeThickness = Math.Max(1.5, s.ThicknessPx * 0.45),
                            StrokeDashArray = new DoubleCollection { 4, 3 },
                            Fill = new SolidColorBrush(Color.FromArgb(24, 56, 189, 248))
                        };
                        Canvas.SetLeft(dashRect, r.X);
                        Canvas.SetTop(dashRect, r.Y);
                        DrawCanvas.Children.Add(dashRect);
                    }
                    break;

                case AnnotTool.Rect:
                {
                    var r = NormalizeRect(s.StartPx, s.EndPx);
                    var rect = new Rectangle
                    {
                        Width = Math.Max(1, r.Width),
                        Height = Math.Max(1, r.Height),
                        RadiusX = s.ThicknessPx * 1.1,
                        RadiusY = s.ThicknessPx * 1.1,
                        Stroke = new SolidColorBrush(s.StrokeColor),
                        StrokeThickness = s.ThicknessPx,
                        Fill = Brushes.Transparent
                    };
                    Canvas.SetLeft(rect, r.X);
                    Canvas.SetTop(rect, r.Y);
                    DrawCanvas.Children.Add(rect);
                    break;
                }

                case AnnotTool.Arrow:
                {
                    var (shaftEnd, headPts) = ComputeArrowGeometry(s.StartPx, s.EndPx, s.ThicknessPx);
                    var line = new Line
                    {
                        X1 = s.StartPx.X,
                        Y1 = s.StartPx.Y,
                        X2 = shaftEnd.X,
                        Y2 = shaftEnd.Y,
                        Stroke = new SolidColorBrush(s.StrokeColor),
                        StrokeThickness = s.ThicknessPx,
                        StrokeStartLineCap = PenLineCap.Round,
                        StrokeEndLineCap = PenLineCap.Flat
                    };
                    DrawCanvas.Children.Add(line);

                    var head = new Polygon
                    {
                        Fill = new SolidColorBrush(s.StrokeColor),
                        Points = new PointCollection(headPts)
                    };
                    DrawCanvas.Children.Add(head);
                    break;
                }

                case AnnotTool.Pen:
                case AnnotTool.Highlight:
                {
                    bool hl = s.Tool == AnnotTool.Highlight;
                    Color c = hl ? Color.FromArgb(110, s.StrokeColor.R, s.StrokeColor.G, s.StrokeColor.B) : s.StrokeColor;
                    var poly = new Polyline
                    {
                        Stroke = new SolidColorBrush(c),
                        StrokeThickness = hl ? s.ThicknessPx * 3.4 : s.ThicknessPx,
                        StrokeLineJoin = PenLineJoin.Round,
                        StrokeStartLineCap = PenLineCap.Round,
                        StrokeEndLineCap = PenLineCap.Round,
                        Points = new PointCollection(s.PointsPx)
                    };
                    DrawCanvas.Children.Add(poly);
                    break;
                }

                case AnnotTool.Step:
                {
                    double diameter = Math.Max(22, s.ThicknessPx * 5.2);
                    var badge = new Border
                    {
                        Width = diameter,
                        Height = diameter,
                        CornerRadius = new CornerRadius(diameter / 2.0),
                        Background = new SolidColorBrush(s.StrokeColor),
                        BorderBrush = Brushes.White,
                        BorderThickness = new Thickness(Math.Max(1.5, s.ThicknessPx * 0.35)),
                        Child = new TextBlock
                        {
                            Text = s.StepNumber.ToString(),
                            FontFamily = (FontFamily)FindResource("NotchFont"),
                            FontSize = diameter * 0.56,
                            FontWeight = FontWeights.Bold,
                            Foreground = IsLightColor(s.StrokeColor) ? Brushes.Black : Brushes.White,
                            HorizontalAlignment = HorizontalAlignment.Center,
                            VerticalAlignment = VerticalAlignment.Center
                        }
                    };
                    Canvas.SetLeft(badge, s.StartPx.X - diameter / 2.0);
                    Canvas.SetTop(badge, s.StartPx.Y - diameter / 2.0);
                    DrawCanvas.Children.Add(badge);
                    break;
                }
            }
        }

        // MARK: - Full-Resolution GDI+ Composite Export

        private Drawing.Bitmap RenderMosaicOnlyBitmap(IList<AnnotStroke> strokes)
        {
            var bmp = new Drawing.Bitmap(_originalBitmap);
            foreach (var s in strokes.Where(x => x.Tool == AnnotTool.Mosaic))
            {
                ApplyPixelMosaic(bmp, NormalizeRect(s.StartPx, s.EndPx), s.ThicknessPx);
            }
            return bmp;
        }

        private Drawing.Bitmap RenderFinalCompositeBitmap()
        {
            var bmp = new Drawing.Bitmap(_originalBitmap);

            // Pass 1: Irreversible pixel mosaic blocks first
            foreach (var s in _strokes.Where(x => x.Tool == AnnotTool.Mosaic))
            {
                ApplyPixelMosaic(bmp, NormalizeRect(s.StartPx, s.EndPx), s.ThicknessPx);
            }

            // Pass 2: Crisp anti-aliased vector annotations
            using var g = Drawing.Graphics.FromImage(bmp);
            g.SmoothingMode = Drawing2D.SmoothingMode.AntiAlias;
            g.PixelOffsetMode = Drawing2D.PixelOffsetMode.HighQuality;
            g.TextRenderingHint = Drawing.Text.TextRenderingHint.AntiAliasGridFit;

            foreach (var s in _strokes)
            {
                if (s.Tool == AnnotTool.Mosaic) continue;
                var drawColor = Drawing.Color.FromArgb(255, s.StrokeColor.R, s.StrokeColor.G, s.StrokeColor.B);
                float w = (float)s.ThicknessPx;

                switch (s.Tool)
                {
                    case AnnotTool.Rect:
                    {
                        var r = NormalizeRect(s.StartPx, s.EndPx);
                        using var pen = new Drawing.Pen(drawColor, w) { LineJoin = Drawing2D.LineJoin.Round };
                        using var path = CreateRoundedRectPath((float)r.X, (float)r.Y, (float)Math.Max(1, r.Width), (float)Math.Max(1, r.Height), w * 1.1f);
                        g.DrawPath(pen, path);
                        break;
                    }

                    case AnnotTool.Arrow:
                    {
                        var (shaftEnd, headPts) = ComputeArrowGeometry(s.StartPx, s.EndPx, s.ThicknessPx);
                        using var pen = new Drawing.Pen(drawColor, w) { StartCap = Drawing2D.LineCap.Round, EndCap = Drawing2D.LineCap.Flat };
                        g.DrawLine(pen, (float)s.StartPx.X, (float)s.StartPx.Y, (float)shaftEnd.X, (float)shaftEnd.Y);
                        using var brush = new Drawing.SolidBrush(drawColor);
                        var pts = headPts.Select(p => new Drawing.PointF((float)p.X, (float)p.Y)).ToArray();
                        g.FillPolygon(brush, pts);
                        break;
                    }

                    case AnnotTool.Pen:
                    case AnnotTool.Highlight:
                    {
                        if (s.PointsPx.Count < 2) break;
                        bool hl = s.Tool == AnnotTool.Highlight;
                        var c = hl ? Drawing.Color.FromArgb(110, s.StrokeColor.R, s.StrokeColor.G, s.StrokeColor.B) : drawColor;
                        using var pen = new Drawing.Pen(c, hl ? w * 3.4f : w)
                        {
                            StartCap = Drawing2D.LineCap.Round,
                            EndCap = Drawing2D.LineCap.Round,
                            LineJoin = Drawing2D.LineJoin.Round
                        };
                        var pts = s.PointsPx.Select(p => new Drawing.PointF((float)p.X, (float)p.Y)).ToArray();
                        g.DrawLines(pen, pts);
                        break;
                    }

                    case AnnotTool.Step:
                    {
                        float d = (float)Math.Max(22, s.ThicknessPx * 5.2);
                        float x = (float)s.StartPx.X - d / 2f;
                        float y = (float)s.StartPx.Y - d / 2f;
                        using var fill = new Drawing.SolidBrush(drawColor);
                        using var borderPen = new Drawing.Pen(Drawing.Color.White, Math.Max(1.5f, w * 0.35f));
                        g.FillEllipse(fill, x, y, d, d);
                        g.DrawEllipse(borderPen, x, y, d, d);

                        using var font = new Drawing.Font("Segoe UI", d * 0.52f, Drawing.FontStyle.Bold, Drawing.GraphicsUnit.Pixel);
                        using var textBrush = new Drawing.SolidBrush(IsLightColor(s.StrokeColor) ? Drawing.Color.Black : Drawing.Color.White);
                        using var sf = new Drawing.StringFormat
                        {
                            Alignment = Drawing.StringAlignment.Center,
                            LineAlignment = Drawing.StringAlignment.Center
                        };
                        g.DrawString(s.StepNumber.ToString(), font, textBrush, new Drawing.RectangleF(x, y + 0.5f, d, d), sf);
                        break;
                    }
                }
            }

            return bmp;
        }

        private static void ApplyPixelMosaic(Drawing.Bitmap bmp, Rect rect, double thicknessPx)
        {
            int x0 = Math.Clamp((int)Math.Floor(rect.X), 0, bmp.Width - 1);
            int y0 = Math.Clamp((int)Math.Floor(rect.Y), 0, bmp.Height - 1);
            int x1 = Math.Clamp((int)Math.Ceiling(rect.Right), 0, bmp.Width);
            int y1 = Math.Clamp((int)Math.Ceiling(rect.Bottom), 0, bmp.Height);
            if (x1 - x0 < 2 || y1 - y0 < 2) return;

            int block = Math.Clamp((int)Math.Round(thicknessPx * 2.6), 8, 28);
            var lockRect = new Drawing.Rectangle(x0, y0, x1 - x0, y1 - y0);
            var data = bmp.LockBits(lockRect, DrawingImaging.ImageLockMode.ReadWrite, DrawingImaging.PixelFormat.Format32bppArgb);
            try
            {
                int stride = data.Stride;
                int bytesLen = Math.Abs(stride) * lockRect.Height;
                byte[] buf = new byte[bytesLen];
                System.Runtime.InteropServices.Marshal.Copy(data.Scan0, buf, 0, bytesLen);

                for (int by = 0; by < lockRect.Height; by += block)
                {
                    int bh = Math.Min(block, lockRect.Height - by);
                    for (int bx = 0; bx < lockRect.Width; bx += block)
                    {
                        int bw = Math.Min(block, lockRect.Width - bx);
                        long sumB = 0, sumG = 0, sumR = 0, sumA = 0;
                        int count = 0;

                        for (int py = by; py < by + bh; py++)
                        {
                            int rowOff = py * stride;
                            for (int px = bx; px < bx + bw; px++)
                            {
                                int idx = rowOff + px * 4;
                                sumB += buf[idx];
                                sumG += buf[idx + 1];
                                sumR += buf[idx + 2];
                                sumA += buf[idx + 3];
                                count++;
                            }
                        }

                        if (count <= 0) continue;
                        byte avgB = (byte)(sumB / count);
                        byte avgG = (byte)(sumG / count);
                        byte avgR = (byte)(sumR / count);
                        byte avgA = (byte)(sumA / count);

                        for (int py = by; py < by + bh; py++)
                        {
                            int rowOff = py * stride;
                            for (int px = bx; px < bx + bw; px++)
                            {
                                int idx = rowOff + px * 4;
                                buf[idx] = avgB;
                                buf[idx + 1] = avgG;
                                buf[idx + 2] = avgR;
                                buf[idx + 3] = avgA;
                            }
                        }
                    }
                }

                System.Runtime.InteropServices.Marshal.Copy(buf, 0, data.Scan0, bytesLen);
            }
            finally
            {
                bmp.UnlockBits(data);
            }
        }

        private static Rect NormalizeRect(Point a, Point b) =>
            new Rect(Math.Min(a.X, b.X), Math.Min(a.Y, b.Y), Math.Abs(a.X - b.X), Math.Abs(a.Y - b.Y));

        private static (Point ShaftEnd, Point[] HeadPts) ComputeArrowGeometry(Point start, Point end, double thickness)
        {
            double dx = end.X - start.X;
            double dy = end.Y - start.Y;
            double len = Math.Sqrt(dx * dx + dy * dy);
            if (len < 1.0)
            {
                return (end, new[] { end, end, end });
            }

            double ux = dx / len;
            double uy = dy / len;
            double headLen = Math.Min(len * 0.45, Math.Max(14.0, thickness * 3.8));
            double headHalfW = headLen * 0.48;

            var baseCenter = new Point(end.X - ux * headLen, end.Y - uy * headLen);
            var shaftEnd = new Point(end.X - ux * (headLen * 0.75), end.Y - uy * (headLen * 0.75));
            var left = new Point(baseCenter.X - uy * headHalfW, baseCenter.Y + ux * headHalfW);
            var right = new Point(baseCenter.X + uy * headHalfW, baseCenter.Y - ux * headHalfW);
            return (shaftEnd, new[] { end, left, right });
        }

        private static Drawing2D.GraphicsPath CreateRoundedRectPath(float x, float y, float w, float h, float r)
        {
            float d = Math.Min(r * 2f, Math.Min(w, h));
            var path = new Drawing2D.GraphicsPath();
            if (d <= 0.5f)
            {
                path.AddRectangle(new Drawing.RectangleF(x, y, w, h));
                return path;
            }
            path.AddArc(x, y, d, d, 180, 90);
            path.AddArc(x + w - d, y, d, d, 270, 90);
            path.AddArc(x + w - d, y + h - d, d, d, 0, 90);
            path.AddArc(x, y + h - d, d, d, 90, 90);
            path.CloseFigure();
            return path;
        }

        private static bool IsLightColor(Color c) => (0.299 * c.R + 0.587 * c.G + 0.114 * c.B) > 195;

        private static BitmapSource BitmapToWpfSource(Drawing.Bitmap bmp)
        {
            using var ms = new MemoryStream();
            bmp.Save(ms, DrawingImaging.ImageFormat.Png);
            ms.Position = 0;
            var bi = new BitmapImage();
            bi.BeginInit();
            bi.CacheOption = BitmapCacheOption.OnLoad;
            bi.StreamSource = ms;
            bi.EndInit();
            bi.Freeze();
            return bi;
        }

        // MARK: - Actions & Shortcuts

        private void OnTitleBarMouseDown(object sender, MouseButtonEventArgs e)
        {
            if (e.LeftButton == MouseButtonState.Pressed)
            {
                try { DragMove(); } catch { }
            }
        }

        private void OnToolClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button b && b.Tag is string tag && Enum.TryParse<AnnotTool>(tag, out var tool))
            {
                _activeTool = tool;
                UpdateToolbarUi();
            }
        }

        private void OnSizeClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button b && double.TryParse(b.Tag as string, out double sz))
            {
                _sizeLevel = sz;
                UpdateToolbarUi();
            }
        }

        private void OnUndoClick(object sender, RoutedEventArgs e)
        {
            if (_strokes.Count > 0)
            {
                _strokes.RemoveAt(_strokes.Count - 1);
                RedrawAll();
                UpdateToolbarUi();
            }
        }

        private void OnClearClick(object sender, RoutedEventArgs e)
        {
            if (_strokes.Count > 0)
            {
                _strokes.Clear();
                RedrawAll();
                UpdateToolbarUi();
            }
        }

        private async void OnSaveDesktopClick(object sender, RoutedEventArgs e)
        {
            try
            {
                using var finalBmp = RenderFinalCompositeBitmap();
                string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                string stem = System.IO.Path.GetFileNameWithoutExtension(_sourcePath);
                string dest = ImageToolsService.MakeUniqueOutputPath(desktop, $"{stem}_标注", "png");
                finalBmp.Save(dest, DrawingImaging.ImageFormat.Png);
                await FlashToastAsync("已另存标注图片到桌面");
            }
            catch (Exception ex)
            {
                await FlashToastAsync($"保存失败：{ex.Message}");
            }
        }

        private void OnCopyAndCloseClick(object sender, RoutedEventArgs e)
        {
            try
            {
                using var finalBmp = RenderFinalCompositeBitmap();
                var wpfSource = BitmapToWpfSource(finalBmp);

                ClipboardService.Shared.SuppressNextUpdate();
                Clipboard.SetImage(wpfSource);

                if (_strokes.Count > 0)
                {
                    ScreenshotService.Shared.ReplaceScreenshotBitmap(_sourcePath, finalBmp);
                }
                else
                {
                    ScreenshotService.Shared.NotifyToast("已复制图片到剪贴板");
                }
            }
            catch { }

            Close();
        }

        private void OnCancelClick(object sender, RoutedEventArgs e) => Close();

        private void OnWindowKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Escape)
            {
                e.Handled = true;
                Close();
            }
            else if (e.Key == Key.Enter)
            {
                e.Handled = true;
                OnCopyAndCloseClick(this, new RoutedEventArgs());
            }
            else if (e.Key == Key.Z && (Keyboard.Modifiers & ModifierKeys.Control) != 0)
            {
                e.Handled = true;
                OnUndoClick(this, new RoutedEventArgs());
            }
            else if ((Keyboard.Modifiers & ModifierKeys.Control) == 0)
            {
                AnnotTool? next = e.Key switch
                {
                    Key.D1 => AnnotTool.Rect,
                    Key.D2 => AnnotTool.Arrow,
                    Key.D3 => AnnotTool.Pen,
                    Key.D4 => AnnotTool.Highlight,
                    Key.D5 => AnnotTool.Mosaic,
                    Key.D6 => AnnotTool.Step,
                    _ => null
                };
                if (next.HasValue)
                {
                    e.Handled = true;
                    _activeTool = next.Value;
                    UpdateToolbarUi();
                }
            }
        }

        private async Task FlashToastAsync(string message)
        {
            EditorToastText.Text = message;
            EditorToast.Visibility = Visibility.Visible;
            await Task.Delay(1600);
            EditorToast.Visibility = Visibility.Collapsed;
        }
    }
}
