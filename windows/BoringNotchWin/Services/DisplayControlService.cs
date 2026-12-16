using System;
using System.Collections.Concurrent;
using System.Linq;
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

        private const byte VcpBrightness = 0x10;
        private const byte VcpContrast = 0x12;
        public event Action<bool>? InputResult;
        private const byte VcpInputSource = 0x60;
        private const byte VcpAudioVolume = 0x62;

        private readonly object _stateLock = new();
        private readonly object _ddcLock = new();
        private readonly ConcurrentDictionary<byte, uint> _pendingWrites = new();
        private readonly AutoResetEvent _writeSignal = new(false);
        private readonly Thread _writerThread;
        private volatile bool _disposed;

        private DisplayState _state = new();
        private readonly bool _isKvmAgentProcess;

        public event Action<DisplayState>? StateChanged;
        private bool _canWriteBrightnessDdc;
        private bool _hasConfirmedDdc;
        private int _preferredMonitorIndex;
        private int _softBrightnessPercent = 100;
        private uint _brightnessMax = 100;
        private uint _contrastMax = 100;
        private uint _volumeMax = 100;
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
                    await RefreshAsync().ConfigureAwait(false);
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

        public Task<DisplayState> RefreshAsync()
        {
            return Task.Run(() =>
            {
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

                lock (_ddcLock)
                {
                    // Probe up to 2 passes (handles transient I2C stall right after sleep/wake or Mac->Win input switch)
                    for (int pass = 0; pass < 2 && !supportsDdc; pass++)
                    {
                        if (pass > 0) Thread.Sleep(180);

                        int candidateIdx = 0;
                        ForEachActivePhysicalMonitor((hPhys, _desc) =>
                        {
                            int myIdx = candidateIdx++;

                            // Probe ALL VCP codes independently so Windows HDR blocking 0x10 (Brightness)
                            // NEVER skips 0x60 (Input Source) or 0x12 (Contrast)!
                            bool bOk = TryGetVcpWithRetry(hPhys, VcpBrightness, out uint curB, out uint maxB, attempts: 3) && maxB > 0;
                            bool iOk = TryGetVcpWithRetry(hPhys, VcpInputSource, out uint curIn, out uint _, attempts: 3);
                            bool cOk = TryGetVcpWithRetry(hPhys, VcpContrast, out uint curC, out uint maxC, attempts: 2) && maxC > 0;
                            bool vOk = TryGetVcpWithRetry(hPhys, VcpAudioVolume, out uint curVol, out uint maxVol, attempts: 2) && maxVol > 0;

                            if (bOk || iOk || cOk || vOk)
                            {
                                supportsDdc = true;
                                _preferredMonitorIndex = myIdx;

                                if (bOk)
                                {
                                    gotBrightness = true;
                                    _brightnessMax = maxB;
                                    brightness = (int)Math.Clamp(Math.Round(curB * 100.0 / maxB), 0, 100);
                                }
                                if (cOk)
                                {
                                    gotContrast = true;
                                    _contrastMax = maxC;
                                    contrast = (int)Math.Clamp(Math.Round(curC * 100.0 / maxC), 0, 100);
                                }
                                if (iOk)
                                {
                                    gotInput = true;
                                    inputSource = (int)(curIn & 0xFF);
                                }
                                if (vOk)
                                {
                                    gotVolume = true;
                                    _volumeMax = maxVol;
                                    monitorVolume = (int)Math.Clamp(Math.Round(curVol * 100.0 / maxVol), 0, 100);
                                }
                                return false; // Found working DDC monitor
                            }
                            return true; // Continue to next physical monitor
                        });
                    }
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
                        if (gotVolume) _state.MonitorVolume = monitorVolume;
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
            lock (_stateLock)
            {
                if (!_state.SupportsDdc && !_state.SupportsDdcVolume) return;
                _state.MonitorVolume = clamped;
            }
            uint raw = (uint)Math.Clamp(Math.Round(clamped * _volumeMax / 100.0), 0, _volumeMax);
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
                        lock (_ddcLock)
                        {
                            bool written = WriteVcpWithFallback(code, val);
                            if(code==VcpInputSource)InputResult?.Invoke(written);
                            if (written && code == VcpInputSource)
                            {
                                lock (_stateLock)
                                {
                                    _hasConfirmedDdc = true;
                                    _state.SupportsDdc = true;
                                }
                            }
                        }
                    }
                }
            }
        }

        private bool WriteVcpWithFallback(byte code, uint val)
        {
            bool succeeded = false;
            int preferredIdx = _preferredMonitorIndex;

            // Pass 1: try preferred confirmed DDC monitor first if known
            if (_hasConfirmedDdc && preferredIdx >= 0)
            {
                int idx = 0;
                ForEachActivePhysicalMonitor((hPhys, _desc) =>
                {
                    if (idx++ != preferredIdx) return true;
                    succeeded = TrySetVcpWithRetry(hPhys, code, val, attempts: 3);
                    return false;
                });
                if (succeeded) return true;
            }

            // Pass 2: iterate all active physical monitors (primary first, then secondary) until one accepts VCP
            int scanIdx = 0;
            ForEachActivePhysicalMonitor((hPhys, _desc) =>
            {
                int myIdx = scanIdx++;
                if (TrySetVcpWithRetry(hPhys, code, val, attempts: 3))
                {
                    succeeded = true;
                    _preferredMonitorIndex = myIdx;
                    return false;
                }
                return true;
            });

            return succeeded;
        }

        private static bool TrySetVcpWithRetry(IntPtr hPhys, byte code, uint val, int attempts = 3)
        {
            for (int attempt = 0; attempt < attempts; attempt++)
            {
                try
                {
                    if (Win32Native.SetVCPFeature(hPhys, code, val))
                        return true;
                }
                catch { }
                if (attempt + 1 < attempts) Thread.Sleep(45);
            }
            return false;
        }

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "OpenInputDesktop", SetLastError = true)]
        private static extern IntPtr OpenInputDesktopDdc(uint dwFlags, bool fInherit, uint dwDesiredAccess);

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SetThreadDesktop", SetLastError = true)]
        private static extern bool SetThreadDesktopDdc(IntPtr hDesktop);

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "CloseDesktop", SetLastError = true)]
        private static extern bool CloseDesktopDdc(IntPtr hDesktop);

        private static void ForEachActivePhysicalMonitor(Func<IntPtr, string, bool> visitor)
        {
            var hMonitors = Win32Native.GetActiveMonitorsPrimaryFirst();
            foreach (IntPtr hMon in hMonitors)
            {
                if (hMon == IntPtr.Zero) continue;
                uint count = 0;
                try
                {
                    if (!Win32Native.GetNumberOfPhysicalMonitorsFromHMONITOR(hMon, out count) || count == 0)
                        continue;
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
                        if (hPhys == IntPtr.Zero) continue;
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

        private static bool TryGetVcpWithRetry(IntPtr hPhys, byte code, out uint current, out uint max, int attempts = 3)
        {
            current = 0;
            max = 0;
            for (int attempt = 0; attempt < attempts; attempt++)
            {
                try
                {
                    if (Win32Native.GetVCPFeatureAndVCPFeatureReply(hPhys, code, out _, out current, out max))
                        return true;
                }
                catch { }
                if (attempt + 1 < attempts) Thread.Sleep(40);
            }
            return false;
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
