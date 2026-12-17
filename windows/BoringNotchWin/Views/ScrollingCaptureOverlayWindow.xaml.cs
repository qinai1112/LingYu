using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using BoringNotchWin.Interop;
using BoringNotchWin.Services;
using Drawing = System.Drawing;
using DrawingImaging = System.Drawing.Imaging;

namespace BoringNotchWin.Views
{
    /// <summary>
    /// Dual-mode (Auto-Scroll + Seamless Manual Handover) Scrolling Screenshot controller window.
    /// Hosts:
    ///   1) This floating interactive control bar (WDA_EXCLUDEFROMCAPTURE + WS_EX_NOACTIVATE)
    ///   2) Companion click-through cyan border frame around the capture region (WS_EX_TRANSPARENT + WDA_EXCLUDEFROMCAPTURE)
    ///   3) Companion click-through live stitched thumbnail strip next to the capture region
    /// Zero global keyboard/mouse hooks (uses lightweight GetAsyncKeyState edge poll on active session only).
    /// </summary>
    public partial class ScrollingCaptureOverlayWindow : Window
    {
        private readonly Drawing.Rectangle _regionPx;
        private readonly IntPtr _previousForegroundHwnd;
        private readonly ScrollingImageStitcher _stitcher = new();
        private readonly CancellationTokenSource _cts = new();
        private readonly DispatcherTimer _keyPollTimer;

        private Window? _borderFrameWindow;
        private Window? _previewStripWindow;
        private Image? _previewImageControl;

        private volatile bool _autoScrollDesired = true;
        private volatile bool _needsCursorWarp = true;
        private volatile bool _isFinishing;
        private bool _hasAnchorCursor;
        private Win32Native.POINT _anchorCursorPx;
        private bool _wasEscDown;
        private bool _wasEnterDown;
        private bool _wasSpaceDown;
        private bool _savedOk;

        public event Action<bool>? SessionCompleted;

        public ScrollingCaptureOverlayWindow(Drawing.Rectangle regionPx, IntPtr previousForegroundHwnd = default)
        {
            InitializeComponent();
            _regionPx = regionPx;
            _previousForegroundHwnd = previousForegroundHwnd;

            SourceInitialized += OnSourceInitialized;
            Loaded += OnLoaded;
            Closed += OnWindowClosed;

            _keyPollTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(75) };
            _keyPollTimer.Tick += OnKeyPollTick;
        }

        public void TriggerFinishOrCancelFromHotkey()
        {
            if (_isFinishing) return;
            if (_stitcher.FrameCount > 0) FinishAndSave();
            else CancelSession();
        }

        private void OnSourceInitialized(object? sender, EventArgs e)
        {
            ApplyOverlayWindowFlags(this, clickThrough: false);
        }

        private void OnLoaded(object sender, RoutedEventArgs e)
        {
            double dpiX = 1.0, dpiY = 1.0;
            var src = PresentationSource.FromVisual(this);
            if (src?.CompositionTarget != null)
            {
                var m = src.CompositionTarget.TransformToDevice;
                if (m.M11 > 0.1) dpiX = m.M11;
                if (m.M22 > 0.1) dpiY = m.M22;
            }

            CreateCompanionBorderFrame(dpiX, dpiY);
            CreateCompanionPreviewStrip(dpiX, dpiY);
            PositionControlBar(dpiX, dpiY);

            // Seed initial key states so triggering hotkey release never cancels immediately
            _wasEscDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_ESCAPE) & 0x8000) != 0;
            _wasEnterDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_RETURN) & 0x8000) != 0;
            _wasSpaceDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_SPACE) & 0x8000) != 0;
            _keyPollTimer.Start();

            _ = Task.Run(() => CaptureLoopAsync(_cts.Token), _cts.Token);
        }

        private static void ApplyOverlayWindowFlags(Window win, bool clickThrough)
        {
            var hwnd = new WindowInteropHelper(win).Handle;
            if (hwnd == IntPtr.Zero) return;
            long ex = Win32Native.GetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE);
            ex |= Win32Native.WS_EX_TOOLWINDOW | Win32Native.WS_EX_NOACTIVATE | Win32Native.WS_EX_TOPMOST;
            if (clickThrough) ex |= Win32Native.WS_EX_TRANSPARENT;
            Win32Native.SetWindowLongPtr(hwnd, Win32Native.GWL_EXSTYLE, ex);
            Win32Native.SetWindowPos(
                hwnd,
                IntPtr.Zero,
                0, 0, 0, 0,
                Win32Native.SWP_NOMOVE | Win32Native.SWP_NOSIZE | Win32Native.SWP_NOZORDER | Win32Native.SWP_NOACTIVATE | Win32Native.SWP_FRAMECHANGED);
            try
            {
                Win32Native.SetWindowDisplayAffinity(hwnd, Win32Native.WDA_EXCLUDEFROMCAPTURE);
            }
            catch { }
        }

        private void CreateCompanionBorderFrame(double dpiX, double dpiY)
        {
            const int pad = 3;
            var w = new Window
            {
                WindowStyle = WindowStyle.None,
                AllowsTransparency = true,
                Background = Brushes.Transparent,
                Topmost = true,
                ShowInTaskbar = false,
                ShowActivated = false,
                ResizeMode = ResizeMode.NoResize,
                IsHitTestVisible = false,
                Left = (_regionPx.Left - pad) / dpiX,
                Top = (_regionPx.Top - pad) / dpiY,
                Width = (_regionPx.Width + pad * 2) / dpiX,
                Height = (_regionPx.Height + pad * 2) / dpiY,
                Content = new Border
                {
                    BorderBrush = new SolidColorBrush(Color.FromArgb(235, 56, 189, 248)),
                    BorderThickness = new Thickness(2.5),
                    CornerRadius = new CornerRadius(3),
                    Background = Brushes.Transparent,
                    IsHitTestVisible = false
                }
            };
            w.SourceInitialized += (_, _) => ApplyOverlayWindowFlags(w, clickThrough: true);
            w.Show();
            _borderFrameWindow = w;
        }

        private void CreateCompanionPreviewStrip(double dpiX, double dpiY)
        {
            var probe = new Win32Native.POINT
            {
                X = _regionPx.Left + _regionPx.Width / 2,
                Y = _regionPx.Top + _regionPx.Height / 2
            };
            IntPtr mon = Win32Native.MonitorFromPoint(probe, Win32Native.MONITOR_DEFAULTTONEAREST);
            var mi = new Win32Native.MONITORINFO { cbSize = Marshal.SizeOf<Win32Native.MONITORINFO>() };
            bool hasMon = Win32Native.GetMonitorInfo(mon, ref mi);

            double stripW = 108;
            double stripH = Math.Clamp(_regionPx.Height / dpiY, 150, 320);

            double rightEdgeDip = _regionPx.Right / dpiX;
            double leftEdgeDip = _regionPx.Left / dpiX;
            double topDip = _regionPx.Top / dpiY;

            double xDip = rightEdgeDip + 10;
            if (hasMon)
            {
                double workRight = mi.rcWork.Right / dpiX;
                double workLeft = mi.rcWork.Left / dpiX;
                double workTop = mi.rcWork.Top / dpiY;
                double workBottom = mi.rcWork.Bottom / dpiY;

                if (xDip + stripW > workRight - 6)
                {
                    xDip = Math.Max(workLeft + 6, leftEdgeDip - stripW - 10);
                }
                topDip = Math.Clamp(topDip, workTop + 6, Math.Max(workTop + 6, workBottom - stripH - 6));
            }

            _previewImageControl = new Image
            {
                Width = 86,
                Stretch = Stretch.Uniform,
                HorizontalAlignment = HorizontalAlignment.Center
            };

            var stack = new StackPanel();
            stack.Children.Add(new TextBlock
            {
                Text = "实时拼接",
                FontSize = 9.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255)),
                HorizontalAlignment = HorizontalAlignment.Center,
                Margin = new Thickness(0, 0, 0, 5)
            });
            stack.Children.Add(new Border
            {
                CornerRadius = new CornerRadius(6),
                BorderBrush = new SolidColorBrush(Color.FromArgb(115, 56, 189, 248)),
                BorderThickness = new Thickness(0.8),
                Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255)),
                ClipToBounds = true,
                Child = _previewImageControl
            });

            var card = new Border
            {
                CornerRadius = new CornerRadius(11),
                Background = new SolidColorBrush(Color.FromArgb(236, 17, 19, 27)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(44, 255, 255, 255)),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(7),
                Margin = new Thickness(4),
                Child = stack,
                Effect = new DropShadowEffect { Color = Colors.Black, BlurRadius = 10, ShadowDepth = 3, Opacity = 0.55 }
            };

            var w = new Window
            {
                WindowStyle = WindowStyle.None,
                AllowsTransparency = true,
                Background = Brushes.Transparent,
                Topmost = true,
                ShowInTaskbar = false,
                ShowActivated = false,
                ResizeMode = ResizeMode.NoResize,
                IsHitTestVisible = false,
                SizeToContent = SizeToContent.WidthAndHeight,
                Left = xDip,
                Top = topDip,
                Content = card
            };
            w.SourceInitialized += (_, _) => ApplyOverlayWindowFlags(w, clickThrough: true);
            w.Show();
            _previewStripWindow = w;
        }

        private void PositionControlBar(double dpiX, double dpiY)
        {
            UpdateLayout();
            double barW = ActualWidth > 10 ? ActualWidth : 440;
            double barH = ActualHeight > 10 ? ActualHeight : 52;

            var probe = new Win32Native.POINT
            {
                X = _regionPx.Left + _regionPx.Width / 2,
                Y = _regionPx.Top + _regionPx.Height / 2
            };
            IntPtr mon = Win32Native.MonitorFromPoint(probe, Win32Native.MONITOR_DEFAULTTONEAREST);
            var mi = new Win32Native.MONITORINFO { cbSize = Marshal.SizeOf<Win32Native.MONITORINFO>() };

            double centerX = (_regionPx.Left + _regionPx.Width / 2.0) / dpiX;
            double barX = centerX - barW / 2.0;
            double barY = (_regionPx.Bottom / dpiY) + 8;

            if (Win32Native.GetMonitorInfo(mon, ref mi))
            {
                double workLeft = mi.rcWork.Left / dpiX;
                double workRight = mi.rcWork.Right / dpiX;
                double workTop = mi.rcWork.Top / dpiY;
                double workBottom = mi.rcWork.Bottom / dpiY;

                barX = Math.Clamp(barX, workLeft + 8, Math.Max(workLeft + 8, workRight - barW - 8));
                if (barY + barH > workBottom - 6)
                {
                    barY = Math.Max(workTop + 6, (_regionPx.Top / dpiY) - barH - 8);
                }
            }

            Left = barX;
            Top = barY;
        }

        private void OnKeyPollTick(object? sender, EventArgs e)
        {
            if (_isFinishing) return;

            bool escDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_ESCAPE) & 0x8000) != 0;
            bool enterDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_RETURN) & 0x8000) != 0;
            bool spaceDown = (Win32Native.GetAsyncKeyState(Win32Native.VK_SPACE) & 0x8000) != 0;

            if (escDown && !_wasEscDown)
            {
                CancelSession();
                return;
            }
            if (enterDown && !_wasEnterDown && _stitcher.FrameCount > 0)
            {
                FinishAndSave();
                return;
            }
            if (spaceDown && !_wasSpaceDown)
            {
                ToggleAutoMode();
            }

            _wasEscDown = escDown;
            _wasEnterDown = enterDown;
            _wasSpaceDown = spaceDown;
        }

        private async Task CaptureLoopAsync(CancellationToken token)
        {
            try
            {
                await Task.Delay(160, token).ConfigureAwait(false);

                // Probe points inside selection in case center hits a non-scrollable widget/chart
                (double fx, double fy)[] probeFractions =
                {
                    (0.50, 0.50),
                    (0.50, 0.72),
                    (0.28, 0.55),
                    (0.72, 0.55)
                };
                int probeIndex = 0;
                int initialAutoStalls = 0;
                int scrollSign = -1; // negative = scroll down on Windows
                bool flippedSignOnce = false;
                // Adaptive wheel delta scaled to selection height (avoid blasting 3 notches on short selections!)
                int adaptiveWheelDelta = _regionPx.Height < 520 ? 120 : 220;

                while (!token.IsCancellationRequested && !_isFinishing)
                {
                    StitchStepOutcome outcome;
                    int estHeight;
                    int frames;
                    int bodyH;
                    int addedRows;
                    bool hasSticky;
                    int streak;
                    BitmapSource? preview = null;

                    using (var frame = new Drawing.Bitmap(_regionPx.Width, _regionPx.Height, DrawingImaging.PixelFormat.Format32bppArgb))
                    {
                        using (var g = Drawing.Graphics.FromImage(frame))
                        {
                            g.CopyFromScreen(_regionPx.Left, _regionPx.Top, 0, 0, _regionPx.Size, Drawing.CopyPixelOperation.SourceCopy);
                        }
                        outcome = _stitcher.AppendFrame(frame);
                        estHeight = _stitcher.EstimatedOutputHeight;
                        frames = _stitcher.FrameCount;
                        bodyH = _stitcher.CurrentBodyHeight;
                        addedRows = _stitcher.LastStitchedRows;
                        hasSticky = _stitcher.StickyTop > 0 || _stitcher.StickyBottom > 0;
                        streak = _stitcher.UnchangedStreak;
                        if (outcome == StitchStepOutcome.InitialFrame ||
                            outcome == StitchStepOutcome.Stitched ||
                            outcome == StitchStepOutcome.ReachedLimit)
                        {
                            preview = _stitcher.RenderPreviewBitmapSource(86, 270);
                        }
                    }

                    bool autoFinish = false;
                    string statusHint = _autoScrollDesired
                        ? "自动滚动拼接中 · 动鼠标可切手动"
                        : "手动滚轮滚动 · 滚完点完成";
                    if (hasSticky) statusHint += " · 已防吸顶重影";

                    if (outcome == StitchStepOutcome.ReachedLimit)
                    {
                        statusHint = "已达最大高度，自动保存…";
                        autoFinish = true;
                    }
                    else if (outcome == StitchStepOutcome.Identical)
                    {
                        // CRITICAL: Only auto-finish when at least 2 frames have actually been stitched!
                        // Never auto-finish a 1-frame capture into a normal screenshot.
                        if (_autoScrollDesired && frames >= 2 && streak >= 4)
                        {
                            statusHint = "已滚到底部，自动完成…";
                            autoFinish = true;
                        }
                    }
                    else if (outcome == StitchStepOutcome.Stitched)
                    {
                        initialAutoStalls = 0;
                        double ratio = addedRows / (double)Math.Max(1, bodyH);
                        if (ratio < 0.12)
                        {
                            adaptiveWheelDelta = Math.Min(360, (int)Math.Round(adaptiveWheelDelta * 1.32));
                        }
                        else if (ratio > 0.50)
                        {
                            adaptiveWheelDelta = Math.Max(90, (int)Math.Round(adaptiveWheelDelta * 0.72));
                        }
                    }
                    else if (outcome == StitchStepOutcome.ScrolledBackward)
                    {
                        if (!_autoScrollDesired)
                        {
                            statusHint = "请向下滚动页面 · 滚完点完成";
                        }
                        else if (!flippedSignOnce)
                        {
                            flippedSignOnce = true;
                            scrollSign = -scrollSign;
                        }
                    }
                    else if (outcome == StitchStepOutcome.Misaligned)
                    {
                        if (!_autoScrollDesired)
                        {
                            statusHint = "滚动稍快 · 请放慢滚轮速度";
                        }
                        else
                        {
                            adaptiveWheelDelta = Math.Max(80, (int)Math.Round(adaptiveWheelDelta * 0.68));
                        }
                    }

                    _ = Dispatcher.BeginInvoke(() =>
                    {
                        HeightInfoText.Text = $"已拼 {estHeight} px · {frames} 帧";
                        StatusHintText.Text = statusHint;
                        if (preview != null && _previewImageControl != null)
                        {
                            _previewImageControl.Source = preview;
                        }
                    });

                    if (autoFinish)
                    {
                        await Task.Delay(160, token).ConfigureAwait(false);
                        _ = Dispatcher.BeginInvoke(FinishAndSave);
                        break;
                    }

                    if (_autoScrollDesired)
                    {
                        // If we still only have Frame 1 and page hasn't moved, try alternate probe points & re-focus.
                        // After 5 stalled attempts on Frame 1, switch gracefully to Manual Mode instead of saving 1 frame!
                        if (outcome == StitchStepOutcome.Identical && frames <= 1)
                        {
                            initialAutoStalls++;
                            if (initialAutoStalls >= 5)
                            {
                                _autoScrollDesired = false;
                                _ = Dispatcher.BeginInvoke(() =>
                                {
                                    UpdateAutoModeVisual();
                                    StatusHintText.Text = "请手动滚轮向下滚动 · 滚完点完成";
                                });
                                await Task.Delay(140, token).ConfigureAwait(false);
                                continue;
                            }
                            probeIndex++;
                            _needsCursorWarp = true;
                            _hasAnchorCursor = false;
                            _ = Dispatcher.BeginInvoke(() => StatusHintText.Text = "尝试定位可滚动区域…");
                        }

                        if (_hasAnchorCursor && Win32Native.GetCursorPos(out var cur))
                        {
                            double dx = cur.X - _anchorCursorPx.X;
                            double dy = cur.Y - _anchorCursorPx.Y;
                            double dist = Math.Sqrt(dx * dx + dy * dy);
                            if (dist > 36)
                            {
                                _autoScrollDesired = false;
                                _ = Dispatcher.BeginInvoke(UpdateAutoModeVisual);
                                await Task.Delay(140, token).ConfigureAwait(false);
                                continue;
                            }
                        }

                        var (fx, fy) = probeFractions[probeIndex % probeFractions.Length];
                        int px = _regionPx.Left + (int)Math.Round(_regionPx.Width * fx);
                        int py = _regionPx.Top + (int)Math.Round(_regionPx.Height * fy);

                        if (_needsCursorWarp)
                        {
                            Win32Native.FocusExternalWindowAtPoint(px, py, _previousForegroundHwnd);
                            Win32Native.SetCursorPos(px, py);
                            _anchorCursorPx = new Win32Native.POINT { X = px, Y = py };
                            _hasAnchorCursor = true;
                            _needsCursorWarp = false;
                            await Task.Delay(45, token).ConfigureAwait(false);
                        }

                        // Send smooth wheel pulses (split into <=120 notches so browsers/Electron scroll evenly)
                        int remaining = adaptiveWheelDelta;
                        while (remaining > 0 && !token.IsCancellationRequested && _autoScrollDesired)
                        {
                            int step = Math.Min(120, remaining) * scrollSign;
                            remaining -= Math.Abs(step);
                            Win32Native.SendScrollWheelToPoint(px, py, step);
                            if (remaining > 0)
                            {
                                await Task.Delay(24, token).ConfigureAwait(false);
                            }
                        }

                        // Let Chromium/Edge/WPF smooth scroll animation settle completely before next frame
                        await Task.Delay(300, token).ConfigureAwait(false);
                    }
                    else
                    {
                        await Task.Delay(130, token).ConfigureAwait(false);
                    }
                }
            }
            catch (OperationCanceledException) { }
            catch { }
        }

        private void ToggleAutoMode()
        {
            if (_isFinishing) return;
            _autoScrollDesired = !_autoScrollDesired;
            if (_autoScrollDesired)
            {
                _needsCursorWarp = true;
                _hasAnchorCursor = false;
            }
            UpdateAutoModeVisual();
        }

        private void UpdateAutoModeVisual()
        {
            if (_autoScrollDesired)
            {
                ModeDot.Fill = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                ModeBtnText.Text = "自动滚动";
                ToggleAutoBtn.Background = new SolidColorBrush(Color.FromArgb(56, 56, 189, 248));
                StatusHintText.Text = "自动滚动中 · 动鼠标可切手动";
            }
            else
            {
                ModeDot.Fill = new SolidColorBrush(Color.FromRgb(245, 158, 11));
                ModeBtnText.Text = "手动滚动";
                ToggleAutoBtn.Background = new SolidColorBrush(Color.FromArgb(56, 245, 158, 11));
                StatusHintText.Text = "手动滚轮滚动 · 滚完点完成";
            }
        }

        private async void FinishAndSave()
        {
            if (_isFinishing) return;
            _isFinishing = true;
            _keyPollTimer.Stop();
            try { _cts.Cancel(); } catch { }

            FinishBtn.IsEnabled = false;
            ToggleAutoBtn.IsEnabled = false;
            CancelBtn.IsEnabled = false;
            FinishBtn.Content = "保存中…";
            StatusHintText.Text = "正在合成无损长图 PNG…";

            Drawing.Bitmap? finalBmp = await Task.Run(() => _stitcher.RenderFinalBitmap());
            if (finalBmp != null)
            {
                using (finalBmp)
                {
                    _savedOk = ScreenshotService.Shared.SaveCapturedBitmap(
                        finalBmp,
                        filePrefix: "长截图",
                        forceCopyToClipboard: true) != null;
                }
            }

            Close();
        }

        private void CancelSession()
        {
            if (_isFinishing) return;
            _isFinishing = true;
            _keyPollTimer.Stop();
            try { _cts.Cancel(); } catch { }
            _savedOk = false;
            Close();
        }

        private void OnToggleAutoClick(object sender, RoutedEventArgs e) => ToggleAutoMode();
        private void OnFinishClick(object sender, RoutedEventArgs e) => FinishAndSave();
        private void OnCancelClick(object sender, RoutedEventArgs e) => CancelSession();

        private void OnWindowClosed(object? sender, EventArgs e)
        {
            _keyPollTimer.Stop();
            try { _cts.Cancel(); } catch { }
            try { _cts.Dispose(); } catch { }
            try { _borderFrameWindow?.Close(); } catch { }
            try { _previewStripWindow?.Close(); } catch { }
            _borderFrameWindow = null;
            _previewStripWindow = null;
            SessionCompleted?.Invoke(_savedOk);
        }
    }
}
