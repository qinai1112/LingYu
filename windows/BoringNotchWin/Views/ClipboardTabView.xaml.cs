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
        private enum SubTabMode { History, Notes }

        public event Action? RequestKeyboardActivation;
        private bool _initialized;
        private FilterMode _filter = FilterMode.All;
        private SubTabMode _subTab = SubTabMode.History;
        private string? _copiedEntryId;
        private string? _copiedNoteId;

        public ClipboardTabView()
        {
            InitializeComponent();
            _initialized = true;
            ClipboardService.Shared.EntriesChanged += () => Dispatcher.BeginInvoke(RenderEntries);
            LanTransferService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderEntries);
            QuickNotesService.Shared.NotesChanged += () => Dispatcher.BeginInvoke(RenderNotes);
            Loaded += (_, _) =>
            {
                UpdateSubTabUi();
                UpdateFilterButtons();
                RenderEntries();
                RenderNotes();
            };
        }

        public void SwitchToNotesAndFocus()
        {
            _subTab = SubTabMode.Notes;
            UpdateSubTabUi();
            RenderNotes();
            RequestKeyboardActivation?.Invoke();
            Dispatcher.BeginInvoke(() =>
            {
                NoteInputBox.Focus();
                Keyboard.Focus(NoteInputBox);
            }, System.Windows.Threading.DispatcherPriority.Input);
        }

        private void UpdateSubTabUi()
        {
            bool isNotes = _subTab == SubTabMode.Notes;
            SetFilterBtnStyle(SubTabHistoryBtn, !isNotes);
            SetFilterBtnStyle(SubTabNotesBtn, isNotes);
            int activeNotes = QuickNotesService.Shared.ActiveCount;
            SubTabNotesBtn.Content = activeNotes > 0 ? $"便签 ({activeNotes})" : "便签";

            HistoryToolbarHost.Visibility = isNotes ? Visibility.Collapsed : Visibility.Visible;
            HistoryActionsHost.Visibility = isNotes ? Visibility.Collapsed : Visibility.Visible;
            HistoryContentHost.Visibility = isNotes ? Visibility.Collapsed : Visibility.Visible;

            NotesToolbarHost.Visibility = isNotes ? Visibility.Visible : Visibility.Collapsed;
            NotesActionsHost.Visibility = isNotes ? Visibility.Visible : Visibility.Collapsed;
            NotesContentHost.Visibility = isNotes ? Visibility.Visible : Visibility.Collapsed;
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

        private static (double W, double H) GetClipboardCardSize() => (SettingsService.Shared.Current.NotchExpandedSize ?? "standard").ToLowerInvariant() switch
        {
            "large" => (204, 132),
            "extralarge" => (246, 162),
            _ => (166, 104)
        };

        public void RefreshResponsiveLayout()
        {
            RenderEntries();
            RenderNotes();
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

            var (cw, ch) = GetClipboardCardSize();
            var card = new Border
            {
                Width = cw,
                Height = ch,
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
                // Save to Quick Notes
                string textForNote = entry.Text;
                var saveNoteBtn = new Button
                {
                    Width = 22,
                    Height = 20,
                    Margin = new Thickness(1, 0, 1, 0),
                    Background = Brushes.Transparent,
                    BorderThickness = new Thickness(0),
                    Cursor = Cursors.Hand,
                    ToolTip = "一键转存为速记便签",
                    Content = new TextBlock
                    {
                        Text = "记",
                        FontSize = 9.5,
                        FontWeight = FontWeights.Bold,
                        Foreground = new SolidColorBrush(Color.FromRgb(52, 211, 153)),
                        VerticalAlignment = VerticalAlignment.Center,
                        HorizontalAlignment = HorizontalAlignment.Center
                    }
                };
                saveNoteBtn.Click += (_, ev) =>
                {
                    ev.Handled = true;
                    QuickNotesService.Shared.AddFromClipboard(textForNote);
                    _subTab = SubTabMode.Notes;
                    UpdateSubTabUi();
                    RenderNotes();
                    FlashStatus("已转存为便签");
                };
                actRow.Children.Add(saveNoteBtn);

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
                OperationFeedback.Post("已复制到剪贴板");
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

        // MARK: - Phase 4 Quick Notes Sub-Tab

        private void OnSubTabHistoryClick(object sender, RoutedEventArgs e)
        {
            _subTab = SubTabMode.History;
            UpdateSubTabUi();
            RenderEntries();
        }

        private void OnSubTabNotesClick(object sender, RoutedEventArgs e)
        {
            _subTab = SubTabMode.Notes;
            UpdateSubTabUi();
            RenderNotes();
        }

        private void OnNoteInputFocus(object sender, KeyboardFocusChangedEventArgs e) => RequestKeyboardActivation?.Invoke();

        private void OnNoteInputTextChanged(object sender, TextChangedEventArgs e)
        {
            NoteInputPlaceholder.Visibility = string.IsNullOrEmpty(NoteInputBox.Text) ? Visibility.Visible : Visibility.Collapsed;
        }

        private void OnNoteInputKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                SubmitNoteDraft();
            }
        }

        private void OnAddNoteClick(object sender, RoutedEventArgs e) => SubmitNoteDraft();

        private void OnClearCompletedNotesClick(object sender, RoutedEventArgs e)
        {
            QuickNotesService.Shared.ClearCompleted();
            FlashStatus("已清理已完成便签");
        }

        private void SubmitNoteDraft()
        {
            string raw = NoteInputBox.Text?.Trim() ?? "";
            if (string.IsNullOrEmpty(raw)) return;

            DateTimeOffset? due = null;
            if (NoteReminderCombo.SelectedItem is ComboBoxItem ci && ci.Tag is string tag)
            {
                var now = DateTimeOffset.Now;
                due = tag switch
                {
                    "15m" => now.AddMinutes(15),
                    "1h" => now.AddHours(1),
                    "2h" => now.AddHours(2),
                    "20h" => ResolveTonightReminder(now),
                    _ => null
                };
            }

            QuickNotesService.Shared.AddNote(raw, due);
            NoteInputBox.Text = "";
            NoteReminderCombo.SelectedIndex = 0;
            FlashStatus(due.HasValue ? "已记录并设置提醒" : "已保存便签");
        }

        private static DateTimeOffset ResolveTonightReminder(DateTimeOffset now)
        {
            var tonight = new DateTimeOffset(now.Year, now.Month, now.Day, 20, 0, 0, now.Offset);
            return tonight > now.AddMinutes(1) ? tonight : now.AddHours(3);
        }

        private void FlashStatus(string msg)
        {
            StatusText.Text = msg;
            _ = Task.Delay(2000).ContinueWith(_ => Dispatcher.BeginInvoke(() =>
            {
                if (StatusText.Text == msg) StatusText.Text = "";
            }));
        }

        private void RenderNotes()
        {
            if (!_initialized || NotesPanel == null) return;
            UpdateSubTabUi();

            var notes = QuickNotesService.Shared.GetSortedNotes();
            int completedCount = QuickNotesService.Shared.CompletedCount;
            ClearCompletedNotesBtn.Visibility = completedCount > 0 ? Visibility.Visible : Visibility.Collapsed;
            ClearCompletedNotesBtn.Content = $"清理已完成 ({completedCount})";

            if (notes.Count == 0)
            {
                NotesEmptyHost.Visibility = Visibility.Visible;
                NotesScroll.Visibility = Visibility.Collapsed;
                return;
            }

            NotesEmptyHost.Visibility = Visibility.Collapsed;
            NotesScroll.Visibility = Visibility.Visible;
            NotesPanel.Children.Clear();

            foreach (var note in notes)
            {
                NotesPanel.Children.Add(BuildNoteCard(note));
            }
        }

        private Border BuildNoteCard(QuickNoteItem note)
        {
            bool copied = string.Equals(_copiedNoteId, note.Id, StringComparison.Ordinal);
            Color borderColor = copied
                ? Color.FromArgb(200, 34, 197, 94)
                : (note.IsPinned ? Color.FromArgb(105, 250, 204, 21) : Color.FromArgb(28, 255, 255, 255));

            var (cw, ch) = GetClipboardCardSize();
            var card = new Border
            {
                Width = cw,
                Height = ch,
                Margin = new Thickness(0, 0, 8, 0),
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(Color.FromArgb((byte)(note.IsCompleted ? 8 : 16), 255, 255, 255)),
                BorderBrush = new SolidColorBrush(borderColor),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10, 7, 10, 7),
                Cursor = Cursors.Hand
            };

            var grid = new Grid();
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

            var top = new Grid { Margin = new Thickness(0, 0, 0, 3) };
            var leftMeta = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };

            string noteId = note.Id;
            var checkBtn = new Button
            {
                Content = note.IsCompleted ? "✓" : "○",
                FontSize = 11,
                FontWeight = FontWeights.Bold,
                Foreground = new SolidColorBrush(note.IsCompleted ? Color.FromRgb(34, 197, 94) : Color.FromArgb(160, 255, 255, 255)),
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Padding = new Thickness(0, 0, 5, 0),
                Cursor = Cursors.Hand,
                ToolTip = note.IsCompleted ? "取消完成" : "勾选完成"
            };
            checkBtn.Click += (_, ev) => { ev.Handled = true; QuickNotesService.Shared.ToggleCompleted(noteId); };
            leftMeta.Children.Add(checkBtn);

            if (note.IsPinned)
            {
                leftMeta.Children.Add(new TextBlock
                {
                    Text = "★",
                    FontSize = 9.5,
                    Foreground = new SolidColorBrush(Color.FromRgb(250, 204, 21)),
                    Margin = new Thickness(0, 0, 4, 0),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }

            if (!note.IsCompleted && note.ReminderAt.HasValue)
            {
                var localDue = note.ReminderAt.Value.ToLocalTime();
                string fmt = localDue.Date == DateTime.Today ? localDue.ToString("HH:mm") : localDue.ToString("M/d HH:mm");
                var remCol = note.ReminderFired ? Color.FromRgb(248, 113, 113) : Color.FromRgb(245, 158, 11);
                leftMeta.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(4, 0.5, 4, 0.5),
                    Background = new SolidColorBrush(Color.FromArgb(44, remCol.R, remCol.G, remCol.B)),
                    Child = new TextBlock
                    {
                        Text = $"⏰ {fmt}",
                        FontSize = 8.5,
                        FontFamily = new FontFamily("Cascadia Mono, Consolas"),
                        FontWeight = FontWeights.SemiBold,
                        Foreground = new SolidColorBrush(remCol)
                    }
                });
            }
            if (copied)
            {
                leftMeta.Children.Add(new TextBlock
                {
                    Text = "已复制 ✓",
                    FontSize = 8.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Color.FromRgb(34, 197, 94)),
                    Margin = new Thickness(4, 0, 0, 0),
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            top.Children.Add(leftMeta);

            var rightBtns = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Center
            };

            var pinBtn = new Button
            {
                Content = note.IsPinned ? "★" : "☆",
                FontSize = 10,
                Foreground = new SolidColorBrush(note.IsPinned ? Color.FromRgb(250, 204, 21) : Color.FromArgb(140, 255, 255, 255)),
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Padding = new Thickness(3, 0, 3, 0),
                Cursor = Cursors.Hand,
                ToolTip = note.IsPinned ? "取消置顶" : "置顶"
            };
            pinBtn.Click += (_, ev) => { ev.Handled = true; QuickNotesService.Shared.TogglePin(noteId); };
            rightBtns.Children.Add(pinBtn);

            var remBtn = new Button
            {
                Content = "⏰",
                FontSize = 9.5,
                Foreground = new SolidColorBrush(Color.FromRgb(245, 158, 11)),
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Padding = new Thickness(3, 0, 3, 0),
                Cursor = Cursors.Hand,
                ToolTip = "设置提醒"
            };
            remBtn.Click += (_, ev) =>
            {
                ev.Handled = true;
                var menu = new ContextMenu();
                var m15 = new MenuItem { Header = "+15 分钟提醒" };
                m15.Click += (_, _) => QuickNotesService.Shared.SetReminder(noteId, DateTimeOffset.UtcNow.AddMinutes(15));
                var m60 = new MenuItem { Header = "+1 小时提醒" };
                m60.Click += (_, _) => QuickNotesService.Shared.SetReminder(noteId, DateTimeOffset.UtcNow.AddHours(1));
                var m120 = new MenuItem { Header = "+2 小时提醒" };
                m120.Click += (_, _) => QuickNotesService.Shared.SetReminder(noteId, DateTimeOffset.UtcNow.AddHours(2));
                menu.Items.Add(m15);
                menu.Items.Add(m60);
                menu.Items.Add(m120);
                if (note.ReminderAt.HasValue)
                {
                    menu.Items.Add(new Separator());
                    var clearItem = new MenuItem { Header = "取消提醒" };
                    clearItem.Click += (_, _) => QuickNotesService.Shared.SetReminder(noteId, null);
                    menu.Items.Add(clearItem);
                }
                menu.PlacementTarget = remBtn;
                menu.IsOpen = true;
            };
            rightBtns.Children.Add(remBtn);

            var delBtn = new Button
            {
                Content = "✕",
                FontSize = 9,
                Foreground = new SolidColorBrush(Color.FromArgb(140, 255, 255, 255)),
                Background = Brushes.Transparent,
                BorderThickness = new Thickness(0),
                Padding = new Thickness(3, 0, 0, 0),
                Cursor = Cursors.Hand,
                ToolTip = "删除"
            };
            delBtn.Click += (_, ev) => { ev.Handled = true; QuickNotesService.Shared.DeleteNote(noteId); };
            rightBtns.Children.Add(delBtn);

            top.Children.Add(rightBtns);
            Grid.SetRow(top, 0);
            grid.Children.Add(top);

            var body = new TextBlock
            {
                Text = note.Text,
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 11,
                Foreground = new SolidColorBrush(note.IsCompleted ? Color.FromArgb(108, 255, 255, 255) : Color.FromArgb(236, 255, 255, 255)),
                TextDecorations = note.IsCompleted ? TextDecorations.Strikethrough : null,
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis,
                MaxHeight = 68
            };
            Grid.SetRow(body, 1);
            grid.Children.Add(body);

            card.Child = grid;
            string copyText = note.Text;
            card.MouseLeftButtonUp += (_, ev) =>
            {
                if (ev.Handled) return;
                try
                {
                    Clipboard.SetText(copyText);
                    _copiedNoteId = noteId;
                    RenderNotes();
                    _ = Task.Delay(1000).ContinueWith(_ => Dispatcher.BeginInvoke(() =>
                    {
                        if (_copiedNoteId == noteId)
                        {
                            _copiedNoteId = null;
                            RenderNotes();
                        }
                    }));
                }
                catch { }
            };

            return card;
        }
    }
}
