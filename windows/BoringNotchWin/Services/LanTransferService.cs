using System;
using System.Buffers;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Text;
using System.Text.Json;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed partial class LanTransferService : IDisposable
    {
        private const int ChunkSize = 524_288; // 512 KB high-speed LAN streaming chunks
        private const int MaxHeaderBytes = 32_768;
        private const int MaxTextPayloadBytes = 2 * 1024 * 1024;
        private const int MaxHistoryItems = 60;
        private const int MaxConcurrentClients = 16;

        private static readonly JsonSerializerOptions HistoryJsonOpts = new() { WriteIndented = false };
        private static readonly string HistoryStorePath = Path.Combine(AppPaths.LocalDataDir, "transfer_history.json");

        private static readonly HashSet<string> SafePreviewExtensions = new(StringComparer.OrdinalIgnoreCase)
        {
            ".png", ".jpg", ".jpeg", ".webp", ".gif"
        };

        private static readonly HashSet<string> ImageExtensions = new(StringComparer.OrdinalIgnoreCase)
        {
            ".png", ".jpg", ".jpeg", ".webp", ".gif", ".bmp", ".heic", ".heif", ".tif", ".tiff"
        };

        private static readonly HashSet<string> WindowsReservedNames = new(StringComparer.OrdinalIgnoreCase)
        {
            "CON", "PRN", "AUX", "NUL",
            "COM1", "COM2", "COM3", "COM4", "COM5", "COM6", "COM7", "COM8", "COM9",
            "LPT1", "LPT2", "LPT3", "LPT4", "LPT5", "LPT6", "LPT7", "LPT8", "LPT9"
        };

        // Bypass HTTP/SOCKS proxies AND bind directly to physical LAN IPv4 for RFC1918 targets (immune to TUN VPN!)
        private static readonly HttpClient OutgoingHttp = new HttpClient(new SocketsHttpHandler
        {
            UseProxy = false,
            AutomaticDecompression = DecompressionMethods.None,
            ConnectTimeout = TimeSpan.FromSeconds(5),
            PooledConnectionLifetime = TimeSpan.FromMinutes(2),
            ConnectCallback = async (context, ct) =>
            {
                var sock = new Socket(AddressFamily.InterNetwork, SocketType.Stream, ProtocolType.Tcp)
                {
                    NoDelay = true
                };
                try
                {
                    if (LanDiscoveryService.IsPrivateLanIPv4(context.DnsEndPoint.Host))
                    {
                        string localLan = LanDiscoveryService.DetectBestLanIPv4();
                        if (LanDiscoveryService.IsPrivateLanIPv4(localLan) && IPAddress.TryParse(localLan, out var localAddr))
                        {
                            try { sock.Bind(new IPEndPoint(localAddr, 0)); } catch { }
                        }
                    }
                    await sock.ConnectAsync(context.DnsEndPoint.Host, context.DnsEndPoint.Port, ct).ConfigureAwait(false);
                    return new NetworkStream(sock, ownsSocket: true);
                }
                catch
                {
                    sock.Dispose();
                    throw;
                }
            }
        })
        {
            Timeout = Timeout.InfiniteTimeSpan
        };

        public static LanTransferService Shared { get; } = new LanTransferService();

        private sealed class TransferItemRecord
        {
            public string Id { get; set; } = "";
            public string Kind { get; set; } = "receivedFile";
            public string Title { get; set; } = "";
            public string? FilePath { get; set; }
            public long FileSize { get; set; }
            public string? Text { get; set; }
            public string? SenderName { get; set; }
            public string? SenderPlatform { get; set; }
            public double Timestamp { get; set; }
        }

        private readonly object _lock = new();
        private readonly object _saveLock = new();
        private readonly List<TransferItemModel> _items = new();
        private readonly LanDiscoveryService _discovery = new();
        private readonly SemaphoreSlim _clientSlots = new(MaxConcurrentClients, MaxConcurrentClients);

        private TcpListener? _listener;
        private CancellationTokenSource? _cts;
        private CancellationTokenSource? _outgoingCts;
        private int _revision;
        private string _sessionToken = "";

        public bool IsRunning { get; private set; }
        public string ServerIp { get; private set; } = "";
        public int ServerPort { get; private set; }
        public string ServerUrl => (IsRunning && ServerPort > 0)
            ? (string.IsNullOrEmpty(_sessionToken) ? $"http://{ServerIp}:{ServerPort}" : $"http://{ServerIp}:{ServerPort}/?t={_sessionToken}")
            : "";
        public TransferProgressModel? ActiveTransfer { get; private set; }
        public List<DiscoveredPeer> DiscoveredPeers => _discovery.GetPeers();

        public event Action? StateChanged;
        public event Action? TransferProgressChanged;
        public event Action<string>? IncomingToast;

        private LanTransferService()
        {
            LoadHistoryFromDisk();
            _discovery.PeersChanged += _ => StateChanged?.Invoke();
            NetworkChange.NetworkAddressChanged += (_, _) => RefreshNetworkIp();
        }

        public void RefreshNetworkIp()
        {
            if (!IsRunning) return;
            string detected = LanDiscoveryService.DetectBestLanIPv4();
            if (string.IsNullOrWhiteSpace(detected) || detected == ServerIp) return;
            ServerIp = detected;
            lock (_lock) { _revision++; }
            _discovery.UpdateLocalIp(detected);
            StateChanged?.Invoke();
        }

        public void CancelActiveTransfer()
        {
            try { _outgoingCts?.Cancel(); } catch { }
            ActiveTransfer = null;
            TransferProgressChanged?.Invoke();
            StateChanged?.Invoke();
        }

        public bool RemoveItem(string itemId)
        {
            bool removed;
            lock (_lock)
            {
                int before = _items.Count;
                _items.RemoveAll(x => x.Id == itemId);
                removed = _items.Count != before;
                if (removed) _revision++;
            }
            if (removed)
            {
                SaveHistoryToDisk();
                StateChanged?.Invoke();
            }
            return removed;
        }

        private static void CleanupOrphanedPartFiles(string dir)
        {
            try
            {
                foreach (string f in Directory.EnumerateFiles(dir, ".bn_upload_*.part"))
                {
                    try { File.Delete(f); } catch { }
                }
            }
            catch { }
        }

        public List<TransferItemModel> GetItemsSnapshot()
        {
            lock (_lock)
            {
                return _items.ToList();
            }
        }

        public bool StartServer(out string error)
        {
            error = "";
            if (IsRunning) return true;

            int basePort = SettingsService.Shared.Current.TransferPreferredPort;
            if (basePort < 1024 || basePort > 65000) basePort = 18765;

            TcpListener? bound = null;
            int actualPort = 0;

            for (int offset = 0; offset <= 16; offset++)
            {
                int candidate = offset == 16 ? 0 : basePort + offset;
                try
                {
                    var tcp = new TcpListener(IPAddress.Any, candidate);
                    tcp.Start();
                    actualPort = ((IPEndPoint)tcp.LocalEndpoint).Port;
                    bound = tcp;
                    break;
                }
                catch (Exception ex)
                {
                    error = ex.Message;
                }
            }

            if (bound == null || actualPort <= 0)
            {
                if (string.IsNullOrWhiteSpace(error)) error = "无法绑定局域网监听端口";
                return false;
            }

            string saveDir = SettingsService.Shared.EnsureTransferSaveDirectory();
            CleanupOrphanedPartFiles(saveDir);
            string ip = LanDiscoveryService.DetectBestLanIPv4();

            _listener = bound;
            _cts = new CancellationTokenSource();
            _sessionToken = KvmWireConstants.RandomHex(12);
            ServerIp = ip;
            ServerPort = actualPort;
            IsRunning = true;
            lock (_lock) { _revision++; }

            _discovery.Start(ip, actualPort);
            var ct = _cts.Token;
            _ = Task.Run(() => AcceptLoopAsync(bound, ct), ct);

            StateChanged?.Invoke();
            return true;
        }

        public void StopServer()
        {
            IsRunning = false;
            _discovery.Stop();

            try { _outgoingCts?.Cancel(); } catch { }
            try { _cts?.Cancel(); } catch { }
            try { _cts?.Dispose(); } catch { }
            _cts = null;

            try { _listener?.Stop(); } catch { }
            _listener = null;

            ServerPort = 0;
            _sessionToken = "";
            ActiveTransfer = null;
            StateChanged?.Invoke();
        }

        public void RefreshPeersNow()
        {
            if (IsRunning)
            {
                _discovery.SendProbeNow();
            }
        }

        public void OpenSaveDirectory()
        {
            string dir = SettingsService.Shared.EnsureTransferSaveDirectory();
            try
            {
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{dir}\"") { UseShellExecute = true });
            }
            catch { }
        }

        public void ShareLocalFiles(IEnumerable<string> paths)
        {
            bool addedAny = false;
            foreach (string p in paths)
            {
                var resolved = ResolvePathOrZipDirectory(p);
                if (!resolved.HasValue || !File.Exists(resolved.Value.FilePath)) continue;
                var fi = new FileInfo(resolved.Value.FilePath);
                var item = new TransferItemModel
                {
                    Id = Guid.NewGuid().ToString("N"),
                    Kind = "sharedFile",
                    Title = resolved.Value.DisplayName,
                    FilePath = fi.FullName,
                    FileSize = fi.Length,
                    Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
                };
                lock (_lock)
                {
                    _items.RemoveAll(x => x.Kind == "sharedFile" &&
                                          string.Equals(x.FilePath, fi.FullName, StringComparison.OrdinalIgnoreCase));
                    _items.Insert(0, item);
                    TrimHistoryLocked();
                    _revision++;
                }
                addedAny = true;
            }

            if (addedAny)
            {
                SaveHistoryToDisk();
                StateChanged?.Invoke();
            }
        }

        public void ShareLocalText(string text)
        {
            string trimmed = text.Trim();
            if (string.IsNullOrWhiteSpace(trimmed)) return;

            string preview = trimmed.Replace("\r\n", " ").Replace("\n", " ");
            if (preview.Length > 60) preview = preview.Substring(0, 60);

            var item = new TransferItemModel
            {
                Id = Guid.NewGuid().ToString("N"),
                Kind = "sentText",
                Title = preview,
                FileSize = Encoding.UTF8.GetByteCount(trimmed),
                Text = trimmed,
                Timestamp = DateTimeOffset.UtcNow.ToUnixTimeSeconds()
            };

            lock (_lock)
            {
                _items.Insert(0, item);
                TrimHistoryLocked();
                _revision++;
            }
            SaveHistoryToDisk();
            StateChanged?.Invoke();
        }

        public void ClearItems()
        {
            lock (_lock)
            {
                _items.Clear();
                _revision++;
            }
            SaveHistoryToDisk();
            StateChanged?.Invoke();
        }

        private static (string FilePath, string DisplayName, bool IsTempZip)? ResolvePathOrZipDirectory(string path)
        {
            if (File.Exists(path))
                return (path, Path.GetFileName(path), false);
            if (!Directory.Exists(path))
                return null;

            try
            {
                string folderName = new DirectoryInfo(path).Name;
                string safeName = SanitizeFileName(folderName);
                string zipDir = Path.Combine(Path.GetTempPath(), "LingYuTransferZips");
                Directory.CreateDirectory(zipDir);
                string zipPath = Path.Combine(zipDir, $"{Guid.NewGuid():N}_{safeName}.zip");
                ZipFile.CreateFromDirectory(path, zipPath, CompressionLevel.Fastest, includeBaseDirectory: true);
                return (zipPath, $"{safeName}.zip", true);
            }
            catch
            {
                return null;
            }
        }

        private static void AttachPeerAuthHeaders(HttpRequestMessage req, DiscoveredPeer peer)
        {
            try
            {
                var kvmCfg = KvmService.Shared.Config;
                string myPeerId = !string.IsNullOrWhiteSpace(kvmCfg.PeerId)
                    ? kvmCfg.PeerId
                    : SettingsService.Shared.Current.PeerId;
                string? secret = null;
                if (kvmCfg.TrustedPeers.TryGetValue(peer.PeerId, out var matched))
                {
                    secret = matched.Secret;
                }
                else
                {
                    var byIp = kvmCfg.TrustedPeers.Values.FirstOrDefault(t => t.LastIp == peer.Ip);
                    secret = byIp?.Secret ?? (kvmCfg.TrustedPeers.Count == 1 ? kvmCfg.TrustedPeers.Values.First().Secret : null);
                }
                if (!string.IsNullOrWhiteSpace(secret) && !string.IsNullOrWhiteSpace(myPeerId))
                {
                    string ts = DateTimeOffset.UtcNow.ToUnixTimeSeconds().ToString();
                    string auth = KvmWireConstants.HmacSha256Hex(secret, $"LINGYU_TRANSFER:{myPeerId}:{ts}");
                    req.Headers.TryAddWithoutValidation("X-LingYu-Peer-Id", myPeerId);
                    req.Headers.TryAddWithoutValidation("X-LingYu-Timestamp", ts);
                    req.Headers.TryAddWithoutValidation("X-LingYu-Auth", auth);
                }
            }
            catch { }
        }


        public void Dispose() => StopServer();

        private sealed class ProgressStreamContent : HttpContent
        {
            private readonly Stream _source;
            private readonly long _total;
            private readonly Action<long> _onProgress;

            public ProgressStreamContent(Stream source, long total, Action<long> onProgress)
            {
                _source = source;
                _total = total;
                _onProgress = onProgress;
            }

            protected override async Task SerializeToStreamAsync(Stream stream, TransportContext? context)
            {
                byte[] buffer = ArrayPool<byte>.Shared.Rent(ChunkSize);
                try
                {
                    long sent = 0;
                    DateTime lastReport = DateTime.MinValue;
                    int read;
                    while ((read = await _source.ReadAsync(buffer.AsMemory(0, ChunkSize))) > 0)
                    {
                        await stream.WriteAsync(buffer.AsMemory(0, read));
                        sent += read;
                        if ((DateTime.UtcNow - lastReport).TotalMilliseconds >= 120 || sent >= _total)
                        {
                            lastReport = DateTime.UtcNow;
                            _onProgress(sent);
                        }
                    }
                }
                finally
                {
                    ArrayPool<byte>.Shared.Return(buffer);
                }
            }

            protected override bool TryComputeLength(out long length)
            {
                length = _total;
                return true;
            }
        }
    }
}
