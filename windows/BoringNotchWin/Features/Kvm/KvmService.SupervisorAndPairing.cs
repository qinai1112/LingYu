using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Channels;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Input;
using System.Windows.Media;

namespace BoringNotchWin.Services
{
    public sealed partial class KvmService
    {
        // MARK: - Backend Supervisor (Prefers --kvm-agent Lock-Screen Service, falls back to in-process)

        private async Task BackendSupervisorLoopAsync(CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                // 1) Try attaching to --kvm-agent IPC (127.0.0.1:18770)
                if (await TryRunIpcClientSessionAsync(ct).ConfigureAwait(false))
                {
                    if (ct.IsCancellationRequested) break;
                    await Task.Delay(1200, ct).ConfigureAwait(false);
                    continue;
                }

                // 2) Service agent not running -> ensure in-process fallback receiver is running
                EnsureInProcessReceiverStarted();

                // Re-probe for service agent periodically (e.g. if user installs lock-screen service from Settings)
                try
                {
                    await Task.Delay(4000, ct).ConfigureAwait(false);
                    if (ct.IsCancellationRequested) break;
                    using var probe = new TcpClient();
                    var connTask = probe.ConnectAsync(IPAddress.Loopback, KvmWireConstants.LocalIpcPort);
                    if (await Task.WhenAny(connTask, Task.Delay(250, ct)).ConfigureAwait(false) == connTask && probe.Connected)
                    {
                        // Service agent just came up -> yield ports cleanly and attach to it!
                        StopInProcessReceiver();
                    }
                }
                catch { }
            }

            StopInProcessReceiver();
        }

        private async Task<bool> TryRunIpcClientSessionAsync(CancellationToken ct)
        {
            TcpClient? tcp = null;
            try
            {
                tcp = new TcpClient();
                var connTask = tcp.ConnectAsync(IPAddress.Loopback, KvmWireConstants.LocalIpcPort);
                if (await Task.WhenAny(connTask, Task.Delay(350, ct)).ConfigureAwait(false) != connTask || !tcp.Connected)
                {
                    tcp.Dispose();
                    return false;
                }

                StopInProcessReceiver();
                tcp.NoDelay = true;
                using var stream = tcp.GetStream();
                using var reader = new StreamReader(stream, Encoding.UTF8);
                using var writer = new StreamWriter(stream, Encoding.UTF8) { AutoFlush = true };

                // Authenticate against --kvm-agent IPC using per-boot random token
                string ipcToken = KvmLockScreenHost.ReadIpcToken();
                lock (_ipcWriteLock)
                {
                    writer.WriteLine(JsonSerializer.Serialize(new { cmd = "auth", token = ipcToken }));
                }

                lock (_lock)
                {
                    _ipcClient = tcp;
                    _ipcWriter = writer;
                    _connectedToServiceAgent = true;
                }
                StateChanged?.Invoke();

                while (!ct.IsCancellationRequested)
                {
                    string? line = await reader.ReadLineAsync(ct).ConfigureAwait(false);
                    if (line == null) break;
                    HandleIpcEventJson(line);
                }
                return true;
            }
            catch
            {
                return _connectedToServiceAgent;
            }
            finally
            {
                lock (_lock)
                {
                    if (_ipcClient == tcp)
                    {
                        _ipcClient = null;
                        _ipcWriter = null;
                        _connectedToServiceAgent = false;
                        if (_state == KvmSessionState.ControlledByRemote)
                        {
                            _state = KvmSessionState.Idle;
                            _activePeerId = "";
                            _activePeerName = "";
                        }
                    }
                }
                try { tcp?.Dispose(); } catch { }
                StateChanged?.Invoke();
            }
        }

        private void EnsureInProcessReceiverStarted()
        {
            lock (_lock)
            {
                if (_inProcessReceiver != null || _connectedToServiceAgent) return;
                var rec = new KvmReceiverCore(isServiceAgent: false);
                rec.PeersChanged += peers =>
                {
                    lock (_lock) _peers = peers;
                    StateChanged?.Invoke();
                };
                rec.ControlledStateChanged += (pid, name) =>
                {
                    UpdateControlledByState(pid, name);
                };
                rec.PairPromptRequested += args => ShowPairPromptOnUi(args, isIpc: false);
                rec.RemoteClipboardReceived += ApplyRemoteClipboardText;
                rec.ReleaseLocalHostRequested += (vcp, reason) => HandleReleaseHostRequest(vcp, reason);
                rec.ToastMessage += msg => StatusToast?.Invoke(msg);
                rec.ConfigUpdated += () =>
                {
                    lock (_lock) _config = KvmConfigStore.Load();
                    StateChanged?.Invoke();
                };
                _inProcessReceiver = rec;
                rec.Start();
            }
            StateChanged?.Invoke();
        }

        private void StopInProcessReceiver()
        {
            KvmReceiverCore? rec;
            lock (_lock)
            {
                rec = _inProcessReceiver;
                _inProcessReceiver = null;
            }
            try { rec?.Dispose(); } catch { }
        }

        private void SendIpcCommand(object payload)
        {
            StreamWriter? writer;
            lock (_lock) writer = _ipcWriter;
            if (writer == null) return;
            try
            {
                string line = JsonSerializer.Serialize(payload);
                lock (_ipcWriteLock)
                {
                    writer.WriteLine(line);
                }
            }
            catch { }
        }

        private void HandleIpcEventJson(string json)
        {
            try
            {
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                string ev = root.TryGetProperty("ev", out var e) ? (e.GetString() ?? "") : "";
                switch (ev)
                {
                    case "hello":
                    case "peers":
                        if (root.TryGetProperty("peers", out var pEl))
                        {
                            var list = JsonSerializer.Deserialize<List<KvmDiscoveredPeerRecord>>(pEl.GetRawText(),
                                new JsonSerializerOptions { PropertyNameCaseInsensitive = true }) ?? new();
                            lock (_lock) _peers = list;
                        }
                        if (ev == "hello")
                        {
                            string cPid = root.TryGetProperty("controlledPeerId", out var cp) ? (cp.GetString() ?? "") : "";
                            string cName = root.TryGetProperty("controlledPeerName", out var cn) ? (cn.GetString() ?? "") : "";
                            UpdateControlledByState(cPid, cName);
                        }
                        StateChanged?.Invoke();
                        break;

                    case "controlled":
                        string pid = root.TryGetProperty("peerId", out var p) ? (p.GetString() ?? "") : "";
                        string name = root.TryGetProperty("peerName", out var n) ? (n.GetString() ?? "") : "";
                        UpdateControlledByState(pid, name);
                        break;

                    case "pair_prompt":
                        ShowPairPromptOnUi(new KvmPairPromptArgs
                        {
                            RequestId = root.GetProperty("requestId").GetString() ?? "",
                            PeerId = root.GetProperty("peerId").GetString() ?? "",
                            DeviceName = root.GetProperty("deviceName").GetString() ?? "Mac",
                            Platform = root.GetProperty("platform").GetString() ?? "macOS",
                            Pin = root.GetProperty("pin").GetString() ?? "",
                            Secret = root.GetProperty("secret").GetString() ?? ""
                        }, isIpc: true);
                        break;

                    case "clipboard":
                        string text = root.TryGetProperty("text", out var t) ? (t.GetString() ?? "") : "";
                        ApplyRemoteClipboardText(text);
                        break;

                    case "release_host":
                        int vcp = root.TryGetProperty("switchDisplayVcp", out var v) ? v.GetInt32() : 0;
                        string reason = root.TryGetProperty("reason", out var r) ? (r.GetString() ?? "remote") : "remote";
                        HandleReleaseHostRequest(vcp, reason);
                        break;

                    case "toast":
                        string msg = root.TryGetProperty("message", out var m) ? (m.GetString() ?? "") : "";
                        if (!string.IsNullOrEmpty(msg)) StatusToast?.Invoke(msg);
                        break;

                    case "config_updated":
                        lock (_lock) _config = KvmConfigStore.Load();
                        StateChanged?.Invoke();
                        break;
                }
            }
            catch { }
        }

        private void UpdateControlledByState(string peerId, string peerName)
        {
            lock (_lock)
            {
                if (!string.IsNullOrEmpty(peerId))
                {
                    _state = KvmSessionState.ControlledByRemote;
                    _activePeerId = peerId;
                    _activePeerName = peerName;
                    Interlocked.Exchange(ref connectedAt,DateTime.UtcNow.Ticks);
                }
                else if (_state == KvmSessionState.ControlledByRemote)
                {
                    _state = KvmSessionState.Idle;
                    _activePeerId = "";
                    _activePeerName = "";
                }
            }
            StateChanged?.Invoke();
        }

        private void HandleReleaseHostRequest(int switchDisplayVcp, string reason)
        {
            // Always send LEAVE_CONTROL confirmation so both ends converge to Idle in 0ms!
            StopControllingRemote(sendLeave: true, switchDisplayBackVcp: switchDisplayVcp > 0 ? switchDisplayVcp : null);
            if (reason == "shutdown")
            {
                StatusToast?.Invoke("对方已关机 · 键鼠与显示器已自动切回本机");
            }
            else if (reason != "takeover")
            {
                StatusToast?.Invoke("已切回本机键鼠控制");
            }
        }

        // MARK: - Pairing Confirmation & Request

        private void ShowPairPromptOnUi(KvmPairPromptArgs args, bool isIpc)
        {
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                // Default button is MessageBoxResult.No so typing Enter/Space NEVER approves a rogue LAN peer!
                var res = MessageBox.Show(
                    $"设备「{args.DeviceName}」（{args.Platform}）请求建立跨机键鼠信任配对。\n\n" +
                    $"6 位核对码：{args.Pin}\n\n" +
                    $"⚠️ 为防误按回车，默认选项为「否（拒绝）」。仅确认是本人设备后再点「是」。",
                    "灵屿跨机键鼠 · 配对请求",
                    MessageBoxButton.YesNo,
                    MessageBoxImage.Warning,
                    MessageBoxResult.No,
                    MessageBoxOptions.DefaultDesktopOnly);

                bool approved = res == MessageBoxResult.Yes;
                if (isIpc)
                {
                    SendIpcCommand(new { cmd = "pair_reply", requestId = args.RequestId, approved });
                }
                else
                {
                    _inProcessReceiver?.ResolvePairPrompt(args.RequestId, approved);
                }
            });
        }

        public async Task<(bool Ok, string Message)> PairWithPeerAsync(KvmDiscoveredPeerRecord peer)
        {
            string pin = Random.Shared.Next(100000, 999999).ToString();
            string secret = KvmWireConstants.RandomHex(32);
            StatusToast?.Invoke($"配对请求已发往 {peer.DeviceName} · 核对码 {pin}");

            try
            {
                using var tcp = new TcpClient { NoDelay = true };
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(4));
                await tcp.ConnectAsync(peer.Ip, peer.TcpPort, cts.Token).ConfigureAwait(false);
                using var stream = tcp.GetStream();
                var wLock = new SemaphoreSlim(1, 1);

                using var waitCts = new CancellationTokenSource(TimeSpan.FromSeconds(48));
                var challenge = await KvmWireConstants.ReadFrameAsync(stream, waitCts.Token).ConfigureAwait(false);
                if (challenge == null || challenge.Value.MsgType != KvmWireConstants.MsgChallenge)
                    return (false, "握手失败");

                KvmConfigData cfg;
                lock (_lock) cfg = _config;

                byte[] reqBytes = JsonSerializer.SerializeToUtf8Bytes(new
                {
                    peerId = cfg.PeerId,
                    deviceName = cfg.DeviceName,
                    platform = "Windows",
                    secret,
                    pin
                });
                if (!await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgPairRequest, reqBytes, wLock, waitCts.Token).ConfigureAwait(false))
                    return (false, "发送配对请求失败");

                var reply = await KvmWireConstants.ReadFrameAsync(stream, waitCts.Token).ConfigureAwait(false);
                if (reply == null || reply.Value.MsgType != KvmWireConstants.MsgAuthResult)
                    return (false, "等待对方确认超时");

                using var doc = JsonDocument.Parse(reply.Value.Payload);
                bool ok = doc.RootElement.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
                if (!ok)
                {
                    string reason = doc.RootElement.TryGetProperty("reason", out var rEl) ? (rEl.GetString() ?? "对方拒绝了配对") : "对方拒绝了配对";
                    StatusToast?.Invoke(reason);
                    return (false, reason);
                }

                lock (_lock)
                {
                    _config.TrustedPeers[peer.PeerId] = new KvmTrustedPeerRecord
                    {
                        PeerId = peer.PeerId,
                        DeviceName = peer.DeviceName,
                        Platform = peer.Platform,
                        LastIp = peer.Ip,
                        TcpPort = peer.TcpPort,
                        UdpPort = peer.UdpPort,
                        Secret = secret
                    };
                    _config.PreferredPeerId = peer.PeerId;
                    KvmConfigStore.Save(_config);
                }
                SendIpcCommand(new { cmd = "reload_config" });
                _inProcessReceiver?.ReloadConfig();
                StateChanged?.Invoke();
                StatusToast?.Invoke($"已成功配对 {peer.DeviceName}");
                return (true, $"已成功配对 {peer.DeviceName}");
            }
            catch (Exception ex)
            {
                string err = $"配对失败：{ex.Message}";
                StatusToast?.Invoke(err);
                return (false, err);
            }
        }

        public void RemoveTrustedPeer(string peerId)
        {
            lock (_lock)
            {
                _config.TrustedPeers.Remove(peerId);
                if (string.Equals(_config.PreferredPeerId, peerId, StringComparison.OrdinalIgnoreCase))
                {
                    _config.PreferredPeerId = _config.TrustedPeers.Keys.FirstOrDefault() ?? "";
                }
                KvmConfigStore.Save(_config);
            }
            SendIpcCommand(new { cmd = "reload_config" });
            _inProcessReceiver?.ReloadConfig();
            StateChanged?.Invoke();
        }

        public void SetPreferredPeer(string peerId)
        {
            lock (_lock)
            {
                _config.PreferredPeerId = peerId;
                KvmConfigStore.Save(_config);
            }
            StateChanged?.Invoke();
        }

        private void OnLocalVcpWriteCompleted(byte vcpCode, bool ok, uint win32Error)
        {
            if (vcpCode != DisplayControlService.VcpCodeInputSource) return;

            int vcpToRelay = 0;
            bool sendNow = false;
            lock (_lock)
            {
                if (_pendingLinkedSwitchVcp <= 0 || !_hostActive || _hostGen != _pendingLinkedSwitchGen)
                    return;
                if (ok)
                {
                    _pendingLinkedSwitchVcp = 0;
                    _pendingLinkedSwitchFailedBeforeConnect = false;
                    return;
                }
                vcpToRelay = _pendingLinkedSwitchVcp;
                if (_hostConnected)
                {
                    _pendingLinkedSwitchVcp = 0;
                    _pendingLinkedSwitchFailedBeforeConnect = false;
                    sendNow = true;
                }
                else
                {
                    _pendingLinkedSwitchFailedBeforeConnect = true;
                }
            }

            if (sendNow && vcpToRelay > 0)
            {
                byte[] payload = JsonSerializer.SerializeToUtf8Bytes(new { switchDisplayVcp = vcpToRelay });
                EnqueueHostTcpFrame(KvmWireConstants.MsgSwitchDisplay, payload);
                string hint = DisplayControlService.DescribeDdcError(win32Error);
                string detail = string.IsNullOrEmpty(hint) ? "" : $"（{hint}）";
                StatusToast?.Invoke($"本机 DDC 切屏失败{detail}，已请求对方协助切换；连按 3 次 Esc 可归还键鼠");
            }
        }

        // MARK: - User Actions & Display Input Switch Linkage

        /// <summary>
        /// Pure Start action — called ONLY by explicit "接管" / "配对" buttons (never confused with Release!).
        /// </summary>
        public void StartPrimaryControl()
        {
            if (State != KvmSessionState.Idle) return;

            var target = PrimaryTargetPeer;
            if (target != null)
            {
                StartControllingPeer(target, waitForBoot: !IsPeerOnline(target.PeerId), switchDisplayIfLinked: true);
                return;
            }

            var firstDiscovered = DiscoveredPeers.FirstOrDefault();
            if (firstDiscovered != null)
            {
                _ = PairWithPeerAsync(firstDiscovered);
                return;
            }

            StatusToast?.Invoke("未发现可配对的局域网灵屿设备");
            RefreshPeersNow();
        }

        /// <summary>
        /// Pure Release action — called by every "归还 / 释放" button. Can NEVER accidentally re-engage control!
        /// </summary>
        public void ReleaseControlOnly()
        {
            var cur = State;
            var cfg = Config;
            if (cur == KvmSessionState.WaitingBoot)
            {
                // Still waiting for remote PC to boot — display hasn't switched away yet, cancel cleanly!
                StopControllingRemote(sendLeave: false, switchDisplayBackVcp: null);
                return;
            }
            if (cur == KvmSessionState.ControllingRemote)
            {
                int? backVcp = cfg.LinkDisplaySwitch ? cfg.LocalInputSource : null;
                StopControllingRemote(sendLeave: true, switchDisplayBackVcp: backVcp);
                return;
            }
            if (cur == KvmSessionState.ControlledByRemote)
            {
                // If local Windows DDC input write already failed in this session, ask peer (e.g. Mac IOAVService) to switch back immediately.
                bool preferPeerSwitch = cfg.LinkDisplaySwitch && cfg.RemoteInputSource > 0 && DisplayControlService.Shared.InputWriteKnownFailing;
                RequestActiveControllerRelease(preferPeerSwitch ? cfg.RemoteInputSource : 0, "user_button");
                if (cfg.LinkDisplaySwitch && cfg.RemoteInputSource > 0 && !preferPeerSwitch)
                {
                    int targetVcp = cfg.RemoteInputSource;
                    _ = Task.Run(() => DisplayControlService.Shared.SetInputSource(targetVcp));
                }
            }
        }

        public void RequestActiveControllerRelease(int switchDisplayVcp, string reason)
        {
            // Immediately transition local UI to Idle in 0ms while sending RELEASE_REQUEST to remote!
            bool wasControlled;
            lock (_lock)
            {
                wasControlled = _state == KvmSessionState.ControlledByRemote;
                if (wasControlled)
                {
                    _state = KvmSessionState.Idle;
                    _activePeerId = "";
                    _activePeerName = "";
                }
            }
            if (_connectedToServiceAgent)
            {
                SendIpcCommand(new { cmd = "release_remote", switchDisplayVcp, reason });
            }
            else if (_inProcessReceiver != null)
            {
                _ = _inProcessReceiver.SendReleaseToActiveControllerAsync(switchDisplayVcp, reason);
            }
            if (wasControlled) StateChanged?.Invoke();
        }

        /// <summary>
        /// Called automatically when user clicks HDMI 1 / HDMI 2 / DP in Windows MediaDeckView!
        /// </summary>
        public void HandleDisplayInputSelected(int targetVcp)
        {
            KvmConfigData cfg;
            lock (_lock) cfg = _config;
            if (!cfg.Enabled || !cfg.LinkDisplaySwitch) return;

            if (targetVcp == cfg.LocalInputSource)
            {
                if (IsControllingRemote)
                {
                    StopControllingRemote(sendLeave: true);
                }
                else if (IsBeingControlled)
                {
                    RequestActiveControllerRelease(0, "display_switch");
                }
                return;
            }

            // Remember target remote input source (e.g. HDMI 1 for Mac)
            lock (_lock)
            {
                if (_config.RemoteInputSource != targetVcp)
                {
                    _config.RemoteInputSource = targetVcp;
                    KvmConfigStore.Save(_config);
                }
            }

            // Switching monitor away from Windows (e.g. clicking HDMI 1 to return to Mac!)
            if (IsBeingControlled)
            {
                // Mac was controlling Windows -> immediately tell Mac to reclaim its own mouse & keyboard!
                RequestActiveControllerRelease(0, "display_switch");
                return;
            }

            // Windows was NOT being controlled -> hand Windows keyboard/mouse to paired Mac (monitor DDC is already switching)
            var target = PrimaryTargetPeer;
            if (target != null && IsPeerOnline(target.PeerId))
            {
                StartControllingPeer(target, waitForBoot: false, switchDisplayIfLinked: false);
            }
        }

        // MARK: - Clipboard Sync

        public void OnLocalClipboardUpdated()
        {
            if (!IsActiveSession) return;
            KvmConfigData cfg;
            lock (_lock) cfg = _config;
            if (!cfg.Enabled || !cfg.SyncClipboard) return;

            try
            {
                // Skip password-manager concealed / excluded clipboard items
                if (Clipboard.ContainsData("ExcludeClipboardContentFromMonitorProcessing") ||
                    Clipboard.ContainsData("Clipboard Viewer Ignore"))
                {
                    return;
                }
                if (!Clipboard.ContainsText()) return;
                string text = Clipboard.GetText();
                if (string.IsNullOrWhiteSpace(text)) return;
                string hash = KvmWireConstants.Sha256Hex(text);
                if (hash == _lastRemoteClipboardHash)
                {
                    // Clear echo-suppression once observed so re-copying the same text later still syncs
                    _lastRemoteClipboardHash = "";
                    return;
                }
                _lastRemoteClipboardHash = "";

                if (IsControllingRemote && _hostConnected)
                {
                    byte[] utf8 = Encoding.UTF8.GetBytes(text);
                    if (utf8.Length <= 512 * 1024)
                    {
                        EnqueueHostTcpFrame(KvmWireConstants.MsgClipboardText, utf8);
                    }
                }
                else if (IsBeingControlled)
                {
                    if (_connectedToServiceAgent)
                    {
                        SendIpcCommand(new { cmd = "send_clipboard", text });
                    }
                    else if (_inProcessReceiver != null)
                    {
                        _ = _inProcessReceiver.SendClipboardToActiveControllerAsync(text);
                    }
                }
            }
            catch { }
        }

        private void ApplyRemoteClipboardText(string text)
        {
            if (string.IsNullOrEmpty(text)) return;
            KvmConfigData cfg;
            lock (_lock) cfg = _config;
            if (!cfg.SyncClipboard) return;

            _lastRemoteClipboardHash = KvmWireConstants.Sha256Hex(text);
            Application.Current?.Dispatcher.BeginInvoke(async () =>
            {
                for (int attempt = 0; attempt < 5; attempt++)
                {
                    try
                    {
                        Clipboard.SetText(text);
                        Interlocked.Exchange(ref clipboardAt,DateTime.UtcNow.Ticks);
                        return;
                    }
                    catch
                    {
                        await Task.Delay(20);
                    }
                }
            });
        }

    }
}
