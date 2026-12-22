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

    }
}
