using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;

namespace BoringNotchWin.Views
{
    public partial class ShelfTabView : UserControl
    {
        private Point _dragStartPoint;
        private string? _dragCandidatePath;

        public event Action? SwitchToTransferRequested;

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
            ClearBtn.Visibility = items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            CountText.Text = items.Count > 0
                ? $"暂存架 · {items.Count} 项（按住卡片可拖出到其他软件）"
                : "暂存架 · 拖拽文件至此临时存放";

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

        private void UpdatePeerButton()
        {
            var items = ShelfService.Shared.Items;
            var fileCount = items.Count(i => !i.IsDirectory);
            var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();

            if (fileCount > 0 && peer != null)
            {
                SendPeerBtn.Content = $"⚡ 直传给 {peer.DeviceName}";
                SendPeerBtn.Visibility = Visibility.Visible;
            }
            else if (fileCount > 0)
            {
                SendPeerBtn.Content = "📡 发到快传";
                SendPeerBtn.Visibility = Visibility.Visible;
            }
            else
            {
                SendPeerBtn.Visibility = Visibility.Collapsed;
            }
        }

        private Border BuildFileCard(ShelfFileItem item)
        {
            var card = new Border
            {
                Width = 114,
                Height = 96,
                Margin = new Thickness(0, 0, 7, 0),
                CornerRadius = new CornerRadius(10),
                Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255)),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(7, 6, 7, 6),
                Cursor = Cursors.Hand,
                ToolTip = $"{item.FilePath}\n按住拖动可拖出到其他应用，双击定位原文件"
            };

            var grid = new Grid();
            grid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
            grid.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });

            // Top row: icon + remove button
            var topGrid = new Grid();
            if (item.Icon != null)
            {
                topGrid.Children.Add(new Image
                {
                    Source = item.Icon,
                    Width = 28,
                    Height = 28,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                });
            }
            else
            {
                topGrid.Children.Add(new TextBlock
                {
                    Text = item.IsDirectory ? "📁" : "📄",
                    FontSize = 22,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center
                });
            }

            var removeBtn = new Button
            {
                Content = "×",
                Width = 16,
                Height = 16,
                FontSize = 10,
                Padding = new Thickness(0),
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Style = (Style)FindResource("NotchCircleButton"),
                ToolTip = "移出暂存架"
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
                Foreground = new SolidColorBrush(Color.FromArgb(145, 255, 255, 255)),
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

            card.MouseMove += (_, ev) =>
            {
                if (ev.LeftButton == MouseButtonState.Pressed && _dragCandidatePath == filePath)
                {
                    var pos = ev.GetPosition(this);
                    if (Math.Abs(pos.X - _dragStartPoint.X) > 6 || Math.Abs(pos.Y - _dragStartPoint.Y) > 6)
                    {
                        _dragCandidatePath = null;
                        var data = new DataObject(DataFormats.FileDrop, new[] { filePath });
                        DragDrop.DoDragDrop(card, data, DragDropEffects.Copy);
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
                DropContainer.BorderBrush = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                DropContainer.Background = new SolidColorBrush(Color.FromArgb(35, 56, 189, 248));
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
            DropContainer.BorderBrush = new SolidColorBrush(Color.FromArgb(28, 255, 255, 255));
            DropContainer.Background = new SolidColorBrush(Color.FromArgb(13, 255, 255, 255));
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

        private void OnClearClick(object sender, RoutedEventArgs e) => ShelfService.Shared.Clear();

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
