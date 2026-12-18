using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;

namespace BoringNotchWin.Views
{
    public partial class ShelfTabView : UserControl
    {
        private Point _dragStartPoint;
        private string? _dragCandidatePath;
        private CancellationTokenSource? _searchCts;
        private string _searchCategory = "all";
        private readonly HashSet<string> _selectedIds = new(StringComparer.OrdinalIgnoreCase);

        public event Action? SwitchToTransferRequested;
        public event Action? SwitchToArchiveRequested;
        public event Action? SwitchToSmartRequested;
        public event Action? RequestKeyboardActivation;

        public ShelfTabView()
        {
            InitializeComponent();
            ShelfService.Shared.ItemsChanged += () => Dispatcher.BeginInvoke(RenderItems);
            LanTransferService.Shared.StateChanged += () => Dispatcher.BeginInvoke(UpdatePeerButton);
            Loaded += (_, _) =>
            {
                RenderItems();
                UpdatePeerButton();
            };
        }

        private void RenderItems()
        {
            var items = ShelfService.Shared.Items;
            _selectedIds.RemoveWhere(id => !items.Any(x => string.Equals(x.Id, id, StringComparison.OrdinalIgnoreCase)));
            bool inSearch = !string.IsNullOrWhiteSpace(FastSearchBox?.Text);
            bool allSelected = items.Count > 0 && _selectedIds.Count == items.Count;
            SelectAllBtn.Visibility = !inSearch && items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            SelectAllBtnText.Text = allSelected ? "取消全选" : "全选";
            ClearBtn.Visibility = !inSearch && items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            PackArchiveBtn.Visibility = !inSearch && items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            SmartProcessBtn.Visibility = !inSearch && items.Any(i => !i.IsDirectory) ? Visibility.Visible : Visibility.Collapsed;
            CountText.Visibility = inSearch ? Visibility.Collapsed : Visibility.Visible;
            CountText.Text = items.Count > 0
                ? (_selectedIds.Count > 0 ? $"已选 {_selectedIds.Count}/{items.Count}" : $"暂存 {items.Count} 项")
                : "暂存架";

            if (inSearch)
            {
                EmptyPlaceholder.Visibility = Visibility.Collapsed;
                ItemsScroll.Visibility = Visibility.Collapsed;
                SearchResultsHost.Visibility = Visibility.Visible;
                UpdatePeerButton();
                return;
            }

            SearchResultsHost.Visibility = Visibility.Collapsed;
            if (items.Count == 0)
            {
                EmptyPlaceholder.Visibility = Visibility.Visible;
                ItemsScroll.Visibility = Visibility.Collapsed;
                UpdatePeerButton();
                return;
            }

            EmptyPlaceholder.Visibility = Visibility.Collapsed;
            ItemsScroll.Visibility = Visibility.Visible;
            ItemsPanel.Children.Clear();

            foreach (var item in items)
            {
                ItemsPanel.Children.Add(BuildFileCard(item));
            }
            UpdatePeerButton();
        }

        public void ActivateSearchFocus()
        {
            Dispatcher.BeginInvoke(() =>
            {
                RequestKeyboardActivation?.Invoke();
                FastSearchBox.Focus();
                Keyboard.Focus(FastSearchBox);
                FastSearchBox.SelectAll();
            });
        }

        private void UpdatePeerButton()
        {
            var items = ShelfService.Shared.Items;
            var fileCount = items.Count(i => !i.IsDirectory);
            var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();

            if (fileCount > 0 && peer != null)
            {
                SendPeerIcon.Data = (Geometry)FindResource("IconBolt");
                SendPeerText.Text = $"直传 {peer.DeviceName}";
                SendPeerBtn.Visibility = Visibility.Visible;
            }
            else if (fileCount > 0)
            {
                SendPeerIcon.Data = (Geometry)FindResource("IconWifi");
                SendPeerText.Text = "发到快传";
                SendPeerBtn.Visibility = Visibility.Visible;
            }
            else
            {
                SendPeerBtn.Visibility = Visibility.Collapsed;
            }
        }

        private static (double W, double H) GetShelfCardSize() => (SettingsService.Shared.Current.NotchExpandedSize ?? "standard").ToLowerInvariant() switch
        {
            "large" => (142, 124),
            "extralarge" => (172, 154),
            _ => (112, 96)
        };

        public void RefreshResponsiveLayout()
        {
            RenderItems();
        }

        private Border BuildFileCard(ShelfFileItem item)
        {
            bool isSelected = _selectedIds.Contains(item.Id);
            var (cw, ch) = GetShelfCardSize();
            var card = new Border
            {
                Width = cw,
                Height = ch,
                Margin = new Thickness(0, 0, 8, 0),
                CornerRadius = new CornerRadius(11),
                Background = new SolidColorBrush(isSelected ? Color.FromArgb(42, 56, 189, 248) : Color.FromArgb(18, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(isSelected ? Color.FromArgb(165, 56, 189, 248) : Color.FromArgb(30, 255, 255, 255)),
                BorderThickness = new Thickness(isSelected ? 1.3 : 1),
                Padding = new Thickness(7, 6, 7, 6),
                Cursor = Cursors.Hand,
                ToolTip = $"{item.FilePath}\n单击选中 · 按住拖动可拖出到其他应用 · 双击在资源管理器中定位"
            };

            card.MouseEnter += (_, _) =>
            {
                if (!_selectedIds.Contains(item.Id))
                {
                    card.Background = new SolidColorBrush(Color.FromArgb(28, 255, 255, 255));
                    card.BorderBrush = new SolidColorBrush(Color.FromArgb(72, 255, 255, 255));
                }
            };
            card.MouseLeave += (_, _) =>
            {
                if (!_selectedIds.Contains(item.Id))
                {
                    card.Background = new SolidColorBrush(Color.FromArgb(18, 255, 255, 255));
                    card.BorderBrush = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255));
                }
            };

            var grid = new Grid();
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            var topGrid = new Grid();
            if (item.Icon != null)
            {
                topGrid.Children.Add(new Image
                {
                    Source = item.Icon,
                    Width = 30,
                    Height = 30,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            else
            {
                topGrid.Children.Add(new Path
                {
                    Data = (Geometry)FindResource(item.IsDirectory ? "IconFolder" : "IconFile"),
                    Stroke = new SolidColorBrush(item.IsDirectory ? Color.FromRgb(56, 189, 248) : Color.FromArgb(200, 255, 255, 255)),
                    StrokeThickness = 1.7,
                    Stretch = Stretch.Uniform,
                    Width = 24,
                    Height = 24,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                });
            }

            var removeBtn = new Button
            {
                Width = 17,
                Height = 17,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Background = new SolidColorBrush(Color.FromArgb(140, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(55, 255, 255, 255)),
                Style = (Style)FindResource("NotchCircleButton"),
                ToolTip = "移出暂存架",
                Content = new Path
                {
                    Data = (Geometry)FindResource("IconClose"),
                    Stroke = Brushes.White,
                    StrokeThickness = 2.2,
                    Stretch = Stretch.Uniform,
                    Width = 7.5,
                    Height = 7.5
                }
            };
            string id = item.Id;
            removeBtn.Click += (_, ev) =>
            {
                ev.Handled = true;
                ShelfService.Shared.Remove(id);
            };
            topGrid.Children.Add(removeBtn);

            Grid.SetRow(topGrid, 0);
            grid.Children.Add(topGrid);

            var nameBlock = new TextBlock
            {
                Text = item.FileName,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 10.5,
                Foreground = new SolidColorBrush(Color.FromArgb(240, 255, 255, 255)),
                TextTrimming = TextTrimming.CharacterEllipsis,
                TextAlignment = TextAlignment.Center,
                Margin = new Thickness(0, 3, 0, 1)
            };
            Grid.SetRow(nameBlock, 1);
            grid.Children.Add(nameBlock);

            var sizeBlock = new TextBlock
            {
                Text = item.FormattedSize,
                FontFamily = new FontFamily("Consolas"),
                FontSize = 9,
                Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                TextAlignment = TextAlignment.Center
            };
            Grid.SetRow(sizeBlock, 2);
            grid.Children.Add(sizeBlock);

            card.Child = grid;

            string filePath = item.FilePath;
            card.MouseLeftButtonDown += (_, ev) =>
            {
                if (ev.ClickCount == 2)
                {
                    ShelfService.RevealInExplorer(filePath);
                    return;
                }
                _dragStartPoint = ev.GetPosition(this);
                _dragCandidatePath = filePath;
            };

            card.MouseLeftButtonUp += (_, _) =>
            {
                if (_dragCandidatePath == filePath)
                {
                    _dragCandidatePath = null;
                    if (!_selectedIds.Add(id)) _selectedIds.Remove(id);
                    RenderItems();
                }
            };

            card.MouseMove += (_, ev) =>
            {
                if (ev.LeftButton == MouseButtonState.Pressed && _dragCandidatePath == filePath)
                {
                    var pos = ev.GetPosition(this);
                    if (Math.Abs(pos.X - _dragStartPoint.X) > 6 || Math.Abs(pos.Y - _dragStartPoint.Y) > 6)
                    {
                        _dragCandidatePath = null;
                        var dragPaths = _selectedIds.Contains(id) && _selectedIds.Count > 1
                            ? ShelfService.Shared.Items.Where(x => _selectedIds.Contains(x.Id)).Select(x => x.FilePath).ToArray()
                            : new[] { filePath };
                        var data = new DataObject(DataFormats.FileDrop, dragPaths);
                        var effect = DragDrop.DoDragDrop(card, data, DragDropEffects.Copy);
                        if (effect != DragDropEffects.None && SettingsService.Shared.Current.AutoRemoveShelfAfterDrag)
                        {
                            if (_selectedIds.Contains(id) && _selectedIds.Count > 1)
                            {
                                foreach (var selId in _selectedIds.ToList()) ShelfService.Shared.Remove(selId);
                                _selectedIds.Clear();
                            }
                            else
                            {
                                ShelfService.Shared.Remove(id);
                            }
                        }
                    }
                }
            };

            return card;
        }

        private void OnDragOver(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop))
            {
                e.Effects = DragDropEffects.Copy;
                DropDashedRect.Stroke = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                DropDashedRect.Fill = new SolidColorBrush(Color.FromArgb(30, 56, 189, 248));
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
            e.Handled = true;
        }

        private void OnDragLeave(object sender, DragEventArgs e)
        {
            ResetDropHighlight();
        }

        private void OnDrop(object sender, DragEventArgs e)
        {
            ResetDropHighlight();
            if (e.Data.GetDataPresent(DataFormats.FileDrop))
            {
                if (e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
                {
                    ShelfService.Shared.AddPaths(files);
                }
            }
            e.Handled = true;
        }

        private void ResetDropHighlight()
        {
            DropDashedRect.Stroke = new SolidColorBrush(Color.FromArgb(34, 255, 255, 255));
            DropDashedRect.Fill = new SolidColorBrush(Color.FromArgb(8, 255, 255, 255));
        }

        private void OnAddFilesClick(object sender, RoutedEventArgs e)
        {
            var dlg = new OpenFileDialog
            {
                Title = "选择要暂存的文件",
                Multiselect = true
            };
            if (dlg.ShowDialog() == true && dlg.FileNames.Length > 0)
            {
                ShelfService.Shared.AddPaths(dlg.FileNames);
            }
        }

        private void OnClearClick(object sender, RoutedEventArgs e)
        {
            _selectedIds.Clear();
            ShelfService.Shared.Clear();
        }

        private void OnSelectAllClick(object sender, RoutedEventArgs e)
        {
            var items = ShelfService.Shared.Items;
            if (items.Count == 0)
            {
                _selectedIds.Clear();
            }
            else if (_selectedIds.Count == items.Count)
            {
                _selectedIds.Clear();
            }
            else
            {
                _selectedIds.Clear();
                foreach (var it in items) _selectedIds.Add(it.Id);
            }
            RenderItems();
        }

        private List<ShelfFileItem> GetTargetItems()
        {
            var items = ShelfService.Shared.Items;
            if (_selectedIds.Count > 0)
            {
                var sel = items.Where(x => _selectedIds.Contains(x.Id)).ToList();
                if (sel.Count > 0) return sel;
            }
            return items.ToList();
        }

        private void OnPackArchiveClick(object sender, RoutedEventArgs e)
        {
            var paths = GetTargetItems().Select(i => i.FilePath).ToList();
            if (paths.Count == 0) return;
            ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Archive;
            ArchiveService.Shared.LoadPaths(paths);
            SwitchToArchiveRequested?.Invoke();
        }

        private void OnDownloads(object sender, RoutedEventArgs e) => WorkspaceWindow.Open();
        private void OnChains(object sender, RoutedEventArgs e) => WorkspaceWindow.Open(1,
            GetTargetItems().Where(i => !i.IsDirectory).Select(i => i.FilePath).ToArray());

        private void OnSmartProcessClick(object sender, RoutedEventArgs e)
        {
            var files = GetTargetItems().Where(i => !i.IsDirectory).Select(i => i.FilePath).ToList();
            if (files.Count == 0) return;
            ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Smart;
            SmartFileProcessorService.Shared.LoadPaths(files);
            SwitchToSmartRequested?.Invoke();
        }

        // MARK: - Hotkey-Free Fast Global File Search + Direct Drag-Out

        private void OnFastSearchBoxMouseDown(object sender, MouseButtonEventArgs e)
        {
            RequestKeyboardActivation?.Invoke();
        }

        private void OnFastSearchClearClick(object sender, RoutedEventArgs e)
        {
            FastSearchBox.Text = "";
        }

        private void OnFastSearchCatClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string cat)
            {
                _searchCategory = cat;
                HighlightCategoryPills();
                TriggerDebouncedSearch(immediate: true);
            }
        }

        private void OnFastSearchTextChanged(object sender, TextChangedEventArgs e)
        {
            if (!IsLoaded || FastSearchPlaceholder == null || FastSearchClearBtn == null || FastSearchCatPanel == null) return;
            string q = (FastSearchBox.Text ?? "").Trim();
            bool hasQuery = !string.IsNullOrEmpty(q);
            FastSearchPlaceholder.Visibility = hasQuery ? Visibility.Collapsed : Visibility.Visible;
            FastSearchClearBtn.Visibility = hasQuery ? Visibility.Visible : Visibility.Collapsed;
            FastSearchCatPanel.Visibility = hasQuery ? Visibility.Visible : Visibility.Collapsed;
            HighlightCategoryPills();
            RenderItems();

            if (!hasQuery)
            {
                _searchCts?.Cancel();
                SearchResultsPanel.Children.Clear();
                StatusHintText.Text = "";
                return;
            }
            TriggerDebouncedSearch(immediate: false);
        }

        private void HighlightCategoryPills()
        {
            var onBg = new SolidColorBrush(Color.FromArgb(115, 56, 189, 248));
            var offBg = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255));
            foreach (var btn in new[] { CatAllBtn, CatDocBtn, CatImgBtn, CatVidBtn, CatArcBtn })
            {
                bool active = string.Equals(btn.Tag as string, _searchCategory, StringComparison.OrdinalIgnoreCase);
                btn.Background = active ? onBg : offBg;
                btn.Foreground = active ? Brushes.White : new SolidColorBrush(Color.FromArgb(175, 255, 255, 255));
            }
        }

        private void TriggerDebouncedSearch(bool immediate)
        {
            _searchCts?.Cancel();
            var cts = new CancellationTokenSource();
            _searchCts = cts;
            string query = (FastSearchBox.Text ?? "").Trim();
            string cat = _searchCategory;

            _ = Task.Run(async () =>
            {
                try
                {
                    if (!immediate) await Task.Delay(140, cts.Token).ConfigureAwait(false);
                    var (items, engine) = await FastFileSearchService.SearchAsync(query, cat, 28, cts.Token).ConfigureAwait(false);
                    if (cts.Token.IsCancellationRequested) return;
                    _ = Dispatcher.BeginInvoke(() => RenderSearchResults(items, engine));
                }
                catch (OperationCanceledException) { }
            }, cts.Token);
        }

        private void RenderSearchResults(List<FastFileSearchResult> items, string engineLabel)
        {
            StatusHintText.Text = items.Count > 0 ? $"{engineLabel} · {items.Count} 条" : "";
            SearchResultsPanel.Children.Clear();
            SearchEmptyText.Visibility = items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;

            foreach (var item in items)
            {
                var card = new Border
                {
                    Width = 158,
                    Height = 82,
                    Margin = new Thickness(0, 0, 8, 0),
                    Padding = new Thickness(8, 6, 8, 6),
                    CornerRadius = new CornerRadius(10),
                    Background = new SolidColorBrush(Color.FromArgb(22, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(34, 255, 255, 255)),
                    BorderThickness = new Thickness(0.8),
                    Cursor = Cursors.Hand,
                    ToolTip = $"{item.FullPath}\n按住卡片可直接拖进微信 / 浏览器 / 桌面"
                };

                var grid = new Grid();
                grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
                grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

                var topRow = new Grid();
                topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(26) });
                topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

                var iconSrc = Win32Native.ExtractLargeIcon(item.FullPath);
                if (iconSrc != null)
                {
                    var img = new Image { Source = iconSrc, Width = 22, Height = 22, Stretch = Stretch.Uniform, VerticalAlignment = VerticalAlignment.Center };
                    Grid.SetColumn(img, 0);
                    topRow.Children.Add(img);
                }

                var meta = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(4, 0, 0, 0) };
                meta.Children.Add(new TextBlock
                {
                    Text = item.Name,
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Brushes.White,
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                meta.Children.Add(new TextBlock
                {
                    Text = $"{item.SizeLabel} · {item.DirectoryLabel}",
                    FontSize = 8.5,
                    Foreground = new SolidColorBrush(Color.FromRgb(148, 163, 184)),
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                Grid.SetColumn(meta, 1);
                topRow.Children.Add(meta);
                Grid.SetRow(topRow, 0);
                grid.Children.Add(topRow);

                card.MouseEnter += (_, _) =>
                {
                    card.Background = new SolidColorBrush(Color.FromArgb(34, 255, 255, 255));
                    card.BorderBrush = new SolidColorBrush(Color.FromArgb(62, 255, 255, 255));
                };
                card.MouseLeave += (_, _) =>
                {
                    card.Background = new SolidColorBrush(Color.FromArgb(22, 255, 255, 255));
                    card.BorderBrush = new SolidColorBrush(Color.FromArgb(34, 255, 255, 255));
                };

                var bottomRow = new Grid { Margin = new Thickness(0, 4, 0, 0) };
                bottomRow.Children.Add(new Border
                {
                    Background = new SolidColorBrush(Color.FromArgb(46, 56, 189, 248)),
                    CornerRadius = new CornerRadius(7),
                    Padding = new Thickness(5, 1, 5, 1),
                    HorizontalAlignment = HorizontalAlignment.Left,
                    Child = new TextBlock { Text = "拖走", FontSize = 8.5, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248)) }
                });

                var acts = new StackPanel { Orientation = Orientation.Horizontal, HorizontalAlignment = HorizontalAlignment.Right };
                string pathCopy = item.FullPath;
                var circleStyle = (Style)FindResource("NotchCircleButton");

                var addBtn = new Button
                {
                    Style = circleStyle,
                    Width = 18,
                    Height = 18,
                    Background = Brushes.Transparent,
                    ToolTip = "收入暂存架",
                    Content = new Path
                    {
                        Data = (Geometry)FindResource("IconPlus"),
                        Stroke = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255)),
                        StrokeThickness = 2,
                        Stretch = Stretch.Uniform,
                        Width = 8.5,
                        Height = 8.5
                    }
                };
                addBtn.Click += (_, ev) => { ev.Handled = true; ShelfService.Shared.AddPaths(new[] { pathCopy }); StatusHintText.Text = "已加入暂存架"; };

                var revBtn = new Button
                {
                    Style = circleStyle,
                    Width = 18,
                    Height = 18,
                    Margin = new Thickness(2, 0, 0, 0),
                    Background = Brushes.Transparent,
                    ToolTip = "打开所在文件夹",
                    Content = new Path
                    {
                        Data = (Geometry)FindResource("IconFolder"),
                        Stroke = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255)),
                        StrokeThickness = 1.8,
                        Stretch = Stretch.Uniform,
                        Width = 9.5,
                        Height = 8.5
                    }
                };
                revBtn.Click += (_, ev) => { ev.Handled = true; ShelfService.RevealInExplorer(pathCopy); };

                var openBtn = new Button
                {
                    Style = circleStyle,
                    Width = 18,
                    Height = 18,
                    Margin = new Thickness(2, 0, 0, 0),
                    Background = Brushes.Transparent,
                    ToolTip = "打开文件",
                    Content = new Path
                    {
                        Data = (Geometry)FindResource("IconEye"),
                        Stroke = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255)),
                        StrokeThickness = 1.8,
                        Stretch = Stretch.Uniform,
                        Width = 10,
                        Height = 8
                    }
                };
                openBtn.Click += (_, ev) =>
                {
                    ev.Handled = true;
                    try { Process.Start(new ProcessStartInfo(pathCopy) { UseShellExecute = true }); } catch { }
                };
                acts.Children.Add(addBtn);
                acts.Children.Add(revBtn);
                acts.Children.Add(openBtn);
                bottomRow.Children.Add(acts);
                Grid.SetRow(bottomRow, 1);
                grid.Children.Add(bottomRow);

                card.Child = grid;
                card.MouseLeftButtonDown += (_, ev) =>
                {
                    _dragStartPoint = ev.GetPosition(this);
                    _dragCandidatePath = pathCopy;
                };
                card.MouseMove += (_, ev) =>
                {
                    if (ev.LeftButton != MouseButtonState.Pressed || string.IsNullOrEmpty(_dragCandidatePath)) return;
                    if ((ev.GetPosition(this) - _dragStartPoint).Length < 5) return;
                    string dragPath = _dragCandidatePath;
                    _dragCandidatePath = null;
                    if (System.IO.File.Exists(dragPath) || System.IO.Directory.Exists(dragPath))
                    {
                        DragDrop.DoDragDrop(card, new DataObject(DataFormats.FileDrop, new[] { dragPath }), DragDropEffects.Copy);
                    }
                };
                SearchResultsPanel.Children.Add(card);
            }
        }

        private async void OnSendToPeerClick(object sender, RoutedEventArgs e)
        {
            var files = ShelfService.Shared.Items.Where(i => !i.IsDirectory).Select(i => i.FilePath).ToList();
            if (files.Count == 0) return;

            var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();
            if (peer != null)
            {
                StatusHintText.Text = $"正在直传到 {peer.DeviceName}…";
                var (ok, msg) = await LanTransferService.Shared.SendFilesToPeerAsync(peer, files);
                StatusHintText.Foreground = new SolidColorBrush(ok ? Color.FromRgb(74, 222, 128) : Color.FromRgb(251, 146, 60));
                StatusHintText.Text = msg;
            }
            else
            {
                if (!LanTransferService.Shared.IsRunning)
                {
                    LanTransferService.Shared.StartServer(out _);
                }
                LanTransferService.Shared.ShareLocalFiles(files);
                SwitchToTransferRequested?.Invoke();
            }
        }
    }
}
