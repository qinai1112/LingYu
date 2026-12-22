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
    public sealed partial class AudioControlService : IDisposable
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

    }
}
