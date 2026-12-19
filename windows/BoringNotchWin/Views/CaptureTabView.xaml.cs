using System;
using System.Linq;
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
    public partial class CaptureTabView : UserControl
    {
        private bool _isRecordingMode;
        private Point _dragStartPoint;
        private string? _dragCandidatePath;

        public event Action? StartScreenshotRequested;
        public event Action? StartScrollingCaptureRequested;
        public event Action<string>? OcrTranslateRequested;
        public event Action? StartFullscreenRecordingRequested;
        public event Action? StartRegionRecordingRequested;

        public CaptureTabView()
        {
            InitializeComponent();

            ScreenshotService.Shared.ItemsChanged += () => Dispatcher.BeginInvoke(RenderGallery);
            ScreenshotService.Shared.PinnedChanged += () => Dispatcher.BeginInvoke(UpdatePinBadge);


            ScreenRecorderService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderRecordingState);
            ScreenRecorderService.Shared.ItemsChanged += () => Dispatcher.BeginInvoke(RenderRecordingGallery);

            ConverterService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderRecordingState);
            SettingsService.Shared.SettingsChanged += () => Dispatcher.BeginInvoke(RenderRecordingState);

            Loaded += (_, _) =>
            {
                UpdateSubModeUi();
                RenderGallery();
                UpdatePinBadge();
                RenderRecordingState();
                RenderRecordingGallery();
            };

            IsVisibleChanged += (_, e) =>
            {
                if ((bool)e.NewValue && _isRecordingMode)
                {
                    _ = ScreenRecorderService.Shared.EnsureInitializedAsync();
                }
            };
        }

        public void SwitchToScreenshots()
        {
            _isRecordingMode = false;
            UpdateSubModeUi();
            RenderGallery();
        }

        public void SwitchToRecordingSubMode()
        {
            _isRecordingMode = true;
            _ = ScreenRecorderService.Shared.EnsureInitializedAsync();
            UpdateSubModeUi();
            RenderRecordingState();
            RenderRecordingGallery();
        }

        private void ShowStatus(string message)
        {
            OperationFeedback.Post(message);
        }

        private void UpdateSubModeUi()
        {
            var config = SettingsService.Shared.Current;
            if (config.RememberLastTab && config.LastRecordingMode != _isRecordingMode)
            {
                config.LastRecordingMode = _isRecordingMode;
                SettingsService.Shared.SaveSilent();
            }
            SetSegmentStyle(SubScreenshotsBtn, !_isRecordingMode);
            SetSegmentStyle(SubRecordingBtn, _isRecordingMode);
            ScreenshotsBody.Visibility = _isRecordingMode ? Visibility.Collapsed : Visibility.Visible;
            RecordingBody.Visibility = _isRecordingMode ? Visibility.Visible : Visibility.Collapsed;
            ScreenshotActionsPanel.Visibility = _isRecordingMode ? Visibility.Collapsed : Visibility.Visible;
            RecordingActionsPanel.Visibility = _isRecordingMode ? Visibility.Visible : Visibility.Collapsed;
            CountLabel.Visibility = _isRecordingMode ? Visibility.Collapsed : Visibility.Visible;
            EncoderPill.Visibility = _isRecordingMode ? Visibility.Visible : Visibility.Collapsed;
        }

        private static void SetSegmentStyle(Button btn, bool active)
        {
            btn.Background = new SolidColorBrush(active ? Color.FromArgb(46, 255, 255, 255) : Colors.Transparent);
            btn.Foreground = new SolidColorBrush(active ? Colors.White : Color.FromRgb(142, 142, 147));
            btn.FontWeight = active ? FontWeights.SemiBold : FontWeights.Normal;
        }

        private void UpdatePinBadge()
        {
            int count = ScreenshotService.Shared.PinnedCount;
            ClosePinsBtn.Visibility = count > 0 ? Visibility.Visible : Visibility.Collapsed;
            ClosePinsText.Text = $"收起贴图({count})";
        }

        // MARK: - Screenshots Gallery

        private void RenderGallery()
        {
            var items = ScreenshotService.Shared.Items;
            CountLabel.Text = items.Count > 0 ? $"{items.Count} 张" : "";
            MergePdfBtn.Visibility = items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
            ClearAllBtn.Visibility = items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;

            if (items.Count == 0)
            {
                CardsPanel.Children.Clear();
                EmptyStateHost.Visibility = Visibility.Visible;
                CardsScroll.Visibility = Visibility.Collapsed;
                return;
            }

            EmptyStateHost.Visibility = Visibility.Collapsed;
            CardsScroll.Visibility = Visibility.Visible;
            CardsPanel.Children.Clear();

            foreach (var item in items)
            {
                CardsPanel.Children.Add(BuildScreenshotCard(item));
            }
        }

        private static (double W, double H) GetScreenshotCardSize() => (SettingsService.Shared.Current.NotchExpandedSize ?? "standard").ToLowerInvariant() switch
        {
            "large" => (204, 130),
            "extralarge" => (248, 160),
            _ => (162, 102)
        };

        private static (double W, double H) GetRecordingCardSize() => (SettingsService.Shared.Current.NotchExpandedSize ?? "standard").ToLowerInvariant() switch
        {
            "large" => (208, 130),
            "extralarge" => (252, 160),
            _ => (166, 102)
        };

        public void RefreshResponsiveLayout()
        {
            RenderGallery();
            RenderRecordingGallery();
        }

        private Border BuildScreenshotCard(ScreenshotItem item)
        {
            var captured = item;
            var (cw, ch) = GetScreenshotCardSize();
            var card = new Border
            {
                Width = cw,
                Height = ch,
                Margin = new Thickness(0, 0, 10, 0),
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)),
                BorderThickness = new Thickness(1),
                ClipToBounds = true,
                Cursor = Cursors.Hand,
                ToolTip = $"{item.FileName} ({item.PixelWidth}×{item.PixelHeight})\n按住拖动可拖出到微信/QQ/桌面，双击打开原图"
            };

            var root = new Grid();
            if (item.Thumbnail != null)
            {
                root.Children.Add(new Image { Source = item.Thumbnail, Stretch = Stretch.UniformToFill });
            }

            var overlay = new Grid { Visibility = Visibility.Collapsed };

            var delBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 20,
                Height = 20,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(6),
                Background = new SolidColorBrush(Color.FromArgb(185, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(64, 255, 255, 255)),
                ToolTip = "丢弃此截图",
                Content = new Path
                {
                    Data = (Geometry)FindResource("IconClose"),
                    Stroke = Brushes.White,
                    StrokeThickness = 2.1,
                    Stretch = Stretch.Uniform,
                    Width = 8,
                    Height = 8
                }
            };
            delBtn.Click += (_, ev) =>
            {
                ev.Handled = true;
                ScreenshotService.Shared.Delete(captured);
            };
            overlay.Children.Add(delBtn);

            var actionCapsule = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, 0, 6),
                Padding = new Thickness(4, 2.5, 4, 2.5),
                CornerRadius = new CornerRadius(10),
                Background = new SolidColorBrush(Color.FromArgb(215, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(52, 255, 255, 255)),
                BorderThickness = new Thickness(0.7)
            };

            var row = new StackPanel { Orientation = Orientation.Horizontal };
            row.Children.Add(MakeCardIcon("IconPencil", Color.FromRgb(74, 222, 128), "极简标注 / 打码（矩形、箭头、马赛克、序号）",
                () => ScreenshotService.Shared.OpenAnnotator(captured.FilePath), width: 20));

            row.Children.Add(MakeCardIcon("IconPin", Color.FromRgb(251, 146, 60), "钉在屏幕上（悬浮贴图）",
                () => ScreenshotService.Shared.PinImageToScreen(captured.FilePath), width: 20));

            row.Children.Add(MakeCardIcon("IconOcr", Color.FromRgb(56, 189, 248), "纯文字提取（Windows 离线 OCR 复制）", async () =>
            {
                ShowStatus("正在离线识别文字…");
                var (ok, res) = await ImageToolsService.RecognizeTextOfflineAsync(captured.FilePath);
                if (ok)
                {
                    try { Clipboard.SetText(res); } catch { }
                    ShowStatus("已复制识别文字");
                }
                else
                {
                    ShowStatus(res);
                }
            }, width: 20));

            row.Children.Add(MakeCardIcon("IconTranslate", Color.FromRgb(125, 211, 252), "识别图中文字并翻译",
                () => OcrTranslateRequested?.Invoke(captured.FilePath), width: 20));

            row.Children.Add(MakeCardIcon("IconCopy", Colors.White, "复制图片", () =>
            {
                ScreenshotService.Shared.CopyToClipboard(captured);
                ShowStatus("已复制图片到剪贴板");
            }, width: 20));

            row.Children.Add(MakeCardIcon("IconQr", Color.FromRgb(192, 132, 252), "识别图中二维码", () =>
            {
                var (ok, res) = ImageToolsService.DecodeQrCode(captured.FilePath);
                if (ok)
                {
                    try { Clipboard.SetText(res); } catch { }
                    ShowStatus($"二维码已复制：{res}");
                }
                else
                {
                    ShowStatus(res);
                }
            }, width: 20));

            row.Children.Add(MakeCardIcon("IconFolder", Color.FromArgb(220, 255, 255, 255), "另存原图到桌面",
                () => ScreenshotService.Shared.SaveToDesktop(captured), width: 20));

            actionCapsule.Child = row;
            overlay.Children.Add(actionCapsule);
            root.Children.Add(overlay);
            card.Child = root;

            card.MouseEnter += (_, _) =>
            {
                card.BorderBrush = new SolidColorBrush(Color.FromArgb(115, 255, 255, 255));
                overlay.Visibility = Visibility.Visible;
            };
            card.MouseLeave += (_, _) =>
            {
                card.BorderBrush = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255));
                overlay.Visibility = Visibility.Collapsed;
            };

            card.MouseLeftButtonDown += (_, ev) =>
            {
                if (ev.ClickCount == 2)
                {
                    ScreenshotService.Shared.OpenFile(captured);
                    return;
                }
                _dragStartPoint = ev.GetPosition(this);
                _dragCandidatePath = captured.FilePath;
            };

            var ctxMenu = new ContextMenu();
            var annotateMenu = new MenuItem { Header = "标注 / 打码" };
            annotateMenu.Click += (_, _) => ScreenshotService.Shared.OpenAnnotator(captured.FilePath);
            ctxMenu.Items.Add(annotateMenu);
            var pinMenu = new MenuItem { Header = "钉在屏幕上（悬浮贴图）" };
            pinMenu.Click += (_, _) => ScreenshotService.Shared.PinImageToScreen(captured.FilePath);
            ctxMenu.Items.Add(pinMenu);
            var chainMenu = new MenuItem { Header = "文件操作链…" };
            chainMenu.Click += (_, _) => WorkspaceWindow.Open(1, new[] { captured.FilePath });
            ctxMenu.Items.Add(chainMenu);
            var copyMenu = new MenuItem { Header = "复制图片" };
            copyMenu.Click += (_, _) =>
            {
                ScreenshotService.Shared.CopyToClipboard(captured);
                ShowStatus("已复制图片到剪贴板");
            };
            ctxMenu.Items.Add(copyMenu);
            var saveMenu = new MenuItem { Header = "另存原图到桌面" };
            saveMenu.Click += (_, _) => ScreenshotService.Shared.SaveToDesktop(captured);
            ctxMenu.Items.Add(saveMenu);
            ctxMenu.Items.Add(new Separator());
            var delMenu = new MenuItem { Header = "删除截图" };
            delMenu.Click += (_, _) => ScreenshotService.Shared.Delete(captured);
            ctxMenu.Items.Add(delMenu);
            card.ContextMenu = ctxMenu;

            card.MouseMove += (_, ev) =>
            {
                if (ev.LeftButton == MouseButtonState.Pressed && _dragCandidatePath == captured.FilePath)
                {
                    var pos = ev.GetPosition(this);
                    if (Math.Abs(pos.X - _dragStartPoint.X) > 6 || Math.Abs(pos.Y - _dragStartPoint.Y) > 6)
                    {
                        string path = _dragCandidatePath;
                        var itemRef = captured;
                        _dragCandidatePath = null;
                        var data = new DataObject(DataFormats.FileDrop, new[] { path });
                        var effect = DragDrop.DoDragDrop(card, data, DragDropEffects.Copy);
                        if (effect != DragDropEffects.None && SettingsService.Shared.Current.ScreenshotRemoveAfterDrag)
                        {
                            ScreenshotService.Shared.Delete(itemRef);
                        }
                    }
                }
            };

            return card;
        }

        // MARK: - Phase 3 Screen Recording Controls & Gallery

        private void RenderRecordingState()
        {
            var rec = ScreenRecorderService.Shared;
            var s = SettingsService.Shared.Current;

            SubRecDot.Visibility = rec.IsRecording ? Visibility.Visible : Visibility.Collapsed;
            EncoderPillText.Text = rec.EncoderBadge;
            RecFpsBtn.Content = $"{s.RecordingFPS}fps";

            var accentColor = ResolveAccentColor();
            var mutedColor = Color.FromRgb(142, 142, 147);

            RecSysAudioBtn.Background = new SolidColorBrush(s.RecordingCaptureSystemAudio ? Color.FromArgb(40, accentColor.R, accentColor.G, accentColor.B) : Color.FromArgb(20, 255, 255, 255));
            RecSysAudioIcon.Stroke = new SolidColorBrush(s.RecordingCaptureSystemAudio ? accentColor : mutedColor);

            RecMicBtn.Background = new SolidColorBrush(s.RecordingCaptureMicrophone ? Color.FromArgb(40, accentColor.R, accentColor.G, accentColor.B) : Color.FromArgb(20, 255, 255, 255));
            RecMicIcon.Stroke = new SolidColorBrush(s.RecordingCaptureMicrophone ? accentColor : mutedColor);

            RecRippleBtn.Background = new SolidColorBrush(s.RecordingClickHighlight ? Color.FromArgb(40, accentColor.R, accentColor.G, accentColor.B) : Color.FromArgb(20, 255, 255, 255));
            RecRippleIcon.Stroke = new SolidColorBrush(s.RecordingClickHighlight ? accentColor : mutedColor);

            bool busy = rec.IsRecording || rec.IsFinalizing;
            StartFullRecBtn.Visibility = busy ? Visibility.Collapsed : Visibility.Visible;
            StartRegionRecBtn.Visibility = busy ? Visibility.Collapsed : Visibility.Visible;
            PauseRecBtn.Visibility = rec.IsRecording ? Visibility.Visible : Visibility.Collapsed;
            PauseRecBtn.Content = rec.IsPaused ? "继续" : "暂停";
            StopRecBtn.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
            StopRecBtn.IsEnabled = rec.IsRecording && !rec.IsFinalizing;
            StopRecLabel.Text = rec.IsFinalizing ? "保存中…" : $"停止 {rec.FormattedElapsed}";

            bool hasFfmpeg = rec.IsFfmpegAvailable;
            RecNeedFfmpegHost.Visibility = !hasFfmpeg ? Visibility.Visible : Visibility.Collapsed;
            if (!hasFfmpeg && ConverterService.Shared.IsDownloadingFfmpeg)
            {
                RecInstallFfmpegBtn.IsEnabled = false;
                RecInstallFfmpegBtn.Content = ConverterService.Shared.StageText;
            }
            else
            {
                RecInstallFfmpegBtn.IsEnabled = true;
                RecInstallFfmpegBtn.Content = "一键自动配置录屏引擎 (FFmpeg)";
            }

            if (hasFfmpeg)
            {
                RecEmptyHost.Visibility = rec.Items.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
                RecCardsScroll.Visibility = rec.Items.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
                RecEmptyTitle.Text = rec.IsRecording
                    ? $"正在录制中 ({rec.FormattedElapsed}) · 点击右上角或收起态红点即可停止并保存"
                    : "点击右上角「全屏录屏」或「框选」开始硬件加速录制";
            }
            else
            {
                RecEmptyHost.Visibility = Visibility.Collapsed;
                RecCardsScroll.Visibility = Visibility.Collapsed;
            }
        }

        private void RenderRecordingGallery()
        {
            var items = ScreenRecorderService.Shared.Items;
            if (!ScreenRecorderService.Shared.IsFfmpegAvailable) return;

            if (items.Count == 0)
            {
                RecCardsPanel.Children.Clear();
                RecEmptyHost.Visibility = Visibility.Visible;
                RecCardsScroll.Visibility = Visibility.Collapsed;
                return;
            }

            RecEmptyHost.Visibility = Visibility.Collapsed;
            RecCardsScroll.Visibility = Visibility.Visible;
            RecCardsPanel.Children.Clear();

            foreach (var item in items)
            {
                RecCardsPanel.Children.Add(BuildRecordingCard(item));
            }
        }

        private Border BuildRecordingCard(RecordingItem item)
        {
            var captured = item;
            var (cw, ch) = GetRecordingCardSize();
            var card = new Border
            {
                Width = cw,
                Height = ch,
                Margin = new Thickness(0, 0, 10, 0),
                CornerRadius = new CornerRadius(12),
                Background = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255)),
                BorderThickness = new Thickness(1),
                ClipToBounds = true,
                Cursor = Cursors.Hand,
                ToolTip = $"{item.FileName} ({item.FormattedDuration} · {item.FormattedSize})\n双击播放 · 悬停点剪刀打开独立精剪浮窗 · 按住拖出发送"
            };

            var root = new Grid();
            if (item.Thumbnail != null)
            {
                root.Children.Add(new Image { Source = item.Thumbnail, Stretch = Stretch.UniformToFill });
            }
            else
            {
                root.Children.Add(new Path
                {
                    Data = (Geometry)FindResource("IconRecord"),
                    Stroke = new SolidColorBrush(Color.FromArgb(90, 255, 255, 255)),
                    StrokeThickness = 1.8,
                    Stretch = Stretch.Uniform,
                    Width = 24,
                    Height = 24
                });
            }

            // Duration + size chip at top-left
            var durBadge = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(6),
                Padding = new Thickness(6, 1.5, 6, 1.5),
                CornerRadius = new CornerRadius(7),
                Background = new SolidColorBrush(Color.FromArgb(190, 0, 0, 0)),
                Child = new TextBlock
                {
                    Text = $"{item.FormattedDuration} · {item.FormattedSize}",
                    FontFamily = new FontFamily("Consolas, Microsoft YaHei UI"),
                    FontSize = 9.2,
                    Foreground = Brushes.White
                }
            };
            root.Children.Add(durBadge);

            var overlay = new Grid { Visibility = Visibility.Collapsed };

            var delBtn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = 20,
                Height = 20,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(6),
                Background = new SolidColorBrush(Color.FromArgb(185, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(64, 255, 255, 255)),
                ToolTip = "删除此录屏",
                Content = new Path
                {
                    Data = (Geometry)FindResource("IconClose"),
                    Stroke = Brushes.White,
                    StrokeThickness = 2.1,
                    Stretch = Stretch.Uniform,
                    Width = 8,
                    Height = 8
                }
            };
            delBtn.Click += (_, ev) =>
            {
                ev.Handled = true;
                ScreenRecorderService.Shared.Delete(captured);
            };
            overlay.Children.Add(delBtn);

            var actionCapsule = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, 0, 6),
                Padding = new Thickness(6, 2.5, 6, 2.5),
                CornerRadius = new CornerRadius(10),
                Background = new SolidColorBrush(Color.FromArgb(220, 0, 0, 0)),
                BorderBrush = new SolidColorBrush(Color.FromArgb(56, 255, 255, 255)),
                BorderThickness = new Thickness(0.7)
            };

            var row = new StackPanel { Orientation = Orientation.Horizontal };
            row.Children.Add(MakeCardIcon("IconScissors", Color.FromRgb(56, 189, 248), "打开独立精剪浮窗（裁剪 / 压缩 MP4 / 导 GIF）", () =>
            {
                var trimWin = new VideoTrimWindow(captured.FilePath);
                trimWin.Show();
                trimWin.Activate();
            }));
            row.Children.Add(MakeCardIcon("IconPlay", Colors.White, "立即播放录屏",
                () => ScreenRecorderService.Shared.OpenFile(captured)));
            row.Children.Add(MakeCardIcon("IconDownload", Color.FromRgb(74, 222, 128), "另存到桌面",
                () => ScreenRecorderService.Shared.SaveToDesktop(captured)));
            row.Children.Add(MakeCardIcon("IconFolder", Color.FromArgb(220, 255, 255, 255), "在资源管理器中定位",
                () => ShelfService.RevealInExplorer(captured.FilePath)));

            actionCapsule.Child = row;
            overlay.Children.Add(actionCapsule);
            root.Children.Add(overlay);
            card.Child = root;

            card.MouseEnter += (_, _) =>
            {
                card.BorderBrush = new SolidColorBrush(Color.FromArgb(115, 255, 255, 255));
                overlay.Visibility = Visibility.Visible;
            };
            card.MouseLeave += (_, _) =>
            {
                card.BorderBrush = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255));
                overlay.Visibility = Visibility.Collapsed;
            };

            card.MouseLeftButtonDown += (_, ev) =>
            {
                if (ev.ClickCount == 2)
                {
                    ScreenRecorderService.Shared.OpenFile(captured);
                    return;
                }
                _dragStartPoint = ev.GetPosition(this);
                _dragCandidatePath = captured.FilePath;
            };

            card.MouseMove += (_, ev) =>
            {
                if (ev.LeftButton == MouseButtonState.Pressed && _dragCandidatePath == captured.FilePath)
                {
                    var pos = ev.GetPosition(this);
                    if (Math.Abs(pos.X - _dragStartPoint.X) > 6 || Math.Abs(pos.Y - _dragStartPoint.Y) > 6)
                    {
                        string path = _dragCandidatePath;
                        _dragCandidatePath = null;
                        DragDrop.DoDragDrop(card, new DataObject(DataFormats.FileDrop, new[] { path }), DragDropEffects.Copy);
                    }
                }
            };

            return card;
        }

        private Button MakeCardIcon(string iconKey, Color tint, string tooltip, Action onClick, double width = 24)
        {
            var btn = new Button
            {
                Style = (Style)FindResource("NotchCircleButton"),
                Width = width,
                Height = 19,
                Background = Brushes.Transparent,
                Margin = new Thickness(0.5, 0, 0.5, 0),
                ToolTip = tooltip,
                Content = new Path
                {
                    Data = (Geometry)FindResource(iconKey),
                    Stroke = new SolidColorBrush(tint),
                    StrokeThickness = 1.8,
                    Stretch = Stretch.Uniform,
                    Width = 10.5,
                    Height = 10.5
                }
            };
            btn.Click += (_, ev) =>
            {
                ev.Handled = true;
                onClick();
            };
            return btn;
        }

        private static Color ResolveAccentColor()
        {
            try
            {
                if (ColorConverter.ConvertFromString(SettingsService.Shared.Current.AccentColorHex) is Color c)
                    return c;
            }
            catch { }
            return Color.FromRgb(56, 189, 248);
        }

        private void OnModeScreenshotsClick(object sender, RoutedEventArgs e)
        {
            _isRecordingMode = false;
            UpdateSubModeUi();
        }

        private void OnModeRecordingClick(object sender, RoutedEventArgs e)
        {
            _isRecordingMode = true;
            _ = ScreenRecorderService.Shared.EnsureInitializedAsync();
            UpdateSubModeUi();
            RenderRecordingState();
            RenderRecordingGallery();
        }

        private void OnStartScreenshotClick(object sender, RoutedEventArgs e) => StartScreenshotRequested?.Invoke();
        private void OnClosePinsClick(object sender, RoutedEventArgs e) => ScreenshotService.Shared.CloseAllPins();
        private void OnStartScrollingCaptureClick(object sender, RoutedEventArgs e) => StartScrollingCaptureRequested?.Invoke();
        private void OnOpenFolderClick(object sender, RoutedEventArgs e) => ScreenshotService.Shared.OpenFolder();
        private void OpenLibrary(object sender, RoutedEventArgs e) => LibraryWindow.Open();
        private void OnClearAllClick(object sender, RoutedEventArgs e) => ScreenshotService.Shared.ClearAll();

        private void OnCycleRecFpsClick(object sender, RoutedEventArgs e)
        {
            var s = SettingsService.Shared.Current;
            s.RecordingFPS = s.RecordingFPS switch
            {
                144 => 60,
                60 => 30,
                _ => 144
            };
            SettingsService.Shared.Save();
            RenderRecordingState();
        }

        private void OnToggleRecSysAudioClick(object sender, RoutedEventArgs e)
        {
            SettingsService.Shared.Current.RecordingCaptureSystemAudio = !SettingsService.Shared.Current.RecordingCaptureSystemAudio;
            SettingsService.Shared.Save();
            RenderRecordingState();
        }

        private void OnToggleRecMicClick(object sender, RoutedEventArgs e)
        {
            SettingsService.Shared.Current.RecordingCaptureMicrophone = !SettingsService.Shared.Current.RecordingCaptureMicrophone;
            SettingsService.Shared.Save();
            RenderRecordingState();
        }

        private void OnToggleRecRippleClick(object sender, RoutedEventArgs e)
        {
            SettingsService.Shared.Current.RecordingClickHighlight = !SettingsService.Shared.Current.RecordingClickHighlight;
            SettingsService.Shared.Save();
            RenderRecordingState();
        }

        private void OnOpenRecordingsFolderClick(object sender, RoutedEventArgs e) => ScreenRecorderService.Shared.OpenFolder();
        private void OnStartFullRecordClick(object sender, RoutedEventArgs e) => StartFullscreenRecordingRequested?.Invoke();
        private void OnStartRegionRecordClick(object sender, RoutedEventArgs e) => StartRegionRecordingRequested?.Invoke();
        private async void OnPauseRecordClick(object sender, RoutedEventArgs e) => await ScreenRecorderService.Shared.TogglePauseAsync();
        private async void OnStopRecordClick(object sender, RoutedEventArgs e) => await ScreenRecorderService.Shared.StopRecordingAsync();
        private async void OnInstallRecFfmpegClick(object sender, RoutedEventArgs e) => await ConverterService.Shared.InstallFfmpegOneClickAsync();

        private async void OnMergePdfClick(object sender, RoutedEventArgs e)
        {
            var paths = ScreenshotService.Shared.Items.Reverse().Select(i => i.FilePath).ToList();
            if (paths.Count == 0) return;

            try
            {
                ShowStatus("正在合并 PDF…");
                string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                string outPdf = ImageToolsService.MakeUniqueOutputPath(desktop, $"灵屿截图合并_{DateTime.Now:yyyyMMdd_HHmm}", "pdf");
                await Task.Run(() => ImageToolsService.MergeImagesToPdf(paths, outPdf));
                ShowStatus($"已保存 {paths.Count} 页 PDF 到桌面");
                ShelfService.RevealInExplorer(outPdf);
            }
            catch (Exception ex)
            {
                ShowStatus($"合并 PDF 失败：{ex.Message}");
            }
        }
    }
}
