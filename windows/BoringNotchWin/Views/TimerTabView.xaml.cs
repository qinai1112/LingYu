using System;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Media;
using System.Windows.Media.Animation;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class TimerTabView : UserControl
    {
        private bool _isCustomEditorOpen;
        private int _customMinutes = 5;
        private int _customSeconds;
        private bool _wasPulseRunning;

        public TimerTabView()
        {
            InitializeComponent();
            Loaded += (_, _) =>
            {
                TimerService.Shared.StateChanged += OnServiceStateChanged;
                TimerService.Shared.TickUpdated += OnServiceTickUpdated;
                RefreshFullUi();
            };
            Unloaded += (_, _) =>
            {
                TimerService.Shared.StateChanged -= OnServiceStateChanged;
                TimerService.Shared.TickUpdated -= OnServiceTickUpdated;
            };
        }

        private void OnServiceStateChanged()
        {
            Dispatcher.BeginInvoke(RefreshFullUi);
        }

        private void OnServiceTickUpdated()
        {
            Dispatcher.BeginInvoke(RefreshLiveNumbers);
        }

        public void RefreshFullUi()
        {
            var svc = TimerService.Shared;
            bool isCountdown = svc.Mode == TimerMode.Countdown;

            // Mode toggle styling
            ModeCountdownBtn.Background = new SolidColorBrush(isCountdown ? Color.FromArgb(52, 255, 255, 255) : Colors.Transparent);
            ModeCountdownBtn.Foreground = new SolidColorBrush(isCountdown ? Colors.White : Color.FromArgb(170, 255, 255, 255));
            ModeCountdownBtn.FontWeight = isCountdown ? FontWeights.SemiBold : FontWeights.Normal;

            ModeStopwatchBtn.Background = new SolidColorBrush(!isCountdown ? Color.FromArgb(52, 255, 255, 255) : Colors.Transparent);
            ModeStopwatchBtn.Foreground = new SolidColorBrush(!isCountdown ? Colors.White : Color.FromArgb(170, 255, 255, 255));
            ModeStopwatchBtn.FontWeight = !isCountdown ? FontWeights.SemiBold : FontWeights.Normal;

            CountdownPanel.Visibility = isCountdown ? Visibility.Visible : Visibility.Collapsed;
            StopwatchPanel.Visibility = !isCountdown ? Visibility.Visible : Visibility.Collapsed;
            CustomToggleBtn.Visibility = isCountdown ? Visibility.Visible : Visibility.Collapsed;

            // Sound button
            SoundToggleBtn.Content = svc.SoundEnabled ? "🔔 提示音" : "🔕 已静音";
            SoundToggleBtn.Foreground = new SolidColorBrush(svc.SoundEnabled
                ? Color.FromArgb(230, 255, 255, 255)
                : Color.FromArgb(135, 255, 255, 255));

            // Custom editor visibility
            PresetStrip.Visibility = _isCustomEditorOpen ? Visibility.Collapsed : Visibility.Visible;
            CustomEditorPanel.Visibility = _isCustomEditorOpen ? Visibility.Visible : Visibility.Collapsed;
            CustomToggleBtn.Background = new SolidColorBrush(_isCustomEditorOpen
                ? Color.FromArgb(54, 255, 255, 255)
                : Color.FromArgb(26, 255, 255, 255));
            UpdateCustomEditorLabels();

            // Preset active highlight
            HighlightPresetButton(Preset60Btn, 60, svc);
            HighlightPresetButton(Preset300Btn, 300, svc);
            HighlightPresetButton(Preset900Btn, 900, svc);
            HighlightPresetButton(Preset1500Btn, 1500, svc);
            HighlightPresetButton(Preset2700Btn, 2700, svc);

            // Countdown action buttons
            if (svc.IsCountdownCompleted)
            {
                CountdownPrimaryBtn.Content = "关闭提醒";
                CountdownPrimaryBtn.Background = new SolidColorBrush(Color.FromRgb(34, 197, 94));
            }
            else if (svc.IsCountdownRunning)
            {
                CountdownPrimaryBtn.Content = "暂停";
                CountdownPrimaryBtn.Background = new SolidColorBrush(Color.FromRgb(245, 158, 11));
            }
            else
            {
                bool resumed = svc.CountdownRemaining < svc.CountdownDuration - 0.5 && svc.CountdownRemaining > 0.5;
                CountdownPrimaryBtn.Content = resumed ? "继续" : "开始倒计时";
                CountdownPrimaryBtn.SetResourceReference(BackgroundProperty, "NotchAccentBrush");
            }

            // Stopwatch action buttons
            if (svc.IsStopwatchRunning)
            {
                StopwatchPrimaryBtn.Content = "暂停";
                StopwatchPrimaryBtn.Background = new SolidColorBrush(Color.FromRgb(245, 158, 11));
                StopwatchLapBtn.IsEnabled = true;
                StopwatchLapBtn.Opacity = 1.0;
            }
            else
            {
                StopwatchPrimaryBtn.Content = svc.StopwatchElapsed > 0.01 ? "继续" : "开始";
                StopwatchPrimaryBtn.Background = new SolidColorBrush(Color.FromRgb(34, 197, 94));
                StopwatchLapBtn.IsEnabled = svc.StopwatchElapsed > 0.01;
                StopwatchLapBtn.Opacity = svc.StopwatchElapsed > 0.01 ? 1.0 : 0.45;
            }

            RebuildLapList(svc);
            RefreshLiveNumbers();
        }

        private void RefreshLiveNumbers()
        {
            var svc = TimerService.Shared;

            // Countdown ring & digits
            CountdownTimeText.Text = svc.IsCountdownCompleted
                ? "00:00"
                : TimerService.FormatCountdown(svc.CountdownRemaining);

            if (svc.IsCountdownCompleted)
            {
                CountdownStatusText.Text = "倒计时结束";
                CountdownStatusText.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                CountdownRingPath.Stroke = new SolidColorBrush(Color.FromRgb(34, 197, 94));
                UpdateCountdownArc(1.0);
                SetCompletionPulse(true);
            }
            else if (svc.IsCountdownWarning)
            {
                CountdownStatusText.Text = "即将结束";
                CountdownStatusText.Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60));
                CountdownRingPath.Stroke = new SolidColorBrush(Color.FromRgb(249, 115, 22));
                UpdateCountdownArc(svc.CountdownProgress);
                SetCompletionPulse(false);
            }
            else if (svc.IsCountdownRunning)
            {
                CountdownStatusText.Text = "运行中";
                CountdownStatusText.Foreground = new SolidColorBrush(Color.FromArgb(180, 255, 255, 255));
                CountdownRingPath.SetResourceReference(System.Windows.Shapes.Shape.StrokeProperty, "NotchAccentBrush");
                UpdateCountdownArc(svc.CountdownProgress);
                SetCompletionPulse(false);
            }
            else
            {
                bool paused = svc.CountdownRemaining < svc.CountdownDuration - 0.5 && svc.CountdownRemaining > 0.5;
                CountdownStatusText.Text = paused ? "已暂停" : "就绪";
                CountdownStatusText.Foreground = new SolidColorBrush(Color.FromArgb(150, 255, 255, 255));
                CountdownRingPath.SetResourceReference(System.Windows.Shapes.Shape.StrokeProperty, "NotchAccentBrush");
                UpdateCountdownArc(svc.CountdownProgress);
                SetCompletionPulse(false);
            }

            // Stopwatch digits & sweep angle
            string fullSw = TimerService.FormatStopwatch(svc.StopwatchElapsed);
            int dotIdx = fullSw.LastIndexOf('.');
            if (dotIdx > 0)
            {
                StopwatchMainText.Text = fullSw.Substring(0, dotIdx);
                StopwatchCentiText.Text = fullSw.Substring(dotIdx);
            }
            else
            {
                StopwatchMainText.Text = fullSw;
                StopwatchCentiText.Text = ".00";
            }

            double angle = (svc.StopwatchElapsed * 60.0) % 360.0;
            StopwatchSweepRotate.Angle = angle;
            StopwatchSweepArc.Opacity = svc.IsStopwatchRunning ? 0.95 : (svc.StopwatchElapsed > 0.01 ? 0.55 : 0.25);
        }

        private void UpdateCountdownArc(double progress)
        {
            double clamped = Math.Clamp(progress, 0.0, 1.0);
            if (clamped <= 0.001)
            {
                CountdownRingPath.Data = Geometry.Empty;
                return;
            }

            const double cx = 59.0;
            const double cy = 59.0;
            const double r = 54.0;

            // Avoid full 360° degenerate arc by clamping to 359.9°
            double angleDeg = clamped >= 0.999 ? 359.9 : clamped * 360.0;
            double angleRad = (angleDeg - 90.0) * Math.PI / 180.0;
            double endX = cx + r * Math.Cos(angleRad);
            double endY = cy + r * Math.Sin(angleRad);

            var fig = new PathFigure
            {
                StartPoint = new Point(cx, cy - r),
                IsClosed = false,
                IsFilled = false
            };
            fig.Segments.Add(new ArcSegment
            {
                Point = new Point(endX, endY),
                Size = new Size(r, r),
                IsLargeArc = angleDeg > 180.0,
                SweepDirection = SweepDirection.Clockwise
            });

            var geo = new PathGeometry();
            geo.Figures.Add(fig);
            CountdownRingPath.Data = geo;
        }

        private void SetCompletionPulse(bool active)
        {
            if (active == _wasPulseRunning) return;
            _wasPulseRunning = active;

            if (active)
            {
                var anim = new DoubleAnimation(1.0, 0.35, TimeSpan.FromMilliseconds(550))
                {
                    AutoReverse = true,
                    RepeatBehavior = RepeatBehavior.Forever
                };
                CountdownRingPath.BeginAnimation(OpacityProperty, anim);
            }
            else
            {
                CountdownRingPath.BeginAnimation(OpacityProperty, null);
                CountdownRingPath.Opacity = 1.0;
            }
        }

        private void RebuildLapList(TimerService svc)
        {
            int count = svc.StopwatchLaps.Count;
            LapCountText.Text = $"{count} 次";
            LapListPanel.Children.Clear();

            if (count == 0)
            {
                LapEmptyText.Visibility = Visibility.Visible;
                LapScrollViewer.Visibility = Visibility.Collapsed;
                return;
            }

            LapEmptyText.Visibility = Visibility.Collapsed;
            LapScrollViewer.Visibility = Visibility.Visible;

            string? fastestId = svc.FastestLapId;
            string? slowestId = svc.SlowestLapId;

            foreach (var lap in svc.StopwatchLaps)
            {
                bool isFastest = fastestId != null && lap.Id == fastestId;
                bool isSlowest = slowestId != null && lap.Id == slowestId;

                var row = new Grid { Margin = new Thickness(0, 1.5, 0, 1.5) };
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(36) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var idxText = new TextBlock
                {
                    Text = $"#{lap.Index}",
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(150, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(idxText, 0);

                Color splitColor = isFastest
                    ? Color.FromRgb(74, 222, 128)
                    : (isSlowest ? Color.FromRgb(251, 146, 60) : Color.FromArgb(235, 255, 255, 255));

                string tagSuffix = isFastest ? " 最快" : (isSlowest ? " 最慢" : "");
                var splitText = new TextBlock
                {
                    Text = $"+{TimerService.FormatStopwatch(lap.SplitSeconds)}{tagSuffix}",
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 11,
                    FontWeight = (isFastest || isSlowest) ? FontWeights.SemiBold : FontWeights.Normal,
                    Foreground = new SolidColorBrush(splitColor),
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(splitText, 1);

                var totalText = new TextBlock
                {
                    Text = TimerService.FormatStopwatch(lap.TotalSeconds),
                    FontFamily = new FontFamily("Cascadia Mono, Consolas, Segoe UI"),
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(145, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(totalText, 2);

                row.Children.Add(idxText);
                row.Children.Add(splitText);
                row.Children.Add(totalText);
                LapListPanel.Children.Add(row);
            }
        }

        private static void HighlightPresetButton(Button btn, int seconds, TimerService svc)
        {
            bool selected = Math.Abs(svc.CountdownDuration - seconds) < 0.5;
            btn.Background = new SolidColorBrush(selected ? Color.FromArgb(58, 255, 255, 255) : Color.FromArgb(24, 255, 255, 255));
            btn.Foreground = new SolidColorBrush(selected ? Colors.White : Color.FromArgb(195, 255, 255, 255));
            btn.FontWeight = selected ? FontWeights.SemiBold : FontWeights.Normal;
        }

        private void UpdateCustomEditorLabels()
        {
            CustomMinText.Text = _customMinutes.ToString("00");
            CustomSecText.Text = _customSeconds.ToString("00");
        }

        // MARK: - Event Handlers

        private void OnModeCountdownClick(object sender, RoutedEventArgs e)
        {
            TimerService.Shared.SetMode(TimerMode.Countdown);
        }

        private void OnModeStopwatchClick(object sender, RoutedEventArgs e)
        {
            _isCustomEditorOpen = false;
            TimerService.Shared.SetMode(TimerMode.Stopwatch);
        }

        private void OnCustomToggleClick(object sender, RoutedEventArgs e)
        {
            _isCustomEditorOpen = !_isCustomEditorOpen;
            if (_isCustomEditorOpen)
            {
                int total = (int)Math.Round(TimerService.Shared.CountdownDuration);
                _customMinutes = Math.Clamp(total / 60, 0, 180);
                _customSeconds = Math.Clamp(total % 60, 0, 59);
            }
            RefreshFullUi();
        }

        private void OnSoundToggleClick(object sender, RoutedEventArgs e)
        {
            TimerService.Shared.ToggleSound();
        }

        private void OnPresetClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && int.TryParse(btn.Tag as string, out int seconds))
            {
                _isCustomEditorOpen = false;
                TimerService.Shared.SelectPreset(seconds);
            }
        }

        private void OnCustomMinMinusClick(object sender, RoutedEventArgs e)
        {
            _customMinutes = _customMinutes <= 0 ? 180 : _customMinutes - 1;
            UpdateCustomEditorLabels();
        }

        private void OnCustomMinPlusClick(object sender, RoutedEventArgs e)
        {
            _customMinutes = _customMinutes >= 180 ? 0 : _customMinutes + 1;
            UpdateCustomEditorLabels();
        }

        private void OnCustomSecMinusClick(object sender, RoutedEventArgs e)
        {
            _customSeconds = _customSeconds <= 0 ? 55 : (_customSeconds - 5 < 0 ? 0 : _customSeconds - 5);
            UpdateCustomEditorLabels();
        }

        private void OnCustomSecPlusClick(object sender, RoutedEventArgs e)
        {
            _customSeconds = _customSeconds >= 55 ? 0 : _customSeconds + 5;
            UpdateCustomEditorLabels();
        }

        private void OnCustomApplyClick(object sender, RoutedEventArgs e)
        {
            _isCustomEditorOpen = false;
            TimerService.Shared.SetCustomDuration(_customMinutes, _customSeconds);
            RefreshFullUi();
        }

        private void OnCountdownPrimaryClick(object sender, RoutedEventArgs e)
        {
            if (TimerService.Shared.IsCountdownCompleted)
            {
                TimerService.Shared.DismissCompleted();
            }
            else
            {
                TimerService.Shared.ToggleCountdown();
            }
        }

        private void OnCountdownAddMinClick(object sender, RoutedEventArgs e)
        {
            TimerService.Shared.AddOneMinute();
        }

        private void OnCountdownResetClick(object sender, RoutedEventArgs e)
        {
            TimerService.Shared.ResetCountdown();
        }

        private void OnStopwatchPrimaryClick(object sender, RoutedEventArgs e)
        {
            TimerService.Shared.ToggleStopwatch();
        }

        private void OnStopwatchLapClick(object sender, RoutedEventArgs e)
        {
            TimerService.Shared.RecordLap();
        }

        private void OnStopwatchResetClick(object sender, RoutedEventArgs e)
        {
            TimerService.Shared.ResetStopwatch();
        }
    }
}
