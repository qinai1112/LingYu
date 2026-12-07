using System;
using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Services;
using Microsoft.Win32;

namespace BoringNotchWin.Views
{
    public partial class ConverterTabView : UserControl
    {
        public ConverterTabView()
        {
            InitializeComponent();
            ConverterService.Shared.StateChanged += () => Dispatcher.BeginInvoke(RenderState);
            Loaded += (_, _) =>
            {
                ConverterService.Shared.RefreshFfmpegAvailability();
                RenderState();
            };
        }

        public void HandleExternalDroppedFiles(string[] files)
        {
            ConverterService.Shared.LoadFiles(files);
        }

        private void RenderState()
        {
            var svc = ConverterService.Shared;
            bool hasFiles = svc.InputPaths.Count > 0;

            TopKindText.Text = !hasFiles
                ? "万能格式转换"
                : $"{KindLabel(svc.SourceKind)} · {svc.PrimaryExtensionUpper}";

            TopStatusText.Text = svc.Phase switch
            {
                ConverterPhase.Converting => $"{(int)Math.Round(svc.Progress * 100)}%",
                ConverterPhase.Completed => "已保存至原文件同目录",
                _ => ""
            };

            CancelBtn.Visibility = svc.Phase == ConverterPhase.Converting ? Visibility.Visible : Visibility.Collapsed;
            PickFileBtn.Visibility = svc.Phase == ConverterPhase.Converting ? Visibility.Collapsed : Visibility.Visible;
            ClearFileBtn.Visibility = svc.Phase != ConverterPhase.Converting && hasFiles ? Visibility.Visible : Visibility.Collapsed;

            // Left pane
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

            // Right pane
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

                if (svc.TargetOptions.Count == 0)
                {
                    TargetButtonsPanel.Children.Add(new TextBlock
                    {
                        Text = "暂不支持此扩展名的格式转换",
                        FontFamily = (FontFamily)FindResource("NotchFont"),
                        FontSize = 10.5,
                        Foreground = new SolidColorBrush(Color.FromRgb(251, 146, 60)),
                        Margin = new Thickness(2, 10, 0, 0)
                    });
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
                string fileName = Path.GetFileName(svc.OutputPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));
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

        private static string KindLabel(ConverterSourceKind kind) => kind switch
        {
            ConverterSourceKind.Image => "图片",
            ConverterSourceKind.Pdf => "PDF 文档",
            ConverterSourceKind.Document => "文档",
            ConverterSourceKind.Video => "视频",
            ConverterSourceKind.Audio => "音频",
            _ => "文件"
        };

        private void PickFiles()
        {
            var dlg = new OpenFileDialog
            {
                Title = "选择要转换的文件（图片支持多选合 PDF）",
                Multiselect = true
            };
            if (dlg.ShowDialog() == true && dlg.FileNames.Length > 0)
            {
                ConverterService.Shared.LoadFiles(dlg.FileNames);
            }
        }

        private void OnLeftPaneClick(object sender, MouseButtonEventArgs e)
        {
            if (ConverterService.Shared.InputPaths.Count == 0) PickFiles();
        }

        private void OnPickFilesClick(object sender, RoutedEventArgs e) => PickFiles();
        private void OnClearClick(object sender, RoutedEventArgs e) => ConverterService.Shared.ClearFiles();
        private void OnCancelClick(object sender, RoutedEventArgs e) => ConverterService.Shared.CancelActive();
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

        private void OnDragOver(object sender, DragEventArgs e)
        {
            if (e.Data.GetDataPresent(DataFormats.FileDrop))
            {
                e.Effects = DragDropEffects.Copy;
                SourceDropRect.Stroke = new SolidColorBrush(Color.FromRgb(56, 189, 248));
                SourceDropRect.Fill = new SolidColorBrush(Color.FromArgb(26, 56, 189, 248));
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
            ResetDropStyle();
            if (e.Data.GetDataPresent(DataFormats.FileDrop) &&
                e.Data.GetData(DataFormats.FileDrop) is string[] files && files.Length > 0)
            {
                ConverterService.Shared.LoadFiles(files);
            }
            e.Handled = true;
        }

        private void ResetDropStyle()
        {
            SourceDropRect.Stroke = new SolidColorBrush(Color.FromArgb(36, 255, 255, 255));
            SourceDropRect.Fill = new SolidColorBrush(Color.FromArgb(13, 255, 255, 255));
        }
    }
}
