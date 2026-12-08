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
        public static ScreenRecorderService Shared { get; } = new ScreenRecorderService();

        private static readonly Regex DurationRegex = new(@"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)", RegexOptions.Compiled);
        private static readonly Regex TimeRegex = new(@"time=(\d+):(\d+):(\d+(?:\.\d+)?)", RegexOptions.Compiled);

        private readonly List<RecordingItem> _items = new();
        private readonly object _audioLock = new();

        private Process? _ffmpegProc;
        private WasapiLoopbackCapture? _sysAudioCap;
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

        private bool _probed;
        private bool _initialized;
        private Task? _initTask;
        private readonly object _initLock = new();
        private string _detectedEncoder = "libx264";
        private string _encoderBadge = "就绪（首次打开检测 GPU）";
        private bool _supportsDdagrab;

        public string RecordingsDirectory { get; }
        public IReadOnlyList<RecordingItem> Items => _items;
        public bool IsRecording { get; private set; }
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

            // Test hardware H.264 encoders in priority order (AMD AMF / NVIDIA NVENC / Intel QSV)
            (string Codec, string Badge)[] candidates =
            {
                ("h264_amf", "AMD AMF 硬编"),
                ("h264_nvenc", "NVIDIA NVENC 硬编"),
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

            // Probe DXGI Desktop Duplication (ddagrab) for silky 144fps GPU capture
            _supportsDdagrab = await RunQuickProbeAsync(ffmpeg,
                "-hide_banner -loglevel error -filter_complex \"ddagrab=framerate=60:draw_mouse=1,hwdownload,format=bgra\" -frames:v 1 -f null -",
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

        public async Task LoadSavedRecordingsAsync()
        {
            try
            {
                Directory.CreateDirectory(RecordingsDirectory);
                var files = Directory.GetFiles(RecordingsDirectory, "*.mp4")
                    .OrderByDescending(File.GetCreationTimeUtc)
                    .Take(30)
                    .ToList();

                var built = new List<RecordingItem>();
                foreach (string f in files)
                {
                    var item = await BuildRecordingItemAsync(f);
                    if (item != null) built.Add(item);
                }

                _items.Clear();
                _items.AddRange(built);
                ItemsChanged?.Invoke();
            }
            catch { }
        }

        public async Task<bool> StartRecordingAsync(Drawing.Rectangle? regionPx = null)
        {
            if (IsRecording || IsFinalizing) return false;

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

            string captureArgs = BuildCaptureArgs(regionPx, fps);
            string encoderArgs = BuildEncoderArgs();
            string fullArgs = $"-y -hide_banner -loglevel warning {captureArgs} {encoderArgs} -movflags +faststart \"{_tempVideoPath}\"";

            try
            {
                _lastFfmpegErr = "";
                var psi = new ProcessStartInfo(ffmpeg, fullArgs)
                {
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardInput = true,
                    RedirectStandardError = true,
                    RedirectStandardOutput = false
                };

                var videoSw = Stopwatch.StartNew();
                var proc = Process.Start(psi);
                if (proc == null)
                {
                    StatusToast?.Invoke("无法启动录屏引擎");
                    return false;
                }
                _ffmpegProc = proc;

                // Drain stderr continuously so FFmpeg pipe buffer NEVER deadlocks on long recordings
                var firstProc = proc;
                _ = Task.Run(async () =>
                {
                    try
                    {
                        while (!firstProc.StandardError.EndOfStream)
                        {
                            string? line = await firstProc.StandardError.ReadLineAsync();
                            if (!string.IsNullOrWhiteSpace(line)) _lastFfmpegErr = line;
                        }
                    }
                    catch { }
                });

                // Brief startup verification (250ms) to confirm capture pipeline didn't fail immediately
                await Task.Delay(260);
                if (proc.HasExited)
                {
                    // Dispose failed first process cleanly before graceful gdigrab + libx264 retry
                    try { proc.Dispose(); } catch { }
                    _ffmpegProc = null;
                    _supportsDdagrab = false;
                    _detectedEncoder = "libx264";
                    _encoderBadge = "CPU 极速编码";
                    string fallbackArgs = $"-y -hide_banner -loglevel warning {BuildGdiGrabArgs(regionPx, Math.Min(fps, 60), "yuv420p")} {BuildEncoderArgs()} -movflags +faststart \"{_tempVideoPath}\"";
                    psi.Arguments = fallbackArgs;
                    videoSw.Restart();
                    proc = Process.Start(psi);
                    if (proc == null)
                    {
                        StatusToast?.Invoke("录屏启动失败");
                        return false;
                    }
                    _ffmpegProc = proc;
                    var fallbackProc = proc;
                    _ = Task.Run(async () =>
                    {
                        try
                        {
                            while (!fallbackProc.StandardError.EndOfStream)
                            {
                                string? line = await fallbackProc.StandardError.ReadLineAsync();
                                if (!string.IsNullOrWhiteSpace(line)) _lastFfmpegErr = line;
                            }
                        }
                        catch { }
                    });
                    await Task.Delay(240);
                    if (proc.HasExited)
                    {
                        try { proc.Dispose(); } catch { }
                        _ffmpegProc = null;
                        StatusToast?.Invoke($"录屏启动失败：{_lastFfmpegErr}");
                        return false;
                    }
                }

                // Start WASAPI System Loopback & Microphone captures synced to videoSw (pads startup + silent gaps!)
                StartAudioCaptures(videoSw);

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
                ElapsedSeconds = 0;
                IsRecording = true;

                _elapsedTimer?.Dispose();
                _elapsedTimer = new Timer(_ =>
                {
                    if (!IsRecording) return;
                    ElapsedSeconds = (DateTime.UtcNow - _recordStartUtc).TotalSeconds;
                    StateChanged?.Invoke();
                }, null, 250, 250);

                StateChanged?.Invoke();
                return true;
            }
            catch (Exception ex)
            {
                CleanupTempFiles();
                StatusToast?.Invoke($"录屏启动异常：{ex.Message}");
                return false;
            }
        }

        public async Task<RecordingItem?> StopRecordingAsync()
        {
            if (!IsRecording || IsFinalizing) return null;

            IsRecording = false;
            IsFinalizing = true;
            _elapsedTimer?.Dispose();
            _elapsedTimer = null;
            StateChanged?.Invoke();

            // Close mouse click ripple overlay cleanly
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                try { _rippleOverlay?.Close(); } catch { }
                _rippleOverlay = null;
            });

            // Stop WASAPI audio captures first
            StopAudioCaptures();

            // Gracefully stop FFmpeg with 'q' so MP4 moov atom is written cleanly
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

                Directory.CreateDirectory(RecordingsDirectory);
                string finalPath = ImageToolsService.MakeUniqueOutputPath(
                    RecordingsDirectory,
                    $"录屏 {DateTime.Now:yyyy-MM-dd HH.mm.ss}",
                    "mp4");

                bool hasSys = !string.IsNullOrEmpty(_tempSysWavPath) && File.Exists(_tempSysWavPath) && new FileInfo(_tempSysWavPath).Length > 4096;
                bool hasMic = !string.IsNullOrEmpty(_tempMicWavPath) && File.Exists(_tempMicWavPath) && new FileInfo(_tempMicWavPath).Length > 4096;

                string? ffmpeg = ConverterService.Shared.FfmpegPath;
                if ((hasSys || hasMic) && !string.IsNullOrEmpty(ffmpeg) && File.Exists(ffmpeg))
                {
                    bool muxed = await MuxAudioIntoMp4Async(ffmpeg, _tempVideoPath, hasSys ? _tempSysWavPath : null, hasMic ? _tempMicWavPath : null, finalPath);
                    if (!muxed)
                    {
                        File.Copy(_tempVideoPath, finalPath, overwrite: true);
                    }
                }
                else
                {
                    File.Move(_tempVideoPath, finalPath, overwrite: true);
                }

                var item = await BuildRecordingItemAsync(finalPath);
                if (item != null)
                {
                    _items.Insert(0, item);
                    ItemsChanged?.Invoke();
                    StatusToast?.Invoke($"录屏已保存 ({item.FormattedDuration})");
                }
                return item;
            }
            catch (Exception ex)
            {
                StatusToast?.Invoke($"保存录屏失败：{ex.Message}");
                return null;
            }
            finally
            {
                CleanupTempFiles();
                IsFinalizing = false;
                ElapsedSeconds = 0;
                StateChanged?.Invoke();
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
                    return $"-filter_complex \"ddagrab=framerate={fps}:draw_mouse=1,hwdownload,format=bgra,scale=trunc(iw/2)*2:trunc(ih/2)*2,format={pixFmt}\"";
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
                    return $"-filter_complex \"ddagrab=framerate={fps}:offset_x={ox}:offset_y={oy}:video_size={w}x{h}:draw_mouse=1,hwdownload,format=bgra,format={pixFmt}\"";
                }
            }

            return BuildGdiGrabArgs(regionPx, Math.Min(fps, 60), pixFmt);
        }

        private static string BuildGdiGrabArgs(Drawing.Rectangle? regionPx, int fps, string pixFmt = "yuv420p")
        {
            if (regionPx == null)
            {
                return $"-f gdigrab -framerate {fps} -draw_mouse 1 -i desktop -vf \"scale=trunc(iw/2)*2:trunc(ih/2)*2,format={pixFmt}\"";
            }

            var r = regionPx.Value;
            int w = Math.Max(64, r.Width & ~1);
            int h = Math.Max(64, r.Height & ~1);
            return $"-f gdigrab -framerate {fps} -draw_mouse 1 -offset_x {r.Left} -offset_y {r.Top} -video_size {w}x{h} -i desktop -vf \"format={pixFmt}\"";
        }

        private string BuildEncoderArgs() => _detectedEncoder switch
        {
            "h264_amf" => "-c:v h264_amf -quality speed -rc cqp -qp_i 20 -qp_p 22 -pix_fmt yuv420p",
            "h264_nvenc" => "-c:v h264_nvenc -preset p4 -rc vbr -cq 20 -b:v 0 -pix_fmt yuv420p",
            "h264_qsv" => "-c:v h264_qsv -preset veryfast -global_quality 22 -pix_fmt nv12",
            _ => "-c:v libx264 -preset ultrafast -crf 21 -pix_fmt yuv420p"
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
                    long writtenBytes = 0;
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
                                long expectedEnd = (long)(videoClock.Elapsed.TotalSeconds * wf.AverageBytesPerSecond);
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
                                long expectedEnd = (long)(videoClock.Elapsed.TotalSeconds * wf.AverageBytesPerSecond);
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
            Thread.Sleep(120);

            lock (_audioLock)
            {
                try { _sysAudioWriter?.Flush(); _sysAudioWriter?.Dispose(); } catch { }
                _sysAudioWriter = null;
                try { _micAudioWriter?.Flush(); _micAudioWriter?.Dispose(); } catch { }
                _micAudioWriter = null;
            }

            try { _sysAudioCap?.Dispose(); } catch { }
            _sysAudioCap = null;
            try { _micAudioCap?.Dispose(); } catch { }
            _micAudioCap = null;
        }

        private static async Task<bool> MuxAudioIntoMp4Async(string ffmpeg, string rawVideo, string? sysWav, string? micWav, string outMp4)
        {
            string args;
            if (!string.IsNullOrEmpty(sysWav) && !string.IsNullOrEmpty(micWav))
            {
                args = $"-y -hide_banner -loglevel error -i \"{rawVideo}\" -i \"{sysWav}\" -i \"{micWav}\" -filter_complex \"[1:a][2:a]amix=inputs=2:duration=longest:dropout_transition=0[aout]\" -map 0:v:0 -map \"[aout]\" -c:v copy -c:a aac -b:a 192k -shortest -movflags +faststart \"{outMp4}\"";
            }
            else
            {
                string wav = !string.IsNullOrEmpty(sysWav) ? sysWav : micWav!;
                args = $"-y -hide_banner -loglevel error -i \"{rawVideo}\" -i \"{wav}\" -map 0:v:0 -map 1:a:0 -c:v copy -c:a aac -b:a 192k -shortest -movflags +faststart \"{outMp4}\"";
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
            CancellationToken ct)
        {
            string? ffmpeg = ConverterService.Shared.FfmpegPath;
            if (string.IsNullOrEmpty(ffmpeg) || !File.Exists(ffmpeg))
                throw new InvalidOperationException("未找到 FFmpeg 引擎，请先点击一键配置 FFmpeg");

            double start = Math.Max(0, startSeconds);
            double clipDuration = Math.Max(0.2, endSeconds - start);
            string destDir = saveToDesktop
                ? Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory)
                : RecordingsDirectory;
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
            string args = preset switch
            {
                RecordingExportPreset.CompressedMp4 =>
                    $"-y -ss {ss} -t {dur} -i \"{sourcePath}\" -c:v libx264 -preset veryfast -crf 26 -vf \"scale='min(1920,iw)':-2\" -pix_fmt yuv420p -c:a aac -b:a 128k -movflags +faststart \"{outPath}\"",
                RecordingExportPreset.Gif =>
                    $"-y -ss {ss} -t {dur} -i \"{sourcePath}\" -vf \"fps=15,scale='min(800,iw)':-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse\" \"{outPath}\"",
                _ =>
                    $"-y -ss {ss} -t {dur} -i \"{sourcePath}\" -c:v libx264 -preset veryfast -crf 18 -pix_fmt yuv420p -c:a aac -b:a 192k -movflags +faststart \"{outPath}\""
            };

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
                    _items.Insert(0, item);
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
                StatusToast?.Invoke("已保存录屏到桌面");
                ShelfService.RevealInExplorer(dest);
            }
            catch { }
        }

        public void Delete(RecordingItem item)
        {
            _items.RemoveAll(i => i.Id == item.Id);
            try { if (File.Exists(item.FilePath)) File.Delete(item.FilePath); } catch { }
            ItemsChanged?.Invoke();
        }

        public void ClearAll()
        {
            foreach (var item in _items.ToList())
            {
                try { if (File.Exists(item.FilePath)) File.Delete(item.FilePath); } catch { }
            }
            _items.Clear();
            ItemsChanged?.Invoke();
        }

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
