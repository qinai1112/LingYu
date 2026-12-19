using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Media.Imaging;
using BoringNotchWin.Models;
using BoringNotchWin.Views;
using Drawing = System.Drawing;
using DrawingImaging = System.Drawing.Imaging;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Manages zero-desktop-clutter screenshots stored in %LocalAppData%\BoringNotch\Screenshots,
    /// floating sticky pin windows, auto-copy, desktop export, and max-count retention.
    /// </summary>
    public sealed class ScreenshotService
    {
        // IMPORTANT: Must be declared BEFORE Shared so LoadSavedScreenshots() in ctor sees initialized HashSet!
        private static readonly HashSet<string> SupportedExtensions = new(StringComparer.OrdinalIgnoreCase)
        {
            ".png", ".jpg", ".jpeg", ".bmp", ".webp", ".tiff", ".tif"
        };

        public static ScreenshotService Shared { get; } = new ScreenshotService();

        private readonly List<ScreenshotItem> _items = new();
        private readonly List<StickyImageWindow> _pinnedWindows = new();

        public string ScreenshotsDirectory { get; }
        public IReadOnlyList<ScreenshotItem> Items => _items;
        public int PinnedCount => _pinnedWindows.Count;

        public event Action? ItemsChanged;
        public event Action? PinnedChanged;
        public event Action<string>? StatusToast;

        private ScreenshotService()
        {
            ScreenshotsDirectory = Path.Combine(AppPaths.LocalDataDir, "Screenshots");
            Directory.CreateDirectory(ScreenshotsDirectory);
            LoadSavedScreenshots();
        }

        public void LoadSavedScreenshots()
        {
            _items.Clear();
            try
            {
                if (!Directory.Exists(ScreenshotsDirectory)) return;
                var files = Directory.GetFiles(ScreenshotsDirectory)
                    .Where(f => SupportedExtensions.Contains(Path.GetExtension(f)))
                    .OrderByDescending(File.GetCreationTimeUtc);
                int remaining = Math.Clamp(SettingsService.Shared.Current.ScreenshotMaxCount, 10, 200);

                foreach (string path in files)
                {
                    bool star = MediaActions.Store.Get(path).Star;
                    if (!star && remaining <= 0) continue;
                    var item = BuildItem(path);
                    if (item == null) continue;
                    _items.Add(item);
                    if (!star) remaining--;
                }
            }
            catch { }
            ItemsChanged?.Invoke();
        }

        public ScreenshotItem? SaveCapturedBitmap(Drawing.Bitmap bitmap, string filePrefix = "截屏", bool forceCopyToClipboard = false)
        {
            try
            {
                Directory.CreateDirectory(ScreenshotsDirectory);
                string baseName = $"{filePrefix} {DateTime.Now:yyyy-MM-dd HH.mm.ss}";
                string path = ImageToolsService.MakeUniqueOutputPath(ScreenshotsDirectory, baseName, "png");
                bitmap.Save(path, DrawingImaging.ImageFormat.Png);

                var item = BuildItem(path);
                if (item == null) return null;

                _items.Insert(0, item);
                EnforceMaxCount();
                OperationFeedback.Result(NotchTab.Capture);
                ItemsChanged?.Invoke();

                if (forceCopyToClipboard || SettingsService.Shared.Current.ScreenshotAutoCopy)
                {
                    CopyToClipboard(item);
                }

                StatusToast?.Invoke($"已吸入{filePrefix} ({item.PixelWidth}×{item.PixelHeight})");
                return item;
            }
            catch
            {
                return null;
            }
        }

        // System snips are already on the clipboard. Never publish another clipboard update.
        internal bool ImportSystemPng(byte[] png)
        {
            try
            {
                Directory.CreateDirectory(ScreenshotsDirectory);
                string path = ImageToolsService.MakeUniqueOutputPath(ScreenshotsDirectory,
                    $"系统截图 {DateTime.Now:yyyy-MM-dd HH.mm.ss.fff}", "png");
                using (var stream = new FileStream(path, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                    stream.Write(png);
                var item = BuildItem(path);
                if (item == null) { File.Delete(path); return false; }
                _items.Insert(0, item);
                EnforceMaxCount();
                OperationFeedback.Result(NotchTab.Capture);
                ItemsChanged?.Invoke();
                StatusToast?.Invoke($"系统截图已收入截录 ({item.PixelWidth}×{item.PixelHeight})");
                return true;
            }
            catch (Exception) { return false; }
        }

        public ScreenshotItem? ImportExistingImage(string sourcePath)
        {
            if (!File.Exists(sourcePath)) return null;
            try
            {
                Directory.CreateDirectory(ScreenshotsDirectory);
                string ext = Path.GetExtension(sourcePath).TrimStart('.');
                if (string.IsNullOrWhiteSpace(ext)) ext = "png";
                string outPath = ImageToolsService.MakeUniqueOutputPath(
                    ScreenshotsDirectory,
                    Path.GetFileNameWithoutExtension(sourcePath),
                    ext);
                File.Copy(sourcePath, outPath, overwrite: false);

                var item = BuildItem(outPath);
                if (item == null) return null;

                _items.Insert(0, item);
                EnforceMaxCount();
                OperationFeedback.Result(NotchTab.Capture);
                ItemsChanged?.Invoke();
                return item;
            }
            catch
            {
                return null;
            }
        }

        public void CopyToClipboard(ScreenshotItem item)
        {
            if (!File.Exists(item.FilePath)) return;
            try
            {
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.UriSource = new Uri(item.FilePath);
                bmp.EndInit();
                bmp.Freeze();

                ClipboardService.Shared.SuppressNextUpdate();
                Clipboard.SetImage(bmp);
            }
            catch { }
        }

        public string? SaveToDesktop(ScreenshotItem item)
        {
            if (!File.Exists(item.FilePath)) return null;
            try
            {
                string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                string stem = Path.GetFileNameWithoutExtension(item.FileName);
                string ext = Path.GetExtension(item.FileName).TrimStart('.');
                string dest = ImageToolsService.MakeUniqueOutputPath(desktop, stem, string.IsNullOrEmpty(ext) ? "png" : ext);
                File.Copy(item.FilePath, dest, overwrite: false);
                OperationFeedback.Saved("已保存原图到桌面",dest);
                return dest;
            }
            catch
            {
                return null;
            }
        }

        public void PinImageToScreen(string imagePath)
        {
            if (!File.Exists(imagePath)) return;
            try
            {
                var pinWin = new StickyImageWindow(imagePath);
                pinWin.Closed += (_, _) =>
                {
                    _pinnedWindows.Remove(pinWin);
                    PinnedChanged?.Invoke();
                };
                _pinnedWindows.Add(pinWin);
                pinWin.Show();
                PinnedChanged?.Invoke();
            }
            catch { }
        }

        public void OpenAnnotator(string imagePath)
        {
            if (string.IsNullOrWhiteSpace(imagePath) || !File.Exists(imagePath)) return;
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                try
                {
                    var win = new ScreenshotAnnotatorWindow(imagePath);
                    win.Show();
                    win.Activate();
                }
                catch (Exception ex)
                {
                    StatusToast?.Invoke($"无法打开标注窗口：{ex.Message}");
                }
            });
        }

        public void NotifyToast(string message) => StatusToast?.Invoke(message);

        public bool ReplaceScreenshotBitmap(string targetPath, Drawing.Bitmap updatedBitmap)
        {
            if (string.IsNullOrWhiteSpace(targetPath)) return false;
            try
            {
                string fullTarget = Path.GetFullPath(targetPath);
                string fullDir = Path.GetFullPath(ScreenshotsDirectory);
                bool insideGallery = fullTarget.StartsWith(fullDir, StringComparison.OrdinalIgnoreCase);

                if (insideGallery)
                {
                    string tmp = fullTarget + ".tmp.png";
                    updatedBitmap.Save(tmp, DrawingImaging.ImageFormat.Png);
                    File.Move(tmp, fullTarget, overwrite: true);

                    var rebuilt = BuildItem(fullTarget);
                    if (rebuilt != null)
                    {
                        int idx = _items.FindIndex(i => string.Equals(i.FilePath, fullTarget, StringComparison.OrdinalIgnoreCase));
                        if (idx >= 0) _items[idx] = rebuilt;
                        else _items.Insert(0, rebuilt);
                        ItemsChanged?.Invoke();
                    }

                    foreach (var pin in _pinnedWindows.ToList())
                    {
                        pin.RefreshIfPathMatches(fullTarget);
                    }
                }

                StatusToast?.Invoke("已复制标注图片到剪贴板");
                return true;
            }
            catch
            {
                return false;
            }
        }

        public void CloseAllPins()
        {
            foreach (var win in _pinnedWindows.ToList())
            {
                try { win.Close(); } catch { }
            }
            _pinnedWindows.Clear();
            PinnedChanged?.Invoke();
        }

        public void Delete(ScreenshotItem item) => MediaActions.Delete(new[]{item.FilePath});
        public void ClearAll() => MediaActions.Delete(_items.Select(i=>i.FilePath),true);

        public void OpenFolder()
        {
            try
            {
                Directory.CreateDirectory(ScreenshotsDirectory);
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{ScreenshotsDirectory}\"") { UseShellExecute = true });
            }
            catch { }
        }

        public void OpenFile(ScreenshotItem item)
        {
            if (!File.Exists(item.FilePath)) return;
            try
            {
                Process.Start(new ProcessStartInfo(item.FilePath) { UseShellExecute = true });
            }
            catch { }
        }

        public void RevealInExplorer(ScreenshotItem item) => ShelfService.RevealInExplorer(item.FilePath);

        private void EnforceMaxCount()
        {
            // Non-destructive display cap (1:1 macOS): only cap visible items in the notch list (preserving starred items),
            // NEVER delete or move older screenshot files on disk so users can always find them in the folder!
            int limit = Math.Clamp(SettingsService.Shared.Current.ScreenshotMaxCount, 10, 200);
            int nonStarSeen = 0;
            var kept = new List<ScreenshotItem>(_items.Count);
            foreach (var item in _items)
            {
                if (MediaActions.Store.Get(item.FilePath).Star)
                {
                    kept.Add(item);
                }
                else if (nonStarSeen < limit)
                {
                    nonStarSeen++;
                    kept.Add(item);
                }
            }
            if (kept.Count != _items.Count)
            {
                _items.Clear();
                _items.AddRange(kept);
            }
        }

        private static ScreenshotItem? BuildItem(string path)
        {
            try
            {
                if (!File.Exists(path)) return null;
                int pxW = 0, pxH = 0;
                using (var fs = File.OpenRead(path))
                {
                    var frame = BitmapFrame.Create(fs, BitmapCreateOptions.DelayCreation, BitmapCacheOption.None);
                    pxW = frame.PixelWidth;
                    pxH = frame.PixelHeight;
                }

                var thumb = MediaThumbs.Load(path,340);

                return new ScreenshotItem
                {
                    Id = Path.GetFileName(path),
                    FilePath = path,
                    FileName = Path.GetFileName(path),
                    CreatedAt = File.GetCreationTime(path),
                    PixelWidth = pxW,
                    PixelHeight = pxH,
                    Thumbnail = thumb
                };
            }
            catch
            {
                return null;
            }
        }
    }
}
