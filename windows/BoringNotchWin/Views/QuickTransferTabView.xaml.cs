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
        private string[]? _pendingFiles;
        private string? _pendingText;

        public bool IsPickingTarget => _pendingFiles != null || !string.IsNullOrWhiteSpace(_pendingText);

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

            if (!running)
            {
                _pendingFiles = null;
                _pendingText = null;
            }

            if (running && IsPickingTarget)
            {
                OffPlaceholder.Visibility = Visibility.Collapsed;
                RunningPane.Visibility = Visibility.Collapsed;
                ComposePane.Visibility = Visibility.Collapsed;
                TargetPickerPane.Visibility = Visibility.Visible;
                RenderTargetPicker(svc.DiscoveredPeers);
            }
            else if (_isComposing)
            {
                OffPlaceholder.Visibility = Visibility.Collapsed;
                RunningPane.Visibility = Visibility.Collapsed;
                TargetPickerPane.Visibility = Visibility.Collapsed;
                ComposePane.Visibility = Visibility.Visible;
                ComposeToggleText.Text = "二维码";
                ComposeToggleIcon.Data = (Geometry)FindResource("IconQr");
                ComposeToggleBtn.Background = new SolidColorBrush(Color.FromArgb(48, 56, 189, 248));
            }
            else if (running)
            {
                OffPlaceholder.Visibility = Visibility.Collapsed;
                TargetPickerPane.Visibility = Visibility.Collapsed;
                RunningPane.Visibility = Visibility.Visible;
                ComposePane.Visibility = Visibility.Collapsed;
                ComposeToggleText.Text = "发文字";
                ComposeToggleIcon.Data = (Geometry)FindResource("IconMessage");
                ComposeToggleBtn.Background = (Brush)FindResource("NotchSurfaceBrush");
            }
            else
            {
                OffPlaceholder.Visibility = Visibility.Visible;
                TargetPickerPane.Visibility = Visibility.Collapsed;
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

        private static List<DiscoveredPeer> SortPeers(IReadOnlyList<DiscoveredPeer> peers)
        {
            var kvm = KvmService.Shared;
            string prefId = kvm.Config.PreferredPeerId ?? "";
            return peers
                .OrderByDescending(p => !string.IsNullOrWhiteSpace(prefId) && string.Equals(p.PeerId, prefId, StringComparison.OrdinalIgnoreCase))
                .ThenByDescending(p => kvm.IsPeerTrusted(p.PeerId))
                .ThenBy(p => p.DeviceName, StringComparer.OrdinalIgnoreCase)
                .ToList();
        }

        private static bool ShouldShowTargetPicker(IReadOnlyList<DiscoveredPeer> sortedPeers)
        {
            if (sortedPeers.Count >= 2) return true;
            if (sortedPeers.Count == 1 &&
                !KvmService.Shared.IsPeerTrusted(sortedPeers[0].PeerId) &&
                SettingsService.Shared.Current.TransferOnlyPairedPeers)
            {
                return true;
            }
            return false;
        }

        private static DiscoveredPeer? ResolveSingleAutoPeer(IReadOnlyList<DiscoveredPeer> sortedPeers)
        {
            if (sortedPeers.Count != 1) return null;
            var only = sortedPeers[0];
            if (KvmService.Shared.IsPeerTrusted(only.PeerId) || !SettingsService.Shared.Current.TransferOnlyPairedPeers)
            {
                return only;
            }
            return null;
        }

        private void RenderTargetPicker(List<DiscoveredPeer> rawPeers)
        {
            var sorted = SortPeers(rawPeers);
            if (_pendingFiles != null)
            {
                TargetPickerHeaderText.Text = _pendingFiles.Length == 1
                    ? "发送文件给谁？"
                    : $"发送 {_pendingFiles.Length} 项给谁？";
                string firstName = System.IO.Path.GetFileName(_pendingFiles[0]);
                TargetPickerSubtitleText.Text = _pendingFiles.Length == 1
                    ? firstName
                    : $"{firstName} 等 {_pendingFiles.Length} 项";
            }
            else if (!string.IsNullOrWhiteSpace(_pendingText))
            {
                TargetPickerHeaderText.Text = "发送文字给谁？";
                string flat = _pendingText.Replace("\r\n", " ").Replace("\n", " ").Trim();
                TargetPickerSubtitleText.Text = flat.Length > 24 ? flat.Substring(0, 24) + "…" : flat;
            }

            TargetPickerListPanel.Children.Clear();

            foreach (var peer in sorted)
            {
                var target = peer;
                bool trusted = KvmService.Shared.IsPeerTrusted(target.PeerId);
                var tint = trusted ? Color.FromRgb(56, 189, 248) : Color.FromRgb(251, 146, 60);

                var row = new Grid();
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                var bolt = new Path
                {
                    Data = (Geometry)FindResource("IconBolt"),
                    Fill = new SolidColorBrush(tint),
                    Stretch = Stretch.Uniform,
                    Width = 9,
                    Height = 10.5,
                    Margin = new Thickness(0, 0, 6, 0),
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(bolt, 0);
                row.Children.Add(bolt);

                var nameTxt = new TextBlock
                {
                    Text = target.DeviceName,
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = Brushes.White,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(nameTxt, 1);
                row.Children.Add(nameTxt);

                var badges = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center, Margin = new Thickness(6, 0, 0, 0) };
                badges.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(6),
                    Background = new SolidColorBrush(trusted ? Color.FromArgb(46, 34, 197, 94) : Color.FromArgb(46, 251, 146, 60)),
                    Padding = new Thickness(5, 0.5, 5, 0.5),
                    Margin = new Thickness(0, 0, 4, 0),
                    Child = new TextBlock
                    {
                        Text = trusted ? "已配对" : "未配对",
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 8.2,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = new SolidColorBrush(trusted ? Color.FromRgb(74, 222, 128) : Color.FromRgb(251, 146, 60))
                    }
                });
                badges.Children.Add(new Border
                {
                    CornerRadius = new CornerRadius(6),
                    Background = new SolidColorBrush(Color.FromArgb(80, 0, 0, 0)),
                    Padding = new Thickness(4.5, 0.5, 4.5, 0.5),
                    Child = new TextBlock
                    {
                        Text = target.PlatformBadge,
                        FontSize = 8,
                        FontWeight = FontWeights.Bold,
                        Foreground = Brushes.White
                    }
                });
                Grid.SetColumn(badges, 2);
                row.Children.Add(badges);

                var btn = new Button
                {
                    Content = row,
                    HorizontalContentAlignment = HorizontalAlignment.Stretch,
                    Style = (Style)FindResource("NotchSegmentButton"),
                    Height = 27,
                    Padding = new Thickness(8, 0, 8, 0),
                    Margin = new Thickness(0, 0, 0, 4),
                    Background = new SolidColorBrush(Color.FromArgb((byte)(trusted ? 58 : 38), tint.R, tint.G, tint.B)),
                    BorderBrush = new SolidColorBrush(Color.FromArgb((byte)(trusted ? 155 : 115), tint.R, tint.G, tint.B)),
                    BorderThickness = new Thickness(0.8)
                };
                btn.Click += async (_, _) => await ConfirmTargetPeerAsync(target);
                TargetPickerListPanel.Children.Add(btn);
            }

            // Bottom option: share locally for Phone QR Web only
            var webRow = new Grid();
            webRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
            webRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            webRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var qrIcon = new Path
            {
                Data = (Geometry)FindResource("IconQr"),
                Stroke = new SolidColorBrush(Color.FromArgb(220, 255, 255, 255)),
                StrokeThickness = 1.7,
                Stretch = Stretch.Uniform,
                Width = 10,
                Height = 10,
                Margin = new Thickness(0, 0, 6, 0),
                VerticalAlignment = VerticalAlignment.Center
            };
            Grid.SetColumn(qrIcon, 0);
            webRow.Children.Add(qrIcon);

            var webLabel = new TextBlock
            {
                Text = "仅放入手机扫码页",
                FontFamily = (FontFamily)FindResource("NotchFont"),
                FontSize = 10,
                FontWeight = FontWeights.Medium,
                Foreground = new SolidColorBrush(Color.FromArgb(230, 255, 255, 255)),
                VerticalAlignment = VerticalAlignment.Center
            };
            Grid.SetColumn(webLabel, 1);
            webRow.Children.Add(webLabel);

            var webTag = new Border
            {
                CornerRadius = new CornerRadius(6),
                Background = new SolidColorBrush(Color.FromArgb(26, 255, 255, 255)),
                Padding = new Thickness(5, 0.5, 5, 0.5),
                Child = new TextBlock
                {
                    Text = "网页",
                    FontFamily = (FontFamily)FindResource("NotchFont"),
                    FontSize = 8,
                    Foreground = new SolidColorBrush(Color.FromRgb(160, 160, 165))
                }
            };
            Grid.SetColumn(webTag, 2);
            webRow.Children.Add(webTag);

            var webBtn = new Button
            {
                Content = webRow,
                HorizontalContentAlignment = HorizontalAlignment.Stretch,
                Style = (Style)FindResource("NotchSegmentButton"),
                Height = 25,
                Padding = new Thickness(8, 0, 8, 0),
                Background = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(46, 255, 255, 255)),
                BorderThickness = new Thickness(0.7)
            };
            webBtn.Click += (_, _) => ConfirmTargetWeb();
            TargetPickerListPanel.Children.Add(webBtn);
        }

        private async System.Threading.Tasks.Task ConfirmTargetPeerAsync(DiscoveredPeer target)
        {
            var files = _pendingFiles;
            var text = _pendingText;
            _pendingFiles = null;
            _pendingText = null;
            RenderState();

            if (files != null && files.Length > 0)
            {
                var (_, msg) = await LanTransferService.Shared.SendFilesToPeerAsync(target, files);
                TopHintText.Text = msg;
                TopHintText.Visibility = Visibility.Visible;
            }
            else if (!string.IsNullOrWhiteSpace(text))
            {
                var (_, msg) = await LanTransferService.Shared.SendTextToPeerAsync(target, text);
                TopHintText.Text = msg;
                TopHintText.Visibility = Visibility.Visible;
            }
        }

        private void ConfirmTargetWeb()
        {
            var files = _pendingFiles;
            var text = _pendingText;
            _pendingFiles = null;
            _pendingText = null;

            if (files != null && files.Length > 0)
            {
                LanTransferService.Shared.ShareLocalFiles(files);
            }
            else if (!string.IsNullOrWhiteSpace(text))
            {
                LanTransferService.Shared.ShareLocalText(text);
            }
            RenderState();
        }

        private void OnCancelTargetPickerClick(object sender, RoutedEventArgs e)
        {
            _pendingFiles = null;
            _pendingText = null;
            RenderState();
        }

        private void RenderPeers(List<DiscoveredPeer> rawPeers)
        {
            PeersStripPanel.Children.Clear();
            var peers = SortPeers(rawPeers);
            bool multi = ShouldShowTargetPicker(peers);
            var singleAuto = ResolveSingleAutoPeer(peers);

            DropPromptText.Text = multi
                ? "拖文件 · 松手选设备"
                : (singleAuto != null ? $"拖文件直传 {singleAuto.DeviceName}" : "拖文件/文件夹跨设备共享");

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
                bool trusted = KvmService.Shared.IsPeerTrusted(p.PeerId);
                var baseTint = trusted ? Color.FromRgb(56, 189, 248) : Color.FromRgb(251, 146, 60);
                var normalBg = new SolidColorBrush(Color.FromArgb((byte)(trusted ? 66 : 48), baseTint.R, baseTint.G, baseTint.B));
                var normalBorder = new SolidColorBrush(Color.FromArgb((byte)(trusted ? 145 : 120), baseTint.R, baseTint.G, baseTint.B));
                var hoverBg = new SolidColorBrush(Color.FromArgb(145, baseTint.R, baseTint.G, baseTint.B));

                var contentStack = new StackPanel { Orientation = Orientation.Horizontal, VerticalAlignment = VerticalAlignment.Center };
                contentStack.Children.Add(new Path
                {
                    Data = (Geometry)FindResource("IconBolt"),
                    Fill = new SolidColorBrush(trusted ? Color.FromRgb(125, 211, 252) : Color.FromRgb(253, 186, 116)),
                    Stretch = Stretch.Uniform,
                    Width = 8.5,
                    Height = 9.5,
                    Margin = new Thickness(0, 0, 3, 0),
                    VerticalAlignment = VerticalAlignment.Center
                });
                contentStack.Children.Add(new TextBlock
                {
                    Text = p.DeviceName,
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
                    Height = 22,
                    Padding = new Thickness(7.5, 0, 7.5, 0),
                    Margin = new Thickness(0, 0, 5, 0),
                    Background = normalBg,
                    BorderBrush = normalBorder,
                    BorderThickness = new Thickness(0.8),
                    AllowDrop = true,
                    ToolTip = $"点击选文件（或直接拖文件到此胶囊）直传给 {p.DeviceName} ({p.Ip}){(trusted ? " · 已配对" : " · 未配对")}"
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
                btn.DragOver += (_, ev) =>
                {
                    if (ev.Data.GetDataPresent(DataFormats.FileDrop))
                    {
                        ev.Effects = DragDropEffects.Copy;
                        btn.Background = hoverBg;
                        btn.BorderBrush = Brushes.White;
                        btn.BorderThickness = new Thickness(1.2);
                        ev.Handled = true;
                    }
                };
                btn.DragLeave += (_, _) =>
                {
                    btn.Background = normalBg;
                    btn.BorderBrush = normalBorder;
                    btn.BorderThickness = new Thickness(0.8);
                };
                btn.Drop += async (_, ev) =>
                {
                    btn.Background = normalBg;
                    btn.BorderBrush = normalBorder;
                    btn.BorderThickness = new Thickness(0.8);
                    if (ev.Data.GetDataPresent(DataFormats.FileDrop) &&
                        ev.Data.GetData(DataFormats.FileDrop) is string[] dropped && dropped.Length > 0)
                    {
                        ev.Handled = true;
                        ResetDropHighlight();
                        var (_, msg) = await LanTransferService.Shared.SendFilesToPeerAsync(p, dropped);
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

        private void OnQrDragOver(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop))
            {
                e.Effects = DragDropEffects.Copy;
                QrCodeBorder.BorderBrush = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                QrHintText.Text = "松手供扫码";
                QrHintText.Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                e.Handled = true;
            }
        }

        private void OnQrDragLeave(object sender, DragEventArgs e)
        {
            QrCodeBorder.BorderBrush = Brushes.Transparent;
            QrHintText.Text = "点码放大 · 拖码供扫";
            QrHintText.Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147));
        }

        private void OnQrDrop(object sender, DragEventArgs e)
        {
            QrCodeBorder.BorderBrush = Brushes.Transparent;
            QrHintText.Text = "点码放大 · 拖码供扫";
            QrHintText.Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147));
            ResetDropHighlight();
            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                e.Handled = true;
                if (!LanTransferService.Shared.IsRunning)
                {
                    LanTransferService.Shared.StartServer(out _);
                }
                LanTransferService.Shared.ShareLocalFiles(files);
            }
        }

        private async void OnDropZoneClick(object sender, MouseButtonEventArgs e)
        {
            var dlg = new OpenFileDialog { Title = "选择要共享/发送的文件", Multiselect = true };
            if (dlg.ShowDialog() == true && dlg.FileNames.Length > 0)
            {
                await HandleIncomingLocalFilesAsync(dlg.FileNames);
            }
        }

        private async System.Threading.Tasks.Task HandleIncomingTextAsync(string text)
        {
            string trimmed = text.Trim();
            if (string.IsNullOrWhiteSpace(trimmed)) return;

            bool autoStarted = false;
            if (!LanTransferService.Shared.IsRunning)
            {
                LanTransferService.Shared.StartServer(out _);
                autoStarted = true;
            }
            if (autoStarted)
            {
                await System.Threading.Tasks.Task.Delay(260);
            }

            var sorted = SortPeers(LanTransferService.Shared.DiscoveredPeers);
            if (ShouldShowTargetPicker(sorted))
            {
                _pendingFiles = null;
                _pendingText = trimmed;
                _isComposing = false;
                RenderState();
                return;
            }

            var peer = ResolveSingleAutoPeer(sorted);
            if (peer != null)
            {
                await LanTransferService.Shared.SendTextToPeerAsync(peer, trimmed);
            }
            else
            {
                LanTransferService.Shared.ShareLocalText(trimmed);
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
                    await HandleIncomingTextAsync(txt);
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
            _pendingFiles = null;
            _pendingText = null;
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

            DraftTextBox.Text = "";
            _isComposing = false;
            await HandleIncomingTextAsync(txt);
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

        public async System.Threading.Tasks.Task HandleDroppedTextFromExternalAsync(string text)
        {
            await HandleIncomingTextAsync(text);
        }

        private async System.Threading.Tasks.Task HandleIncomingLocalFilesAsync(string[] files)
        {
            if (files == null || files.Length == 0) return;

            bool autoStarted = false;
            if (!LanTransferService.Shared.IsRunning)
            {
                LanTransferService.Shared.StartServer(out _);
                autoStarted = true;
            }
            if (autoStarted)
            {
                await System.Threading.Tasks.Task.Delay(280);
            }

            var sorted = SortPeers(LanTransferService.Shared.DiscoveredPeers);
            if (ShouldShowTargetPicker(sorted))
            {
                _pendingText = null;
                _pendingFiles = files;
                _isComposing = false;
                RenderState();
                return;
            }

            var peer = ResolveSingleAutoPeer(sorted);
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
            if (e.Data.GetDataPresent(DataFormats.FileDrop) || e.Data.GetDataPresent(DataFormats.UnicodeText))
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
            else if (e.Data.GetDataPresent(DataFormats.UnicodeText) &&
                     e.Data.GetData(DataFormats.UnicodeText) is string text && !string.IsNullOrWhiteSpace(text))
            {
                await HandleIncomingTextAsync(text);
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
