using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Media;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Native Windows WASAPI Audio Engine (zero virtual drivers, zero latency, zero game hooks):
    /// - Lists active playback endpoints and switches default endpoint via IPolicyConfig.
    /// - Automatic HDMI/DP Monitor DDC/CI VCP 0x62 volume bridge (1:1 macOS):
    ///   when outputting to a DDC-capable HDMI/DP monitor, keeps Windows WASAPI endpoint at 100%
    ///   (eliminating double attenuation) and controls the monitor's hardware volume directly.
    /// - Enumerates per-app audio sessions via IAudioSessionManager2 and guards user-adjusted
    ///   app volumes via on-demand IAudioSessionNotification + IAudioSessionEvents so apps/games
    ///   that recreate sessions on track switch (e.g. Sky / browsers) never snap back to 100%.
    /// </summary>
    public sealed class AudioControlService : IDisposable
    {
        private static readonly Guid LingyuAudioEventContext = new Guid("6E8A2F4B-9C1D-4D73-A82E-51C0F3B94E11");

        private static readonly PROPERTYKEY PkeyDeviceFriendlyName = new PROPERTYKEY
        {
            fmtid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"),
            pid = 14
        };

        public static AudioControlService Shared { get; } = new AudioControlService();

        private sealed class AppVolumeOverride
        {
            public int Percent;
            public bool IsMuted;
            public long LastEnforcedTick;
        }

        private readonly ConcurrentDictionary<string, ImageSource?> _iconCache = new();
        private readonly ConcurrentDictionary<string, AppVolumeOverride> _appOverrides = new(StringComparer.OrdinalIgnoreCase);

        // Anchor HDMI/DP WASAPI endpoint at 96% (-0.6 dB, inaudible vs 100%) when DDC bridge is active,
        // so BOTH Volume Up (96->98%) and Volume Down (96->94%) hardware/HID keys produce an instant
        // IAudioEndpointVolumeCallback delta with zero keyboard hooks (100% anti-cheat safe).
        private const float DdcAnchorScalar = 0.96f;

        private readonly object _bridgeLock = new();
        private readonly object _guardLock = new();

        private volatile bool _started;
        private volatile bool _disposed;
        private volatile bool _usingDdcBridge;
        private volatile bool _ddcVolumeDisabledForSession;
        private volatile bool _canToggleDdcBridge;
        private string _lastDefaultEndpointId = "";
        private int _lastMasterRequestedPercent = 100;
        private bool _ddcMuted;
        private int _preMuteDdcVolume = 20;
        private float _lastObservedEndpointScalar = DdcAnchorScalar;
        private long _lastEndpointMuteToggleTick;
        private static readonly object AudioLogLock = new();

        // Long-lived COM references for default-device notifications, DDC endpoint volume bridge, & per-app guard
        private IMMDeviceEnumerator? _notifyEnumerator;
        private EndpointNotificationClient? _endpointClient;

        private IMMDevice? _bridgeEndpointDevice;
        private IAudioEndpointVolume? _bridgeEndpointVolume;
        private EndpointVolumeCallback? _bridgeVolumeCallback;

        private IMMDevice? _guardDevice;
        private IAudioSessionManager2? _guardSessionMgr;
        private SessionCreatedNotification? _sessionCreatedHandler;
        private readonly List<(IAudioSessionControl Control, SessionEventsHandler Handler)> _watchedSessions = new();
        private long _reapplyVersion;

        public bool IsUsingDdcBridge => _usingDdcBridge;
        public bool CanToggleDdcBridge => _canToggleDdcBridge;

        public event Action<bool>? DdcBridgeStateChanged;
        public event Action<int, bool>? DdcVolumeChanged;
        public event Action<int, bool>? DdcHardwareKeyAdjusted;
        public event Action<string>? StatusToast;

        private AudioControlService() { }

        public void Start()
        {
            if (_disposed || _started) return;
            _started = true;

            DisplayControlService.Shared.StateChanged += OnDisplayStateChanged;
            DisplayControlService.Shared.VcpWriteCompleted += OnDisplayVcpWriteCompleted;

            _ = Task.Run(() =>
            {
                RegisterDefaultDeviceWatcher();
                EvaluateDdcBridgeMode();
            });
        }

        public void ResetDdcVolumeFallback()
        {
            lock (_bridgeLock)
            {
                _ddcVolumeDisabledForSession = false;
            }
            _ = Task.Run(EvaluateDdcBridgeMode);
        }

        public void CycleVolumeBridgeMode()
        {
            var settings = SettingsService.Shared.Current;
            string nextMode = _usingDdcBridge ? "system" : "ddc";
            settings.AudioVolumeMode = nextMode;
            SettingsService.Shared.Save();

            lock (_bridgeLock)
            {
                _ddcVolumeDisabledForSession = nextMode == "system";
            }

            if (nextMode == "system")
            {
                int restorePct = Math.Clamp(_lastMasterRequestedPercent, 0, 100);
                UpdateBridgeFlag(false);
                ApplyEndpointMasterVolume(restorePct);
                try { StatusToast?.Invoke("已切换为 Windows 系统音量控制"); } catch { }
            }
            else
            {
                EvaluateDdcBridgeMode();
                if (_usingDdcBridge)
                {
                    try { StatusToast?.Invoke("已切换为显示器 DDC 硬件音量"); } catch { }
                }
                else
                {
                    try { StatusToast?.Invoke("当前输出设备不支持 DDC 音量，继续使用系统音量"); } catch { }
                }
            }
        }

        private void OnDisplayVcpWriteCompleted(byte vcpCode, bool ok, uint win32Error)
        {
            if (_disposed || vcpCode != DisplayControlService.VcpCodeAudioVolume) return;
            if (ok) return;

            bool shouldFallback;
            int applyPct;
            lock (_bridgeLock)
            {
                shouldFallback = _usingDdcBridge && !_ddcVolumeDisabledForSession;
                _ddcVolumeDisabledForSession = true;
                applyPct = Math.Clamp(_lastMasterRequestedPercent, 0, 100);
            }
            if (!shouldFallback) return;

            // Release DDC anchor immediately and apply user's requested volume directly on Windows WASAPI!
            UpdateBridgeFlag(false);
            ApplyEndpointMasterVolume(applyPct);
            string hint = DisplayControlService.DescribeDdcError(win32Error);
            string suffix = string.IsNullOrEmpty(hint) ? "" : $"（{hint}）";
            AppendAudioLog($"DDC volume failed err=0x{win32Error:X8} ({hint}); auto-fallback to WASAPI {applyPct}%");
            try { DdcVolumeChanged?.Invoke(applyPct, applyPct == 0); } catch { }
            try { StatusToast?.Invoke($"显示器 DDC 音量无响应{suffix}，已自动切回系统音量"); } catch { }
        }

        private bool ShouldEnableDdcBridge(string defaultId, string defaultFriendly, DisplayState displaySnap, out bool canToggle)
        {
            bool defaultIsMonitor = IsMonitorOrHdmiName(defaultFriendly, displaySnap.DisplayName);
            canToggle = defaultIsMonitor && displaySnap.SupportsDdcVolume;

            lock (_bridgeLock)
            {
                if (!string.IsNullOrEmpty(defaultId) &&
                    !string.Equals(defaultId, _lastDefaultEndpointId, StringComparison.OrdinalIgnoreCase))
                {
                    _lastDefaultEndpointId = defaultId;
                    _ddcVolumeDisabledForSession = false;
                }
            }

            if (!canToggle) return false;

            string mode = (SettingsService.Shared.Current.AudioVolumeMode ?? "auto").ToLowerInvariant();
            if (mode == "system") return false;
            lock (_bridgeLock)
            {
                if (_ddcVolumeDisabledForSession) return false;
            }
            return true;
        }

        private void OnDisplayStateChanged(DisplayState state)
        {
            if (_disposed) return;
            _ = Task.Run(EvaluateDdcBridgeMode);
        }

        public Task<AudioState> RefreshAsync()
        {
            return Task.Run(RefreshInternal);
        }

        private AudioState RefreshInternal()
        {
            var state = new AudioState();
            IMMDeviceEnumerator? enumerator = null;
            IMMDevice? defaultDevice = null;

            try
            {
                enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();

                string defaultId = "";
                string defaultFriendly = "";
                if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out defaultDevice) == 0 &&
                    defaultDevice != null)
                {
                    if (defaultDevice.GetId(out string id) == 0)
                    {
                        defaultId = id ?? "";
                    }
                    defaultFriendly = ReadFriendlyName(defaultDevice);
                }

                var displaySnap = DisplayControlService.Shared.GetStateSnapshot();

                // 1. Enumerate active playback devices
                if (enumerator.EnumAudioEndpoints(EDataFlow.eRender, DeviceStateActive, out var collection) == 0 &&
                    collection != null)
                {
                    try
                    {
                        collection.GetCount(out uint count);
                        for (uint i = 0; i < count; i++)
                        {
                            if (collection.Item(i, out var dev) != 0 || dev == null) continue;
                            try
                            {
                                dev.GetId(out string devId);
                                string friendly = ReadFriendlyName(dev);
                                if (string.IsNullOrWhiteSpace(friendly)) friendly = "音频设备";

                                bool isHdmi = IsMonitorOrHdmiName(friendly, displaySnap.DisplayName);
                                state.Devices.Add(new AudioDeviceItem
                                {
                                    Id = devId ?? "",
                                    Name = friendly,
                                    ShortName = ShortenDeviceName(friendly),
                                    IsDefault = string.Equals(devId, defaultId, StringComparison.OrdinalIgnoreCase),
                                    IsHdmiOrMonitor = isHdmi,
                                    IconGlyph = PickDeviceGlyph(friendly, isHdmi)
                                });
                            }
                            finally
                            {
                                Marshal.ReleaseComObject(dev);
                            }
                        }
                    }
                    finally
                    {
                        Marshal.ReleaseComObject(collection);
                    }
                }

                // 2. Read Master Volume & Mute + Per-App Sessions from default device
                if (defaultDevice != null)
                {
                    bool shouldUseDdc = ShouldEnableDdcBridge(defaultId, defaultFriendly, displaySnap, out bool canToggle);
                    _canToggleDdcBridge = canToggle;
                    state.CanToggleDdcBridge = canToggle;

                    if (shouldUseDdc)
                    {
                        EnsureEndpointFullScaleForDdc(defaultDevice);
                        UpdateBridgeFlag(true);

                        int monVol = Math.Clamp(displaySnap.MonitorVolume, 0, 100);
                        lock (_bridgeLock)
                        {
                            if (monVol > 0) _preMuteDdcVolume = monVol;
                            if (monVol == 0) _ddcMuted = true;
                            state.MasterVolume = _ddcMuted ? 0 : monVol;
                            state.IsMuted = _ddcMuted || monVol == 0;
                        }
                        state.UsingDdcVolumeBridge = true;
                    }
                    else
                    {
                        bool masterOk = TryReadEndpointMaster(defaultDevice, out int masterVol, out bool isMuted);
                        if (masterOk)
                        {
                            UpdateBridgeFlag(false);
                            state.MasterVolume = masterVol;
                            state.IsMuted = isMuted;
                            state.UsingDdcVolumeBridge = false;
                            _lastMasterRequestedPercent = isMuted ? 0 : masterVol;
                        }
                        else if (canToggle && !_ddcVolumeDisabledForSession &&
                                 !string.Equals(SettingsService.Shared.Current.AudioVolumeMode, "system", StringComparison.OrdinalIgnoreCase))
                        {
                            UpdateBridgeFlag(true);
                            state.MasterVolume = displaySnap.MonitorVolume;
                            state.IsMuted = state.MasterVolume == 0;
                            state.UsingDdcVolumeBridge = true;
                        }
                        else
                        {
                            UpdateBridgeFlag(false);
                        }
                    }

                    state.AppSessions = ReadAppSessions(defaultDevice);
                }
            }
            catch
            {
                // Keep empty state gracefully if audio service restarts
            }
            finally
            {
                if (defaultDevice != null) Marshal.ReleaseComObject(defaultDevice);
                if (enumerator != null) Marshal.ReleaseComObject(enumerator);
            }

            return state;
        }

        public void EvaluateDdcBridgeMode()
        {
            if (_disposed) return;

            IMMDeviceEnumerator? enumerator = null;
            IMMDevice? defaultDevice = null;
            try
            {
                enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out defaultDevice) != 0 ||
                    defaultDevice == null)
                {
                    UpdateBridgeFlag(false);
                    return;
                }

                string defaultId = "";
                if (defaultDevice.GetId(out string id) == 0) defaultId = id ?? "";
                string friendly = ReadFriendlyName(defaultDevice);
                var displaySnap = DisplayControlService.Shared.GetStateSnapshot();
                bool shouldUseDdc = ShouldEnableDdcBridge(defaultId, friendly, displaySnap, out bool canToggle);
                _canToggleDdcBridge = canToggle;

                if (shouldUseDdc)
                {
                    EnsureEndpointFullScaleForDdc(defaultDevice);
                    lock (_bridgeLock)
                    {
                        int monVol = Math.Clamp(displaySnap.MonitorVolume, 0, 100);
                        if (monVol > 0) _preMuteDdcVolume = monVol;
                        _ddcMuted = monVol == 0;
                    }
                    UpdateBridgeFlag(true);
                }
                else
                {
                    bool masterOk = TryReadEndpointMaster(defaultDevice, out _, out _);
                    bool allowFallbackBridge = !masterOk && canToggle && !_ddcVolumeDisabledForSession &&
                                               !string.Equals(SettingsService.Shared.Current.AudioVolumeMode, "system", StringComparison.OrdinalIgnoreCase);
                    UpdateBridgeFlag(allowFallbackBridge);
                }
            }
            catch
            {
                // Ignore transient COM errors during device switch
            }
            finally
            {
                if (defaultDevice != null) Marshal.ReleaseComObject(defaultDevice);
                if (enumerator != null) Marshal.ReleaseComObject(enumerator);
            }
        }

        private void UpdateBridgeFlag(bool next)
        {
            bool changed = false;
            lock (_bridgeLock)
            {
                if (_usingDdcBridge != next)
                {
                    _usingDdcBridge = next;
                    changed = true;
                }
            }
            if (next)
            {
                EnsureBridgeEndpointWatcherAttached();
            }
            else
            {
                ReleaseBridgeEndpointWatcher();
            }
            if (changed)
            {
                try { DdcBridgeStateChanged?.Invoke(next); } catch { }
            }
        }

        private void EnsureBridgeEndpointWatcherAttached()
        {
            lock (_bridgeLock)
            {
                if (_disposed || !_usingDdcBridge || _bridgeEndpointVolume != null) return;

                IMMDeviceEnumerator? enumerator = null;
                IMMDevice? dev = null;
                IAudioEndpointVolume? ep = null;
                try
                {
                    enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                    if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out dev) != 0 ||
                        dev == null)
                    {
                        return;
                    }

                    Guid iid = typeof(IAudioEndpointVolume).GUID;
                    if (dev.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object obj) != 0 ||
                        obj is not IAudioEndpointVolume endpointVol)
                    {
                        Marshal.ReleaseComObject(dev);
                        return;
                    }
                    ep = endpointVol;

                    var cb = new EndpointVolumeCallback(this);
                    if (ep.RegisterControlChangeNotify(cb) != 0)
                    {
                        Marshal.ReleaseComObject(ep);
                        Marshal.ReleaseComObject(dev);
                        return;
                    }

                    _bridgeEndpointDevice = dev;
                    _bridgeEndpointVolume = ep;
                    _bridgeVolumeCallback = cb;
                    _lastObservedEndpointScalar = DdcAnchorScalar;
                }
                catch
                {
                    if (ep != null && _bridgeEndpointVolume == null) Marshal.ReleaseComObject(ep);
                    if (dev != null && _bridgeEndpointDevice == null) Marshal.ReleaseComObject(dev);
                }
                finally
                {
                    if (enumerator != null) Marshal.ReleaseComObject(enumerator);
                }
            }
        }

        private void ReleaseBridgeEndpointWatcher()
        {
            lock (_bridgeLock)
            {
                ReleaseBridgeEndpointWatcherLocked();
            }
        }

        private void ReleaseBridgeEndpointWatcherLocked()
        {
            if (_bridgeEndpointVolume != null)
            {
                if (_bridgeVolumeCallback != null)
                {
                    try { _bridgeEndpointVolume.UnregisterControlChangeNotify(_bridgeVolumeCallback); } catch { }
                }
                try { Marshal.ReleaseComObject(_bridgeEndpointVolume); } catch { }
                _bridgeEndpointVolume = null;
            }
            _bridgeVolumeCallback = null;

            if (_bridgeEndpointDevice != null)
            {
                try { Marshal.ReleaseComObject(_bridgeEndpointDevice); } catch { }
                _bridgeEndpointDevice = null;
            }
        }

        private void SnapBridgeEndpointToAnchor()
        {
            if (!_usingDdcBridge) return;
            lock (_bridgeLock)
            {
                if (!_usingDdcBridge) return;
                _lastObservedEndpointScalar = DdcAnchorScalar;
            }
            WithDefaultEndpointVolume(ep =>
            {
                if (!_usingDdcBridge) return;
                if (ep.GetMasterVolumeLevelScalar(out float s) == 0 && Math.Abs(s - DdcAnchorScalar) > 0.005f && _usingDdcBridge)
                    ep.SetMasterVolumeLevelScalar(DdcAnchorScalar, in LingyuAudioEventContext);
                if (ep.GetMute(out bool m) == 0 && m && _usingDdcBridge)
                    ep.SetMute(false, in LingyuAudioEventContext);
            });
        }

        private void OnEndpointVolumeChangedFromSystem(float newScalar, bool newMuted)
        {
            if (_disposed || !_usingDdcBridge) return;

            if (newMuted)
            {
                long now = Environment.TickCount64;
                bool shouldToggle;
                lock (_bridgeLock)
                {
                    shouldToggle = (now - _lastEndpointMuteToggleTick) > 180;
                    if (shouldToggle) _lastEndpointMuteToggleTick = now;
                    _lastObservedEndpointScalar = DdcAnchorScalar;
                }

                SnapBridgeEndpointToAnchor();
                if (shouldToggle)
                {
                    var (vol, muted) = ToggleMasterMuteWithResult();
                    try { DdcHardwareKeyAdjusted?.Invoke(vol, muted); } catch { }
                }
                return;
            }

            int deltaPercent;
            lock (_bridgeLock)
            {
                float diff = newScalar - _lastObservedEndpointScalar;
                deltaPercent = (int)Math.Round(diff * 100f);
                if (deltaPercent == 0)
                {
                    deltaPercent = (int)Math.Round((newScalar - DdcAnchorScalar) * 100f);
                }
                _lastObservedEndpointScalar = newScalar;
            }

            if (deltaPercent == 0) return;

            int step = Math.Clamp(deltaPercent, -10, 10);
            SnapBridgeEndpointToAnchor();
            var (nextVol, isMuted) = StepDdcMasterVolume(step);
            try { DdcHardwareKeyAdjusted?.Invoke(nextVol, isMuted); } catch { }
        }

        private void EnsureEndpointFullScaleForDdc(IMMDevice device)
        {
            IAudioEndpointVolume? ep = null;
            try
            {
                Guid iid = typeof(IAudioEndpointVolume).GUID;
                if (device.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object obj) != 0 ||
                    obj is not IAudioEndpointVolume endpointVol)
                {
                    return;
                }
                ep = endpointVol;
                bool needsVol = ep.GetMasterVolumeLevelScalar(out float scalar) == 0 && Math.Abs(scalar - DdcAnchorScalar) > 0.015f;
                bool needsUnmute = ep.GetMute(out bool muted) == 0 && muted;
                if (needsVol)
                {
                    lock (_bridgeLock) { _lastObservedEndpointScalar = DdcAnchorScalar; }
                    ep.SetMasterVolumeLevelScalar(DdcAnchorScalar, in LingyuAudioEventContext);
                }
                if (needsUnmute)
                {
                    ep.SetMute(false, in LingyuAudioEventContext);
                }
            }
            catch { }
            finally
            {
                if (ep != null) Marshal.ReleaseComObject(ep);
            }
        }

        public bool SelectOutputDevice(string deviceId)
        {
            if (string.IsNullOrWhiteSpace(deviceId)) return false;
            IPolicyConfig? policy = null;
            try
            {
                policy = (IPolicyConfig)new PolicyConfigClientComObject();
                policy.SetDefaultEndpoint(deviceId, (int)ERole.eConsole);
                policy.SetDefaultEndpoint(deviceId, (int)ERole.eMultimedia);
                policy.SetDefaultEndpoint(deviceId, (int)ERole.eCommunications);
                _ = Task.Run(async () =>
                {
                    await Task.Delay(120).ConfigureAwait(false);
                    ReleaseBridgeEndpointWatcher();
                    EvaluateDdcBridgeMode();
                    RebuildSessionGuardIfNeeded();
                });
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (policy != null) Marshal.ReleaseComObject(policy);
            }
        }

        public void SetMasterVolume(int percent)
        {
            int clamped = Math.Clamp(percent, 0, 100);
            _lastMasterRequestedPercent = clamped;

            if (_usingDdcBridge)
            {
                bool muted;
                lock (_bridgeLock)
                {
                    muted = clamped == 0;
                    _ddcMuted = muted;
                    if (clamped > 0) _preMuteDdcVolume = clamped;
                }
                DisplayControlService.Shared.SetMonitorVolume(clamped);
                if (_usingDdcBridge)
                {
                    SnapBridgeEndpointToAnchor();
                    try { DdcVolumeChanged?.Invoke(clamped, muted); } catch { }
                }
                return;
            }

            ApplyEndpointMasterVolume(clamped);
        }

        private static void ApplyEndpointMasterVolume(int clamped)
        {
            float scalar = Math.Clamp(clamped, 0, 100) / 100f;
            bool shouldMute = clamped == 0;
            WithDefaultEndpointVolumes(ep =>
            {
                int hrVol = ep.SetMasterVolumeLevelScalar(scalar, in LingyuAudioEventContext);
                int hrMute = ep.SetMute(shouldMute, in LingyuAudioEventContext);
                if (hrVol != 0 || hrMute != 0)
                {
                    AppendAudioLog($"WASAPI SetMasterVolume({clamped}%) hrVol=0x{hrVol:X8} hrMute=0x{hrMute:X8}");
                }
            });
        }

        public (int Volume, bool IsMuted) StepDdcMasterVolume(int deltaPercent)
        {
            int current = DisplayControlService.Shared.GetStateSnapshot().MonitorVolume;
            lock (_bridgeLock)
            {
                if (_ddcMuted) current = 0;
            }
            int next = Math.Clamp(current + deltaPercent, 0, 100);
            SetMasterVolume(next);
            return (next, next == 0);
        }

        public (int Volume, bool IsMuted) ToggleMasterMuteWithResult()
        {
            if (_usingDdcBridge)
            {
                int targetVol;
                bool targetMute;
                lock (_bridgeLock)
                {
                    int cur = DisplayControlService.Shared.GetStateSnapshot().MonitorVolume;
                    if (!_ddcMuted && cur > 0)
                    {
                        _preMuteDdcVolume = cur;
                        _ddcMuted = true;
                        targetMute = true;
                        targetVol = 0;
                    }
                    else
                    {
                        _ddcMuted = false;
                        targetMute = false;
                        targetVol = Math.Clamp(_preMuteDdcVolume > 0 ? _preMuteDdcVolume : 10, 2, 100);
                    }
                }
                _lastMasterRequestedPercent = targetVol;
                DisplayControlService.Shared.SetMonitorVolume(targetVol);
                if (_usingDdcBridge)
                {
                    try { DdcVolumeChanged?.Invoke(targetVol, targetMute); } catch { }
                }
                return (targetVol, targetMute);
            }

            int resultVol = 50;
            bool resultMuted = false;
            WithDefaultEndpointVolumes(ep =>
            {
                if (ep.GetMute(out bool muted) == 0)
                {
                    resultMuted = !muted;
                    int hr = ep.SetMute(resultMuted, in LingyuAudioEventContext);
                    if (hr != 0) AppendAudioLog($"WASAPI ToggleMute hr=0x{hr:X8}");
                }
                if (ep.GetMasterVolumeLevelScalar(out float scalar) == 0)
                {
                    resultVol = (int)Math.Clamp(Math.Round(scalar * 100f), 0, 100);
                }
            });
            _lastMasterRequestedPercent = resultMuted ? 0 : resultVol;
            return (resultMuted ? 0 : resultVol, resultMuted);
        }

        public void ToggleMasterMute()
        {
            _ = ToggleMasterMuteWithResult();
        }

        public void SetAppVolume(string appKey, int percent)
        {
            if (string.IsNullOrWhiteSpace(appKey)) return;
            int clamped = Math.Clamp(percent, 0, 100);
            float scalar = clamped / 100f;

            if (clamped >= 100)
            {
                _appOverrides.TryRemove(appKey, out _);
            }
            else
            {
                _appOverrides[appKey] = new AppVolumeOverride
                {
                    Percent = clamped,
                    IsMuted = false,
                    LastEnforcedTick = Environment.TickCount64
                };
            }

            ModifyMatchingAppSessions(appKey, simpleVol =>
            {
                simpleVol.SetMasterVolume(scalar, in LingyuAudioEventContext);
                if (clamped > 0)
                {
                    simpleVol.SetMute(false, in LingyuAudioEventContext);
                }
            });

            _ = Task.Run(EnsureSessionGuardState);
        }

        public void ToggleAppMute(string appKey)
        {
            if (string.IsNullOrWhiteSpace(appKey)) return;

            bool? targetMute = null;
            int? observedPercent = null;
            ModifyMatchingAppSessions(appKey, simpleVol =>
            {
                if (targetMute == null)
                {
                    simpleVol.GetMute(out bool cur);
                    targetMute = !cur;
                    if (simpleVol.GetMasterVolume(out float sc) == 0)
                    {
                        observedPercent = (int)Math.Clamp(Math.Round(sc * 100f), 0, 100);
                    }
                }
                simpleVol.SetMute(targetMute.Value, in LingyuAudioEventContext);
            });

            if (targetMute.HasValue)
            {
                int pct = observedPercent ?? (_appOverrides.TryGetValue(appKey, out var prev) ? prev.Percent : 100);
                if (!targetMute.Value && pct >= 100)
                {
                    _appOverrides.TryRemove(appKey, out _);
                }
                else
                {
                    _appOverrides[appKey] = new AppVolumeOverride
                    {
                        Percent = Math.Clamp(pct, 0, 100),
                        IsMuted = targetMute.Value,
                        LastEnforcedTick = Environment.TickCount64
                    };
                }
                _ = Task.Run(EnsureSessionGuardState);
            }
        }

        // MARK: - On-Demand WASAPI Session Guard (Zero-Idle when no app overrides exist)

        private void RegisterDefaultDeviceWatcher()
        {
            lock (_guardLock)
            {
                if (_disposed || _notifyEnumerator != null) return;
                try
                {
                    var enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                    var client = new EndpointNotificationClient(this);
                    if (enumerator.RegisterEndpointNotificationCallback(client) == 0)
                    {
                        _notifyEnumerator = enumerator;
                        _endpointClient = client;
                    }
                    else
                    {
                        Marshal.ReleaseComObject(enumerator);
                    }
                }
                catch { }
            }
        }

        private void OnDefaultDeviceChangedAsync()
        {
            if (_disposed) return;
            _ = Task.Run(async () =>
            {
                await Task.Delay(160).ConfigureAwait(false);
                if (_disposed) return;
                ReleaseBridgeEndpointWatcher();
                EvaluateDdcBridgeMode();
                RebuildSessionGuardIfNeeded();
            });
        }

        private void EnsureSessionGuardState()
        {
            if (_disposed) return;

            if (_appOverrides.IsEmpty)
            {
                ReleaseSessionGuard();
                return;
            }

            bool needsAttach;
            lock (_guardLock)
            {
                needsAttach = _guardSessionMgr == null;
            }

            if (needsAttach)
            {
                AttachSessionGuardToDefaultDevice();
            }
            else
            {
                RefreshWatchedSessionsOnCurrentGuard();
            }
        }

        private void RebuildSessionGuardIfNeeded()
        {
            ReleaseSessionGuard();
            if (!_disposed && !_appOverrides.IsEmpty)
            {
                AttachSessionGuardToDefaultDevice();
                ReapplyAllOverridesSafe();
            }
        }

        private void AttachSessionGuardToDefaultDevice()
        {
            lock (_guardLock)
            {
                if (_disposed || _appOverrides.IsEmpty) return;
                ReleaseSessionGuardLocked();

                IMMDeviceEnumerator? enumerator = null;
                IMMDevice? dev = null;
                IAudioSessionManager2? mgr = null;
                try
                {
                    enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                    if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out dev) != 0 ||
                        dev == null)
                    {
                        return;
                    }

                    Guid iid = typeof(IAudioSessionManager2).GUID;
                    if (dev.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object mgrObj) != 0 ||
                        mgrObj is not IAudioSessionManager2 manager)
                    {
                        Marshal.ReleaseComObject(dev);
                        return;
                    }
                    mgr = manager;

                    var createdHandler = new SessionCreatedNotification(this);
                    if (mgr.RegisterSessionNotification(createdHandler) != 0)
                    {
                        Marshal.ReleaseComObject(mgr);
                        Marshal.ReleaseComObject(dev);
                        return;
                    }

                    _guardDevice = dev;
                    _guardSessionMgr = mgr;
                    _sessionCreatedHandler = createdHandler;

                    // Windows Audio SDK requirement: enumerate sessions at least once AFTER
                    // RegisterSessionNotification so OnSessionCreated notifications are activated.
                    AttachEventsToExistingSessionsLocked(mgr);
                }
                catch
                {
                    if (mgr != null && _guardSessionMgr == null) Marshal.ReleaseComObject(mgr);
                    if (dev != null && _guardDevice == null) Marshal.ReleaseComObject(dev);
                }
                finally
                {
                    if (enumerator != null) Marshal.ReleaseComObject(enumerator);
                }
            }
        }

        private void RefreshWatchedSessionsOnCurrentGuard()
        {
            lock (_guardLock)
            {
                if (_disposed || _guardSessionMgr == null) return;
                ReleaseWatchedSessionsLocked();
                AttachEventsToExistingSessionsLocked(_guardSessionMgr);
            }
        }

        private void AttachEventsToExistingSessionsLocked(IAudioSessionManager2 mgr)
        {
            IAudioSessionEnumerator? sessionEnum = null;
            try
            {
                if (mgr.GetSessionEnumerator(out sessionEnum) != 0 || sessionEnum == null) return;
                sessionEnum.GetCount(out int count);
                uint ownPid = (uint)Environment.ProcessId;

                for (int i = 0; i < count; i++)
                {
                    if (sessionEnum.GetSession(i, out var ctrl) != 0 || ctrl == null) continue;
                    bool kept = false;
                    try
                    {
                        ctrl.GetState(out int stateVal);
                        if (stateVal == 2) continue; // Expired

                        if (ctrl is not IAudioSessionControl2 ctrl2) continue;
                        if (ctrl2.IsSystemSoundsSession() == 0) continue;

                        ctrl2.GetProcessId(out uint pid);
                        if (pid == 0 || pid == ownPid) continue;

                        var info = ResolveProcessKey(pid);
                        if (string.IsNullOrWhiteSpace(info.Key) || !_appOverrides.ContainsKey(info.Key))
                            continue;

                        var handler = new SessionEventsHandler(this, info.Key);
                        if (ctrl.RegisterAudioSessionNotification(handler) == 0)
                        {
                            _watchedSessions.Add((ctrl, handler));
                            kept = true;
                        }
                    }
                    finally
                    {
                        if (!kept) Marshal.ReleaseComObject(ctrl);
                    }
                }
            }
            catch { }
            finally
            {
                if (sessionEnum != null) Marshal.ReleaseComObject(sessionEnum);
            }
        }

        private void ReleaseSessionGuard()
        {
            lock (_guardLock)
            {
                ReleaseSessionGuardLocked();
            }
        }

        private void ReleaseWatchedSessionsLocked()
        {
            foreach (var (ctrl, handler) in _watchedSessions)
            {
                try { ctrl.UnregisterAudioSessionNotification(handler); } catch { }
                try { Marshal.ReleaseComObject(ctrl); } catch { }
            }
            _watchedSessions.Clear();
        }

        private void ReleaseSessionGuardLocked()
        {
            ReleaseWatchedSessionsLocked();

            if (_guardSessionMgr != null)
            {
                if (_sessionCreatedHandler != null)
                {
                    try { _guardSessionMgr.UnregisterSessionNotification(_sessionCreatedHandler); } catch { }
                }
                try { Marshal.ReleaseComObject(_guardSessionMgr); } catch { }
                _guardSessionMgr = null;
            }
            _sessionCreatedHandler = null;

            if (_guardDevice != null)
            {
                try { Marshal.ReleaseComObject(_guardDevice); } catch { }
                _guardDevice = null;
            }
        }

        private void ScheduleReapplyAfterSessionEvent(string? specificAppKey = null)
        {
            if (_disposed || _appOverrides.IsEmpty) return;

            long ver = Interlocked.Increment(ref _reapplyVersion);
            _ = Task.Run(async () =>
            {
                // Immediate pass (30ms) + delayed follow-up (180ms) to catch games/players
                // that create a new session and then reset its volume to 100% right after starting playback.
                await Task.Delay(30).ConfigureAwait(false);
                if (_disposed || _appOverrides.IsEmpty) return;

                if (string.IsNullOrWhiteSpace(specificAppKey))
                {
                    ReapplyAllOverridesSafe();
                    RefreshWatchedSessionsOnCurrentGuard();
                }
                else
                {
                    ReapplySingleOverrideSafe(specificAppKey);
                }

                await Task.Delay(150).ConfigureAwait(false);
                if (_disposed || _appOverrides.IsEmpty || Interlocked.Read(ref _reapplyVersion) != ver) return;

                if (string.IsNullOrWhiteSpace(specificAppKey))
                {
                    ReapplyAllOverridesSafe();
                }
                else
                {
                    ReapplySingleOverrideSafe(specificAppKey);
                }
            });
        }

        private void ReapplySingleOverrideSafe(string appKey)
        {
            if (!_appOverrides.TryGetValue(appKey, out var ov)) return;
            long now = Environment.TickCount64;
            if (now - ov.LastEnforcedTick < 90) return;
            ov.LastEnforcedTick = now;

            float targetScalar = Math.Clamp(ov.Percent, 0, 100) / 100f;
            bool targetMuted = ov.IsMuted;

            ModifyMatchingAppSessions(appKey, simpleVol =>
            {
                if (simpleVol.GetMasterVolume(out float curScalar) == 0 && Math.Abs(curScalar - targetScalar) > 0.015f)
                {
                    simpleVol.SetMasterVolume(targetScalar, in LingyuAudioEventContext);
                }
                if (simpleVol.GetMute(out bool curMute) == 0 && curMute != targetMuted)
                {
                    simpleVol.SetMute(targetMuted, in LingyuAudioEventContext);
                }
            });
        }

        private void ReapplyAllOverridesSafe()
        {
            if (_appOverrides.IsEmpty) return;

            IMMDeviceEnumerator? enumerator = null;
            IMMDevice? defaultDevice = null;
            IAudioSessionManager2? mgr = null;
            IAudioSessionEnumerator? sessionEnum = null;

            try
            {
                enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out defaultDevice) != 0 ||
                    defaultDevice == null)
                {
                    return;
                }

                Guid iid = typeof(IAudioSessionManager2).GUID;
                if (defaultDevice.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object mgrObj) != 0 ||
                    mgrObj is not IAudioSessionManager2 manager)
                {
                    return;
                }
                mgr = manager;

                if (mgr.GetSessionEnumerator(out sessionEnum) != 0 || sessionEnum == null) return;
                sessionEnum.GetCount(out int count);
                uint ownPid = (uint)Environment.ProcessId;

                for (int i = 0; i < count; i++)
                {
                    if (sessionEnum.GetSession(i, out var ctrl) != 0 || ctrl == null) continue;
                    try
                    {
                        ctrl.GetState(out int stateVal);
                        if (stateVal == 2) continue;

                        if (ctrl is not IAudioSessionControl2 ctrl2) continue;
                        if (ctrl2.IsSystemSoundsSession() == 0) continue;

                        ctrl2.GetProcessId(out uint pid);
                        if (pid == 0 || pid == ownPid) continue;

                        var info = ResolveProcessKey(pid);
                        if (string.IsNullOrWhiteSpace(info.Key) || !_appOverrides.TryGetValue(info.Key, out var ov))
                            continue;

                        if (ctrl is ISimpleAudioVolume simpleVol)
                        {
                            float targetScalar = Math.Clamp(ov.Percent, 0, 100) / 100f;
                            if (simpleVol.GetMasterVolume(out float curScalar) == 0 && Math.Abs(curScalar - targetScalar) > 0.015f)
                            {
                                simpleVol.SetMasterVolume(targetScalar, in LingyuAudioEventContext);
                            }
                            if (simpleVol.GetMute(out bool curMute) == 0 && curMute != ov.IsMuted)
                            {
                                simpleVol.SetMute(ov.IsMuted, in LingyuAudioEventContext);
                            }
                        }
                    }
                    finally
                    {
                        Marshal.ReleaseComObject(ctrl);
                    }
                }
            }
            catch { }
            finally
            {
                if (sessionEnum != null) Marshal.ReleaseComObject(sessionEnum);
                if (mgr != null) Marshal.ReleaseComObject(mgr);
                if (defaultDevice != null) Marshal.ReleaseComObject(defaultDevice);
                if (enumerator != null) Marshal.ReleaseComObject(enumerator);
            }
        }

        private void ModifyMatchingAppSessions(string appKey, Action<ISimpleAudioVolume> mutator)
        {
            IMMDeviceEnumerator? enumerator = null;
            IMMDevice? defaultDevice = null;
            IAudioSessionManager2? mgr = null;
            IAudioSessionEnumerator? sessionEnum = null;

            try
            {
                enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out defaultDevice) != 0 ||
                    defaultDevice == null)
                {
                    return;
                }

                Guid iid = typeof(IAudioSessionManager2).GUID;
                if (defaultDevice.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object mgrObj) != 0 ||
                    mgrObj is not IAudioSessionManager2 manager)
                {
                    return;
                }
                mgr = manager;

                if (mgr.GetSessionEnumerator(out sessionEnum) != 0 || sessionEnum == null) return;
                sessionEnum.GetCount(out int count);

                for (int i = 0; i < count; i++)
                {
                    if (sessionEnum.GetSession(i, out var ctrl) != 0 || ctrl == null) continue;
                    try
                    {
                        if (ctrl is not IAudioSessionControl2 ctrl2) continue;
                        if (ctrl2.IsSystemSoundsSession() == 0) continue; // S_OK == system sounds

                        ctrl2.GetProcessId(out uint pid);
                        if (pid == 0) continue;

                        var info = ResolveProcessKey(pid);
                        if (!string.Equals(info.Key, appKey, StringComparison.OrdinalIgnoreCase))
                            continue;

                        if (ctrl is ISimpleAudioVolume simpleVol)
                        {
                            mutator(simpleVol);
                        }
                    }
                    finally
                    {
                        Marshal.ReleaseComObject(ctrl);
                    }
                }
            }
            catch
            {
                // Ignore transient session exit
            }
            finally
            {
                if (sessionEnum != null) Marshal.ReleaseComObject(sessionEnum);
                if (mgr != null) Marshal.ReleaseComObject(mgr);
                if (defaultDevice != null) Marshal.ReleaseComObject(defaultDevice);
                if (enumerator != null) Marshal.ReleaseComObject(enumerator);
            }
        }

        private List<AppAudioSessionItem> ReadAppSessions(IMMDevice defaultDevice)
        {
            var grouped = new Dictionary<string, AppAudioSessionItem>(StringComparer.OrdinalIgnoreCase);
            IAudioSessionManager2? mgr = null;
            IAudioSessionEnumerator? sessionEnum = null;

            try
            {
                Guid iid = typeof(IAudioSessionManager2).GUID;
                if (defaultDevice.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object mgrObj) != 0 ||
                    mgrObj is not IAudioSessionManager2 manager)
                {
                    return new List<AppAudioSessionItem>();
                }
                mgr = manager;

                if (mgr.GetSessionEnumerator(out sessionEnum) != 0 || sessionEnum == null)
                    return new List<AppAudioSessionItem>();

                sessionEnum.GetCount(out int count);
                uint ownPid = (uint)Environment.ProcessId;

                for (int i = 0; i < count; i++)
                {
                    if (sessionEnum.GetSession(i, out var ctrl) != 0 || ctrl == null) continue;
                    try
                    {
                        ctrl.GetState(out int stateVal);
                        // 0 = Inactive, 1 = Active, 2 = Expired
                        if (stateVal == 2) continue;

                        if (ctrl is not IAudioSessionControl2 ctrl2) continue;
                        if (ctrl2.IsSystemSoundsSession() == 0) continue;

                        ctrl2.GetProcessId(out uint pid);
                        if (pid == 0 || pid == ownPid) continue;

                        var (key, displayName, exePath) = ResolveProcessKey(pid);
                        if (string.IsNullOrWhiteSpace(key)) continue;

                        int volPercent = 100;
                        bool isMuted = false;
                        if (ctrl is ISimpleAudioVolume simpleVol)
                        {
                            if (simpleVol.GetMasterVolume(out float scalar) == 0)
                                volPercent = (int)Math.Clamp(Math.Round(scalar * 100f), 0, 100);
                            simpleVol.GetMute(out isMuted);

                            // Reconcile drifted session against active user override (e.g. game track switch)
                            if (_appOverrides.TryGetValue(key, out var ov))
                            {
                                float targetScalar = Math.Clamp(ov.Percent, 0, 100) / 100f;
                                if (Math.Abs(volPercent - ov.Percent) > 1)
                                {
                                    simpleVol.SetMasterVolume(targetScalar, in LingyuAudioEventContext);
                                    volPercent = ov.Percent;
                                }
                                if (isMuted != ov.IsMuted)
                                {
                                    simpleVol.SetMute(ov.IsMuted, in LingyuAudioEventContext);
                                    isMuted = ov.IsMuted;
                                }
                            }
                        }

                        if (!grouped.TryGetValue(key, out var existing))
                        {
                            ImageSource? icon = null;
                            if (!string.IsNullOrWhiteSpace(exePath))
                            {
                                icon = _iconCache.GetOrAdd(exePath, p => Win32Native.ExtractSmallIcon(p));
                            }

                            grouped[key] = new AppAudioSessionItem
                            {
                                Key = key,
                                AppName = displayName,
                                ExecutablePath = exePath,
                                ProcessIds = new List<uint> { pid },
                                VolumePercent = volPercent,
                                IsMuted = isMuted,
                                IsActive = stateVal == 1,
                                Icon = icon
                            };
                        }
                        else
                        {
                            if (!existing.ProcessIds.Contains(pid))
                                existing.ProcessIds.Add(pid);
                            if (stateVal == 1)
                            {
                                existing.IsActive = true;
                                existing.VolumePercent = volPercent;
                                existing.IsMuted = isMuted;
                            }
                        }
                    }
                    finally
                    {
                        Marshal.ReleaseComObject(ctrl);
                    }
                }
            }
            catch
            {
                // Ignore transient errors
            }
            finally
            {
                if (sessionEnum != null) Marshal.ReleaseComObject(sessionEnum);
                if (mgr != null) Marshal.ReleaseComObject(mgr);
            }

            // Prune overrides for apps that have completely exited (no remaining sessions)
            if (!_appOverrides.IsEmpty)
            {
                bool pruned = false;
                foreach (string k in _appOverrides.Keys.ToArray())
                {
                    if (!grouped.ContainsKey(k))
                    {
                        _appOverrides.TryRemove(k, out _);
                        pruned = true;
                    }
                }
                if (pruned && _appOverrides.IsEmpty)
                {
                    _ = Task.Run(ReleaseSessionGuard);
                }
            }

            return grouped.Values
                .OrderByDescending(s => s.IsActive)
                .ThenBy(s => s.AppName, StringComparer.CurrentCultureIgnoreCase)
                .ToList();
        }

        private static (string Key, string DisplayName, string ExePath) ResolveProcessKey(uint pid)
        {
            try
            {
                using var proc = Process.GetProcessById((int)pid);
                string procName = proc.ProcessName;
                string exePath = "";
                try
                {
                    exePath = proc.MainModule?.FileName ?? "";
                }
                catch { }

                string key = !string.IsNullOrWhiteSpace(exePath) ? exePath.ToLowerInvariant() : procName.ToLowerInvariant();
                string friendly = FriendlyAppName(procName, exePath);
                return (key, friendly, exePath);
            }
            catch
            {
                return ("", "", "");
            }
        }

        private static string FriendlyAppName(string procName, string exePath)
        {
            string lower = procName.ToLowerInvariant();
            if (lower == "msedge") return "Microsoft Edge";
            if (lower == "chrome") return "Chrome";
            if (lower == "cloudmusic") return "网易云音乐";
            if (lower == "qqmusic") return "QQ音乐";
            if (lower == "kugou") return "酷狗音乐";
            if (lower == "weixin" || lower == "wechat") return "微信";
            if (lower == "qq") return "QQ";
            if (lower == "discord") return "Discord";
            if (lower == "kook" || lower == "kaiheila") return "KOOK";
            if (lower == "potplayermini64" || lower == "potplayermini") return "PotPlayer";
            if (lower == "spotify") return "Spotify";

            if (!string.IsNullOrWhiteSpace(exePath) && File.Exists(exePath))
            {
                try
                {
                    var vi = FileVersionInfo.GetVersionInfo(exePath);
                    if (!string.IsNullOrWhiteSpace(vi.FileDescription))
                        return vi.FileDescription.Trim();
                    if (!string.IsNullOrWhiteSpace(vi.ProductName))
                        return vi.ProductName.Trim();
                }
                catch { }
            }
            return procName;
        }

        private static bool TryReadEndpointMaster(IMMDevice device, out int volumePercent, out bool isMuted)
        {
            volumePercent = 50;
            isMuted = false;
            IAudioEndpointVolume? ep = null;
            try
            {
                Guid iid = typeof(IAudioEndpointVolume).GUID;
                if (device.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object obj) != 0 ||
                    obj is not IAudioEndpointVolume endpointVol)
                {
                    return false;
                }
                ep = endpointVol;
                if (ep.GetMasterVolumeLevelScalar(out float scalar) != 0) return false;
                ep.GetMute(out isMuted);
                volumePercent = (int)Math.Clamp(Math.Round(scalar * 100f), 0, 100);
                return true;
            }
            catch
            {
                return false;
            }
            finally
            {
                if (ep != null) Marshal.ReleaseComObject(ep);
            }
        }

        private static void WithDefaultEndpointVolume(Action<IAudioEndpointVolume> action)
        {
            IMMDeviceEnumerator? enumerator = null;
            IMMDevice? defaultDevice = null;
            IAudioEndpointVolume? ep = null;
            try
            {
                enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out defaultDevice) != 0 ||
                    defaultDevice == null)
                {
                    return;
                }
                Guid iid = typeof(IAudioEndpointVolume).GUID;
                if (defaultDevice.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object obj) != 0 ||
                    obj is not IAudioEndpointVolume endpointVol)
                {
                    return;
                }
                ep = endpointVol;
                action(ep);
            }
            catch (Exception ex)
            {
                AppendAudioLog($"WithDefaultEndpointVolume ex: {ex.Message}");
            }
            finally
            {
                if (ep != null) Marshal.ReleaseComObject(ep);
                if (defaultDevice != null) Marshal.ReleaseComObject(defaultDevice);
                if (enumerator != null) Marshal.ReleaseComObject(enumerator);
            }
        }

        private static void WithDefaultEndpointVolumes(Action<IAudioEndpointVolume> action)
        {
            IMMDeviceEnumerator? enumerator = null;
            var handledIds = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            try
            {
                enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
                foreach (var role in new[] { ERole.eMultimedia, ERole.eConsole })
                {
                    IMMDevice? dev = null;
                    IAudioEndpointVolume? ep = null;
                    try
                    {
                        if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, role, out dev) != 0 || dev == null)
                            continue;
                        if (dev.GetId(out string id) == 0 && !string.IsNullOrEmpty(id) && !handledIds.Add(id))
                            continue;
                        Guid iid = typeof(IAudioEndpointVolume).GUID;
                        if (dev.Activate(ref iid, ClsCtxAll, IntPtr.Zero, out object obj) != 0 ||
                            obj is not IAudioEndpointVolume endpointVol)
                            continue;
                        ep = endpointVol;
                        action(ep);
                    }
                    catch (Exception ex)
                    {
                        AppendAudioLog($"WithDefaultEndpointVolumes({role}) ex: {ex.Message}");
                    }
                    finally
                    {
                        if (ep != null) Marshal.ReleaseComObject(ep);
                        if (dev != null) Marshal.ReleaseComObject(dev);
                    }
                }
            }
            catch (Exception ex)
            {
                AppendAudioLog($"WithDefaultEndpointVolumes ex: {ex.Message}");
            }
            finally
            {
                if (enumerator != null) Marshal.ReleaseComObject(enumerator);
            }
        }

        private static void AppendAudioLog(string message)
        {
            try
            {
                string path = Path.Combine(AppPaths.LocalDataDir, "audio.log");
                lock (AudioLogLock)
                {
                    Directory.CreateDirectory(AppPaths.LocalDataDir);
                    if (File.Exists(path) && new FileInfo(path).Length > 32 * 1024)
                    {
                        var lines = File.ReadAllLines(path);
                        File.WriteAllLines(path, lines.Skip(Math.Max(0, lines.Length - 120)));
                    }
                    File.AppendAllText(path, $"[{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff}] {message}{Environment.NewLine}");
                }
            }
            catch { }
        }

        private static string ReadFriendlyName(IMMDevice device)
        {
            IPropertyStore? store = null;
            try
            {
                if (device.OpenPropertyStore(StgmRead, out store) != 0 || store == null)
                    return "";

                var key = PkeyDeviceFriendlyName;
                if (store.GetValue(ref key, out var pv) != 0)
                    return "";

                try
                {
                    if (pv.vt == 31 && pv.ptrVal != IntPtr.Zero) // VT_LPWSTR
                    {
                        return Marshal.PtrToStringUni(pv.ptrVal) ?? "";
                    }
                    return "";
                }
                finally
                {
                    PropVariantClear(ref pv);
                }
            }
            catch
            {
                return "";
            }
            finally
            {
                if (store != null) Marshal.ReleaseComObject(store);
            }
        }

        private static bool IsMonitorOrHdmiName(string name, string? activeDisplayName = null)
        {
            if (string.IsNullOrWhiteSpace(name)) return false;
            string l = name.ToLowerInvariant();
            if (l.Contains("hdmi") || l.Contains("displayport") || l.Contains("monitor") ||
                l.Contains("nvidia high definition") || l.Contains("nvidia audio") ||
                l.Contains("amd high definition") || l.Contains("intel(r) display audio") ||
                l.Contains("display audio") || l.Contains("dp audio") || l.Contains("显示器"))
            {
                return true;
            }
            if (!string.IsNullOrWhiteSpace(activeDisplayName) &&
                !string.Equals(activeDisplayName, "主显示器", StringComparison.Ordinal) &&
                activeDisplayName.Length >= 3 &&
                name.Contains(activeDisplayName, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
            return false;
        }

        private static string ShortenDeviceName(string full)
        {
            int idx = full.IndexOf('(');
            string baseName = idx > 1 ? full.Substring(0, idx).Trim() : full.Trim();
            if (baseName.Length > 14) baseName = baseName.Substring(0, 14) + "…";
            return baseName;
        }

        private static string PickDeviceGlyph(string name, bool isHdmi)
        {
            string l = name.ToLowerInvariant();
            if (l.Contains("headphone") || l.Contains("耳机") || l.Contains("headset")) return "🎧";
            if (l.Contains("bluetooth") || l.Contains("蓝牙") || l.Contains("airpods") || l.Contains("buds") || l.Contains("earbuds")) return "🎧";
            if (isHdmi) return "🖥";
            return "🔊";
        }

        public void Dispose()
        {
            if (_disposed) return;
            _disposed = true;

            try { DisplayControlService.Shared.StateChanged -= OnDisplayStateChanged; } catch { }
            try { DisplayControlService.Shared.VcpWriteCompleted -= OnDisplayVcpWriteCompleted; } catch { }
            ReleaseBridgeEndpointWatcher();

            lock (_guardLock)
            {
                ReleaseSessionGuardLocked();
                if (_notifyEnumerator != null)
                {
                    if (_endpointClient != null)
                    {
                        try { _notifyEnumerator.UnregisterEndpointNotificationCallback(_endpointClient); } catch { }
                    }
                    try { Marshal.ReleaseComObject(_notifyEnumerator); } catch { }
                    _notifyEnumerator = null;
                }
                _endpointClient = null;
            }
        }

        #region COM Callback Implementations (Strictly Exception-Safe)

        private sealed class EndpointVolumeCallback : IAudioEndpointVolumeCallback
        {
            private readonly AudioControlService _owner;
            public EndpointVolumeCallback(AudioControlService owner) => _owner = owner;

            public int OnNotify(IntPtr pNotify)
            {
                try
                {
                    if (pNotify == IntPtr.Zero) return 0;
                    var data = Marshal.PtrToStructure<AUDIO_VOLUME_NOTIFICATION_DATA>(pNotify);
                    if (data.guidEventContext == LingyuAudioEventContext) return 0;
                    float scalar = data.fMasterVolume;
                    bool muted = data.bMuted != 0;
                    _ = Task.Run(() => _owner.OnEndpointVolumeChangedFromSystem(scalar, muted));
                }
                catch { }
                return 0;
            }
        }

        private sealed class EndpointNotificationClient : IMMNotificationClient
        {
            private readonly AudioControlService _owner;
            public EndpointNotificationClient(AudioControlService owner) => _owner = owner;

            public int OnDeviceStateChanged(string deviceId, uint newState) => 0;
            public int OnDeviceAdded(string pwstrDeviceId) => 0;
            public int OnDeviceRemoved(string deviceId) => 0;

            public int OnDefaultDeviceChanged(EDataFlow flow, ERole role, string defaultDeviceId)
            {
                try
                {
                    if (flow == EDataFlow.eRender && role == ERole.eMultimedia)
                    {
                        _owner.OnDefaultDeviceChangedAsync();
                    }
                }
                catch { }
                return 0;
            }

            public int OnPropertyValueChanged(string pwstrDeviceId, PROPERTYKEY key) => 0;
        }

        private sealed class SessionCreatedNotification : IAudioSessionNotification
        {
            private readonly AudioControlService _owner;
            public SessionCreatedNotification(AudioControlService owner) => _owner = owner;

            public int OnSessionCreated(IAudioSessionControl newSession)
            {
                try
                {
                    _owner.ScheduleReapplyAfterSessionEvent(null);
                }
                catch { }
                return 0;
            }
        }

        private sealed class SessionEventsHandler : IAudioSessionEvents
        {
            private readonly AudioControlService _owner;
            private readonly string _appKey;

            public SessionEventsHandler(AudioControlService owner, string appKey)
            {
                _owner = owner;
                _appKey = appKey;
            }

            public int OnDisplayNameChanged(string newDisplayName, ref Guid eventContext) => 0;
            public int OnIconPathChanged(string newIconPath, ref Guid eventContext) => 0;

            public int OnSimpleVolumeChanged(float newVolume, bool newMute, ref Guid eventContext)
            {
                try
                {
                    if (eventContext == LingyuAudioEventContext) return 0;
                    if (_owner._appOverrides.TryGetValue(_appKey, out var ov))
                    {
                        int reportedPct = (int)Math.Clamp(Math.Round(newVolume * 100f), 0, 100);
                        if (Math.Abs(reportedPct - ov.Percent) > 1 || newMute != ov.IsMuted)
                        {
                            _owner.ScheduleReapplyAfterSessionEvent(_appKey);
                        }
                    }
                }
                catch { }
                return 0;
            }

            public int OnChannelVolumeChanged(uint channelCount, IntPtr newChannelVolumeArray, uint changedChannel, ref Guid eventContext) => 0;
            public int OnGroupingParamChanged(ref Guid newGroupingParam, ref Guid eventContext) => 0;

            public int OnStateChanged(int newState)
            {
                try
                {
                    if (newState == 1) // AudioSessionStateActive
                    {
                        _owner.ScheduleReapplyAfterSessionEvent(_appKey);
                    }
                }
                catch { }
                return 0;
            }

            public int OnSessionDisconnected(int disconnectReason) => 0;
        }

        #endregion

        #region WASAPI & IPolicyConfig COM Interop

        private const uint DeviceStateActive = 0x00000001;
        private const uint ClsCtxAll = 23;
        private const uint StgmRead = 0;

        private enum EDataFlow { eRender = 0, eCapture = 1, eAll = 2 }
        private enum ERole { eConsole = 0, eMultimedia = 1, eCommunications = 2 }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROPERTYKEY
        {
            public Guid fmtid;
            public uint pid;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct PROPVARIANT
        {
            public ushort vt;
            public ushort wReserved1;
            public ushort wReserved2;
            public ushort wReserved3;
            public IntPtr ptrVal;
            public IntPtr ptrVal2;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct AUDIO_VOLUME_NOTIFICATION_DATA
        {
            public Guid guidEventContext;
            public int bMuted;
            public float fMasterVolume;
            public uint nChannels;
            public float afChannelVolumes;
        }

        [DllImport("ole32.dll")]
        private static extern int PropVariantClear(ref PROPVARIANT pvar);

        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
        private class MMDeviceEnumeratorComObject { }

        [ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")]
        private class PolicyConfigClientComObject { }

        [ComImport, Guid("657804FA-D6AD-4496-8A60-352752AF4F89"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioEndpointVolumeCallback
        {
            [PreserveSig] int OnNotify(IntPtr pNotify);
        }

        [ComImport, Guid("7991EEC9-7E89-4D85-8390-6C703CEC60C0"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMMNotificationClient
        {
            [PreserveSig] int OnDeviceStateChanged([MarshalAs(UnmanagedType.LPWStr)] string deviceId, uint newState);
            [PreserveSig] int OnDeviceAdded([MarshalAs(UnmanagedType.LPWStr)] string pwstrDeviceId);
            [PreserveSig] int OnDeviceRemoved([MarshalAs(UnmanagedType.LPWStr)] string deviceId);
            [PreserveSig] int OnDefaultDeviceChanged(EDataFlow flow, ERole role, [MarshalAs(UnmanagedType.LPWStr)] string defaultDeviceId);
            [PreserveSig] int OnPropertyValueChanged([MarshalAs(UnmanagedType.LPWStr)] string pwstrDeviceId, PROPERTYKEY key);
        }

        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMMDeviceEnumerator
        {
            [PreserveSig] int EnumAudioEndpoints(EDataFlow dataFlow, uint dwStateMask, out IMMDeviceCollection ppDevices);
            [PreserveSig] int GetDefaultAudioEndpoint(EDataFlow dataFlow, ERole role, out IMMDevice ppEndpoint);
            [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);
            [PreserveSig] int RegisterEndpointNotificationCallback(IMMNotificationClient pClient);
            [PreserveSig] int UnregisterEndpointNotificationCallback(IMMNotificationClient pClient);
        }

        [ComImport, Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMMDeviceCollection
        {
            [PreserveSig] int GetCount(out uint pcDevices);
            [PreserveSig] int Item(uint nDevice, out IMMDevice ppDevice);
        }

        [ComImport, Guid("D666063F-1587-4E43-81F1-B948E807363F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMMDevice
        {
            [PreserveSig] int Activate(ref Guid iid, uint dwClsCtx, IntPtr pActivationParams, [MarshalAs(UnmanagedType.IUnknown)] out object ppInterface);
            [PreserveSig] int OpenPropertyStore(uint stgmAccess, out IPropertyStore ppProperties);
            [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string ppstrId);
            [PreserveSig] int GetState(out uint pdwState);
        }

        [ComImport, Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IPropertyStore
        {
            [PreserveSig] int GetCount(out uint cProps);
            [PreserveSig] int GetAt(uint iProp, out PROPERTYKEY pkey);
            [PreserveSig] int GetValue(ref PROPERTYKEY key, out PROPVARIANT pv);
            [PreserveSig] int SetValue(ref PROPERTYKEY key, ref PROPVARIANT propvar);
            [PreserveSig] int Commit();
        }

        [ComImport, Guid("5CDF2C82-841E-4546-9722-0CF74078229A"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioEndpointVolume
        {
            [PreserveSig] int RegisterControlChangeNotify(IAudioEndpointVolumeCallback pNotify);
            [PreserveSig] int UnregisterControlChangeNotify(IAudioEndpointVolumeCallback pNotify);
            [PreserveSig] int GetChannelCount(out uint pnChannelCount);
            [PreserveSig] int SetMasterVolumeLevel(float fLevelDB, in Guid pguidEventContext);
            [PreserveSig] int SetMasterVolumeLevelScalar(float fLevel, in Guid pguidEventContext);
            [PreserveSig] int GetMasterVolumeLevel(out float pfLevelDB);
            [PreserveSig] int GetMasterVolumeLevelScalar(out float pfLevel);
            [PreserveSig] int SetChannelVolumeLevel(uint nChannel, float fLevelDB, in Guid pguidEventContext);
            [PreserveSig] int SetChannelVolumeLevelScalar(uint nChannel, float fLevel, in Guid pguidEventContext);
            [PreserveSig] int GetChannelVolumeLevel(uint nChannel, out float pfLevelDB);
            [PreserveSig] int GetChannelVolumeLevelScalar(uint nChannel, out float pfLevel);
            [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, in Guid pguidEventContext);
            [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
        }

        [ComImport, Guid("641DD20B-4D41-49CC-ABA3-174B9477BB08"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioSessionNotification
        {
            [PreserveSig] int OnSessionCreated(IAudioSessionControl newSession);
        }

        [ComImport, Guid("24918ACC-64B3-37C1-8CA9-74A66E9957A8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioSessionEvents
        {
            [PreserveSig] int OnDisplayNameChanged([MarshalAs(UnmanagedType.LPWStr)] string newDisplayName, ref Guid eventContext);
            [PreserveSig] int OnIconPathChanged([MarshalAs(UnmanagedType.LPWStr)] string newIconPath, ref Guid eventContext);
            [PreserveSig] int OnSimpleVolumeChanged(float newVolume, [MarshalAs(UnmanagedType.Bool)] bool newMute, ref Guid eventContext);
            [PreserveSig] int OnChannelVolumeChanged(uint channelCount, IntPtr newChannelVolumeArray, uint changedChannel, ref Guid eventContext);
            [PreserveSig] int OnGroupingParamChanged(ref Guid newGroupingParam, ref Guid eventContext);
            [PreserveSig] int OnStateChanged(int newState);
            [PreserveSig] int OnSessionDisconnected(int disconnectReason);
        }

        [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioSessionManager2
        {
            [PreserveSig] int GetAudioSessionControl(IntPtr audioSessionGuid, uint streamFlags, out IAudioSessionControl sessionControl);
            [PreserveSig] int GetSimpleAudioVolume(IntPtr audioSessionGuid, uint streamFlags, out ISimpleAudioVolume audioVolume);
            [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator sessionEnum);
            [PreserveSig] int RegisterSessionNotification(IAudioSessionNotification sessionNotification);
            [PreserveSig] int UnregisterSessionNotification(IAudioSessionNotification sessionNotification);
            [PreserveSig] int RegisterDuckNotification([MarshalAs(UnmanagedType.LPWStr)] string sessionID, IntPtr duckNotification);
            [PreserveSig] int UnregisterDuckNotification(IntPtr duckNotification);
        }

        [ComImport, Guid("E2F5BB11-0570-40CA-ACDD-3AA01277DEE8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioSessionEnumerator
        {
            [PreserveSig] int GetCount(out int sessionCount);
            [PreserveSig] int GetSession(int sessionCount, out IAudioSessionControl session);
        }

        [ComImport, Guid("F4B1A599-7266-4319-A8CA-E70ACB11E8CD"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioSessionControl
        {
            [PreserveSig] int GetState(out int pRetVal);
            [PreserveSig] int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
            [PreserveSig] int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string value, Guid eventContext);
            [PreserveSig] int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
            [PreserveSig] int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string value, Guid eventContext);
            [PreserveSig] int GetGroupingParam(out Guid pRetVal);
            [PreserveSig] int SetGroupingParam(Guid overrideVal, Guid eventContext);
            [PreserveSig] int RegisterAudioSessionNotification(IAudioSessionEvents newNotifications);
            [PreserveSig] int UnregisterAudioSessionNotification(IAudioSessionEvents newNotifications);
        }

        [ComImport, Guid("BFB7FF88-7239-4FC9-8FA2-07C950BE9C6D"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioSessionControl2
        {
            [PreserveSig] int GetState(out int pRetVal);
            [PreserveSig] int GetDisplayName([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
            [PreserveSig] int SetDisplayName([MarshalAs(UnmanagedType.LPWStr)] string value, Guid eventContext);
            [PreserveSig] int GetIconPath([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
            [PreserveSig] int SetIconPath([MarshalAs(UnmanagedType.LPWStr)] string value, Guid eventContext);
            [PreserveSig] int GetGroupingParam(out Guid pRetVal);
            [PreserveSig] int SetGroupingParam(Guid overrideVal, Guid eventContext);
            [PreserveSig] int RegisterAudioSessionNotification(IAudioSessionEvents newNotifications);
            [PreserveSig] int UnregisterAudioSessionNotification(IAudioSessionEvents newNotifications);
            [PreserveSig] int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
            [PreserveSig] int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
            [PreserveSig] int GetProcessId(out uint pRetVal);
            [PreserveSig] int IsSystemSoundsSession();
            [PreserveSig] int SetDuckingPreference([MarshalAs(UnmanagedType.Bool)] bool optOut);
        }

        [ComImport, Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISimpleAudioVolume
        {
            [PreserveSig] int SetMasterVolume(float fLevel, in Guid eventContext);
            [PreserveSig] int GetMasterVolume(out float pfLevel);
            [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, in Guid eventContext);
            [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
        }

        [ComImport, Guid("F8679F50-850A-41CF-9C72-430F290290C8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IPolicyConfig
        {
            [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, IntPtr ppFormat);
            [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int bDefault, IntPtr ppFormat);
            [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName);
            [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, IntPtr pEndpointFormat, IntPtr mixFormat);
            [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int bDefault, IntPtr pmftDefaultPeriod, IntPtr pmftMinimumPeriod);
            [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, IntPtr pmftPeriod);
            [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, IntPtr pMode);
            [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, IntPtr mode);
            [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, ref PROPERTYKEY key, out PROPVARIANT pv);
            [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, ref PROPERTYKEY key, ref PROPVARIANT pv);
            [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int role);
            [PreserveSig] int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string pszDeviceName, int bVisible);
        }

        #endregion
    }
}
