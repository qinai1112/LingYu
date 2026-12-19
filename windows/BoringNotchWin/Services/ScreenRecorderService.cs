using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Views;
using NAudio.CoreAudioApi;
using NAudio.Wave;
using Drawing = System.Drawing;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Windows Phase 3 Hardware-Accelerated Screen Recorder & Video Trim Engine:
    /// - Automatic GPU hardware encoder probing: AMD AMF (h264_amf) -> NVIDIA NVENC (h264_nvenc) -> Intel QSV (h264_qsv) -> CPU x264
    /// - High-FPS DXGI Desktop Duplication (ddagrab up to 144fps) with automatic gdigrab fallback
    /// - Native WASAPI System Loopback Audio + Microphone capture via NAudio.Wasapi (zero virtual audio drivers!)
    /// - Zero-hook click-highlight ripple overlay + zero-desktop-clutter %LocalAppData%\BoringNotch\Recordings storage
    /// - Standalone FFmpeg trim & demo export (HD MP4 / Compressed WeChat MP4 / 15fps HD GIF)
    /// </summary>
    public sealed class ScreenRecorderService : IDisposable
    {

        private static readonly Regex DurationRegex = new(@"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)", RegexOptions.Compiled);
        private static readonly Regex TimeRegex = new(@"time=(\d+):(\d+):(\d+(?:\.\d+)?)", RegexOptions.Compiled);

        public static ScreenRecorderService Shared { get; } = new ScreenRecorderService();

        private sealed class SilentWaveProvider : IWaveProvider
        {
            public WaveFormat WaveFormat { get; }
            public SilentWaveProvider(WaveFormat waveFormat) => WaveFormat = waveFormat;
            public int Read(byte[] buffer, int offset, int count)
            {
                Array.Clear(buffer, offset, count);
                return count;
            }
        }

        private readonly List<RecordingItem> _items = new();
        private readonly object _audioLock = new();
        private readonly object _syncClockLock = new();

        private Process? _ffmpegProc;
        private WasapiLoopbackCapture? _sysAudioCap;
        private WasapiOut? _sysAudioKeepAlive;
        private WaveFileWriter? _sysAudioWriter;
        private WasapiCapture? _micAudioCap;
        private WaveFileWriter? _micAudioWriter;
        private MouseRippleOverlayWindow? _rippleOverlay;
        private Timer? _elapsedTimer;

        private string? _tempVideoPath;
        private string? _tempSysWavPath;
        private string? _tempMicWavPath;
        private DateTime _recordStartUtc;
        private string _lastFfmpegErr = "";
        private double _videoOriginSec = double.NaN;
        private double _sysAudioOriginSec = double.NaN;
        private double _micAudioOriginSec = double.NaN;
        private bool _nvencSupportsLowLatency = true;

        private bool _probed;
        private bool _initialized;
        private Task? _initTask;
        private readonly object _initLock = new();
        private string _detectedEncoder = "libx264";
        private string _encoderBadge = "就绪（首次打开检测 GPU）";
        private bool _supportsDdagrab;

        public string RecordingsDirectory { get; }
        public IReadOnlyList<RecordingItem> Items => _items;
        private readonly List<string> _parts = new();
        private Drawing.Rectangle? _captureRegion;
        private bool _capturing, _transition;
        private double _completedSeconds;
        public bool IsPaused => !_capturing && _parts.Count > 0 && !_transition;
        public bool IsRecording => _capturing || IsPaused;
        public bool IsFinalizing { get; private set; }
        public double ElapsedSeconds { get; private set; }
        public string EncoderBadge => _encoderBadge;
        public bool IsFfmpegAvailable => ConverterService.Shared.IsFfmpegAvailable;

        public string FormattedElapsed
        {
            get
            {
                int total = Math.Max(0, (int)Math.Floor(ElapsedSeconds));
                return $"{total / 60:00}:{total % 60:00}";
            }
        }

        public event Action? StateChanged;
        public event Action? ItemsChanged;
        public event Action<string>? StatusToast;

        private ScreenRecorderService()
        {
            RecordingsDirectory = Path.Combine(AppPaths.LocalDataDir, "Recordings");
            Directory.CreateDirectory(RecordingsDirectory);

            ConverterService.Shared.StateChanged += () =>
            {
                if (ConverterService.Shared.IsFfmpegAvailable && _initialized && !_probed)
                {
                    _ = ProbeCapabilitiesAsync();
                }
            };
        }

        /// <summary>
        /// Lazy one-shot initialization: defers 4x FFmpeg GPU probes and thumbnail decoding until Capture tab opens or recording starts.
        /// </summary>
        public Task EnsureInitializedAsync()
        {
            lock (_initLock)
            {
                if (_initTask != null) return _initTask;
                _initialized = true;
                _initTask = Task.Run(async () =>
                {
                    await ProbeCapabilitiesAsync();
                    await LoadSavedRecordingsAsync();
                });
                return _initTask;
            }
        }

        public async Task ProbeCapabilitiesAsync()
        {
            string? ffmpeg = ConverterService.Shared.FfmpegPath;
            if (string.IsNullOrEmpty(ffmpeg) || !File.Exists(ffmpeg))
            {
                _encoderBadge = "待配置 FFmpeg";
                StateChanged?.Invoke();
                return;
            }

            _probed = true;
            _encoderBadge = "正在检测 GPU…";
            StateChanged?.Invoke();

            // Test hardware H.264 encoders in priority order:
            // NVIDIA NVENC first (avoids weak Ryzen iGPU AMD AMF stealing priority on Ryzen+RTX PCs),
            // then AMD AMF, then Intel QSV, then CPU libx264.
            (string Codec, string Badge)[] candidates =
            {
                ("h264_nvenc", "NVIDIA NVENC 硬编"),
                ("h264_amf", "AMD AMF 硬编"),
                ("h264_qsv", "Intel QSV 硬编")
            };

            string chosen = "libx264";
            string badge = "CPU 极速编码";
            foreach (var (codec, label) in candidates)
            {
                bool ok = await RunQuickProbeAsync(ffmpeg,
                    $"-hide_banner -loglevel error -f lavfi -i color=c=black:s=256x256:d=0.05 -frames:v 1 -c:v {codec} -f null -",
                    timeoutMs: 4500);
                if (ok)
                {
                    chosen = codec;
                    badge = label;
                    break;
                }
            }

            _detectedEncoder = chosen;
            _encoderBadge = badge;

            if (_detectedEncoder == "h264_nvenc")
            {
                _nvencSupportsLowLatency = await RunQuickProbeAsync(ffmpeg,
                    "-hide_banner -loglevel error -f lavfi -i color=c=black:s=256x256:d=0.05 -frames:v 1 -c:v h264_nvenc -preset p2 -tune ll -bf 0 -f null -",
                    timeoutMs: 4500);
            }

            // Probe DXGI Desktop Duplication (ddagrab) with dup_frames + setpts + CFR mode
            _supportsDdagrab = await RunQuickProbeAsync(ffmpeg,
                "-hide_banner -loglevel error -filter_complex \"ddagrab=framerate=60:draw_mouse=1:dup_frames=1,hwdownload,format=bgra,setpts=PTS-STARTPTS\" -fps_mode cfr -r 60 -frames:v 1 -f null -",
                timeoutMs: 4500);

            StateChanged?.Invoke();
        }

        private static async Task<bool> RunQuickProbeAsync(string ffmpeg, string args, int timeoutMs)
        {
            try
            {
                var psi = new ProcessStartInfo(ffmpeg, args)
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardError = false,
                    RedirectStandardOutput = false
                };
                using var proc = Process.Start(psi);
                if (proc == null) return false;
                using var cts = new CancellationTokenSource(timeoutMs);
                try
                {
                    await proc.WaitForExitAsync(cts.Token);
                    return proc.ExitCode == 0;
                }
                catch
                {
                    try { if (!proc.HasExited) proc.Kill(true); } catch { }
                    return false;
                }
            }
            catch
            {
                return false;
            }
        }

        private int _scan;
        private readonly Dictionary<string,(long stamp,long length, RecordingItem item)> _recent = new();
        public void ClearPreviewCache(){ lock(_recent) _recent.Clear(); }
        public void RefreshLibrary()
        {
            _items.RemoveAll(i=>!File.Exists(i.FilePath));
            ItemsChanged?.Invoke();
            if(_initialized) _=LoadSavedRecordingsAsync();
        }
        public async Task LoadSavedRecordingsAsync()
        {
            int generation=Interlocked.Increment(ref _scan);
            try
            {
                var built=await Task.Run(async ()=>{
                    var result=new List<RecordingItem>();
                    // Non-destructive UI display cap (10 newest + starred); never delete older recordings from disk
                    var allFiles = Directory.GetFiles(RecordingsDirectory, "*.mp4")
                        .OrderByDescending(File.GetCreationTimeUtc)
                        .ToList();
                    var visibleFiles = new List<string>();
                    int nonStarSeen = 0;
                    foreach (var p in allFiles)
                    {
                        if (MediaActions.Store.Get(p).Star) visibleFiles.Add(p);
                        else if (nonStarSeen < 10) { nonStarSeen++; visibleFiles.Add(p); }
                    }
                    foreach(var path in visibleFiles)
                    {
                        if(generation!=Volatile.Read(ref _scan))break;
                        var info=new FileInfo(path);
                        if(!info.Exists)continue;
                        long stamp=info.LastWriteTimeUtc.Ticks,length=info.Length;
                        RecordingItem? item=null;
                        lock(_recent)
                            if(_recent.TryGetValue(path,out var hit) && hit.stamp==stamp && hit.length==length)item=hit.item;
                        item??=await BuildRecordingItemAsync(path);
                        if(item==null)continue;
                        result.Add(item);
                        if(item.Thumbnail!=null)lock(_recent)
                        {
                            _recent[path]=(stamp,length,item);
                            while(_recent.Count>30)_recent.Remove(_recent.Keys.First());
                        }
                    }
                    return result;
                });
                await Application.Current.Dispatcher.InvokeAsync(()=>{
                    if(generation!=_scan)return;
                    _items.Clear();
                    _items.AddRange(built.Where(i=>File.Exists(i.FilePath)));
                    ItemsChanged?.Invoke();
                });
            }
            catch(Exception ex){Debug.WriteLine(ex.Message);}
        }

        public async Task<bool> StartRecordingAsync(Drawing.Rectangle? regionPx = null)
        {
            if (IsRecording || IsFinalizing || _transition) return false;
            _captureRegion = regionPx;
            _completedSeconds = 0;
            return await BeginSegmentAsync();
        }

        private async Task<bool> BeginSegmentAsync()
        {
            _transition = true;
            try { return await CaptureSegmentAsync(_captureRegion); }
            finally { _transition = false; StateChanged?.Invoke(); }
        }

        private async Task<bool> CaptureSegmentAsync(Drawing.Rectangle? regionPx)
        {

            ConverterService.Shared.RefreshFfmpegAvailability();
            string? ffmpeg = ConverterService.Shared.FfmpegPath;
            if (string.IsNullOrEmpty(ffmpeg) || !File.Exists(ffmpeg))
            {
                StatusToast?.Invoke("请先点击「一键配置录屏引擎 (FFmpeg)」");
                return false;
            }

            if (!_probed)
            {
                await ProbeCapabilitiesAsync();
            }

            var s = SettingsService.Shared.Current;
            int fps = Math.Clamp(s.RecordingFPS, 24, 144);
            string tempDir = Path.Combine(Path.GetTempPath(), "LingYuRec");
            Directory.CreateDirectory(tempDir);

            string token = Guid.NewGuid().ToString("N");
            _tempVideoPath = Path.Combine(tempDir, $"vid_{token}.mp4");
            _tempSysWavPath = s.RecordingCaptureSystemAudio ? Path.Combine(tempDir, $"sys_{token}.wav") : null;
            _tempMicWavPath = s.RecordingCaptureMicrophone ? Path.Combine(tempDir, $"mic_{token}.wav") : null;

            lock (_syncClockLock)
            {
                _videoOriginSec = double.NaN;
                _sysAudioOriginSec = double.NaN;
                _micAudioOriginSec = double.NaN;
            }

            string captureArgs = BuildCaptureArgs(regionPx, fps);
            string encoderArgs = BuildEncoderArgs();
            string fullArgs = $"-y -hide_banner -loglevel warning -stats_period 0.1 -progress pipe:1 {captureArgs} {encoderArgs} -movflags +faststart \"{_tempVideoPath}\"";

            try
            {
                _lastFfmpegErr = "";
                var psi = new ProcessStartInfo(ffmpeg, fullArgs)
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardInput = true,
                    RedirectStandardError = true,
                    RedirectStandardOutput = true
                };

                var videoSw = Stopwatch.StartNew();
                var proc = Process.Start(psi);
                if (proc == null)
                {
                    StatusToast?.Invoke("无法启动录屏引擎");
                    return false;
                }
                _ffmpegProc = proc;

                // Start WASAPI captures right alongside FFmpeg on the exact same Stopwatch clock;
                // MuxAudioIntoMp4Async later trims/shifts each track to match FFmpeg's true frame-0 wall-clock origin!
                StartAudioCaptures(videoSw);
                StartFfmpegStreamReaders(proc, videoSw, fps);

                // Brief startup verification (260ms) to confirm capture pipeline didn't fail immediately
                await Task.Delay(260);
                if (proc.HasExited)
                {
                    // Dispose failed first process & audio cleanly before graceful gdigrab + libx264 retry
                    StopAudioCaptures();
                    try { proc.Dispose(); } catch { }
                    _ffmpegProc = null;
                    try { if (!string.IsNullOrEmpty(_tempSysWavPath) && File.Exists(_tempSysWavPath)) File.Delete(_tempSysWavPath); } catch { }
                    try { if (!string.IsNullOrEmpty(_tempMicWavPath) && File.Exists(_tempMicWavPath)) File.Delete(_tempMicWavPath); } catch { }

                    lock (_syncClockLock)
                    {
                        _videoOriginSec = double.NaN;
                        _sysAudioOriginSec = double.NaN;
                        _micAudioOriginSec = double.NaN;
                    }

                    _supportsDdagrab = false;
                    _detectedEncoder = "libx264";
                    _encoderBadge = "CPU 极速编码";
                    int fallbackFps = Math.Min(fps, 60);
                    string fallbackArgs = $"-y -hide_banner -loglevel warning -stats_period 0.1 -progress pipe:1 {BuildGdiGrabArgs(regionPx, fallbackFps, "yuv420p")} {BuildEncoderArgs()} -movflags +faststart \"{_tempVideoPath}\"";
                    psi.Arguments = fallbackArgs;
                    videoSw.Restart();
                    proc = Process.Start(psi);
                    if (proc == null)
                    {
                        StatusToast?.Invoke("录屏启动失败");
                        return false;
                    }
                    _ffmpegProc = proc;
                    StartAudioCaptures(videoSw);
                    StartFfmpegStreamReaders(proc, videoSw, fallbackFps);
                    await Task.Delay(240);
                    if (proc.HasExited)
                    {
                        StopAudioCaptures();
                        try { proc.Dispose(); } catch { }
                        _ffmpegProc = null;
                        StatusToast?.Invoke($"录屏启动失败：{_lastFfmpegErr}");
                        return false;
                    }
                }

                // Start optional mouse click highlight ripple overlay
                if (s.RecordingClickHighlight)
                {
                    Application.Current?.Dispatcher.BeginInvoke(() =>
                    {
                        try
                        {
                            _rippleOverlay?.Close();
                            _rippleOverlay = new MouseRippleOverlayWindow();
                            _rippleOverlay.Show();
                        }
                        catch { }
                    });
                }

                _recordStartUtc = DateTime.UtcNow;
                ElapsedSeconds = _completedSeconds;
                _capturing = true;

                _elapsedTimer?.Dispose();
                _elapsedTimer = new Timer(_ =>
                {
                    if (!_capturing) return;
                    ElapsedSeconds = _completedSeconds + (DateTime.UtcNow - _recordStartUtc).TotalSeconds;
                    StateChanged?.Invoke();
                }, null, 250, 250);

                StateChanged?.Invoke();
                return true;
            }
            catch (Exception ex)
            {
                StopAudioCaptures();
                CleanupTempFiles();
                StatusToast?.Invoke($"录屏启动异常：{ex.Message}");
                return false;
            }
        }

        public async Task TogglePauseAsync()
        {
            if (_transition || IsFinalizing) return;
            if (IsPaused) { await BeginSegmentAsync(); return; }
            if (_capturing) await FinishAsync(true);
        }

        public Task<RecordingItem?> StopRecordingAsync() => FinishAsync(false);

        private async Task<RecordingItem?> FinishAsync(bool pause)
        {
            if (_transition || !IsRecording || IsFinalizing) return null;
            _transition = true;
            IsFinalizing = true;
            try
            {
                if (_capturing)
                {
                    var path = await EndSegmentAsync();
                    if (path != null)
                    {
                        _parts.Add(path);
                        _completedSeconds = ElapsedSeconds;
                    }
                    else if (_parts.Count == 0) return null;
                }
                if (pause) return null;
                string final = ImageToolsService.MakeUniqueOutputPath(RecordingsDirectory,
                    $"录屏 {DateTime.Now:yyyy-MM-dd HH.mm.ss}", "mp4");
                if (_parts.Count == 1) File.Move(_parts[0], final);
                else await JoinSegmentsAsync(final);
                _parts.Clear();
                var item = await BuildRecordingItemAsync(final);
                if (item != null)
                {
                    Interlocked.Increment(ref _scan);
                    _items.Insert(0, item);
                    OperationFeedback.Result(NotchTab.Capture, true);
                    ItemsChanged?.Invoke();
                }
                return item;
            }
            catch (Exception ex)
            {
                StatusToast?.Invoke($"录屏未合并，分段保留在录屏目录的 Segments 中，可再次停止重试。{ex.Message}");
                return null;
            }
            finally
            {
                _transition = false;
                IsFinalizing = false;
                ElapsedSeconds = IsPaused ? _completedSeconds : 0;
                StateChanged?.Invoke();
            }
        }

        private async Task JoinSegmentsAsync(string final)
        {
            string ffmpeg = ConverterService.Shared.FfmpegPath ?? throw new InvalidOperationException("未找到 FFmpeg");
            string folder = Path.GetDirectoryName(_parts[0])!;
            string list = Path.Combine(folder, Guid.NewGuid().ToString("N") + ".txt");
            string merged = Path.ChangeExtension(list, ".mp4");
            try
            {
                await File.WriteAllLinesAsync(list, _parts.Select(path => $"file '{Path.GetFileName(path)}'"));
                var psi = new ProcessStartInfo(ffmpeg) { UseShellExecute=false, CreateNoWindow=true };
                foreach (string arg in new[] { "-nostdin","-n","-f","concat","-safe","1","-i",list,"-c","copy","-movflags","+faststart",merged })
                    psi.ArgumentList.Add(arg);
                using var process = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 FFmpeg");
                await process.WaitForExitAsync();
                if (process.ExitCode != 0 || new FileInfo(merged).Length < 2048)
                    throw new IOException("分段合并失败");
                File.Move(merged, final);
                foreach (string part in _parts) { try { File.Delete(part); } catch (IOException) { } }
            }
            finally
            {
                try { File.Delete(list); File.Delete(merged); } catch (IOException) { }
            }
        }

        private async Task<string?> EndSegmentAsync()
        {
            _capturing = false;
            _elapsedTimer?.Dispose();
            _elapsedTimer = null;
            StateChanged?.Invoke();

            // Close mouse click ripple overlay cleanly
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                try { _rippleOverlay?.Close(); } catch { }
                _rippleOverlay = null;
            });

            // Signal FFmpeg to stop FIRST and stop WASAPI captures in lockstep so video & audio end together
            var proc = _ffmpegProc;
            _ffmpegProc = null;
            if (proc != null)
            {
                try
                {
                    if (!proc.HasExited)
                    {
                        try
                        {
                            await proc.StandardInput.WriteAsync("q\n");
                            await proc.StandardInput.FlushAsync();
                            proc.StandardInput.Close();
                        }
                        catch { }
                    }
                }
                catch { }
            }

            // Stop WASAPI audio captures immediately after signaling FFmpeg 'q'
            await Task.Delay(30);
            StopAudioCaptures();

            // Wait for FFmpeg to finish writing MP4 moov atom cleanly
            if (proc != null)
            {
                try
                {
                    if (!proc.HasExited)
                    {
                        using var cts = new CancellationTokenSource(6000);
                        try { await proc.WaitForExitAsync(cts.Token); }
                        catch
                        {
                            try { if (!proc.HasExited) proc.Kill(true); } catch { }
                        }
                    }
                }
                finally
                {
                    proc.Dispose();
                }
            }

            try
            {
                if (string.IsNullOrEmpty(_tempVideoPath) || !File.Exists(_tempVideoPath) || new FileInfo(_tempVideoPath).Length < 2048)
                {
                    StatusToast?.Invoke("录屏文件为空或录制时间过短");
                    return null;
                }

                var folder = Directory.CreateDirectory(Path.Combine(RecordingsDirectory,"Segments"));
                string finalPath = Path.Combine(folder.FullName, Guid.NewGuid().ToString("N") + ".mp4");

                bool hasSys = !string.IsNullOrEmpty(_tempSysWavPath) && File.Exists(_tempSysWavPath) && new FileInfo(_tempSysWavPath).Length > 4096;
                bool hasMic = !string.IsNullOrEmpty(_tempMicWavPath) && File.Exists(_tempMicWavPath) && new FileInfo(_tempMicWavPath).Length > 4096;

                string? ffmpeg = ConverterService.Shared.FfmpegPath;
                if ((hasSys || hasMic) && !string.IsNullOrEmpty(ffmpeg) && File.Exists(ffmpeg))
                {
                    double sysOffsetSec = ComputeAudioOffsetSeconds(isSys: true);
                    double micOffsetSec = ComputeAudioOffsetSeconds(isSys: false);
                    bool muxed = await MuxAudioIntoMp4Async(
                        ffmpeg,
                        _tempVideoPath,
                        hasSys ? _tempSysWavPath : null,
                        sysOffsetSec,
                        hasMic ? _tempMicWavPath : null,
                        micOffsetSec,
                        finalPath);
                    if (!muxed)
                    {
                        File.Copy(_tempVideoPath, finalPath, overwrite: true);
                    }
                }
                else
                {
                    File.Move(_tempVideoPath, finalPath, overwrite: true);
                }

                return finalPath;
            }
            catch (Exception ex)
            {
                StatusToast?.Invoke($"保存录屏失败：{ex.Message}");
                return null;
            }
            finally
            {
                CleanupTempFiles();
            }
        }

        private void StartFfmpegStreamReaders(Process proc, Stopwatch videoSw, int fps)
        {
            // Drain stderr continuously so FFmpeg pipe buffer NEVER deadlocks on long recordings
            _ = Task.Run(async () =>
            {
                try
                {
                    while (!proc.StandardError.EndOfStream)
                    {
                        string? line = await proc.StandardError.ReadLineAsync();
                        if (!string.IsNullOrWhiteSpace(line)) _lastFfmpegErr = line;
                    }
                }
                catch { }
            });

            // Drain -progress pipe:1 on stdout and lock the EXACT wall-clock moment of Video PTS=0
            // (eliminates NVIDIA NVENC / CUDA 0.5-1.2s cold-start A/V offset!)
            _ = Task.Run(async () =>
            {
                long latestFrame = 0;
                long latestOutTimeUs = -1;
                bool locked = false;
                try
                {
                    while (!proc.StandardOutput.EndOfStream)
                    {
                        string? line = await proc.StandardOutput.ReadLineAsync();
                        if (string.IsNullOrEmpty(line)) continue;
                        if (locked) continue;

                        if (line.StartsWith("frame=", StringComparison.Ordinal))
                        {
                            if (long.TryParse(line.AsSpan(6).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out long f))
                                latestFrame = f;
                        }
                        else if (line.StartsWith("out_time_us=", StringComparison.Ordinal))
                        {
                            if (long.TryParse(line.AsSpan(12).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out long us) && us >= 0)
                                latestOutTimeUs = us;
                        }
                        else if (line.StartsWith("out_time_ms=", StringComparison.Ordinal) && latestOutTimeUs < 0)
                        {
                            // FFmpeg historical quirk: out_time_ms is actually microseconds in many builds
                            if (long.TryParse(line.AsSpan(12).Trim(), NumberStyles.Integer, CultureInfo.InvariantCulture, out long us) && us >= 0)
                                latestOutTimeUs = us;
                        }
                        else if (line.StartsWith("progress=", StringComparison.Ordinal) && latestFrame >= 1)
                        {
                            double elapsed = videoSw.Elapsed.TotalSeconds;
                            double mediaSec = latestOutTimeUs >= 0
                                ? latestOutTimeUs / 1_000_000.0
                                : Math.Max(0, (latestFrame - 1) / (double)Math.Max(1, fps));
                            double origin = Math.Max(0, elapsed - mediaSec);
                            lock (_syncClockLock)
                            {
                                if (double.IsNaN(_videoOriginSec))
                                {
                                    _videoOriginSec = origin;
                                }
                            }
                            locked = true;
                        }
                    }
                }
                catch { }
            });
        }

        private double ComputeAudioOffsetSeconds(bool isSys)
        {
            lock (_syncClockLock)
            {
                double audioOrigin = isSys ? _sysAudioOriginSec : _micAudioOriginSec;
                if (double.IsNaN(_videoOriginSec) || double.IsNaN(audioOrigin))
                    return 0.0;
                // Positive offset: audio started earlier than video PTS=0 -> trim start of WAV (-ss)
                // Negative offset: audio started later than video PTS=0 -> delay WAV (adelay)
                return Math.Clamp(_videoOriginSec - audioOrigin, -5.0, 5.0);
            }
        }

        private string BuildCaptureArgs(Drawing.Rectangle? regionPx, int fps)
        {
            int primaryW = Math.Max(640, Win32Native.GetSystemMetrics(Win32Native.SM_CXSCREEN));
            int primaryH = Math.Max(480, Win32Native.GetSystemMetrics(Win32Native.SM_CYSCREEN));
            var primary = new Drawing.Rectangle(0, 0, primaryW, primaryH);
            string pixFmt = _detectedEncoder == "h264_qsv" ? "nv12" : "yuv420p";

            if (_supportsDdagrab)
            {
                if (regionPx == null)
                {
                    return $"-filter_complex \"ddagrab=framerate={fps}:draw_mouse=1:dup_frames=1,hwdownload,format=bgra,setpts=PTS-STARTPTS,scale=trunc(iw/2)*2:trunc(ih/2)*2,format={pixFmt}\" -fps_mode cfr -r {fps}";
                }

                var r = regionPx.Value;
                bool insidePrimary = r.Left >= primary.Left && r.Top >= primary.Top &&
                                     r.Right <= primary.Right && r.Bottom <= primary.Bottom;
                if (insidePrimary)
                {
                    int ox = Math.Max(0, r.Left - primary.Left);
                    int oy = Math.Max(0, r.Top - primary.Top);
                    int w = Math.Max(64, r.Width & ~1);
                    int h = Math.Max(64, r.Height & ~1);
                    if (ox + w > primary.Width) w = (primary.Width - ox) & ~1;
                    if (oy + h > primary.Height) h = (primary.Height - oy) & ~1;
                    return $"-filter_complex \"ddagrab=framerate={fps}:offset_x={ox}:offset_y={oy}:video_size={w}x{h}:draw_mouse=1:dup_frames=1,hwdownload,format=bgra,setpts=PTS-STARTPTS,format={pixFmt}\" -fps_mode cfr -r {fps}";
                }
            }

            return BuildGdiGrabArgs(regionPx, Math.Min(fps, 60), pixFmt);
        }

        private static string BuildGdiGrabArgs(Drawing.Rectangle? regionPx, int fps, string pixFmt = "yuv420p")
        {
            if (regionPx == null)
            {
                return $"-f gdigrab -use_wallclock_as_timestamps 1 -framerate {fps} -draw_mouse 1 -i desktop -vf \"setpts=PTS-STARTPTS,scale=trunc(iw/2)*2:trunc(ih/2)*2,format={pixFmt}\" -fps_mode cfr -r {fps}";
            }

            var r = regionPx.Value;
            int w = Math.Max(64, r.Width & ~1);
            int h = Math.Max(64, r.Height & ~1);
            return $"-f gdigrab -use_wallclock_as_timestamps 1 -framerate {fps} -draw_mouse 1 -offset_x {r.Left} -offset_y {r.Top} -video_size {w}x{h} -i desktop -vf \"setpts=PTS-STARTPTS,format={pixFmt}\" -fps_mode cfr -r {fps}";
        }

        private string BuildEncoderArgs() => _detectedEncoder switch
        {
            "h264_amf" => "-c:v h264_amf -quality speed -rc cqp -qp_i 20 -qp_p 22 -pix_fmt yuv420p",
            "h264_nvenc" => _nvencSupportsLowLatency
                ? "-c:v h264_nvenc -preset p2 -tune ll -bf 0 -rc vbr -cq 20 -b:v 0 -pix_fmt yuv420p"
                : "-c:v h264_nvenc -preset p4 -bf 0 -rc vbr -cq 20 -b:v 0 -pix_fmt yuv420p",
            "h264_qsv" => "-c:v h264_qsv -preset veryfast -bf 0 -global_quality 22 -pix_fmt nv12",
            _ => "-c:v libx264 -preset ultrafast -tune zerolatency -bf 0 -crf 21 -pix_fmt yuv420p"
        };

        private static void WriteZeroBytes(WaveFileWriter writer, long byteCount)
        {
            if (byteCount <= 0) return;
            byte[] zeros = new byte[Math.Min(16384, byteCount)];
            long remaining = byteCount;
            while (remaining > 0)
            {
                int chunk = (int)Math.Min(zeros.Length, remaining);
                writer.Write(zeros, 0, chunk);
                remaining -= chunk;
            }
        }

        private void StartAudioCaptures(Stopwatch videoClock)
        {
            if (!string.IsNullOrEmpty(_tempSysWavPath))
            {
                try
                {
                    var cap = new WasapiLoopbackCapture();
                    var wf = cap.WaveFormat;
                    var writer = new WaveFileWriter(_tempSysWavPath, wf);

                    // OBS-style silent WASAPI render keepalive: keeps Windows audio engine pumping
                    // hardware-clocked loopback packets continuously even during silent desktop scenes!
                    try
                    {
                        var keepAlive = new WasapiOut(AudioClientShareMode.Shared, false, 100);
                        keepAlive.Init(new SilentWaveProvider(wf));
                        keepAlive.Play();
                        _sysAudioKeepAlive = keepAlive;
                    }
                    catch { }

                    long writtenBytes = 0;
                    double firstOriginSec = double.NaN;
                    int blockAlign = Math.Max(1, wf.BlockAlign);
                    int padThreshold = Math.Max(blockAlign, wf.AverageBytesPerSecond / 15);
                    cap.DataAvailable += (_, ev) =>
                    {
                        if (ev.BytesRecorded <= 0) return;
                        lock (_audioLock)
                        {
                            if (_sysAudioWriter == null) return;
                            try
                            {
                                double nowSec = videoClock.Elapsed.TotalSeconds;
                                double pktDurSec = ev.BytesRecorded / (double)Math.Max(1, wf.AverageBytesPerSecond);
                                if (double.IsNaN(firstOriginSec))
                                {
                                    firstOriginSec = Math.Max(0, nowSec - pktDurSec);
                                    lock (_syncClockLock)
                                    {
                                        if (double.IsNaN(_sysAudioOriginSec))
                                            _sysAudioOriginSec = firstOriginSec;
                                    }
                                }
                                else
                                {
                                    // Safety net in case keepalive failed or audio device momentarily stalled
                                    long expectedEnd = (long)(Math.Max(0, nowSec - firstOriginSec) * wf.AverageBytesPerSecond);
                                    long expectedStart = expectedEnd - ev.BytesRecorded;
                                    long gap = expectedStart - writtenBytes;
                                    if (gap > padThreshold)
                                    {
                                        gap -= gap % blockAlign;
                                        if (gap > 0)
                                        {
                                            WriteZeroBytes(_sysAudioWriter, gap);
                                            writtenBytes += gap;
                                        }
                                    }
                                }
                                _sysAudioWriter.Write(ev.Buffer, 0, ev.BytesRecorded);
                                writtenBytes += ev.BytesRecorded;
                            }
                            catch { }
                        }
                    };
                    _sysAudioCap = cap;
                    _sysAudioWriter = writer;
                    cap.StartRecording();
                }
                catch { }
            }

            if (!string.IsNullOrEmpty(_tempMicWavPath))
            {
                try
                {
                    var cap = new WasapiCapture();
                    var wf = cap.WaveFormat;
                    var writer = new WaveFileWriter(_tempMicWavPath, wf);
                    long writtenBytes = 0;
                    double firstOriginSec = double.NaN;
                    int blockAlign = Math.Max(1, wf.BlockAlign);
                    int padThreshold = Math.Max(blockAlign, wf.AverageBytesPerSecond / 10);
                    cap.DataAvailable += (_, ev) =>
                    {
                        if (ev.BytesRecorded <= 0) return;
                        lock (_audioLock)
                        {
                            if (_micAudioWriter == null) return;
                            try
                            {
                                double nowSec = videoClock.Elapsed.TotalSeconds;
                                double pktDurSec = ev.BytesRecorded / (double)Math.Max(1, wf.AverageBytesPerSecond);
                                if (double.IsNaN(firstOriginSec))
                                {
                                    firstOriginSec = Math.Max(0, nowSec - pktDurSec);
                                    lock (_syncClockLock)
                                    {
                                        if (double.IsNaN(_micAudioOriginSec))
                                            _micAudioOriginSec = firstOriginSec;
                                    }
                                }
                                else
                                {
                                    long expectedEnd = (long)(Math.Max(0, nowSec - firstOriginSec) * wf.AverageBytesPerSecond);
                                    long expectedStart = expectedEnd - ev.BytesRecorded;
                                    long gap = expectedStart - writtenBytes;
                                    if (gap > padThreshold)
                                    {
                                        gap -= gap % blockAlign;
                                        if (gap > 0)
                                        {
                                            WriteZeroBytes(_micAudioWriter, gap);
                                            writtenBytes += gap;
                                        }
                                    }
                                }
                                _micAudioWriter.Write(ev.Buffer, 0, ev.BytesRecorded);
                                writtenBytes += ev.BytesRecorded;
                            }
                            catch { }
                        }
                    };
                    _micAudioCap = cap;
                    _micAudioWriter = writer;
                    cap.StartRecording();
                }
                catch { }
            }
        }

        private void StopAudioCaptures()
        {
            try { _sysAudioCap?.StopRecording(); } catch { }
            try { _micAudioCap?.StopRecording(); } catch { }
            try { _sysAudioKeepAlive?.Stop(); } catch { }
            Thread.Sleep(80);

            lock (_audioLock)
            {
                try { _sysAudioWriter?.Flush(); _sysAudioWriter?.Dispose(); } catch { }
                _sysAudioWriter = null;
                try { _micAudioWriter?.Flush(); _micAudioWriter?.Dispose(); } catch { }
                _micAudioWriter = null;
            }

            try { _sysAudioKeepAlive?.Dispose(); } catch { }
            _sysAudioKeepAlive = null;
            try { _sysAudioCap?.Dispose(); } catch { }
            _sysAudioCap = null;
            try { _micAudioCap?.Dispose(); } catch { }
            _micAudioCap = null;
        }

        private static async Task<bool> MuxAudioIntoMp4Async(
            string ffmpeg,
            string rawVideo,
            string? sysWav,
            double sysOffsetSec,
            string? micWav,
            double micOffsetSec,
            string outMp4)
        {
            static string TrimArg(double offsetSec) =>
                offsetSec > 0.015 ? $"-ss {offsetSec.ToString("0.000", CultureInfo.InvariantCulture)} " : "";

            static int DelayMs(double offsetSec) =>
                offsetSec < -0.015 ? (int)Math.Round(-offsetSec * 1000.0) : 0;

            string args;
            if (!string.IsNullOrEmpty(sysWav) && !string.IsNullOrEmpty(micWav))
            {
                string sysTrim = TrimArg(sysOffsetSec);
                string micTrim = TrimArg(micOffsetSec);
                int sysDelay = DelayMs(sysOffsetSec);
                int micDelay = DelayMs(micOffsetSec);
                string f1 = sysDelay > 0 ? $"[1:a]adelay={sysDelay}:all=1[a1];" : "[1:a]anull[a1];";
                string f2 = micDelay > 0 ? $"[2:a]adelay={micDelay}:all=1[a2];" : "[2:a]anull[a2];";
                args = $"-y -hide_banner -loglevel error -i \"{rawVideo}\" {sysTrim}-i \"{sysWav}\" {micTrim}-i \"{micWav}\" -filter_complex \"{f1}{f2}[a1][a2]amix=inputs=2:duration=longest:dropout_transition=0:normalize=0[aout]\" -map 0:v:0 -map \"[aout]\" -c:v copy -c:a aac -b:a 192k -avoid_negative_ts make_zero -shortest -movflags +faststart \"{outMp4}\"";
            }
            else
            {
                bool useSys = !string.IsNullOrEmpty(sysWav);
                string wav = useSys ? sysWav! : micWav!;
                double offset = useSys ? sysOffsetSec : micOffsetSec;
                string trim = TrimArg(offset);
                int delay = DelayMs(offset);
                string af = delay > 0 ? $"-af \"adelay={delay}:all=1\" " : "";
                args = $"-y -hide_banner -loglevel error -i \"{rawVideo}\" {trim}-i \"{wav}\" -map 0:v:0 -map 1:a:0 -c:v copy {af}-c:a aac -b:a 192k -avoid_negative_ts make_zero -shortest -movflags +faststart \"{outMp4}\"";
            }

            try
            {
                var psi = new ProcessStartInfo(ffmpeg, args)
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardError = false,
                    RedirectStandardOutput = false
                };
                using var proc = Process.Start(psi);
                if (proc == null) return false;
                await proc.WaitForExitAsync();
                return proc.ExitCode == 0 && File.Exists(outMp4) && new FileInfo(outMp4).Length > 2048;
            }
            catch
            {
                return false;
            }
        }

        // MARK: - Standalone Trim & Demo Export

        public async Task<string> ExportTrimmedVideoAsync(
            string sourcePath,
            double startSeconds,
            double endSeconds,
            RecordingExportPreset preset,
            bool saveToDesktop,
            Action<double, string>? onProgress,
            CancellationToken ct, bool mute = false, int cropPercent = 100, double[]? zoomPoints = null)
        {
            string? ffmpeg = ConverterService.Shared.FfmpegPath;
            if (string.IsNullOrEmpty(ffmpeg) || !File.Exists(ffmpeg))
                throw new InvalidOperationException("未找到 FFmpeg 引擎，请先点击一键配置 FFmpeg");

            double start = Math.Max(0, startSeconds);
            double clipDuration = Math.Max(0.2, endSeconds - start);
            string destDir = saveToDesktop
                ? Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory)
                : (Path.GetDirectoryName(sourcePath) ?? RecordingsDirectory);
            Directory.CreateDirectory(destDir);

            string stem = Path.GetFileNameWithoutExtension(sourcePath);
            string ext = preset == RecordingExportPreset.Gif ? "gif" : "mp4";
            string suffix = preset switch
            {
                RecordingExportPreset.CompressedMp4 => "_精剪压缩",
                RecordingExportPreset.Gif => "_精剪动图",
                _ => "_精剪"
            };
            string outPath = ImageToolsService.MakeUniqueOutputPath(destDir, $"{stem}{suffix}", ext);

            string ss = start.ToString("0.###", CultureInfo.InvariantCulture);
            string dur = clipDuration.ToString("0.###", CultureInfo.InvariantCulture);
            cropPercent = Math.Clamp(cropPercent,100,200);
            var filters = new List<string>();
            if (cropPercent > 100)
                filters.Add($"crop=trunc(iw*50/{cropPercent})*2:trunc(ih*50/{cropPercent})*2");
            var ranges = (zoomPoints ?? Array.Empty<double>()).Where(x => x < endSeconds && x+2 > start)
                .Select(x => FormattableString.Invariant($"between(t,{Math.Max(0,x-start):0.###},{Math.Min(clipDuration,x+2-start):0.###})")).ToArray();
            if (ranges.Length > 0)
                filters.Add($"split[base][zoom];[zoom]scale=trunc(iw*0.75)*2:trunc(ih*0.75)*2[big];[base][big]overlay=(W-w)/2:(H-h)/2:enable='{string.Join("+",ranges)}'");
            if (preset == RecordingExportPreset.Gif)
                filters.Add("fps=15,scale='min(800,iw)':-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse");
            else if (preset == RecordingExportPreset.CompressedMp4)
                filters.Add("scale='min(1920,iw)':-2");
            string effect = filters.Count == 0 ? "" : $"-vf \"{string.Join(",", filters)}\"";
            bool compact = preset == RecordingExportPreset.CompressedMp4;
            string audio = mute ? "-an" : $"-c:a aac -b:a {(compact ? 128 : 192)}k";
            string encoding = preset == RecordingExportPreset.Gif ? "-an" :
                $"-c:v libx264 -preset veryfast -crf {(compact ? 26 : 18)} -pix_fmt yuv420p {audio} -movflags +faststart";
            string args = $"-n -ss {ss} -t {dur} -i \"{sourcePath}\" {effect} {encoding} \"{outPath}\"";

            onProgress?.Invoke(0.05, "正在导出精剪成片…");

            var psi = new ProcessStartInfo(ffmpeg, args)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardError = true,
                RedirectStandardOutput = false
            };
            using var proc = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 FFmpeg");
            using var reg = ct.Register(() => { try { if (!proc.HasExited) proc.Kill(true); } catch { } });

            string lastErr = "";
            while (!proc.StandardError.EndOfStream)
            {
                string? line = await proc.StandardError.ReadLineAsync(ct);
                if (string.IsNullOrEmpty(line)) continue;
                lastErr = line;
                var m = TimeRegex.Match(line);
                if (m.Success)
                {
                    double cur = ParseHms(m.Groups[1].Value, m.Groups[2].Value, m.Groups[3].Value);
                    double ratio = Math.Clamp(cur / clipDuration, 0.06, 0.98);
                    onProgress?.Invoke(ratio, $"正在导出精剪 ({(int)Math.Round(ratio * 100)}%)…");
                }
            }

            await proc.WaitForExitAsync(ct);
            if (proc.ExitCode != 0)
            {
                throw new InvalidOperationException($"导出失败：{(lastErr.Length > 80 ? lastErr.Substring(0, 80) : lastErr)}");
            }

            onProgress?.Invoke(1.0, "导出完成！");

            if (!saveToDesktop && ext == "mp4")
            {
                var item = await BuildRecordingItemAsync(outPath);
                if (item != null)
                {
                    Interlocked.Increment(ref _scan);
                    _items.Insert(0, item);
                    OperationFeedback.Result(NotchTab.Capture, true);
                    ItemsChanged?.Invoke();
                }
            }

            return outPath;
        }

        // MARK: - Item Metadata, Thumbnails & Management

        private async Task<RecordingItem?> BuildRecordingItemAsync(string path)
        {
            if (!File.Exists(path)) return null;
            try
            {
                var fi = new FileInfo(path);
                double dur = 0;
                ImageSource? thumb = null;

                string? ffmpeg = ConverterService.Shared.FfmpegPath;
                if (!string.IsNullOrEmpty(ffmpeg) && File.Exists(ffmpeg))
                {
                    (dur, thumb) = await ExtractDurationAndThumbnailAsync(ffmpeg, path);
                }

                return new RecordingItem
                {
                    Id = Path.GetFileName(path),
                    FilePath = path,
                    FileName = Path.GetFileName(path),
                    CreatedAt = fi.CreationTime,
                    DurationSeconds = dur,
                    FileSize = fi.Length,
                    Thumbnail = thumb
                };
            }
            catch
            {
                return null;
            }
        }

        private static async Task<(double Duration, ImageSource? Thumbnail)> ExtractDurationAndThumbnailAsync(string ffmpeg, string videoPath)
        {
            double dur = 0;
            ImageSource? thumb = null;
            string tmpPng = Path.Combine(Path.GetTempPath(), $"ly_thumb_{Guid.NewGuid():N}.jpg");
            try
            {
                var psi = new ProcessStartInfo(ffmpeg, $"-y -hide_banner -i \"{videoPath}\" -ss 0.2 -frames:v 1 -vf \"scale=340:-1\" -q:v 4 \"{tmpPng}\"")
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardError = true,
                    RedirectStandardOutput = false
                };
                using var proc = Process.Start(psi);
                if (proc != null)
                {
                    string stderr = await proc.StandardError.ReadToEndAsync();
                    await proc.WaitForExitAsync();
                    var m = DurationRegex.Match(stderr);
                    if (m.Success)
                    {
                        dur = ParseHms(m.Groups[1].Value, m.Groups[2].Value, m.Groups[3].Value);
                    }
                }

                if (File.Exists(tmpPng))
                {
                    byte[] bytes = await File.ReadAllBytesAsync(tmpPng);
                    using var ms = new MemoryStream(bytes);
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.StreamSource = ms;
                    bmp.EndInit();
                    bmp.Freeze();
                    thumb = bmp;
                }
            }
            catch { }
            finally
            {
                try { if (File.Exists(tmpPng)) File.Delete(tmpPng); } catch { }
            }
            return (dur, thumb);
        }

        public void SaveToDesktop(RecordingItem item)
        {
            if (!File.Exists(item.FilePath)) return;
            try
            {
                string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                string dest = ImageToolsService.MakeUniqueOutputPath(desktop, Path.GetFileNameWithoutExtension(item.FileName), "mp4");
                File.Copy(item.FilePath, dest, overwrite: false);
                OperationFeedback.Saved("已保存录屏到桌面",dest);
            }
            catch { }
        }

        public void Delete(RecordingItem item) => MediaActions.Delete(new[]{item.FilePath});
        public void ClearAll() => MediaActions.Delete(_items.Select(i=>i.FilePath),true);

        public void OpenFolder()
        {
            try
            {
                Directory.CreateDirectory(RecordingsDirectory);
                Process.Start(new ProcessStartInfo("explorer.exe", $"\"{RecordingsDirectory}\"") { UseShellExecute = true });
            }
            catch { }
        }

        public void OpenFile(RecordingItem item)
        {
            if (!File.Exists(item.FilePath)) return;
            try { Process.Start(new ProcessStartInfo(item.FilePath) { UseShellExecute = true }); } catch { }
        }

        private void CleanupTempFiles()
        {
            foreach (string? p in new[] { _tempVideoPath, _tempSysWavPath, _tempMicWavPath })
            {
                try { if (!string.IsNullOrEmpty(p) && File.Exists(p)) File.Delete(p); } catch { }
            }
            _tempVideoPath = null;
            _tempSysWavPath = null;
            _tempMicWavPath = null;
        }

        private static double ParseHms(string h, string m, string s) =>
            double.Parse(h, CultureInfo.InvariantCulture) * 3600 +
            double.Parse(m, CultureInfo.InvariantCulture) * 60 +
            double.Parse(s, CultureInfo.InvariantCulture);

        public void Dispose()
        {
            _elapsedTimer?.Dispose();
            StopAudioCaptures();
            try { if (_ffmpegProc != null && !_ffmpegProc.HasExited) _ffmpegProc.Kill(true); } catch { }
            CleanupTempFiles();
        }
    }
}
