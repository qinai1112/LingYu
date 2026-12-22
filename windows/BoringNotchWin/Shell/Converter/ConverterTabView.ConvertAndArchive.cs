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
    public partial class ConverterTabView
    {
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
