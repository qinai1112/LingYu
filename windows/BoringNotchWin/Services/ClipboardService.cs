using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text.Json;
using System.Windows;
using System.Windows.Media.Imaging;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Event-driven clipboard history service powered by Win32 WM_CLIPBOARDUPDATE (zero polling).
    /// Persists text & image history to %LocalAppData%\LingYu\clipboard.json + ClipboardImages\.
    /// </summary>
    public sealed class ClipboardService
    {
        private static readonly JsonSerializerOptions JsonOpts = new() { WriteIndented = false };
        private static readonly string StorePath = Path.Combine(AppPaths.LocalDataDir, "clipboard.json");
        private static readonly string ImagesDir = Path.Combine(AppPaths.LocalDataDir, "ClipboardImages");

        public static ClipboardService Shared { get; } = new ClipboardService();

        private readonly List<ClipboardEntry> _entries = new();
        private DateTime _suppressUntilUtc = DateTime.MinValue;
        private string _lastTextHash = "";

        public IReadOnlyList<ClipboardEntry> Entries => _entries;
        public event Action? EntriesChanged;

        private sealed class ClipboardRecord
        {
            public string Id { get; set; } = "";
            public bool IsImage { get; set; }
            public string Text { get; set; } = "";
            public string PreviewTitle { get; set; } = "";
            public string? ImageFile { get; set; }
            public int ImageWidth { get; set; }
            public int ImageHeight { get; set; }
            public bool IsPinned { get; set; }
            public DateTime Timestamp { get; set; }
        }

        private ClipboardService()
        {
            LoadFromDisk();
            SettingsService.Shared.SettingsChanged += () =>
            {
                if (TrimEntries())
                {
                    SaveToDisk();
                }
                EntriesChanged?.Invoke();
            };
        }

        public void SuppressNextUpdate(int durationMs = 450)
        {
            _suppressUntilUtc = DateTime.UtcNow.AddMilliseconds(durationMs);
        }

        public void OnClipboardUpdated()
        {
            if (DateTime.UtcNow < _suppressUntilUtc)
            {
                return;
            }
            if (!SettingsService.Shared.Current.EnableClipboardHistory)
                return;

            try
            {
                // Skip password-manager concealed/private clipboard formats (1Password, Bitwarden, KeePass, etc.)
                if (Clipboard.ContainsData("ExcludeClipboardContentFromMonitorProcessing") ||
                    Clipboard.ContainsData("Clipboard Viewer Ignore"))
                {
                    return;
                }
                if (Clipboard.ContainsData("CanIncludeInClipboardHistory"))
                {
                    try
                    {
                        var raw = Clipboard.GetData("CanIncludeInClipboardHistory");
                        if (raw is MemoryStream ms && ms.Length >= 4)
                        {
                            byte[] b = ms.ToArray();
                            if (BitConverter.ToInt32(b, 0) == 0) return;
                        }
                    }
                    catch { }
                }
                if (Clipboard.ContainsText())
                {
                    string text = Clipboard.GetText();
                    if (string.IsNullOrWhiteSpace(text)) return;

                    string trimmed = text.Trim();
                    if (string.Equals(trimmed, _lastTextHash, StringComparison.Ordinal)) return;
                    _lastTextHash = trimmed;

                    int existingIdx = _entries.FindIndex(e => !e.IsImage && string.Equals(e.Text, text, StringComparison.Ordinal));
                    if (existingIdx >= 0)
                    {
                        var existing = _entries[existingIdx];
                        existing.Timestamp = DateTime.Now;
                        _entries.RemoveAt(existingIdx);
                        InsertOrdered(existing);
                        SaveToDisk();
                        EntriesChanged?.Invoke();
                        return;
                    }

                    string preview = trimmed.Replace("\r\n", " ").Replace("\n", " ");
                    if (preview.Length > 72) preview = preview.Substring(0, 72) + "…";

                    var entry = new ClipboardEntry
                    {
                        IsImage = false,
                        Text = text,
                        PreviewTitle = preview,
                        Timestamp = DateTime.Now
                    };
                    InsertOrdered(entry);
                    TrimEntries();
                    SaveToDisk();
                    EntriesChanged?.Invoke();
                }
                else if (Clipboard.ContainsImage())
                {
                    var img = Clipboard.GetImage();
                    if (img == null) return;

                    using var ms = new MemoryStream();
                    var encoder = new PngBitmapEncoder();
                    encoder.Frames.Add(BitmapFrame.Create(img));
                    encoder.Save(ms);
                    byte[] pngBytes = ms.ToArray();
                    if (pngBytes.Length == 0 || pngBytes.Length > 15 * 1024 * 1024) return;

                    _lastTextHash = "";
                    BitmapImage thumb = CreateThumbnail(pngBytes);
                    var entry = new ClipboardEntry
                    {
                        IsImage = true,
                        PreviewTitle = $"图片 {img.PixelWidth}×{img.PixelHeight}",
                        ImagePngBytes = pngBytes,
                        Thumbnail = thumb,
                        ImageWidth = img.PixelWidth,
                        ImageHeight = img.PixelHeight,
                        Timestamp = DateTime.Now
                    };
                    InsertOrdered(entry);
                    TrimEntries();
                    SaveToDisk();
                    EntriesChanged?.Invoke();
                }
            }
            catch
            {
                // Clipboard may momentarily be locked by another application
            }
        }

        public void CopyBackToClipboard(ClipboardEntry entry)
        {
            try
            {
                SuppressNextUpdate(500);
                if (entry.IsImage && entry.ImagePngBytes != null)
                {
                    using var ms = new MemoryStream(entry.ImagePngBytes);
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.StreamSource = ms;
                    bmp.EndInit();
                    bmp.Freeze();
                    Clipboard.SetImage(bmp);
                }
                else if (!entry.IsImage)
                {
                    _lastTextHash = entry.Text.Trim();
                    Clipboard.SetText(entry.Text);
                }
            }
            catch
            {
                _suppressUntilUtc = DateTime.MinValue;
            }
        }

        public void TogglePin(string id)
        {
            var item = _entries.FirstOrDefault(e => e.Id == id);
            if (item == null) return;
            item.IsPinned = !item.IsPinned;
            Resort();
            SaveToDisk();
            EntriesChanged?.Invoke();
        }

        public void Remove(string id)
        {
            int idx = _entries.FindIndex(e => e.Id == id);
            if (idx >= 0)
            {
                _entries.RemoveAt(idx);
                SaveToDisk();
                EntriesChanged?.Invoke();
            }
        }

        public void ClearUnpinned()
        {
            int removed = _entries.RemoveAll(e => !e.IsPinned);
            if (removed > 0)
            {
                SaveToDisk();
                EntriesChanged?.Invoke();
            }
        }

        public void ClearAll()
        {
            if (_entries.Count == 0) return;
            _entries.Clear();
            _lastTextHash = "";
            SaveToDisk();
            EntriesChanged?.Invoke();
        }

        private void InsertOrdered(ClipboardEntry entry)
        {
            _entries.Insert(0, entry);
            Resort();
        }

        private void Resort()
        {
            var ordered = _entries
                .OrderByDescending(e => e.IsPinned)
                .ThenByDescending(e => e.Timestamp)
                .ToList();
            _entries.Clear();
            _entries.AddRange(ordered);
        }

        private bool TrimEntries()
        {
            bool trimmed = false;
            int maxCount = Math.Clamp(SettingsService.Shared.Current.ClipboardHistoryMaxCount, 10, 200);
            while (_entries.Count(e => !e.IsPinned) > maxCount)
            {
                int idx = _entries.FindLastIndex(e => !e.IsPinned);
                if (idx < 0) break;
                _entries.RemoveAt(idx);
                trimmed = true;
            }
            return trimmed;
        }

        private void LoadFromDisk()
        {
            try
            {
                if (!File.Exists(StorePath)) return;
                string json = File.ReadAllText(StorePath);
                var records = JsonSerializer.Deserialize<List<ClipboardRecord>>(json, JsonOpts);
                if (records == null || records.Count == 0) return;

                foreach (var rec in records)
                {
                    string id = string.IsNullOrWhiteSpace(rec.Id) ? Guid.NewGuid().ToString("N") : rec.Id;
                    if (rec.IsImage)
                    {
                        if (string.IsNullOrWhiteSpace(rec.ImageFile)) continue;
                        string imgPath = Path.Combine(ImagesDir, Path.GetFileName(rec.ImageFile));
                        if (!File.Exists(imgPath)) continue;
                        try
                        {
                            byte[] pngBytes = File.ReadAllBytes(imgPath);
                            if (pngBytes.Length == 0 || pngBytes.Length > 15 * 1024 * 1024) continue;
                            var thumb = CreateThumbnail(pngBytes);
                            _entries.Add(new ClipboardEntry
                            {
                                Id = id,
                                IsImage = true,
                                PreviewTitle = string.IsNullOrWhiteSpace(rec.PreviewTitle)
                                    ? $"图片 {rec.ImageWidth}×{rec.ImageHeight}"
                                    : rec.PreviewTitle,
                                ImagePngBytes = pngBytes,
                                Thumbnail = thumb,
                                ImageWidth = rec.ImageWidth,
                                ImageHeight = rec.ImageHeight,
                                IsPinned = rec.IsPinned,
                                Timestamp = rec.Timestamp
                            });
                        }
                        catch { }
                    }
                    else
                    {
                        if (string.IsNullOrWhiteSpace(rec.Text)) continue;
                        string preview = rec.PreviewTitle;
                        if (string.IsNullOrWhiteSpace(preview))
                        {
                            preview = rec.Text.Trim().Replace("\r\n", " ").Replace("\n", " ");
                            if (preview.Length > 72) preview = preview.Substring(0, 72) + "…";
                        }
                        _entries.Add(new ClipboardEntry
                        {
                            Id = id,
                            IsImage = false,
                            Text = rec.Text,
                            PreviewTitle = preview,
                            IsPinned = rec.IsPinned,
                            Timestamp = rec.Timestamp
                        });
                    }
                }

                Resort();
                TrimEntries();
            }
            catch { }
        }

        private void SaveToDisk()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                bool hasImages = _entries.Any(e => e.IsImage && e.ImagePngBytes != null);
                if (hasImages)
                {
                    Directory.CreateDirectory(ImagesDir);
                }

                var activeImageFiles = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
                var records = new List<ClipboardRecord>(_entries.Count);

                foreach (var entry in _entries)
                {
                    string? imgFile = null;
                    if (entry.IsImage)
                    {
                        if (entry.ImagePngBytes == null || entry.ImagePngBytes.Length == 0) continue;
                        imgFile = $"{entry.Id}.png";
                        string imgPath = Path.Combine(ImagesDir, imgFile);
                        if (!File.Exists(imgPath))
                        {
                            try { File.WriteAllBytes(imgPath, entry.ImagePngBytes); } catch { continue; }
                        }
                        activeImageFiles.Add(imgFile);
                    }

                    records.Add(new ClipboardRecord
                    {
                        Id = entry.Id,
                        IsImage = entry.IsImage,
                        Text = entry.IsImage ? "" : entry.Text,
                        PreviewTitle = entry.PreviewTitle,
                        ImageFile = imgFile,
                        ImageWidth = entry.ImageWidth,
                        ImageHeight = entry.ImageHeight,
                        IsPinned = entry.IsPinned,
                        Timestamp = entry.Timestamp
                    });
                }

                string tmp = StorePath + ".tmp";
                File.WriteAllText(tmp, JsonSerializer.Serialize(records, JsonOpts));
                File.Move(tmp, StorePath, overwrite: true);

                // Clean up orphaned PNG files no longer referenced by history
                if (Directory.Exists(ImagesDir))
                {
                    foreach (string file in Directory.EnumerateFiles(ImagesDir, "*.png"))
                    {
                        string name = Path.GetFileName(file);
                        if (!activeImageFiles.Contains(name))
                        {
                            try { File.Delete(file); } catch { }
                        }
                    }
                }
            }
            catch { }
        }

        private static BitmapImage CreateThumbnail(byte[] pngBytes)
        {
            using var ms = new MemoryStream(pngBytes);
            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.DecodePixelWidth = 120;
            bmp.StreamSource = ms;
            bmp.EndInit();
            bmp.Freeze();
            return bmp;
        }
    }
}
