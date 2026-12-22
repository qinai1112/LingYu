using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;

namespace BoringNotchWin.Services
{
    internal sealed partial class KvmReceiverCore : IDisposable
    {
        private readonly bool _isServiceAgent;
        private readonly object _stateLock = new();
        private readonly ConcurrentDictionary<string, KvmDiscoveredPeerRecord> _peers = new();
        private readonly ConcurrentDictionary<string, TaskCompletionSource<bool>> _pendingPairReplies = new();

        private KvmConfigData _config;
        private CancellationTokenSource? _cts;
        private UdpClient? _discoveryUdp;
        private TcpListener? _tcpListener;
        private UdpClient? _udpMouseRecv;

        // Active incoming controller session (remote peer controlling THIS Windows PC)
        private TcpClient? _activeClient;
        private NetworkStream? _activeStream;
        private KvmSessionCipher? _activeCipher;
        private string _activeRemoteIp = "";
        private readonly SemaphoreSlim _activeWriteLock = new(1, 1);
        private string _controlledByPeerId = "";
        private string _controlledByPeerName = "";
        private byte[] _activeUdpPrefix = Array.Empty<byte>();
        private uint _lastUdpSeq;
        private bool _isRunning;
        private bool _isPairPromptInFlight;
        private readonly Dictionary<string, DateTime> _pairCooldownByIp = new();
        private DateTime _lastProbeReplyUtc = DateTime.MinValue;

        // Dedicated desktop-aware SendInput worker thread (owns NO windows so SetThreadDesktop always succeeds!)
        private readonly ConcurrentQueue<Action> _injectQueue = new();
        private readonly AutoResetEvent _injectSignal = new(false);
        private volatile bool _injectStopRequested;
        private Thread? _injectThread;
        private readonly HashSet<ushort> _heldHidKeys = new();
        private uint _heldButtonMask;
        private float _accumDx;
        private float _accumDy;
        private readonly object _absMouseLock = new();
        private float _curNormX = 0.5f;
        private float _curNormY = 0.5f;
        private float _targetNormX = 0.5f;
        private float _targetNormY = 0.5f;
        private bool _hasAbsTarget;
        private bool _absInitialized;
        private DateTime _lastDesktopSwitchCheck = DateTime.MinValue;
        private DateTime _lastMouseMoveUtc = DateTime.MinValue;
        private IntPtr _currentDesktopHandle = IntPtr.Zero;

        public event Action<List<KvmDiscoveredPeerRecord>>? PeersChanged;
        public event Action<string, string>? ControlledStateChanged; // (peerId, peerName) — empty when idle
        public event Action<KvmPairPromptArgs>? PairPromptRequested;
        public event Action<string>? RemoteClipboardReceived;
        public event Action<int, string>? ReleaseLocalHostRequested; // (switchDisplayVcp, reason)
        public event Action<string>? ToastMessage;
        public event Action? ConfigUpdated;

        public bool IsLockScreenCapable => _isServiceAgent;
        public string ControlledByPeerId { get { lock (_stateLock) return _controlledByPeerId; } }
        public string ControlledByPeerName { get { lock (_stateLock) return _controlledByPeerName; } }

        public KvmReceiverCore(bool isServiceAgent)
        {
            _isServiceAgent = isServiceAgent;
            _config = KvmConfigStore.Load();
        }

        public void ReloadConfig()
        {
            lock (_stateLock)
            {
                _config = KvmConfigStore.Load();
            }
            ConfigUpdated?.Invoke();
        }

        public List<KvmDiscoveredPeerRecord> GetPeersSnapshot()
        {
            double cutoff = DateTimeOffset.UtcNow.ToUnixTimeSeconds() - 11;
            foreach (var kv in _peers.ToArray())
            {
                if (kv.Value.LastSeenUnix < cutoff)
                {
                    _peers.TryRemove(kv.Key, out _);
                }
            }
            return _peers.Values.OrderBy(p => p.DeviceName, StringComparer.CurrentCultureIgnoreCase).ToList();
        }

        public void Start()
        {
            lock (_stateLock)
            {
                if (_isRunning) return;
                _isRunning = true;
                _config = KvmConfigStore.Load();
                _cts = new CancellationTokenSource();
            }

            StartInjectorThread();
            var ct = _cts!.Token;
            _ = Task.Run(() => RunDiscoveryAsync(ct), ct);
            _ = Task.Run(() => RunTcpServerAsync(ct), ct);
            _ = Task.Run(() => RunUdpMouseReceiverAsync(ct), ct);
        }

        public void Stop()
        {
            lock (_stateLock)
            {
                if (!_isRunning) return;
                _isRunning = false;
            }

            try { SendDiscoveryBeacon("bye"); } catch { }
            try { _cts?.Cancel(); } catch { }
            try { _discoveryUdp?.Close(); } catch { }
            try { _tcpListener?.Stop(); } catch { }
            try { _udpMouseRecv?.Close(); } catch { }
            try { _activeClient?.Close(); } catch { }

            EnqueueInject(ReleaseAllHeldInputsOnInjectorThread);
            _injectStopRequested = true;
            try { _injectSignal.Set(); } catch { }
            try { _injectThread?.Join(500); } catch { }

            try { _cts?.Dispose(); } catch { }
            _cts = null;
        }

        public void ProbePeersNow()
        {
            try
            {
                SendDiscoveryBeacon("probe");
                SendDiscoveryBeacon("announce");
            }
            catch { }
        }

        public void ResolvePairPrompt(string requestId, bool approved)
        {
            if (_pendingPairReplies.TryRemove(requestId, out var tcs))
            {
                tcs.TrySetResult(approved);
            }
        }

        public async Task<bool> SendReleaseToActiveControllerAsync(int switchDisplayVcp, string reason)
        {
            TcpClient? client;
            NetworkStream? stream;
            bool wasControlled;
            KvmSessionCipher? cipher;
            lock (_stateLock)
            {
                client = _activeClient;
                stream = _activeStream;
                cipher = _activeCipher;
                wasControlled = !string.IsNullOrEmpty(_controlledByPeerId);
                _activeClient = null;
                _activeStream = null;
                _activeCipher = null;
                _activeRemoteIp = "";
                _controlledByPeerId = "";
                _controlledByPeerName = "";
                _activeUdpPrefix = Array.Empty<byte>();
            }
            bool ok = false;
            if (stream != null)
            {
                byte[] payload = JsonSerializer.SerializeToUtf8Bytes(new { switchDisplayVcp, reason });
                ok = await KvmWireConstants.SendSessionFrameAsync(stream, KvmWireConstants.MsgReleaseRequest, payload, cipher, _activeWriteLock, CancellationToken.None).ConfigureAwait(false);
                try { await stream.FlushAsync().ConfigureAwait(false); } catch { }
            }
            try { client?.Close(); } catch { }
            try { cipher?.Dispose(); } catch { }
            EnqueueInject(ReleaseAllHeldInputsOnInjectorThread);
            if (wasControlled)
            {
                ControlledStateChanged?.Invoke("", "");
            }
            return ok;
        }

        public async Task SendClipboardToActiveControllerAsync(string text)
        {
            if (string.IsNullOrEmpty(text)) return;
            byte[] utf8 = Encoding.UTF8.GetBytes(text);
            if (utf8.Length > 512 * 1024) return;
            NetworkStream? stream;
            KvmSessionCipher? cipher;
            lock (_stateLock)
            {
                stream = _activeStream;
                cipher = _activeCipher;
            }
            if (stream == null) return;
            await KvmWireConstants.SendSessionFrameAsync(stream, KvmWireConstants.MsgClipboardText, utf8, cipher, _activeWriteLock, CancellationToken.None).ConfigureAwait(false);
        }

        public void NotifyShutdownToController()
        {
            try
            {
                int vcp = 0;
                lock (_stateLock)
                {
                    if (_config.LinkDisplaySwitch && _config.RemoteInputSource > 0)
                        vcp = _config.RemoteInputSource;
                }
                SendReleaseToActiveControllerAsync(vcp, "shutdown").GetAwaiter().GetResult();
            }
            catch { }
        }

    }
}
