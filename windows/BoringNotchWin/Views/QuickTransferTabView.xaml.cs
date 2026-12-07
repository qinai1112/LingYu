using System;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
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

            StatusDot.Fill = new SolidColorBrush(running ? Color.FromRgb(34, 197, 94) : Color.FromArgb(140, 255, 255, 255));
            ToggleServerText.Text = running ? "已开启 · 关闭" : "开启快传";
            ToggleServerBtn.Background = new SolidColorBrush(running ? Color.FromArgb(56, 34, 197, 94) : Color.FromArgb(165, 56, 189, 248));
            ToggleServerBtn.Foreground = new SolidColorBrush(running ? Colors.White : Color.FromRgb(4, 19, 29));

            if (running && !string.IsNullOrEmpty(svc.ServerUrl))
            {
                UrlCopyText.Text = svc.ServerUrl.Replace("http://", "");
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
                ComposeToggleBtn.Content = "返回";
            }
            else if (running)
            {
                OffPlaceholder.Visibility = Visibility.Collapsed;
                RunningPane.Visibility = Visibility.Visible;
                ComposePane.Visibility = Visibility.Collapsed;
                ComposeToggleBtn.Content = "发文字";
            }
            else
            {
                OffPlaceholder.Visibility = Visibility.Visible;
                RunningPane.Visibility = Visibility.Collapsed;
                ComposePane.Visibility = Visibility.Collapsed;
                ComposeToggleBtn.Content = "发文字";
            }

            RenderPeers(svc.DiscoveredPeers);
            RenderProgress(svc.ActiveTransfer);
            RenderHistory(svc.GetItemsSnapshot());
        }

        private void RenderPeers(System.Collections.Generic.List<DiscoveredPeer> peers)
        {
            PeersStripPanel.Children.Clear();
            if (peers.Count == 0)
            {
                PeersStripPanel.Children.Add(new TextBlock
                {
                    Text = "🔍 未发现附近灵动岛（开启 Mac/Win 端快传即自动出现）",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 9.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(135, 255, 255, 255)),
                    VerticalAlignment = VerticalAlignment.Center
                });
                return;
            }

            foreach (var peer in peers)
            {
                var p = peer;
                var btn = new Button
                {
                    Content = $"⚡ 发给 {p.DeviceName} ({p.PlatformBadge})",
                    Style = (Style)FindResource("NotchPillButton"),
                    Padding = new Thickness(7, 2, 7, 2),
                    FontSize = 9.5,
                    Margin = new Thickness(0, 0, 5, 0),
                    Background = new SolidColorBrush(Color.FromArgb(52, 56, 189, 248)),
                    Foreground = new SolidColorBrush(Color.FromRgb(186, 230, 253)),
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
            string dirLabel = prog.Direction == "upload" ? "接收中" : "直传中";
            ProgressFileText.Text = $"{dirLabel}：{prog.FileName}";
            ProgressPctText.Text = $"{prog.Percent}% ({prog.SizeSummary})";
            ProgressBarCtrl.Value = prog.Percent;
        }

        private void RenderHistory(System.Collections.Generic.List<TransferItemModel> items)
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
                var card = new Border
                {
                    Margin = new Thickness(0, 0, 3, 4),
                    Padding = new Thickness(7, 5, 7, 5),
                    CornerRadius = new CornerRadius(8),
                    Background = new SolidColorBrush(item.IsIncoming ? Color.FromArgb(24, 34, 197, 94) : Color.FromArgb(16, 255, 255, 255)),
                    BorderBrush = new SolidColorBrush(item.IsIncoming ? Color.FromArgb(46, 34, 197, 94) : Color.FromArgb(22, 255, 255, 255)),
                    BorderThickness = new Thickness(1),
                    Cursor = Cursors.Hand
                };

                var grid = new Grid();
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var textStack = new StackPanel();
                textStack.Children.Add(new TextBlock
                {
                    Text = (item.IsFile ? "📄 " : "💬 ") + item.Title,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10.5,
                    Foreground = new SolidColorBrush(Color.FromArgb(240, 255, 255, 255)),
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                textStack.Children.Add(new TextBlock
                {
                    Text = $"{item.SourceTag} · {item.FormattedTime}" + (item.IsFile ? $" · {item.FormattedSize}" : ""),
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 9,
                    Foreground = new SolidColorBrush(Color.FromArgb(145, 255, 255, 255))
                });
                Grid.SetColumn(textStack, 0);
                grid.Children.Add(textStack);

                var actBtn = new Button
                {
                    Content = item.IsFile ? "定位" : "复制",
                    Style = (Style)FindResource("NotchPillButton"),
                    Padding = new Thickness(6, 2, 6, 2),
                    FontSize = 9.5,
                    VerticalAlignment = VerticalAlignment.Center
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
                Grid.SetColumn(actBtn, 1);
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

        private void OnQrClick(object sender, MouseButtonEventArgs e)
        {
            string url = LanTransferService.Shared.ServerUrl;
            if (string.IsNullOrEmpty(url)) return;
            var popup = new QrPopupWindow("手机扫码快传", url, url);
            popup.Show();
        }

        private async void OnSendClipboardClick(object sender, RoutedEventArgs e)
        {
            try
            {
                if (!Clipboard.ContainsText()) return;
                string txt = Clipboard.GetText();
                if (string.IsNullOrWhiteSpace(txt)) return;

                if (!LanTransferService.Shared.IsRunning)
                {
                    LanTransferService.Shared.StartServer(out _);
                }

                var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();
                if (peer != null)
                {
                    await LanTransferService.Shared.SendTextToPeerAsync(peer, txt);
                }
                else
                {
                    LanTransferService.Shared.ShareLocalText(txt);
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

            var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();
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

            var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();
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
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
            e.Handled = true;
        }

        private void OnDragLeave(object sender, DragEventArgs e)
        {
            LeftDropPane.BorderBrush = new SolidColorBrush(Color.FromArgb(28, 255, 255, 255));
        }

        private async void OnDrop(object sender, DragEventArgs e)
        {
            LeftDropPane.BorderBrush = new SolidColorBrush(Color.FromArgb(28, 255, 255, 255));
            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                await HandleIncomingLocalFilesAsync(files);
            }
            e.Handled = true;
        }
    }
}
