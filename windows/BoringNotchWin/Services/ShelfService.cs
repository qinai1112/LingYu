using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed class ShelfService
    {
        public static ShelfService Shared { get; } = new ShelfService();

        private readonly List<ShelfFileItem> _items = new();
        public IReadOnlyList<ShelfFileItem> Items => _items;

        public event Action? ItemsChanged;

        private ShelfService() { }

        public void AddPaths(IEnumerable<string> paths)
        {
            bool changed = false;
            foreach (string rawPath in paths)
            {
                if (string.IsNullOrWhiteSpace(rawPath)) continue;
                bool isFile = File.Exists(rawPath);
                bool isDir = !isFile && Directory.Exists(rawPath);
                if (!isFile && !isDir) continue;

                // Deduplicate existing path by moving to front
                int existingIdx = _items.FindIndex(x => string.Equals(x.FilePath, rawPath, StringComparison.OrdinalIgnoreCase));
                if (existingIdx >= 0)
                {
                    var existing = _items[existingIdx];
                    _items.RemoveAt(existingIdx);
                    _items.Insert(0, existing);
                    changed = true;
                    continue;
                }

                long size = 0;
                if (isFile)
                {
                    try { size = new FileInfo(rawPath).Length; } catch { }
                }

                _items.Insert(0, new ShelfFileItem
                {
                    FilePath = rawPath,
                    FileName = Path.GetFileName(rawPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)),
                    FileSize = size,
                    IsDirectory = isDir,
                    AddedAt = DateTime.Now,
                    Icon = Win32Native.ExtractSmallIcon(rawPath)
                });
                changed = true;
            }

            if (changed)
            {
                if (_items.Count > 40)
                {
                    _items.RemoveRange(40, _items.Count - 40);
                }
                ItemsChanged?.Invoke();
            }
        }

        public void Remove(string id)
        {
            int idx = _items.FindIndex(x => x.Id == id);
            if (idx >= 0)
            {
                _items.RemoveAt(idx);
                ItemsChanged?.Invoke();
            }
        }

        public void Clear()
        {
            if (_items.Count == 0) return;
            _items.Clear();
            ItemsChanged?.Invoke();
        }

        public static void RevealInExplorer(string path)
        {
            if (string.IsNullOrWhiteSpace(path)) return;
            try
            {
                if (File.Exists(path) || Directory.Exists(path))
                {
                    Process.Start(new ProcessStartInfo("explorer.exe", $"/select,\"{path}\"") { UseShellExecute = true });
                }
            }
            catch { }
        }
    }
}
