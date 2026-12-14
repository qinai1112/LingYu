using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text.RegularExpressions;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using BoringNotchWin.Interop;

namespace BoringNotchWin.Services
{
    // Observe completed system snips, without registering or overriding any shortcut.
    internal sealed class SystemScreenshotImport : IDisposable
    {
        [DllImport("user32.dll")] private static extern IntPtr GetClipboardOwner();
        [DllImport("shell32.dll")] private static extern int SHGetKnownFolderPath(
            ref Guid id, uint flags, IntPtr token, out IntPtr path);

        private readonly Dispatcher _dispatcher = Dispatcher.CurrentDispatcher;
        private readonly List<FileSystemWatcher> _watchers = new();
        private readonly Dictionary<string, long> _recent = new();
        private readonly HashSet<string> _pending = new(StringComparer.OrdinalIgnoreCase);
        private int _generation;
        private bool _enabled, _disposed;
        private uint _sequence;

        internal static bool IsSnippingTool(string process) =>
            process.Equals("SnippingTool", StringComparison.OrdinalIgnoreCase) ||
            process.Equals("ScreenClippingHost", StringComparison.OrdinalIgnoreCase) ||
            process.Equals("ScreenSketch", StringComparison.OrdinalIgnoreCase) ||
            process.Equals("SnipAndSketch", StringComparison.OrdinalIgnoreCase);

        internal static bool IsScreenshotName(string name) =>
            Regex.IsMatch(name, @"^(?:屏幕截图|螢幕擷取畫面|屏幕快照|截图|Screenshot)\s*(?:\(\d+\)|\d{4}[-_]\d{2}[-_]\d{2}[ _-]\d{6}(?: \(\d+\))?)\.png$",
                RegexOptions.IgnoreCase | RegexOptions.CultureInvariant);

        private static IEnumerable<string> Directories()
        {
            var paths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            var id = new Guid("B7BEDE81-DF94-4682-A7D8-57A52620B86F"); // FOLDERID_Screenshots
            IntPtr ptr = IntPtr.Zero;
            try
            {
                if (SHGetKnownFolderPath(ref id, 0x4000, IntPtr.Zero, out ptr) == 0 &&
                    Marshal.PtrToStringUni(ptr) is string folder) paths.Add(folder);
            }
            finally { if (ptr != IntPtr.Zero) Marshal.FreeCoTaskMem(ptr); }
            string pictures = Environment.GetFolderPath(Environment.SpecialFolder.MyPictures);
            if (!string.IsNullOrEmpty(pictures))
            {
                paths.Add(Path.Combine(pictures, "Screenshots"));
                paths.Add(Path.Combine(pictures, "屏幕截图"));
            }
            return paths;
        }

        internal void Enable(bool enabled, string? testFolder = null)
        {
            if (_disposed || enabled == _enabled) return;
            _enabled = enabled;
            int generation = ++_generation;
            foreach (var watcher in _watchers) watcher.Dispose();
            _watchers.Clear();
            _pending.Clear();
            if (!enabled) return;
            foreach (string path in testFolder == null ? Directories() : new[] { testFolder })
            {
                try
                {
                    if (!Directory.Exists(path))
                    {
                        // Windows can create Pictures/Screenshots only on the first snip.
                        string? parent = Path.GetDirectoryName(path);
                        if (parent == null || !Directory.Exists(parent)) continue;
                        var created = new FileSystemWatcher(parent, Path.GetFileName(path))
                            { NotifyFilter = NotifyFilters.DirectoryName };
                        _watchers.Add(created);
                        created.Created += (_, _) => _dispatcher.BeginInvoke(() =>
                        {
                            if (!_enabled || generation != _generation || !Directory.Exists(path)) return;
                            Enable(false);
                            Enable(true, testFolder);
                            try
                            {
                                foreach (var file in Directory.EnumerateFiles(path, "*.png"))
                                    if (IsScreenshotName(Path.GetFileName(file)) &&
                                        File.GetCreationTimeUtc(file) > DateTime.UtcNow.AddSeconds(-5))
                                        _ = ReadFileAsync(file, _generation);
                            }
                            catch (IOException) { }
                            catch (UnauthorizedAccessException) { }
                        });
                        created.EnableRaisingEvents = true;
                        continue;
                    }
                    var watcher = new FileSystemWatcher(path, "*.png") { NotifyFilter = NotifyFilters.FileName };
                    _watchers.Add(watcher);
                    void Queue(object sender, FileSystemEventArgs e)
                    {
                        if (IsScreenshotName(Path.GetFileName(e.FullPath)))
                            _dispatcher.BeginInvoke(() => ReadFileAsync(e.FullPath, generation));
                    }
                    watcher.Created += Queue;
                    watcher.Renamed += Queue;
                    watcher.EnableRaisingEvents = true;
                }
                catch (IOException) { }
                catch (UnauthorizedAccessException) { }
            }
        }

        private async Task ReadFileAsync(string path, int generation)
        {
            if (!_enabled || _generation != generation || !_pending.Add(path)) return;
            try
            {
                foreach (int delay in new[] { 150, 300, 600, 1200 })
                {
                    await Task.Delay(delay);
                    if (!_enabled || generation != _generation) return;
                    try
                    {
                        var image = await Task.Run(() =>
                        {
                            var file = new FileInfo(path);
                            if (file.Attributes.HasFlag(FileAttributes.ReparsePoint) ||
                                file.Length > 64 * 1024 * 1024 || file.CreationTimeUtc < DateTime.UtcNow.AddMinutes(-1)) return null;
                            using var stream = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read);
                            return DecodePng(stream);
                        });
                        if (image != null && _generation == generation) await ImportAsync(image);
                        return;
                    }
                    catch (Exception ex) when (ex is IOException or FileFormatException or COMException) { }
                }
            }
            catch (Exception) { /* A file can be removed, replaced or inaccessible. */ }
            finally { _pending.Remove(path); }
        }

        private static BitmapSource? DecodePng(Stream stream)
        {
            if (stream.CanSeek) stream.Position = 0;
            var frame = new PngBitmapDecoder(stream, BitmapCreateOptions.IgnoreColorProfile, BitmapCacheOption.OnDemand).Frames[0];
            if ((long)frame.PixelWidth * frame.PixelHeight > 60_000_000) return null;
            var copy = new WriteableBitmap(frame);
            copy.Freeze();
            return copy;
        }

        internal async void ClipboardChanged()
        {
            if (!_enabled) return;
            uint sequence = Win32Native.GetClipboardSequenceNumber();
            if (sequence == _sequence) return;
            _sequence = sequence;
            int generation = _generation;
            try
            {
                Win32Native.GetWindowThreadProcessId(GetClipboardOwner(), out var pid);
                if (pid == 0 || pid == Environment.ProcessId) return;
                using var process = Process.GetProcessById((int)pid);
                if (!IsSnippingTool(process.ProcessName)) return;
                foreach (int delay in new[] { 60, 120, 240, 480 })
                {
                    await Task.Delay(delay);
                    if (!_enabled || generation != _generation || sequence != Win32Native.GetClipboardSequenceNumber()) return;
                    try
                    {
                        var data = Clipboard.GetDataObject();
                        if (data == null) continue;
                        if (data.GetDataPresent("ExcludeClipboardContentFromMonitorProcessing") ||
                            data.GetDataPresent("Clipboard Viewer Ignore")) return;
                        if (data.GetDataPresent("CanIncludeInClipboardHistory"))
                        {
                            var allowed = data.GetData("CanIncludeInClipboardHistory");
                            if (allowed is not MemoryStream flag || flag.Length < 4 || BitConverter.ToInt32(flag.ToArray(), 0) == 0) return;
                        }
                        BitmapSource? image = null;
                        try
                        {
                            if (data.GetData("PNG") is Stream png) image = DecodePng(png);
                        }
                        catch (Exception ex) when (ex is FileFormatException or IOException or NotSupportedException) { }
                        image ??= Clipboard.GetImage();
                        if (image == null) continue;
                        if (sequence != Win32Native.GetClipboardSequenceNumber()) return;
                        if (!image.IsFrozen) { image = image.Clone(); image.Freeze(); }
                        await ImportAsync(image);
                        return;
                    }
                    catch (COMException) { }
                }
            }
            catch (Exception) { /* Owner exited, clipboard unavailable or unsupported image. */ }
        }

        internal async Task ImportAsync(BitmapSource image)
        {
            if (!_enabled || (long)image.PixelWidth * image.PixelHeight > 60_000_000) return;
            int generation = _generation;
            var result = await Task.Run(() =>
            {
                // PNG and CF_BITMAP can differ in alpha and DPI even for the same capture.
                var pixels = new FormatConvertedBitmap(image, PixelFormats.Bgr24, null, 0);
                int stride = checked(pixels.PixelWidth * 3);
                using var hash = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);
                hash.AppendData(BitConverter.GetBytes(stride));
                var rows = new byte[stride * Math.Min(32, pixels.PixelHeight)];
                for (int y = 0; y < pixels.PixelHeight; y += 32)
                {
                    int count = Math.Min(32, pixels.PixelHeight - y);
                    pixels.CopyPixels(new Int32Rect(0, y, pixels.PixelWidth, count), rows, stride, 0);
                    hash.AppendData(rows, 0, stride * count);
                }
                using var buffer = new MemoryStream();
                var encoder = new PngBitmapEncoder();
                encoder.Frames.Add(BitmapFrame.Create(pixels));
                encoder.Save(buffer);
                return (Key: Convert.ToHexString(hash.GetHashAndReset()), Png: buffer.ToArray());
            });
            if (!_enabled || _generation != generation) return;
            long now = Environment.TickCount64;
            foreach (var pair in _recent)
                if (now - pair.Value > 5000) _recent.Remove(pair.Key);
            if (_recent.ContainsKey(result.Key)) return;
            if (ScreenshotService.Shared.ImportSystemPng(result.Png)) _recent[result.Key] = now;
        }

        public void Dispose()
        {
            Enable(false);
            _disposed = true;
        }
    }
}
