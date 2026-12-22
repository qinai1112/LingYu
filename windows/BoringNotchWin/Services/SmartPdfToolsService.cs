using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Drawing;
using System.Drawing.Drawing2D;
using System.Drawing.Imaging;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;
using PdfSharp.Drawing;
using PdfSharp.Pdf;
using PdfSharp.Pdf.IO;
using Windows.Data.Pdf;
using Windows.Storage;
using Windows.Storage.Streams;
using IOPath = System.IO.Path;

namespace BoringNotchWin.Services
{
    public enum SmartFilePhase { Idle, Running, Completed, Failed }

    public sealed class SmartFileOptions
    {
        public List<string> InputPaths { get; set; } = new();
        public long? TargetMaxBytes { get; set; }
        public bool PreferOriginalResolution { get; set; } = true;
        public bool StripExif { get; set; } = true;
        public string ResizeMode { get; set; } = "keep"; // keep | maxEdge | exactFit | exactCrop | percent
        public int ResizeMaxEdge { get; set; } = 1920;
        public int ResizeWidth { get; set; } = 1920;
        public int ResizeHeight { get; set; } = 1080;
        public int ResizePercent { get; set; } = 75;
        public bool RenameEnabled { get; set; }
        public string RenamePrefix { get; set; } = "";
        public string RenameSuffix { get; set; } = "_opt";
        public string RenameFind { get; set; } = "";
        public string RenameReplace { get; set; } = "";
        public string RenameTemplate { get; set; } = "";
        public string OutputFormat { get; set; } = "keep"; // keep | jpg | png | webp
        public bool PackageAsZip { get; set; }
        public bool OverwriteOriginal { get; set; }
    }

    public sealed class SmartFileProcessorService
    {
        private static readonly HashSet<string> ImageExts = new(StringComparer.OrdinalIgnoreCase)
        {
            ".png", ".jpg", ".jpeg", ".bmp", ".gif", ".tif", ".tiff", ".webp"
        };

        // Shared MUST be declared AFTER all static readonly fields (C# static init red line)
        public static readonly SmartFileProcessorService Shared = new();

        public event Action? StateChanged;

        public List<string> InputPaths { get; private set; } = new();
        public SmartFilePhase Phase { get; private set; } = SmartFilePhase.Idle;
        public double Progress { get; private set; }
        public string StageText { get; private set; } = "";
        public string OutputPath { get; private set; } = "";
        public string SummaryText { get; private set; } = "";
        public string ErrorMessage { get; private set; } = "";

        private CancellationTokenSource? _cts;
        private readonly object _commitLock = new();
        private bool _committing;

        internal SmartFileProcessorService() { }

        public bool IsBusy => Phase == SmartFilePhase.Running;

        public long TotalInputBytes
        {
            get
            {
                long sum = 0;
                foreach (var p in InputPaths)
                {
                    try { if (File.Exists(p)) sum += new FileInfo(p).Length; } catch { }
                }
                return sum;
            }
        }

        public void LoadPaths(IEnumerable<string> paths, bool append = false)
        {
            if (IsBusy) return;
            var valid = paths.Where(p => !string.IsNullOrWhiteSpace(p) && File.Exists(p)).Distinct(StringComparer.OrdinalIgnoreCase).ToList();
            if (valid.Count == 0) return;
            if (append)
            {
                var set = new HashSet<string>(InputPaths, StringComparer.OrdinalIgnoreCase);
                foreach (var p in valid) if (set.Add(p)) InputPaths.Add(p);
            }
            else
            {
                InputPaths = valid;
            }
            Phase = SmartFilePhase.Idle;
            Progress = 0;
            StageText = "";
            OutputPath = "";
            SummaryText = "";
            ErrorMessage = "";
            StateChanged?.Invoke();
        }

        public void Clear()
        {
            if (IsBusy) return;
            InputPaths = new List<string>();
            Phase = SmartFilePhase.Idle;
            Progress = 0;
            StageText = "";
            OutputPath = "";
            SummaryText = "";
            ErrorMessage = "";
            StateChanged?.Invoke();
        }

        public void Cancel()
        {
            lock (_commitLock)
            {
                if (!IsBusy || _committing) return;
                _cts?.Cancel();
                StageText = "正在取消…";
            }
            StateChanged?.Invoke();
        }

        public static string ComputePreviewName(string samplePath, SmartFileOptions opt)
        {
            string origBase = IOPath.GetFileNameWithoutExtension(samplePath);
            string origExt = IOPath.GetExtension(samplePath).TrimStart('.').ToLowerInvariant();
            string outExt = ImageExts.Contains("." + origExt) ? ResolveExt(origExt, opt.OutputFormat) : origExt;
            string newBase = ComputeBaseName(origBase, 1, DateTime.Now.ToString("yyyyMMdd"), opt);
            return $"{IOPath.GetFileName(samplePath)} → {newBase}.{outExt}";
        }

        public void RunAsync(SmartFileOptions opt)
        {
            if (IsBusy || InputPaths.Count == 0) return;
            opt.InputPaths = new List<string>(InputPaths);

            _cts?.Cancel();
            _committing = false;
            _cts = new CancellationTokenSource();
            var ct = _cts.Token;

            Phase = SmartFilePhase.Running;
            Progress = 0.04;
            StageText = $"准备处理 {opt.InputPaths.Count} 个文件…";
            OutputPath = "";
            SummaryText = "";
            ErrorMessage = "";
            StateChanged?.Invoke();

            _ = Task.Run(() => Execute(opt, ct));
        }

        private void Execute(SmartFileOptions opt, CancellationToken ct)
        {
            string today = DateTime.Now.ToString("yyyyMMdd");
            string? stagingDir = opt.PackageAsZip
                ? IOPath.Combine(IOPath.GetTempPath(), $"LingYuSmartZip_{Guid.NewGuid():N}")
                : null;
            var pending = new List<(string Temp, string Target, FileInfo? Source)>();
            var reserved = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int written = 0;
            string Stage(string target, FileInfo? source = null)
            {
                string temp = IOPath.Combine(IOPath.GetDirectoryName(target)!, $".lingyu-{Guid.NewGuid():N}.tmp");
                pending.Add((temp, target, source));
                return temp;
            }

            try
            {
                if (stagingDir != null) Directory.CreateDirectory(stagingDir);
                long totalIn = 0;
                long totalOut = 0;
                var generated = new List<string>();
                int total = opt.InputPaths.Count;

                for (int i = 0; i < total; i++)
                {
                    ct.ThrowIfCancellationRequested();
                    string src = opt.InputPaths[i];
                    var original = new FileInfo(src);
                    if (!original.Exists || original.Attributes.HasFlag(System.IO.FileAttributes.ReparsePoint))
                        throw new IOException($"文件不存在或为链接：{original.Name}");

                    long srcLen = new FileInfo(src).Length;
                    totalIn += srcLen;

                    Progress = (double)i / Math.Max(1, total) * (opt.PackageAsZip ? 0.86 : 0.96);
                    StageText = $"正在处理 ({i + 1}/{total})：{IOPath.GetFileName(src)}";
                    PublishLiveProgress(Progress);
                    StateChanged?.Invoke();

                    string srcExt = IOPath.GetExtension(src).TrimStart('.').ToLowerInvariant();
                    string outExt = ResolveExt(srcExt, opt.OutputFormat);
                    string newBase = ComputeBaseName(IOPath.GetFileNameWithoutExtension(src), i + 1, today, opt);
                    string destDir = stagingDir ?? WritableDir(IOPath.GetDirectoryName(src));

                    bool image = ImageExts.Contains("." + srcExt);
                    if (!image) outExt = IOPath.GetExtension(src).TrimStart('.');
                    bool replace = image && opt.OverwriteOriginal && stagingDir == null && outExt == srcExt && !opt.RenameEnabled;
                    string suffix = outExt.Length > 0 ? "." + outExt : "";
                    string dest = replace ? src : UniquePath(IOPath.Combine(destDir, newBase + suffix), reserved);
                    reserved.Add(dest);
                    string temp = stagingDir == null ? Stage(dest, replace ? original : null) : dest;
                    if (image)
                    {
                        byte[] data = ProcessImage(src, outExt, opt, ct);
                        ct.ThrowIfCancellationRequested();
                        if (data.Length == 0 || data.LongLength > opt.TargetMaxBytes)
                            throw new IOException($"输出 {data.Length} 字节，未达到目标大小，请调整尺寸或更换格式");
                        using var stream = new FileStream(temp, FileMode.CreateNew, FileAccess.Write);
                        stream.Write(data);
                        totalOut += data.Length;
                    }
                    else
                    {
                        File.Copy(src, temp, overwrite: false);
                        totalOut += srcLen;
                    }
                    generated.Add(dest);
                }

                ct.ThrowIfCancellationRequested();
                if (generated.Count == 0) throw new InvalidOperationException("没有可处理的有效文件");

                string primaryOut = generated[0];
                long finalOutBytes = totalOut;

                if (opt.PackageAsZip)
                {
                    Progress = 0.92;
                    StageText = "正在打包为干净 ZIP…";
                    PublishLiveProgress(Progress);
                    StateChanged?.Invoke();

                    string firstSrc = opt.InputPaths[0];
                    string outDir = WritableDir(IOPath.GetDirectoryName(firstSrc));
                    string zipBase = total == 1
                        ? $"{IOPath.GetFileNameWithoutExtension(firstSrc)}_处理结果"
                        : $"灵屿批处理_{total}个文件_{today}";
                    string zipPath = UniquePath(IOPath.Combine(outDir, $"{zipBase}.zip"));

                    string tempZip = Stage(zipPath);
                    using (var zf = ZipFile.Open(tempZip, ZipArchiveMode.Create))
                    {
                        foreach (string f in generated)
                        {
                            ct.ThrowIfCancellationRequested();
                            zf.CreateEntryFromFile(f, IOPath.GetFileName(f), CompressionLevel.Optimal);
                        }
                    }
                    primaryOut = zipPath;
                    finalOutBytes = new FileInfo(tempZip).Length;
                }

                lock (_commitLock)
                {
                    ct.ThrowIfCancellationRequested();
                    _committing = true;
                    StageText = "正在保存…";
                }
                foreach (var entry in pending)
                {
                    if (entry.Source is { } before)
                    {
                        var now = new FileInfo(entry.Target);
                        if (!now.Exists || now.Attributes.HasFlag(System.IO.FileAttributes.ReparsePoint) ||
                            now.Length != before.Length || now.LastWriteTimeUtc != before.LastWriteTimeUtc ||
                            now.CreationTimeUtc != before.CreationTimeUtc)
                            throw new IOException("原文件已变化，请重新选择");
                        File.Replace(entry.Temp, entry.Target, null);
                    }
                    else File.Move(entry.Temp, entry.Target, overwrite: false);
                    written++;
                }
                OutputPath = primaryOut;
                SummaryText = FormatSummary(totalIn, finalOutBytes, total, opt.PackageAsZip);
                Progress = 1.0;
                StageText = "处理完成";
                Phase = SmartFilePhase.Completed;

                LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
                {
                    Id = "local.smartfile",
                    Source = LiveActivitySource.LocalApi,
                    Priority = 72,
                    Status = LiveActivityStatus.Success,
                    Progress = 1.0,
                    Title = "✓ 智能处理完成",
                    CompactText = SummaryText,
                    Icon = "check",
                    AccentHex = "#22C55E",
                    ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(6)
                });
                StateChanged?.Invoke();
            }
            catch (OperationCanceledException)
            {
                LiveActivityHub.Shared.RemoveExternal("local.smartfile");
                Phase = SmartFilePhase.Idle;
                StateChanged?.Invoke();
            }
            catch (Exception ex)
            {
                LiveActivityHub.Shared.RemoveExternal("local.smartfile");
                Phase = SmartFilePhase.Failed;
                ErrorMessage = written == 0 ? ex.Message : $"已保存 {written} 项，后续失败：{ex.Message}";
                StateChanged?.Invoke();
            }
            finally
            {
                foreach (var entry in pending) { try { File.Delete(entry.Temp); } catch { } }
                if (stagingDir != null)
                {
                    try { Directory.Delete(stagingDir, recursive: true); } catch { }
                }
            }
        }

        private static byte[] ProcessImage(string srcPath, string targetExt, SmartFileOptions opt, CancellationToken ct)
        {
            using var raw = new Bitmap(srcPath);
            if (raw.FrameDimensionsList.Any(id => raw.GetFrameCount(new FrameDimension(id)) > 1))
                throw new InvalidOperationException("暂不支持多帧图片，请先拆分");
            System.Windows.Media.Imaging.BitmapMetadata? metadata = null;
            if (!opt.StripExif && raw.PropertyIdList.Length > 0)
            {
                if (targetExt is not ("jpg" or "jpeg") || raw.RawFormat.Guid != ImageFormat.Jpeg.Guid)
                    throw new InvalidOperationException("仅 JPEG 转 JPEG 支持保留相机信息。其他格式请启用去 EXIF");
                using var input = File.OpenRead(srcPath);
                var frame = System.Windows.Media.Imaging.BitmapFrame.Create(input,
                    System.Windows.Media.Imaging.BitmapCreateOptions.PreservePixelFormat,
                    System.Windows.Media.Imaging.BitmapCacheOption.OnLoad);
                metadata = (frame.Metadata as System.Windows.Media.Imaging.BitmapMetadata)?.Clone()
                    ?? throw new InvalidOperationException("无法读取相机信息");
                metadata.SetQuery("/app1/ifd/{ushort=274}", (ushort)1);
            }
            byte[] Encode(Bitmap image, string ext, int quality)
            {
                ct.ThrowIfCancellationRequested();
                return EncodeBitmap(image, ext, quality, metadata);
            }
            // Apply EXIF orientation upright & strip EXIF cleanly by drawing onto fresh pixel buffer
            ApplyExifOrientation(raw);
            using var upright = CloneCleanBitmap(raw, raw.Width, raw.Height, cropToFill: false);

            using var resized = ApplyRequestedResize(upright, opt);
            bool isLossy = targetExt is "jpg" or "jpeg" or "webp";

            if (!opt.TargetMaxBytes.HasValue || opt.TargetMaxBytes.Value <= 8192)
            {
                return Encode(resized, targetExt, quality: 88);
            }

            long limit = opt.TargetMaxBytes.Value;

            if (isLossy)
            {
                byte[] hiData = Encode(resized, targetExt, 92);
                if (hiData.Length <= limit) return hiData;

                int minFloor = opt.PreferOriginalResolution ? 44 : 62;
                byte[] floorData = Encode(resized, targetExt, minFloor);
                if (floorData.Length <= limit)
                {
                    int lo = minFloor;
                    int hi = 92;
                    byte[] best = floorData;
                    for (int iter = 0; iter < 7 && lo <= hi; iter++)
                    {
                        int mid = (lo + hi) / 2;
                        byte[] cand = Encode(resized, targetExt, mid);
                        if (cand.Length <= limit) { best = cand; lo = mid + 1; }
                        else { hi = mid - 1; }
                    }
                    return best;
                }

                // Stage 2: Gentle downscale when floor quality still exceeds target size
                Bitmap current = (Bitmap)resized.Clone();
                byte[] bestData = floorData;
                try
                {
                    for (int step = 0; step < 9; step++)
                    {
                        int nw = Math.Max(1, (int)Math.Round(current.Width * 0.85));
                        int nh = Math.Max(1, (int)Math.Round(current.Height * 0.85));
                        var next = CloneCleanBitmap(current, nw, nh, cropToFill: false);
                        current.Dispose();
                        current = next;

                        int qTry = opt.PreferOriginalResolution ? 58 : 72;
                        byte[] cand = Encode(current, targetExt, qTry);
                        bestData = cand;
                        if (cand.Length <= limit)
                        {
                            byte[] higher = Encode(current, targetExt, Math.Min(86, qTry + 16));
                            return higher.Length <= limit ? higher : cand;
                        }
                    }
                }
                finally
                {
                    current.Dispose();
                }
                return bestData;
            }
            else
            {
                byte[] direct = Encode(resized, targetExt, 90);
                if (direct.Length <= limit) return direct;
                Bitmap current = (Bitmap)resized.Clone();
                byte[] best = direct;
                try
                {
                    for (int step = 0; step < 20; step++)
                    {
                        int nw = Math.Max(1, (int)Math.Round(current.Width * 0.82));
                        int nh = Math.Max(1, (int)Math.Round(current.Height * 0.82));
                        var next = CloneCleanBitmap(current, nw, nh, cropToFill: false);
                        current.Dispose();
                        current = next;
                        byte[] cand = Encode(current, targetExt, 90);
                        best = cand;
                        if (cand.Length <= limit) return cand;
                    }
                }
                finally { current.Dispose(); }
                return best;
            }
        }

        private static Bitmap ApplyRequestedResize(Bitmap src, SmartFileOptions opt)
        {
            int w = src.Width, h = src.Height;
            switch (opt.ResizeMode)
            {
                case "maxEdge":
                    int lim = Math.Max(64, opt.ResizeMaxEdge);
                    int curMax = Math.Max(w, h);
                    if (curMax <= lim) return (Bitmap)src.Clone();
                    double r1 = (double)lim / curMax;
                    return CloneCleanBitmap(src, Math.Max(1, (int)Math.Round(w * r1)), Math.Max(1, (int)Math.Round(h * r1)), false);
                case "exactFit":
                    int tw = Math.Max(64, opt.ResizeWidth), th = Math.Max(64, opt.ResizeHeight);
                    double r2 = Math.Min((double)tw / w, (double)th / h);
                    return CloneCleanBitmap(src, Math.Max(1, (int)Math.Round(w * r2)), Math.Max(1, (int)Math.Round(h * r2)), false);
                case "exactCrop":
                    return CloneCleanBitmap(src, Math.Max(64, opt.ResizeWidth), Math.Max(64, opt.ResizeHeight), true);
                case "percent":
                    int pct = Math.Clamp(opt.ResizePercent, 10, 200);
                    if (pct == 100) return (Bitmap)src.Clone();
                    return CloneCleanBitmap(src, Math.Max(1, (int)Math.Round(w * pct / 100.0)), Math.Max(1, (int)Math.Round(h * pct / 100.0)), false);
                default:
                    return (Bitmap)src.Clone();
            }
        }

        private static Bitmap CloneCleanBitmap(Bitmap src, int targetW, int targetH, bool cropToFill)
        {
            var dst = new Bitmap(targetW, targetH, PixelFormat.Format32bppArgb);
            using var g = Graphics.FromImage(dst);
            g.CompositingQuality = CompositingQuality.HighQuality;
            g.InterpolationMode = InterpolationMode.HighQualityBicubic;
            g.SmoothingMode = SmoothingMode.HighQuality;
            if (cropToFill)
            {
                double sx = (double)targetW / src.Width;
                double sy = (double)targetH / src.Height;
                double scale = Math.Max(sx, sy);
                float dw = (float)(src.Width * scale);
                float dh = (float)(src.Height * scale);
                float dx = (targetW - dw) * 0.5f;
                float dy = (targetH - dh) * 0.5f;
                g.DrawImage(src, dx, dy, dw, dh);
            }
            else
            {
                g.DrawImage(src, 0, 0, targetW, targetH);
            }
            return dst;
        }

        private static void ApplyExifOrientation(Bitmap bmp)
        {
            const int orientationId = 0x0112;
            if (!bmp.PropertyIdList.Contains(orientationId)) return;
            try
            {
                var prop = bmp.GetPropertyItem(orientationId);
                if (prop?.Value == null || prop.Value.Length < 2) return;
                int val = BitConverter.ToUInt16(prop.Value, 0);
                var flip = val switch
                {
                    2 => RotateFlipType.RotateNoneFlipX,
                    3 => RotateFlipType.Rotate180FlipNone,
                    4 => RotateFlipType.Rotate180FlipX,
                    5 => RotateFlipType.Rotate90FlipX,
                    6 => RotateFlipType.Rotate90FlipNone,
                    7 => RotateFlipType.Rotate270FlipX,
                    8 => RotateFlipType.Rotate270FlipNone,
                    _ => RotateFlipType.RotateNoneFlipNone
                };
                if (flip != RotateFlipType.RotateNoneFlipNone) bmp.RotateFlip(flip);
            }
            catch { }
        }

        private static byte[] EncodeBitmap(Bitmap bmp, string ext, int quality, System.Windows.Media.Imaging.BitmapMetadata? metadata)
        {
            string lower = ext.ToLowerInvariant();
            if (lower is "png" or "bmp" or "tif" or "tiff" or "gif")
            {
                using var ms = new MemoryStream();
                bmp.Save(ms, lower switch
                {
                    "bmp" => ImageFormat.Bmp, "gif" => ImageFormat.Gif,
                    "tiff" or "tif" => ImageFormat.Tiff, _ => ImageFormat.Png
                });
                return ms.ToArray();
            }

            if (lower == "webp")
            {
                string? ffmpeg = FindFfmpeg();
                if (!string.IsNullOrEmpty(ffmpeg))
                {
                    string tmpIn = IOPath.Combine(IOPath.GetTempPath(), $"ly_w_{Guid.NewGuid():N}.png");
                    string tmpOut = IOPath.Combine(IOPath.GetTempPath(), $"ly_w_{Guid.NewGuid():N}.webp");
                    try
                    {
                        bmp.Save(tmpIn, ImageFormat.Png);
                        var psi = new ProcessStartInfo(ffmpeg, $"-y -i \"{tmpIn}\" -c:v libwebp -quality {Math.Clamp(quality, 10, 100)} \"{tmpOut}\"")
                        {
                            CreateNoWindow = true,
                            UseShellExecute = false
                        };
                        using var p = Process.Start(psi);
                        if (p != null && !p.WaitForExit(15000)) { p.Kill(true); p.WaitForExit(); }
                        if (p?.ExitCode == 0 && File.Exists(tmpOut))
                        {
                            var data = File.ReadAllBytes(tmpOut);
                            if (data.Length >= 12 && data.AsSpan(8, 4).SequenceEqual("WEBP"u8)) return data;
                        }
                    }
                    catch { }
                    finally
                    {
                        try { File.Delete(tmpIn); } catch { }
                        try { File.Delete(tmpOut); } catch { }
                    }
                }
            }

            if (lower is not ("jpg" or "jpeg"))
                throw new InvalidOperationException($"无法编码 {ext}，请更换输出格式或检查 FFmpeg");
            using var jpgBmp = new Bitmap(bmp.Width, bmp.Height, PixelFormat.Format24bppRgb);
            using (var g = Graphics.FromImage(jpgBmp))
            {
                g.Clear(Color.White);
                g.DrawImage(bmp, 0, 0, bmp.Width, bmp.Height);
            }
            if (metadata != null)
            {
                using var pixelBuffer = new MemoryStream();
                jpgBmp.Save(pixelBuffer, ImageFormat.Bmp);
                pixelBuffer.Position = 0;
                var pixels = System.Windows.Media.Imaging.BitmapFrame.Create(pixelBuffer);
                var jpeg = new System.Windows.Media.Imaging.JpegBitmapEncoder { QualityLevel = quality };
                jpeg.Frames.Add(System.Windows.Media.Imaging.BitmapFrame.Create(pixels, null, metadata, null));
                using var output = new MemoryStream();
                jpeg.Save(output);
                return output.ToArray();
            }
            var encoder = ImageCodecInfo.GetImageEncoders().First(c => c.FormatID == ImageFormat.Jpeg.Guid);
            using var encParams = new EncoderParameters(1);
            encParams.Param[0] = new EncoderParameter(Encoder.Quality, Math.Clamp(quality, 10L, 100L));
            using var outMs = new MemoryStream();
            jpgBmp.Save(outMs, encoder, encParams);
            return outMs.ToArray();
        }

        private static string? FindFfmpeg()
        {
            string[] candidates =
            {
                IOPath.Combine(AppPaths.LocalDataDir, "tools", "ffmpeg.exe"),
                IOPath.Combine(AppPaths.LocalDataDir, "bin", "ffmpeg.exe"),
                IOPath.Combine(AppPaths.LocalDataDir, "ffmpeg", "ffmpeg.exe")
            };
            foreach (var c in candidates) if (File.Exists(c)) return c;
            return null;
        }

        private static string ResolveExt(string srcExt, string requested)
        {
            return requested.ToLowerInvariant() switch
            {
                "jpg" or "jpeg" => "jpg",
                "png" => "png",
                "webp" => "webp",
                _ => string.IsNullOrEmpty(srcExt) ? "jpg" : srcExt
            };
        }

        private static string ComputeBaseName(string origBase, int index, string today, SmartFileOptions opt)
        {
            if (opt.RenameEnabled)
            {
                string tpl = (opt.RenameTemplate ?? "").Trim();
                if (!string.IsNullOrEmpty(tpl))
                {
                    string r = tpl
                        .Replace("{name}", origBase, StringComparison.Ordinal)
                        .Replace("{date}", today, StringComparison.Ordinal)
                        .Replace("{001}", index.ToString("D3"), StringComparison.Ordinal)
                        .Replace("{01}", index.ToString("D2"), StringComparison.Ordinal)
                        .Replace("{n}", index.ToString(), StringComparison.Ordinal);
                    if (!string.IsNullOrEmpty(opt.RenameFind))
                        r = r.Replace(opt.RenameFind, opt.RenameReplace ?? "", StringComparison.Ordinal);
                    return SanitizeFileName(r, $"{origBase}_opt");
                }
                string b = origBase;
                if (!string.IsNullOrEmpty(opt.RenameFind))
                    b = b.Replace(opt.RenameFind, opt.RenameReplace ?? "", StringComparison.Ordinal);
                return SanitizeFileName($"{opt.RenamePrefix}{b}{opt.RenameSuffix}", $"{origBase}_opt");
            }
            return opt.OverwriteOriginal ? origBase : $"{origBase}_opt";
        }

        private static string SanitizeFileName(string name, string fallback)
        {
            foreach (char c in IOPath.GetInvalidFileNameChars()) name = name.Replace(c, '_');
            name = name.Trim();
            return string.IsNullOrEmpty(name) ? fallback : name;
        }

        private static string WritableDir(string? dir)
        {
            if (!string.IsNullOrEmpty(dir) && Directory.Exists(dir)) return dir;
            return Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory);
        }

        private static string UniquePath(string path, HashSet<string>? reserved = null)
        {
            if (!IOPath.Exists(path) && reserved?.Contains(path) != true) return path;
            string dir = IOPath.GetDirectoryName(path) ?? "";
            string baseName = IOPath.GetFileNameWithoutExtension(path);
            string ext = IOPath.GetExtension(path);
            for (int i = 1; i <= 999; i++)
            {
                string c = IOPath.Combine(dir, $"{baseName}_{i}{ext}");
                if (!IOPath.Exists(c) && reserved?.Contains(c) != true) return c;
            }
            return IOPath.Combine(dir, $"{baseName}_{DateTimeOffset.UtcNow.ToUnixTimeSeconds()}{ext}");
        }

        private static void PublishLiveProgress(double progress)
        {
            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
            {
                Id = "local.smartfile",
                Source = LiveActivitySource.LocalApi,
                Priority = 62,
                Status = LiveActivityStatus.Running,
                Progress = progress,
                Title = "智能文件处理中",
                CompactText = $"{(int)Math.Round(progress * 100)}%",
                Icon = "sparkles",
                AccentHex = "#38BDF8",
                ExpiresAt = DateTimeOffset.UtcNow.AddSeconds(30)
            });
        }

        public static string FormatBytes(long bytes)
        {
            if (bytes >= 1024 * 1024) return $"{bytes / (1024.0 * 1024.0):0.##} MB";
            if (bytes >= 1024) return $"{bytes / 1024.0:0.#} KB";
            return $"{bytes} B";
        }

        private static string FormatSummary(long inBytes, long outBytes, int count, bool zipped)
        {
            int pct = inBytes > 0 ? (int)Math.Round((outBytes - inBytes) / (double)inBytes * 100.0) : 0;
            string pctStr = pct <= 0 ? $"{pct}%" : $"+{pct}%";
            string prefix = zipped ? "已打包 " : (count > 1 ? $"{count} 个文件 " : "");
            return $"{prefix}{FormatBytes(inBytes)} → {FormatBytes(outBytes)} ({pctStr})";
        }
    }

}
