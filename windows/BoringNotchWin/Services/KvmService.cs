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

    public sealed partial class KvmService : IDisposable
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

    }
}
