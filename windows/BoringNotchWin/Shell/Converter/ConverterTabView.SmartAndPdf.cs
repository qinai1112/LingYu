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

    }
}
