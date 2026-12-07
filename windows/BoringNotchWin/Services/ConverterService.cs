using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public enum ConverterPhase
    {
        Idle,
        Ready,
        Converting,
        Completed,
        Failed
    }

    /// <summary>
    /// Universal non-destructive Windows file format converter (1:1 macOS FileConverterManager):
    /// - Built-in native Image conversions (PNG / JPG / Compressed JPG / BMP / TIFF / ICO / Multi-image PDF)
    /// - Built-in Document/Text conversions (MD / HTML / TXT)
    /// - Video & Audio conversions via FFmpeg with real-time progress parsing + 1-click zero-config FFmpeg installer
    ///   (downloads essentials build to %LocalAppData%\BoringNotch\tools\ffmpeg.exe, zero admin required).
    /// </summary>
    public sealed class ConverterService
    {
        public static ConverterService Shared { get; } = new ConverterService();

        private static readonly HashSet<string> ImageExts = new(StringComparer.OrdinalIgnoreCase)
            { ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tif", ".tiff", ".webp", ".ico", ".heic" };
        private static readonly HashSet<string> DocExts = new(StringComparer.OrdinalIgnoreCase)
            { ".txt", ".md", ".markdown", ".html", ".htm", ".csv", ".json", ".xml" };
        private static readonly HashSet<string> VideoExts = new(StringComparer.OrdinalIgnoreCase)
            { ".mp4", ".mov", ".mkv", ".avi", ".webm", ".flv", ".wmv", ".m4v", ".ts" };
        private static readonly HashSet<string> AudioExts = new(StringComparer.OrdinalIgnoreCase)
            { ".mp3", ".wav", ".flac", ".m4a", ".aac", ".ogg", ".wma", ".opus" };

        private static readonly Regex DurationRegex = new(@"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)", RegexOptions.Compiled);
        private static readonly Regex TimeRegex = new(@"time=(\d+):(\d+):(\d+(?:\.\d+)?)", RegexOptions.Compiled);

        private readonly string _toolsDir;
        private readonly string _managedFfmpegPath;
        private Process? _activeFfmpeg;
        private CancellationTokenSource? _activeCts;

        public List<string> InputPaths { get; } = new();
        public ConverterSourceKind SourceKind { get; private set; } = ConverterSourceKind.Unknown;
        public List<ConverterTargetOption> TargetOptions { get; } = new();
        public ConverterPhase Phase { get; private set; } = ConverterPhase.Idle;
        public double Progress { get; private set; }
        public string ActiveTargetTitle { get; private set; } = "";
        public string StageText { get; private set; } = "";
        public string OutputPath { get; private set; } = "";
        public string ErrorMessage { get; private set; } = "";
        public bool IsDownloadingFfmpeg { get; private set; }

        public string? FfmpegPath { get; private set; }
        public bool IsFfmpegAvailable => !string.IsNullOrEmpty(FfmpegPath) && File.Exists(FfmpegPath);

        public event Action? StateChanged;

        private ConverterService()
        {
            _toolsDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "BoringNotch",
                "tools");
            _managedFfmpegPath = Path.Combine(_toolsDir, "ffmpeg.exe");
            RefreshFfmpegAvailability();
        }

        public void RefreshFfmpegAvailability()
        {
            FfmpegPath = LocateFfmpeg();
            StateChanged?.Invoke();
        }

        private string? LocateFfmpeg()
        {
            if (File.Exists(_managedFfmpegPath)) return _managedFfmpegPath;

            // Check PATH
            string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
            foreach (string dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
            {
                try
                {
                    string candidate = Path.Combine(dir.Trim(), "ffmpeg.exe");
                    if (File.Exists(candidate)) return candidate;
                }
                catch { }
            }

            // Common install locations (Scoop / Chocolatey / Winget)
            string user = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            string[] common =
            {
                Path.Combine(user, "scoop", "shims", "ffmpeg.exe"),
                @"C:\ProgramData\chocolatey\bin\ffmpeg.exe",
                @"C:\ffmpeg\bin\ffmpeg.exe"
            };
            return common.FirstOrDefault(File.Exists);
        }

        public void LoadFiles(IEnumerable<string> paths)
        {
            var valid = paths.Where(File.Exists).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
            if (valid.Count == 0) return;

            CancelActive();
            InputPaths.Clear();
            InputPaths.AddRange(valid);

            string ext = Path.GetExtension(valid[0]);
            SourceKind = ClassifyExtension(ext);
            BuildTargetOptions();

            Phase = ConverterPhase.Ready;
            Progress = 0;
            ErrorMessage = "";
            OutputPath = "";
            StageText = "";
            StateChanged?.Invoke();
        }

        public void ClearFiles()
        {
            CancelActive();
            InputPaths.Clear();
            TargetOptions.Clear();
            SourceKind = ConverterSourceKind.Unknown;
            Phase = ConverterPhase.Idle;
            Progress = 0;
            ErrorMessage = "";
            OutputPath = "";
            StateChanged?.Invoke();
        }

        public void ReturnToTargetSelection()
        {
            Phase = InputPaths.Count > 0 ? ConverterPhase.Ready : ConverterPhase.Idle;
            Progress = 0;
            ErrorMessage = "";
            StateChanged?.Invoke();
        }

        public string PrimaryFileName => InputPaths.Count == 0
            ? ""
            : (InputPaths.Count == 1 ? Path.GetFileName(InputPaths[0]) : $"{Path.GetFileName(InputPaths[0])} 等 {InputPaths.Count} 个文件");

        public string PrimaryExtensionUpper => InputPaths.Count == 0
            ? ""
            : Path.GetExtension(InputPaths[0]).TrimStart('.').ToUpperInvariant();

        public string TotalSizeLabel
        {
            get
            {
                long total = 0;
                foreach (string p in InputPaths)
                {
                    try { total += new FileInfo(p).Length; } catch { }
                }
                return ShelfFileItem.FormatBytes(total);
            }
        }

        private static ConverterSourceKind ClassifyExtension(string ext)
        {
            if (ImageExts.Contains(ext)) return ConverterSourceKind.Image;
            if (DocExts.Contains(ext)) return ConverterSourceKind.Document;
            if (VideoExts.Contains(ext)) return ConverterSourceKind.Video;
            if (AudioExts.Contains(ext)) return ConverterSourceKind.Audio;
            return ConverterSourceKind.Unknown;
        }

        private void BuildTargetOptions()
        {
            TargetOptions.Clear();
            string curExt = PrimaryExtensionUpper;

            switch (SourceKind)
            {
                case ConverterSourceKind.Image:
                    TargetOptions.Add(new ConverterTargetOption { Id = "img_pdf", Title = "PDF", Subtitle = InputPaths.Count > 1 ? $"合并 {InputPaths.Count} 张" : "单页文档", Accent = true });
                    if (curExt != "PNG") TargetOptions.Add(new ConverterTargetOption { Id = "img_png", Title = "PNG", Subtitle = "无损透明" });
                    if (curExt != "JPG" && curExt != "JPEG") TargetOptions.Add(new ConverterTargetOption { Id = "img_jpg", Title = "JPG", Subtitle = "高清 90%" });
                    TargetOptions.Add(new ConverterTargetOption { Id = "img_jpg_comp", Title = "压缩 JPG", Subtitle = "小体积 75%" });
                    TargetOptions.Add(new ConverterTargetOption { Id = "img_webp", Title = "WebP", Subtitle = "网页高压缩", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "img_ico", Title = "ICO", Subtitle = "256px 图标" });
                    TargetOptions.Add(new ConverterTargetOption { Id = "img_bmp", Title = "BMP", Subtitle = "无压缩位图" });
                    break;

                case ConverterSourceKind.Document:
                    TargetOptions.Add(new ConverterTargetOption { Id = "doc_html", Title = "HTML", Subtitle = "网页预览", Accent = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "doc_txt", Title = "TXT", Subtitle = "纯文本" });
                    TargetOptions.Add(new ConverterTargetOption { Id = "doc_md", Title = "Markdown", Subtitle = "MD 源码" });
                    break;

                case ConverterSourceKind.Video:
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_mp4", Title = "MP4", Subtitle = "通用 H.264", Accent = true, RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_mp4_comp", Title = "压缩 MP4", Subtitle = "发微信小体积", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_gif", Title = "GIF 动图", Subtitle = "15fps 高清", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_mov", Title = "MOV", Subtitle = "苹果兼容", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_mkv", Title = "MKV", Subtitle = "无损封装", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_mp3", Title = "提取 MP3", Subtitle = "音轨 320k", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_wav", Title = "提取 WAV", Subtitle = "无损音轨", RequiresFFmpeg = true });
                    break;

                case ConverterSourceKind.Audio:
                    TargetOptions.Add(new ConverterTargetOption { Id = "aud_mp3", Title = "MP3", Subtitle = "320kbps", Accent = true, RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "aud_wav", Title = "WAV", Subtitle = "无损 PCM", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "aud_flac", Title = "FLAC", Subtitle = "无损压缩", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "aud_m4a", Title = "M4A", Subtitle = "AAC 256k", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "aud_ogg", Title = "OGG", Subtitle = "开源高压缩", RequiresFFmpeg = true });
                    break;
            }
        }

        public async Task StartConversionAsync(ConverterTargetOption option)
        {
            if (InputPaths.Count == 0) return;

            if (option.RequiresFFmpeg && !IsFfmpegAvailable)
            {
                Phase = ConverterPhase.Failed;
                ErrorMessage = "此格式需要 FFmpeg 引擎，请点击下方「一键自动配置 FFmpeg」后重试";
                StateChanged?.Invoke();
                return;
            }

            CancelActive();
            var cts = new CancellationTokenSource();
            _activeCts = cts;

            Phase = ConverterPhase.Converting;
            ActiveTargetTitle = option.Title;
            Progress = 0.05;
            StageText = $"正在转换为 {option.Title}…";
            ErrorMessage = "";
            OutputPath = "";
            StateChanged?.Invoke();

            try
            {
                string src = InputPaths[0];
                string dir = Path.GetDirectoryName(src) ?? Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
                string stem = Path.GetFileNameWithoutExtension(src);
                string outFile;

                switch (option.Id)
                {
                    case "img_pdf":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, InputPaths.Count > 1 ? $"{stem}_合并" : stem, "pdf");
                        await Task.Run(() => ImageToolsService.MergeImagesToPdf(InputPaths, outFile), cts.Token);
                        break;
                    case "img_png":
                        outFile = await Task.Run(() => ImageToolsService.ConvertSingleImage(src, "png", 90, dir), cts.Token);
                        break;
                    case "img_jpg":
                        outFile = await Task.Run(() => ImageToolsService.ConvertSingleImage(src, "jpg", 90, dir), cts.Token);
                        break;
                    case "img_jpg_comp":
                        outFile = await Task.Run(() => ImageToolsService.ConvertSingleImage(src, "jpg", 74, dir), cts.Token);
                        break;
                    case "img_ico":
                        outFile = await Task.Run(() => ImageToolsService.ConvertSingleImage(src, "ico", 90, dir), cts.Token);
                        break;
                    case "img_bmp":
                        outFile = await Task.Run(() => ImageToolsService.ConvertSingleImage(src, "bmp", 90, dir), cts.Token);
                        break;
                    case "img_webp":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "webp");
                        await RunFfmpegAsync($"-y -i \"{src}\" -q:v 82 \"{outFile}\"", cts.Token);
                        break;

                    case "doc_html":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "html");
                        await Task.Run(() =>
                        {
                            string raw = File.ReadAllText(src, Encoding.UTF8);
                            string html = $"<!doctype html><html><head><meta charset=\"utf-8\"><title>{WebUtility.HtmlEncode(stem)}</title><style>body{{font-family:system-ui,-apple-system,sans-serif;max-width:860px;margin:40px auto;padding:0 20px;line-height:1.7;color:#111}}pre{{white-space:pre-wrap;font-family:inherit}}</style></head><body><pre>{WebUtility.HtmlEncode(raw)}</pre></body></html>";
                            File.WriteAllText(outFile, html, Encoding.UTF8);
                        }, cts.Token);
                        break;
                    case "doc_txt":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "txt");
                        await Task.Run(() =>
                        {
                            string raw = File.ReadAllText(src, Encoding.UTF8);
                            string stripped = Regex.Replace(raw, "<[^>]+>", "");
                            File.WriteAllText(outFile, WebUtility.HtmlDecode(stripped), Encoding.UTF8);
                        }, cts.Token);
                        break;
                    case "doc_md":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "md");
                        await Task.Run(() => File.Copy(src, outFile, overwrite: false), cts.Token);
                        break;

                    case "vid_mp4":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "mp4");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p -c:a aac -b:a 192k -movflags +faststart \"{outFile}\"", cts.Token);
                        break;
                    case "vid_mp4_comp":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, $"{stem}_压缩", "mp4");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c:v libx264 -preset veryfast -crf 27 -vf \"scale='min(1920,iw)':-2\" -pix_fmt yuv420p -c:a aac -b:a 128k -movflags +faststart \"{outFile}\"", cts.Token);
                        break;
                    case "vid_gif":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "gif");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vf \"fps=15,scale='min(720,iw)':-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse\" \"{outFile}\"", cts.Token);
                        break;
                    case "vid_mov":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "mov");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c:v libx264 -preset veryfast -crf 19 -c:a aac -b:a 192k \"{outFile}\"", cts.Token);
                        break;
                    case "vid_mkv":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "mkv");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c copy \"{outFile}\"", cts.Token);
                        break;
                    case "vid_mp3":
                    case "aud_mp3":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "mp3");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a libmp3lame -b:a 320k \"{outFile}\"", cts.Token);
                        break;
                    case "vid_wav":
                    case "aud_wav":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "wav");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a pcm_s16le \"{outFile}\"", cts.Token);
                        break;
                    case "aud_flac":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "flac");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a flac \"{outFile}\"", cts.Token);
                        break;
                    case "aud_m4a":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "m4a");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a aac -b:a 256k \"{outFile}\"", cts.Token);
                        break;
                    case "aud_ogg":
                        outFile = ImageToolsService.MakeUniqueOutputPath(dir, stem, "ogg");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a libvorbis -q:a 6 \"{outFile}\"", cts.Token);
                        break;

                    default:
                        throw new NotSupportedException($"暂不支持目标格式：{option.Title}");
                }

                if (cts.IsCancellationRequested) return;

                Progress = 1.0;
                OutputPath = outFile;
                Phase = ConverterPhase.Completed;
                StageText = "转换完成";
                StateChanged?.Invoke();
            }
            catch (OperationCanceledException)
            {
                Phase = ConverterPhase.Ready;
                Progress = 0;
                StageText = "已取消";
                StateChanged?.Invoke();
            }
            catch (Exception ex)
            {
                Phase = ConverterPhase.Failed;
                ErrorMessage = ex.Message;
                StateChanged?.Invoke();
            }
        }

        private async Task RunFfmpegAsync(string args, CancellationToken ct)
        {
            string? ffmpeg = FfmpegPath;
            if (string.IsNullOrEmpty(ffmpeg) || !File.Exists(ffmpeg))
                throw new InvalidOperationException("未找到 FFmpeg 引擎");

            var psi = new ProcessStartInfo(ffmpeg, args)
            {
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardError = true,
                RedirectStandardOutput = true
            };

            using var proc = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 FFmpeg");
            _activeFfmpeg = proc;
            double totalSeconds = 0;
            string lastErr = "";

            using var reg = ct.Register(() =>
            {
                try { if (!proc.HasExited) proc.Kill(entireProcessTree: true); } catch { }
            });

            while (!proc.StandardError.EndOfStream)
            {
                string? line = await proc.StandardError.ReadLineAsync(ct);
                if (string.IsNullOrEmpty(line)) continue;
                lastErr = line;

                if (totalSeconds <= 0)
                {
                    var dm = DurationRegex.Match(line);
                    if (dm.Success)
                    {
                        totalSeconds = ParseHms(dm.Groups[1].Value, dm.Groups[2].Value, dm.Groups[3].Value);
                    }
                }
                else
                {
                    var tm = TimeRegex.Match(line);
                    if (tm.Success)
                    {
                        double cur = ParseHms(tm.Groups[1].Value, tm.Groups[2].Value, tm.Groups[3].Value);
                        double ratio = Math.Clamp(cur / totalSeconds, 0.05, 0.98);
                        if (Math.Abs(ratio - Progress) >= 0.02)
                        {
                            Progress = ratio;
                            StageText = $"FFmpeg 转码中 ({(int)Math.Round(ratio * 100)}%)…";
                            StateChanged?.Invoke();
                        }
                    }
                }
            }

            await proc.WaitForExitAsync(ct);
            _activeFfmpeg = null;

            if (proc.ExitCode != 0)
            {
                throw new InvalidOperationException($"FFmpeg 转码失败：{(lastErr.Length > 90 ? lastErr.Substring(0, 90) : lastErr)}");
            }
        }

        private static double ParseHms(string h, string m, string s)
        {
            double hh = double.Parse(h, CultureInfo.InvariantCulture);
            double mm = double.Parse(m, CultureInfo.InvariantCulture);
            double ss = double.Parse(s, CultureInfo.InvariantCulture);
            return hh * 3600 + mm * 60 + ss;
        }

        /// <summary>
        /// Zero-config friend-friendly 1-click FFmpeg installer: downloads official essentials ZIP
        /// and extracts only ffmpeg.exe into %LocalAppData%\BoringNotch\tools\ffmpeg.exe (no admin needed).
        /// </summary>
        public async Task InstallFfmpegOneClickAsync()
        {
            if (IsDownloadingFfmpeg) return;
            IsDownloadingFfmpeg = true;
            Phase = ConverterPhase.Converting;
            ActiveTargetTitle = "配置 FFmpeg 引擎";
            Progress = 0.02;
            StageText = "正在下载官方精简 FFmpeg（首次配置，无需管理员权限）…";
            StateChanged?.Invoke();

            string tempZip = Path.Combine(Path.GetTempPath(), $"bn_ffmpeg_{Guid.NewGuid():N}.zip");
            try
            {
                Directory.CreateDirectory(_toolsDir);
                using var http = new HttpClient { Timeout = TimeSpan.FromMinutes(6) };
                http.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "BoringNotchWin/2.0");

                const string url = "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip";
                using var resp = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead);
                resp.EnsureSuccessStatusCode();

                long total = resp.Content.Headers.ContentLength ?? 0;
                await using (var netStream = await resp.Content.ReadAsStreamAsync())
                await using (var fs = File.Create(tempZip))
                {
                    byte[] buf = new byte[128 * 1024];
                    long readTotal = 0;
                    int read;
                    while ((read = await netStream.ReadAsync(buf)) > 0)
                    {
                        await fs.WriteAsync(buf.AsMemory(0, read));
                        readTotal += read;
                        if (total > 0)
                        {
                            double p = Math.Clamp((double)readTotal / total * 0.85, 0.04, 0.85);
                            if (Math.Abs(p - Progress) >= 0.02)
                            {
                                Progress = p;
                                StageText = $"正在下载 FFmpeg… {ShelfFileItem.FormatBytes(readTotal)} / {ShelfFileItem.FormatBytes(total)}";
                                StateChanged?.Invoke();
                            }
                        }
                    }
                }

                Progress = 0.90;
                StageText = "正在提取 ffmpeg.exe…";
                StateChanged?.Invoke();

                await Task.Run(() =>
                {
                    using var archive = ZipFile.OpenRead(tempZip);
                    var entry = archive.Entries.FirstOrDefault(e =>
                        e.FullName.EndsWith("/bin/ffmpeg.exe", StringComparison.OrdinalIgnoreCase) ||
                        e.Name.Equals("ffmpeg.exe", StringComparison.OrdinalIgnoreCase));
                    if (entry == null) throw new InvalidOperationException("压缩包中未找到 ffmpeg.exe");
                    entry.ExtractToFile(_managedFfmpegPath, overwrite: true);
                });

                RefreshFfmpegAvailability();
                Progress = 1.0;
                Phase = InputPaths.Count > 0 ? ConverterPhase.Ready : ConverterPhase.Idle;
                StageText = "FFmpeg 已就绪！";
            }
            catch (Exception ex)
            {
                Phase = ConverterPhase.Failed;
                ErrorMessage = $"FFmpeg 自动下载失败：{ex.Message}";
            }
            finally
            {
                IsDownloadingFfmpeg = false;
                try { if (File.Exists(tempZip)) File.Delete(tempZip); } catch { }
                StateChanged?.Invoke();
            }
        }

        public void CancelActive()
        {
            try { _activeCts?.Cancel(); } catch { }
            try { if (_activeFfmpeg != null && !_activeFfmpeg.HasExited) _activeFfmpeg.Kill(entireProcessTree: true); } catch { }
            _activeFfmpeg = null;
        }
    }
}
