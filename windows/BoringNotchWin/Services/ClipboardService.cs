using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Windows;
using System.Windows.Media.Imaging;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Event-driven clipboard history service powered by Win32 WM_CLIPBOARDUPDATE (zero polling).
    /// </summary>
    public sealed class ClipboardService
    {
        public static ClipboardService Shared { get; } = new ClipboardService();

        private readonly List<ClipboardEntry> _entries = new();
        private DateTime _suppressUntilUtc = DateTime.MinValue;
        private string _lastTextHash = "";

        public IReadOnlyList<ClipboardEntry> Entries => _entries;
        public event Action? EntriesChanged;

        private ClipboardService()
        {
            SettingsService.Shared.SettingsChanged += () =>
            {
                TrimEntries();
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
            EntriesChanged?.Invoke();
        }

        public void Remove(string id)
        {
            int idx = _entries.FindIndex(e => e.Id == id);
            if (idx >= 0)
            {
                _entries.RemoveAt(idx);
                EntriesChanged?.Invoke();
            }
        }

        public void ClearUnpinned()
        {
            int removed = _entries.RemoveAll(e => !e.IsPinned);
            if (removed > 0) EntriesChanged?.Invoke();
        }

        public void ClearAll()
        {
            if (_entries.Count == 0) return;
            _entries.Clear();
            _lastTextHash = "";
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

        private void TrimEntries()
        {
            int maxCount = Math.Clamp(SettingsService.Shared.Current.ClipboardHistoryMaxCount, 10, 200);
            while (_entries.Count(e => !e.IsPinned) > maxCount)
            {
                int idx = _entries.FindLastIndex(e => !e.IsPinned);
                if (idx < 0) break;
                _entries.RemoveAt(idx);
            }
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
