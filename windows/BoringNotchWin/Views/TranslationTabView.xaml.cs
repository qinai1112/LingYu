using System;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using System.Windows.Threading;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class TranslationTabView : UserControl
    {
        private readonly DispatcherTimer _debounceTimer;
        private bool _showHistory;
        private bool _suppressTextChange;

        public event Action? RequestKeyboardActivation;
        public event Action<string>? OpenSettingsTabRequested;

        public TranslationTabView()
        {
            InitializeComponent();

            _debounceTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(550) };
            _debounceTimer.Tick += async (_, _) =>
            {
                _debounceTimer.Stop();
                await TranslationService.Shared.TranslateAsync(SourceTextBox.Text ?? "");
            };

            TranslationService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderState);
            SettingsService.Shared.SettingsChanged += () => Dispatcher.BeginInvoke(RenderState);

            Loaded += (_, _) => RenderState();
            Unloaded += (_, _) => _debounceTimer.Stop();
        }

        private void RenderState()
        {
            var svc = TranslationService.Shared;
            var s = SettingsService.Shared.Current;

            if ((svc.IsTranslating || svc.IsRecognizingOcr) && _showHistory)
            {
                _showHistory = false;
            }

            // Top bar badges
            DirectionLabel.Text = s.TranslationDirection switch
            {
                TranslationDirection.EnToZh => "英 → 中",
                TranslationDirection.ZhToEn => "中 → 英",
                _ => $"自动 ({svc.ResolvedPairLabel})"
            };

            bool isAi = s.TranslationEngine == TranslationEngine.CustomAI;
            EngineDot.Fill = new SolidColorBrush(isAi ? Color.FromRgb(192, 132, 252) : Color.FromRgb(34, 197, 94));
            EngineLabel.Text = isAi ? (string.IsNullOrWhiteSpace(s.TranslationAIModel) ? "自定义 AI" : s.TranslationAIModel) : "在线自动";

            HistoryToggleLabel.Text = _showHistory
                ? "返回翻译"
                : (svc.History.Count > 0 ? $"历史 {svc.History.Count}" : "历史");
            HistoryToggleIcon.Data = (Geometry)FindResource(_showHistory ? "IconUndo" : "IconClock");
            HistoryToggleBtn.Background = new SolidColorBrush(_showHistory ? Color.FromArgb(46, 56, 189, 248) : Color.FromArgb(20, 255, 255, 255));

            StatusLabel.Text = !_showHistory ? (svc.StatusMessage ?? "") : "";

            // Pane switching
            MainSplitPane.Visibility = _showHistory ? Visibility.Collapsed : Visibility.Visible;
            HistoryPane.Visibility = _showHistory ? Visibility.Visible : Visibility.Collapsed;
            ClearHistoryBtn.Visibility = _showHistory && svc.History.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            PasteBtn.Visibility = _showHistory ? Visibility.Collapsed : Visibility.Visible;
            ClearBtn.Visibility = !_showHistory && (!string.IsNullOrEmpty(svc.SourceText) || !string.IsNullOrEmpty(svc.TranslatedText))
                ? Visibility.Visible
                : Visibility.Collapsed;

            // Sync source box without fighting cursor
            if (!string.Equals(SourceTextBox.Text, svc.SourceText, StringComparison.Ordinal))
            {
                _suppressTextChange = true;
                SourceTextBox.Text = svc.SourceText;
                _suppressTextChange = false;
            }
            SourcePlaceholder.Visibility = string.IsNullOrEmpty(SourceTextBox.Text) && !svc.IsRecognizingOcr
                ? Visibility.Visible
                : Visibility.Collapsed;

            // Output pane states
            if (svc.IsRecognizingOcr || svc.IsTranslating)
            {
                BusyText.Text = svc.IsRecognizingOcr ? "正在离线识别图中文字…" : "翻译中…";
                BusyText.Visibility = Visibility.Visible;
                ErrorPanel.Visibility = Visibility.Collapsed;
                OutputPlaceholder.Visibility = Visibility.Collapsed;
                OutputScroll.Visibility = Visibility.Collapsed;
                OutputActionBar.Visibility = Visibility.Collapsed;
            }
            else if (!string.IsNullOrEmpty(svc.ErrorMessage))
            {
                ErrorText.Text = svc.ErrorMessage;
                ErrorPanel.Visibility = Visibility.Visible;
                BusyText.Visibility = Visibility.Collapsed;
                OutputPlaceholder.Visibility = Visibility.Collapsed;
                OutputScroll.Visibility = Visibility.Collapsed;
                OutputActionBar.Visibility = Visibility.Collapsed;
            }
            else if (string.IsNullOrEmpty(svc.TranslatedText))
            {
                OutputPlaceholder.Visibility = Visibility.Visible;
                BusyText.Visibility = Visibility.Collapsed;
                ErrorPanel.Visibility = Visibility.Collapsed;
                OutputScroll.Visibility = Visibility.Collapsed;
                OutputActionBar.Visibility = Visibility.Collapsed;
            }
            else
            {
                OutputTextBox.Text = svc.TranslatedText;
                OutputScroll.Visibility = Visibility.Visible;
                OutputActionBar.Visibility = Visibility.Visible;
                BusyText.Visibility = Visibility.Collapsed;
                ErrorPanel.Visibility = Visibility.Collapsed;
                OutputPlaceholder.Visibility = Visibility.Collapsed;

                SpeakIcon.Data = (Geometry)FindResource(svc.IsSpeaking ? "IconStop" : "IconVolume");
                SpeakIcon.Stroke = new SolidColorBrush(svc.IsSpeaking ? Color.FromRgb(56, 189, 248) : Color.FromArgb(232, 255, 255, 255));
            }

            if (_showHistory) RenderHistory();
        }

        private void RenderHistory()
        {
            var items = TranslationService.Shared.History;
            if (items.Count == 0)
            {
                HistoryEmptyHost.Visibility = Visibility.Visible;
                HistoryScroll.Visibility = Visibility.Collapsed;
                return;
            }

            HistoryEmptyHost.Visibility = Visibility.Collapsed;
            HistoryScroll.Visibility = Visibility.Visible;
            HistoryListPanel.Children.Clear();

            foreach (var entry in items)
            {
                var captured = entry;
                var card = new Border
                {
                    Margin = new Thickness(0, 0, 2, 5),
                    Padding = new Thickness(9, 6, 9, 6),
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                    BorderThickness = new Thickness(0.8),
                    Cursor = Cursors.Hand
                };

                var grid = new Grid();
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var stack = new StackPanel();
                var topRow = new StackPanel { Orientation = Orientation.Horizontal };
                topRow.Children.Add(new Border
                {
                    Background = new SolidColorBrush(Color.FromArgb(42, 56, 189, 248)),
                    CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(5, 0.5, 5, 0.5),
                    Margin = new Thickness(0, 0, 5, 0),
                    Child = new TextBlock
                    {
                        Text = entry.PairLabel,
                        FontSize = 9,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248))
                    }
                });
                topRow.Children.Add(new TextBlock
                {
                    Text = entry.SourceText.Replace("\r\n", " ").Replace("\n", " "),
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 11,
                    FontWeight = FontWeights.Medium,
                    Foreground = new SolidColorBrush(Color.FromArgb(236, 255, 255, 255)),
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    MaxWidth = 460
                });
                stack.Children.Add(topRow);
                stack.Children.Add(new TextBlock
                {
                    Text = entry.TranslatedText.Replace("\r\n", " ").Replace("\n", " "),
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    Margin = new Thickness(0, 2, 0, 0),
                    MaxWidth = 520
                });
                Grid.SetColumn(stack, 0);
                grid.Children.Add(stack);

                var btns = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                var copyBtn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 22,
                    Height = 22,
                    Background = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255)),
                    ToolTip = "复制译文",
                    Content = new Path
                    {
                        Data = (Geometry)FindResource("IconCopy"),
                        Stroke = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255)),
                        StrokeThickness = 1.8,
                        Stretch = Stretch.Uniform,
                        Width = 10,
                        Height = 10
                    }
                };
                copyBtn.Click += (_, ev) =>
                {
                    ev.Handled = true;
                    try { Clipboard.SetText(captured.TranslatedText); } catch { }
                };
                btns.Children.Add(copyBtn);

                var delBtn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 22,
                    Height = 22,
                    Margin = new Thickness(4, 0, 0, 0),
                    Background = new SolidColorBrush(Color.FromArgb(14, 255, 255, 255)),
                    ToolTip = "删除此条历史",
                    Content = new Path
                    {
                        Data = (Geometry)FindResource("IconClose"),
                        Stroke = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                        StrokeThickness = 2,
                        Stretch = Stretch.Uniform,
                        Width = 8.5,
                        Height = 8.5
                    }
                };
                delBtn.Click += (_, ev) =>
                {
                    ev.Handled = true;
                    TranslationService.Shared.DeleteHistoryItem(captured.Id);
                };
                btns.Children.Add(delBtn);

                Grid.SetColumn(btns, 1);
                grid.Children.Add(btns);
                card.Child = grid;

                card.MouseLeftButtonUp += (_, _) =>
                {
                    TranslationService.Shared.ApplyHistoryItem(captured);
                    _showHistory = false;
                    RenderState();
                };

                HistoryListPanel.Children.Add(card);
            }
        }

        private void OnSourceMouseDown(object sender, MouseButtonEventArgs e)
        {
            RequestKeyboardActivation?.Invoke();
            if (!SourceTextBox.IsKeyboardFocused)
            {
                SourceTextBox.Focus();
                Keyboard.Focus(SourceTextBox);
            }
        }

        private void OnSourceFocus(object sender, KeyboardFocusChangedEventArgs e) => RequestKeyboardActivation?.Invoke();

        private void OnSourceTextChanged(object sender, TextChangedEventArgs e)
        {
            if (_suppressTextChange) return;
            SourcePlaceholder.Visibility = string.IsNullOrEmpty(SourceTextBox.Text) ? Visibility.Visible : Visibility.Collapsed;
            TranslationService.Shared.SourceText = SourceTextBox.Text ?? "";
            _debounceTimer.Stop();
            if (string.IsNullOrWhiteSpace(SourceTextBox.Text))
            {
                TranslationService.Shared.ClearAll();
            }
            else
            {
                _debounceTimer.Start();
            }
        }

        private async void OnSourceKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter && Keyboard.Modifiers.HasFlag(ModifierKeys.Control))
            {
                e.Handled = true;
                _debounceTimer.Stop();
                await TranslationService.Shared.TranslateAsync(SourceTextBox.Text ?? "");
            }
        }

        private void OnCycleDirectionClick(object sender, RoutedEventArgs e) => TranslationService.Shared.CycleDirection();
        private void OnOpenTranslationSettingsClick(object sender, RoutedEventArgs e) => OpenSettingsTabRequested?.Invoke("Translation");

        private void OnToggleHistoryClick(object sender, RoutedEventArgs e)
        {
            _showHistory = !_showHistory;
            RenderState();
        }

        private async void OnPasteAndTranslateClick(object sender, RoutedEventArgs e)
        {
            try
            {
                if (!Clipboard.ContainsText()) return;
                string txt = Clipboard.GetText()?.Trim() ?? "";
                if (string.IsNullOrEmpty(txt)) return;
                _showHistory = false;
                await TranslationService.Shared.TranslateAsync(txt);
            }
            catch { }
        }

        private void OnClearAllClick(object sender, RoutedEventArgs e) => TranslationService.Shared.ClearAll();
        private void OnClearHistoryClick(object sender, RoutedEventArgs e) => TranslationService.Shared.ClearHistory();
        private async void OnSpeakClick(object sender, RoutedEventArgs e) => await TranslationService.Shared.ToggleSpeakAsync();

        private async void OnCopyOutputClick(object sender, RoutedEventArgs e)
        {
            string text = TranslationService.Shared.TranslatedText;
            if (string.IsNullOrEmpty(text)) return;
            try
            {
                Clipboard.SetText(text);
                CopyOutIcon.Data = (Geometry)FindResource("IconCheck");
                CopyOutIcon.Stroke = new SolidColorBrush(Color.FromRgb(34, 197, 94));
                await Task.Delay(950);
                CopyOutIcon.Data = (Geometry)FindResource("IconCopy");
                CopyOutIcon.Stroke = new SolidColorBrush(Color.FromArgb(232, 255, 255, 255));
            }
            catch { }
        }
    }
}
