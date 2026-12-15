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
    internal string Detail = "浏览器临时文件 · 等待完成";
    internal bool Running = true, Ready, Muted;
    internal DateTime Started = DateTime.UtcNow;
    internal double? Progress;
    internal CancellationTokenSource? Cancellation;
    internal Action? Retry;
}

internal sealed class DownloadCenter : IDisposable
{
    private const string Activity = "local.downloads";
    internal static readonly DownloadCenter Shared = new();
    private readonly DispatcherTimer _pulse = new() { Interval = TimeSpan.FromSeconds(3) };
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

    private DownloadCenter() { _pulse.Tick += (_, _) => Publish(); }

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
        int ended = 0;
        _items.RemoveAll(x => !x.Running && (++ended > 50 || DateTime.UtcNow - x.Started > TimeSpan.FromDays(1)));
        Changed?.Invoke();
        var pending = _items.Where(x => x.Running && !x.Muted).ToList();
        _pulse.IsEnabled = Settings.DownloadAlerts && pending.Count > 0;
        var visible = pending.Where(x => x.Cancellation != null || (DateTime.UtcNow - x.Started).TotalSeconds >= 3).ToList();
        bool done = visible.Count == 0;
        if (!Settings.DownloadAlerts || (done && !completed))
        {
            LiveActivityHub.Shared.RemoveExternal(Activity); return;
        }
        double? ratio = visible.Count == 1 ? visible[0].Progress : null;
        LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
        {
            Id = Activity, Source = LiveActivitySource.LocalApi, Priority = 49,
            Status = done ? LiveActivityStatus.Success : LiveActivityStatus.Running,
            Progress = ratio, IsIndeterminate = !done && !ratio.HasValue,
            Title = done ? "文件下载完成" : $"{visible.Count} 项下载 · {visible[0].Detail}",
            CompactText = done ? "已下载" : ratio.HasValue ? $"↓ {ratio.Value:P0}" : $"↓ {visible.Count}",
            Icon = "download", Dismissible = true, ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(done ? 5 : 10),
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
            entry.Detail = $"GitHub · {s.bytes / 1e6:F1} MB · {rate / 1e6:F1} MB/s";
            if (s.length is > 0 && s.bytes <= s.length.Value)
            {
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
        }
    }

    public void Dispose()
    {
        _pulse.Stop(); _watcher?.Dispose(); _watcher = null;
        foreach (var item in _items.Where(x => x.Running)) item.Cancellation?.Cancel();
    }
}
