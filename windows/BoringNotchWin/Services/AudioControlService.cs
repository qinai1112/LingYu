using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading.Tasks;
using System.Windows.Media;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Native Windows WASAPI Audio Engine (zero virtual drivers, zero latency, zero permissions):
    /// - Lists active playback endpoints and switches default endpoint via IPolicyConfig.
    /// - Reads/writes master volume & mute (with HDMI monitor DDC VCP 0x62 fallback if needed).
    /// - Enumerates per-app audio sessions via IAudioSessionManager2, collapsing multi-process
    ///   browsers/apps (e.g. Microsoft Edge) into one clean 0%–100% slider per app.
    /// </summary>
    public sealed class AudioControlService
    {
        public static AudioControlService Shared { get; } = new AudioControlService();

        private readonly ConcurrentDictionary<string, ImageSource?> _iconCache = new();
        private bool _usingDdcBridge;

        private AudioControlService() { }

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
                if (enumerator.GetDefaultAudioEndpoint(EDataFlow.eRender, ERole.eMultimedia, out defaultDevice) == 0 &&
                    defaultDevice != null)
                {
                    if (defaultDevice.GetId(out string id) == 0)
                    {
                        defaultId = id ?? "";
                    }
                }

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

                                bool isHdmi = IsMonitorOrHdmiName(friendly);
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
                    bool masterOk = TryReadEndpointMaster(defaultDevice, out int masterVol, out bool isMuted);
                    if (masterOk)
                    {
                        _usingDdcBridge = false;
                        state.MasterVolume = masterVol;
                        state.IsMuted = isMuted;
                        state.UsingDdcVolumeBridge = false;
                    }
                    else if (DisplayControlService.Shared.GetStateSnapshot().SupportsDdc)
                    {
                        _usingDdcBridge = true;
                        state.MasterVolume = DisplayControlService.Shared.GetStateSnapshot().MonitorVolume;
                        state.IsMuted = state.MasterVolume == 0;
                        state.UsingDdcVolumeBridge = true;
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
            if (_usingDdcBridge)
            {
                DisplayControlService.Shared.SetMonitorVolume(clamped);
                return;
            }

            WithDefaultEndpointVolume(ep =>
            {
                float scalar = clamped / 100f;
                ep.SetMasterVolumeLevelScalar(scalar, Guid.Empty);
                if (clamped > 0)
                {
                    ep.SetMute(false, Guid.Empty);
                }
            });
        }

        public void ToggleMasterMute()
        {
            if (_usingDdcBridge)
            {
                int cur = DisplayControlService.Shared.GetStateSnapshot().MonitorVolume;
                DisplayControlService.Shared.SetMonitorVolume(cur > 0 ? 0 : 60);
                return;
            }

            WithDefaultEndpointVolume(ep =>
            {
                if (ep.GetMute(out bool muted) == 0)
                {
                    ep.SetMute(!muted, Guid.Empty);
                }
            });
        }

        public void SetAppVolume(string appKey, int percent)
        {
            int clamped = Math.Clamp(percent, 0, 100);
            float scalar = clamped / 100f;

            ModifyMatchingAppSessions(appKey, simpleVol =>
            {
                simpleVol.SetMasterVolume(scalar, Guid.Empty);
                if (clamped > 0)
                {
                    simpleVol.SetMute(false, Guid.Empty);
                }
            });
        }

        public void ToggleAppMute(string appKey)
        {
            bool? targetMute = null;
            ModifyMatchingAppSessions(appKey, simpleVol =>
            {
                if (targetMute == null)
                {
                    simpleVol.GetMute(out bool cur);
                    targetMute = !cur;
                }
                simpleVol.SetMute(targetMute.Value, Guid.Empty);
            });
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
            catch { }
            finally
            {
                if (ep != null) Marshal.ReleaseComObject(ep);
                if (defaultDevice != null) Marshal.ReleaseComObject(defaultDevice);
                if (enumerator != null) Marshal.ReleaseComObject(enumerator);
            }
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

        private static bool IsMonitorOrHdmiName(string name)
        {
            string l = name.ToLowerInvariant();
            return l.Contains("hdmi") || l.Contains("displayport") || l.Contains("monitor") ||
                   l.Contains("nvidia high definition") || l.Contains("amd high definition") ||
                   l.Contains("intel(r) display audio");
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

        #region WASAPI & IPolicyConfig COM Interop

        private const uint DeviceStateActive = 0x00000001;
        private const uint ClsCtxAll = 23;
        private const uint StgmRead = 0;

        private static readonly PROPERTYKEY PkeyDeviceFriendlyName = new PROPERTYKEY
        {
            fmtid = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"),
            pid = 14
        };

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

        [DllImport("ole32.dll")]
        private static extern int PropVariantClear(ref PROPVARIANT pvar);

        [ComImport, Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
        private class MMDeviceEnumeratorComObject { }

        [ComImport, Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")]
        private class PolicyConfigClientComObject { }

        [ComImport, Guid("A95664D2-9614-4F35-A746-DE8DB63617E6"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IMMDeviceEnumerator
        {
            [PreserveSig] int EnumAudioEndpoints(EDataFlow dataFlow, uint dwStateMask, out IMMDeviceCollection ppDevices);
            [PreserveSig] int GetDefaultAudioEndpoint(EDataFlow dataFlow, ERole role, out IMMDevice ppEndpoint);
            [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string pwstrId, out IMMDevice ppDevice);
            [PreserveSig] int RegisterEndpointNotificationCallback(IntPtr pClient);
            [PreserveSig] int UnregisterEndpointNotificationCallback(IntPtr pClient);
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
            [PreserveSig] int RegisterControlChangeNotify(IntPtr pNotify);
            [PreserveSig] int UnregisterControlChangeNotify(IntPtr pNotify);
            [PreserveSig] int GetChannelCount(out uint pnChannelCount);
            [PreserveSig] int SetMasterVolumeLevel(float fLevelDB, Guid pguidEventContext);
            [PreserveSig] int SetMasterVolumeLevelScalar(float fLevel, Guid pguidEventContext);
            [PreserveSig] int GetMasterVolumeLevel(out float pfLevelDB);
            [PreserveSig] int GetMasterVolumeLevelScalar(out float pfLevel);
            [PreserveSig] int SetChannelVolumeLevel(uint nChannel, float fLevelDB, Guid pguidEventContext);
            [PreserveSig] int SetChannelVolumeLevelScalar(uint nChannel, float fLevel, Guid pguidEventContext);
            [PreserveSig] int GetChannelVolumeLevel(uint nChannel, out float pfLevelDB);
            [PreserveSig] int GetChannelVolumeLevelScalar(uint nChannel, out float pfLevel);
            [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, Guid pguidEventContext);
            [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool pbMute);
        }

        [ComImport, Guid("77AA99A0-1BD6-484F-8BC7-2C654C9A9B6F"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface IAudioSessionManager2
        {
            [PreserveSig] int GetAudioSessionControl(IntPtr audioSessionGuid, uint streamFlags, out IAudioSessionControl sessionControl);
            [PreserveSig] int GetSimpleAudioVolume(IntPtr audioSessionGuid, uint streamFlags, out ISimpleAudioVolume audioVolume);
            [PreserveSig] int GetSessionEnumerator(out IAudioSessionEnumerator sessionEnum);
            [PreserveSig] int RegisterSessionNotification(IntPtr sessionNotification);
            [PreserveSig] int UnregisterSessionNotification(IntPtr sessionNotification);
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
            [PreserveSig] int RegisterAudioSessionNotification(IntPtr newNotifications);
            [PreserveSig] int UnregisterAudioSessionNotification(IntPtr newNotifications);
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
            [PreserveSig] int RegisterAudioSessionNotification(IntPtr newNotifications);
            [PreserveSig] int UnregisterAudioSessionNotification(IntPtr newNotifications);
            [PreserveSig] int GetSessionIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
            [PreserveSig] int GetSessionInstanceIdentifier([MarshalAs(UnmanagedType.LPWStr)] out string pRetVal);
            [PreserveSig] int GetProcessId(out uint pRetVal);
            [PreserveSig] int IsSystemSoundsSession();
            [PreserveSig] int SetDuckingPreference([MarshalAs(UnmanagedType.Bool)] bool optOut);
        }

        [ComImport, Guid("87CE5498-68D6-44E5-9215-6DA47EF883D8"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        private interface ISimpleAudioVolume
        {
            [PreserveSig] int SetMasterVolume(float fLevel, Guid eventContext);
            [PreserveSig] int GetMasterVolume(out float pfLevel);
            [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool bMute, Guid eventContext);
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
