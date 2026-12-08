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
        private const byte VcpInputSource = 0x60;
        private const byte VcpAudioVolume = 0x62;

        private readonly object _stateLock = new();
        private readonly object _ddcLock = new();
        private readonly ConcurrentDictionary<byte, uint> _pendingWrites = new();
        private readonly AutoResetEvent _writeSignal = new(false);
        private readonly Thread _writerThread;
        private volatile bool _disposed;

        private DisplayState _state = new();
        private int _softBrightnessPercent = 100;
        private uint _brightnessMax = 100;
        private uint _contrastMax = 100;
        private uint _volumeMax = 100;
        private NightOverlayWindow? _nightOverlay;

        private DisplayControlService()
        {
            _writerThread = new Thread(DdcWriterLoop)
            {
                IsBackground = true,
                Name = "BoringNotch.DdcWriter"
            };
            _writerThread.Start();
        }

        public DisplayState GetStateSnapshot()
        {
            lock (_stateLock)
            {
                return new DisplayState
                {
                    DisplayName = _state.DisplayName,
                    SupportsDdc = _state.SupportsDdc,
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
                int brightness = _softBrightnessPercent;
                int contrast = 50;
                int inputSource = 0x0F;
                int monitorVolume = 100;

                lock (_ddcLock)
                {
                    WithPrimaryPhysicalMonitor(hPhys =>
                    {
                        if (TryGetVcp(hPhys, VcpBrightness, out uint curB, out uint maxB) && maxB > 0)
                        {
                            supportsDdc = true;
                            _brightnessMax = maxB;
                            brightness = (int)Math.Clamp(Math.Round(curB * 100.0 / maxB), 0, 100);
                        }
                        if (supportsDdc && TryGetVcp(hPhys, VcpContrast, out uint curC, out uint maxC) && maxC > 0)
                        {
                            _contrastMax = maxC;
                            contrast = (int)Math.Clamp(Math.Round(curC * 100.0 / maxC), 0, 100);
                        }
                        if (supportsDdc && TryGetVcp(hPhys, VcpInputSource, out uint curIn, out _))
                        {
                            inputSource = (int)(curIn & 0xFF);
                        }
                        if (supportsDdc && TryGetVcp(hPhys, VcpAudioVolume, out uint curVol, out uint maxVol) && maxVol > 0)
                        {
                            _volumeMax = maxVol;
                            monitorVolume = (int)Math.Clamp(Math.Round(curVol * 100.0 / maxVol), 0, 100);
                        }
                    });
                }

                lock (_stateLock)
                {
                    _state.DisplayName = displayName;
                    _state.SupportsDdc = supportsDdc;
                    if (supportsDdc)
                    {
                        _state.Brightness = brightness;
                        _state.Contrast = contrast;
                        _state.InputSource = inputSource;
                        _state.MonitorVolume = monitorVolume;
                    }
                    else
                    {
                        _state.Brightness = _softBrightnessPercent;
                    }
                }

                return GetStateSnapshot();
            });
        }

        public void SetBrightness(int percent)
        {
            int clamped = Math.Clamp(percent, 0, 100);
            bool useDdc;
            lock (_stateLock)
            {
                _state.Brightness = clamped;
                useDdc = _state.SupportsDdc;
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
                if (!_state.SupportsDdc) return;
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
                supportsDdc = _state.SupportsDdc;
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

                // In --kvm-agent Lock Screen mode, attach thread to active input desktop so MonitorFromPoint succeeds on Winlogon
                IntPtr hInputDesk = OpenInputDesktopDdc(0, false, 0x000F01FF);
                if (hInputDesk != IntPtr.Zero)
                {
                    SetThreadDesktopDdc(hInputDesk);
                    CloseDesktopDdc(hInputDesk);
                }

                foreach (byte code in _pendingWrites.Keys.ToArray())
                {
                    if (_disposed) break;
                    if (_pendingWrites.TryRemove(code, out uint val))
                    {
                        lock (_ddcLock)
                        {
                            WithPrimaryPhysicalMonitor(hPhys =>
                            {
                                for (int attempt = 0; attempt < 3; attempt++)
                                {
                                    if (Win32Native.SetVCPFeature(hPhys, code, val))
                                        break;
                                    Thread.Sleep(45);
                                }
                            });
                        }
                    }
                }
            }
        }

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "OpenInputDesktop", SetLastError = true)]
        private static extern IntPtr OpenInputDesktopDdc(uint dwFlags, bool fInherit, uint dwDesiredAccess);

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "SetThreadDesktop", SetLastError = true)]
        private static extern bool SetThreadDesktopDdc(IntPtr hDesktop);

        [System.Runtime.InteropServices.DllImport("user32.dll", EntryPoint = "CloseDesktop", SetLastError = true)]
        private static extern bool CloseDesktopDdc(IntPtr hDesktop);

        private static void WithPrimaryPhysicalMonitor(Action<IntPtr> action)
        {
            IntPtr hMon = Win32Native.MonitorFromPoint(
                new Win32Native.POINT { X = 0, Y = 0 },
                Win32Native.MONITOR_DEFAULTTOPRIMARY);
            if (hMon == IntPtr.Zero) return;

            if (!Win32Native.GetNumberOfPhysicalMonitorsFromHMONITOR(hMon, out uint count) || count == 0)
                return;

            var monitors = new Win32Native.PHYSICAL_MONITOR[count];
            if (!Win32Native.GetPhysicalMonitorsFromHMONITOR(hMon, count, monitors))
                return;

            try
            {
                if (monitors[0].hPhysicalMonitor != IntPtr.Zero)
                {
                    action(monitors[0].hPhysicalMonitor);
                }
            }
            finally
            {
                Win32Native.DestroyPhysicalMonitors(count, monitors);
            }
        }

        private static bool TryGetVcp(IntPtr hPhys, byte code, out uint current, out uint max)
        {
            current = 0;
            max = 0;
            try
            {
                return Win32Native.GetVCPFeatureAndVCPFeatureReply(hPhys, code, out _, out current, out max);
            }
            catch
            {
                return false;
            }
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
