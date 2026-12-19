using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Threading;
using BoringNotchWin.Models;
using BoringNotchWin.Views;

namespace BoringNotchWin.Services;

internal sealed class DownloadRecord(string path)
{
    internal string Path = path;
    internal string Detail = "正在准备下载…";
    internal bool Running = true, Ready, Muted;
    internal DateTime Started = DateTime.UtcNow;
    internal double? Progress;
    internal long ReceivedBytes;
    internal long? ExpectedBytes;
    internal double SpeedBytesPerSec;
    internal long LastSampleBytes;
    internal DateTime LastSampleAt = DateTime.UtcNow;
    internal CancellationTokenSource? Cancellation;
    internal Action? Retry;

    internal string DisplayName
    {
        get
        {
            string name = System.IO.Path.GetFileName(Path);
            string ext = System.IO.Path.GetExtension(name).ToLowerInvariant();
            if (ext is ".crdownload" or ".part" or ".download")
            {
                string stripped = System.IO.Path.GetFileNameWithoutExtension(name);
                if (!string.IsNullOrWhiteSpace(stripped)) return stripped;
            }
            return name;
        }
    }
}

internal sealed class DownloadCenter : IDisposable
{
    private const string Activity = "local.downloads";
    internal static readonly DownloadCenter Shared = new();
    private readonly DispatcherTimer _pulse = new() { Interval = TimeSpan.FromSeconds(1) };
    private FileSystemWatcher? _watcher;
    private readonly List<DownloadRecord> _items = new();
    internal IEnumerable<DownloadRecord> Items => _items.OrderByDescending(x => x.Running);
    internal event Action? Changed;
    internal string Status { get; private set; } = "已关闭";
    private static AppSettings Settings => SettingsService.Shared.Current;

    [DllImport("shell32.dll")]
    private static extern int SHGetKnownFolderPath(in Guid id, uint flags, IntPtr token, out IntPtr path);
    internal static string DownloadsFolder()
    {
        Guid downloads = new("374DE290-123F-4565-9164-39C4925E467B");
        if (SHGetKnownFolderPath(in downloads, 0, IntPtr.Zero, out var pointer) == 0)
        {
            try { if (Marshal.PtrToStringUni(pointer) is string path) return path; }
            finally { Marshal.FreeCoTaskMem(pointer); }
        }
        return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads");
    }

    private DownloadCenter() { _pulse.Tick += (_, _) => { SampleActiveBrowserDownloads(); Publish(); }; }

    private static string FormatSpeed(double bps)
    {
        if (bps >= 1_000_000) return $"{bps / 1_000_000:F1} MB/s";
        if (bps >= 1_000) return $"{bps / 1_000:F0} KB/s";
        if (bps >= 1) return $"{bps:F0} B/s";
        return "0 B/s";
    }

    private static string FormatBytes(long bytes)
    {
        double d = Math.Max(0, bytes);
        if (d >= 1_000_000_000) return $"{d / 1_000_000_000:F2} GB";
        if (d >= 1_000_000) return $"{d / 1_000_000:F1} MB";
        if (d >= 1_000) return $"{d / 1_000:F0} KB";
        return $"{Math.Max(0, bytes)} B";
    }

    private void SampleActiveBrowserDownloads()
    {
        var now = DateTime.UtcNow;
        foreach (var item in _items.Where(x => x.Running && x.Cancellation == null && !x.Muted))
        {
            try
            {
                if (!File.Exists(item.Path)) continue;
                long size = new FileInfo(item.Path).Length;
                double dt = Math.Max(0.25, (now - item.LastSampleAt).TotalSeconds);
                long delta = Math.Max(0L, size - item.LastSampleBytes);
                double instant = delta / dt;
                if (item.LastSampleBytes == 0 && size > 0 && item.SpeedBytesPerSec == 0)
                {
                    item.SpeedBytesPerSec = 0;
                }
                else if (instant > 0)
                {
                    item.SpeedBytesPerSec = item.SpeedBytesPerSec > 0
                        ? item.SpeedBytesPerSec * 0.45 + instant * 0.55
                        : instant;
                }
                else
                {
                    item.SpeedBytesPerSec = item.SpeedBytesPerSec < 8_000 ? 0 : item.SpeedBytesPerSec * 0.35;
                }
                item.LastSampleBytes = size;
                item.LastSampleAt = now;
                item.ReceivedBytes = size;
                string speedStr = FormatSpeed(item.SpeedBytesPerSec);
                item.Detail = size > 0
                    ? $"{FormatBytes(size)} · {speedStr}"
                    : $"正在下载 · {speedStr}";
            }
            catch { }
        }
    }

    internal void Start()
    {
        if (!Settings.DownloadMigrationDone)
        {
            Settings.WatchDownloads = Settings.AnomalyNetMonitorEnabled;
            Settings.AnomalyNetMonitorEnabled = false;
            Settings.DownloadMigrationDone = true;
            SettingsService.Shared.SaveSilent();
        }
        LiveActivityHub.Shared.RegisterCallbackHandler("downloads:", (_, _) =>
            Application.Current.Dispatcher.InvokeAsync(() => WorkspaceWindow.Open()));
        Restart();
    }

    internal static bool IsPartial(string path) =>
        !Path.GetFileName(path).StartsWith(".", StringComparison.Ordinal) &&
        Path.GetExtension(path).ToLowerInvariant() is ".crdownload" or ".part" or ".download";

    internal void Restart()
    {
        _watcher?.Dispose(); _watcher = null;
        _items.RemoveAll(x => x.Cancellation == null);
        Status = "已关闭";
        if (Settings.WatchDownloads)
        {
            try
            {
                var dir = string.IsNullOrEmpty(Settings.DownloadFolder) ? DownloadsFolder() : Settings.DownloadFolder;
                var watcher = new FileSystemWatcher(dir) { NotifyFilter = NotifyFilters.FileName };
                _watcher = watcher;
                void Dispatch(Action action) => Application.Current?.Dispatcher.InvokeAsync(() =>
                {
                    if (_watcher == watcher) action();
                });
                watcher.Created += (_, e) => { if (IsPartial(e.FullPath)) Dispatch(() => Begin(e.FullPath)); };
                watcher.Renamed += (_, e) =>
                {
                    if (IsPartial(e.OldFullPath) || IsPartial(e.FullPath))
                        Dispatch(() => Rename(e.OldFullPath, e.FullPath));
                };
                watcher.Deleted += (_, e) =>
                {
                    if (!IsPartial(e.FullPath)) return;
                    Dispatch(() =>
                    {
                        var item = Find(e.FullPath);
                        if (item != null) { _items.Remove(item); Publish(); }
                    });
                };
                watcher.Error += (_, _) => Dispatch(() =>
                {
                    _watcher?.Dispose(); _watcher = null;
                    _items.RemoveAll(x => x.Running && x.Cancellation == null);
                    Status = "监听中断，请重新开启";
                    Publish();
                });
                watcher.EnableRaisingEvents = true;
                Status = "监听中 · " + dir;
            }
            catch (Exception e)
            {
                _watcher?.Dispose(); _watcher = null;
                Status = "目录不可用 · " + e.Message;
            }
        }
        Publish();
    }

    private DownloadRecord? Find(string path) => _items.FirstOrDefault(x => x.Running && x.Cancellation == null &&
        string.Equals(x.Path, path, StringComparison.OrdinalIgnoreCase));

    private void Begin(string path)
    {
        if (Find(path) != null) return;
        _items.Insert(0, new DownloadRecord(path));
        Publish();
    }

    private void Rename(string from, string to)
    {
        var item = Find(from);
        if (IsPartial(to))
        {
            if (item == null) Begin(to);
            else { item.Path = to; Publish(); }
            return;
        }
        if (item == null) return;
        if (!File.Exists(to) || Path.GetFileName(to).StartsWith(".") ||
            Path.GetExtension(to).ToLowerInvariant() is ".tmp" or ".partial")
        {
            _items.Remove(item); Publish(); return;
        }
        _items.RemoveAll(x => x.Ready && string.Equals(x.Path, to, StringComparison.OrdinalIgnoreCase));
        item.Path = to; item.Running = false; item.Ready = true; item.Detail = "下载完成";
        Publish(!item.Muted && (DateTime.UtcNow - item.Started).TotalSeconds >= 3);
    }

    internal void Mute()
    {
        foreach (var item in _items.Where(x => x.Running)) item.Muted = true;
        Publish();
    }

    internal void ClearHistory() { _items.RemoveAll(x => !x.Running); Publish(); }

    internal void Publish(bool completed = false)
    {
        if (completed) OperationFeedback.Result(BoringNotchWin.Models.NotchTab.Shelf);
        int ended = 0;
        _items.RemoveAll(x => !x.Running && (++ended > 50 || DateTime.UtcNow - x.Started > TimeSpan.FromDays(1)));
        Changed?.Invoke();
        var pending = _items.Where(x => x.Running && !x.Muted).ToList();
        _pulse.IsEnabled = Settings.DownloadAlerts && pending.Count > 0;
        var visible = pending.Where(x => x.Cancellation != null || x.ReceivedBytes > 512_000 || (DateTime.UtcNow - x.Started).TotalSeconds >= 1.5).ToList();
        bool done = visible.Count == 0;
        if (!Settings.DownloadAlerts || (done && !completed))
        {
            LiveActivityHub.Shared.RemoveExternal(Activity); return;
        }
        var first = visible.FirstOrDefault();
        double? ratio = visible.Count == 1 ? first?.Progress : null;
        string titleText;
        string compactText;
        if (done)
        {
            titleText = "文件下载完成";
            compactText = "已完成";
        }
        else if (first != null)
        {
            string name = first.DisplayName;
            titleText = visible.Count > 1 ? $"{visible.Count} 项 · {name}" : name;
            string speedStr = FormatSpeed(first.SpeedBytesPerSec);
            if (ratio.HasValue)
            {
                compactText = $"{(int)Math.Round(Math.Clamp(ratio.Value, 0, 1) * 100)}% · {speedStr}";
            }
            else if (first.ReceivedBytes > 0)
            {
                compactText = $"{FormatBytes(first.ReceivedBytes)} · {speedStr}";
            }
            else
            {
                compactText = speedStr;
            }
        }
        else
        {
            titleText = "正在下载";
            compactText = $"↓ {visible.Count}";
        }
        LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
        {
            Id = Activity, Source = LiveActivitySource.LocalApi, Priority = 49,
            Status = done ? LiveActivityStatus.Success : LiveActivityStatus.Running,
            Progress = ratio, IsIndeterminate = !done && !ratio.HasValue,
            Title = titleText,
            CompactText = compactText,
            Icon = "download", AccentHex = done ? "#22C55E" : "#38BDF8",
            Dismissible = true, ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(done ? 5 : 10),
            Actions = new[] { new LiveActivityAction { Label = "下载中心", Type = LiveActivityActionType.Callback, CallbackId = "downloads:open", Decision = "open" } }
        });
    }

    // Enqueued on the UI dispatcher. Only progress snapshots are posted back from the streaming worker.
    internal async Task DownloadAsync(string destination, Func<CancellationToken, Task<HttpResponseMessage>> request)
    {
        if (_items.Any(x => x.Running && x.Path == destination)) return;
        using var source = new CancellationTokenSource();
        var entry = new DownloadRecord(destination) { Cancellation = source, Detail = "GitHub · 正在连接" };
        _items.Insert(0, entry);
        Publish();
        var token = source.Token;
        string temp = destination + "." + Guid.NewGuid().ToString("N") + ".tmp";
        var snapshots = new Progress<(long bytes, long? length, double seconds)>(s =>
        {
            if (!entry.Running) return;
            double rate = s.bytes / Math.Max(0.1, s.seconds);
            entry.ReceivedBytes = s.bytes;
            entry.SpeedBytesPerSec = rate;
            entry.Detail = $"GitHub · {FormatBytes(s.bytes)} · {FormatSpeed(rate)}";
            if (s.length is > 0 && s.bytes <= s.length.Value)
            {
                entry.ExpectedBytes = s.length.Value;
                entry.Progress = (double)s.bytes / s.length.Value;
                if (s.seconds >= 2 && rate > 0) entry.Detail += $" · 约 {(s.length.Value - s.bytes)/rate:F0} 秒";
            }
            Changed?.Invoke();
        });
        try
        {
            entry.Path = await Task.Run(async () =>
            {
                using var response = await request(token);
                response.EnsureSuccessStatusCode();
                var total = response.Content.Headers.ContentLength;
                await using var input = await response.Content.ReadAsStreamAsync(token);
                await using (var output = new FileStream(temp, FileMode.CreateNew, FileAccess.Write, FileShare.None, 81920, true))
                {
                    var watch = Stopwatch.StartNew();
                    double last = 0;
                    byte[] buffer = new byte[81920];
                    int count;
                    while ((count = await input.ReadAsync(buffer, token)) > 0)
                    {
                        await output.WriteAsync(buffer.AsMemory(0, count), token);
                        double now = watch.Elapsed.TotalSeconds;
                        if (now - last < 0.5) continue;
                        last = now;
                        ((IProgress<(long,long?,double)>)snapshots).Report((output.Position,total,now));
                    }
                    if (output.Position == 0 || (total.HasValue && output.Position != total.Value)) throw new IOException("文件长度不符");
                }
                token.ThrowIfCancellationRequested();
                string target = destination;
                for (int i = 1; File.Exists(target); i++) target = Path.ChangeExtension(destination, $"{i}.zip");
                File.Move(temp, target, false);
                return target;
            }, token);
            entry.Ready = true;
            entry.Detail = "GitHub · 已完成";
        }
        catch (Exception e)
        {
            entry.Detail = source.IsCancellationRequested ? "已取消" : "拉包失败 · " + e.Message;
            entry.Retry = () => { _items.Remove(entry); _ = DownloadAsync(destination, request); };
        }
        finally
        {
            try { File.Delete(temp); } catch { }
            entry.Running = false; entry.Progress = null;
            Publish(entry.Ready && !entry.Muted);
            if(!entry.Muted && !source.IsCancellationRequested)
            {
                if(entry.Ready) OperationFeedback.Saved("下载完成 · "+entry.DisplayName,entry.Path);
                else if(entry.Retry!=null)OperationFeedback.Post(entry.Detail,"重试",()=>{if(_items.Contains(entry))entry.Retry?.Invoke();});
            }
        }
    }

    public void Dispose()
    {
        _pulse.Stop(); _watcher?.Dispose(); _watcher = null;
        foreach (var item in _items.Where(x => x.Running)) item.Cancellation?.Cancel();
    }
}
