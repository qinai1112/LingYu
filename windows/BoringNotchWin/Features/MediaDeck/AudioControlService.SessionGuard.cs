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
    public sealed partial class AudioControlService
    {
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

    }
}
