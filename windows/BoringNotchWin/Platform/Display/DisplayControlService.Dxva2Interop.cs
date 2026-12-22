using System;
using System.Collections.Concurrent;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Views;

namespace BoringNotchWin.Services
{
    public sealed partial class DisplayControlService
    {
        private void EnqueueDdcWrite(byte vcpCode, uint value)
        {
            _pendingWrites[vcpCode] = value;
            _writeSignal.Set();
        }

        private void DdcWriterLoop()
        {
            while (!_disposed)
            {
                // Wait indefinitely until a write is enqueued or disposed -> 0% idle wakeup!
                _writeSignal.WaitOne();
                if (_disposed) break;

                // Small 30ms debounce window so dragging sliders batches cleanly
                Thread.Sleep(30);

                // ONLY attach thread to active input desktop in --kvm-agent Lock Screen mode
                // (calling SetThreadDesktop in normal interactive desktop mode is unnecessary and can interfere with dxva2)
                if (_isKvmAgentProcess)
                {
                    try
                    {
                        IntPtr hInputDesk = OpenInputDesktopDdc(0, false, 0x000F01FF);
                        if (hInputDesk != IntPtr.Zero)
                        {
                            SetThreadDesktopDdc(hInputDesk);
                            CloseDesktopDdc(hInputDesk);
                        }
                    }
                    catch { }
                }

                foreach (byte code in _pendingWrites.Keys.ToArray())
                {
                    if (_disposed) break;
                    if (_pendingWrites.TryRemove(code, out uint val))
                    {
                        bool written;
                        uint lastErr;
                        lock (_ddcLock)
                        {
                            written = WriteVcpWithFallback(code, val, out lastErr);
                        }

                        if (!written)
                        {
                            LastDdcErrorCode = lastErr;
                            LastDdcErrorHint = DescribeDdcError(lastErr);
                            AppendDdcLog($"write FAILED vcp=0x{code:X2} val=0x{val:X} err=0x{lastErr:X8} ({LastDdcErrorHint})");
                        }

                        if (code == VcpInputSource)
                        {
                            InputWriteKnownFailing = !written;
                            if (written)
                            {
                                LastDdcErrorCode = 0;
                                LastDdcErrorHint = "";
                                lock (_stateLock)
                                {
                                    _hasConfirmedDdc = true;
                                    _state.SupportsDdc = true;
                                }
                            }
                            try { InputResult?.Invoke(written); } catch { }
                            try { VcpWriteCompleted?.Invoke(code, written, lastErr); } catch { }
                        }
                        else if (code == VcpAudioVolume)
                        {
                            if (!written)
                            {
                                lock (_stateLock)
                                {
                                    if (_lastObservedHardwareVolume >= 0)
                                        _state.MonitorVolume = _lastObservedHardwareVolume;
                                    _pendingVolumeVerifyTarget = -1;
                                }
                                try { VcpWriteCompleted?.Invoke(code, false, lastErr); } catch { }
                            }
                            else
                            {
                                // Perform a single one-shot read-back verification when user stops dragging and delta >= 15%,
                                // catching monitors that return TRUE from SetVCPFeature(0x62) as a firmware no-op!
                                int verifyTarget;
                                int verifyBefore;
                                uint verifyRaw;
                                bool shouldVerify;
                                lock (_stateLock)
                                {
                                    shouldVerify = !_volumeWriteVerified && _pendingVolumeVerifyTarget >= 0 && !_pendingWrites.ContainsKey(VcpAudioVolume);
                                    verifyTarget = _pendingVolumeVerifyTarget;
                                    verifyBefore = _pendingVolumeVerifyBefore;
                                    verifyRaw = _pendingVolumeVerifyRaw;
                                    if (shouldVerify) _pendingVolumeVerifyTarget = -1;
                                }

                                if (shouldVerify && !_pendingWrites.ContainsKey(VcpAudioVolume))
                                {
                                    Thread.Sleep(320);
                                    if (!_pendingWrites.ContainsKey(VcpAudioVolume))
                                    {
                                        bool effective = VerifyMonitorVolumeWrite(verifyTarget, verifyBefore, verifyRaw, out int actualPct);
                                        if (effective)
                                        {
                                            lock (_stateLock)
                                            {
                                                _volumeWriteVerified = true;
                                                if (actualPct >= 0)
                                                    _lastObservedHardwareVolume = actualPct;
                                            }
                                            try { VcpWriteCompleted?.Invoke(code, true, 0); } catch { }
                                        }
                                        else
                                        {
                                            AppendDdcLog($"verify FAILED vcp=0x62 target={verifyTarget}% before={verifyBefore}% actual={actualPct}%");
                                            lock (_stateLock)
                                            {
                                                if (actualPct >= 0)
                                                {
                                                    _lastObservedHardwareVolume = actualPct;
                                                    _state.MonitorVolume = actualPct;
                                                }
                                            }
                                            LastDdcErrorCode = 0xE0000062;
                                            LastDdcErrorHint = "显示器未响应 DDC 音量指令";
                                            try { VcpWriteCompleted?.Invoke(code, false, 0xE0000062); } catch { }
                                        }
                                    }
                                }
                                else
                                {
                                    try { VcpWriteCompleted?.Invoke(code, true, 0); } catch { }
                                }
                            }
                        }
                        else
                        {
                            try { VcpWriteCompleted?.Invoke(code, written, lastErr); } catch { }
                        }
                    }
                }
            }
        }

        private bool VerifyMonitorVolumeWrite(int targetPct, int beforePct, uint raw, out int actualPct)
        {
            actualPct = -1;
            lock (_ddcLock)
            {
                if (TryReadCurrentVolumePercentLocked(out int readPct))
                {
                    actualPct = readPct;
                    if (Math.Abs(readPct - targetPct) <= 18 || Math.Abs(readPct - beforePct) >= 4) return true;
                    // One gentle retry if read-back still looks stale (slow monitor scalar firmware)
                    Thread.Sleep(140);
                    WriteVcpWithFallback(VcpAudioVolume, raw, out _);
                    Thread.Sleep(320);
                    if (TryReadCurrentVolumePercentLocked(out int readPct2))
                    {
                        actualPct = readPct2;
                        if (Math.Abs(readPct2 - targetPct) <= 18 || Math.Abs(readPct2 - beforePct) >= 4) return true;
                        // If value did not move toward target from beforePct at all, treat as firmware no-op!
                        if (Math.Abs(readPct2 - beforePct) <= 2) return false;
                        return true;
                    }
                }
            }
            // Write-only monitors (read-back unsupported) should not be falsely disabled
            return true;
        }

        private bool TryReadCurrentVolumePercentLocked(out int percent)
        {
            percent = -1;
            int found = -1;
            int idx = 0;
            int preferredIdx = _preferredMonitorIndex;

            ForEachActivePhysicalMonitor((hPhys, _desc) =>
            {
                if (_hasConfirmedDdc && preferredIdx >= 0 && idx++ != preferredIdx) return true;
                if (TryGetVcpWithRetry(hPhys, VcpAudioVolume, out uint curVol, out uint maxVol, out _, attempts: 2) && (maxVol > 0 || curVol <= 100))
                {
                    uint effMax = maxVol > 0 ? maxVol : 100u;
                    found = (int)Math.Clamp(Math.Round(curVol * 100.0 / effMax), 0, 100);
                    return false;
                }
                return true;
            });

            if (found >= 0)
            {
                percent = found;
                return true;
            }
            return false;
        }

        private bool WriteVcpWithFallback(byte code, uint val, out uint lastError)
        {
            bool succeeded = false;
            lastError = 0;
            int preferredIdx = _preferredMonitorIndex;
            bool triedPreferred = false;
            uint errLocal = 0;

            // Pass 1: try preferred confirmed DDC monitor first if known
            if (_hasConfirmedDdc && preferredIdx >= 0)
            {
                int idx = 0;
                ForEachActivePhysicalMonitor((hPhys, _desc) =>
                {
                    if (idx++ != preferredIdx) return true;
                    triedPreferred = true;
                    succeeded = TrySetVcpWithRetry(hPhys, code, val, out errLocal, attempts: 3);
                    return false;
                });
                if (succeeded)
                {
                    lastError = 0;
                    return true;
                }
                // Give DP AUX / I2C bus breathing room before reopening physical monitor handles
                Thread.Sleep(120);
            }

            // Pass 2: iterate other active physical monitors (or give a single monitor one cooled-down final retry)
            int totalMonitors = 0;
            int scanIdx = 0;
            ForEachActivePhysicalMonitor((hPhys, _desc) =>
            {
                totalMonitors++;
                int myIdx = scanIdx++;
                if (triedPreferred && myIdx == preferredIdx) return true;
                if (TrySetVcpWithRetry(hPhys, code, val, out uint e2, attempts: 3))
                {
                    succeeded = true;
                    _preferredMonitorIndex = myIdx;
                    errLocal = 0;
                    return false;
                }
                if (e2 != 0) errLocal = e2;
                return true;
            });

            if (!succeeded && triedPreferred && totalMonitors == 1)
            {
                Thread.Sleep(180);
                int idx = 0;
                ForEachActivePhysicalMonitor((hPhys, _desc) =>
                {
                    if (idx++ != preferredIdx) return true;
                    if (TrySetVcpWithRetry(hPhys, code, val, out uint e3, attempts: 1))
                    {
                        succeeded = true;
                        errLocal = 0;
                    }
                    else if (e3 != 0)
                    {
                        errLocal = e3;
                    }
                    return false;
                });
            }

            lastError = succeeded ? 0 : errLocal;
            return succeeded;
        }

        private static bool TrySetVcpWithRetry(IntPtr hPhys, byte code, uint val, out uint lastError, int attempts = 3)
        {
            lastError = 0;
            for (int attempt = 0; attempt < attempts; attempt++)
            {
                try
                {
                    if (Win32Native.SetVCPFeature(hPhys, code, val))
                    {
                        lastError = 0;
                        return true;
                    }
                    lastError = unchecked((uint)Marshal.GetLastWin32Error());
                }
                catch
                {
                    lastError = 0;
                }
                if (attempt + 1 < attempts) Thread.Sleep(attempt == 0 ? 80 : 140);
            }
            return false;
        }

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "OpenInputDesktop", SetLastError = true)]
        private static extern IntPtr OpenInputDesktopDdc(uint dwFlags, bool fInherit, uint dwDesiredAccess);

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SetThreadDesktop", SetLastError = true)]
        private static extern bool SetThreadDesktopDdc(IntPtr hDesktop);

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "CloseDesktop", SetLastError = true)]
        private static extern bool CloseDesktopDdc(IntPtr hDesktop);

        internal static bool IsValidPhysicalMonitorHandle(IntPtr hPhys) => hPhys != new IntPtr(-1);

        private static void ForEachActivePhysicalMonitor(Func<IntPtr, string, bool> visitor) =>
            ForEachActivePhysicalMonitor(visitor, out _);

        private static void ForEachActivePhysicalMonitor(Func<IntPtr, string, bool> visitor, out uint lastEnumError)
        {
            lastEnumError = 0;
            var hMonitors = Win32Native.GetActiveMonitorsPrimaryFirst();
            foreach (IntPtr hMon in hMonitors)
            {
                if (hMon == IntPtr.Zero) continue;
                uint count = 0;
                try
                {
                    if (!Win32Native.GetNumberOfPhysicalMonitorsFromHMONITOR(hMon, out count) || count == 0)
                    {
                        uint err = unchecked((uint)Marshal.GetLastWin32Error());
                        if (err != 0) lastEnumError = err;
                        continue;
                    }
                }
                catch
                {
                    continue;
                }

                var monitors = new Win32Native.PHYSICAL_MONITOR[count];
                bool got;
                try
                {
                    got = Win32Native.GetPhysicalMonitorsFromHMONITOR(hMon, count, monitors);
                    if (!got)
                    {
                        uint err = unchecked((uint)Marshal.GetLastWin32Error());
                        if (err != 0) lastEnumError = err;
                    }
                }
                catch
                {
                    got = false;
                }
                if (!got) continue;

                bool keepGoing = true;
                try
                {
                    for (int i = 0; i < monitors.Length; i++)
                    {
                        IntPtr hPhys = monitors[i].hPhysicalMonitor;
                        // CRITICAL: Windows dxva2.dll physical monitor handles are 0-based per-process indices!
                        // Handle 0 (IntPtr.Zero) IS a valid handle for the first physical monitor when
                        // GetPhysicalMonitorsFromHMONITOR succeeds; skipping IntPtr.Zero skips the primary display!
                        if (!IsValidPhysicalMonitorHandle(hPhys)) continue;
                        string desc = monitors[i].szPhysicalMonitorDescription ?? "";
                        if (!visitor(hPhys, desc))
                        {
                            keepGoing = false;
                            break;
                        }
                    }
                }
                finally
                {
                    try { Win32Native.DestroyPhysicalMonitors(count, monitors); } catch { }
                }

                if (!keepGoing) break;
            }
        }

        private static bool TryGetVcpWithRetry(IntPtr hPhys, byte code, out uint current, out uint max, out uint lastError, int attempts = 3)
        {
            current = 0;
            max = 0;
            lastError = 0;
            for (int attempt = 0; attempt < attempts; attempt++)
            {
                try
                {
                    if (Win32Native.GetVCPFeatureAndVCPFeatureReply(hPhys, code, out _, out current, out max))
                    {
                        lastError = 0;
                        return true;
                    }
                    lastError = unchecked((uint)Marshal.GetLastWin32Error());
                }
                catch { }
                if (attempt + 1 < attempts) Thread.Sleep(attempt == 0 ? 60 : 100);
            }
            return false;
        }

        internal static string DescribeDdcError(uint code) => code switch
        {
            0 => "",
            0xC0262580 => "I2C 设备不存在",
            0xC0262581 => "I2C 发送失败",
            0xC0262582 => "I2C 接收失败",
            0xC0262583 => "DDC 返回数据无效",
            0xC0262584 => "DDC 时序校验异常",
            0xC0262585 => "能力字符串无效",
            0xC026258A => "不支持此 VCP 指令",
            0xE0000062 => "显示器未响应音量指令",
            0x00000006 => "显示器句柄无效",
            0x00000005 => "访问被拒绝",
            _ => $"0x{code:X8}"
        };

        private static void AppendDdcLog(string message)
        {
            try
            {
                string path = Path.Combine(AppPaths.LocalDataDir, "ddc.log");
                lock (LogLock)
                {
                    Directory.CreateDirectory(AppPaths.LocalDataDir);
                    if (File.Exists(path) && new FileInfo(path).Length > 64 * 1024)
                    {
                        var lines = File.ReadAllLines(path);
                        File.WriteAllLines(path, lines.Skip(Math.Max(0, lines.Length - 200)));
                    }
                    File.AppendAllText(path, $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff}] {message}{Environment.NewLine}");
                }
            }
            catch { }
        }

    }
}
