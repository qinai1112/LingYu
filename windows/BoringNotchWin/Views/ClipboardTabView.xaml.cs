using System;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using BoringNotchWin.Models;
using BoringNotchWin.Services;

namespace BoringNotchWin.Views
{
    public partial class ClipboardTabView : UserControl
    {
        private enum FilterMode { All, Pinned, Images }

        public event Action? RequestKeyboardActivation;
        private bool _initialized;
        private FilterMode _filter = FilterMode.All;
        private string? _copiedEntryId;

        public ClipboardTabView()
        {
            InitializeComponent();
            _initialized = true;
            ClipboardService.Shared.EntriesChanged += () => Dispatcher.BeginInvoke(RenderEntries);
            LanTransferService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderEntries);
            Loaded += (_, _) =>
            {
                UpdateFilterButtons();
                RenderEntries();
            };
        }

        private void UpdateFilterButtons()
        {
            SetFilterBtnStyle(FilterAllBtn, _filter == FilterMode.All);
            SetFilterBtnStyle(FilterPinnedBtn, _filter == FilterMode.Pinned);
            SetFilterBtnStyle(FilterImagesBtn, _filter == FilterMode.Images);
        }

        private static void SetFilterBtnStyle(Button btn, bool active)
        {
            btn.Background = new SolidColorBrush(active ? Color.FromArgb(44, 255, 255, 255) : Colors.Transparent);
            btn.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147));
            btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
        }

        private void RenderEntries()
        {
            if (!_initialized || SearchBox == null || SearchPlaceholder == null) return;
            string query = SearchBox.Text?.Trim() ?? "";
            SearchPlaceholder.Visibility = string.IsNullOrEmpty(query) ? Visibility.Visible : Visibility.Collapsed;

            var all = ClipboardService.Shared.Entries;
            ClearUnpinnedBtn.Visibility = all.Any(e => !e.IsPinned) ? Visibility.Visible : Visibility.Collapsed;

            var list = all.AsEnumerable();
            if (_filter == FilterMode.Pinned)
                list = list.Where(e => e.IsPinned);
            else if (_filter == FilterMode.Images)
                list = list.Where(e => e.IsImage);

            if (!string.IsNullOrEmpty(query))
            {
                list = list.Where(e => !e.IsImage && e.Text.Contains(query, StringComparison.OrdinalIgnoreCase));
            }
            var filtered = list.ToList();

            CountLabel.Text = filtered.Count > 0 ? $"{filtered.Count} 条" : "";

            if (filtered.Count == 0)
            {
                EmptyStateHost.Visibility = Visibility.Visible;
                EntriesScroll.Visibility = Visibility.Collapsed;
                EmptyTitleText.Text = _filter switch
                {
                    FilterMode.Pinned => "还没有收藏的常用条目",
                    FilterMode.Images => "还没有复制过图片",
                    _ => "剪贴板历史还是空的"
                };
                EmptyIcon.Data = (Geometry)FindResource(_filter switch
                {
                    FilterMode.Pinned => "IconStar",
                    FilterMode.Images => "IconImage",
                    _ => "IconClipboard"
                });
                return;
            }

            EmptyStateHost.Visibility = Visibility.Collapsed;
            EntriesScroll.Visibility = Visibility.Visible;
            EntriesPanel.Children.Clear();

            var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();

            foreach (var entry in filtered)
            {
                EntriesPanel.Children.Add(BuildMacCard(entry, peer));
            }
        }

        private Border BuildMacCard(ClipboardEntry entry, DiscoveredPeer? peer)
        {
            bool isCopied = string.Equals(_copiedEntryId, entry.Id, StringComparison.Ordinal);
            bool isLink = !entry.IsImage &&
                          (entry.Text.StartsWith("http://", StringComparison.OrdinalIgnoreCase) ||
                           entry.Text.StartsWith("https://", StringComparison.OrdinalIgnoreCase));

            var defaultBorder = isCopied
                ? Color.FromArgb(215, 34, 197, 94)
                : (entry.IsPinned ? Color.FromArgb(115, 250, 204, 21) : Color.FromArgb(30, 255, 255, 255));

            var card = new Border
            {
                Width = 166,
                Height = 104,
                Margin = new Thickness(0, 0, 9, 0),
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(defaultBorder),
                BorderThickness = new Thickness(isCopied ? 1.35 : 1),
                ClipToBounds = true,
                Cursor = Cursors.Hand
            };

            var root = new Grid();

            if (entry.IsImage && entry.Thumbnail != null)
            {
                // Full-bleed rounded image card (1:1 Mac ClipboardCardView imageContent)
                root.Children.Add(new Image
                {
                    Source = entry.Thumbnail,
                    Stretch = Stretch.UniformToFill
                });

                var topOverlay = new Grid { VerticalAlignment = VerticalAlignment.Top, Margin = new Thickness(6) };
                if (entry.ImageWidth > 0 && entry.ImageHeight > 0)
                {
                    topOverlay.Children.Add(new Border
                    {
                        HorizontalAlignment = HorizontalAlignment.Left,
                        Background = new SolidColorBrush(Color.FromArgb(165, 0, 0, 0)),
                        CornerRadius = new CornerRadius(7),
                        Padding = new Thickness(5, 1.5, 5, 1.5),
                        Child = new TextBlock
                        {
                            Text = $"{entry.ImageWidth}×{entry.ImageHeight}",
                            FontSize = 9,
                            Foreground = Brushes.White,
                            FontFamily = new FontFamily("Consolas")
                        }
                    });
                }
                if (entry.IsPinned)
                {
                    topOverlay.Children.Add(new Border
                    {
                        HorizontalAlignment = HorizontalAlignment.Right,
                        Width = 18,
                        Height = 18,
                        CornerRadius = new CornerRadius(9),
                        Background = new SolidColorBrush(Color.FromArgb(165, 0, 0, 0)),
                        Child = new Path
                        {
                            Data = (Geometry)FindResource("IconStar"),
                            Fill = new SolidColorBrush(Color.FromRgb(250, 204, 21)),
                            Stretch = Stretch.Uniform,
                            Width = 9,
                            Height = 9,
                            HorizontalAlignment = HorizontalAlignment.Center,
                            VerticalAlignment = VerticalAlignment.Center
                        }
                    });
                }
                root.Children.Add(topOverlay);
            }
            else
            {
                // Clean text / link card (1:1 Mac ClipboardCardView textContent)
                var textLayout = new Grid { Margin = new Thickness(9, 8, 9, 8) };
                textLayout.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
                textLayout.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

                var metaRow = new Grid { Margin = new Thickness(0, 0, 0, 5) };
                var leftMeta = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                leftMeta.Children.Add(new Path
                {
                    Data = (Geometry)FindResource(isLink ? "IconLink" : "IconText"),
                    Stroke = new SolidColorBrush(isLink ? Color.FromRgb(56, 189, 248) : Color.FromArgb(170, 255, 255, 255)),
                    StrokeThickness = 1.8,
                    Stretch = Stretch.Uniform,
                    Width = 10,
                    Height = 10,
                    Margin = new Thickness(0, 0, 4, 0),
                    VerticalAlignment = VerticalAlignment.Center
                });
                leftMeta.Children.Add(new TextBlock
                {
                    Text = entry.TimeLabel,
                    FontSize = 9.5,
                    FontFamily = new FontFamily("Consolas"),
                    Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                    VerticalAlignment = VerticalAlignment.Center
                });
                metaRow.Children.Add(leftMeta);

                if (entry.IsPinned)
                {
                    metaRow.Children.Add(new Path
                    {
                        Data = (Geometry)FindResource("IconStar"),
                        Fill = new SolidColorBrush(Color.FromRgb(250, 204, 21)),
                        Stretch = Stretch.Uniform,
                        Width = 9.5,
                        Height = 9.5,
                        HorizontalAlignment = HorizontalAlignment.Right,
                        VerticalAlignment = VerticalAlignment.Center
                    });
                }
                Grid.SetRow(metaRow, 0);
                textLayout.Children.Add(metaRow);

                var bodyText = new TextBlock
                {
                    Text = entry.Text.Trim(),
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 11.2,
                    Foreground = new SolidColorBrush(Color.FromArgb(236, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    LineHeight = 15.5,
                    MaxHeight = 48
                };
                Grid.SetRow(bodyText, 1);
                textLayout.Children.Add(bodyText);
                root.Children.Add(textLayout);
            }

            // Copied Green Pill Feedback (matches Mac ClipboardCardView)
            if (isCopied)
            {
                var badge = new Border
                {
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                    Background = new SolidColorBrush(Color.FromArgb(228, 34, 197, 94)),
                    CornerRadius = new CornerRadius(10),
                    Padding = new Thickness(9, 4, 9, 4)
                };
                var sp = new StackPanel { Orientation = Orientation.Horizontal };
                sp.Children.Add(new Path
                {
                    Data = (Geometry)FindResource("IconCheck"),
                    Stroke = Brushes.White,
                    StrokeThickness = 2.4,
                    Stretch = Stretch.Uniform,
                    Width = 10,
                    Height = 10,
                    Margin = new Thickness(0, 0, 4, 0),
                    VerticalAlignment = VerticalAlignment.Center
                });
                sp.Children.Add(new TextBlock
                {
                    Text = "已复制",
                    Foreground = Brushes.White,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    VerticalAlignment = VerticalAlignment.Center
                });
                badge.Child = sp;
                root.Children.Add(badge);
            }

            // Floating Dark Bottom-Right Quick Action Capsule (shown on hover, 1:1 Mac!)
            var actionCapsule = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(5),
                Padding = new Thickness(4, 2, 4, 2),
                CornerRadius = new CornerRadius(9),
                Background = new SolidColorBrush(Color.FromArgb(215, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(52, 255, 255, 255)),
                BorderThickness = new Thickness(0.7),
                Visibility = Visibility.Collapsed
            };

            var actRow = new StackPanel { Orientation = Orientation.Horizontal };

            // Star / Pin
            string pinId = entry.Id;
            actRow.Children.Add(MakeCardIconButton(
                "IconStar",
                entry.IsPinned ? Color.FromRgb(250, 204, 21) : Colors.White,
                filled: entry.IsPinned,
                tooltip: entry.IsPinned ? "取消收藏" : "置顶收藏",
                onClick: () => ClipboardService.Shared.TogglePin(pinId)));

            if (!entry.IsImage)
            {
                // QR Code
                string textForQr = entry.Text;
                actRow.Children.Add(MakeCardIconButton(
                    "IconQr",
                    Color.FromRgb(56, 189, 248),
                    filled: false,
                    tooltip: "生成二维码",
                    onClick: () =>
                    {
                        var popup = new QrPopupWindow("剪贴板二维码", textForQr,
                            textForQr.Length > 80 ? textForQr.Substring(0, 80) + "…" : textForQr);
                        popup.Show();
                    }));

                // Send to discovered Mac/Win peer
                if (peer != null)
                {
                    string textToSend = entry.Text;
                    var targetPeer = peer;
                    actRow.Children.Add(MakeCardIconButton(
                        "IconSend",
                        Color.FromRgb(125, 211, 252),
                        filled: false,
                        tooltip: $"直传文字到 {targetPeer.DeviceName}",
                        onClick: async () =>
                        {
                            var (_, msg) = await LanTransferService.Shared.SendTextToPeerAsync(targetPeer, textToSend);
                            StatusText.Text = msg;
                        }));
                }
            }

            // Delete
            string delId = entry.Id;
            actRow.Children.Add(MakeCardIconButton(
                "IconClose",
                Color.FromArgb(220, 255, 255, 255),
                filled: false,
                tooltip: "删除记录",
                onClick: () => ClipboardService.Shared.Remove(delId)));

            actionCapsule.Child = actRow;
            root.Children.Add(actionCapsule);

            card.Child = root;

            card.MouseEnter += (_, _) =>
            {
                if (!isCopied)
                {
                    card.Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255));
                    card.BorderBrush = new SolidColorBrush(entry.IsPinned ? Color.FromArgb(165, 250, 204, 21) : Color.FromArgb(88, 255, 255, 255));
                    actionCapsule.Visibility = Visibility.Visible;
                }
            };
            card.MouseLeave += (_, _) =>
            {
                card.Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255));
                card.BorderBrush = new SolidColorBrush(defaultBorder);
                actionCapsule.Visibility = Visibility.Collapsed;
            };

            var capturedEntry = entry;
            card.MouseLeftButtonUp += async (_, _) =>
            {
                ClipboardService.Shared.CopyBackToClipboard(capturedEntry);
                _copiedEntryId = capturedEntry.Id;
                StatusText.Text = "";
                RenderEntries();
                await Task.Delay(900);
                if (_copiedEntryId == capturedEntry.Id)
                {
                    _copiedEntryId = null;
                    RenderEntries();
                }
            };

            return card;
        }

        private Button MakeCardIconButton(string iconKey, Color tint, bool filled, string tooltip, Action onClick)
        {
            var path = new Path
            {
                Data = (Geometry)FindResource(iconKey),
                Stretch = Stretch.Uniform,
                Width = 10,
                Height = 10
            };
            if (filled)
                path.Fill = new SolidColorBrush(tint);
            else
            {
                path.Stroke = new SolidColorBrush(tint);
                path.StrokeThickness = 1.9;
            }

            var btn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 20,
                Height = 18,
                Background = Brushes.Transparent,
                Margin = new Thickness(1, 0, 1, 0),
                ToolTip = tooltip,
                Content = path
            };
            btn.Click += (_, ev) =>
            {
                ev.Handled = true;
                onClick();
            };
            return btn;
        }

        private void OnFilterAllClick(object sender, RoutedEventArgs e)
        {
            _filter = FilterMode.All;
            UpdateFilterButtons();
            RenderEntries();
        }

        private void OnFilterPinnedClick(object sender, RoutedEventArgs e)
        {
            _filter = FilterMode.Pinned;
            UpdateFilterButtons();
            RenderEntries();
        }

        private void OnFilterImagesClick(object sender, RoutedEventArgs e)
        {
            _filter = FilterMode.Images;
            UpdateFilterButtons();
            RenderEntries();
        }

        private void OnCurrentQrClick(object sender, RoutedEventArgs e)
        {
            try
            {
                if (!Clipboard.ContainsText())
                {
                    StatusText.Text = "剪贴板当前没有文字";
                    return;
                }
                string txt = Clipboard.GetText()?.Trim() ?? "";
                if (string.IsNullOrEmpty(txt)) return;
                var popup = new QrPopupWindow("剪贴板二维码", txt, txt.Length > 80 ? txt.Substring(0, 80) + "…" : txt);
                popup.Show();
            }
            catch { }
        }

        private void OnSearchFocus(object sender, KeyboardFocusChangedEventArgs e) => RequestKeyboardActivation?.Invoke();
        private void OnSearchTextChanged(object sender, TextChangedEventArgs e) => RenderEntries();
        private void OnClearUnpinnedClick(object sender, RoutedEventArgs e) => ClipboardService.Shared.ClearUnpinned();
    }
}
