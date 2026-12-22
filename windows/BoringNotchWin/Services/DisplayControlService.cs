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
    public sealed partial class DisplayControlService : IDisposable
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
