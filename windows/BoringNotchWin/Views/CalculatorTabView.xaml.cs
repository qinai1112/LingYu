using System;
using System.Globalization;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class CalculatorTabView : UserControl
    {
        public event Action? RequestKeyboardActivation;

        private bool _initialized;
        private int _activeMode;
        private string _activeUnitCategory = "长度";
        private string _lastExprResult = "0";
        private string _lastUnitResult = "0";
        private bool _timerRenderingAttached;
        private string _lastRenderedSecondKey = "";
        private int _lastLapRenderCount = -1;

        public CalculatorTabView()
        {
            InitializeComponent();
            _initialized = true;

            BuildUnitCategories();
            BuildTimerPresets();
            SyncTimerCustomFields();
            SwitchSubMode(0);
            UpdateBaseConversion();
            RenderCalcHistory();
            RefreshTimerStaticState();

            TimerService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RefreshTimerStaticState);
            TimerService.Shared.PresetSelected += () => Dispatcher.BeginInvoke(() =>
            {
                SyncTimerCustomFields();
                PlayRingSpringBounce();
                RefreshTimerStaticState();
            });
            IsVisibleChanged += (_, _) => UpdateTimerAnimLoop();
            Unloaded += (_, _) => DetachTimerRendering();
        }

        public void SwitchToTimerSubMode()
        {
            SwitchSubMode(4);
        }

        private void SwitchSubMode(int mode)
        {
            _activeMode = mode;
            ExprPanel.Visibility = mode == 0 ? Visibility.Visible : Visibility.Collapsed;
            UnitPanel.Visibility = mode == 1 ? Visibility.Visible : Visibility.Collapsed;
            BasePanel.Visibility = mode == 2 ? Visibility.Visible : Visibility.Collapsed;
            WordPanel.Visibility = mode == 3 ? Visibility.Visible : Visibility.Collapsed;
            TimerPanel.Visibility = mode == 4 ? Visibility.Visible : Visibility.Collapsed;

            bool isTimer = mode == 4;
            PasteExprBtn.Visibility = isTimer ? Visibility.Collapsed : Visibility.Visible;
            TimerTopControls.Visibility = isTimer ? Visibility.Visible : Visibility.Collapsed;

            Button[] btns = { ModeExprBtn, ModeUnitBtn, ModeBaseBtn, ModeWordBtn, ModeTimerBtn };
            for (int i = 0; i < btns.Length; i++)
            {
                bool active = i == mode;
                btns[i].Background = new SolidColorBrush(active ? Color.FromArgb(44, 255, 255, 255) : Colors.Transparent);
                btns[i].Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147));
                btns[i].FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }

            if (isTimer)
            {
                RefreshTimerStaticState();
            }
            UpdateTimerAnimLoop();
        }

        private void BuildUnitCategories()
        {
            UnitCategoryPanel.Children.Clear();
            foreach (string cat in CalculatorService.UnitCategories.Keys)
            {
                string captured = cat;
                var btn = new Button
                {
                    Content = cat,
                    Style = (Style)FindResource("NotchSegmentButton"),
                    Height = 19,
                    Padding = new Thickness(8, 0, 8, 0),
                    FontSize = 10,
                    Margin = new Thickness(0, 0, 1, 0)
                };
                btn.Click += (_, _) => SelectUnitCategory(captured);
                UnitCategoryPanel.Children.Add(btn);
            }
            SelectUnitCategory("长度");
        }

        private void SelectUnitCategory(string category)
        {
            _activeUnitCategory = category;
            foreach (var child in UnitCategoryPanel.Children)
            {
                if (child is Button b)
                {
                    bool active = string.Equals(b.Content?.ToString(), category, StringComparison.Ordinal);
                    b.Background = new SolidColorBrush(active ? Color.FromArgb(44, 255, 255, 255) : Colors.Transparent);
                    b.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147));
                    b.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
                }
            }

            if (!CalculatorService.UnitCategories.TryGetValue(category, out var defs)) return;
            UnitFromCombo.ItemsSource = defs;
            UnitFromCombo.DisplayMemberPath = nameof(UnitDef.Name);
            UnitToCombo.ItemsSource = defs;
            UnitToCombo.DisplayMemberPath = nameof(UnitDef.Name);
            UnitFromCombo.SelectedIndex = 0;
            UnitToCombo.SelectedIndex = defs.Length > 1 ? 1 : 0;
            UpdateUnitResult();
        }

        private void UpdateUnitResult()
        {
            if (!_initialized || UnitResultText == null || UnitValueInput == null) return;
            if (UnitFromCombo?.SelectedItem is not UnitDef from || UnitToCombo?.SelectedItem is not UnitDef to)
                return;
            if (!double.TryParse(UnitValueInput.Text?.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out double val))
            {
                UnitResultText.Text = "--";
                return;
            }
            double res = CalculatorService.ConvertUnit(_activeUnitCategory, val, from, to);
            _lastUnitResult = CalculatorService.FormatNumber(res);
            UnitResultText.Text = $"{_lastUnitResult} {to.Code}";
        }

        private void UpdateBaseConversion()
        {
            if (!_initialized || BaseBinText == null || BaseOctText == null || BaseDecText == null || BaseHexText == null)
                return;
            string raw = BaseDecInput?.Text?.Trim() ?? "";
            if (string.IsNullOrEmpty(raw))
            {
                BaseBinText.Text = BaseOctText.Text = BaseDecText.Text = BaseHexText.Text = "--";
                return;
            }

            try
            {
                long num;
                if (raw.StartsWith("0x", StringComparison.OrdinalIgnoreCase))
                    num = Convert.ToInt64(raw.Substring(2), 16);
                else if (raw.StartsWith("0b", StringComparison.OrdinalIgnoreCase))
                    num = Convert.ToInt64(raw.Substring(2), 2);
                else
                    num = long.Parse(raw, CultureInfo.InvariantCulture);

                BaseBinText.Text = Convert.ToString(num, 2);
                BaseOctText.Text = Convert.ToString(num, 8);
                BaseDecText.Text = num.ToString(CultureInfo.InvariantCulture);
                BaseHexText.Text = "0x" + Convert.ToString(num, 16).ToUpperInvariant();
            }
            catch
            {
                BaseBinText.Text = BaseOctText.Text = BaseDecText.Text = BaseHexText.Text = "无效数值";
            }
        }

        private void OnExprChanged(object sender, TextChangedEventArgs e)
        {
            if (!_initialized || ExprHint == null || ExprResultText == null || ExprStatusText == null) return;
            string text = ExprInput.Text ?? "";
            ExprHint.Visibility = string.IsNullOrEmpty(text) ? Visibility.Visible : Visibility.Collapsed;
            if (string.IsNullOrWhiteSpace(text))
            {
                _lastExprResult = "0";
                ExprResultText.Text = "0";
                ExprStatusText.Text = "回车复制结果";
                return;
            }

            if (CalculatorService.Shared.TryEvaluate(text, out string res, out string err))
            {
                _lastExprResult = res;
                ExprResultText.Text = res;
                ExprStatusText.Text = "回车记录并复制";
            }
            else
            {
                ExprStatusText.Text = err;
            }
        }

        private void OnExprKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter && !string.IsNullOrWhiteSpace(ExprInput.Text))
            {
                if (CalculatorService.Shared.TryEvaluate(ExprInput.Text, out string res, out _))
                {
                    CalculatorService.Shared.RecordHistory(ExprInput.Text, res);
                    try { Clipboard.SetText(res); } catch { }
                    ExprStatusText.Text = "已复制并存入历史";
                    RenderCalcHistory();
                }
            }
        }

        private void RenderCalcHistory()
        {
            CalcHistoryPanel.Children.Clear();
            foreach (var h in CalculatorService.Shared.History)
            {
                var row = new Border
                {
                    CornerRadius = new CornerRadius(8),
                    Background = new SolidColorBrush(Color.FromArgb(14, 255, 255, 255)),
                    Padding = new Thickness(7, 4, 7, 4),
                    Margin = new Thickness(0, 0, 0, 4),
                    Cursor = Cursors.Hand,
                    ToolTip = "点击复制结果"
                };
                row.Child = new TextBlock
                {
                    Text = $"{h.Expression} = {h.Result}",
                    FontFamily = new FontFamily("Consolas, Microsoft YaHei UI"),
                    FontSize = 10,
                    Foreground = new SolidColorBrush(Color.FromArgb(228, 255, 255, 255)),
                    TextTrimming = TextTrimming.CharacterEllipsis
                };
                string val = h.Result;
                row.MouseLeftButtonUp += (_, _) =>
                {
                    try { Clipboard.SetText(val); } catch { }
                    ExprStatusText.Text = $"已复制 {val}";
                };
                CalcHistoryPanel.Children.Add(row);
            }
        }

        private void OnPasteExprClick(object sender, RoutedEventArgs e)
        {
            try
            {
                if (!Clipboard.ContainsText()) return;
                string txt = Clipboard.GetText()?.Trim() ?? "";
                if (string.IsNullOrEmpty(txt)) return;
                if (_activeMode == 3)
                {
                    WordInput.Text = txt;
                }
                else
                {
                    SwitchSubMode(0);
                    ExprInput.Text = txt;
                }
            }
            catch { }
        }

        private void OnResultAreaClick(object sender, MouseButtonEventArgs e)
        {
            try { Clipboard.SetText(_lastExprResult); ExprStatusText.Text = "已复制结果"; } catch { }
        }

        private void OnModeExprClick(object sender, RoutedEventArgs e) => SwitchSubMode(0);
        private void OnModeUnitClick(object sender, RoutedEventArgs e) => SwitchSubMode(1);
        private void OnModeBaseClick(object sender, RoutedEventArgs e) => SwitchSubMode(2);
        private void OnModeWordClick(object sender, RoutedEventArgs e) => SwitchSubMode(3);
        private void OnModeTimerClick(object sender, RoutedEventArgs e) => SwitchSubMode(4);

        private void OnInputFocus(object sender, KeyboardFocusChangedEventArgs e) => RequestKeyboardActivation?.Invoke();
        private void OnCopyExprResultClick(object sender, RoutedEventArgs e)
        {
            try { Clipboard.SetText(_lastExprResult); ExprStatusText.Text = "已复制结果"; } catch { }
        }
        private void OnUnitValueChanged(object sender, TextChangedEventArgs e) => UpdateUnitResult();
        private void OnUnitSelectionChanged(object sender, SelectionChangedEventArgs e) => UpdateUnitResult();
        private void OnSwapUnitsClick(object sender, RoutedEventArgs e)
        {
            int fromIdx = UnitFromCombo.SelectedIndex;
            UnitFromCombo.SelectedIndex = UnitToCombo.SelectedIndex;
            UnitToCombo.SelectedIndex = fromIdx;
            UpdateUnitResult();
        }
        private void OnCopyUnitResultClick(object sender, RoutedEventArgs e)
        {
            try { Clipboard.SetText(_lastUnitResult); } catch { }
        }
        private void OnBaseInputChanged(object sender, TextChangedEventArgs e) => UpdateBaseConversion();
        private void OnWordTextChanged(object sender, TextChangedEventArgs e)
        {
            if (!_initialized || WordTotalText == null) return;
            var (total, nonSpace, cjk, words, lines) = CalculatorService.CountTextStats(WordInput.Text ?? "");
            WordTotalText.Text = $"总字符：{total}";
            WordNonSpaceText.Text = $"不含空格：{nonSpace}";
            WordCjkText.Text = $"中文字数：{cjk}";
            WordCountText.Text = $"词数 / 行数：{words} / {lines}";
        }

        // MARK: - Dual-Mode Timer UI & Smooth Animations

        private void BuildTimerPresets()
        {
            TimerPresetsGrid.Children.Clear();
            foreach (var (label, secs) in TimerService.Presets)
            {
                double capturedSecs = secs;
                var btn = new Button
                {
                    Content = label,
                    Tag = capturedSecs,
                    Style = (Style)FindResource("NotchSegmentButton"),
                    Height = 25,
                    Padding = new Thickness(4, 0, 4, 0),
                    Margin = new Thickness(2.5),
                    FontSize = 10.5,
                    Background = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255)),
                    Foreground = new SolidColorBrush(Color.FromArgb(215, 255, 255, 255))
                };
                btn.Click += (_, _) =>
                {
                    TimerService.Shared.SelectPreset(capturedSecs, autoStart: false);
                };
                TimerPresetsGrid.Children.Add(btn);
            }
        }

        private void UpdatePresetSelectionHighlight()
        {
            var svc = TimerService.Shared;
            bool idle = svc.CountdownPhase == CountdownPhase.Idle;
            double total = svc.CountdownTotalSeconds;
            foreach (var child in TimerPresetsGrid.Children)
            {
                if (child is Button b && b.Tag is double secs)
                {
                    bool selected = idle && Math.Abs(total - secs) < 0.5;
                    b.Background = new SolidColorBrush(selected ? Color.FromArgb(82, 56, 189, 248) : Color.FromArgb(20, 255, 255, 255));
                    b.BorderBrush = new SolidColorBrush(selected ? Color.FromArgb(180, 56, 189, 248) : Color.FromArgb(22, 255, 255, 255));
                    b.BorderThickness = new Thickness(0.8);
                    b.Foreground = new SolidColorBrush(selected ? Colors.White : Color.FromArgb(212, 255, 255, 255));
                    b.FontWeight = selected ? FontWeights.SemiBold : FontWeights.Normal;
                }
            }
        }

        private void SyncTimerCustomFields()
        {
            int total = (int)Math.Round(TimerService.Shared.CountdownTotalSeconds);
            int h = total / 3600;
            int m = (total % 3600) / 60;
            int s = total % 60;
            if (!TimerHourInput.IsKeyboardFocused) TimerHourInput.Text = h.ToString(CultureInfo.InvariantCulture);
            if (!TimerMinInput.IsKeyboardFocused) TimerMinInput.Text = m.ToString(CultureInfo.InvariantCulture);
            if (!TimerSecInput.IsKeyboardFocused) TimerSecInput.Text = s.ToString(CultureInfo.InvariantCulture);
        }

        private void UpdateTimerAnimLoop()
        {
            bool shouldRun = IsVisible && _activeMode == 4 && TimerService.Shared.HasRunningTimer;
            if (shouldRun)
            {
                if (!_timerRenderingAttached)
                {
                    _timerRenderingAttached = true;
                    CompositionTarget.Rendering += OnTimerCompositionRendering;
                }
            }
            else
            {
                DetachTimerRendering();
            }
        }

        private void DetachTimerRendering()
        {
            if (!_timerRenderingAttached) return;
            _timerRenderingAttached = false;
            CompositionTarget.Rendering -= OnTimerCompositionRendering;
        }

        private void OnTimerCompositionRendering(object? sender, EventArgs e)
        {
            if (!IsVisible || _activeMode != 4 || !TimerService.Shared.HasRunningTimer)
            {
                DetachTimerRendering();
                return;
            }
            RenderTimerFrame();
        }

        private void RefreshTimerStaticState()
        {
            if (!_initialized) return;
            var svc = TimerService.Shared;

            // Live dot on the permanent "计时器" sub-tab button
            ModeTimerLiveDot.Visibility = svc.HasActiveTimer ? Visibility.Visible : Visibility.Collapsed;
            ModeTimerLiveDot.Fill = new SolidColorBrush(svc.GetTabIndicatorColor());

            // [ 倒计时 | 秒表 ] pill highlight
            bool isSw = svc.ActiveMode == LingYuTimerMode.Stopwatch;
            TimerModeCountdownBtn.Background = new SolidColorBrush(!isSw ? Color.FromArgb(44, 255, 255, 255) : Colors.Transparent);
            TimerModeCountdownBtn.Foreground = new SolidColorBrush(!isSw ? Colors.White : Color.FromRgb(142, 142, 147));
            TimerModeCountdownBtn.FontWeight = !isSw ? FontWeights.SemiBold : FontWeights.Normal;

            TimerModeStopwatchBtn.Background = new SolidColorBrush(isSw ? Color.FromArgb(44, 255, 255, 255) : Colors.Transparent);
            TimerModeStopwatchBtn.Foreground = new SolidColorBrush(isSw ? Colors.White : Color.FromRgb(142, 142, 147));
            TimerModeStopwatchBtn.FontWeight = isSw ? FontWeights.SemiBold : FontWeights.Normal;

            TimerCountdownRightPane.Visibility = !isSw ? Visibility.Visible : Visibility.Collapsed;
            TimerStopwatchRightPane.Visibility = isSw ? Visibility.Visible : Visibility.Collapsed;

            UpdatePresetSelectionHighlight();
            RenderStopwatchLapsIfNeeded();
            RenderTimerFrame();
            UpdateTimerAnimLoop();
        }

        private void RenderTimerFrame()
        {
            if (!_initialized || _activeMode != 4) return;
            var svc = TimerService.Shared;
            var now = DateTimeOffset.UtcNow;
            var mode = svc.ActiveMode;
            bool isSw = mode == LingYuTimerMode.Stopwatch;
            var accent = svc.GetSemanticAccentColor(mode, now);
            var accentBrush = new SolidColorBrush(accent);

            bool isRunning = isSw ? svc.IsStopwatchRunning : svc.IsCountdownRunning;
            bool isPaused = isSw ? svc.IsStopwatchPaused : svc.IsCountdownPaused;
            bool isCompleted = !isSw && svc.IsCountdownCompleted;
            bool isCritical = !isSw && svc.IsCountdownCritical(now);

            double progress = isSw ? svc.GetStopwatchRingProgress(now) : svc.GetCountdownProgress(now);
            string displayText;
            string secondKey;
            if (isSw)
            {
                double elapsed = svc.GetStopwatchElapsedSeconds(now);
                displayText = TimerService.FormatStopwatch(elapsed, includeCentiseconds: true);
                secondKey = $"sw-{(long)elapsed}";
            }
            else if (isCompleted)
            {
                displayText = "00:00";
                secondKey = "cd-done";
            }
            else
            {
                double rem = svc.GetCountdownRemainingSeconds(now);
                displayText = TimerService.FormatCountdown(rem);
                secondKey = $"cd-{displayText}";
            }

            // Trigger smooth vertical digit roll on whole-second transitions
            if (secondKey != _lastRenderedSecondKey)
            {
                bool animateRoll = !string.IsNullOrEmpty(_lastRenderedSecondKey) && isRunning;
                _lastRenderedSecondKey = secondKey;
                TimerBigDigits.Text = displayText;
                if (animateRoll)
                {
                    PlayDigitRoll(countsDown: !isSw);
                }
            }
            else if (TimerBigDigits.Text != displayText)
            {
                TimerBigDigits.Text = displayText;
            }

            TimerBigDigits.FontSize = isSw ? 23.5 : 26;
            TimerBigDigits.Foreground = isCompleted ? accentBrush : Brushes.White;

            // Left card border emphasis on critical / completed
            TimerLeftCard.BorderBrush = new SolidColorBrush((isCompleted || isCritical)
                ? Color.FromArgb(145, accent.R, accent.G, accent.B)
                : Color.FromArgb(30, 255, 255, 255));

            // Ring geometry & glowing endpoint dot
            TimerRingArc.Stroke = accentBrush;
            TimerRingIcon.Stroke = accentBrush;
            TimerRingIcon.Data = (Geometry)FindResource(isSw ? "IconClock" : "IconTimer");
            TimerRingTipGlow.Color = accent;

            if (isSw)
            {
                if (progress > 0.002)
                {
                    double startFrac = progress - 0.24;
                    if (startFrac < 0) startFrac = 0;
                    TimerRingArc.Data = BuildArcGeometry(42, 42, 37, startFrac, progress);
                    PositionRingTipDot(42, 42, 37, progress, show: true);
                }
                else
                {
                    TimerRingArc.Data = null;
                    PositionRingTipDot(42, 42, 37, 0, show: false);
                }
            }
            else
            {
                double arcEnd = isCompleted ? 0.9999 : progress;
                TimerRingArc.Data = arcEnd > 0.002 ? BuildArcGeometry(42, 42, 37, 0, arcEnd) : null;
                PositionRingTipDot(42, 42, 37, progress, show: !isCompleted && progress > 0.01);
            }

            // 1Hz smooth heartbeat halo during last 10s or completed
            if (isCritical || isCompleted)
            {
                double wave = 0.5 + 0.5 * Math.Sin(now.ToUnixTimeMilliseconds() / 1000.0 * Math.PI * 2.0);
                TimerRingHalo.Stroke = accentBrush;
                TimerRingHalo.Opacity = 0.12 + 0.36 * wave;
                double scale = 0.98 + 0.08 * wave;
                TimerRingHaloScale.ScaleX = scale;
                TimerRingHaloScale.ScaleY = scale;
            }
            else
            {
                TimerRingHalo.Opacity = 0;
            }

            TimerRingBadgeText.Text = isCompleted ? "完成" : (isRunning ? "进行中" : (isPaused ? "暂停" : "就绪"));
            TimerRingBadgeText.Foreground = isCompleted ? accentBrush : new SolidColorBrush(Color.FromArgb(176, 255, 255, 255));

            TimerStatusDot.Fill = (isRunning || isCompleted) ? accentBrush : new SolidColorBrush(Color.FromArgb(72, 255, 255, 255));
            TimerSubtitleText.Foreground = (isCompleted || isCritical) ? accentBrush : new SolidColorBrush(Color.FromArgb(168, 255, 255, 255));
            if (isSw)
            {
                TimerSubtitleText.Text = isRunning ? "秒表运行中" : (isPaused ? "秒表已暂停" : "独立秒表 · 支持计次");
            }
            else
            {
                TimerSubtitleText.Text = isCompleted
                    ? "倒计时结束"
                    : (isCritical ? "即将结束" : (isRunning ? "倒计时运行中" : (isPaused ? "已暂停" : $"总计 {TimerService.FormatCountdown(svc.CountdownTotalSeconds)}")));
            }

            // Action button states
            TimerNormalActions.Visibility = isCompleted ? Visibility.Collapsed : Visibility.Visible;
            TimerCompletedActions.Visibility = isCompleted ? Visibility.Visible : Visibility.Collapsed;

            if (!isCompleted)
            {
                var btnBg = isRunning ? Color.FromRgb(245, 158, 11) : accent;
                TimerPrimaryBtn.Background = new SolidColorBrush(btnBg);
                TimerPrimaryBtn.Foreground = isRunning ? Brushes.White : Brushes.Black;
                TimerPrimaryIcon.Fill = isRunning ? Brushes.White : Brushes.Black;
                TimerPrimaryIcon.Data = (Geometry)FindResource(isRunning ? "IconPause" : "IconPlay");
                TimerPrimaryLabel.Text = isRunning ? "暂停" : (isPaused ? "继续" : "开始");

                TimerSecondaryIcon.Visibility = isSw ? Visibility.Visible : Visibility.Collapsed;
                TimerSecondaryLabel.Text = isSw ? "计次" : "+1分";
                TimerSecondaryBtn.IsEnabled = !isSw || isRunning || isPaused;
                TimerResetBtn.IsEnabled = isRunning || isPaused;
            }

            // Secondary background timer badge when BOTH countdown and stopwatch are active
            if (svc.HasBothActive)
            {
                var otherMode = isSw ? LingYuTimerMode.Countdown : LingYuTimerMode.Stopwatch;
                var otherColor = svc.GetSemanticAccentColor(otherMode, now);
                string otherText = otherMode == LingYuTimerMode.Countdown
                    ? (svc.IsCountdownCompleted ? "倒计时 时间到" : $"倒计时 {TimerService.FormatCountdown(svc.GetCountdownRemainingSeconds(now))}")
                    : $"秒表 {TimerService.FormatStopwatch(svc.GetStopwatchElapsedSeconds(now), includeCentiseconds: false)}";
                TimerOtherBadgeDot.Fill = new SolidColorBrush(otherColor);
                TimerOtherBadgeText.Text = otherText;
                TimerOtherBadgeBtn.Background = new SolidColorBrush(Color.FromArgb(46, otherColor.R, otherColor.G, otherColor.B));
                TimerOtherBadgeBtn.Visibility = Visibility.Visible;
            }
            else
            {
                TimerOtherBadgeBtn.Visibility = Visibility.Collapsed;
            }
        }

        private void PositionRingTipDot(double cx, double cy, double r, double progress, bool show)
        {
            if (!show)
            {
                TimerRingTipDot.Visibility = Visibility.Collapsed;
                return;
            }
            double angle = (Math.Clamp(progress, 0, 1) * 2.0 * Math.PI) - (Math.PI / 2.0);
            double x = cx + r * Math.Cos(angle) - TimerRingTipDot.Width / 2.0;
            double y = cy + r * Math.Sin(angle) - TimerRingTipDot.Height / 2.0;
            Canvas.SetLeft(TimerRingTipDot, x);
            Canvas.SetTop(TimerRingTipDot, y);
            TimerRingTipDot.Visibility = Visibility.Visible;
        }

        private void PlayDigitRoll(bool countsDown)
        {
            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
            var dur = TimeSpan.FromMilliseconds(140);
            double fromY = countsDown ? -5.0 : 5.0;
            TimerDigitsTranslate.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(fromY, 0, dur) { EasingFunction = ease });
            TimerBigDigits.BeginAnimation(OpacityProperty, new DoubleAnimation(0.55, 1.0, dur) { EasingFunction = ease });
        }

        private void PlayRingSpringBounce()
        {
            var dur = TimeSpan.FromMilliseconds(140);
            var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
            var bounceX = new DoubleAnimation(1.0, 1.06, dur) { AutoReverse = true, EasingFunction = ease };
            var bounceY = new DoubleAnimation(1.0, 1.06, dur) { AutoReverse = true, EasingFunction = ease };
            TimerRingScale.BeginAnimation(ScaleTransform.ScaleXProperty, bounceX);
            TimerRingScale.BeginAnimation(ScaleTransform.ScaleYProperty, bounceY);
        }

        private void RenderStopwatchLapsIfNeeded()
        {
            var laps = TimerService.Shared.GetLapsSnapshot();
            if (laps.Count == _lastLapRenderCount && TimerLapsPanel.Children.Count == laps.Count)
                return;
            _lastLapRenderCount = laps.Count;

            TimerLapCountText.Text = laps.Count > 0 ? $"{laps.Count} 圈" : "";
            TimerLapEmptyHint.Visibility = laps.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
            TimerLapScroll.Visibility = laps.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            TimerLapsPanel.Children.Clear();
            if (laps.Count == 0) return;

            string? fastestId = laps.Count >= 2 ? laps.OrderBy(l => l.LapSeconds).First().Id : null;
            string? slowestId = laps.Count >= 2 ? laps.OrderByDescending(l => l.LapSeconds).First().Id : null;

            for (int i = 0; i < laps.Count; i++)
            {
                var lap = laps[i];
                bool isFast = lap.Id == fastestId;
                bool isSlow = lap.Id == slowestId;
                var rowBrush = isFast
                    ? new SolidColorBrush(Color.FromRgb(74, 222, 128))
                    : (isSlow ? new SolidColorBrush(Color.FromRgb(248, 113, 113)) : new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)));

                var grid = new Grid();
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var idxText = new TextBlock
                {
                    Text = $"#{lap.Index:D2}",
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = 10,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = isFast || isSlow ? rowBrush : new SolidColorBrush(Color.FromArgb(145, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(0, 0, 5, 0)
                };
                Grid.SetColumn(idxText, 0);
                grid.Children.Add(idxText);

                if (isFast || isSlow)
                {
                    var tagBorder = new Border
                    {
                        CornerRadius = new CornerRadius(6),
                        Padding = new Thickness(4, 0.5, 4, 0.5),
                        Background = new SolidColorBrush(isFast ? Color.FromArgb(46, 34, 197, 94) : Color.FromArgb(46, 239, 68, 68)),
                        VerticalAlignment = VerticalAlignment.Center,
                        Child = new TextBlock
                        {
                            Text = isFast ? "最快" : "最慢",
                            FontSize = 8.5,
                            FontWeight = FontWeights.SemiBold,
                            Foreground = rowBrush
                        }
                    };
                    Grid.SetColumn(tagBorder, 1);
                    grid.Children.Add(tagBorder);
                }

                var deltaText = new TextBlock
                {
                    Text = "+" + TimerService.FormatStopwatch(lap.LapSeconds),
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = rowBrush,
                    HorizontalAlignment = HorizontalAlignment.Right,
                    VerticalAlignment = VerticalAlignment.Center,
                    Margin = new Thickness(4, 0, 6, 0)
                };
                Grid.SetColumn(deltaText, 2);
                grid.Children.Add(deltaText);

                var totalText = new TextBlock
                {
                    Text = TimerService.FormatStopwatch(lap.TotalSeconds),
                    FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                    FontSize = 9.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(120, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(totalText, 3);
                grid.Children.Add(totalText);

                var rowBorder = new Border
                {
                    CornerRadius = new CornerRadius(7),
                    Background = new SolidColorBrush(Color.FromArgb(14, 255, 255, 255)),
                    Padding = new Thickness(7, 3.5, 7, 3.5),
                    Margin = new Thickness(0, 0, 0, 3.5),
                    Child = grid
                };

                if (i == 0)
                {
                    var slide = new TranslateTransform(0, -6);
                    rowBorder.RenderTransform = slide;
                    rowBorder.Opacity = 0.2;
                    var ease = new CubicEase { EasingMode = EasingMode.EaseOut };
                    slide.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(-6, 0, TimeSpan.FromMilliseconds(180)) { EasingFunction = ease });
                    rowBorder.BeginAnimation(OpacityProperty, new DoubleAnimation(0.2, 1.0, TimeSpan.FromMilliseconds(180)));
                }

                TimerLapsPanel.Children.Add(rowBorder);
            }
        }

        internal static Geometry BuildArcGeometry(double cx, double cy, double radius, double startFraction, double endFraction)
        {
            double s = Math.Clamp(startFraction, 0, 0.9999);
            double e = Math.Clamp(endFraction, 0, 0.9999);
            if (e <= s) return Geometry.Empty;

            double startAngle = s * 2.0 * Math.PI - Math.PI / 2.0;
            double endAngle = e * 2.0 * Math.PI - Math.PI / 2.0;

            Point pStart = new(cx + radius * Math.Cos(startAngle), cy + radius * Math.Sin(startAngle));
            Point pEnd = new(cx + radius * Math.Cos(endAngle), cy + radius * Math.Sin(endAngle));
            bool isLargeArc = (e - s) > 0.5;

            var figure = new PathFigure { StartPoint = pStart, IsClosed = false };
            figure.Segments.Add(new ArcSegment(pEnd, new Size(radius, radius), 0, isLargeArc, SweepDirection.Clockwise, true));
            var geo = new PathGeometry();
            geo.Figures.Add(figure);
            geo.Freeze();
            return geo;
        }

        private void OnTimerModeCountdownClick(object sender, RoutedEventArgs e)
        {
            _lastRenderedSecondKey = "";
            TimerService.Shared.ActiveMode = LingYuTimerMode.Countdown;
        }

        private void OnTimerModeStopwatchClick(object sender, RoutedEventArgs e)
        {
            _lastRenderedSecondKey = "";
            TimerService.Shared.ActiveMode = LingYuTimerMode.Stopwatch;
        }

        private void OnTimerOtherBadgeClick(object sender, RoutedEventArgs e)
        {
            _lastRenderedSecondKey = "";
            TimerService.Shared.ActiveMode = TimerService.Shared.ActiveMode == LingYuTimerMode.Countdown
                ? LingYuTimerMode.Stopwatch
                : LingYuTimerMode.Countdown;
        }

        private void OnTimerPrimaryClick(object sender, RoutedEventArgs e)
        {
            if (TimerService.Shared.ActiveMode == LingYuTimerMode.Stopwatch)
                TimerService.Shared.ToggleStopwatch();
            else
                TimerService.Shared.ToggleCountdown();
        }

        private void OnTimerSecondaryClick(object sender, RoutedEventArgs e)
        {
            if (TimerService.Shared.ActiveMode == LingYuTimerMode.Stopwatch)
                TimerService.Shared.RecordLap();
            else
                TimerService.Shared.ExtendCountdown(60);
        }

        private void OnTimerResetClick(object sender, RoutedEventArgs e)
        {
            if (TimerService.Shared.ActiveMode == LingYuTimerMode.Stopwatch)
                TimerService.Shared.ResetStopwatch();
            else
                TimerService.Shared.ResetCountdown();
        }

        private void OnTimerDismissClick(object sender, RoutedEventArgs e) => TimerService.Shared.DismissCompletedCountdown();
        private void OnTimerExtendClick(object sender, RoutedEventArgs e) => TimerService.Shared.ExtendCountdown(60);

        private void OnTimerApplyCustomClick(object sender, RoutedEventArgs e) => ApplyTimerCustomDuration();

        private void OnTimerCustomKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                ApplyTimerCustomDuration();
                e.Handled = true;
            }
        }

        private void ApplyTimerCustomDuration()
        {
            int.TryParse(TimerHourInput.Text?.Trim(), out int h);
            int.TryParse(TimerMinInput.Text?.Trim(), out int m);
            int.TryParse(TimerSecInput.Text?.Trim(), out int s);
            h = Math.Clamp(h, 0, 23);
            m = Math.Clamp(m, 0, 59);
            s = Math.Clamp(s, 0, 59);
            if (h == 0 && m == 0 && s == 0) return;
            Keyboard.ClearFocus();
            TimerService.Shared.SetCustomDuration(h, m, s, autoStart: false);
        }
    }
}
