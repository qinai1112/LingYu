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
    public sealed partial class ScreenRecorderService : IDisposable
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


        public void Dispose()
        {
            _elapsedTimer?.Dispose();
            StopAudioCaptures();
            try { if (_ffmpegProc != null && !_ffmpegProc.HasExited) _ffmpegProc.Kill(true); } catch { }
            CleanupTempFiles();
        }
    }
}
