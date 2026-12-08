using System;
using System.Collections.Generic;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Shapes;
using BoringNotchWin.Controls;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;

namespace BoringNotchWin.Views
{
    public partial class QuickTransferTabView : UserControl
    {
        public event Action? RequestKeyboardActivation;
        private bool _isComposing;
        private string _renderedQrUrl = "";

        public QuickTransferTabView()
        {
            InitializeComponent();
            LanTransferService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderState);
            LanTransferService.Shared.TransferProgressChanged += () => Dispatcher.BeginInvoke(() => RenderProgress(LanTransferService.Shared.ActiveTransfer));
            Loaded += (_, _) =>
            {
                LanTransferService.Shared.RefreshPeersNow();
                RenderState();
            };
        }

        private void RenderState()
        {
            var svc = LanTransferService.Shared;
            bool running = svc.IsRunning;

            StatusDot.Fill = new SolidColorBrush(running ? Color.FromRgb(34, 197, 94) : Color.FromArgb(145, 255, 255, 255));
            ToggleServerText.Text = running ? "已开启" : "开启快传";
            CloseBadge.Visibility = running ? Visibility.Visible : Visibility.Collapsed;
            ToggleServerBtn.Background = new SolidColorBrush(running ? Color.FromArgb(62, 34, 197, 94) : Color.FromArgb(175, 56, 189, 248));
            ToggleServerBtn.BorderBrush = new SolidColorBrush(running ? Color.FromArgb(140, 34, 197, 94) : Color.FromArgb(46, 255, 255, 255));
            ToggleServerBtn.BorderThickness = new Thickness(0.7);
            ToggleServerBtn.Foreground = new SolidColorBrush(running ? Colors.White : Color.FromRgb(4, 19, 29));

            if (running && !string.IsNullOrEmpty(svc.ServerUrl))
            {
                UrlCopyText.Text = $"{svc.ServerIp}:{svc.ServerPort}";
                UrlCopyBtn.Visibility = Visibility.Visible;
                TopHintText.Visibility = Visibility.Collapsed;

                if (!string.Equals(_renderedQrUrl, svc.ServerUrl, StringComparison.Ordinal))
                {
                    _renderedQrUrl = svc.ServerUrl;
                    QrCodeImage.Source = QrCodeHelper.GenerateQrBitmap(svc.ServerUrl, 5);
                }
            }
            else
            {
                UrlCopyBtn.Visibility = Visibility.Collapsed;
                TopHintText.Visibility = Visibility.Visible;
            }

            if (_isComposing)
            {
                OffPlaceholder.Visibility = Visibility.Collapsed;
                RunningPane.Visibility = Visibility.Collapsed;
                ComposePane.Visibility = Visibility.Visible;
                ComposeToggleText.Text = "二维码";
                ComposeToggleIcon.Data = (Geometry)FindResource("IconQr");
                ComposeToggleBtn.Background = new SolidColorBrush(Color.FromArgb(48, 56, 189, 248));
            }
            else if (running)
            {
                OffPlaceholder.Visibility = Visibility.Collapsed;
                RunningPane.Visibility = Visibility.Visible;
                ComposePane.Visibility = Visibility.Collapsed;
                ComposeToggleText.Text = "发文字";
                ComposeToggleIcon.Data = (Geometry)FindResource("IconMessage");
                ComposeToggleBtn.Background = (Brush)FindResource("NotchSurfaceBrush");
            }
            else
            {
                OffPlaceholder.Visibility = Visibility.Visible;
                RunningPane.Visibility = Visibility.Collapsed;
                ComposePane.Visibility = Visibility.Collapsed;
                ComposeToggleText.Text = "发文字";
                ComposeToggleIcon.Data = (Geometry)FindResource("IconMessage");
                ComposeToggleBtn.Background = (Brush)FindResource("NotchSurfaceBrush");
            }

            RenderPeers(svc.DiscoveredPeers);
            RenderProgress(svc.ActiveTransfer);
            RenderHistory(svc.GetItemsSnapshot());
        }

        private static DiscoveredPeer? ResolvePreferredAutoPeer(IReadOnlyList<DiscoveredPeer> peers)
        {
            if (peers.Count == 0) return null;
            var kvm = KvmService.Shared;
            string prefId = kvm.Config.PreferredPeerId;
            if (!string.IsNullOrWhiteSpace(prefId))
            {
                var pref = peers.FirstOrDefault(p => string.Equals(p.PeerId, prefId, StringComparison.OrdinalIgnoreCase));
                if (pref != null) return pref;
            }
            var trusted = peers.FirstOrDefault(p => kvm.IsPeerTrusted(p.PeerId));
            if (trusted != null) return trusted;

            // In dorm privacy mode, NEVER auto-push files/clipboard to untrusted stranger peers on shared LAN
            if (SettingsService.Shared.Current.TransferOnlyPairedPeers) return null;
            return peers.Count == 1 ? peers[0] : null;
        }

        private void RenderPeers(List<DiscoveredPeer> peers)
        {
            PeersStripPanel.Children.Clear();
            var primary = ResolvePreferredAutoPeer(peers);
            DropPromptText.Text = primary != null ? $"拖文件/文件夹直传 {primary.DeviceName}" : "拖文件/文件夹跨设备共享";

            if (peers.Count == 0)
            {
                PeersStripPanel.Children.Add(new TextBlock
                {
                    Text = "开启附近 Mac / Win 灵动岛快传后自动直连",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 9.5,
                    Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                    VerticalAlignment = VerticalAlignment.Center
                });
                return;
            }

            foreach (var peer in peers)
            {
                var p = peer;
                var contentStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                contentStack.Children.Add(new Path
                {
                    Data = (Geometry)FindResource("IconBolt"),
                    Fill = Brushes.White,
                    Stretch = Stretch.Uniform,
                    Width = 8.5,
                    Height = 9.5,
                    Margin = new Thickness(0, 0, 3, 0),
                    VerticalAlignment = VerticalAlignment.Center
                });
                contentStack.Children.Add(new TextBlock
                {
                    Text = $"直传 {p.DeviceName}",
                    FontSize = 9.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Brushes.White,
                    VerticalAlignment = VerticalAlignment.Center
                });
                contentStack.Children.Add(new Border
                {
                    Background = new SolidColorBrush(Color.FromArgb(72, 0, 0, 0)),
                    CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(4, 0.5, 4, 0.5),
                    Margin = new Thickness(4, 0, 0, 0),
                    Child = new TextBlock
                    {
                        Text = p.PlatformBadge,
                        FontSize = 8,
                        FontWeight = FontWeights.Bold,
                        Foreground = Brushes.White
                    }
                });

                var btn = new Button
                {
                    Content = contentStack,
                    Style = (Style)FindResource("NotchSegmentButton"),
                    Height = 20,
                    Padding = new Thickness(7, 0, 7, 0),
                    Margin = new Thickness(0, 0, 5, 0),
                    Background = new SolidColorBrush(Color.FromArgb(66, 56, 189, 248)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(140, 56, 189, 248)),
                    BorderThickness = new Thickness(0.7),
                    ToolTip = $"点击选择文件免扫码直传到 {p.DeviceName} ({p.Ip})"
                };
                btn.Click += async (_, _) =>
                {
                    var dlg = new OpenFileDialog { Title = $"选择文件直传给 {p.DeviceName}", Multiselect = true };
                    if (dlg.ShowDialog() == true && dlg.FileNames.Length > 0)
                    {
                        var (_, msg) = await LanTransferService.Shared.SendFilesToPeerAsync(p, dlg.FileNames);
                        TopHintText.Text = msg;
                        TopHintText.Visibility = Visibility.Visible;
                    }
                };
                PeersStripPanel.Children.Add(btn);
            }
        }

        private void RenderProgress(TransferProgressModel? prog)
        {
            if (prog == null)
            {
                ProgressCard.Visibility = Visibility.Collapsed;
                return;
            }
            ProgressCard.Visibility = Visibility.Visible;
            bool isIncoming = prog.Direction == "upload";
            var accent = isIncoming ? Color.FromRgb(34, 197, 94) : Color.FromRgb(56, 189, 248);

            ProgressCard.BorderBrush = new SolidColorBrush(Color.FromArgb(110, accent.R, accent.G, accent.B));
            ProgressFill.Background = new SolidColorBrush(accent);
            ProgressPctText.Foreground = new SolidColorBrush(accent);

            string dirLabel = isIncoming ? "快传接收" : "快传发送";
            ProgressFileText.Text = $"{dirLabel} · {prog.FileName}";
            ProgressPctText.Text = $"{prog.Percent}%";
            ProgressSizeText.Text = prog.SizeSummary;

            double trackW = ProgressTrack.ActualWidth > 10 ? ProgressTrack.ActualWidth : 340;
            ProgressFill.Width = Math.Max(6, trackW * prog.Progress);
        }

        private void RenderHistory(List<TransferItemModel> items)
        {
            ClearListBtn.Visibility = items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            if (items.Count == 0)
            {
                EmptyHistoryText.Visibility = Visibility.Visible;
                HistoryScroll.Visibility = Visibility.Collapsed;
                return;
            }

            EmptyHistoryText.Visibility = Visibility.Collapsed;
            HistoryScroll.Visibility = Visibility.Visible;
            HistoryPanel.Children.Clear();

            foreach (var item in items)
            {
                var captured = item;
                var badgeColor = item.Kind switch
                {
                    "receivedFile" => Color.FromRgb(34, 197, 94),
                    "sharedFile" => Color.FromRgb(56, 189, 248),
                    "receivedText" => Color.FromRgb(192, 132, 252),
                    _ => Color.FromRgb(34, 211, 238)
                };

                var card = new Border
                {
                    Margin = new Thickness(0, 0, 2, 5),
                    Padding = new Thickness(8, 5.5, 8, 5.5),
                    CornerRadius = new CornerRadius(9),
                    Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255)),
                    BorderThickness = new Thickness(0.7),
                    Cursor = Cursors.Hand
                };

                var grid = new Grid();
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(28) });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                // Left circular vector icon badge (1:1 Mac historyRow)
                string iconKey = item.Kind switch
                {
                    "receivedFile" => "IconDownload",
                    "sharedFile" => "IconUpload",
                    "receivedText" => "IconMessage",
                    _ => "IconSend"
                };
                var iconBadge = new Border
                {
                    Width = 23,
                    Height = 23,
                    CornerRadius = new CornerRadius(11.5),
                    Background = new SolidColorBrush(Color.FromArgb(42, badgeColor.R, badgeColor.G, badgeColor.B)),
                    VerticalAlignment = VerticalAlignment.Center,
                    HorizontalAlignment = HorizontalAlignment.Left,
                    Child = new Path
                    {
                        Data = (Geometry)FindResource(iconKey),
                        Stroke = new SolidColorBrush(badgeColor),
                        StrokeThickness = 1.9,
                        Stretch = Stretch.Uniform,
                        Width = 11.5,
                        Height = 11.5,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center
                    }
                };
                Grid.SetColumn(iconBadge, 0);
                grid.Children.Add(iconBadge);

                // Middle info stack
                var midStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(3, 0, 6, 0) };
                midStack.Children.Add(new TextBlock
                {
                    Text = item.Title,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10.8,
                    FontWeight = FontWeights.Medium,
                    Foreground = new SolidColorBrush(Color.FromArgb(238, 255, 255, 255)),
                    TextTrimming = TextTrimming.CharacterEllipsis
                });

                var metaRow = new StackPanel { Orientation = Orientation.Horizontal, Margin = new Thickness(0, 2, 0, 0) };
                metaRow.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(6),
                    Background = new SolidColorBrush(Color.FromArgb(40, badgeColor.R, badgeColor.G, badgeColor.B)),
                    Padding = new Thickness(5, 0.5, 5, 0.5),
                    Margin = new Thickness(0, 0, 5, 0),
                    Child = new TextBlock
                    {
                        Text = item.SourceTag,
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 8.8,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = new SolidColorBrush(badgeColor)
                    }
                });
                if (item.IsFile)
                {
                    metaRow.Children.Add(new TextBlock
                    {
                        Text = item.FormattedSize,
                        FontFamily = new FontFamily("Consolas"),
                        FontSize = 9.2,
                        Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                        Margin = new Thickness(0, 0, 5, 0),
                        VerticalAlignment = VerticalAlignment.Center
                    });
                }
                metaRow.Children.Add(new TextBlock
                {
                    Text = item.FormattedTime,
                    FontFamily = new FontFamily("Consolas"),
                    FontSize = 9.2,
                    Foreground = new SolidColorBrush(Color.FromArgb(160, 142, 142, 147)),
                    VerticalAlignment = VerticalAlignment.Center
                });
                midStack.Children.Add(metaRow);
                Grid.SetColumn(midStack, 1);
                grid.Children.Add(midStack);

                // Right circular action button (Folder or Copy, 1:1 Mac!)
                var actBtn = new Button
                {
                    Style = (Style)FindResource("NotchCircleButton"),
                    Width = 22,
                    Height = 22,
                    Background = new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                    ToolTip = item.IsFile ? "在资源管理器中显示" : "复制文字",
                    Content = new Path
                    {
                        Data = (Geometry)FindResource(item.IsFile ? "IconFolder" : "IconCopy"),
                        Stroke = new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)),
                        StrokeThickness = 1.8,
                        Stretch = Stretch.Uniform,
                        Width = 10.5,
                        Height = 10
                    }
                };
                actBtn.Click += (_, ev) =>
                {
                    ev.Handled = true;
                    if (captured.IsFile && !string.IsNullOrWhiteSpace(captured.FilePath))
                    {
                        ShelfService.RevealInExplorer(captured.FilePath);
                    }
                    else if (!string.IsNullOrWhiteSpace(captured.Text))
                    {
                        try { Clipboard.SetText(captured.Text); } catch { }
                    }
                };
                Grid.SetColumn(actBtn, 2);
                grid.Children.Add(actBtn);

                card.Child = grid;
                card.MouseLeftButtonUp += (_, _) =>
                {
                    if (captured.IsFile && !string.IsNullOrWhiteSpace(captured.FilePath))
                    {
                        ShelfService.RevealInExplorer(captured.FilePath);
                    }
                    else if (!string.IsNullOrWhiteSpace(captured.Text))
                    {
                        try { Clipboard.SetText(captured.Text); } catch { }
                    }
                };

                HistoryPanel.Children.Add(card);
            }
        }

        private void OnToggleServerClick(object sender, RoutedEventArgs e)
        {
            if (LanTransferService.Shared.IsRunning)
            {
                LanTransferService.Shared.StopServer();
            }
            else
            {
                if (!LanTransferService.Shared.StartServer(out string err))
                {
                    TopHintText.Text = err;
                    TopHintText.Visibility = Visibility.Visible;
                }
            }
        }

        private void OnCopyUrlClick(object sender, RoutedEventArgs e)
        {
            if (!string.IsNullOrEmpty(LanTransferService.Shared.ServerUrl))
            {
                try { Clipboard.SetText(LanTransferService.Shared.ServerUrl); } catch { }
            }
        }

        private void OnOpenFolderClick(object sender, RoutedEventArgs e) => LanTransferService.Shared.OpenSaveDirectory();
        private void OnClearListClick(object sender, RoutedEventArgs e) => LanTransferService.Shared.ClearItems();
        private void OnRefreshPeersClick(object sender, RoutedEventArgs e) => LanTransferService.Shared.RefreshPeersNow();
        private void OnCancelTransferClick(object sender, RoutedEventArgs e) => LanTransferService.Shared.CancelActiveTransfer();

        private void OnQrClick(object sender, MouseButtonEventArgs e)
        {
            string url = LanTransferService.Shared.ServerUrl;
            if (string.IsNullOrEmpty(url)) return;
            var popup = new QrPopupWindow("跨设备扫码快传", url, url);
            popup.Show();
        }

        private async void OnDropZoneClick(object sender, MouseButtonEventArgs e)
        {
            var dlg = new OpenFileDialog { Title = "选择要共享/发送的文件", Multiselect = true };
            if (dlg.ShowDialog() == true && dlg.FileNames.Length > 0)
            {
                await HandleIncomingLocalFilesAsync(dlg.FileNames);
            }
        }

        private async void OnSendClipboardClick(object sender, RoutedEventArgs e)
        {
            try
            {
                if (Clipboard.ContainsText())
                {
                    string txt = Clipboard.GetText();
                    if (string.IsNullOrWhiteSpace(txt)) return;

                    if (!LanTransferService.Shared.IsRunning)
                    {
                        LanTransferService.Shared.StartServer(out _);
                    }

                    var peer = ResolvePreferredAutoPeer(LanTransferService.Shared.DiscoveredPeers);
                    if (peer != null)
                    {
                        await LanTransferService.Shared.SendTextToPeerAsync(peer, txt);
                    }
                    else
                    {
                        LanTransferService.Shared.ShareLocalText(txt);
                    }
                    return;
                }

                if (Clipboard.ContainsImage())
                {
                    var img = Clipboard.GetImage();
                    if (img == null) return;
                    string tempDir = System.IO.Path.Combine(System.IO.Path.GetTempPath(), "LingYuClipboardSend");
                    System.IO.Directory.CreateDirectory(tempDir);
                    string tempPng = System.IO.Path.Combine(tempDir, $"剪贴板图片_{DateTime.Now:yyyyMMdd_HHmmss}.png");
                    var encoder = new System.Windows.Media.Imaging.PngBitmapEncoder();
                    encoder.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(img));
                    await using (var fs = System.IO.File.Create(tempPng))
                    {
                        encoder.Save(fs);
                    }
                    await HandleIncomingLocalFilesAsync(new[] { tempPng });
                }
            }
            catch { }
        }

        private void OnToggleComposeClick(object sender, RoutedEventArgs e)
        {
            _isComposing = !_isComposing;
            RenderState();
            if (_isComposing)
            {
                RequestKeyboardActivation?.Invoke();
                DraftTextBox.Focus();
            }
        }

        private async void OnSendDraftTextClick(object sender, RoutedEventArgs e)
        {
            string txt = DraftTextBox.Text?.Trim() ?? "";
            if (string.IsNullOrWhiteSpace(txt)) return;

            if (!LanTransferService.Shared.IsRunning)
            {
                LanTransferService.Shared.StartServer(out _);
            }

            var peer = ResolvePreferredAutoPeer(LanTransferService.Shared.DiscoveredPeers);
            if (peer != null)
            {
                await LanTransferService.Shared.SendTextToPeerAsync(peer, txt);
            }
            else
            {
                LanTransferService.Shared.ShareLocalText(txt);
            }

            DraftTextBox.Text = "";
            _isComposing = false;
            RenderState();
        }

        private void OnComposerFocus(object sender, KeyboardFocusChangedEventArgs e) => RequestKeyboardActivation?.Invoke();

        private async void OnPickFilesClick(object sender, RoutedEventArgs e)
        {
            e.Handled = true;
            var dlg = new OpenFileDialog { Title = "选择要共享/发送的文件", Multiselect = true };
            if (dlg.ShowDialog() == true && dlg.FileNames.Length > 0)
            {
                await HandleIncomingLocalFilesAsync(dlg.FileNames);
            }
        }

        public async System.Threading.Tasks.Task HandleDroppedFilesFromExternalAsync(string[] files)
        {
            await HandleIncomingLocalFilesAsync(files);
        }

        private async System.Threading.Tasks.Task HandleIncomingLocalFilesAsync(string[] files)
        {
            if (!LanTransferService.Shared.IsRunning)
            {
                LanTransferService.Shared.StartServer(out _);
            }

            var peer = ResolvePreferredAutoPeer(LanTransferService.Shared.DiscoveredPeers);
            if (peer != null)
            {
                await LanTransferService.Shared.SendFilesToPeerAsync(peer, files);
            }
            else
            {
                LanTransferService.Shared.ShareLocalFiles(files);
            }
        }

        private void OnDragOver(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop))
            {
                e.Effects = DragDropEffects.Copy;
                LeftDropPane.BorderBrush = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                LeftDropPane.Background = new SolidColorBrush(Color.FromArgb(26, 56, 189, 248));
                InnerDropDashed.Stroke = new SolidColorBrush(Color.FromRgb(56, 189, 248));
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

        private async void OnDrop(object sender, DragEventArgs e)
        {
            ResetDropHighlight();
            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                await HandleIncomingLocalFilesAsync(files);
            }
            e.Handled = true;
        }

        private void ResetDropHighlight()
        {
            LeftDropPane.BorderBrush = new SolidColorBrush(Color.FromArgb(30, 255, 255, 255));
            LeftDropPane.Background = new SolidColorBrush(Color.FromArgb(15, 255, 255, 255));
            InnerDropDashed.Stroke = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255));
        }
    }
}
