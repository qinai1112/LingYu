using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Text.Json;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed class ShelfService
    {
        private static readonly JsonSerializerOptions JsonOpts = new() { WriteIndented = false };
        private static readonly string StorePath = Path.Combine(AppPaths.LocalDataDir, "shelf.json");

        public static ShelfService Shared { get; } = new ShelfService();

        private readonly List<ShelfFileItem> _items = new();
        public IReadOnlyList<ShelfFileItem> Items => _items;

        public event Action? ItemsChanged;

        private sealed class ShelfRecord
        {
            public string Id { get; set; } = "";
            public string FilePath { get; set; } = "";
            public string FileName { get; set; } = "";
            public long FileSize { get; set; }
            public bool IsDirectory { get; set; }
            public DateTime AddedAt { get; set; }
        }

        private ShelfService()
        {
            LoadFromDisk();
        }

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
                SaveToDisk();
                ItemsChanged?.Invoke();
            }
        }

        public void Remove(string id)
        {
            int idx = _items.FindIndex(x => x.Id == id);
            if (idx >= 0)
            {
                _items.RemoveAt(idx);
                SaveToDisk();
                ItemsChanged?.Invoke();
            }
        }

        public void Clear()
        {
            if (_items.Count == 0) return;
            _items.Clear();
            SaveToDisk();
            ItemsChanged?.Invoke();
        }

        private void LoadFromDisk()
        {
            try
            {
                if (!File.Exists(StorePath)) return;
                string json = File.ReadAllText(StorePath);
                var records = JsonSerializer.Deserialize<List<ShelfRecord>>(json, JsonOpts);
                if (records == null || records.Count == 0) return;

                bool pruned = false;
                foreach (var rec in records)
                {
                    if (string.IsNullOrWhiteSpace(rec.FilePath)) { pruned = true; continue; }
                    bool isFile = File.Exists(rec.FilePath);
                    bool isDir = !isFile && Directory.Exists(rec.FilePath);
                    if (!isFile && !isDir) { pruned = true; continue; }

                    long size = rec.FileSize;
                    if (isFile)
                    {
                        try { size = new FileInfo(rec.FilePath).Length; } catch { }
                    }

                    string fileName = string.IsNullOrWhiteSpace(rec.FileName)
                        ? Path.GetFileName(rec.FilePath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar))
                        : rec.FileName;

                    _items.Add(new ShelfFileItem
                    {
                        Id = string.IsNullOrWhiteSpace(rec.Id) ? Guid.NewGuid().ToString("N") : rec.Id,
                        FilePath = rec.FilePath,
                        FileName = fileName,
                        FileSize = size,
                        IsDirectory = isDir,
                        AddedAt = rec.AddedAt == default ? DateTime.Now : rec.AddedAt,
                        Icon = Win32Native.ExtractSmallIcon(rec.FilePath)
                    });
                    if (_items.Count >= 40) break;
                }

                if (pruned)
                {
                    SaveToDisk();
                }
            }
            catch { }
        }

        private void SaveToDisk()
        {
            try
            {
                Directory.CreateDirectory(AppPaths.LocalDataDir);
                var records = _items.Select(x => new ShelfRecord
                {
                    Id = x.Id,
                    FilePath = x.FilePath,
                    FileName = x.FileName,
                    FileSize = x.FileSize,
                    IsDirectory = x.IsDirectory,
                    AddedAt = x.AddedAt
                }).ToList();

                string tmp = StorePath + ".tmp";
                File.WriteAllText(tmp, JsonSerializer.Serialize(records, JsonOpts));
                File.Move(tmp, StorePath, overwrite: true);
            }
            catch { }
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
