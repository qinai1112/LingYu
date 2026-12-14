using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Net.NetworkInformation;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Phase 5: Anomaly-Aware Network Speed & High-Load Rescue for Windows.
    /// - Zero visual clutter during normal usage.
    /// - Samples NIC byte delta every 2s; surfaces download/upload capsule ONLY after >=3s sustained above threshold
    ///   and retracts 5s after dropping below threshold.
    /// - High-load rescue is default OFF on Windows (gaming-friendly) and automatically silenced during fullscreen apps;
    ///   strictly protects Windows critical system processes and requires user confirmation before terminating any process.
    /// </summary>
    public sealed class SystemAnomalyMonitorService : IDisposable
    {
        private static readonly HashSet<string> CriticalSystemProcesses = new(StringComparer.OrdinalIgnoreCase)
        {
            "system", "idle", "registry", "smss", "csrss", "wininit", "services",
            "lsass", "winlogon", "fontdrvhost", "dwm", "explorer", "svchost",
            "taskmgr", "audiodg", "spoolsv", "searchindexer", "securityhealthservice",
            "msmpeng", "ntoskrnl", "lingyu", "boringnotchwin"
        };

        // Windows red line: Shared MUST be declared AFTER all static readonly fields.
        public static readonly SystemAnomalyMonitorService Shared = new();

        private readonly object _lock = new();
        private CancellationTokenSource? _cts;
        private bool _isSuspended;
        private bool _disposed;

        // Network throughput state
        private long? _prevRxBytes;
        private long? _prevTxBytes;
        private DateTimeOffset? _prevNetSampleUtc;
        private DateTimeOffset? _netHighSinceUtc;
        private DateTimeOffset? _netLowSinceUtc;
        private bool _isNetBannerShowing;

        // High-load state
        private ulong? _prevIdleTicks;
        private ulong? _prevTotalTicks;
        private DateTimeOffset? _highCpuSinceUtc;
        private DateTimeOffset? _highMemSinceUtc;
        private DateTimeOffset _nextProcessLookup;
        private readonly Dictionary<string, DateTimeOffset> _cooldownUntilByProcess = new(StringComparer.OrdinalIgnoreCase);

        public string LastStatusSummary { get; private set; } = "静默守护中（异常时自动露头）";

        private SystemAnomalyMonitorService()
        {
            RegisterCallbacks();
        }

        public void StartIfEnabled()
        {
            if (_disposed) return;
            var s = SettingsService.Shared.Current;
            bool needNet = s.AnomalyNetMonitorEnabled;
            bool needLoad = s.AnomalyHighLoadEnabled;

            if (!needNet && _isNetBannerShowing)
            {
                LiveActivityHub.Shared.RemoveExternal("anomaly.net");
                _isNetBannerShowing = false;
            }
            if (!needLoad)
            {
                LiveActivityHub.Shared.RemoveExternal("anomaly.load");
                _highCpuSinceUtc = null;
                _highMemSinceUtc = null;
            }

            if ((!needNet && !needLoad) || _isSuspended)
            {
                StopLoopOnly();
                return;
            }

            lock (_lock)
            {
                if (_cts != null) return;
                _cts = new CancellationTokenSource();
                var token = _cts.Token;
                _ = Task.Run(() => LoopAsync(token), token);
            }
        }

        public void SetSuspended(bool suspended)
        {
            _isSuspended = suspended;
            if (suspended)
            {
                StopLoopOnly();
            }
            else
            {
                ResetCounters();
                StartIfEnabled();
            }
        }

        public void Stop()
        {
            StopLoopOnly();
            LiveActivityHub.Shared.RemoveExternal("anomaly.net");
            LiveActivityHub.Shared.RemoveExternal("anomaly.load");
            _isNetBannerShowing = false;
            ResetCounters();
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            Stop();
        }

        private void StopLoopOnly()
        {
            lock (_lock)
            {
                try { _cts?.Cancel(); } catch { }
                try { _cts?.Dispose(); } catch { }
                _cts = null;
            }
        }

        private void ResetCounters()
        {
            _prevRxBytes = null;
            _prevTxBytes = null;
            _prevNetSampleUtc = null;
            _netHighSinceUtc = null;
            _netLowSinceUtc = null;
            _prevIdleTicks = null;
            _prevTotalTicks = null;
            _highCpuSinceUtc = null;
            _highMemSinceUtc = null;
        }

        private async Task LoopAsync(CancellationToken ct)
        {
            while (!ct.IsCancellationRequested && !_isSuspended)
            {
                var s = SettingsService.Shared.Current;
                if (!s.AnomalyNetMonitorEnabled && !s.AnomalyHighLoadEnabled) break;

                try { SampleOnce(s); } catch { }

                try { await Task.Delay(2000, ct).ConfigureAwait(false); }
                catch (OperationCanceledException) { break; }
            }
        }

        private void SampleOnce(AppSettings s)
        {
            var now = DateTimeOffset.UtcNow;

            // 1. Network throughput check (2s cumulative NIC byte delta)
            if (s.AnomalyNetMonitorEnabled)
            {
                var (rx, tx) = ReadTotalNetworkBytes();
                if (_prevRxBytes.HasValue && _prevTxBytes.HasValue && _prevNetSampleUtc.HasValue)
                {
                    double dt = (now - _prevNetSampleUtc.Value).TotalSeconds;
                    if (dt >= 0.5 && dt <= 10.0 && rx >= _prevRxBytes.Value && tx >= _prevTxBytes.Value)
                    {
                        double downMBps = (rx - _prevRxBytes.Value) / dt / (1024.0 * 1024.0);
                        double upMBps = (tx - _prevTxBytes.Value) / dt / (1024.0 * 1024.0);
                        double peak = Math.Max(downMBps, upMBps);
                        double threshold = Math.Max(0.5, s.AnomalyNetThresholdMBps);

                        if (peak >= threshold)
                        {
                            _netLowSinceUtc = null;
                            _netHighSinceUtc ??= now;
                            if ((now - _netHighSinceUtc.Value).TotalSeconds >= 2.0)
                            {
                                _isNetBannerShowing = true;
                                bool isDown = downMBps >= upMBps;
                                string arrow = isDown ? "↓" : "↑";
                                string speedStr = peak >= 100 ? $"{peak:0}" : $"{peak:0.0}";
                                string title = isDown ? $"高速下载 · ↓ {speedStr} MB/s" : $"高速上传 · ↑ {speedStr} MB/s";
                                double progress = Math.Clamp(peak / Math.Max(20.0, threshold * 10.0), 0.08, 1.0);

                                LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
                                {
                                    Id = "anomaly.net",
                                    Source = LiveActivitySource.LocalApi,
                                    Priority = 48,
                                    Status = LiveActivityStatus.Running,
                                    Progress = progress,
                                    Title = title,
                                    CompactText = $"{arrow}{speedStr}M",
                                    Icon = isDown ? "download" : "upload",
                                    AccentHex = isDown ? "#38BDF8" : "#A855F7",
                                    UpdatedAt = now,
                                    ExpiresAt = now.AddSeconds(12),
                                    Dismissible = true
                                });
                                LastStatusSummary = title;
                            }
                        }
                        else
                        {
                            _netHighSinceUtc = null;
                            if (_isNetBannerShowing)
                            {
                                _netLowSinceUtc ??= now;
                                if ((now - _netLowSinceUtc.Value).TotalSeconds >= 5.0)
                                {
                                    LiveActivityHub.Shared.RemoveExternal("anomaly.net");
                                    _isNetBannerShowing = false;
                                    _netLowSinceUtc = null;
                                    LastStatusSummary = "静默守护中（异常时自动露头）";
                                }
                            }
                        }
                    }
                }
                _prevRxBytes = rx;
                _prevTxBytes = tx;
                _prevNetSampleUtc = now;
            }

            // 2. Normalized High CPU / Memory rescue alert (default OFF on Windows; silent during fullscreen D3D games)
            if (s.AnomalyHighLoadEnabled)
            {
                // Auto-silence during D3D fullscreen games / presentation mode
                if (Win32Native.SHQueryUserNotificationState(out var qState) == 0 &&
                    (qState == Win32Native.QUERY_USER_NOTIFICATION_STATE.QUNS_RUNNING_D3D_FULL_SCREEN ||
                     qState == Win32Native.QUERY_USER_NOTIFICATION_STATE.QUNS_PRESENTATION_MODE))
                {
                    _highCpuSinceUtc = null;
                    _highMemSinceUtc = null;
                    return;
                }

                double cpuPct = SampleNormalizedSystemCpuPercent();
                double memPct = SampleSystemMemoryPercent();

                if (cpuPct >= 85.0) _highCpuSinceUtc ??= now;
                else _highCpuSinceUtc = null;

                if (memPct >= 90.0) _highMemSinceUtc ??= now;
                else _highMemSinceUtc = null;

                bool triggerCpu = _highCpuSinceUtc.HasValue && (now - _highCpuSinceUtc.Value).TotalSeconds >= 30.0;
                bool triggerMem = _highMemSinceUtc.HasValue && (now - _highMemSinceUtc.Value).TotalSeconds >= 10.0;

                if ((triggerCpu || triggerMem) && now >= _nextProcessLookup)
                {
                    _nextProcessLookup = now.AddSeconds(10);
                    var whitelist = ParseWhitelist(s.AnomalyWhitelistProcesses);
                    var culprit = FindTopNonSystemProcess(prioritizeMemory: triggerMem && !triggerCpu, whitelist);
                    if (culprit.HasValue)
                    {
                        var (pid, procName) = culprit.Value;
                        bool inCooldown = _cooldownUntilByProcess.TryGetValue(procName, out var until) && until > now;
                        if (!inCooldown)
                        {
                            _cooldownUntilByProcess[procName] = now.AddMinutes(10);
                            _highCpuSinceUtc = null;
                            _highMemSinceUtc = null;

                            string title = triggerCpu
                                ? $"{procName} 负载过高 ({(int)Math.Round(cpuPct)}% CPU)"
                                : $"内存吃紧 {(int)Math.Round(memPct)}% · {procName}";
                            string compact = triggerCpu
                                ? $"{(int)Math.Round(cpuPct)}%"
                                : $"{(int)Math.Round(memPct)}%";

                            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
                            {
                                Id = "anomaly.load",
                                Source = LiveActivitySource.LocalApi,
                                Priority = 86,
                                Status = LiveActivityStatus.Error,
                                IsIndeterminate = true,
                                Title = title,
                                CompactText = compact,
                                Icon = "warning",
                                AccentHex = "#EF4444",
                                Actions = new[]
                                {
                                    new LiveActivityAction
                                    {
                                        Label = "任务管理器",
                                        Type = LiveActivityActionType.Callback,
                                        CallbackId = "anomaly_taskmgr:open",
                                        Decision = "open",
                                        AccentHex = "#64748B"
                                    },
                                    new LiveActivityAction
                                    {
                                        Label = "结束进程",
                                        Type = LiveActivityActionType.Callback,
                                        CallbackId = $"anomaly_kill:{pid}:{procName}",
                                        Decision = "kill",
                                        AccentHex = "#EF4444"
                                    }
                                },
                                UpdatedAt = now,
                                ExpiresAt = now.AddSeconds(45),
                                Dismissible = true
                            });
                            LastStatusSummary = title;
                        }
                    }
                }
            }
        }

        private static (long Rx, long Tx) ReadTotalNetworkBytes()
        {
            long rx = 0, tx = 0;
            try
            {
                foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
                {
                    if (nic.OperationalStatus != OperationalStatus.Up) continue;
                    if (nic.NetworkInterfaceType is NetworkInterfaceType.Loopback or NetworkInterfaceType.Tunnel) continue;
                    var stats = nic.GetIPStatistics();
                    rx += stats.BytesReceived;
                    tx += stats.BytesSent;
                }
            }
            catch { }
            return (rx, tx);
        }

        private double SampleNormalizedSystemCpuPercent()
        {
            if (!Win32Native.GetSystemTimes(out var idleFt, out var kernelFt, out var userFt))
                return 0;

            ulong idle = idleFt.ToUInt64();
            ulong total = kernelFt.ToUInt64() + userFt.ToUInt64();
            double pct = 0;
            if (_prevIdleTicks.HasValue && _prevTotalTicks.HasValue && total > _prevTotalTicks.Value)
            {
                ulong dTotal = total - _prevTotalTicks.Value;
                ulong dIdle = idle >= _prevIdleTicks.Value ? (idle - _prevIdleTicks.Value) : 0;
                if (dTotal > 0 && dTotal >= dIdle)
                {
                    pct = (double)(dTotal - dIdle) / dTotal * 100.0;
                }
            }
            _prevIdleTicks = idle;
            _prevTotalTicks = total;
            return Math.Clamp(pct, 0, 100);
        }

        private static double SampleSystemMemoryPercent()
        {
            var ms = new Win32Native.MEMORYSTATUSEX { dwLength = (uint)Marshal.SizeOf<Win32Native.MEMORYSTATUSEX>() };
            return Win32Native.GlobalMemoryStatusEx(ref ms) ? ms.dwMemoryLoad : 0;
        }

        private static HashSet<string> ParseWhitelist(string? raw)
        {
            var set = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            if (string.IsNullOrWhiteSpace(raw)) return set;
            foreach (string part in raw.Split(new[] { ',', '，', ';', '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
            {
                string trimmed = part.Trim();
                if (!string.IsNullOrEmpty(trimmed)) set.Add(trimmed);
            }
            return set;
        }

        private static bool IsWhitelisted(string procName, HashSet<string> whitelist)
        {
            if (CriticalSystemProcesses.Contains(procName)) return true;
            foreach (string item in whitelist)
            {
                if (procName.Equals(item, StringComparison.OrdinalIgnoreCase) ||
                    procName.Contains(item, StringComparison.OrdinalIgnoreCase))
                {
                    return true;
                }
            }
            return false;
        }

        private static (int Pid, string Name)? FindTopNonSystemProcess(bool prioritizeMemory, HashSet<string> whitelist)
        {
            int ownPid = Environment.ProcessId;
            int bestPid = 0;
            string bestName = "";
            double bestScore = 0;

            try
            {
                foreach (var p in Process.GetProcesses())
                {
                    try
                    {
                        if (p.Id <= 4 || p.Id == ownPid) continue;
                        string name = p.ProcessName;
                        if (string.IsNullOrWhiteSpace(name) || IsWhitelisted(name, whitelist)) continue;

                        double score = prioritizeMemory
                            ? p.WorkingSet64 / (1024.0 * 1024.0)
                            : p.TotalProcessorTime.TotalSeconds + (p.WorkingSet64 / (1024.0 * 1024.0) * 0.05);

                        if (score > bestScore)
                        {
                            bestScore = score;
                            bestPid = p.Id;
                            bestName = name;
                        }
                    }
                    catch { }
                    finally { p.Dispose(); }
                }
            }
            catch { }

            return bestPid > 4 ? (bestPid, bestName) : null;
        }

        private void RegisterCallbacks()
        {
            LiveActivityHub.Shared.RegisterCallbackHandler("anomaly_taskmgr:", (_, _) =>
            {
                try
                {
                    Process.Start(new ProcessStartInfo { FileName = "taskmgr.exe", UseShellExecute = true });
                }
                catch { }
            });

            LiveActivityHub.Shared.RegisterCallbackHandler("anomaly_kill:", (cbId, _) =>
            {
                string rest = cbId["anomaly_kill:".Length..];
                int sep = rest.IndexOf(':');
                if (sep <= 0 || !int.TryParse(rest[..sep], out int pid)) return;
                string procName = rest[(sep + 1)..];
                if (CriticalSystemProcesses.Contains(procName) || pid <= 4 || pid == Environment.ProcessId) return;

                Application.Current?.Dispatcher.BeginInvoke(() =>
                {
                    var ans = MessageBox.Show(
                        $"确定结束高占用进程「{procName}」（PID {pid}）吗？\n未保存的数据可能会丢失。",
                        "灵屿 · 高负载预警",
                        MessageBoxButton.YesNo,
                        MessageBoxImage.Warning);
                    if (ans != MessageBoxResult.Yes) return;

                    bool ok = false;
                    try
                    {
                        using var proc = Process.GetProcessById(pid);
                        if (string.Equals(proc.ProcessName, procName, StringComparison.OrdinalIgnoreCase) &&
                            !CriticalSystemProcesses.Contains(proc.ProcessName))
                        {
                            if (!proc.CloseMainWindow())
                            {
                                proc.Kill(entireProcessTree: false);
                            }
                            ok = true;
                        }
                    }
                    catch { }

                    LiveActivityHub.Shared.RemoveExternal("anomaly.load");
                    LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
                    {
                        Id = "anomaly.load.result",
                        Source = LiveActivitySource.LocalApi,
                        Priority = 70,
                        Status = ok ? LiveActivityStatus.Success : LiveActivityStatus.Error,
                        Title = ok ? $"已结束进程 {procName}" : $"无法结束进程 {procName}（可能已退出或受保护）",
                        CompactText = ok ? "✓" : "!",
                        Icon = ok ? "check" : "warning",
                        AccentHex = ok ? "#22C55E" : "#EF4444",
                        ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(4),
                        Dismissible = true
                    });
                });
            });
        }
    }
}
