using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.IO.Compression;
using System.Linq;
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
    /// Full 1:1 macOS-parity universal non-destructive Windows file format converter:
    /// - Images (PNG/JPG/HEIC/HEIF/WebP/AVIF/TIFF/BMP/GIF/ICO) -> PDF / JPG / Compressed JPG / PNG / WebP / TIFF / BMP / ICO (single & multi-image batch)
    /// - PDF -> PNG (multi-page) / JPG (multi-page) / TXT / Word DOCX (native Windows.Data.Pdf + PdfPig, zero Office required)
    /// - Documents (DOCX/DOC/RTF/ODT/HTML/MD/TXT/CSV/JSON/XML) -> PDF (A4 paginated) / Word DOCX / HTML / RTF / TXT
    /// - Videos (14 formats) -> MP4 / Compressed MP4 / MOV / MKV / WebM / AVI / GIF / MP3 / M4A / WAV
    /// - Audio (10 formats) -> MP3 / M4A / WAV / FLAC / OGG
    /// Plus 1-click zero-config FFmpeg auto-installer (%LocalAppData%\BoringNotch\tools\ffmpeg.exe, zero admin).
    /// </summary>
    public sealed class ConverterService
    {

        private static readonly HashSet<string> ImageExts = new(StringComparer.OrdinalIgnoreCase)
            { ".png", ".jpg", ".jpeg", ".jfif", ".heic", ".heif", ".webp", ".tif", ".tiff", ".bmp", ".gif", ".avif", ".ico" };
        private static readonly HashSet<string> DocExts = new(StringComparer.OrdinalIgnoreCase)
            { ".docx", ".doc", ".rtf", ".odt", ".txt", ".md", ".markdown", ".html", ".htm", ".csv", ".json", ".xml" };
        private static readonly HashSet<string> VideoExts = new(StringComparer.OrdinalIgnoreCase)
            { ".mp4", ".mov", ".mkv", ".avi", ".flv", ".wmv", ".webm", ".m4v", ".ts", ".mts", ".mpg", ".mpeg", ".3gp", ".ogv" };
        private static readonly HashSet<string> AudioExts = new(StringComparer.OrdinalIgnoreCase)
            { ".mp3", ".m4a", ".wav", ".flac", ".aac", ".ogg", ".opus", ".wma", ".aiff", ".aif" };

        private static readonly Regex DurationRegex = new(@"Duration:\s*(\d+):(\d+):(\d+(?:\.\d+)?)", RegexOptions.Compiled);
        private static readonly Regex TimeRegex = new(@"time=(\d+):(\d+):(\d+(?:\.\d+)?)", RegexOptions.Compiled);

        public static ConverterService Shared { get; } = new ConverterService();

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
            _toolsDir = Path.Combine(AppPaths.LocalDataDir, "tools");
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

            // If multiple files dropped and all are images, keep all (merge PDF / batch convert); else first file
            var imageOnly = valid.Where(p => ImageExts.Contains(Path.GetExtension(p))).ToList();
            var chosen = (valid.Count > 1 && imageOnly.Count == valid.Count) ? imageOnly : new List<string> { valid[0] };

            CancelActive();
            InputPaths.Clear();
            InputPaths.AddRange(chosen);

            string ext = Path.GetExtension(chosen[0]);
            SourceKind = ClassifyExtension(ext);
            BuildTargetOptions();

            Progress = 0;
            OutputPath = "";
            StageText = "";
            if (SourceKind == ConverterSourceKind.Unknown || TargetOptions.Count == 0)
            {
                Phase = ConverterPhase.Failed;
                ErrorMessage = $"暂不支持转换 {(string.IsNullOrEmpty(ext) ? "未知" : ext.ToUpperInvariant())} 格式";
            }
            else
            {
                Phase = ConverterPhase.Ready;
                ErrorMessage = "";
            }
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
            : (InputPaths.Count > 1 ? $"{InputPaths.Count} 张图" : Path.GetExtension(InputPaths[0]).TrimStart('.').ToUpperInvariant());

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

        public static bool IsImageExtension(string ext) => ImageExts.Contains(ext);

        public static bool IsConvertibleExtension(string ext) =>
            ClassifyExtension(ext) != ConverterSourceKind.Unknown;

        private static ConverterSourceKind ClassifyExtension(string ext)
        {
            if (string.Equals(ext, ".pdf", StringComparison.OrdinalIgnoreCase)) return ConverterSourceKind.Pdf;
            if (ImageExts.Contains(ext)) return ConverterSourceKind.Image;
            if (DocExts.Contains(ext)) return ConverterSourceKind.Document;
            if (VideoExts.Contains(ext)) return ConverterSourceKind.Video;
            if (AudioExts.Contains(ext)) return ConverterSourceKind.Audio;
            return ConverterSourceKind.Unknown;
        }

        private void BuildTargetOptions()
        {
            TargetOptions.Clear();
            string rawExt = InputPaths.Count > 0 ? Path.GetExtension(InputPaths[0]).TrimStart('.').ToLowerInvariant() : "";
            string normExt = rawExt switch
            {
                "jpeg" or "jfif" => "jpg",
                "tif" => "tiff",
                "htm" => "html",
                "markdown" => "md",
                _ => rawExt
            };
            bool multi = InputPaths.Count > 1;

            switch (SourceKind)
            {
                case ConverterSourceKind.Image:
                    TargetOptions.Add(new ConverterTargetOption { Id = "img_pdf", Title = multi ? "合 PDF" : "PDF", Subtitle = multi ? $"合并 {InputPaths.Count} 页" : "导出文档", Accent = true });
                    if (multi || normExt != "jpg") TargetOptions.Add(new ConverterTargetOption { Id = "img_jpg", Title = "JPG", Subtitle = "通用高清" });
                    TargetOptions.Add(new ConverterTargetOption { Id = "img_jpg_comp", Title = "压缩 JPG", Subtitle = "小体积 74%" });
                    if (multi || normExt != "png") TargetOptions.Add(new ConverterTargetOption { Id = "img_png", Title = "PNG", Subtitle = "无损透明" });
                    if (multi || normExt != "webp") TargetOptions.Add(new ConverterTargetOption { Id = "img_webp", Title = "WebP", Subtitle = "网页高压缩", RequiresFFmpeg = true });
                    if (multi || normExt != "tiff") TargetOptions.Add(new ConverterTargetOption { Id = "img_tiff", Title = "TIFF", Subtitle = "印刷无损" });
                    if (multi || normExt != "bmp") TargetOptions.Add(new ConverterTargetOption { Id = "img_bmp", Title = "BMP", Subtitle = "无压缩位图" });
                    if (!multi && normExt != "ico") TargetOptions.Add(new ConverterTargetOption { Id = "img_ico", Title = "ICO", Subtitle = "256px 图标" });
                    break;

                case ConverterSourceKind.Pdf:
                    TargetOptions.Add(new ConverterTargetOption { Id = "pdf_png", Title = "PNG 图片", Subtitle = "高清逐页", Accent = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "pdf_jpg", Title = "JPG 图片", Subtitle = "小体积页图" });
                    TargetOptions.Add(new ConverterTargetOption { Id = "pdf_txt", Title = "TXT 文字", Subtitle = "提取全文" });
                    TargetOptions.Add(new ConverterTargetOption { Id = "pdf_docx", Title = "Word", Subtitle = "DOCX 文档" });
                    break;

                case ConverterSourceKind.Document:
                    TargetOptions.Add(new ConverterTargetOption { Id = "doc_pdf", Title = "PDF", Subtitle = "A4 分页", Accent = true });
                    if (normExt != "docx") TargetOptions.Add(new ConverterTargetOption { Id = "doc_docx", Title = "Word", Subtitle = "DOCX" });
                    if (normExt != "html") TargetOptions.Add(new ConverterTargetOption { Id = "doc_html", Title = "HTML", Subtitle = "网页" });
                    if (normExt != "rtf") TargetOptions.Add(new ConverterTargetOption { Id = "doc_rtf", Title = "RTF", Subtitle = "富文本" });
                    if (normExt != "txt") TargetOptions.Add(new ConverterTargetOption { Id = "doc_txt", Title = "TXT", Subtitle = "纯文本" });
                    break;

                case ConverterSourceKind.Video:
                    if (normExt != "mp4")
                    {
                        TargetOptions.Add(new ConverterTargetOption { Id = "vid_mp4", Title = "MP4", Subtitle = "通用高清", Accent = true, RequiresFFmpeg = true });
                        TargetOptions.Add(new ConverterTargetOption { Id = "vid_mp4_comp", Title = "MP4 压缩", Subtitle = "瘦身省空间", RequiresFFmpeg = true });
                    }
                    else
                    {
                        TargetOptions.Add(new ConverterTargetOption { Id = "vid_mp4_comp", Title = "MP4 压缩", Subtitle = "瘦身省空间", Accent = true, RequiresFFmpeg = true });
                    }
                    if (normExt != "mov") TargetOptions.Add(new ConverterTargetOption { Id = "vid_mov", Title = "MOV", Subtitle = "苹果兼容", RequiresFFmpeg = true });
                    if (normExt != "mkv") TargetOptions.Add(new ConverterTargetOption { Id = "vid_mkv", Title = "MKV", Subtitle = "无损封装", RequiresFFmpeg = true });
                    if (normExt != "webm") TargetOptions.Add(new ConverterTargetOption { Id = "vid_webm", Title = "WebM", Subtitle = "网页视频", RequiresFFmpeg = true });
                    if (normExt != "avi") TargetOptions.Add(new ConverterTargetOption { Id = "vid_avi", Title = "AVI", Subtitle = "传统兼容", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_gif", Title = "GIF 动图", Subtitle = "15fps 精简", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_mp3", Title = "提取 MP3", Subtitle = "音频 320k", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_m4a", Title = "提取 M4A", Subtitle = "AAC 音轨", RequiresFFmpeg = true });
                    TargetOptions.Add(new ConverterTargetOption { Id = "vid_wav", Title = "提取 WAV", Subtitle = "无损音轨", RequiresFFmpeg = true });
                    break;

                case ConverterSourceKind.Audio:
                    if (normExt != "mp3") TargetOptions.Add(new ConverterTargetOption { Id = "aud_mp3", Title = "MP3", Subtitle = "通用兼容", Accent = true, RequiresFFmpeg = true });
                    if (normExt != "m4a") TargetOptions.Add(new ConverterTargetOption { Id = "aud_m4a", Title = "M4A", Subtitle = "AAC 高效", Accent = normExt == "mp3", RequiresFFmpeg = true });
                    if (normExt != "wav") TargetOptions.Add(new ConverterTargetOption { Id = "aud_wav", Title = "WAV", Subtitle = "无损 PCM", RequiresFFmpeg = true });
                    if (normExt != "flac") TargetOptions.Add(new ConverterTargetOption { Id = "aud_flac", Title = "FLAC", Subtitle = "无损压缩", RequiresFFmpeg = true });
                    if (normExt != "ogg") TargetOptions.Add(new ConverterTargetOption { Id = "aud_ogg", Title = "OGG", Subtitle = "轻量高压缩", RequiresFFmpeg = true });
                    break;
            }

            if (SourceKind != ConverterSourceKind.Unknown && TargetOptions.Count > 0)
            {
                TargetOptions.Add(new ConverterTargetOption { Id = "archive_zip", Title = "打包 ZIP", Subtitle = "干净归档" });
            }
        }

        /// Shared output directory resolver across Windows file-processing modules (Converter / Archive / VideoTrim).
        /// Always defaults to the original source file's parent directory; only falls back to Desktop if the source
        /// lives inside %TEMP% / LingYu's internal AppData directory or a genuinely read-only volume.
        public static string ResolveWritableOutputDirectory(string sourcePath)
        {
            string desktop = Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
            if (string.IsNullOrWhiteSpace(sourcePath)) return desktop;

            try
            {
                string trimmed = sourcePath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                string? parent = Path.GetDirectoryName(trimmed);
                if (string.IsNullOrWhiteSpace(parent) || !Directory.Exists(parent))
                    return desktop;

                string fullParent = Path.GetFullPath(parent).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                string tempRoot = Path.GetFullPath(Path.GetTempPath()).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                string appDataRoot = Path.GetFullPath(AppPaths.LocalDataDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);

                bool isTempOrInternal =
                    fullParent.StartsWith(tempRoot, StringComparison.OrdinalIgnoreCase) ||
                    fullParent.StartsWith(appDataRoot, StringComparison.OrdinalIgnoreCase);

                if (!isTempOrInternal)
                {
                    string probe = Path.Combine(fullParent, $".lingyu_write_probe_{Guid.NewGuid():N}");
                    try
                    {
                        File.WriteAllBytes(probe, Array.Empty<byte>());
                        try { File.Delete(probe); } catch { }
                        return fullParent;
                    }
                    catch
                    {
                        // Read-only drive or ACL-denied folder -> fallback to Desktop
                    }
                }
            }
            catch { }

            return desktop;
        }

        public async Task StartConversionAsync(ConverterTargetOption option)
        {
            if (InputPaths.Count == 0) return;

            if (option.Id == "archive_zip")
            {
                ArchiveService.Shared.QuickPackToZip(InputPaths.ToList());
                return;
            }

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

            void ReportProgress(double p, string stage)
            {
                Progress = Math.Clamp(p, 0.05, 0.98);
                StageText = stage;
                StateChanged?.Invoke();
            }

            try
            {
                string src = InputPaths[0];
                string dir = ResolveWritableOutputDirectory(src);
                string stem = Path.GetFileNameWithoutExtension(src);
                string outPath;

                switch (option.Id)
                {
                    // --- IMAGES ---
                    case "img_pdf":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, InputPaths.Count > 1 ? $"{stem}_合并" : stem, "pdf");
                        await ImageToolsService.MergeImagesToPdfAsync(InputPaths, outPath);
                        break;
                    case "img_png":
                        outPath = await ConvertImagesBatchOrSingleAsync("png", 90, dir, ReportProgress, cts.Token);
                        break;
                    case "img_jpg":
                        outPath = await ConvertImagesBatchOrSingleAsync("jpg", 90, dir, ReportProgress, cts.Token);
                        break;
                    case "img_jpg_comp":
                        outPath = await ConvertImagesBatchOrSingleAsync("jpg", 74, dir, ReportProgress, cts.Token);
                        break;
                    case "img_tiff":
                        outPath = await ConvertImagesBatchOrSingleAsync("tiff", 95, dir, ReportProgress, cts.Token);
                        break;
                    case "img_bmp":
                        outPath = await ConvertImagesBatchOrSingleAsync("bmp", 90, dir, ReportProgress, cts.Token);
                        break;
                    case "img_ico":
                        outPath = await ImageToolsService.ConvertSingleImageAsync(src, "ico", 90, dir);
                        break;
                    case "img_webp":
                        if (InputPaths.Count > 1)
                        {
                            string batchDir = DocumentToolsService.MakeUniqueDirectory(dir, $"{stem}_WEBP批量");
                            for (int i = 0; i < InputPaths.Count; i++)
                            {
                                cts.Token.ThrowIfCancellationRequested();
                                ReportProgress(0.1 + 0.85 * (i / (double)InputPaths.Count), $"正在转换第 {i + 1} / {InputPaths.Count} 张…");
                                string itemOut = ImageToolsService.MakeUniqueOutputPath(batchDir, Path.GetFileNameWithoutExtension(InputPaths[i]), "webp");
                                await RunFfmpegAsync($"-y -i \"{InputPaths[i]}\" -q:v 82 \"{itemOut}\"", cts.Token);
                            }
                            outPath = batchDir;
                        }
                        else
                        {
                            outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "webp");
                            await RunFfmpegAsync($"-y -i \"{src}\" -q:v 82 \"{outPath}\"", cts.Token);
                        }
                        break;

                    // --- PDF INPUT ---
                    case "pdf_png":
                        outPath = await DocumentToolsService.RenderPdfToImagesAsync(src, "png", dir, ReportProgress, cts.Token);
                        break;
                    case "pdf_jpg":
                        outPath = await DocumentToolsService.RenderPdfToImagesAsync(src, "jpg", dir, ReportProgress, cts.Token);
                        break;
                    case "pdf_txt":
                        outPath = await Task.Run(() => DocumentToolsService.ConvertPdfToTxt(src, dir, ReportProgress, cts.Token), cts.Token);
                        break;
                    case "pdf_docx":
                        outPath = await Task.Run(() => DocumentToolsService.ConvertPdfToDocx(src, dir, ReportProgress, cts.Token), cts.Token);
                        break;

                    // --- DOCUMENTS ---
                    case "doc_pdf":
                        outPath = await DocumentToolsService.ConvertDocumentToPdfAsync(src, dir, ReportProgress, cts.Token);
                        break;
                    case "doc_docx":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "docx");
                        await Task.Run(() =>
                        {
                            string plain = DocumentToolsService.ReadDocumentPlainText(src);
                            DocumentToolsService.WriteDocxFromText(plain, outPath);
                        }, cts.Token);
                        break;
                    case "doc_html":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "html");
                        await Task.Run(() =>
                        {
                            string plain = DocumentToolsService.ReadDocumentPlainText(src);
                            string html = DocumentToolsService.BuildStyledHtml(stem, src, plain);
                            File.WriteAllText(outPath, html, Encoding.UTF8);
                        }, cts.Token);
                        break;
                    case "doc_rtf":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "rtf");
                        await Task.Run(() =>
                        {
                            string plain = DocumentToolsService.ReadDocumentPlainText(src);
                            DocumentToolsService.WriteRtfFromText(plain, outPath);
                        }, cts.Token);
                        break;
                    case "doc_txt":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "txt");
                        await Task.Run(() =>
                        {
                            string plain = DocumentToolsService.ReadDocumentPlainText(src);
                            File.WriteAllText(outPath, plain, new UTF8Encoding(encoderShouldEmitUTF8Identifier: true));
                        }, cts.Token);
                        break;

                    // --- VIDEO ---
                    case "vid_mp4":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "mp4");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c:v libx264 -preset veryfast -crf 20 -pix_fmt yuv420p -c:a aac -b:a 192k -movflags +faststart \"{outPath}\"", cts.Token);
                        break;
                    case "vid_mp4_comp":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, $"{stem}_压缩", "mp4");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c:v libx264 -preset veryfast -crf 27 -vf \"scale='min(1920,iw)':-2\" -pix_fmt yuv420p -c:a aac -b:a 128k -movflags +faststart \"{outPath}\"", cts.Token);
                        break;
                    case "vid_mov":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "mov");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c:v libx264 -preset veryfast -crf 19 -pix_fmt yuv420p -c:a aac -b:a 192k \"{outPath}\"", cts.Token);
                        break;
                    case "vid_mkv":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "mkv");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c copy \"{outPath}\"", cts.Token);
                        break;
                    case "vid_webm":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "webm");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c:v libvpx-vp9 -crf 32 -b:v 0 -deadline realtime -cpu-used 5 -c:a libopus -b:a 128k \"{outPath}\"", cts.Token);
                        break;
                    case "vid_avi":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "avi");
                        await RunFfmpegAsync($"-y -i \"{src}\" -c:v mpeg4 -q:v 4 -c:a libmp3lame -b:a 192k \"{outPath}\"", cts.Token);
                        break;
                    case "vid_gif":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "gif");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vf \"fps=15,scale='min(720,iw)':-1:flags=lanczos,split[s0][s1];[s0]palettegen[p];[s1][p]paletteuse\" \"{outPath}\"", cts.Token);
                        break;
                    case "vid_mp3":
                    case "aud_mp3":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "mp3");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a libmp3lame -b:a 320k \"{outPath}\"", cts.Token);
                        break;
                    case "vid_m4a":
                    case "aud_m4a":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "m4a");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a aac -b:a 256k \"{outPath}\"", cts.Token);
                        break;
                    case "vid_wav":
                    case "aud_wav":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "wav");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a pcm_s16le \"{outPath}\"", cts.Token);
                        break;

                    // --- AUDIO ---
                    case "aud_flac":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "flac");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a flac \"{outPath}\"", cts.Token);
                        break;
                    case "aud_ogg":
                        outPath = ImageToolsService.MakeUniqueOutputPath(dir, stem, "ogg");
                        await RunFfmpegAsync($"-y -i \"{src}\" -vn -c:a libvorbis -q:a 6 \"{outPath}\"", cts.Token);
                        break;

                    default:
                        throw new NotSupportedException($"暂不支持目标格式：{option.Title}");
                }

                if (cts.IsCancellationRequested) return;

                Progress = 1.0;
                OutputPath = outPath;
                Phase = ConverterPhase.Completed;
                OperationFeedback.Result(BoringNotchWin.Models.NotchTab.Convert);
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

        private async Task<string> ConvertImagesBatchOrSingleAsync(
            string targetExt,
            long jpegQuality,
            string parentDir,
            Action<double, string> reportProgress,
            CancellationToken ct)
        {
            if (InputPaths.Count == 1)
            {
                return await ImageToolsService.ConvertSingleImageAsync(InputPaths[0], targetExt, jpegQuality, parentDir);
            }

            string stem = Path.GetFileNameWithoutExtension(InputPaths[0]);
            string batchDir = DocumentToolsService.MakeUniqueDirectory(parentDir, $"{stem}_{targetExt.ToUpperInvariant()}批量");
            for (int i = 0; i < InputPaths.Count; i++)
            {
                ct.ThrowIfCancellationRequested();
                reportProgress(0.1 + 0.85 * (i / (double)InputPaths.Count), $"正在转换第 {i + 1} / {InputPaths.Count} 张…");
                await ImageToolsService.ConvertSingleImageAsync(InputPaths[i], targetExt, jpegQuality, batchDir);
            }
            return batchDir;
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
                RedirectStandardOutput = false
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

        public async Task InstallFfmpegOneClickAsync()
        {
            if (IsDownloadingFfmpeg) return;
            CancelActive();
            var cts = new CancellationTokenSource();
            _activeCts = cts;
            var ct = cts.Token;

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
                http.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "LingYu/4.2");

                const string url = "https://www.gyan.dev/ffmpeg/builds/ffmpeg-release-essentials.zip";
                using var resp = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, ct);
                resp.EnsureSuccessStatusCode();

                long total = resp.Content.Headers.ContentLength ?? 0;
                await using (var netStream = await resp.Content.ReadAsStreamAsync(ct))
                await using (var fs = File.Create(tempZip))
                {
                    byte[] buf = new byte[128 * 1024];
                    long readTotal = 0;
                    int read;
                    while ((read = await netStream.ReadAsync(buf, ct)) > 0)
                    {
                        await fs.WriteAsync(buf.AsMemory(0, read), ct);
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

                ct.ThrowIfCancellationRequested();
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
                }, ct);

                RefreshFfmpegAvailability();
                Progress = 1.0;
                Phase = InputPaths.Count > 0 ? ConverterPhase.Ready : ConverterPhase.Idle;
                StageText = "FFmpeg 已就绪！";
            }
            catch (OperationCanceledException)
            {
                Phase = InputPaths.Count > 0 ? ConverterPhase.Ready : ConverterPhase.Idle;
                Progress = 0;
                StageText = "已取消下载";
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
