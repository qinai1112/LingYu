using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using IOPath = System.IO.Path;

namespace BoringNotchWin.Views
{
    public partial class ArchivePreviewWindow : Window
    {
        private readonly string _archivePath;
        private string _password;
        private string _currentFolder = "";
        private List<ArchivePreviewEntry> _allEntries = new();
        private readonly HashSet<string> _selectedPaths = new(StringComparer.OrdinalIgnoreCase);
        private readonly Dictionary<string, string> _stagedFileCache = new(StringComparer.OrdinalIgnoreCase);
        private readonly HashSet<string> _stagingInFlight = new(StringComparer.OrdinalIgnoreCase);

        private Point _dragStartPt;
        private ArchivePreviewEntry? _dragCandidate;

        public ArchivePreviewWindow(string archivePath, string initialPassword = "")
        {
            InitializeComponent();
            _archivePath = archivePath;
            _password = initialPassword ?? "";
            ArchiveTitleText.Text = IOPath.GetFileName(archivePath);
            Loaded += async (_, _) => await LoadEntriesAsync();
        }

        private async Task LoadEntriesAsync()
        {
            LoadingPanel.Visibility = Visibility.Visible;
            ErrorPanel.Visibility = Visibility.Collapsed;
            EntriesScroll.Visibility = Visibility.Collapsed;
            EmptyFolderText.Visibility = Visibility.Collapsed;
            BreadcrumbBar.Visibility = Visibility.Collapsed;

            var res = await ArchiveService.Shared.ListEntriesAsync(_archivePath, _password);
            LoadingPanel.Visibility = Visibility.Collapsed;

            if (!string.IsNullOrEmpty(res.Format))
            {
                FormatBadgeText.Text = res.Format;
                FormatBadge.Visibility = Visibility.Visible;
            }

            if (!res.Ok)
            {
                ErrorPanel.Visibility = Visibility.Visible;
                ErrorText.Text = res.Error;
                UnlockPwdPanel.Visibility = res.ErrorCode == "needsPassword" ? Visibility.Visible : Visibility.Collapsed;
                Install7zBtn.Visibility = res.ErrorCode == "needs7zz" ? Visibility.Visible : Visibility.Collapsed;
                StatsText.Text = res.ErrorCode == "needsPassword" ? "等待输入密码解锁" : "读取未完成";
                if (res.ErrorCode == "needsPassword")
                {
                    UnlockPwdBox.Password = _password;
                    _ = Dispatcher.BeginInvoke(() => UnlockPwdBox.Focus());
                }
                return;
            }

            _allEntries = res.Entries;
            StatsText.Text = $"共 {res.TotalFiles} 个文件 · {ShelfFileItem.FormatBytes(res.TotalBytes)}";
            LegacyHintText.Visibility = res.HasLegacyEncoding ? Visibility.Visible : Visibility.Collapsed;
            BreadcrumbBar.Visibility = Visibility.Visible;

            RenderCurrentView();
        }

        private List<ArchivePreviewEntry> GetVisibleEntries()
        {
            string query = SearchBox.Text.Trim();
            if (!string.IsNullOrEmpty(query))
            {
                return _allEntries
                    .Where(e => e.Name.Contains(query, StringComparison.OrdinalIgnoreCase) ||
                                e.Path.Contains(query, StringComparison.OrdinalIgnoreCase))
                    .OrderByDescending(e => e.IsDir)
                    .ThenBy(e => e.Name, StringComparer.OrdinalIgnoreCase)
                    .ToList();
            }

            string prefix = string.IsNullOrEmpty(_currentFolder) ? "" : _currentFolder + "/";
            var folderStats = new Dictionary<string, (int Count, long Bytes)>(StringComparer.OrdinalIgnoreCase);
            var files = new List<ArchivePreviewEntry>();

            foreach (var entry in _allEntries)
            {
                if (!string.IsNullOrEmpty(prefix) && !entry.Path.StartsWith(prefix, StringComparison.OrdinalIgnoreCase))
                    continue;
                string rem = string.IsNullOrEmpty(prefix) ? entry.Path : entry.Path[prefix.Length..];
                if (string.IsNullOrEmpty(rem)) continue;

                int slash = rem.IndexOf('/');
                if (slash > 0)
                {
                    string folderName = rem[..slash];
                    string folderPath = prefix + folderName;
                    folderStats.TryGetValue(folderPath, out var st);
                    if (!entry.IsDir)
                    {
                        st.Count++;
                        st.Bytes += entry.Size;
                    }
                    folderStats[folderPath] = st;
                }
                else if (entry.IsDir)
                {
                    if (!folderStats.ContainsKey(entry.Path))
                        folderStats[entry.Path] = (0, 0);
                }
                else
                {
                    files.Add(entry);
                }
            }

            var folderEntries = folderStats
                .Select(kv => new ArchivePreviewEntry
                {
                    Path = kv.Key,
                    Name = IOPath.GetFileName(kv.Key),
                    IsDir = true,
                    Size = kv.Value.Bytes,
                    PackedSize = kv.Value.Count
                })
                .OrderBy(e => e.Name, StringComparer.OrdinalIgnoreCase)
                .ToList();

            files.Sort((a, b) => StringComparer.OrdinalIgnoreCase.Compare(a.Name, b.Name));
            folderEntries.AddRange(files);
            return folderEntries;
        }

        private void RenderCurrentView()
        {
            RenderBreadcrumbs();

            var items = GetVisibleEntries();
            EntriesPanel.Children.Clear();

            if (items.Count == 0)
            {
                EntriesScroll.Visibility = Visibility.Collapsed;
                EmptyFolderText.Visibility = Visibility.Visible;
                EmptyFolderText.Text = string.IsNullOrWhiteSpace(SearchBox.Text) ? "此目录为空" : "没有找到匹配的文件";
            }
            else
            {
                EntriesScroll.Visibility = Visibility.Visible;
                EmptyFolderText.Visibility = Visibility.Collapsed;
                bool searching = !string.IsNullOrWhiteSpace(SearchBox.Text);
                foreach (var item in items)
                {
                    EntriesPanel.Children.Add(BuildEntryRow(item, searching));
                }
            }
            UpdateSelectionFooter();
        }

        private void RenderBreadcrumbs()
        {
            BreadcrumbPanel.Children.Clear();
            string q = SearchBox.Text.Trim();
            if (!string.IsNullOrEmpty(q))
            {
                BreadcrumbPanel.Children.Add(new TextBlock
                {
                    Text = $"搜索 “{q}”",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 11,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = (Brush)Application.Current.Resources["NotchAccentBrush"]
                });
                return;
            }

            var crumbs = new List<(string Label, string Folder)> { ("根目录", "") };
            if (!string.IsNullOrEmpty(_currentFolder))
            {
                string acc = "";
                foreach (var seg in _currentFolder.Split('/', StringSplitOptions.RemoveEmptyEntries))
                {
                    acc = string.IsNullOrEmpty(acc) ? seg : $"{acc}/{seg}";
                    crumbs.Add((seg, acc));
                }
            }

            for (int i = 0; i < crumbs.Count; i++)
            {
                if (i > 0)
                {
                    BreadcrumbPanel.Children.Add(new TextBlock
                    {
                        Text = " / ",
                        FontSize = 10.5,
                        Foreground = new SolidColorBrush(Color.FromRgb(110, 110, 118)),
                        VerticalAlignment = VerticalAlignment.Center
                    });
                }
                var captured = crumbs[i].Folder;
                bool isLast = i == crumbs.Count - 1;
                var btn = new Button
                {
                    Content = crumbs[i].Label,
                    Style = (Style)FindResource("NotchSegmentButton"),
                    Height = 20,
                    Padding = new Thickness(6, 0, 6, 0),
                    FontSize = 10.8,
                    Background = isLast ? new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)) : Brushes.Transparent,
                    Foreground = isLast ? Brushes.White : new SolidColorBrush(Color.FromRgb(152, 152, 160)),
                    FontWeight = isLast ? FontWeights.SemiBold : FontWeights.Normal
                };
                btn.Click += (_, _) =>
                {
                    _currentFolder = captured;
                    RenderCurrentView();
                };
                BreadcrumbPanel.Children.Add(btn);
            }
        }

        private Border BuildEntryRow(ArchivePreviewEntry entry, bool searching)
        {
            bool selected = _selectedPaths.Contains(entry.Path);
            var rowBorder = new Border
            {
                CornerRadius = new CornerRadius(7),
                Padding = new Thickness(9, 6, 9, 6),
                Margin = new Thickness(0, 0, 0, 2),
                Background = new SolidColorBrush(selected ? Color.FromArgb(36, 56, 189, 248) : Color.FromArgb(8, 255, 255, 255)),
                Cursor = Cursors.Hand
            };

            var grid = new Grid();
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(24) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var cb = new CheckBox
            {
                IsChecked = selected,
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(0, 0, 8, 0)
            };
            cb.Click += (_, ev) =>
            {
                ev.Handled = true;
                ToggleSelect(entry.Path);
            };
            Grid.SetColumn(cb, 0);
            grid.Children.Add(cb);

            var iconPath = new System.Windows.Shapes.Path
            {
                Data = (Geometry)FindResource(entry.IsDir ? "IconFolder" : "IconFile"),
                Stroke = entry.IsDir ? new SolidColorBrush(Color.FromRgb(56, 189, 248)) : new SolidColorBrush(Color.FromArgb(205, 255, 255, 255)),
                StrokeThickness = 1.7,
                Stretch = Stretch.Uniform,
                Width = 14,
                Height = 13,
                VerticalAlignment = VerticalAlignment.Center,
                HorizontalAlignment = HorizontalAlignment.Left
            };
            Grid.SetColumn(iconPath, 1);
            grid.Children.Add(iconPath);

            var nameStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
            nameStack.Children.Add(new TextBlock
            {
                Text = entry.Name,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 11.8,
                FontWeight = entry.IsDir ? FontWeights.Medium : FontWeights.Normal,
                Foreground = Brushes.White,
                TextTrimming = TextTrimming.CharacterEllipsis
            });
            if (searching && !string.IsNullOrEmpty(entry.ParentPath))
            {
                nameStack.Children.Add(new TextBlock
                {
                    Text = entry.ParentPath,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 9.3,
                    Foreground = new SolidColorBrush(Color.FromRgb(138, 138, 146)),
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
            }
            Grid.SetColumn(nameStack, 2);
            grid.Children.Add(nameStack);

            var sizeText = new TextBlock
            {
                Text = entry.IsDir
                    ? $"{entry.PackedSize} 项 · {ShelfFileItem.FormatBytes(entry.Size)}"
                    : ShelfFileItem.FormatBytes(entry.Size),
                FontFamily = new FontFamily("Consolas"),
                FontSize = 10,
                Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                VerticalAlignment = VerticalAlignment.Center,
                Margin = new Thickness(10, 0, 10, 0)
            };
            Grid.SetColumn(sizeText, 3);
            grid.Children.Add(sizeText);

            if (entry.IsDir)
            {
                var arrow = new TextBlock
                {
                    Text = "›",
                    FontSize = 14,
                    Foreground = new SolidColorBrush(Color.FromRgb(120, 120, 128)),
                    VerticalAlignment = VerticalAlignment.Center,
                    Width = 42,
                    TextAlignment = TextAlignment.Right
                };
                Grid.SetColumn(arrow, 4);
                grid.Children.Add(arrow);
            }
            else
            {
                var dragPill = new Border
                {
                    Height = 20,
                    CornerRadius = new CornerRadius(10),
                    Padding = new Thickness(8, 0, 8, 0),
                    Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(44, 255, 255, 255)),
                    BorderThickness = new Thickness(0.7),
                    VerticalAlignment = VerticalAlignment.Center,
                    ToolTip = "按住直接将此单个文件拖到微信、桌面或资源管理器"
                };
                dragPill.Child = new TextBlock
                {
                    Text = "拖出",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 9.8,
                    Foreground = new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(dragPill, 4);
                grid.Children.Add(dragPill);
            }

            rowBorder.Child = grid;

            rowBorder.MouseEnter += (_, _) =>
            {
                if (!_selectedPaths.Contains(entry.Path))
                    rowBorder.Background = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255));
                if (!entry.IsDir) PrestageSingleFileIfSmall(entry);
            };
            rowBorder.MouseLeave += (_, _) =>
            {
                rowBorder.Background = new SolidColorBrush(_selectedPaths.Contains(entry.Path)
                    ? Color.FromArgb(36, 56, 189, 248)
                    : Color.FromArgb(8, 255, 255, 255));
            };
            rowBorder.MouseLeftButtonDown += (_, ev) =>
            {
                if (ev.ClickCount == 2)
                {
                    if (entry.IsDir)
                    {
                        SearchBox.Text = "";
                        _currentFolder = entry.Path;
                        RenderCurrentView();
                    }
                    else
                    {
                        _ = ArchiveService.Shared.StartExtractSelectedAsync(_archivePath, _password, new List<string> { entry.Path }, toDesktop: false);
                        BarHintText.Text = $"正在提取「{entry.Name}」到原目录…";
                    }
                    return;
                }
                _dragStartPt = ev.GetPosition(this);
                _dragCandidate = entry.IsDir ? null : entry;
            };
            rowBorder.MouseLeftButtonUp += (_, ev) =>
            {
                if (ev.ClickCount == 1 && _dragCandidate != null)
                {
                    var pt = ev.GetPosition(this);
                    if (Math.Abs(pt.X - _dragStartPt.X) <= 5 && Math.Abs(pt.Y - _dragStartPt.Y) <= 5)
                    {
                        ToggleSelect(entry.Path);
                    }
                }
                else if (ev.ClickCount == 1 && entry.IsDir)
                {
                    ToggleSelect(entry.Path);
                }
                _dragCandidate = null;
            };
            rowBorder.MouseMove += async (_, ev) =>
            {
                if (ev.LeftButton != MouseButtonState.Pressed || _dragCandidate != entry) return;
                var pt = ev.GetPosition(this);
                if (Math.Abs(pt.X - _dragStartPt.X) > 6 || Math.Abs(pt.Y - _dragStartPt.Y) > 6)
                {
                    var target = _dragCandidate;
                    _dragCandidate = null;
                    if (target == null) return;

                    string? filePath = await EnsureStagedFileAsync(target);
                    if (!string.IsNullOrEmpty(filePath) && File.Exists(filePath))
                    {
                        var data = new DataObject(DataFormats.FileDrop, new[] { filePath });
                        DragDrop.DoDragDrop(rowBorder, data, DragDropEffects.Copy);
                    }
                }
            };

            return rowBorder;
        }

        private void PrestageSingleFileIfSmall(ArchivePreviewEntry entry)
        {
            if (entry.IsDir || entry.Size > 30_000_000) return;
            if (_stagedFileCache.ContainsKey(entry.Path) || _stagingInFlight.Contains(entry.Path)) return;
            _stagingInFlight.Add(entry.Path);
            _ = Task.Run(async () =>
            {
                string? extracted = await ArchiveService.Shared.ExtractSingleEntryForDragAsync(_archivePath, _password, entry.Path);
                Dispatcher.Invoke(() =>
                {
                    if (!string.IsNullOrEmpty(extracted)) _stagedFileCache[entry.Path] = extracted;
                    _stagingInFlight.Remove(entry.Path);
                });
            });
        }

        private async Task<string?> EnsureStagedFileAsync(ArchivePreviewEntry entry)
        {
            if (_stagedFileCache.TryGetValue(entry.Path, out var cached) && File.Exists(cached))
                return cached;
            BarHintText.Text = $"正在准备拖出「{entry.Name}」…";
            string? extracted = await ArchiveService.Shared.ExtractSingleEntryForDragAsync(_archivePath, _password, entry.Path);
            if (!string.IsNullOrEmpty(extracted))
            {
                _stagedFileCache[entry.Path] = extracted;
                BarHintText.Text = "提示：按住任意文件可直接拖到微信 / 桌面";
            }
            return extracted;
        }

        private void ToggleSelect(string path)
        {
            if (!_selectedPaths.Remove(path)) _selectedPaths.Add(path);
            RenderCurrentView();
        }

        private void UpdateSelectionFooter()
        {
            int count = _selectedPaths.Count;
            bool hasSel = count > 0;
            ExtractHereBtn.IsEnabled = hasSel;
            ExtractDesktopBtn.IsEnabled = hasSel;
            if (!hasSel)
            {
                SelectedStatsText.Text = "";
                return;
            }
            long bytes = 0;
            foreach (var sel in _selectedPaths)
            {
                var direct = _allEntries.FirstOrDefault(e => !e.IsDir && string.Equals(e.Path, sel, StringComparison.OrdinalIgnoreCase));
                if (direct != null) bytes += direct.Size;
                else
                {
                    string pref = sel + "/";
                    bytes += _allEntries.Where(e => !e.IsDir && e.Path.StartsWith(pref, StringComparison.OrdinalIgnoreCase)).Sum(e => e.Size);
                }
            }
            SelectedStatsText.Text = $"已勾选 {count} 项 · {ShelfFileItem.FormatBytes(bytes)}";
        }

        // MARK: - Event Handlers

        private void OnHeaderMouseDown(object sender, MouseButtonEventArgs e)
        {
            if (e.LeftButton == MouseButtonState.Pressed)
            {
                try { DragMove(); } catch { }
            }
        }

        private void OnWindowKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Escape)
            {
                Close();
                e.Handled = true;
            }
        }

        private void OnSearchTextChanged(object sender, TextChangedEventArgs e)
        {
            bool empty = string.IsNullOrEmpty(SearchBox.Text);
            SearchPlaceholder.Visibility = empty ? Visibility.Visible : Visibility.Collapsed;
            ClearSearchBtn.Visibility = empty ? Visibility.Collapsed : Visibility.Visible;
            if (EntriesScroll.Visibility == Visibility.Visible || EmptyFolderText.Visibility == Visibility.Visible)
                RenderCurrentView();
        }

        private void OnClearSearchClick(object sender, RoutedEventArgs e) => SearchBox.Text = "";

        private async void OnUnlockPwdKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                _password = UnlockPwdBox.Password;
                await LoadEntriesAsync();
            }
        }

        private async void OnUnlockClick(object sender, RoutedEventArgs e)
        {
            _password = UnlockPwdBox.Password;
            await LoadEntriesAsync();
        }

        private async void OnInstall7zClick(object sender, RoutedEventArgs e)
        {
            Close();
            await ArchiveService.Shared.Install7ZipOneClickAsync();
        }

        private void OnSelectAllClick(object sender, RoutedEventArgs e)
        {
            var vis = GetVisibleEntries().Select(x => x.Path).ToList();
            if (vis.Count == 0) return;
            if (vis.All(p => _selectedPaths.Contains(p)))
            {
                foreach (var p in vis) _selectedPaths.Remove(p);
            }
            else
            {
                foreach (var p in vis) _selectedPaths.Add(p);
            }
            RenderCurrentView();
        }

        private void OnExtractSelectedHereClick(object sender, RoutedEventArgs e)
        {
            if (_selectedPaths.Count == 0) return;
            var list = _selectedPaths.ToList();
            ArchiveService.Shared.ExtractPassword = _password;
            Close();
            _ = ArchiveService.Shared.StartExtractSelectedAsync(_archivePath, _password, list, toDesktop: false);
        }

        private void OnExtractSelectedDesktopClick(object sender, RoutedEventArgs e)
        {
            if (_selectedPaths.Count == 0) return;
            var list = _selectedPaths.ToList();
            ArchiveService.Shared.ExtractPassword = _password;
            Close();
            _ = ArchiveService.Shared.StartExtractSelectedAsync(_archivePath, _password, list, toDesktop: true);
        }

        private void OnCloseClick(object sender, RoutedEventArgs e) => Close();
    }
}
