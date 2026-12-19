using System.Collections.Generic;
using System.Linq;
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Threading;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    /// <summary>
    /// 1:1 macOS standalone video trim & demo export editor window.
    /// </summary>
    public partial class VideoTrimWindow : Window
    {
        private const int DWMWA_USE_IMMERSIVE_DARK_MODE = 20;

        [DllImport("dwmapi.dll", PreserveSig = true)]
        private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

        private enum DragTarget { None, Playhead, StartHandle, EndHandle }

        private readonly string _sourcePath;
        private readonly DispatcherTimer _playbackTimer;
        private CancellationTokenSource? _exportCts;

        private readonly List<double> _zoomPoints = new();
        private void OnZoomPoint(object sender, RoutedEventArgs e)
        {
            double time = VideoPlayer.Position.TotalSeconds;
            if (_zoomPoints.Count < 32 && !_zoomPoints.Any(x => Math.Abs(x-time) < .05)) _zoomPoints.Add(time);
            MarkZoom.Content = $"添加 2 秒放大点 ({_zoomPoints.Count})";
            MarkZoom.ToolTip = string.Join(" · ", _zoomPoints.Select(FormatSec));
            UpdateTimelineVisuals();
        }

        private void OnClearZoom(object sender, RoutedEventArgs e)
        {
            _zoomPoints.Clear();
            MarkZoom.Content = "添加 2 秒放大点";
            MarkZoom.ToolTip = null;
            UpdateTimelineVisuals();
        }

        private double _totalDuration = 1.0;
        private double _startSec;
        private double _endSec = 1.0;
        private bool _isPlaying;
        private DragTarget _dragTarget = DragTarget.None;
        private RecordingExportPreset _preset = RecordingExportPreset.HighQualityMp4;
        private string? _lastExportedPath;

        public VideoTrimWindow(string videoPath)
        {
            InitializeComponent();
            _sourcePath = videoPath;
            VideoPlayer.RenderTransformOrigin = new Point(.5,.5);
            VideoPlayer.RenderTransform = new ScaleTransform();
            CropScale.ValueChanged += (_, _) => UpdateTimelineVisuals();
            MuteExport.Checked += (_, _) => VideoPlayer.IsMuted = true;
            MuteExport.Unchecked += (_, _) => VideoPlayer.IsMuted = false;
            FileNameLabel.Text = Path.GetFileName(videoPath);

            SourceInitialized += OnSourceInitialized;
            Loaded += OnLoaded;
            Closed += OnWindowClosed;

            _playbackTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(50) };
            _playbackTimer.Tick += OnPlaybackTick;

            UpdatePresetButtons();
        }

        private void OnSourceInitialized(object? sender, EventArgs e)
        {
            try
            {
                var hwnd = new WindowInteropHelper(this).Handle;
                if (hwnd != IntPtr.Zero)
                {
                    int useDark = 1;
                    DwmSetWindowAttribute(hwnd, DWMWA_USE_IMMERSIVE_DARK_MODE, ref useDark, sizeof(int));
                }
            }
            catch { }
        }

        private void OnLoaded(object sender, RoutedEventArgs e)
        {
            try
            {
                VideoPlayer.Source = new Uri(_sourcePath);
                VideoPlayer.Play();
                VideoPlayer.Pause();
                VideoPlayer.Position = TimeSpan.Zero;
                _isPlaying = false;
                UpdatePlayUi();
            }
            catch { }
        }

        private void OnWindowClosed(object? sender, EventArgs e)
        {
            _playbackTimer.Stop();
            try { _exportCts?.Cancel(); } catch { }
            try { VideoPlayer.Stop(); VideoPlayer.Close(); } catch { }
        }

        private void OnMediaOpened(object sender, RoutedEventArgs e)
        {
            if (VideoPlayer.NaturalDuration.HasTimeSpan)
            {
                _totalDuration = Math.Max(0.2, VideoPlayer.NaturalDuration.TimeSpan.TotalSeconds);
            }
            _startSec = 0;
            _endSec = _totalDuration;
            UpdateTimelineVisuals();
        }

        private void OnMediaEnded(object sender, RoutedEventArgs e)
        {
            _isPlaying = false;
            _playbackTimer.Stop();
            VideoPlayer.Position = TimeSpan.FromSeconds(_startSec);
            VideoPlayer.Pause();
            UpdatePlayUi();
            UpdateTimelineVisuals();
        }

        private void OnPlaybackTick(object? sender, EventArgs e)
        {
            if (!_isPlaying) return;
            double pos = VideoPlayer.Position.TotalSeconds;
            if (pos >= _endSec)
            {
                VideoPlayer.Position = TimeSpan.FromSeconds(_startSec);
                pos = _startSec;
            }
            UpdateTimelineVisuals(pos);
        }

        private void TogglePlayPause()
        {
            if (_isPlaying)
            {
                VideoPlayer.Pause();
                _isPlaying = false;
                _playbackTimer.Stop();
            }
            else
            {
                double cur = VideoPlayer.Position.TotalSeconds;
                if (cur < _startSec || cur >= _endSec - 0.05)
                {
                    VideoPlayer.Position = TimeSpan.FromSeconds(_startSec);
                }
                VideoPlayer.Play();
                _isPlaying = true;
                _playbackTimer.Start();
            }
            UpdatePlayUi();
        }

        private void UpdatePlayUi()
        {
            PlayPauseIcon.Data = (Geometry)FindResource(_isPlaying ? "IconPause" : "IconPlay");
            CenterPlayBadge.Visibility = _isPlaying ? Visibility.Collapsed : Visibility.Visible;
        }

        private void UpdateTimelineVisuals(double? currentSecOverride = null)
        {
            double w = Math.Max(40, TimelineTrack.ActualWidth - 12);
            double cur = currentSecOverride ?? VideoPlayer.Position.TotalSeconds;
            double zoom = CropScale.Value / 100 * (_zoomPoints.Any(x => x <= cur && cur <= x+2) ? 1.5 : 1);
            if (VideoPlayer.RenderTransform is ScaleTransform transform) transform.ScaleX = transform.ScaleY = zoom;
            double total = Math.Max(0.2, _totalDuration);

            double xStart = Math.Clamp(_startSec / total, 0, 1) * w;
            double xEnd = Math.Clamp(_endSec / total, 0, 1) * w;
            double xPlay = Math.Clamp(cur / total, 0, 1) * w;

            Canvas.SetLeft(StartHandle, xStart);
            Canvas.SetLeft(EndHandle, xEnd);
            Canvas.SetLeft(SelectedRangeBar, xStart + 6);
            SelectedRangeBar.Width = Math.Max(4, xEnd - xStart);
            Canvas.SetLeft(PlayheadNeedle, xPlay + 5);

            TimeDisplayText.Text = $"{FormatSec(cur)} / {FormatSec(total)}";
            StartTimeBadge.Text = $"入点 {FormatSec(_startSec)}";
            EndTimeBadge.Text = $"出点 {FormatSec(_endSec)}";
            SelectionSummaryText.Text = $"已选 {Math.Max(0.1, _endSec - _startSec):0.1} 秒";
        }

        private double XToSeconds(double x)
        {
            double w = Math.Max(40, TimelineTrack.ActualWidth - 12);
            double ratio = Math.Clamp((x - 6) / w, 0.0, 1.0);
            return ratio * _totalDuration;
        }

        private void OnTrackSizeChanged(object sender, SizeChangedEventArgs e) => UpdateTimelineVisuals();
        private void OnPreviewSurfaceClick(object sender, MouseButtonEventArgs e) => TogglePlayPause();
        private void OnPlayPauseClick(object sender, RoutedEventArgs e) => TogglePlayPause();

        private void OnStartHandleDown(object sender, MouseButtonEventArgs e)
        {
            _dragTarget = DragTarget.StartHandle;
            TimelineTrack.CaptureMouse();
            e.Handled = true;
        }

        private void OnEndHandleDown(object sender, MouseButtonEventArgs e)
        {
            _dragTarget = DragTarget.EndHandle;
            TimelineTrack.CaptureMouse();
            e.Handled = true;
        }

        private void OnTrackMouseDown(object sender, MouseButtonEventArgs e)
        {
            _dragTarget = DragTarget.Playhead;
            TimelineTrack.CaptureMouse();
            ApplyDragAt(e.GetPosition(TimelineTrack).X);
        }

        private void OnTrackMouseMove(object sender, MouseEventArgs e)
        {
            if (_dragTarget == DragTarget.None || e.LeftButton != MouseButtonState.Pressed) return;
            ApplyDragAt(e.GetPosition(TimelineTrack).X);
        }

        private void OnTrackMouseUp(object sender, MouseButtonEventArgs e)
        {
            if (_dragTarget != DragTarget.None)
            {
                _dragTarget = DragTarget.None;
                TimelineTrack.ReleaseMouseCapture();
            }
        }

        private void ApplyDragAt(double x)
        {
            double sec = XToSeconds(x);
            const double minGap = 0.25;

            if (_dragTarget == DragTarget.StartHandle)
            {
                _startSec = Math.Clamp(sec, 0, Math.Max(0, _endSec - minGap));
                VideoPlayer.Position = TimeSpan.FromSeconds(_startSec);
            }
            else if (_dragTarget == DragTarget.EndHandle)
            {
                _endSec = Math.Clamp(sec, Math.Min(_totalDuration, _startSec + minGap), _totalDuration);
                VideoPlayer.Position = TimeSpan.FromSeconds(_endSec);
            }
            else
            {
                VideoPlayer.Position = TimeSpan.FromSeconds(sec);
            }
            UpdateTimelineVisuals(VideoPlayer.Position.TotalSeconds);
        }

        private void OnSetInPointClick(object sender, RoutedEventArgs e)
        {
            double cur = VideoPlayer.Position.TotalSeconds;
            _startSec = Math.Clamp(cur, 0, Math.Max(0, _endSec - 0.25));
            UpdateTimelineVisuals();
        }

        private void OnSetOutPointClick(object sender, RoutedEventArgs e)
        {
            double cur = VideoPlayer.Position.TotalSeconds;
            _endSec = Math.Clamp(cur, Math.Min(_totalDuration, _startSec + 0.25), _totalDuration);
            UpdateTimelineVisuals();
        }

        private void OnResetRangeClick(object sender, RoutedEventArgs e)
        {
            _startSec = 0;
            _endSec = _totalDuration;
            UpdateTimelineVisuals();
        }

        private void UpdatePresetButtons()
        {
            SetSeg(PresetHdBtn, _preset == RecordingExportPreset.HighQualityMp4);
            SetSeg(PresetCompBtn, _preset == RecordingExportPreset.CompressedMp4);
            SetSeg(PresetGifBtn, _preset == RecordingExportPreset.Gif);
        }

        private static void SetSeg(Button btn, bool active)
        {
            btn.Background = new SolidColorBrush(active ? Color.FromArgb(48, 255, 255, 255) : Colors.Transparent);
            btn.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147));
            btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
        }

        private void OnPresetHdClick(object sender, RoutedEventArgs e) { _preset = RecordingExportPreset.HighQualityMp4; UpdatePresetButtons(); }
        private void OnPresetCompClick(object sender, RoutedEventArgs e) { _preset = RecordingExportPreset.CompressedMp4; UpdatePresetButtons(); }
        private void OnPresetGifClick(object sender, RoutedEventArgs e) { _preset = RecordingExportPreset.Gif; UpdatePresetButtons(); }

        private async void OnExportClick(object sender, RoutedEventArgs e)
        {
            if (_isPlaying) TogglePlayPause();
            _exportCts?.Cancel();
            _exportCts = new CancellationTokenSource();

            ExportBtn.IsEnabled = false;
            CancelExportBtn.Visibility = Visibility.Visible;
            RevealBtn.Visibility = Visibility.Collapsed;
            ExportProgressPanel.Visibility = Visibility.Visible;
            ExportStatusText.Foreground = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255));
            ExportStatusText.Text = "正在导出精剪成片…";

            try
            {
                bool toDesktop = SaveToDesktopCheck.IsChecked == true;
                string outFile = await ScreenRecorderService.Shared.ExportTrimmedVideoAsync(
                    _sourcePath,
                    _startSec,
                    _endSec,
                    _preset,
                    toDesktop,
                    (pct, msg) => Dispatcher.BeginInvoke(() =>
                    {
                        double w = ExportProgTrack.ActualWidth > 10 ? ExportProgTrack.ActualWidth : 460;
                        ExportProgFill.Width = Math.Max(8, w * Math.Clamp(pct, 0.04, 1.0));
                        ExportStatusText.Text = msg;
                    }),
                    _exportCts.Token, MuteExport.IsChecked == true, (int)CropScale.Value, _zoomPoints.ToArray());

                _lastExportedPath = outFile;
                ExportStatusText.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                ExportStatusText.Text = $"已导出：{Path.GetFileName(outFile)}";
                RevealBtn.Visibility = Visibility.Visible;
            }
            catch (OperationCanceledException)
            {
                ExportStatusText.Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147));
                ExportStatusText.Text = "已取消导出";
            }
            catch (Exception ex)
            {
                ExportStatusText.Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60));
                ExportStatusText.Text = ex.Message;
            }
            finally
            {
                ExportBtn.IsEnabled = true;
                CancelExportBtn.Visibility = Visibility.Collapsed;
            }
        }

        private void OnCancelExportClick(object sender, RoutedEventArgs e) => _exportCts?.Cancel();

        private void OnRevealExportClick(object sender, RoutedEventArgs e)
        {
            if (!string.IsNullOrEmpty(_lastExportedPath))
                ShelfService.RevealInExplorer(_lastExportedPath);
        }

        private void OnWindowKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Space)
            {
                TogglePlayPause();
                e.Handled = true;
            }
            else if (e.Key == Key.Escape)
            {
                Close();
            }
        }

        private static string FormatSec(double seconds)
        {
            if (seconds < 0 || double.IsNaN(seconds)) seconds = 0;
            int min = (int)(seconds / 60);
            double sec = seconds % 60;
            return $"{min:00}:{sec:00.0}";
        }
    }
}
