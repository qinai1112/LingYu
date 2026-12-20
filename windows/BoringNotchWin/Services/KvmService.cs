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
    public enum KvmSessionState
    {
        Idle = 0,
        WaitingBoot = 1,
        ControllingRemote = 2,
        ControlledByRemote = 3
    }

    /// <summary>
    /// Desktop WPF KVM Coordinator (1:1 symmetric partner of macOS KvmManager.swift).
    /// - Connects to LingYuKvmService (--kvm-agent on 127.0.0.1:18770) when installed for full Lock-Screen/UAC support,
    ///   or falls back cleanly to in-process KvmReceiverCore for Portable ZIP builds.
    /// - Zero global mouse/keyboard hooks when idle or when controlled by Mac (anti-cheat / LOL safe).
    /// - Installs WH_MOUSE_LL + WH_KEYBOARD_LL strictly while actively controlling Mac and unhooks immediately on release.
    /// </summary>
    public sealed class KvmService : IDisposable
    {
        public static KvmService Shared { get; } = new KvmService();

        private readonly object _lock = new();
        private KvmConfigData _config;
        private List<KvmDiscoveredPeerRecord> _peers = new();

        // Receiver backend: EITHER local IPC client to --kvm-agent OR in-process fallback receiver
        private TcpClient? _ipcClient;
        private StreamWriter? _ipcWriter;
        private readonly object _ipcWriteLock = new();
        private KvmReceiverCore? _inProcessReceiver;
        private CancellationTokenSource? _lifecycleCts;
        private bool _isStarted;
        private bool _connectedToServiceAgent;

        // Session state
        private KvmSessionState _state = KvmSessionState.Idle;
        private string _activePeerId = "";
        private string _activePeerName = "";

        // Outgoing Host mode (Windows controlling Mac)
        private bool _hostActive;
        private int _hostGen;
        private string _hostTargetPeerId = "";
        private string _hostTargetPeerName = "";
        private string _hostTargetPlatform = "macOS";
        private string _hostTargetIp = "";
        private int _hostTargetTcpPort = KvmWireConstants.TcpPort;
        private int _hostTargetUdpPort = KvmWireConstants.UdpPort;
        private TcpClient? _hostTcp;
        private NetworkStream? _hostStream;
        private KvmSessionCipher? _hostCipher;
        private readonly SemaphoreSlim _hostWriteLock = new(1, 1);
        private Channel<(byte MsgType, byte[] Payload)>? _hostSendChannel;
        private UdpClient? _hostUdp;
        private IPEndPoint? _hostUdpEndpoint;
        private byte[] _hostSessionPrefix = Array.Empty<byte>();
        private uint _hostUdpSeq;
        private float _hostNormX = 0.5f;
        private float _hostNormY = 0.5f;
        private float _hostScreenW = 1920f;
        private float _hostScreenH = 1080f;
        private bool _hostMouseDirty;
        private bool _hostConnected;
        private bool _vcpWriteHooked;
        private int _pendingLinkedSwitchVcp;
        private int _pendingLinkedSwitchGen;
        private bool _pendingLinkedSwitchFailedBeforeConnect;
        private long rtt=-1,clipboardAt,connectedAt;
        public string Diagnostics
        {
            get
            {
                long ms=Interlocked.Read(ref rtt),clip=Interlocked.Read(ref clipboardAt),connected=Interlocked.Read(ref connectedAt);
                string state=IsBeingControlled?"被控中":State==KvmSessionState.ControllingRemote?"主控中":IsActiveSession?"等待连接":"待机";
                string latency=State==KvmSessionState.ControllingRemote && ms>=0?$" · RTT {ms} ms":"";
                string Time(long value)=>value==0?"暂无":new DateTime(value,DateTimeKind.Utc).ToLocalTime().ToString("MM/dd HH:mm:ss");
                return $"{state}{latency} · 最近连接 {Time(connected)} · 剪贴板接收 {Time(clip)}";
            }
        }
        private DateTime _hostLastPongUtc = DateTime.UtcNow;

        // Low-level Hook Thread (ONLY active during Host mode!)
        private Thread? _hookThread;
        private volatile uint _hookThreadId;
        private ManualResetEventSlim? _hookReadyEvent;
        private IntPtr _mouseHook = IntPtr.Zero;
        private IntPtr _kbdHook = IntPtr.Zero;
        private LowLevelHookProc? _mouseHookProc;
        private LowLevelHookProc? _kbdHookProc;
        private int _centerX;
        private int _centerY;
        private readonly List<DateTime> _recentEscTimes = new();
        private Window? _cursorBlankerWindow;

        // Clipboard sync loop-breaker
        private string _lastRemoteClipboardHash = "";

        public event Action? StateChanged;
        public event Action<string>? StatusToast;

        public KvmConfigData Config { get { lock (_lock) return _config; } }
        public KvmSessionState State { get { lock (_lock) return _state; } }
        public string ActivePeerId { get { lock (_lock) return _activePeerId; } }
        public string ActivePeerName { get { lock (_lock) return _activePeerName; } }
        public bool IsUsingLockScreenService { get { lock (_lock) return _connectedToServiceAgent; } }
        public bool IsControllingRemote => State is KvmSessionState.ControllingRemote or KvmSessionState.WaitingBoot;
        public bool IsBeingControlled => State == KvmSessionState.ControlledByRemote;
        public bool IsActiveSession => State != KvmSessionState.Idle;

        public List<KvmDiscoveredPeerRecord> DiscoveredPeers
        {
            get { lock (_lock) return _peers.ToList(); }
        }

        public List<KvmTrustedPeerRecord> TrustedPeers
        {
            get { lock (_lock) return _config.TrustedPeers.Values.OrderBy(p => p.DeviceName, StringComparer.CurrentCultureIgnoreCase).ToList(); }
        }

        public KvmTrustedPeerRecord? PrimaryTargetPeer
        {
            get
            {
                lock (_lock)
                {
                    if (!string.IsNullOrWhiteSpace(_config.PreferredPeerId) &&
                        _config.TrustedPeers.TryGetValue(_config.PreferredPeerId, out var pref))
                    {
                        return pref;
                    }
                    var onlineIds = new HashSet<string>(_peers.Select(p => p.PeerId), StringComparer.OrdinalIgnoreCase);
                    var onlineTrusted = _config.TrustedPeers.Values.FirstOrDefault(p => onlineIds.Contains(p.PeerId));
                    return onlineTrusted ?? _config.TrustedPeers.Values.FirstOrDefault();
                }
            }
        }

        public bool IsPeerOnline(string peerId)
        {
            lock (_lock) return _peers.Any(p => string.Equals(p.PeerId, peerId, StringComparison.OrdinalIgnoreCase));
        }

        public bool IsPeerTrusted(string peerId)
        {
            lock (_lock) return _config.TrustedPeers.ContainsKey(peerId);
        }

        private KvmService()
        {
            _config = KvmConfigStore.Load();
            MirrorDeviceIdentityFromAppSettings();
        }

        private void MirrorDeviceIdentityFromAppSettings()
        {
            try
            {
                var appSettings = SettingsService.Shared.Current;
                bool changed = false;
                if (!string.IsNullOrWhiteSpace(appSettings.PeerId) && _config.PeerId != appSettings.PeerId)
                {
                    _config.PeerId = appSettings.PeerId;
                    changed = true;
                }
                if (!string.IsNullOrWhiteSpace(appSettings.DeviceName) && _config.DeviceName != appSettings.DeviceName)
                {
                    _config.DeviceName = appSettings.DeviceName;
                    changed = true;
                }
                if (changed) KvmConfigStore.Save(_config);
            }
            catch { }
        }

        // MARK: - Lifecycle

        public void StartIfEnabled()
        {
            if (!_vcpWriteHooked)
            {
                _vcpWriteHooked = true;
                DisplayControlService.Shared.VcpWriteCompleted += OnLocalVcpWriteCompleted;
            }
            lock (_lock)
            {
                _config = KvmConfigStore.Load();
                MirrorDeviceIdentityFromAppSettings();
                if (!_config.Enabled)
                {
                    StopInternal();
                    return;
                }
                if (_isStarted) return;
                _isStarted = true;
                _lifecycleCts = new CancellationTokenSource();
            }

            var ct = _lifecycleCts!.Token;
            _ = Task.Run(() => BackendSupervisorLoopAsync(ct), ct);
        }

        public void SaveConfigAndNotify()
        {
            lock (_lock)
            {
                KvmConfigStore.Save(_config);
            }
            SendIpcCommand(new { cmd = "reload_config" });
            _inProcessReceiver?.ReloadConfig();

            if (!_config.Enabled)
            {
                StopControllingRemote();
            }
            else if (!_isStarted)
            {
                StartIfEnabled();
            }
            StateChanged?.Invoke();
        }

        public void RefreshPeersNow()
        {
            SendIpcCommand(new { cmd = "probe_now" });
            _inProcessReceiver?.ProbePeersNow();
        }

        public void NotifyShutdown()
        {
            StopControllingRemote(sendLeave: true);
            if (_connectedToServiceAgent)
            {
                SendIpcCommand(new { cmd = "notify_shutdown" });
            }
            else
            {
                _inProcessReceiver?.NotifyShutdownToController();
            }
        }

        public void Stop()
        {
            lock (_lock)
            {
                StopInternal();
            }
        }

        private void StopInternal()
        {
            _isStarted = false;
            StopControllingRemote(sendLeave: true);
            try { _lifecycleCts?.Cancel(); } catch { }
            try { _lifecycleCts?.Dispose(); } catch { }
            _lifecycleCts = null;

            try { _ipcClient?.Close(); } catch { }
            _ipcClient = null;
            _ipcWriter = null;
            _connectedToServiceAgent = false;

            try { _inProcessReceiver?.Dispose(); } catch { }
            _inProcessReceiver = null;
        }

        public void Dispose() => Stop();

        public void ReleaseForSystemSleepOrLock()
        {
            if (IsControllingRemote)
            {
                StopControllingRemote(sendLeave: true, switchDisplayBackVcp: null);
            }
            else if (IsBeingControlled)
            {
                RequestActiveControllerRelease(0, "sleep");
            }
        }

        public void RefreshAfterWake()
        {
            if (!Config.Enabled) return;
            RefreshPeersNow();
        }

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

        // MARK: - Host Mode (Windows Controlling Remote Mac — On-Demand Low-Level Hooks ONLY While Active!)

        public void StartControllingPeer(KvmTrustedPeerRecord peer, bool waitForBoot = false, bool switchDisplayIfLinked = true)
        {
            if (IsBeingControlled)
            {
                RequestActiveControllerRelease(0, "takeover");
            }

            string targetIp = DiscoveredPeers.FirstOrDefault(p => string.Equals(p.PeerId, peer.PeerId, StringComparison.OrdinalIgnoreCase))?.Ip ?? peer.LastIp;
            if (string.IsNullOrWhiteSpace(targetIp))
            {
                StatusToast?.Invoke("未找到目标设备局域网地址");
                return;
            }

            int physW = Math.Max(800, GetSystemMetrics(0));
            int physH = Math.Max(600, GetSystemMetrics(1));

            int gen;
            bool shouldSwitchDisplay;
            int remoteVcp;
            lock (_lock)
            {
                _hostGen++;
                gen = _hostGen;
                _hostActive = true;
                _hostConnected = false;
                _hostTargetPeerId = peer.PeerId;
                _hostTargetPeerName = peer.DeviceName;
                _hostTargetPlatform = peer.Platform;
                _hostTargetIp = targetIp;
                _hostTargetTcpPort = peer.TcpPort > 0 ? peer.TcpPort : KvmWireConstants.TcpPort;
                _hostTargetUdpPort = peer.UdpPort > 0 ? peer.UdpPort : KvmWireConstants.UdpPort;
                _hostScreenW = physW;
                _hostScreenH = physH;
                _hostNormX = 0.5f;
                _hostNormY = 0.5f;
                _hostMouseDirty = true;
                _state = waitForBoot ? KvmSessionState.WaitingBoot : KvmSessionState.ControllingRemote;
                _activePeerId = peer.PeerId;
                _activePeerName = peer.DeviceName;
                _recentEscTimes.Clear();
                shouldSwitchDisplay = switchDisplayIfLinked && _config.LinkDisplaySwitch;
                remoteVcp = _config.RemoteInputSource;
            }

            if (!waitForBoot)
            {
                StartHostHookCapture();
            }
            else
            {
                StatusToast?.Invoke($"等待 {peer.DeviceName} 开机上线…（上线后自动切屏并接管）");
            }
            StateChanged?.Invoke();

            // When waiting for an offline PC to boot, defer DDC switch until it actually connects (prevents No-Signal bounce-back)!
            if (!waitForBoot && shouldSwitchDisplay && remoteVcp > 0)
            {
                lock (_lock)
                {
                    _pendingLinkedSwitchVcp = remoteVcp;
                    _pendingLinkedSwitchGen = gen;
                    _pendingLinkedSwitchFailedBeforeConnect = false;
                }
                _ = Task.Run(() => DisplayControlService.Shared.SetInputSource(remoteVcp));
            }
            else
            {
                lock (_lock)
                {
                    _pendingLinkedSwitchVcp = 0;
                    _pendingLinkedSwitchGen = gen;
                    _pendingLinkedSwitchFailedBeforeConnect = false;
                }
            }

            _ = Task.Run(() => HostConnectionLoopAsync(gen, peer.Secret, waitForBoot));
        }

        public void StopControllingRemote(bool sendLeave = true, int? switchDisplayBackVcp = null)
        {
            TcpClient? tcp;
            NetworkStream? stream;
            UdpClient? udp;
            Channel<(byte MsgType, byte[] Payload)>? sendCh;
            bool wasActive;

            lock (_lock)
            {
                wasActive = _hostActive;
                _hostGen++;
                _hostActive = false;
                _hostConnected = false;
                tcp = _hostTcp; _hostTcp = null;
                stream = _hostStream; _hostStream = null;
                sendCh = _hostSendChannel; _hostSendChannel = null;
                udp = _hostUdp; _hostUdp = null;
                _hostUdpEndpoint = null;
                _hostSessionPrefix = Array.Empty<byte>();
                _hostMouseDirty = false;
                _pendingLinkedSwitchVcp = 0;
                _pendingLinkedSwitchFailedBeforeConnect = false;
                if (wasActive && _state is KvmSessionState.ControllingRemote or KvmSessionState.WaitingBoot)
                {
                    _state = KvmSessionState.Idle;
                    _activePeerId = "";
                    _activePeerName = "";
                }
            }

            KvmSessionCipher? cipher;
            lock (_lock)
            {
                cipher = _hostCipher;
                _hostCipher = null;
            }

            StopHostHookCapture();
            try { sendCh?.Writer.TryComplete(); } catch { }

            if (wasActive) StateChanged?.Invoke();

            // Send LEAVE_CONTROL + close sockets off the UI thread (never block WPF Dispatcher!)
            _ = Task.Run(async () =>
            {
                bool leaveSent = false;
                if (sendLeave && stream != null)
                {
                    try
                    {
                        byte[] leavePayload = (switchDisplayBackVcp.HasValue && switchDisplayBackVcp.Value > 0)
                            ? JsonSerializer.SerializeToUtf8Bytes(new { switchDisplayVcp = switchDisplayBackVcp.Value })
                            : Array.Empty<byte>();
                        using var sendCts = new CancellationTokenSource(350);
                        leaveSent = await KvmWireConstants.SendSessionFrameAsync(
                            stream, KvmWireConstants.MsgLeaveControl, leavePayload, cipher, _hostWriteLock, sendCts.Token
                        ).ConfigureAwait(false);
                    }
                    catch { }
                }
                try { tcp?.Close(); } catch { }
                try { udp?.Close(); } catch { }
                try { cipher?.Dispose(); } catch { }

                // Only run local fallback DDC switch if peer did NOT receive LEAVE_CONTROL (avoids dual-end I2C clash)
                if (!leaveSent && switchDisplayBackVcp.HasValue && switchDisplayBackVcp.Value > 0)
                {
                    DisplayControlService.Shared.SetInputSource(switchDisplayBackVcp.Value);
                }
            });
        }

        private async Task HostConnectionLoopAsync(int generation, string secret, bool waitForBoot)
        {
            int attempt = 0;
            DateTime bootDeadlineUtc = DateTime.UtcNow.AddSeconds(180); // Exact 3-minute wall-clock deadline
            while (true)
            {
                string peerId, peerName, ip;
                int tcpPort, udpPort;
                KvmConfigData cfg;
                lock (_lock)
                {
                    if (!_hostActive || _hostGen != generation) return;
                    peerId = _hostTargetPeerId;
                    peerName = _hostTargetPeerName;
                    var live = _peers.FirstOrDefault(p => string.Equals(p.PeerId, peerId, StringComparison.OrdinalIgnoreCase));
                    ip = live?.Ip ?? _hostTargetIp;
                    tcpPort = live?.TcpPort ?? _hostTargetTcpPort;
                    udpPort = live?.UdpPort ?? _hostTargetUdpPort;
                    cfg = _config;
                }

                attempt++;
                TcpClient? tcp = null;
                UdpClient? udp = null;
                KvmSessionCipher? cipher = null;
                try
                {
                    tcp = new TcpClient { NoDelay = true };
                    using var connCts = new CancellationTokenSource(TimeSpan.FromSeconds(2));
                    await tcp.ConnectAsync(ip, tcpPort, connCts.Token).ConfigureAwait(false);
                    using var stream = tcp.GetStream();

                    using var hsCts = new CancellationTokenSource(TimeSpan.FromSeconds(4));
                    var chFrame = await KvmWireConstants.ReadFrameAsync(stream, hsCts.Token).ConfigureAwait(false);
                    if (chFrame == null || chFrame.Value.MsgType != KvmWireConstants.MsgChallenge)
                        throw new IOException("No challenge");

                    using var chDoc = JsonDocument.Parse(chFrame.Value.Payload);
                    string nonce = chDoc.RootElement.GetProperty("nonce").GetString() ?? "";

                    string clientNonce = KvmWireConstants.RandomHex(16);
                    string hmac = KvmWireConstants.HmacSha256Hex(secret, $"LINGYU_KVM_AUTH:{nonce}:{cfg.PeerId}");
                    byte[] authBytes = JsonSerializer.SerializeToUtf8Bytes(new
                    {
                        peerId = cfg.PeerId,
                        deviceName = cfg.DeviceName,
                        platform = "Windows",
                        hmac,
                        role = "control",
                        clientNonce,
                        enc = "aes-256-gcm"
                    });
                    if (!await KvmWireConstants.SendFrameAsync(stream, KvmWireConstants.MsgAuth, authBytes, _hostWriteLock, hsCts.Token).ConfigureAwait(false))
                        throw new IOException("Auth send failed");

                    var resFrame = await KvmWireConstants.ReadFrameAsync(stream, hsCts.Token).ConfigureAwait(false);
                    if (resFrame == null || resFrame.Value.MsgType != KvmWireConstants.MsgAuthResult)
                        throw new IOException("Auth result missing");

                    using var resDoc = JsonDocument.Parse(resFrame.Value.Payload);
                    bool ok = resDoc.RootElement.TryGetProperty("ok", out var okEl) && okEl.GetBoolean();
                    if (!ok)
                    {
                        string reason = resDoc.RootElement.TryGetProperty("reason", out var rEl) ? (rEl.GetString() ?? "鉴权失败") : "鉴权失败";
                        StatusToast?.Invoke(reason);
                        StopControllingRemote(sendLeave: false);
                        return;
                    }

                    string token = resDoc.RootElement.TryGetProperty("sessionToken", out var tokEl) ? (tokEl.GetString() ?? "") : "";
                    if (token.Length < 16)
                        throw new IOException("Invalid session token");

                    // Mutual server authentication check when peer supports serverHmac (v4.2+)
                    if (resDoc.RootElement.TryGetProperty("serverHmac", out var shEl) && shEl.ValueKind == JsonValueKind.String)
                    {
                        string serverHmac = shEl.GetString() ?? "";
                        string expectedServerHmac = KvmWireConstants.HmacSha256Hex(secret, $"LINGYU_KVM_SERVER_AUTH:{nonce}:{clientNonce}:{token}");
                        if (!KvmWireConstants.ConstantTimeEquals(expectedServerHmac, serverHmac))
                        {
                            StatusToast?.Invoke("安全校验失败：目标主机身份验证未通过，已中断连接");
                            StopControllingRemote(sendLeave: false);
                            return;
                        }
                    }

                    bool useEnc = resDoc.RootElement.TryGetProperty("enc", out var encEl) && encEl.GetString() == "aes-256-gcm";
                    if (useEnc)
                    {
                        cipher = new KvmSessionCipher(KvmWireConstants.DeriveSessionKey(secret, nonce, clientNonce), isHost: true);
                    }

                    int remoteUdpPort = resDoc.RootElement.TryGetProperty("udpPort", out var upEl) && upEl.TryGetInt32(out int upv) ? upv : udpPort;
                    byte[] prefix = Convert.FromHexString(token)[..8];

                    udp = new UdpClient();
                    try { udp.Client.SetSocketOption(SocketOptionLevel.IP, SocketOptionName.TypeOfService, 0xB8); } catch { }
                    var udpEp = new IPEndPoint(IPAddress.Parse(ip), remoteUdpPort);

                    byte[] enterBytes = JsonSerializer.SerializeToUtf8Bytes(new
                    {
                        mapCmdToCtrl = cfg.MapCmdToCtrl,
                        invertScroll = cfg.InvertScroll
                    });
                    await KvmWireConstants.SendSessionFrameAsync(stream, KvmWireConstants.MsgEnterControl, enterBytes, cipher, _hostWriteLock, CancellationToken.None).ConfigureAwait(false);

                    var sendCh = Channel.CreateUnbounded<(byte MsgType, byte[] Payload)>(
                        new UnboundedChannelOptions { SingleReader = true, SingleWriter = false });

                    bool autoSwitchOnBoot;
                    int bootRemoteVcp;
                    int fallbackPeerSwitchVcp = 0;
                    lock (_lock)
                    {
                        if (!_hostActive || _hostGen != generation)
                        {
                            tcp.Close();
                            udp.Close();
                            cipher?.Dispose();
                            return;
                        }
                        _hostTcp = tcp;
                        _hostStream = stream;
                        _hostCipher = cipher;
                        _hostSendChannel = sendCh;
                        _hostUdp = udp;
                        _hostUdpEndpoint = udpEp;
                        _hostSessionPrefix = prefix;
                        _hostUdpSeq = 0;
                        if (resDoc.RootElement.TryGetProperty("screenW", out var swEl) && swEl.TryGetInt32(out int rw) && rw >= 640 &&
                            resDoc.RootElement.TryGetProperty("screenH", out var shEl2) && shEl2.TryGetInt32(out int rh) && rh >= 480)
                        {
                            _hostScreenW = rw;
                            _hostScreenH = rh;
                        }
                        if (resDoc.RootElement.TryGetProperty("cursorNormX", out var cxEl) && cxEl.TryGetSingle(out float cnx) &&
                            resDoc.RootElement.TryGetProperty("cursorNormY", out var cyEl) && cyEl.TryGetSingle(out float cny) &&
                            cnx >= 0f && cnx <= 1f && cny >= 0f && cny <= 1f)
                        {
                            _hostNormX = cnx;
                            _hostNormY = cny;
                            _hostMouseDirty = false;
                        }
                        // Persist verified IP after mutual auth succeeds
                        if (_config.TrustedPeers.TryGetValue(peerId, out var tRec) && tRec.LastIp != ip)
                        {
                            tRec.LastIp = ip;
                            KvmConfigStore.Save(_config);
                        }
                        _hostConnected = true;
                        Interlocked.Exchange(ref rtt,-1);
                        Interlocked.Exchange(ref connectedAt,DateTime.UtcNow.Ticks);
                        _hostLastPongUtc = DateTime.UtcNow;
                        _state = KvmSessionState.ControllingRemote;
                        autoSwitchOnBoot = waitForBoot && _config.LinkDisplaySwitch;
                        bootRemoteVcp = _config.RemoteInputSource;
                        if (_pendingLinkedSwitchFailedBeforeConnect && _pendingLinkedSwitchGen == generation && _pendingLinkedSwitchVcp > 0)
                        {
                            fallbackPeerSwitchVcp = _pendingLinkedSwitchVcp;
                            _pendingLinkedSwitchVcp = 0;
                            _pendingLinkedSwitchFailedBeforeConnect = false;
                        }
                    }
                    if (waitForBoot)
                    {
                        StartHostHookCapture();
                    }
                    StateChanged?.Invoke();
                    if (fallbackPeerSwitchVcp > 0)
                    {
                        byte[] swPayload = JsonSerializer.SerializeToUtf8Bytes(new { switchDisplayVcp = fallbackPeerSwitchVcp });
                        EnqueueHostTcpFrame(KvmWireConstants.MsgSwitchDisplay, swPayload);
                        StatusToast?.Invoke("本机 DDC 切屏失败，已请求对方协助切换；连按 3 次 Esc 可归还键鼠");
                    }
                    if (autoSwitchOnBoot && bootRemoteVcp > 0)
                    {
                        int v = bootRemoteVcp;
                        lock (_lock)
                        {
                            _pendingLinkedSwitchVcp = v;
                            _pendingLinkedSwitchGen = generation;
                            _pendingLinkedSwitchFailedBeforeConnect = false;
                        }
                        _ = Task.Run(() => DisplayControlService.Shared.SetInputSource(v));
                    }
                    string encTag = cipher != null ? "（已加密）" : "";
                    StatusToast?.Invoke(waitForBoot ? $"已自动连接并接管 {peerName} 键鼠{encTag}" : $"已接管 {peerName} 键鼠{encTag}");

                    using var sessionCts = new CancellationTokenSource();
                    var sendTask = Task.Run(() => HostTcpSendLoopAsync(sendCh, stream, cipher, sessionCts.Token), sessionCts.Token);
                    var flushTask = Task.Run(() => HostUdpFlushLoopAsync(generation, sessionCts.Token), sessionCts.Token);
                    var hbTask = Task.Run(() => HostHeartbeatLoopAsync(generation, stream, cipher, sessionCts.Token), sessionCts.Token);

                    try
                    {
                        while (true)
                        {
                            using var readCts = new CancellationTokenSource(TimeSpan.FromSeconds(7));
                            var frame = await KvmWireConstants.ReadSessionFrameAsync(stream, cipher, readCts.Token).ConfigureAwait(false);
                            if (frame == null) break;

                            switch (frame.Value.MsgType)
                            {
                                case KvmWireConstants.MsgPong:
                                    lock (_lock) _hostLastPongUtc = DateTime.UtcNow;
                                    if(frame.Value.Payload.Length==8)
                                    {
                                        long sent=System.Buffers.Binary.BinaryPrimitives.ReadInt64BigEndian(frame.Value.Payload);
                                        long elapsed=DateTimeOffset.UtcNow.ToUnixTimeMilliseconds()-sent;
                                        if(elapsed is >=0 and <60000)Interlocked.Exchange(ref rtt,elapsed);
                                    }
                                    break;
                                case KvmWireConstants.MsgClipboardText:
                                    ApplyRemoteClipboardText(Encoding.UTF8.GetString(frame.Value.Payload));
                                    break;
                                case KvmWireConstants.MsgReleaseRequest:
                                    int vcp = 0;
                                    string reason = "remote";
                                    try
                                    {
                                        using var rd = JsonDocument.Parse(frame.Value.Payload);
                                        if (rd.RootElement.TryGetProperty("switchDisplayVcp", out var v) && v.TryGetInt32(out int vi)) vcp = vi;
                                        if (rd.RootElement.TryGetProperty("reason", out var rs)) reason = rs.GetString() ?? "remote";
                                    }
                                    catch { }
                                    sessionCts.Cancel();
                                    HandleReleaseHostRequest(vcp, reason);
                                    return;
                            }
                        }
                    }
                    finally
                    {
                        sessionCts.Cancel();
                        try { sendCh.Writer.TryComplete(); } catch { }
                        try { await Task.WhenAny(sendTask, Task.Delay(100)).ConfigureAwait(false); } catch { }
                        try { await Task.WhenAny(flushTask, Task.Delay(100)).ConfigureAwait(false); } catch { }
                        try { await Task.WhenAny(hbTask, Task.Delay(100)).ConfigureAwait(false); } catch { }
                    }

                    bool stillActive;
                    lock (_lock) stillActive = _hostActive && _hostGen == generation;
                    if (stillActive)
                    {
                        StatusToast?.Invoke($"与 {peerName} 连接断开 · 已归还本机键鼠");
                        StopControllingRemote(sendLeave: false);
                    }
                    return;
                }
                catch
                {
                    try { tcp?.Close(); } catch { }
                    try { udp?.Close(); } catch { }
                    try { cipher?.Dispose(); } catch { }
                }

                if (!waitForBoot && attempt >= 2)
                {
                    StatusToast?.Invoke($"无法连接 {peerName}（请确认对方灵屿在线）");
                    StopControllingRemote(sendLeave: false);
                    return;
                }
                if (waitForBoot && DateTime.UtcNow >= bootDeadlineUtc)
                {
                    StatusToast?.Invoke($"等待 {peerName} 上线超时（已等 3 分钟）· 已取消等待");
                    StopControllingRemote(sendLeave: false);
                    return;
                }
                await Task.Delay(500).ConfigureAwait(false);
            }
        }

        private async Task HostTcpSendLoopAsync(Channel<(byte MsgType, byte[] Payload)> ch, NetworkStream stream, KvmSessionCipher? cipher, CancellationToken ct)
        {
            try
            {
                await foreach (var item in ch.Reader.ReadAllAsync(ct).ConfigureAwait(false))
                {
                    if (!await KvmWireConstants.SendSessionFrameAsync(stream, item.MsgType, item.Payload, cipher, _hostWriteLock, ct).ConfigureAwait(false))
                        break;
                }
            }
            catch { }
        }

        private void EnqueueHostTcpFrame(byte msgType, byte[] payload)
        {
            Channel<(byte MsgType, byte[] Payload)>? ch;
            lock (_lock) ch = _hostConnected ? _hostSendChannel : null;
            ch?.Writer.TryWrite((msgType, payload));
        }

        private async Task HostUdpFlushLoopAsync(int generation, CancellationToken ct)
        {
            byte[] plainPkt = new byte[24];
            while (!ct.IsCancellationRequested)
            {
                try { await Task.Delay(6, ct).ConfigureAwait(false); }
                catch { break; }

                float nx, ny;
                uint seq;
                UdpClient? udp;
                IPEndPoint? ep;
                NetworkStream? tcpStream;
                KvmSessionCipher? cipher;
                byte[] prefix;

                lock (_lock)
                {
                    if (!_hostActive || _hostGen != generation || !_hostConnected) break;
                    if (!_hostMouseDirty) continue;
                    _hostMouseDirty = false;
                    nx = _hostNormX;
                    ny = _hostNormY;
                    _hostUdpSeq++;
                    seq = _hostUdpSeq;
                    udp = _hostUdp;
                    ep = _hostUdpEndpoint;
                    tcpStream = _hostStream;
                    cipher = _hostCipher;
                    prefix = _hostSessionPrefix;
                }

                if (udp != null && ep != null && prefix.Length == 8)
                {
                    try
                    {
                        if (cipher != null)
                        {
                            byte[]? encPkt = cipher.SealUdpMouse(prefix, seq, nx, ny);
                            if (encPkt != null)
                            {
                                udp.Send(encPkt, encPkt.Length, ep);
                                continue;
                            }
                        }
                        else
                        {
                            Buffer.BlockCopy(prefix, 0, plainPkt, 0, 8);
                            plainPkt[8] = 0x02; // Normalized absolute [0..1]
                            plainPkt[9] = (byte)((seq >> 24) & 0xFF);
                            plainPkt[10] = (byte)((seq >> 16) & 0xFF);
                            plainPkt[11] = (byte)((seq >> 8) & 0xFF);
                            plainPkt[12] = (byte)(seq & 0xFF);
                            WriteBEFloat(nx, plainPkt, 13);
                            WriteBEFloat(ny, plainPkt, 17);
                            udp.Send(plainPkt, plainPkt.Length, ep);
                            continue;
                        }
                    }
                    catch { }
                }

                if (tcpStream != null)
                {
                    byte[] payload = new byte[8];
                    WriteBEFloat(nx, payload, 0);
                    WriteBEFloat(ny, payload, 4);
                    await KvmWireConstants.SendSessionFrameAsync(tcpStream, KvmWireConstants.MsgMouseMoveAbsTcp, payload, cipher, _hostWriteLock, ct).ConfigureAwait(false);
                }
            }
        }

        private async Task HostHeartbeatLoopAsync(int generation, NetworkStream stream, KvmSessionCipher? cipher, CancellationToken ct)
        {
            while (!ct.IsCancellationRequested)
            {
                try { await Task.Delay(1500, ct).ConfigureAwait(false); }
                catch { break; }

                DateTime lastPong;
                lock (_lock)
                {
                    if (!_hostActive || _hostGen != generation || !_hostConnected) break;
                    lastPong = _hostLastPongUtc;
                }

                if ((DateTime.UtcNow - lastPong).TotalSeconds > 6.5)
                {
                    StatusToast?.Invoke("连接心跳超时 · 已自动归还本机键鼠");
                    StopControllingRemote(sendLeave: false);
                    break;
                }

                long ms = DateTimeOffset.UtcNow.ToUnixTimeMilliseconds();
                byte[] ts = new byte[8];
                for (int i = 0; i < 8; i++) ts[i] = (byte)((ms >> ((7 - i) * 8)) & 0xFF);
                await KvmWireConstants.SendSessionFrameAsync(stream, KvmWireConstants.MsgPing, ts, cipher, _hostWriteLock, ct).ConfigureAwait(false);
            }
        }

        private static void WriteBEFloat(float value, byte[] buf, int offset)
        {
            uint bits = BitConverter.SingleToUInt32Bits(value);
            buf[offset] = (byte)((bits >> 24) & 0xFF);
            buf[offset + 1] = (byte)((bits >> 16) & 0xFF);
            buf[offset + 2] = (byte)((bits >> 8) & 0xFF);
            buf[offset + 3] = (byte)(bits & 0xFF);
        }

        // MARK: - On-Demand Win32 Low-Level Hooks (INSTALLED ONLY WHILE CONTROLLING MAC, ZERO HOOKS OTHERWISE!)

        private void StartHostHookCapture()
        {
            StopHostHookCapture();

            int physW = GetSystemMetrics(0); // SM_CXSCREEN (physical pixels)
            int physH = GetSystemMetrics(1); // SM_CYSCREEN (physical pixels)
            _centerX = Math.Max(200, physW / 2);
            _centerY = Math.Max(200, physH / 2);

            // Transparent topmost cursor-hiding overlay so pinned cursor stays invisible at any DPI scale
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                try
                {
                    _cursorBlankerWindow?.Close();
                    _cursorBlankerWindow = new Window
                    {
                        WindowStyle = WindowStyle.None,
                        AllowsTransparency = true,
                        Background = new SolidColorBrush(Color.FromArgb(1, 0, 0, 0)),
                        Topmost = true,
                        ShowInTaskbar = false,
                        ShowActivated = false,
                        ResizeMode = ResizeMode.NoResize,
                        Left = SystemParameters.VirtualScreenLeft,
                        Top = SystemParameters.VirtualScreenTop,
                        Width = SystemParameters.VirtualScreenWidth,
                        Height = SystemParameters.VirtualScreenHeight,
                        Cursor = Cursors.None
                    };
                    _cursorBlankerWindow.Show();
                }
                catch { }
            });

            _hookReadyEvent?.Dispose();
            _hookReadyEvent = new ManualResetEventSlim(false);
            _hookThread = new Thread(RunHookMessageLoop)
            {
                IsBackground = true,
                Name = "LingYuKvmHostHooks",
                Priority = ThreadPriority.Highest
            };
            _hookThread.Start();
            // Wait briefly for message queue creation so an immediate StopHostHookCapture never loses WM_QUIT
            _hookReadyEvent.Wait(250);
        }

        private void StopHostHookCapture()
        {
            var ready = _hookReadyEvent;
            if (ready != null && !ready.IsSet && _hookThread?.IsAlive == true)
            {
                ready.Wait(150);
            }
            uint tid = _hookThreadId;
            if (tid != 0)
            {
                for (int i = 0; i < 3; i++)
                {
                    if (PostThreadMessage(tid, WM_QUIT, IntPtr.Zero, IntPtr.Zero)) break;
                    Thread.Sleep(15);
                }
            }
            var thread = _hookThread;
            _hookThread = null;
            if (thread != null && thread.IsAlive)
            {
                // Avoid blocking WPF UI thread: join asynchronously if on UI thread
                if (Application.Current?.Dispatcher.CheckAccess() == true)
                {
                    _ = Task.Run(() =>
                    {
                        try { thread.Join(500); } catch { }
                        ForceUnhookIfLeaked();
                    });
                }
                else
                {
                    try { thread.Join(500); } catch { }
                    ForceUnhookIfLeaked();
                }
            }
            else
            {
                ForceUnhookIfLeaked();
            }
            _hookThreadId = 0;

            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                try { _cursorBlankerWindow?.Close(); } catch { }
                _cursorBlankerWindow = null;
            });
        }

        private void ForceUnhookIfLeaked()
        {
            IntPtr mh = Interlocked.Exchange(ref _mouseHook, IntPtr.Zero);
            if (mh != IntPtr.Zero) { try { UnhookWindowsHookEx(mh); } catch { } }
            IntPtr kh = Interlocked.Exchange(ref _kbdHook, IntPtr.Zero);
            if (kh != IntPtr.Zero) { try { UnhookWindowsHookEx(kh); } catch { } }
        }

        private void RunHookMessageLoop()
        {
            // Force Win32 message queue creation BEFORE publishing _hookThreadId and BEFORE installing hooks!
            PeekMessageW(out _, IntPtr.Zero, 0, 0, 0);
            _hookThreadId = GetCurrentThreadId();
            _hookReadyEvent?.Set();

            bool activeNow;
            lock (_lock) activeNow = _hostActive;
            if (!activeNow)
            {
                _hookThreadId = 0;
                return;
            }

            _mouseHookProc = MouseHookCallback;
            _kbdHookProc = KeyboardHookCallback;

            IntPtr hMod = GetModuleHandleW(null);
            _mouseHook = SetWindowsHookExW(WH_MOUSE_LL, _mouseHookProc, hMod, 0);
            _kbdHook = SetWindowsHookExW(WH_KEYBOARD_LL, _kbdHookProc, hMod, 0);

            SetCursorPos(_centerX, _centerY);

            while (GetMessageW(out MSG msg, IntPtr.Zero, 0, 0) > 0)
            {
                TranslateMessage(ref msg);
                DispatchMessageW(ref msg);
            }

            ForceUnhookIfLeaked();
            _hookThreadId = 0;
        }

        private IntPtr MouseHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0 && _hostActive)
            {
                var info = Marshal.PtrToStructure<MSLLHOOKSTRUCT>(lParam);
                if ((info.flags & LLMHF_INJECTED) != 0 || info.dwExtraInfo == KvmWireConstants.SyntheticExtraInfo)
                {
                    return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
                }

                int msg = wParam.ToInt32();
                if (msg == WM_MOUSEMOVE)
                {
                    int dx = info.pt.x - _centerX;
                    int dy = info.pt.y - _centerY;
                    if (dx != 0 || dy != 0)
                    {
                        lock (_lock)
                        {
                            if (_hostConnected)
                            {
                                float cdx = Math.Clamp(dx, -180, 180);
                                float cdy = Math.Clamp(dy, -180, 180);
                                _hostNormX = Math.Clamp(_hostNormX + cdx / _hostScreenW, 0f, 1f);
                                _hostNormY = Math.Clamp(_hostNormY + cdy / _hostScreenH, 0f, 1f);
                                _hostMouseDirty = true;
                            }
                        }
                        SetCursorPos(_centerX, _centerY);
                    }
                    return (IntPtr)1;
                }

                bool connected;
                bool invScroll;
                bool targetIsMac;
                lock (_lock)
                {
                    connected = _hostConnected;
                    invScroll = _config.InvertScroll;
                    targetIsMac = string.Equals(_hostTargetPlatform, "macOS", StringComparison.OrdinalIgnoreCase);
                }

                if (connected)
                {
                    switch (msg)
                    {
                        case WM_LBUTTONDOWN: SendMouseButtonAsync(0, true); break;
                        case WM_LBUTTONUP: SendMouseButtonAsync(0, false); break;
                        case WM_RBUTTONDOWN: SendMouseButtonAsync(1, true); break;
                        case WM_RBUTTONUP: SendMouseButtonAsync(1, false); break;
                        case WM_MBUTTONDOWN: SendMouseButtonAsync(2, true); break;
                        case WM_MBUTTONUP: SendMouseButtonAsync(2, false); break;
                        case WM_XBUTTONDOWN:
                        case WM_XBUTTONUP:
                            int xBtn = (int)((info.mouseData >> 16) & 0xFFFF);
                            SendMouseButtonAsync((byte)(xBtn == 1 ? 3 : 4), msg == WM_XBUTTONDOWN);
                            break;
                        case WM_MOUSEWHEEL:
                        case WM_MOUSEHWHEEL:
                            short delta = unchecked((short)((info.mouseData >> 16) & 0xFFFF));
                            int sign = (invScroll && targetIsMac) ? -1 : 1;
                            int dyW = msg == WM_MOUSEWHEEL ? delta * sign : 0;
                            int dxW = msg == WM_MOUSEHWHEEL ? delta * sign : 0;
                            SendMouseWheelAsync(dyW, dxW);
                            break;
                    }
                }
                return (IntPtr)1; // Swallowed!
            }
            return CallNextHookEx(_mouseHook, nCode, wParam, lParam);
        }

        private IntPtr KeyboardHookCallback(int nCode, IntPtr wParam, IntPtr lParam)
        {
            if (nCode >= 0 && _hostActive)
            {
                var info = Marshal.PtrToStructure<KBDLLHOOKSTRUCT>(lParam);
                if ((info.flags & LLKHF_INJECTED) != 0 || info.dwExtraInfo == KvmWireConstants.SyntheticExtraInfo)
                {
                    return CallNextHookEx(_kbdHook, nCode, wParam, lParam);
                }

                int msg = wParam.ToInt32();
                bool isDown = msg is WM_KEYDOWN or WM_SYSKEYDOWN;
                bool isUp = msg is WM_KEYUP or WM_SYSKEYUP;
                if (!isDown && !isUp) return (IntPtr)1;

                int vk = (int)info.vkCode;

                // Emergency escape hatch: triple-press Esc within 900ms reclaims local Windows immediately!
                if (vk == 0x1B && isDown)
                {
                    var now = DateTime.UtcNow;
                    bool triggered;
                    int? backVcp;
                    lock (_lock)
                    {
                        _recentEscTimes.RemoveAll(t => (now - t).TotalMilliseconds > 900);
                        _recentEscTimes.Add(now);
                        triggered = _recentEscTimes.Count >= 3;
                        if (triggered) _recentEscTimes.Clear();
                        backVcp = _config.LinkDisplaySwitch ? _config.LocalInputSource : null;
                    }
                    if (triggered)
                    {
                        _ = Task.Run(() =>
                        {
                            StatusToast?.Invoke("已触发连按 3 次 Esc 紧急逃生 · 归还本机控制");
                            StopControllingRemote(sendLeave: true, switchDisplayBackVcp: backVcp);
                        });
                        return (IntPtr)1;
                    }
                }

                bool connected;
                bool mapCmd;
                bool targetIsMac;
                lock (_lock)
                {
                    connected = _hostConnected;
                    mapCmd = _config.MapCmdToCtrl;
                    targetIsMac = string.Equals(_hostTargetPlatform, "macOS", StringComparison.OrdinalIgnoreCase);
                }

                if (connected && KvmHidMap.VkToHid.TryGetValue(vk, out ushort rawHid))
                {
                    ushort hid = KvmHidMap.RemapHidCrossPlatform(rawHid, mapCmd && targetIsMac);
                    byte[] payload = { (byte)((hid >> 8) & 0xFF), (byte)(hid & 0xFF), (byte)(isDown ? 1 : 0), 0 };
                    EnqueueHostTcpFrame(KvmWireConstants.MsgKeyEvent, payload);
                }
                return (IntPtr)1; // Swallowed!
            }
            return CallNextHookEx(_kbdHook, nCode, wParam, lParam);
        }

        private void SendMouseButtonAsync(byte button, bool isDown)
        {
            byte[] payload = { button, (byte)(isDown ? 1 : 0) };
            EnqueueHostTcpFrame(KvmWireConstants.MsgMouseButton, payload);
        }

        private void SendMouseWheelAsync(int dy, int dx)
        {
            byte[] payload =
            {
                (byte)((dy >> 24) & 0xFF), (byte)((dy >> 16) & 0xFF), (byte)((dy >> 8) & 0xFF), (byte)(dy & 0xFF),
                (byte)((dx >> 24) & 0xFF), (byte)((dx >> 16) & 0xFF), (byte)((dx >> 8) & 0xFF), (byte)(dx & 0xFF)
            };
            EnqueueHostTcpFrame(KvmWireConstants.MsgMouseWheel, payload);
        }

        // MARK: - Win32 Low-Level Hook P/Invoke

        private const int WH_KEYBOARD_LL = 13;
        private const int WH_MOUSE_LL = 14;
        private const int WM_QUIT = 0x0012;
        private const int WM_KEYDOWN = 0x0100;
        private const int WM_KEYUP = 0x0101;
        private const int WM_SYSKEYDOWN = 0x0104;
        private const int WM_SYSKEYUP = 0x0105;
        private const int WM_MOUSEMOVE = 0x0200;
        private const int WM_LBUTTONDOWN = 0x0201;
        private const int WM_LBUTTONUP = 0x0202;
        private const int WM_RBUTTONDOWN = 0x0204;
        private const int WM_RBUTTONUP = 0x0205;
        private const int WM_MBUTTONDOWN = 0x0207;
        private const int WM_MBUTTONUP = 0x0208;
        private const int WM_MOUSEWHEEL = 0x020A;
        private const int WM_XBUTTONDOWN = 0x020B;
        private const int WM_XBUTTONUP = 0x020C;
        private const int WM_MOUSEHWHEEL = 0x020E;
        private const uint LLMHF_INJECTED = 0x00000001;
        private const uint LLKHF_INJECTED = 0x00000010;

        private delegate IntPtr LowLevelHookProc(int nCode, IntPtr wParam, IntPtr lParam);

        [StructLayout(LayoutKind.Sequential)]
        private struct POINT { public int x; public int y; }

        [StructLayout(LayoutKind.Sequential)]
        private struct MSLLHOOKSTRUCT
        {
            public POINT pt;
            public uint mouseData;
            public uint flags;
            public uint time;
            public UIntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct KBDLLHOOKSTRUCT
        {
            public uint vkCode;
            public uint scanCode;
            public uint flags;
            public uint time;
            public UIntPtr dwExtraInfo;
        }

        [StructLayout(LayoutKind.Sequential)]
        private struct MSG
        {
            public IntPtr hwnd;
            public uint message;
            public IntPtr wParam;
            public IntPtr lParam;
            public uint time;
            public POINT pt;
        }

        [DllImport("user32.dll", SetLastError = true)]
        private static extern IntPtr SetWindowsHookExW(int idHook, LowLevelHookProc lpfn, IntPtr hMod, uint dwThreadId);

        [DllImport("user32.dll", SetLastError = true)]
        private static extern bool UnhookWindowsHookEx(IntPtr hhk);

        [DllImport("user32.dll")]
        private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

        [DllImport("user32.dll")]
        private static extern bool SetCursorPos(int X, int Y);

        [DllImport("user32.dll")]
        private static extern int GetSystemMetrics(int nIndex);

        [DllImport("user32.dll")]
        private static extern int GetMessageW(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax);

        [DllImport("user32.dll")]
        private static extern bool PeekMessageW(out MSG lpMsg, IntPtr hWnd, uint wMsgFilterMin, uint wMsgFilterMax, uint wRemoveMsg);

        [DllImport("user32.dll")]
        private static extern bool TranslateMessage(ref MSG lpMsg);

        [DllImport("user32.dll")]
        private static extern IntPtr DispatchMessageW(ref MSG lpMsg);

        [DllImport("user32.dll")]
        private static extern bool PostThreadMessage(uint idThread, uint Msg, IntPtr wParam, IntPtr lParam);

        [DllImport("kernel32.dll")]
        private static extern uint GetCurrentThreadId();

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
        private static extern IntPtr GetModuleHandleW(string? lpModuleName);
    }
}
