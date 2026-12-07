using System;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class ClipboardTabView : UserControl
    {
        public event Action? RequestKeyboardActivation;
        private bool _initialized;

        public ClipboardTabView()
        {
            InitializeComponent();
            _initialized = true;
            ClipboardService.Shared.EntriesChanged += () => Dispatcher.BeginInvoke(RenderEntries);
            Loaded += (_, _) => RenderEntries();
        }

        private void RenderEntries()
        {
            if (!_initialized || SearchBox == null || SearchPlaceholder == null) return;
            string query = SearchBox.Text?.Trim() ?? "";
            SearchPlaceholder.Visibility = string.IsNullOrEmpty(query) ? Visibility.Visible : Visibility.Collapsed;

            var list = ClipboardService.Shared.Entries.AsEnumerable();
            if (!string.IsNullOrEmpty(query))
            {
                list = list.Where(e => !e.IsImage && e.Text.Contains(query, StringComparison.OrdinalIgnoreCase));
            }
            var filtered = list.ToList();

            if (filtered.Count == 0)
            {
                EmptyText.Visibility = Visibility.Visible;
                EntriesScroll.Visibility = Visibility.Collapsed;
                return;
            }

            EmptyText.Visibility = Visibility.Collapsed;
            EntriesScroll.Visibility = Visibility.Visible;
            EntriesPanel.Children.Clear();

            var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();

            foreach (var entry in filtered)
            {
                var card = new Border
                {
                    Margin = new Thickness(0, 0, 4, 4),
                    Padding = new Thickness(8, 5, 8, 5),
                    CornerRadius = new CornerRadius(9),
                    Background = new SolidColorBrush(entry.IsPinned ? Color.FromArgb(30, 245, 158, 11) : Color.FromArgb(18, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(entry.IsPinned ? Color.FromArgb(75, 245, 158, 11) : Color.FromArgb(24, 255, 255, 255)),
                    BorderThickness = new Thickness(1),
                    Cursor = Cursors.Hand
                };

                var grid = new Grid();
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var leftPanel = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                if (entry.IsImage && entry.Thumbnail != null)
                {
                    leftPanel.Children.Add(new Image
                    {
                        Source = entry.Thumbnail,
                        Width = 34,
                        Height = 24,
                        Stretch = Stretch.UniformToFill,
                        Margin = new Thickness(0, 0, 8, 0)
                    });
                }

                var textStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
                textStack.Children.Add(new TextBlock
                {
                    Text = entry.PreviewTitle,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 11,
                    Foreground = new SolidColorBrush(Color.FromArgb(240, 255, 255, 255)),
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    MaxWidth = 390
                });
                textStack.Children.Add(new TextBlock
                {
                    Text = $"{entry.TimeLabel} · {entry.MetaLabel}" + (entry.IsPinned ? " · 已置顶" : ""),
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 9.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(135, 255, 255, 255))
                });
                leftPanel.Children.Add(textStack);
                Grid.SetColumn(leftPanel, 0);
                grid.Children.Add(leftPanel);

                var actions = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

                if (!entry.IsImage)
                {
                    var qrBtn = new Button
                    {
                        Content = "码",
                        Style = (Style)FindResource("NotchPillButton"),
                        Padding = new Thickness(6, 2, 6, 2),
                        FontSize = 9.5,
                        Margin = new Thickness(3, 0, 0, 0),
                        ToolTip = "生成二维码弹窗"
                    };
                    string textForQr = entry.Text;
                    qrBtn.Click += (_, ev) =>
                    {
                        ev.Handled = true;
                        var popup = new QrPopupWindow("剪贴板二维码", textForQr, textForQr.Length > 80 ? textForQr.Substring(0, 80) + "…" : textForQr);
                        popup.Show();
                    };
                    actions.Children.Add(qrBtn);

                    if (peer != null)
                    {
                        var sendBtn = new Button
                        {
                            Content = $"发{peer.PlatformBadge}",
                            Style = (Style)FindResource("NotchPillButton"),
                            Padding = new Thickness(6, 2, 6, 2),
                            FontSize = 9.5,
                            Margin = new Thickness(3, 0, 0, 0),
                            Background = new SolidColorBrush(Color.FromArgb(42, 56, 189, 248)),
                            ToolTip = $"直接发送这段文字给 {peer.DeviceName}"
                        };
                        string textToSend = entry.Text;
                        var targetPeer = peer;
                        sendBtn.Click += async (_, ev) =>
                        {
                            ev.Handled = true;
                            var (_, msg) = await LanTransferService.Shared.SendTextToPeerAsync(targetPeer, textToSend);
                            StatusText.Text = msg;
                        };
                        actions.Children.Add(sendBtn);
                    }
                }

                var pinBtn = new Button
                {
                    Content = entry.IsPinned ? "★" : "☆",
                    Style = (Style)FindResource("NotchPillButton"),
                    Padding = new Thickness(6, 2, 6, 2),
                    FontSize = 10,
                    Margin = new Thickness(3, 0, 0, 0),
                    Foreground = new SolidColorBrush(entry.IsPinned ? Color.FromRgb(251, 191, 36) : Color.FromArgb(180, 255, 255, 255)),
                    ToolTip = entry.IsPinned ? "取消置顶" : "置顶收藏"
                };
                string pinId = entry.Id;
                pinBtn.Click += (_, ev) =>
                {
                    ev.Handled = true;
                    ClipboardService.Shared.TogglePin(pinId);
                };
                actions.Children.Add(pinBtn);

                var delBtn = new Button
                {
                    Content = "×",
                    Style = (Style)FindResource("NotchPillButton"),
                    Padding = new Thickness(6, 2, 6, 2),
                    FontSize = 10,
                    Margin = new Thickness(3, 0, 0, 0),
                    ToolTip = "删除记录"
                };
                string delId = entry.Id;
                delBtn.Click += (_, ev) =>
                {
                    ev.Handled = true;
                    ClipboardService.Shared.Remove(delId);
                };
                actions.Children.Add(delBtn);

                Grid.SetColumn(actions, 1);
                grid.Children.Add(actions);

                card.Child = grid;
                var capturedEntry = entry;
                card.MouseLeftButtonUp += (_, _) =>
                {
                    ClipboardService.Shared.CopyBackToClipboard(capturedEntry);
                    StatusText.Text = "✓ 已复制回剪贴板";
                };

                EntriesPanel.Children.Add(card);
            }
        }

        private void OnSearchFocus(object sender, KeyboardFocusChangedEventArgs e) => RequestKeyboardActivation?.Invoke();
        private void OnSearchTextChanged(object sender, TextChangedEventArgs e) => RenderEntries();
        private void OnClearUnpinnedClick(object sender, RoutedEventArgs e) => ClipboardService.Shared.ClearUnpinned();
    }
}
