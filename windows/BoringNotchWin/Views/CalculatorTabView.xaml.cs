using System;
using System.Globalization;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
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

        public CalculatorTabView()
        {
            InitializeComponent();
            _initialized = true;
            BuildUnitCategories();
            SwitchSubMode(0);
            UpdateBaseConversion();
            RenderCalcHistory();
        }

        private void SwitchSubMode(int mode)
        {
            _activeMode = mode;
            ExprPanel.Visibility = mode == 0 ? Visibility.Visible : Visibility.Collapsed;
            UnitPanel.Visibility = mode == 1 ? Visibility.Visible : Visibility.Collapsed;
            BasePanel.Visibility = mode == 2 ? Visibility.Visible : Visibility.Collapsed;
            WordPanel.Visibility = mode == 3 ? Visibility.Visible : Visibility.Collapsed;

            Button[] btns = { ModeExprBtn, ModeUnitBtn, ModeBaseBtn, ModeWordBtn };
            for (int i = 0; i < btns.Length; i++)
            {
                bool active = i == mode;
                btns[i].Background = new SolidColorBrush(active ? Color.FromArgb(44, 255, 255, 255) : Colors.Transparent);
                btns[i].Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147));
                btns[i].FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
            }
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
    }
}
