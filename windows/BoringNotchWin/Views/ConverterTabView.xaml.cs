using System;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Controls.Primitives;
using System.Windows.Input;
using System.Windows.Media;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;
using IOPath = System.IO.Path;

namespace BoringNotchWin.Views
{
    public partial class ConverterTabView : UserControl
    {
        private bool _isEditingCompressPwd;
        private bool _showCompressPwdPlain;
        private bool _showExtractPwdPlain;
        private bool _manualExtractPwdRow;
        private Point _dragOutStart;
        private bool _dragOutArmed;
        private ArchivePreviewWindow? _previewWindow;
        private ConvertTabSubMode? _hoveredModePill;
        private string _smartSizePreset = "2MB";
        private string _smartOutputFormat = "keep";
        private string _smartResizeMode = "keep";
        private bool _smartPreferRes = true;
        private bool _smartStripExif = true;
        private bool _smartOverwrite = false;
        private bool _smartZip = false;
        private bool _smartRename = false;
        private string _pdfCompressLevel = "balanced";

        public event Action? SwitchToTransferRequested;
        public event Action? RequestKeyboardActivation;

        public ConverterTabView()
        {
            InitializeComponent();
            ConverterService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderState);
            ArchiveService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderState);
            SmartFileProcessorService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderState);
            PdfToolboxService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderState);
            Loaded += (_, _) =>
            {
                ConverterService.Shared.RefreshFfmpegAvailability();
                ArchiveService.Shared.RefreshEngineAvailability();
                RenderState();
            };
        }

        public void HandleExternalDroppedFiles(string[] files)
        {
            ArchiveService.Shared.RouteIncomingPaths(files);
        }

        private void RenderState()
        {
            var arch = ArchiveService.Shared;
            var conv = ConverterService.Shared;
            var mode = arch.ActiveSubMode;

            // Four-mode switcher visual state
            var accentBrush = (Brush)Application.Current.Resources["NotchAccentBrush"];
            var mutedBrush = new SolidColorBrush(Color.FromArgb(154, 255, 255, 255));
            var hitTransparent = new SolidColorBrush(Color.FromArgb(1, 255, 255, 255));
            var activeBg = new SolidColorBrush(Color.FromArgb(42, 255, 255, 255));
            var hoverBg = new SolidColorBrush(Color.FromArgb(72, 56, 189, 248));

            void StylePill(Button btn, ConvertTabSubMode m, System.Windows.Shapes.Path? icon, bool useFill)
            {
                bool active = mode == m;
                bool hot = _hoveredModePill == m;
                btn.Background = hot ? hoverBg : (active ? activeBg : hitTransparent);
                btn.Foreground = (hot || active) ? Brushes.White : mutedBrush;
                btn.BorderBrush = hot ? accentBrush : Brushes.Transparent;
                btn.BorderThickness = new Thickness(hot ? 1 : 0);
                if (icon != null)
                {
                    if (useFill) icon.Fill = (hot || active) ? accentBrush : mutedBrush;
                    else icon.Stroke = (hot || active) ? accentBrush : mutedBrush;
                }
            }

            StylePill(ModeConvertBtn, ConvertTabSubMode.Convert, ModeConvertIcon, useFill: true);
            StylePill(ModeSmartBtn, ConvertTabSubMode.Smart, null, useFill: false);
            StylePill(ModePdfBtn, ConvertTabSubMode.Pdf, null, useFill: false);
            StylePill(ModeArchiveBtn, ConvertTabSubMode.Archive, ModeArchiveIcon, useFill: false);

            ConvertModeGrid.Visibility = mode == ConvertTabSubMode.Convert ? Visibility.Visible : Visibility.Collapsed;
            SmartModeGrid.Visibility = mode == ConvertTabSubMode.Smart ? Visibility.Visible : Visibility.Collapsed;
            PdfModeGrid.Visibility = mode == ConvertTabSubMode.Pdf ? Visibility.Visible : Visibility.Collapsed;
            ArchiveModeGrid.Visibility = mode == ConvertTabSubMode.Archive ? Visibility.Visible : Visibility.Collapsed;

            switch (mode)
            {
                case ConvertTabSubMode.Archive:
                    RenderArchiveMode(arch);
                    break;
                case ConvertTabSubMode.Smart:
                    RenderSmartMode();
                    break;
                case ConvertTabSubMode.Pdf:
                    RenderPdfMode();
                    break;
                default:
                    RenderConvertMode(conv);
                    break;
            }
        }

        private void RenderSmartMode()
        {
            var svc = SmartFileProcessorService.Shared;
            bool hasFiles = svc.InputPaths.Count > 0;
            bool busy = svc.IsBusy;
            CancelBtn.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
            PickFolderBtn.Visibility = Visibility.Collapsed;
            PickFileBtn.Visibility = busy ? Visibility.Collapsed : Visibility.Visible;
            ClearFileBtn.Visibility = !busy && hasFiles ? Visibility.Visible : Visibility.Collapsed;
            TopStatusText.Text = busy ? $"{(int)Math.Round(svc.Progress * 100)}%" : (svc.Phase == SmartFilePhase.Completed ? svc.SummaryText : "");

            SmartEmptyPanel.Visibility = hasFiles ? Visibility.Collapsed : Visibility.Visible;
            SmartLoadedPanel.Visibility = hasFiles ? Visibility.Visible : Visibility.Collapsed;
            if (hasFiles)
            {
                SmartFilesTitleText.Text = svc.InputPaths.Count == 1
                    ? IOPath.GetFileName(svc.InputPaths[0])
                    : $"{svc.InputPaths.Count} 个待处理文件";
                SmartFilesSizeText.Text = $"原始总大小：{SmartFileProcessorService.FormatBytes(svc.TotalInputBytes)}";
                SmartRunBtn.IsEnabled = !busy;
                SmartRunBtnText.Text = busy ? $"处理中 {(int)Math.Round(svc.Progress * 100)}%…" : "开始智能处理";
            }

            // Preset & macOS-style dark toggle chip highlights
            var cyanOnBg = new SolidColorBrush(Color.FromArgb(104, 56, 189, 248));
            var cyanBorder = new SolidColorBrush(Color.FromArgb(145, 56, 189, 248));
            var warnOnBg = new SolidColorBrush(Color.FromArgb(100, 245, 158, 11));
            var warnBorder = new SolidColorBrush(Color.FromArgb(150, 245, 158, 11));
            var offBg = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255));
            var offFg = new SolidColorBrush(Color.FromArgb(178, 255, 255, 255));

            void StylePill(Button b, bool active, bool warn = false)
            {
                b.Background = active ? (warn ? warnOnBg : cyanOnBg) : offBg;
                b.Foreground = active ? Brushes.White : offFg;
                b.BorderBrush = active ? (warn ? warnBorder : cyanBorder) : Brushes.Transparent;
                b.BorderThickness = new Thickness(active ? 0.8 : 0);
            }

            foreach (var b in new[] { SmartSize1MBBtn, SmartSize2MBBtn, SmartSize5MBBtn, SmartSizeCustomBtn, SmartSizeUnlimBtn })
                StylePill(b, string.Equals(b.Tag as string, _smartSizePreset, StringComparison.Ordinal));
            SmartCustomSizeBox.Visibility = _smartSizePreset == "Custom" ? Visibility.Visible : Visibility.Collapsed;

            SmartPreferResChip.Content = _smartPreferRes ? "✓ 保原分辨率" : "○ 保原分辨率";
            StylePill(SmartPreferResChip, _smartPreferRes);
            SmartStripExifChip.Content = _smartStripExif ? "✓ 去EXIF隐私" : "○ 去EXIF隐私";
            StylePill(SmartStripExifChip, _smartStripExif);
            SmartOverwriteChip.Content = _smartOverwrite ? "✓ 覆盖原图" : "○ 覆盖原图";
            StylePill(SmartOverwriteChip, _smartOverwrite, warn: true);

            foreach (var b in new[] { SmartFmtKeepBtn, SmartFmtJpgBtn, SmartFmtWebpBtn, SmartFmtPngBtn })
                StylePill(b, string.Equals(b.Tag as string, _smartOutputFormat, StringComparison.Ordinal));

            SmartZipChip.Content = _smartZip ? "✓ 打包ZIP" : "○ 打包ZIP";
            StylePill(SmartZipChip, _smartZip);

            foreach (var b in new[] { SmartResKeepBtn, SmartResEdgeBtn, SmartResFitBtn, SmartResCropBtn, SmartResPctBtn })
                StylePill(b, string.Equals(b.Tag as string, _smartResizeMode, StringComparison.Ordinal));

            bool showResizeParams = _smartResizeMode != "keep";
            bool showWH = _smartResizeMode == "exactFit" || _smartResizeMode == "exactCrop";
            SmartResizeParamsRow.Visibility = showResizeParams ? Visibility.Visible : Visibility.Collapsed;
            SmartResizeCrossLabel.Visibility = showWH ? Visibility.Visible : Visibility.Collapsed;
            SmartResizeHBox.Visibility = showWH ? Visibility.Visible : Visibility.Collapsed;
            SmartResizeParamLabel.Text = _smartResizeMode == "percent" ? "缩放:" : (showWH ? "宽高:" : "长边:");
            SmartResizeUnitLabel.Text = _smartResizeMode == "percent" ? "%" : "px";

            SmartRenameChip.Content = _smartRename ? "✓ 批量重命名" : "○ 批量重命名";
            StylePill(SmartRenameChip, _smartRename);
            SmartRenameTplBox.Visibility = _smartRename ? Visibility.Visible : Visibility.Collapsed;
            SmartRenameAffixRow.Visibility = (_smartRename && string.IsNullOrWhiteSpace(SmartRenameTplBox.Text))
                ? Visibility.Visible : Visibility.Collapsed;

            UpdateSmartPreview();

            bool showDone = svc.Phase == SmartFilePhase.Completed || svc.Phase == SmartFilePhase.Failed;
            SmartOptionsScroll.Visibility = showDone ? Visibility.Collapsed : Visibility.Visible;
            SmartDonePanel.Visibility = showDone ? Visibility.Visible : Visibility.Collapsed;
            if (svc.Phase == SmartFilePhase.Completed)
            {
                SmartDoneTitleText.Text = "✓ " + IOPath.GetFileName(svc.OutputPath);
                SmartDoneTitleText.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                SmartDoneSummaryText.Text = svc.SummaryText;
            }
            else if (svc.Phase == SmartFilePhase.Failed)
            {
                SmartDoneTitleText.Text = "✕ 处理失败";
                SmartDoneTitleText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
                SmartDoneSummaryText.Text = svc.ErrorMessage;
            }
        }

        private void RenderPdfMode()
        {
            var svc = PdfToolboxService.Shared;
            bool hasFiles = svc.InputPaths.Count > 0;
            bool busy = svc.IsBusy;
            CancelBtn.Visibility = Visibility.Collapsed;
            PickFolderBtn.Visibility = Visibility.Collapsed;
            PickFileBtn.Visibility = busy ? Visibility.Collapsed : Visibility.Visible;
            ClearFileBtn.Visibility = !busy && hasFiles ? Visibility.Visible : Visibility.Collapsed;
            TopStatusText.Text = busy ? svc.StageText : (svc.Phase == SmartFilePhase.Completed ? svc.SummaryText : "");

            PdfEmptyPanel.Visibility = hasFiles ? Visibility.Collapsed : Visibility.Visible;
            PdfLoadedPanel.Visibility = hasFiles ? Visibility.Visible : Visibility.Collapsed;
            PdfOpenPageMgrBtn.IsEnabled = !busy && svc.Pages.Count > 0;
            PdfMergeBtn.Content = $"合并 PDF ({svc.InputPaths.Count})";
            PdfMergeBtn.IsEnabled = svc.InputPaths.Count >= 2 && !busy;
            PdfStatusNoteText.Text = svc.BlankScanMessage;

            var orangeOn = new SolidColorBrush(Color.FromArgb(115, 249, 115, 22));
            var orangeBorder = new SolidColorBrush(Color.FromArgb(165, 249, 115, 22));
            var pdfOff = new SolidColorBrush(Color.FromArgb(20, 255, 255, 255));
            var pdfOffFg = new SolidColorBrush(Color.FromArgb(178, 255, 255, 255));
            foreach (var b in new[] { PdfLvlLightBtn, PdfLvlBalancedBtn, PdfLvlExtremeBtn })
            {
                bool active = string.Equals(b.Tag as string, _pdfCompressLevel, StringComparison.Ordinal);
                b.Background = active ? orangeOn : pdfOff;
                b.Foreground = active ? Brushes.White : pdfOffFg;
                b.BorderBrush = active ? orangeBorder : Brushes.Transparent;
                b.BorderThickness = new Thickness(active ? 0.8 : 0);
            }

            PdfFilesStack.Children.Clear();
            for (int i = 0; i < svc.InputPaths.Count; i++)
            {
                int idx = i;
                string p = svc.InputPaths[i];
                var row = new Border
                {
                    Background = new SolidColorBrush(Color.FromArgb(16, 255, 255, 255)),
                    CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(7, 4, 7, 4),
                    Margin = new Thickness(0, 0, 0, 4)
                };
                var grid = new Grid();
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                string suffix = idx == 0 ? (svc.IsUnlocked ? $" · {svc.Pages.Count}页" : " · 🔒加密") : "";
                var lbl = new TextBlock
                {
                    Text = IOPath.GetFileName(p) + suffix,
                    FontSize = 10,
                    Foreground = Brushes.White,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                    VerticalAlignment = VerticalAlignment.Center
                };
                Grid.SetColumn(lbl, 0);
                grid.Children.Add(lbl);

                var btns = new StackPanel { Orientation = Orientation.Horizontal };
                if (svc.InputPaths.Count > 1)
                {
                    var up = new Button { Content = "↑", Width = 18, Height = 18, FontSize = 9, Background = Brushes.Transparent, Foreground = Brushes.Gray, BorderThickness = new Thickness(0) };
                    up.Click += (_, _) => svc.MoveFile(idx, -1);
                    var dn = new Button { Content = "↓", Width = 18, Height = 18, FontSize = 9, Background = Brushes.Transparent, Foreground = Brushes.Gray, BorderThickness = new Thickness(0) };
                    dn.Click += (_, _) => svc.MoveFile(idx, 1);
                    btns.Children.Add(up);
                    btns.Children.Add(dn);
                }
                var rm = new Button { Content = "✕", Width = 18, Height = 18, FontSize = 9, Background = Brushes.Transparent, Foreground = Brushes.Gray, BorderThickness = new Thickness(0) };
                rm.Click += (_, _) => svc.RemoveFile(idx);
                btns.Children.Add(rm);
                Grid.SetColumn(btns, 1);
                grid.Children.Add(btns);

                row.Child = grid;
                PdfFilesStack.Children.Add(row);
            }

            bool showDone = svc.Phase == SmartFilePhase.Completed || svc.Phase == SmartFilePhase.Failed;
            PdfActionsScroll.Visibility = showDone ? Visibility.Collapsed : Visibility.Visible;
            PdfDonePanel.Visibility = showDone ? Visibility.Visible : Visibility.Collapsed;
            if (svc.Phase == SmartFilePhase.Completed)
            {
                PdfDoneTitleText.Text = "✓ " + IOPath.GetFileName(svc.OutputPath);
                PdfDoneTitleText.Foreground = new SolidColorBrush(Color.FromRgb(74, 222, 128));
                PdfDoneSummaryText.Text = svc.SummaryText;
            }
            else if (svc.Phase == SmartFilePhase.Failed)
            {
                PdfDoneTitleText.Text = "✕ 处理失败";
                PdfDoneTitleText.Foreground = new SolidColorBrush(Color.FromRgb(248, 113, 113));
                PdfDoneSummaryText.Text = svc.ErrorMessage;
            }
        }

        private void RenderConvertMode(ConverterService svc)
        {
            bool hasFiles = svc.InputPaths.Count > 0;
            bool busy = svc.Phase == ConverterPhase.Converting;

            TopStatusText.Text = svc.Phase switch
            {
                ConverterPhase.Converting => $"{(int)Math.Round(svc.Progress * 100)}%",
                ConverterPhase.Completed => FormatSavedDirLabel(svc.OutputPath, svc.InputPaths.FirstOrDefault(), withNoOverwriteNote: false),
                _ => ""
            };

            CancelBtn.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
            PickFolderBtn.Visibility = Visibility.Collapsed;
            PickFileBtn.Visibility = busy ? Visibility.Collapsed : Visibility.Visible;
            ClearFileBtn.Visibility = !busy && hasFiles ? Visibility.Visible : Visibility.Collapsed;

            LeftEmptyPanel.Visibility = hasFiles ? Visibility.Collapsed : Visibility.Visible;
            LeftLoadedPanel.Visibility = hasFiles ? Visibility.Visible : Visibility.Collapsed;
            if (hasFiles)
            {
                FileNameText.Text = svc.PrimaryFileName;
                FileExtText.Text = string.IsNullOrEmpty(svc.PrimaryExtensionUpper) ? "FILE" : svc.PrimaryExtensionUpper;
                FileSizeText.Text = svc.TotalSizeLabel;

                var icon = Win32Native.ExtractLargeIcon(svc.InputPaths[0]);
                if (icon != null)
                {
                    FileIconImg.Source = icon;
                    FileIconImg.Visibility = Visibility.Visible;
                    FileFallbackIcon.Visibility = Visibility.Collapsed;
                }
                else
                {
                    FileIconImg.Visibility = Visibility.Collapsed;
                    FileFallbackIcon.Visibility = Visibility.Visible;
                }
            }

            RightIdlePanel.Visibility = svc.Phase == ConverterPhase.Idle ? Visibility.Visible : Visibility.Collapsed;
            RightReadyPanel.Visibility = svc.Phase == ConverterPhase.Ready ? Visibility.Visible : Visibility.Collapsed;
            RightProgressPanel.Visibility = svc.Phase == ConverterPhase.Converting ? Visibility.Visible : Visibility.Collapsed;
            RightCompletedPanel.Visibility = svc.Phase == ConverterPhase.Completed ? Visibility.Visible : Visibility.Collapsed;
            RightFailedPanel.Visibility = svc.Phase == ConverterPhase.Failed ? Visibility.Visible : Visibility.Collapsed;

            RightPaneBorder.BorderBrush = new SolidColorBrush(svc.Phase switch
            {
                ConverterPhase.Converting => Color.FromArgb(145, 56, 189, 248),
                ConverterPhase.Completed => Color.FromArgb(145, 34, 197, 94),
                ConverterPhase.Failed => Color.FromArgb(145, 245, 158, 11),
                _ => Color.FromArgb(30, 255, 255, 255)
            });

            if (svc.Phase == ConverterPhase.Ready)
            {
                bool needsFfmpegBanner = !svc.IsFfmpegAvailable &&
                    (svc.SourceKind == ConverterSourceKind.Video || svc.SourceKind == ConverterSourceKind.Audio);
                InstallFfmpegQuickBtn.Visibility = needsFfmpegBanner ? Visibility.Visible : Visibility.Collapsed;

                TargetButtonsPanel.Children.Clear();
                foreach (var opt in svc.TargetOptions)
                {
                    var captured = opt;
                    var stack = new StackPanel { HorizontalAlignment = HorizontalAlignment.Center };
                    stack.Children.Add(new TextBlock
                    {
                        Text = opt.Title,
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 11,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = opt.Accent ? new SolidColorBrush(Color.FromRgb(4, 19, 29)) : Brushes.White,
                        HorizontalAlignment = HorizontalAlignment.Center
                    });
                    if (!string.IsNullOrEmpty(opt.Subtitle))
                    {
                        stack.Children.Add(new TextBlock
                        {
                            Text = opt.Subtitle,
                            FontFamily = (FontFamily)FindResource("NotchFont"),
                            FontSize = 8.5,
                            Foreground = opt.Accent ? new SolidColorBrush(Color.FromArgb(200, 4, 19, 29)) : new SolidColorBrush(Color.FromRgb(142, 142, 147)),
                            HorizontalAlignment = HorizontalAlignment.Center
                        });
                    }

                    var btn = new Button
                    {
                        Width = 86,
                        Height = 36,
                        Margin = new Thickness(0, 0, 6, 6),
                        Padding = new Thickness(4, 2, 4, 2),
                        Style = (Style)FindResource("NotchSegmentButton"),
                        Background = opt.Accent
                            ? (Brush)Application.Current.Resources["NotchAccentBrush"]
                            : new SolidColorBrush(Color.FromArgb(24, 255, 255, 255)),
                        BorderBrush = new SolidColorBrush(opt.Accent ? Color.FromArgb(72, 255, 255, 255) : Color.FromArgb(30, 255, 255, 255)),
                        BorderThickness = new Thickness(0.7),
                        Content = stack
                    };
                    btn.Click += async (_, _) => await ConverterService.Shared.StartConversionAsync(captured);
                    TargetButtonsPanel.Children.Add(btn);
                }
            }
            else if (svc.Phase == ConverterPhase.Converting)
            {
                ProgTitleText.Text = string.IsNullOrEmpty(svc.PrimaryExtensionUpper)
                    ? svc.ActiveTargetTitle
                    : $"{svc.PrimaryExtensionUpper} → {svc.ActiveTargetTitle}";
                ProgPctText.Text = $"{(int)Math.Round(svc.Progress * 100)}%";
                ProgStageText.Text = svc.StageText;
                double w = ProgTrack.ActualWidth > 10 ? ProgTrack.ActualWidth : 280;
                ProgFill.Width = Math.Max(8, w * Math.Clamp(svc.Progress, 0.02, 1.0));
            }
            else if (svc.Phase == ConverterPhase.Completed)
            {
                string fileName = IOPath.GetFileName(svc.OutputPath.TrimEnd(IOPath.DirectorySeparatorChar, IOPath.AltDirectorySeparatorChar));
                string detail = "";
                try
                {
                    if (Directory.Exists(svc.OutputPath))
                    {
                        int count = Directory.GetFiles(svc.OutputPath).Length;
                        detail = $" · 文件夹（共 {count} 个文件）";
                    }
                    else if (File.Exists(svc.OutputPath))
                    {
                        detail = $" · {ShelfFileItem.FormatBytes(new FileInfo(svc.OutputPath).Length)}";
                    }
                }
                catch { }
                DoneFileNameText.Text = $"{fileName}{detail}";
            }
            else if (svc.Phase == ConverterPhase.Failed)
            {
                FailReasonText.Text = svc.ErrorMessage;
                FailInstallFfmpegBtn.Visibility = !svc.IsFfmpegAvailable && svc.ErrorMessage.Contains("FFmpeg", StringComparison.OrdinalIgnoreCase)
                    ? Visibility.Visible
                    : Visibility.Collapsed;
            }
        }

        private void RenderArchiveMode(ArchiveService arch)
        {
            bool hasItems = arch.InputPaths.Count > 0;
            bool busy = arch.IsBusy;

            TopStatusText.Text = arch.Phase switch
            {
                ArchivePhase.Running => $"{(int)Math.Round(arch.Progress * 100)}%",
                ArchivePhase.Completed => FormatSavedDirLabel(arch.LastResult?.OutputPath, arch.PrimaryPath, withNoOverwriteNote: true),
                _ => ""
            };

            CancelBtn.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
            PickFolderBtn.Visibility = busy ? Visibility.Collapsed : Visibility.Visible;
            PickFileBtn.Visibility = busy ? Visibility.Collapsed : Visibility.Visible;
            ClearFileBtn.Visibility = !busy && hasItems ? Visibility.Visible : Visibility.Collapsed;

            // Left pane
            ArchLeftEmptyPanel.Visibility = hasItems ? Visibility.Collapsed : Visibility.Visible;
            ArchLeftLoadedPanel.Visibility = hasItems ? Visibility.Visible : Visibility.Collapsed;
            if (hasItems)
            {
                ArchFileNameText.Text = arch.PrimaryDisplayName;
                ArchBadgeText.Text = arch.PrimaryBadgeText;
                ArchSizeText.Text = arch.TotalSizeLabel;
                ArchLockBadge.Visibility = arch.IsEncrypted ? Visibility.Visible : Visibility.Collapsed;

                if (arch.HasLegacyEncoding)
                {
                    ArchSubHintText.Text = "检测到旧版中文 ZIP，解压时自动修乱码";
                    ArchSubHintText.Foreground = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                }
                else if (arch.IsVolumeSet)
                {
                    ArchSubHintText.Text = $"已自动归组 {arch.VolumeCount} 个分卷并定位首卷";
                    ArchSubHintText.Foreground = new SolidColorBrush(Color.FromRgb(142, 142, 147));
                }
                else
                {
                    ArchSubHintText.Text = "拖入新文件或文件夹可随时替换";
                    ArchSubHintText.Foreground = new SolidColorBrush(Color.FromArgb(104, 255, 255, 255));
                }

                var icon = Win32Native.ExtractLargeIcon(arch.PrimaryPath);
                if (icon != null)
                {
                    ArchFileIconImg.Source = icon;
                    ArchFileIconImg.Visibility = Visibility.Visible;
                    ArchFallbackIcon.Visibility = Visibility.Collapsed;
                }
                else
                {
                    ArchFileIconImg.Visibility = Visibility.Collapsed;
                    ArchFallbackIcon.Visibility = Visibility.Visible;
                }
            }

            // Right pane panels
            ArchRightIdlePanel.Visibility = arch.Phase == ArchivePhase.Idle ? Visibility.Visible : Visibility.Collapsed;
            ArchReadyCompressPanel.Visibility = arch.Phase == ArchivePhase.ReadyCompress ? Visibility.Visible : Visibility.Collapsed;
            ArchReadyExtractPanel.Visibility = arch.Phase == ArchivePhase.ReadyExtract ? Visibility.Visible : Visibility.Collapsed;
            ArchProgressPanel.Visibility = arch.Phase == ArchivePhase.Running ? Visibility.Visible : Visibility.Collapsed;
            ArchCompletedPanel.Visibility = arch.Phase == ArchivePhase.Completed ? Visibility.Visible : Visibility.Collapsed;
            ArchFailedPanel.Visibility = arch.Phase == ArchivePhase.Failed ? Visibility.Visible : Visibility.Collapsed;

            ArchRightBorder.BorderBrush = new SolidColorBrush(arch.Phase switch
            {
                ArchivePhase.Running => Color.FromArgb(145, 56, 189, 248),
                ArchivePhase.Completed => Color.FromArgb(145, 34, 197, 94),
                ArchivePhase.Failed => Color.FromArgb(145, 245, 158, 11),
                _ => Color.FromArgb(30, 255, 255, 255)
            });

            if (arch.Phase == ArchivePhase.Idle)
            {
                Arch7zReadyBadge.Visibility = arch.Has7Zip ? Visibility.Visible : Visibility.Collapsed;
                ArchIdleInstall7zBtn.Visibility = arch.Has7Zip ? Visibility.Collapsed : Visibility.Visible;
            }
            else if (arch.Phase == ArchivePhase.ReadyCompress)
            {
                ArchCompInstall7zBtn.Visibility = arch.Has7Zip ? Visibility.Collapsed : Visibility.Visible;
                ArchCompressMainStack.Visibility = _isEditingCompressPwd ? Visibility.Collapsed : Visibility.Visible;
                ArchCompressPwdPanel.Visibility = _isEditingCompressPwd ? Visibility.Visible : Visibility.Collapsed;

                bool hasPwd = arch.EncryptEnabled && !string.IsNullOrEmpty(arch.CompressPassword);
                ZipSubText.Text = hasPwd ? "AES-256" : "通用开箱";
                ArchEncryptPillText.Text = hasPwd ? "已设密码" : "加密";
                ArchEncryptPillBtn.Background = new SolidColorBrush(hasPwd ? Color.FromArgb(46, 34, 197, 94) : Color.FromArgb(22, 255, 255, 255));
                ArchEncryptPillBtn.Foreground = new SolidColorBrush(hasPwd ? Color.FromRgb(74, 222, 128) : Color.FromArgb(216, 255, 255, 255));
                ArchEncryptPillIcon.Stroke = ArchEncryptPillBtn.Foreground;

                bool hasSplit = arch.SplitVolumeMB > 0;
                ArchSplitPillText.Text = arch.SplitVolumeMB switch
                {
                    25 => "25MB",
                    95 => "95MB",
                    500 => "500MB",
                    4096 => "4GB",
                    _ => "分卷"
                };
                ArchSplitPillBtn.Background = new SolidColorBrush(hasSplit ? Color.FromArgb(46, 245, 158, 11) : Color.FromArgb(22, 255, 255, 255));
                ArchSplitPillBtn.Foreground = new SolidColorBrush(hasSplit ? Color.FromRgb(251, 191, 36) : Color.FromArgb(216, 255, 255, 255));

                ArchCleanPillBtn.Background = new SolidColorBrush(arch.CleanJunkFiles ? Color.FromArgb(36, 56, 189, 248) : Color.FromArgb(18, 255, 255, 255));
                ArchCleanPillBtn.Foreground = new SolidColorBrush(arch.CleanJunkFiles ? Color.FromRgb(56, 189, 248) : Color.FromRgb(142, 142, 147));
            }
            else if (arch.Phase == ArchivePhase.ReadyExtract)
            {
                ArchExtractHeaderText.Text = arch.IsEncrypted ? "受密码保护的压缩包" : "已就绪 · 自动防炸弹/防乱码";
                ArchExtractHeaderText.Foreground = new SolidColorBrush(arch.IsEncrypted ? Color.FromRgb(251, 191, 36) : Color.FromArgb(216, 255, 255, 255));
                ArchExtractInstall7zBtn.Visibility = arch.Requires7Zip && !arch.Has7Zip ? Visibility.Visible : Visibility.Collapsed;
                ArchExtractTogglePwdBtn.Visibility = arch.IsEncrypted ? Visibility.Collapsed : Visibility.Visible;

                bool showPwdRow = arch.IsEncrypted || _manualExtractPwdRow;
                ArchExtractPwdRow.Visibility = showPwdRow ? Visibility.Visible : Visibility.Collapsed;
                ArchExtractHintText.Visibility = showPwdRow ? Visibility.Collapsed : Visibility.Visible;
                BtnSmartExtractText.Text = arch.IsEncrypted ? "解锁并解压" : "智能解压";
            }
            else if (arch.Phase == ArchivePhase.Running)
            {
                ArchProgTitleText.Text = string.IsNullOrEmpty(arch.ActiveActionTitle) ? "正在处理" : arch.ActiveActionTitle;
                ArchProgPctText.Text = $"{(int)Math.Round(arch.Progress * 100)}%";
                ArchProgStageText.Text = arch.StageText;
                double w = ArchProgTrack.ActualWidth > 10 ? ArchProgTrack.ActualWidth : 280;
                ArchProgFill.Width = Math.Max(8, w * Math.Clamp(arch.Progress, 0.02, 1.0));
            }
            else if (arch.Phase == ArchivePhase.Completed && arch.LastResult != null)
            {
                var r = arch.LastResult;
                ArchDoneTitleText.Text = r.IsExtract ? "解压完成" : "压缩完成";
                ArchDoneDetailText.Text = r.DetailLabel;
                ArchDoneFileNameText.Text = r.PrimaryName;
                ArchQuickTransferBtn.Visibility = r.IsExtract ? Visibility.Collapsed : Visibility.Visible;
            }
            else if (arch.Phase == ArchivePhase.Failed)
            {
                bool needsPwd = arch.ErrorCode == "needsPassword";
                bool needs7z = arch.ErrorCode == "needs7zz" && !arch.Has7Zip;
                ArchFailTitleText.Text = needsPwd ? "需要密码" : "操作未完成";
                ArchFailReasonText.Text = arch.ErrorMessage;
                ArchFailPwdRow.Visibility = needsPwd ? Visibility.Visible : Visibility.Collapsed;
                ArchFailInstall7zBtn.Visibility = needs7z ? Visibility.Visible : Visibility.Collapsed;
            }
        }

        // MARK: - Mode Switch & Shared Top Bar Actions

        private void OnSwitchToConvertClick(object sender, RoutedEventArgs e)
        {
            _isEditingCompressPwd = false;
            ArchiveService.Shared.SwitchSubMode(ConvertTabSubMode.Convert);
        }

        private void OnSwitchToSmartClick(object sender, RoutedEventArgs e)
        {
            _isEditingCompressPwd = false;
            ArchiveService.Shared.SwitchSubMode(ConvertTabSubMode.Smart);
        }

        private void OnSwitchToPdfClick(object sender, RoutedEventArgs e)
        {
            _isEditingCompressPwd = false;
            ArchiveService.Shared.SwitchSubMode(ConvertTabSubMode.Pdf);
        }

        private void OnSwitchToArchiveClick(object sender, RoutedEventArgs e)
        {
            ArchiveService.Shared.SwitchSubMode(ConvertTabSubMode.Archive);
        }

        // MARK: - Spring-Loaded Drag Hover on [ 格式转换 | 压缩解压 ] Pills

        private static string FormatSavedDirLabel(string? outputPath, string? sourcePath, bool withNoOverwriteNote)
        {
            if (string.IsNullOrWhiteSpace(outputPath))
                return withNoOverwriteNote ? "已保存至原文件同目录（未覆盖原文件）" : "已保存至原文件同目录";
            try
            {
                string outDir = IOPath.GetDirectoryName(outputPath.TrimEnd(IOPath.DirectorySeparatorChar, IOPath.AltDirectorySeparatorChar)) ?? "";
                string srcDir = string.IsNullOrWhiteSpace(sourcePath)
                    ? ""
                    : (IOPath.GetDirectoryName(sourcePath.TrimEnd(IOPath.DirectorySeparatorChar, IOPath.AltDirectorySeparatorChar)) ?? "");
                if (!string.IsNullOrEmpty(srcDir) && string.Equals(outDir, srcDir, StringComparison.OrdinalIgnoreCase))
                    return withNoOverwriteNote ? "已保存至原文件同目录（未覆盖原文件）" : "已保存至原文件同目录";
                string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                if (!string.IsNullOrEmpty(desktop) && string.Equals(outDir, desktop, StringComparison.OrdinalIgnoreCase))
                    return "已保存至桌面";
                string folderName = IOPath.GetFileName(outDir);
                return string.IsNullOrEmpty(folderName) ? "已保存至原文件同目录" : $"已保存至 {folderName}";
            }
            catch
            {
                return "已保存至原文件同目录";
            }
        }

        private void ActivateModePillSpringHover(Button btn, ConvertTabSubMode targetMode)
        {
            bool changedHover = _hoveredModePill != targetMode;
            _hoveredModePill = targetMode;
            if (ArchiveService.Shared.ActiveSubMode != targetMode)
            {
                _isEditingCompressPwd = false;
                ArchiveService.Shared.SwitchSubMode(targetMode, carryExistingFiles: false);
            }
            else if (changedHover)
            {
                RenderState();
            }
            btn.BorderBrush = (Brush)Application.Current.Resources["NotchAccentBrush"];
            btn.BorderThickness = new Thickness(1);
        }

        private void OnModePillDragEnter(object sender, DragEventArgs e)
        {
            if (!e.Data.GetDataPresent(DataFormats.FileDrop)) { e.Effects = DragDropEffects.None; return; }
            if (sender is not Button btn || btn.Tag is not string tag ||
                !Enum.TryParse<ConvertTabSubMode>(tag, out var targetMode))
                return;

            ActivateModePillSpringHover(btn, targetMode);
            e.Effects = DragDropEffects.Copy;
            e.Handled = true;
        }

        private void OnModePillDragOver(object sender, DragEventArgs e)
        {
            if (!e.Data.GetDataPresent(DataFormats.FileDrop))
            {
                e.Effects = DragDropEffects.None;
                return;
            }
            if (sender is Button btn && btn.Tag is string tag &&
                Enum.TryParse<ConvertTabSubMode>(tag, out var targetMode))
            {
                ActivateModePillSpringHover(btn, targetMode);
            }
            e.Effects = DragDropEffects.Copy;
            e.Handled = true;
        }

        private void OnModePillDragLeave(object sender, DragEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag &&
                Enum.TryParse<ConvertTabSubMode>(tag, out var leftMode) &&
                _hoveredModePill == leftMode)
            {
                _hoveredModePill = null;
                RenderState();
            }
        }

        private void OnModePillDrop(object sender, DragEventArgs e)
        {
            _hoveredModePill = null;
            ResetDropStyle();
            if (sender is Button b && b.Tag is string tag &&
                Enum.TryParse<ConvertTabSubMode>(tag, out var targetMode) &&
                e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                ArchiveService.Shared.RouteIncomingPaths(files, preferredMode: targetMode);
                e.Handled = true;
            }
            RenderState();
        }

        private void PickFiles()
        {
            var dlg = new OpenFileDialog
            {
                Title = "选择文件（自动识别格式转换 / 压缩 / 解压）",
                Multiselect = true
            };
            if (dlg.ShowDialog() == true && dlg.FileNames.Length > 0)
            {
                ArchiveService.Shared.RouteIncomingPaths(dlg.FileNames);
            }
        }

        private void OnPickFolderClick(object sender, RoutedEventArgs e)
        {
            var dlg = new OpenFolderDialog
            {
                Title = "选择要打包压缩的文件夹",
                Multiselect = true
            };
            if (dlg.ShowDialog() == true && dlg.FolderNames.Length > 0)
            {
                ArchiveService.Shared.ActiveSubMode = ConvertTabSubMode.Archive;
                ArchiveService.Shared.LoadPaths(dlg.FolderNames);
            }
        }

        private void OnLeftPaneClick(object sender, MouseButtonEventArgs e)
        {
            if (ConverterService.Shared.InputPaths.Count == 0) PickFiles();
        }

        private void OnArchiveLeftPaneClick(object sender, MouseButtonEventArgs e)
        {
            if (ArchiveService.Shared.InputPaths.Count == 0) PickFiles();
        }

        private void OnPickFilesClick(object sender, RoutedEventArgs e) => PickFiles();

        private void OnClearClick(object sender, RoutedEventArgs e)
        {
            switch (ArchiveService.Shared.ActiveSubMode)
            {
                case ConvertTabSubMode.Archive:
                    _isEditingCompressPwd = false;
                    _manualExtractPwdRow = false;
                    ExtractPwdBox.Password = "";
                    ExtractPwdPlainBox.Text = "";
                    CompressPwdBox.Password = "";
                    CompressPwdPlainBox.Text = "";
                    ArchiveService.Shared.ClearFiles();
                    break;
                case ConvertTabSubMode.Smart:
                    SmartFileProcessorService.Shared.Clear();
                    break;
                case ConvertTabSubMode.Pdf:
                    PdfToolboxService.Shared.Clear();
                    break;
                default:
                    ConverterService.Shared.ClearFiles();
                    break;
            }
        }

        private void OnCancelClick(object sender, RoutedEventArgs e)
        {
            switch (ArchiveService.Shared.ActiveSubMode)
            {
                case ConvertTabSubMode.Archive:
                    ArchiveService.Shared.CancelActive();
                    break;
                case ConvertTabSubMode.Smart:
                    SmartFileProcessorService.Shared.Cancel();
                    break;
                default:
                    ConverterService.Shared.CancelActive();
                    break;
            }
        }

        // MARK: - Smart File Processor Handlers

        private void OnSmartPickClick(object sender, MouseButtonEventArgs e) => PickFiles();

        private void OnSmartSizePresetClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag)
            {
                _smartSizePreset = tag;
                RenderSmartMode();
            }
        }

        private void OnSmartPreferResToggleClick(object sender, RoutedEventArgs e)
        {
            _smartPreferRes = !_smartPreferRes;
            RenderSmartMode();
        }

        private void OnSmartStripExifToggleClick(object sender, RoutedEventArgs e)
        {
            _smartStripExif = !_smartStripExif;
            RenderSmartMode();
        }

        private void OnSmartOverwriteToggleClick(object sender, RoutedEventArgs e)
        {
            _smartOverwrite = !_smartOverwrite;
            RenderSmartMode();
        }

        private void OnSmartZipToggleClick(object sender, RoutedEventArgs e)
        {
            _smartZip = !_smartZip;
            RenderSmartMode();
        }

        private void OnSmartRenameToggleClick(object sender, RoutedEventArgs e)
        {
            _smartRename = !_smartRename;
            RenderSmartMode();
        }

        private void OnSmartFormatPillClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag)
            {
                _smartOutputFormat = tag;
                RenderSmartMode();
            }
        }

        private void OnSmartResizePillClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag)
            {
                _smartResizeMode = tag;
                if (tag == "percent") SmartResizeWBox.Text = "75";
                else if (tag == "maxEdge") SmartResizeWBox.Text = "1920";
                RenderSmartMode();
            }
        }

        private void OnSmartTextChanged(object sender, TextChangedEventArgs e)
        {
            if (!IsLoaded || SmartRenameTplBox == null || SmartRenameAffixRow == null) return;
            SmartRenameAffixRow.Visibility = (_smartRename && string.IsNullOrWhiteSpace(SmartRenameTplBox.Text))
                ? Visibility.Visible : Visibility.Collapsed;
            UpdateSmartPreview();
        }

        private SmartFileOptions BuildSmartOptions()
        {
            long? targetBytes = _smartSizePreset switch
            {
                "1MB" => 1L * 1024 * 1024,
                "2MB" => 2L * 1024 * 1024,
                "5MB" => 5L * 1024 * 1024,
                "Custom" => ParseCustomBytes(SmartCustomSizeBox.Text),
                _ => null
            };
            string fmt = _smartOutputFormat;
            string rMode = _smartResizeMode;
            int.TryParse(SmartResizeWBox.Text.Trim(), out int wVal);
            int.TryParse(SmartResizeHBox.Text.Trim(), out int hVal);
            if (wVal <= 0) wVal = rMode == "percent" ? 75 : 1920;
            if (hVal <= 0) hVal = 1080;

            return new SmartFileOptions
            {
                TargetMaxBytes = targetBytes,
                PreferOriginalResolution = _smartPreferRes,
                StripExif = _smartStripExif,
                ResizeMode = rMode,
                ResizeMaxEdge = wVal,
                ResizeWidth = wVal,
                ResizeHeight = hVal,
                ResizePercent = wVal,
                RenameEnabled = _smartRename,
                RenamePrefix = SmartPrefixBox.Text ?? "",
                RenameSuffix = SmartSuffixBox.Text ?? "_opt",
                RenameFind = SmartFindBox.Text ?? "",
                RenameReplace = SmartReplaceBox.Text ?? "",
                RenameTemplate = SmartRenameTplBox.Text ?? "",
                OutputFormat = fmt,
                PackageAsZip = _smartZip,
                OverwriteOriginal = _smartOverwrite
            };
        }

        private static long? ParseCustomBytes(string raw)
        {
            string s = (raw ?? "").Trim();
            if (s.EndsWith("kb", StringComparison.OrdinalIgnoreCase) &&
                double.TryParse(s[..^2].Trim(), out double kb) && kb > 10 && kb <= 1073741824)
                return (long)(kb * 1024);
            string mbStr = s.Replace("MB", "", StringComparison.OrdinalIgnoreCase).Trim();
            if (double.TryParse(mbStr, out double mb) && mb > 0.05 && mb <= 1048576)
                return (long)(mb * 1024 * 1024);
            return null;
        }

        private void UpdateSmartPreview()
        {
            if (SmartFileProcessorService.Shared.InputPaths.Count == 0)
            {
                SmartPreviewText.Text = "";
                return;
            }
            SmartPreviewText.Text = "预览：" + SmartFileProcessorService.ComputePreviewName(
                SmartFileProcessorService.Shared.InputPaths[0], BuildSmartOptions());
        }

        private void OnSmartRunClick(object sender, RoutedEventArgs e)
        {
            var options = BuildSmartOptions();
            if (_smartSizePreset == "Custom" && options.TargetMaxBytes == null)
            {
                SmartPreviewText.Text = "请填写有效体积，例如 1.5 MB 或 128 KB";
                return;
            }
            SmartFileProcessorService.Shared.RunAsync(options);
        }

        private void OnSmartRevealClick(object sender, RoutedEventArgs e)
        {
            if (!string.IsNullOrEmpty(SmartFileProcessorService.Shared.OutputPath))
                ShelfService.RevealInExplorer(SmartFileProcessorService.Shared.OutputPath);
        }

        private void OnSmartBackToEditClick(object sender, RoutedEventArgs e)
        {
            SmartFileProcessorService.Shared.LoadPaths(SmartFileProcessorService.Shared.InputPaths);
        }

        private void OnSmartDragOutMouseDown(object sender, MouseButtonEventArgs e)
        {
            _dragOutStart = e.GetPosition(this);
            _dragOutArmed = true;
        }

        private void OnSmartDragOutMouseMove(object sender, MouseEventArgs e)
        {
            if (!_dragOutArmed || e.LeftButton != MouseButtonState.Pressed) return;
            var pos = e.GetPosition(this);
            if ((pos - _dragOutStart).Length < 5) return;
            _dragOutArmed = false;
            string path = SmartFileProcessorService.Shared.OutputPath;
            if (!string.IsNullOrEmpty(path) && File.Exists(path))
            {
                DragDrop.DoDragDrop(this, new DataObject(DataFormats.FileDrop, new[] { path }), DragDropEffects.Copy);
            }
        }

        // MARK: - Offline PDF Toolbox Handlers

        private void OnPdfPickClick(object sender, MouseButtonEventArgs e) => PickPdfFiles(append: false);
        private void OnPdfAppendClick(object sender, RoutedEventArgs e) => PickPdfFiles(append: true);

        private void PickPdfFiles(bool append)
        {
            var dlg = new OpenFileDialog
            {
                Title = "选择 PDF 文档",
                Filter = "PDF 文档 (*.pdf)|*.pdf",
                Multiselect = true
            };
            if (dlg.ShowDialog() == true && dlg.FileNames.Length > 0)
            {
                PdfToolboxService.Shared.LoadPaths(dlg.FileNames, append: append);
            }
        }

        private async void OnPdfPasswordLostFocus(object sender, RoutedEventArgs e)
        {
            var svc = PdfToolboxService.Shared;
            if (svc.IsBusy || svc.Password == PdfPwdBox.Password) return;
            svc.Password = PdfPwdBox.Password;
            if (svc.IsEncrypted) await svc.InspectPrimaryAsync();
        }

        private void OnPdfOpenPageManagerClick(object sender, RoutedEventArgs e)
        {
            PdfToolboxService.Shared.Password = PdfPwdBox.Password;
            var win = new PdfPageManagerWindow();
            win.Show();
        }

        private void OnPdfCompressLevelPillClick(object sender, RoutedEventArgs e)
        {
            if (sender is Button btn && btn.Tag is string tag)
            {
                _pdfCompressLevel = tag;
                RenderPdfMode();
            }
        }

        private void OnPdfCompressClick(object sender, RoutedEventArgs e)
        {
            PdfToolboxService.Shared.Password = PdfPwdBox.Password;
            long? limit = null;
            if (!string.IsNullOrWhiteSpace(PdfTargetMB.Text))
            {
                if (!double.TryParse(PdfTargetMB.Text, out var mb) || !double.IsFinite(mb) || mb < 0.1 || mb > 1048576)
                {
                    System.Windows.MessageBox.Show("请填写至少 0.1 MB 的目标体积，留空表示不限");
                    return;
                }
                limit = (long)(mb * 1024 * 1024);
            }
            PdfToolboxService.Shared.RunCompress(_pdfCompressLevel, limit);
        }

        private void OnPdfMergeClick(object sender, RoutedEventArgs e)
        {
            PdfToolboxService.Shared.Password = PdfPwdBox.Password;
            PdfToolboxService.Shared.RunMerge();
        }

        private async void OnPdfRemoveBlanksClick(object sender, RoutedEventArgs e)
        {
            PdfToolboxService.Shared.Password = PdfPwdBox.Password;
            await PdfToolboxService.Shared.ScanBlankPagesAsync(autoRemove: true);
        }

        private void OnPdfWatermarkClick(object sender, RoutedEventArgs e)
        {
            PdfToolboxService.Shared.Password = PdfPwdBox.Password;
            PdfToolboxService.Shared.RunWatermark(PdfWatermarkBox.Text);
        }

        private void OnPdfDecryptClick(object sender, RoutedEventArgs e)
        {
            PdfToolboxService.Shared.Password = PdfPwdBox.Password;
            PdfToolboxService.Shared.RunDecrypt();
        }

        private void OnPdfRevealClick(object sender, RoutedEventArgs e)
        {
            if (!string.IsNullOrEmpty(PdfToolboxService.Shared.OutputPath))
                ShelfService.RevealInExplorer(PdfToolboxService.Shared.OutputPath);
        }

        private void OnPdfBackToEditClick(object sender, RoutedEventArgs e)
        {
            PdfToolboxService.Shared.LoadPaths(PdfToolboxService.Shared.InputPaths);
        }

        private void OnPdfDragOutMouseDown(object sender, MouseButtonEventArgs e)
        {
            _dragOutStart = e.GetPosition(this);
            _dragOutArmed = true;
        }

        private void OnPdfDragOutMouseMove(object sender, MouseEventArgs e)
        {
            if (!_dragOutArmed || e.LeftButton != MouseButtonState.Pressed) return;
            var pos = e.GetPosition(this);
            if ((pos - _dragOutStart).Length < 5) return;
            _dragOutArmed = false;
            string path = PdfToolboxService.Shared.OutputPath;
            if (!string.IsNullOrEmpty(path) && File.Exists(path))
            {
                DragDrop.DoDragDrop(this, new DataObject(DataFormats.FileDrop, new[] { path }), DragDropEffects.Copy);
            }
        }

        // MARK: - Format Convert Actions

        private void OnReturnSelectClick(object sender, RoutedEventArgs e) => ConverterService.Shared.ReturnToTargetSelection();
        private async void OnInstallFfmpegClick(object sender, RoutedEventArgs e) => await ConverterService.Shared.InstallFfmpegOneClickAsync();

        private void OnRevealOutputClick(object sender, RoutedEventArgs e)
        {
            if (!string.IsNullOrEmpty(ConverterService.Shared.OutputPath))
                ShelfService.RevealInExplorer(ConverterService.Shared.OutputPath);
        }

        private void OnOpenOutputClick(object sender, RoutedEventArgs e)
        {
            string p = ConverterService.Shared.OutputPath;
            if (!string.IsNullOrEmpty(p) && (File.Exists(p) || Directory.Exists(p)))
            {
                try { Process.Start(new ProcessStartInfo(p) { UseShellExecute = true }); } catch { }
            }
        }

        // MARK: - Archive Compress / Extract / 7-Zip Actions

        private async void OnInstall7ZipClick(object sender, RoutedEventArgs e) => await ArchiveService.Shared.Install7ZipOneClickAsync();
        private async void OnCompressZipClick(object sender, RoutedEventArgs e) => await ArchiveService.Shared.StartCompressAsync("zip");
        private async void OnCompress7zClick(object sender, RoutedEventArgs e) => await ArchiveService.Shared.StartCompressAsync("7z");
        private async void OnCompressTarGzClick(object sender, RoutedEventArgs e) => await ArchiveService.Shared.StartCompressAsync("tar.gz");

        private void OnOpenCompressPasswordClick(object sender, RoutedEventArgs e)
        {
            _isEditingCompressPwd = true;
            _showCompressPwdPlain = false;
            CompressPwdBox.Password = ArchiveService.Shared.CompressPassword;
            CompressPwdPlainBox.Text = ArchiveService.Shared.CompressPassword;
            CompressPwdBox.Visibility = Visibility.Visible;
            CompressPwdPlainBox.Visibility = Visibility.Collapsed;
            EncryptNamesCheck.IsChecked = ArchiveService.Shared.EncryptFileNames;
            RenderState();
            RequestKeyboardActivation?.Invoke();
            Dispatcher.BeginInvoke(() => CompressPwdBox.Focus());
        }

        private void OnToggleCompressPwdVisibility(object sender, RoutedEventArgs e)
        {
            string cur = _showCompressPwdPlain ? CompressPwdPlainBox.Text : CompressPwdBox.Password;
            _showCompressPwdPlain = !_showCompressPwdPlain;
            if (_showCompressPwdPlain)
            {
                CompressPwdPlainBox.Text = cur;
                CompressPwdBox.Visibility = Visibility.Collapsed;
                CompressPwdPlainBox.Visibility = Visibility.Visible;
                CompressPwdPlainBox.Focus();
            }
            else
            {
                CompressPwdBox.Password = cur;
                CompressPwdPlainBox.Visibility = Visibility.Collapsed;
                CompressPwdBox.Visibility = Visibility.Visible;
                CompressPwdBox.Focus();
            }
        }

        private void OnCompressPwdKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                OnConfirmCompressPasswordClick(sender, e);
                e.Handled = true;
            }
            else if (e.Key == Key.Escape)
            {
                _isEditingCompressPwd = false;
                RenderState();
                e.Handled = true;
            }
        }

        private void OnConfirmCompressPasswordClick(object sender, RoutedEventArgs e)
        {
            string pwd = _showCompressPwdPlain ? CompressPwdPlainBox.Text : CompressPwdBox.Password;
            ArchiveService.Shared.CompressPassword = pwd;
            ArchiveService.Shared.EncryptEnabled = !string.IsNullOrEmpty(pwd);
            ArchiveService.Shared.EncryptFileNames = EncryptNamesCheck.IsChecked == true;
            _isEditingCompressPwd = false;
            RenderState();
        }

        private void OnClearCompressPasswordClick(object sender, RoutedEventArgs e)
        {
            CompressPwdBox.Password = "";
            CompressPwdPlainBox.Text = "";
            ArchiveService.Shared.CompressPassword = "";
            ArchiveService.Shared.EncryptEnabled = false;
            _isEditingCompressPwd = false;
            RenderState();
        }

        private void OnSplitMenuClick(object sender, RoutedEventArgs e)
        {
            if (sender is not Button btn) return;
            var menu = new ContextMenu();
            (int mb, string title)[] presets =
            {
                (0, "不分卷（单个归档）"),
                (25, "邮件附件 · 每卷 25 MB"),
                (95, "微信传输 · 每卷 95 MB"),
                (500, "常规大包 · 每卷 500 MB"),
                (4096, "FAT32 盘 · 每卷 4 GB")
            };
            foreach (var (mb, title) in presets)
            {
                int captured = mb;
                var item = new MenuItem
                {
                    Header = title,
                    IsCheckable = true,
                    IsChecked = ArchiveService.Shared.SplitVolumeMB == mb
                };
                item.Click += (_, _) =>
                {
                    ArchiveService.Shared.SplitVolumeMB = captured;
                    RenderState();
                };
                menu.Items.Add(item);
            }
            menu.PlacementTarget = btn;
            menu.Placement = PlacementMode.Bottom;
            menu.IsOpen = true;
        }

        private void OnToggleCleanJunkClick(object sender, RoutedEventArgs e)
        {
            ArchiveService.Shared.CleanJunkFiles = !ArchiveService.Shared.CleanJunkFiles;
            RenderState();
        }

        private void OnToggleExtractPwdInputClick(object sender, RoutedEventArgs e)
        {
            _manualExtractPwdRow = !_manualExtractPwdRow;
            RenderState();
            if (_manualExtractPwdRow)
            {
                RequestKeyboardActivation?.Invoke();
                Dispatcher.BeginInvoke(() => ExtractPwdBox.Focus());
            }
        }

        private void OnToggleExtractPwdVisibility(object sender, RoutedEventArgs e)
        {
            string cur = _showExtractPwdPlain ? ExtractPwdPlainBox.Text : ExtractPwdBox.Password;
            _showExtractPwdPlain = !_showExtractPwdPlain;
            if (_showExtractPwdPlain)
            {
                ExtractPwdPlainBox.Text = cur;
                ExtractPwdBox.Visibility = Visibility.Collapsed;
                ExtractPwdPlainBox.Visibility = Visibility.Visible;
                ExtractPwdPlainBox.Focus();
            }
            else
            {
                ExtractPwdBox.Password = cur;
                ExtractPwdPlainBox.Visibility = Visibility.Collapsed;
                ExtractPwdBox.Visibility = Visibility.Visible;
                ExtractPwdBox.Focus();
            }
        }

        private void SyncExtractPasswordFromUI()
        {
            ArchiveService.Shared.ExtractPassword = _showExtractPwdPlain ? ExtractPwdPlainBox.Text : ExtractPwdBox.Password;
        }

        private async void OnExtractPwdKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                SyncExtractPasswordFromUI();
                await ArchiveService.Shared.StartExtractAsync(toDesktop: false);
            }
        }

        private async void OnExtractHereClick(object sender, RoutedEventArgs e)
        {
            SyncExtractPasswordFromUI();
            await ArchiveService.Shared.StartExtractAsync(toDesktop: false);
        }

        private async void OnExtractDesktopClick(object sender, RoutedEventArgs e)
        {
            SyncExtractPasswordFromUI();
            await ArchiveService.Shared.StartExtractAsync(toDesktop: true);
        }

        private void OnOpenArchivePreviewClick(object sender, RoutedEventArgs e)
        {
            SyncExtractPasswordFromUI();
            string path = ArchiveService.Shared.PrimaryPath;
            if (string.IsNullOrEmpty(path)) return;

            try { _previewWindow?.Close(); } catch { }
            var win = new ArchivePreviewWindow(path, ArchiveService.Shared.ExtractPassword);
            win.Closed += (_, _) => { if (ReferenceEquals(_previewWindow, win)) _previewWindow = null; };
            _previewWindow = win;
            win.Show();
            win.Activate();
        }

        private async void OnFailRetryPwdKeyDown(object sender, KeyEventArgs e)
        {
            if (e.Key == Key.Enter)
            {
                e.Handled = true;
                ArchiveService.Shared.ExtractPassword = FailRetryPwdBox.Password;
                await ArchiveService.Shared.StartExtractAsync(toDesktop: false);
            }
        }

        private async void OnFailRetryPwdClick(object sender, RoutedEventArgs e)
        {
            ArchiveService.Shared.ExtractPassword = FailRetryPwdBox.Password;
            await ArchiveService.Shared.StartExtractAsync(toDesktop: false);
        }

        private void OnArchReturnReadyClick(object sender, RoutedEventArgs e)
        {
            _isEditingCompressPwd = false;
            ArchiveService.Shared.ReturnToReadyState();
        }

        private void OnArchRevealClick(object sender, RoutedEventArgs e)
        {
            string? p = ArchiveService.Shared.LastResult?.OutputPath;
            if (!string.IsNullOrEmpty(p))
                ShelfService.RevealInExplorer(p);
        }

        private void OnArchOpenClick(object sender, RoutedEventArgs e)
        {
            string? p = ArchiveService.Shared.LastResult?.OutputPath;
            if (!string.IsNullOrEmpty(p) && (File.Exists(p) || Directory.Exists(p)))
            {
                try { Process.Start(new ProcessStartInfo(p) { UseShellExecute = true }); } catch { }
            }
        }

        private async void OnArchQuickTransferClick(object sender, RoutedEventArgs e)
        {
            var r = ArchiveService.Shared.LastResult;
            if (r == null) return;
            var files = r.OutputPaths.Where(File.Exists).ToList();
            if (files.Count == 0) return;

            var peer = LanTransferService.Shared.DiscoveredPeers.FirstOrDefault();
            if (peer != null)
            {
                _ = await LanTransferService.Shared.SendFilesToPeerAsync(peer, files);
                SwitchToTransferRequested?.Invoke();
            }
            else
            {
                if (!LanTransferService.Shared.IsRunning)
                    LanTransferService.Shared.StartServer(out _);
                LanTransferService.Shared.ShareLocalFiles(files);
                SwitchToTransferRequested?.Invoke();
            }
        }

        private void OnArchDragOutMouseDown(object sender, MouseButtonEventArgs e)
        {
            _dragOutStart = e.GetPosition(this);
            _dragOutArmed = true;
        }

        private void OnArchDragOutMouseMove(object sender, MouseEventArgs e)
        {
            if (!_dragOutArmed || e.LeftButton != MouseButtonState.Pressed) return;
            var pos = e.GetPosition(this);
            if (Math.Abs(pos.X - _dragOutStart.X) > 6 || Math.Abs(pos.Y - _dragOutStart.Y) > 6)
            {
                _dragOutArmed = false;
                var r = ArchiveService.Shared.LastResult;
                if (r == null) return;
                var paths = r.OutputPaths.Where(p => File.Exists(p) || Directory.Exists(p)).ToArray();
                if (paths.Length == 0 && !string.IsNullOrEmpty(r.OutputPath))
                    paths = new[] { r.OutputPath };
                if (paths.Length > 0)
                {
                    var data = new DataObject(DataFormats.FileDrop, paths);
                    DragDrop.DoDragDrop(ArchDragOutPill, data, DragDropEffects.Copy);
                }
            }
        }

        // MARK: - Unified Drag & Drop

        private void OnDragOver(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop))
            {
                e.Effects = DragDropEffects.Copy;
                var blueStroke = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                var blueFill = new SolidColorBrush(Color.FromArgb(26, 56, 189, 248));
                SourceDropRect.Stroke = blueStroke;
                SourceDropRect.Fill = blueFill;
                ArchiveDropRect.Stroke = blueStroke;
                ArchiveDropRect.Fill = blueFill;
            }
            else
            {
                e.Effects = DragDropEffects.None;
            }
            e.Handled = true;
        }

        private void OnDragLeave(object sender, DragEventArgs e) => ResetDropStyle();

        private void OnDrop(object sender, DragEventArgs e)
        {
            _hoveredModePill = null;
            ResetDropStyle();
            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                ConvertTabSubMode? preferred = ArchiveService.Shared.ActiveSubMode == ConvertTabSubMode.Convert
                    ? null
                    : ArchiveService.Shared.ActiveSubMode;
                ArchiveService.Shared.RouteIncomingPaths(files, preferredMode: preferred);
            }
            e.Handled = true;
        }

        private void ResetDropStyle()
        {
            var normalStroke = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255));
            var normalFill = new SolidColorBrush(Color.FromArgb(13, 255, 255, 255));
            SourceDropRect.Stroke = normalStroke;
            SourceDropRect.Fill = normalFill;
            ArchiveDropRect.Stroke = normalStroke;
            ArchiveDropRect.Fill = normalFill;
        }
    }
}
