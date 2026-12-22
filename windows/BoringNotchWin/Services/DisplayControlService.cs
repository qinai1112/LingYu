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
    /// <summary>
    /// External Display DDC/CI (dxva2.dll) + HDR-safe Night Eye-Care / Software Dimming + Keep-Awake.
    /// Runs DDC I2C commands on a dedicated background worker so UI sliders stay silky smooth.
    /// </summary>
    public sealed class DisplayControlService : IDisposable
    {
        public static DisplayControlService Shared { get; } = new DisplayControlService();

        internal const byte VcpCodeInputSource = 0x60;
        internal const byte VcpCodeAudioVolume = 0x62;

        private const byte VcpBrightness = 0x10;
        private const byte VcpContrast = 0x12;
        public event Action<bool>? InputResult;
        public event Action<byte, bool, uint>? VcpWriteCompleted;
        private const byte VcpInputSource = VcpCodeInputSource;
        private const byte VcpAudioVolume = VcpCodeAudioVolume;

        private readonly object _stateLock = new();
        private readonly object _ddcLock = new();
        private static readonly object LogLock = new();
        private readonly ConcurrentDictionary<byte, uint> _pendingWrites = new();
        private readonly AutoResetEvent _writeSignal = new(false);
        private readonly Thread _writerThread;
        private volatile bool _disposed;

        private DisplayState _state = new();
        private readonly bool _isKvmAgentProcess;

        public event Action<DisplayState>? StateChanged;
        public uint LastDdcErrorCode { get; private set; }
        public string LastDdcErrorHint { get; private set; } = "";
        public bool InputWriteKnownFailing { get; private set; }

        private bool _canWriteBrightnessDdc;
        private bool _hasConfirmedDdc;
        private int _preferredMonitorIndex;
        private int _softBrightnessPercent = 100;
        private uint _brightnessMax = 100;
        private uint _contrastMax = 100;
        private uint _volumeMax = 100;
        private int _lastObservedHardwareVolume = -1;
        private int _pendingVolumeVerifyTarget = -1;
        private int _pendingVolumeVerifyBefore = -1;
        private uint _pendingVolumeVerifyRaw;
        private bool _volumeWriteVerified;
        private NightOverlayWindow? _nightOverlay;

        private DisplayControlService()
        {
            try
            {
                _isKvmAgentProcess = Environment.GetCommandLineArgs()
                    .Any(a => string.Equals(a, "--kvm-agent", StringComparison.OrdinalIgnoreCase));
            }
            catch
            {
                _isKvmAgentProcess = false;
            }

            _writerThread = new Thread(DdcWriterLoop)
            {
                IsBackground = true,
                Name = "BoringNotch.DdcWriter"
            };
            _writerThread.Start();
        }

        public void RefreshInBackground(int delayMs = 0)
        {
            _ = Task.Run(async () =>
            {
                try
                {
                    if (delayMs > 0) await Task.Delay(delayMs).ConfigureAwait(false);
                    if (_disposed) return;
                    var first = await RefreshAsync().ConfigureAwait(false);
                    // Handle DP link training / monitor wake settle right after Mac->Win switch or sleep
                    if (!first.SupportsDdc && !_disposed)
                    {
                        await Task.Delay(2200).ConfigureAwait(false);
                        if (_disposed) return;
                        await RefreshAsync().ConfigureAwait(false);
                    }
                }
                catch { }
            });
        }

        public DisplayState GetStateSnapshot()
        {
            lock (_stateLock)
            {
                return new DisplayState
                {
                    DisplayName = _state.DisplayName,
                    SupportsDdc = _state.SupportsDdc,
                    SupportsDdcVolume = _state.SupportsDdcVolume,
                    Brightness = _state.Brightness,
                    Contrast = _state.Contrast,
                    InputSource = _state.InputSource,
                    MonitorVolume = _state.MonitorVolume,
                    NightModeEnabled = _state.NightModeEnabled,
                    NightPreset = _state.NightPreset,
                    KeepAwakeEnabled = _state.KeepAwakeEnabled
                };
            }
        }

        public void RepositionNightOverlayIfVisible()
        {
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                try
                {
                    if (_nightOverlay != null && _nightOverlay.IsVisible)
                    {
                        _nightOverlay.Left = SystemParameters.VirtualScreenLeft;
                        _nightOverlay.Top = SystemParameters.VirtualScreenTop;
                        _nightOverlay.Width = SystemParameters.VirtualScreenWidth;
                        _nightOverlay.Height = SystemParameters.VirtualScreenHeight;
                    }
                }
                catch { }
            });
        }

        public Task<DisplayState> RefreshAsync() => RefreshAsync(resetWriteFailures: false);

        public Task<DisplayState> RefreshAsync(bool resetWriteFailures)
        {
            return Task.Run(() =>
            {
                if (resetWriteFailures)
                {
                    InputWriteKnownFailing = false;
                    LastDdcErrorCode = 0;
                    LastDdcErrorHint = "";
                    lock (_stateLock)
                    {
                        _volumeWriteVerified = false;
                        _pendingVolumeVerifyTarget = -1;
                    }
                }

                var names = Win32Native.GetActiveMonitorFriendlyNames();
                string displayName = names.FirstOrDefault() ?? "主显示器";

                bool supportsDdc = false;
                bool gotBrightness = false;
                bool gotContrast = false;
                bool gotInput = false;
                bool gotVolume = false;
                int brightness = _softBrightnessPercent;
                int contrast = 50;
                int inputSource = 0x0F;
                int monitorVolume = 100;
                uint bestBrightnessMax = _brightnessMax;
                uint bestContrastMax = _contrastMax;
                uint bestVolumeMax = _volumeMax;
                int bestIdx = _preferredMonitorIndex;
                int bestScore = 0;
                string bestDesc = "";
                IntPtr bestHandle = new IntPtr(-1);
                int seenMonitors = 0;
                uint probeErr = 0;
                uint enumErr = 0;
                bool wasConfirmedBefore = _hasConfirmedDdc;

                lock (_ddcLock)
                {
                    // Probe up to 2 passes (handles transient I2C stall right after sleep/wake or Mac->Win input switch)
                    for (int pass = 0; pass < 2 && bestScore == 0; pass++)
                    {
                        if (pass > 0) Thread.Sleep(220);

                        int candidateIdx = 0;
                        ForEachActivePhysicalMonitor((hPhys, desc) =>
                        {
                            int myIdx = candidateIdx++;
                            seenMonitors = candidateIdx;

                            // Probe 0x60 (Input Source) & 0x62 (Monitor Volume) FIRST so Windows HDR / OSD presets
                            // blocking 0x10 (Brightness) never stall or poison I2C before signal & volume detection.
                            bool iOk = TryGetVcpWithRetry(hPhys, VcpInputSource, out uint curIn, out uint _, out uint iErr, attempts: 3);
                            Thread.Sleep(45);
                            bool vRawOk = TryGetVcpWithRetry(hPhys, VcpAudioVolume, out uint curVol, out uint maxVol, out uint vErr, attempts: 2);
                            bool vOk = vRawOk && (maxVol > 0 || curVol <= 100);
                            uint effVolMax = maxVol > 0 ? maxVol : 100u;
                            Thread.Sleep(45);
                            bool bRawOk = TryGetVcpWithRetry(hPhys, VcpBrightness, out uint curB, out uint maxB, out uint bErr, attempts: 2);
                            bool bOk = bRawOk && (maxB > 0 || curB <= 100);
                            uint effBMax = maxB > 0 ? maxB : 100u;
                            Thread.Sleep(45);
                            bool cRawOk = TryGetVcpWithRetry(hPhys, VcpContrast, out uint curC, out uint maxC, out uint cErr, attempts: 2);
                            bool cOk = cRawOk && (maxC > 0 || curC <= 100);
                            uint effCMax = maxC > 0 ? maxC : 100u;

                            int score = (iOk ? 4 : 0) + (vOk ? 4 : 0) + (bOk ? 2 : 0) + (cOk ? 1 : 0);
                            if (score > bestScore)
                            {
                                bestScore = score;
                                supportsDdc = true;
                                bestIdx = myIdx;
                                bestDesc = desc;
                                bestHandle = hPhys;
                                gotInput = iOk;
                                gotVolume = vOk;
                                gotBrightness = bOk;
                                gotContrast = cOk;

                                if (iOk) inputSource = (int)(curIn & 0xFF);
                                if (vOk)
                                {
                                    bestVolumeMax = effVolMax;
                                    monitorVolume = (int)Math.Clamp(Math.Round(curVol * 100.0 / effVolMax), 0, 100);
                                }
                                if (bOk)
                                {
                                    bestBrightnessMax = effBMax;
                                    brightness = (int)Math.Clamp(Math.Round(curB * 100.0 / effBMax), 0, 100);
                                }
                                if (cOk)
                                {
                                    bestContrastMax = effCMax;
                                    contrast = (int)Math.Clamp(Math.Round(curC * 100.0 / effCMax), 0, 100);
                                }

                                // Fast-stop once we have full input + volume + brightness on this display
                                if (iOk && vOk && bOk) return false;
                            }
                            else if (score == 0)
                            {
                                probeErr = iErr != 0 ? iErr : (vErr != 0 ? vErr : (bErr != 0 ? bErr : cErr));
                            }
                            return true; // Continue inspecting remaining monitors for a better DDC match
                        }, out enumErr);
                    }
                }

                if (supportsDdc)
                {
                    _preferredMonitorIndex = bestIdx;
                    _brightnessMax = bestBrightnessMax;
                    _contrastMax = bestContrastMax;
                    _volumeMax = bestVolumeMax;
                }

                if (!supportsDdc)
                {
                    uint effectiveErr = probeErr != 0 ? probeErr : enumErr;
                    LastDdcErrorCode = effectiveErr;
                    LastDdcErrorHint = DescribeDdcError(effectiveErr);
                    AppendDdcLog($"probe failed display='{displayName}' monitors={seenMonitors} err=0x{effectiveErr:X8} (probe=0x{probeErr:X8}, enum=0x{enumErr:X8}, {LastDdcErrorHint})");
                }
                else if (resetWriteFailures || !wasConfirmedBefore)
                {
                    AppendDdcLog($"probe ok display='{displayName}' desc='{bestDesc}' idx={bestIdx} hPhys=0x{bestHandle.ToInt64():X} b={gotBrightness} i={gotInput}(0x{inputSource:X2}) c={gotContrast} v={gotVolume}({monitorVolume}%)");
                }

                lock (_stateLock)
                {
                    _state.DisplayName = displayName;
                    _state.SupportsDdc = supportsDdc;
                    _state.SupportsDdcVolume = supportsDdc && gotVolume;
                    if (supportsDdc)
                    {
                        _hasConfirmedDdc = true;
                        _canWriteBrightnessDdc = gotBrightness;
                        if (gotBrightness)
                            _state.Brightness = brightness;
                        else
                            _state.Brightness = _softBrightnessPercent;
                        if (gotContrast) _state.Contrast = contrast;
                        if (gotInput) _state.InputSource = inputSource;
                        if (gotVolume)
                        {
                            _state.MonitorVolume = monitorVolume;
                            _lastObservedHardwareVolume = monitorVolume;
                        }
                    }
                    else
                    {
                        _canWriteBrightnessDdc = false;
                        _state.Brightness = _softBrightnessPercent;
                    }
                }

                var snapshot = GetStateSnapshot();
                try { StateChanged?.Invoke(snapshot); } catch { }
                return snapshot;
            });
        }

        public void SetBrightness(int percent)
        {
            int clamped = Math.Clamp(percent, 0, 100);
            bool useDdc;
            lock (_stateLock)
            {
                _state.Brightness = clamped;
                useDdc = _state.SupportsDdc && _canWriteBrightnessDdc;
            }

            if (useDdc)
            {
                uint raw = (uint)Math.Clamp(Math.Round(clamped * _brightnessMax / 100.0), 0, _brightnessMax);
                EnqueueDdcWrite(VcpBrightness, raw);
            }
            else
            {
                _softBrightnessPercent = Math.Clamp(clamped, 15, 100);
                UpdateOverlayOnUiThread();
            }
        }

        public void SetContrast(int percent)
        {
            int clamped = Math.Clamp(percent, 0, 100);
            lock (_stateLock)
            {
                if (!_state.SupportsDdc) return;
                _state.Contrast = clamped;
            }
            uint raw = (uint)Math.Clamp(Math.Round(clamped * _contrastMax / 100.0), 0, _contrastMax);
            EnqueueDdcWrite(VcpContrast, raw);
        }

        public void SetInputSource(int vcpInputCode)
        {
            if (vcpInputCode <= 0) return;
            lock (_stateLock)
            {
                _state.InputSource = vcpInputCode;
            }
            // Always enqueue DDC write even if MediaDeck hasn't polled SupportsDdc yet
            // (required for KVM header/settings release & Lock-Screen active-port switch-back!)
            EnqueueDdcWrite(VcpInputSource, (uint)vcpInputCode);
        }

        public void SetMonitorVolume(int percent)
        {
            int clamped = Math.Clamp(percent, 0, 100);
            uint raw;
            bool shouldEnqueue;
            lock (_stateLock)
            {
                shouldEnqueue = _state.SupportsDdcVolume;
                if (shouldEnqueue)
                {
                    int before = _lastObservedHardwareVolume >= 0 ? _lastObservedHardwareVolume : _state.MonitorVolume;
                    _state.MonitorVolume = clamped;
                    raw = (uint)Math.Clamp(Math.Round(clamped * _volumeMax / 100.0), 0, _volumeMax);
                    if (!_volumeWriteVerified && Math.Abs(clamped - before) >= 15)
                    {
                        _pendingVolumeVerifyTarget = clamped;
                        _pendingVolumeVerifyBefore = before;
                        _pendingVolumeVerifyRaw = raw;
                    }
                }
                else
                {
                    raw = 0;
                }
            }
            if (!shouldEnqueue)
            {
                try { VcpWriteCompleted?.Invoke(VcpAudioVolume, false, 0xC026258A); } catch { }
                return;
            }
            EnqueueDdcWrite(VcpAudioVolume, raw);
        }

        public DisplayState ToggleNightMode()
        {
            lock (_stateLock)
            {
                _state.NightModeEnabled = !_state.NightModeEnabled;
            }
            UpdateOverlayOnUiThread();
            return GetStateSnapshot();
        }

        public DisplayState CycleNightPreset()
        {
            lock (_stateLock)
            {
                _state.NightModeEnabled = true;
                _state.NightPreset = _state.NightPreset switch
                {
                    NightPreset.WarmEyeCare => NightPreset.LateNightDim,
                    NightPreset.LateNightDim => NightPreset.PureUltraDim,
                    _ => NightPreset.WarmEyeCare
                };
            }
            UpdateOverlayOnUiThread();
            return GetStateSnapshot();
        }

        public DisplayState ToggleKeepAwake()
        {
            bool next;
            lock (_stateLock)
            {
                _state.KeepAwakeEnabled = !_state.KeepAwakeEnabled;
                next = _state.KeepAwakeEnabled;
            }

            ApplyKeepAwake(next);
            return GetStateSnapshot();
        }

        private static void ApplyKeepAwake(bool enable)
        {
            if (enable)
            {
                Win32Native.SetThreadExecutionState(
                    Win32Native.ES_CONTINUOUS | Win32Native.ES_DISPLAY_REQUIRED | Win32Native.ES_SYSTEM_REQUIRED);
            }
            else
            {
                Win32Native.SetThreadExecutionState(Win32Native.ES_CONTINUOUS);
            }
        }

        private void UpdateOverlayOnUiThread()
        {
            var app = Application.Current;
            if (app == null) return;

            app.Dispatcher.BeginInvoke(() =>
            {
                Color tint = ComputeOverlayColor();
                if (tint.A == 0)
                {
                    _nightOverlay?.ApplyTint(Color.FromArgb(0, 0, 0, 0));
                    return;
                }

                _nightOverlay ??= new NightOverlayWindow();
                _nightOverlay.ApplyTint(tint);
            });
        }

        private Color ComputeOverlayColor()
        {
            bool nightOn;
            NightPreset preset;
            bool supportsDdc;
            int softBright;

            lock (_stateLock)
            {
                nightOn = _state.NightModeEnabled;
                preset = _state.NightPreset;
                supportsDdc = _state.SupportsDdc && _canWriteBrightnessDdc;
                softBright = _softBrightnessPercent;
            }

            double extraDimAlpha = (!supportsDdc && softBright < 100)
                ? Math.Clamp((100 - softBright) / 100.0 * 0.72, 0.0, 0.72)
                : 0.0;

            if (!nightOn)
            {
                if (extraDimAlpha <= 0.01) return Color.FromArgb(0, 0, 0, 0);
                return Color.FromArgb((byte)Math.Round(extraDimAlpha * 255), 0, 0, 0);
            }

            return preset switch
            {
                NightPreset.WarmEyeCare => BlendTint(Color.FromArgb(62, 255, 148, 42), extraDimAlpha),
                NightPreset.LateNightDim => BlendTint(Color.FromArgb(118, 38, 18, 4), extraDimAlpha),
                NightPreset.PureUltraDim => BlendTint(Color.FromArgb(132, 0, 0, 0), extraDimAlpha),
                _ => Color.FromArgb(62, 255, 148, 42)
            };
        }

        private static Color BlendTint(Color baseTint, double extraDim)
        {
            double a = Math.Clamp(baseTint.A / 255.0 + extraDim * 0.5, 0.0, 0.82);
            return Color.FromArgb((byte)Math.Round(a * 255), baseTint.R, baseTint.G, baseTint.B);
        }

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

        public void CleanupOnExit()
        {
            ApplyKeepAwake(false);
            try
            {
                _nightOverlay?.Close();
                _nightOverlay = null;
            }
            catch { }
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;
            _writeSignal.Set();
            CleanupOnExit();
            _writeSignal.Dispose();
        }
    }
}
