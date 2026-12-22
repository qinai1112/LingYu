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
    public sealed partial class ScreenRecorderService
    {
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

    }
}
