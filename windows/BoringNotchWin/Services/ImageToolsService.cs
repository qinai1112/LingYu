using System;
using System.Collections.Generic;
using System.Globalization;
using System.IO;
using System.Linq;
using System.Runtime.InteropServices.WindowsRuntime;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Windows.Globalization;
using Windows.Graphics.Imaging;
using Windows.Media.Ocr;
using Windows.Storage.Streams;
using ZXing;
using ZXing.Common;
using Drawing = System.Drawing;
using DrawingImaging = System.Drawing.Imaging;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Native zero-bloat Windows image toolbox:
    /// - Offline Windows 11/10 OCR (Windows.Media.Ocr.OcrEngine, zh-Hans / en / user profile)
    /// - Offline QR code decoder (ZXing.Net on BGRA32 pixels)
    /// - Pure-C# multi-image PDF 1.4 generator (zero external PDF library bloat)
    /// - Smart JPEG compression & format conversion
    /// </summary>
    public static class ImageToolsService
    {
        /// <summary>
        /// Runs Windows native offline OCR on an image file (prefers Simplified Chinese, falls back to user profile language).
        /// </summary>
        public static async Task<(bool Ok, string TextOrError)> RecognizeTextOfflineAsync(string imagePath)
        {
            if (string.IsNullOrWhiteSpace(imagePath) || !File.Exists(imagePath))
                return (false, "图片文件不存在");

            try
            {
                byte[] bytes = await File.ReadAllBytesAsync(imagePath);
                using var stream = new InMemoryRandomAccessStream();
                await stream.WriteAsync(bytes.AsBuffer());
                stream.Seek(0);

                var decoder = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(stream);
                using var softwareBmp = await decoder.GetSoftwareBitmapAsync(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Premultiplied);

                var engine = ResolveBestOcrEngine();
                if (engine == null)
                {
                    return (false, "系统未安装 Windows OCR 语言包（请在 Windows 设置 → 时间和语言中启用中文或英文语言包）");
                }

                var result = await engine.RecognizeAsync(softwareBmp);
                if (result == null || result.Lines.Count == 0)
                {
                    return (false, "未在图片中识别到文字");
                }

                var sb = new StringBuilder();
                foreach (var line in result.Lines)
                {
                    string cleaned = CleanCjkOcrSpaces(line.Text);
                    if (!string.IsNullOrWhiteSpace(cleaned))
                    {
                        if (sb.Length > 0) sb.AppendLine();
                        sb.Append(cleaned);
                    }
                }

                string final = sb.ToString().Trim();
                return string.IsNullOrEmpty(final)
                    ? (false, "未在图片中识别到文字")
                    : (true, final);
            }
            catch (Exception ex)
            {
                return (false, $"离线文字识别失败：{ex.Message}");
            }
        }

        private static OcrEngine? ResolveBestOcrEngine()
        {
            try
            {
                var zh = new Language("zh-Hans-CN");
                if (OcrEngine.IsLanguageSupported(zh))
                {
                    var eng = OcrEngine.TryCreateFromLanguage(zh);
                    if (eng != null) return eng;
                }
            }
            catch { }

            try
            {
                var profile = OcrEngine.TryCreateFromUserProfileLanguages();
                if (profile != null) return profile;
            }
            catch { }

            try
            {
                foreach (var lang in OcrEngine.AvailableRecognizerLanguages)
                {
                    var eng = OcrEngine.TryCreateFromLanguage(lang);
                    if (eng != null) return eng;
                }
            }
            catch { }

            return null;
        }

        /// <summary>
        /// Windows.Media.Ocr inserts spaces between consecutive CJK characters; cleanly collapse spaces between CJK glyphs
        /// while keeping spaces between English words intact.
        /// </summary>
        private static string CleanCjkOcrSpaces(string raw)
        {
            if (string.IsNullOrWhiteSpace(raw)) return "";
            var sb = new StringBuilder(raw.Length);
            for (int i = 0; i < raw.Length; i++)
            {
                char c = raw[i];
                if (c == ' ' && i > 0 && i + 1 < raw.Length && IsCjk(raw[i - 1]) && IsCjk(raw[i + 1]))
                {
                    continue;
                }
                sb.Append(c);
            }
            return sb.ToString().Trim();
        }

        private static bool IsCjk(char c) =>
            (c >= 0x4E00 && c <= 0x9FFF) ||
            (c >= 0x3000 && c <= 0x303F) ||
            (c >= 0xFF00 && c <= 0xFFEF);

        /// <summary>
        /// Decodes QR codes or barcodes inside an image file offline using ZXing.Net.
        /// </summary>
        public static (bool Ok, string ContentOrError) DecodeQrCode(string imagePath)
        {
            if (string.IsNullOrWhiteSpace(imagePath) || !File.Exists(imagePath))
                return (false, "图片不存在");

            try
            {
                var bmp = new BitmapImage();
                bmp.BeginInit();
                bmp.CacheOption = BitmapCacheOption.OnLoad;
                bmp.UriSource = new Uri(imagePath);
                bmp.EndInit();
                bmp.Freeze();

                var bgra = new FormatConvertedBitmap(bmp, PixelFormats.Bgra32, null, 0);
                int w = bgra.PixelWidth;
                int h = bgra.PixelHeight;
                if (w <= 0 || h <= 0) return (false, "无效图片");

                byte[] pixels = new byte[w * h * 4];
                bgra.CopyPixels(pixels, w * 4, 0);

                var luminance = new RGBLuminanceSource(pixels, w, h, RGBLuminanceSource.BitmapFormat.BGRA32);
                var binary = new BinaryBitmap(new HybridBinarizer(luminance));
                var hints = new Dictionary<DecodeHintType, object>
                {
                    [DecodeHintType.TRY_HARDER] = true,
                    [DecodeHintType.CHARACTER_SET] = "UTF-8"
                };

                var reader = new MultiFormatReader();
                var result = reader.decode(binary, hints);
                if (result != null && !string.IsNullOrWhiteSpace(result.Text))
                {
                    return (true, result.Text.Trim());
                }
                return (false, "图中未检测到二维码");
            }
            catch (Exception ex)
            {
                return (false, $"二维码识别失败：{ex.Message}");
            }
        }

        private static void ApplyExifOrientation(Drawing.Image img)
        {
            const int ExifOrientationId = 0x0112;
            try
            {
                if (!img.PropertyIdList.Contains(ExifOrientationId)) return;
                var prop = img.GetPropertyItem(ExifOrientationId);
                if (prop?.Value == null || prop.Value.Length < 2) return;
                ushort orient = BitConverter.ToUInt16(prop.Value, 0);
                var flip = orient switch
                {
                    2 => Drawing.RotateFlipType.RotateNoneFlipX,
                    3 => Drawing.RotateFlipType.Rotate180FlipNone,
                    4 => Drawing.RotateFlipType.Rotate180FlipX,
                    5 => Drawing.RotateFlipType.Rotate90FlipX,
                    6 => Drawing.RotateFlipType.Rotate90FlipNone,
                    7 => Drawing.RotateFlipType.Rotate270FlipX,
                    8 => Drawing.RotateFlipType.Rotate270FlipNone,
                    _ => Drawing.RotateFlipType.RotateNoneFlipNone
                };
                if (flip != Drawing.RotateFlipType.RotateNoneFlipNone)
                {
                    img.RotateFlip(flip);
                }
                img.RemovePropertyItem(ExifOrientationId);
            }
            catch { }
        }

        /// <summary>
        /// Universal image loader: tries GDI+ first (applying EXIF orientation so portrait photos never save sideways)
        /// and seamlessly falls back to WinRT BitmapDecoder (respecting EXIF orientation via BitmapTransform)
        /// so modern formats (WebP, HEIC, HEIF, AVIF, TIFF) open cleanly without crashing.
        /// </summary>
        public static async Task<Drawing.Bitmap> LoadBitmapUniversalAsync(string sourcePath)
        {
            try
            {
                byte[] raw = await File.ReadAllBytesAsync(sourcePath);
                using var ms = new MemoryStream(raw);
                using var tmp = Drawing.Image.FromStream(ms);
                ApplyExifOrientation(tmp);
                return new Drawing.Bitmap(tmp);
            }
            catch
            {
                // Fallback: WinRT WIC BitmapDecoder (supports WebP / HEIC / HEIF / AVIF / TIFF / JXR with EXIF orientation)
                byte[] bytes = await File.ReadAllBytesAsync(sourcePath);
                using var srcStream = new InMemoryRandomAccessStream();
                await srcStream.WriteAsync(bytes.AsBuffer());
                srcStream.Seek(0);

                var decoder = await Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(srcStream);
                using var softwareBmp = await decoder.GetSoftwareBitmapAsync(
                    BitmapPixelFormat.Bgra8,
                    BitmapAlphaMode.Premultiplied,
                    new BitmapTransform(),
                    ExifOrientationMode.RespectExifOrientation,
                    ColorManagementMode.DoNotColorManage);

                using var pngStream = new InMemoryRandomAccessStream();
                var encoder = await Windows.Graphics.Imaging.BitmapEncoder.CreateAsync(
                    Windows.Graphics.Imaging.BitmapEncoder.PngEncoderId, pngStream);
                encoder.SetSoftwareBitmap(softwareBmp);
                await encoder.FlushAsync();
                pngStream.Seek(0);

                using var readStream = pngStream.AsStreamForRead();
                using var tmp = new Drawing.Bitmap(readStream);
                return new Drawing.Bitmap(tmp);
            }
        }

        public static void SaveBitmapWithFormat(Drawing.Image srcImg, string outPath, string targetExt, long jpegQuality = 88)
        {
            string ext = targetExt.TrimStart('.').ToLowerInvariant();
            if (ext == "jpg" || ext == "jpeg")
            {
                using var rgb = new Drawing.Bitmap(srcImg.Width, srcImg.Height, DrawingImaging.PixelFormat.Format24bppRgb);
                using (var g = Drawing.Graphics.FromImage(rgb))
                {
                    g.Clear(Drawing.Color.White);
                    g.DrawImage(srcImg, 0, 0, srcImg.Width, srcImg.Height);
                }
                SaveJpeg(rgb, outPath, jpegQuality);
            }
            else if (ext == "png")
            {
                srcImg.Save(outPath, DrawingImaging.ImageFormat.Png);
            }
            else if (ext == "bmp")
            {
                srcImg.Save(outPath, DrawingImaging.ImageFormat.Bmp);
            }
            else if (ext == "tif" || ext == "tiff")
            {
                srcImg.Save(outPath, DrawingImaging.ImageFormat.Tiff);
            }
            else if (ext == "ico")
            {
                SavePngInIco(srcImg, outPath);
            }
            else
            {
                srcImg.Save(outPath, DrawingImaging.ImageFormat.Png);
            }
        }

        /// <summary>
        /// Compresses or converts an image (including WebP/HEIC/AVIF/TIFF/PNG/JPG/BMP) cleanly without touching the original file.
        /// </summary>
        public static async Task<string> ConvertSingleImageAsync(string sourcePath, string targetExt, long jpegQuality = 88, string? targetDirectory = null)
        {
            string dir = string.IsNullOrWhiteSpace(targetDirectory)
                ? (Path.GetDirectoryName(sourcePath) ?? Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory))
                : targetDirectory;
            Directory.CreateDirectory(dir);

            string stem = Path.GetFileNameWithoutExtension(sourcePath);
            string ext = targetExt.TrimStart('.').ToLowerInvariant();
            string outPath = MakeUniqueOutputPath(dir, stem, ext);

            using var srcImg = await LoadBitmapUniversalAsync(sourcePath);
            SaveBitmapWithFormat(srcImg, outPath, ext, jpegQuality);
            return outPath;
        }

        public static string ConvertSingleImage(string sourcePath, string targetExt, long jpegQuality = 88, string? targetDirectory = null)
        {
            return ConvertSingleImageAsync(sourcePath, targetExt, jpegQuality, targetDirectory).GetAwaiter().GetResult();
        }

        private static void SaveJpeg(Drawing.Bitmap bmp, string path, long quality)
        {
            var codec = DrawingImaging.ImageCodecInfo.GetImageEncoders()
                .FirstOrDefault(c => c.FormatID == DrawingImaging.ImageFormat.Jpeg.Guid);
            if (codec == null)
            {
                bmp.Save(path, DrawingImaging.ImageFormat.Jpeg);
                return;
            }
            using var encParams = new DrawingImaging.EncoderParameters(1);
            encParams.Param[0] = new DrawingImaging.EncoderParameter(DrawingImaging.Encoder.Quality, Math.Clamp(quality, 30L, 100L));
            bmp.Save(path, codec, encParams);
        }

        private static void SavePngInIco(Drawing.Image src, string outPath)
        {
            using var resized = new Drawing.Bitmap(256, 256);
            using (var g = Drawing.Graphics.FromImage(resized))
            {
                g.InterpolationMode = Drawing.Drawing2D.InterpolationMode.HighQualityBicubic;
                g.Clear(Drawing.Color.Transparent);
                double scale = Math.Min(256.0 / src.Width, 256.0 / src.Height);
                int w = Math.Max(1, (int)Math.Round(src.Width * scale));
                int h = Math.Max(1, (int)Math.Round(src.Height * scale));
                g.DrawImage(src, (256 - w) / 2, (256 - h) / 2, w, h);
            }

            using var pngMs = new MemoryStream();
            resized.Save(pngMs, DrawingImaging.ImageFormat.Png);
            byte[] png = pngMs.ToArray();

            using var fs = File.Create(outPath);
            using var bw = new BinaryWriter(fs);
            bw.Write((ushort)0);     // reserved
            bw.Write((ushort)1);     // icon type
            bw.Write((ushort)1);     // count
            bw.Write((byte)0);       // width 256 -> 0
            bw.Write((byte)0);       // height 256 -> 0
            bw.Write((byte)0);       // palette
            bw.Write((byte)0);       // reserved
            bw.Write((ushort)1);     // color planes
            bw.Write((ushort)32);    // bpp
            bw.Write((uint)png.Length);
            bw.Write((uint)22);      // header (6) + entry (16)
            bw.Write(png);
        }

        /// <summary>
        /// Pure-C# standards-compliant PDF 1.4 writer that merges 1..N images (including WebP/HEIC/PNG/JPG) into a single crisp PDF.
        /// </summary>
        public static async Task<string> MergeImagesToPdfAsync(IReadOnlyList<string> imagePaths, string outputPath)
        {
            if (imagePaths.Count == 0) throw new ArgumentException("至少需要一张图片");
            string? dir = Path.GetDirectoryName(outputPath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);

            var pages = new List<(byte[] JpegBytes, int WidthPx, int HeightPx)>();
            foreach (string path in imagePaths)
            {
                if (!File.Exists(path)) continue;
                using var img = await LoadBitmapUniversalAsync(path);
                using var rgb = new Drawing.Bitmap(img.Width, img.Height, DrawingImaging.PixelFormat.Format24bppRgb);
                using (var g = Drawing.Graphics.FromImage(rgb))
                {
                    g.Clear(Drawing.Color.White);
                    g.DrawImage(img, 0, 0, img.Width, img.Height);
                }
                using var ms = new MemoryStream();
                var codec = DrawingImaging.ImageCodecInfo.GetImageEncoders()
                    .FirstOrDefault(c => c.FormatID == DrawingImaging.ImageFormat.Jpeg.Guid);
                if (codec != null)
                {
                    using var ep = new DrawingImaging.EncoderParameters(1);
                    ep.Param[0] = new DrawingImaging.EncoderParameter(DrawingImaging.Encoder.Quality, 90L);
                    rgb.Save(ms, codec, ep);
                }
                else
                {
                    rgb.Save(ms, DrawingImaging.ImageFormat.Jpeg);
                }
                pages.Add((ms.ToArray(), img.Width, img.Height));
            }

            if (pages.Count == 0) throw new InvalidOperationException("没有可用的图片文件");

            // PDF Object layout:
            // 1 = Catalog, 2 = Pages
            // For each page i (0..N-1):
            //   pageObj = 3 + i*3
            //   imgObj  = 4 + i*3
            //   cntObj  = 5 + i*3
            int totalObjects = 2 + pages.Count * 3;
            var offsets = new long[totalObjects + 1];

            using var fs = File.Create(outputPath);
            void WriteAscii(string s)
            {
                byte[] b = Encoding.ASCII.GetBytes(s);
                fs.Write(b, 0, b.Length);
            }

            WriteAscii("%PDF-1.4\n%\xE2\xE3\xCF\xD3\n");

            // Obj 1: Catalog
            offsets[1] = fs.Position;
            WriteAscii("1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");

            // Obj 2: Pages
            offsets[2] = fs.Position;
            var kids = string.Join(" ", Enumerable.Range(0, pages.Count).Select(i => $"{3 + i * 3} 0 R"));
            WriteAscii($"2 0 obj\n<< /Type /Pages /Kids [ {kids} ] /Count {pages.Count} >>\nendobj\n");

            for (int i = 0; i < pages.Count; i++)
            {
                var (jpeg, wPx, hPx) = pages[i];
                int pageObj = 3 + i * 3;
                int imgObj = 4 + i * 3;
                int cntObj = 5 + i * 3;

                double ptW = Math.Max(72.0, wPx * 0.75);
                double ptH = Math.Max(72.0, hPx * 0.75);
                string wStr = ptW.ToString("0.##", CultureInfo.InvariantCulture);
                string hStr = ptH.ToString("0.##", CultureInfo.InvariantCulture);

                offsets[pageObj] = fs.Position;
                WriteAscii(
                    $"{pageObj} 0 obj\n" +
                    $"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {wStr} {hStr}] " +
                    $"/Resources << /XObject << /Im0 {imgObj} 0 R >> >> /Contents {cntObj} 0 R >>\n" +
                    "endobj\n");

                offsets[imgObj] = fs.Position;
                WriteAscii(
                    $"{imgObj} 0 obj\n" +
                    $"<< /Type /XObject /Subtype /Image /Width {wPx} /Height {hPx} " +
                    $"/ColorSpace /DeviceRGB /BitsPerComponent 8 /Filter /DCTDecode /Length {jpeg.Length} >>\n" +
                    "stream\n");
                fs.Write(jpeg, 0, jpeg.Length);
                WriteAscii("\nendstream\nendobj\n");

                string contentCmd = $"q {wStr} 0 0 {hStr} 0 0 cm /Im0 Do Q\n";
                offsets[cntObj] = fs.Position;
                WriteAscii($"{cntObj} 0 obj\n<< /Length {contentCmd.Length} >>\nstream\n{contentCmd}endstream\nendobj\n");
            }

            long xrefPos = fs.Position;
            WriteAscii($"xref\n0 {totalObjects + 1}\n0000000000 65535 f \n");
            for (int obj = 1; obj <= totalObjects; obj++)
            {
                WriteAscii($"{offsets[obj]:0000000000} 00000 n \n");
            }
            WriteAscii($"trailer\n<< /Size {totalObjects + 1} /Root 1 0 R >>\nstartxref\n{xrefPos}\n%%EOF\n");
            return outputPath;
        }

        public static string MergeImagesToPdf(IReadOnlyList<string> imagePaths, string outputPath)
        {
            return MergeImagesToPdfAsync(imagePaths, outputPath).GetAwaiter().GetResult();
        }

        public static string MakeUniqueOutputPath(string dir, string stem, string ext)
        {
            string cleanExt = ext.TrimStart('.');
            string candidate = Path.Combine(dir, $"{stem}.{cleanExt}");
            int i = 1;
            while (File.Exists(candidate))
            {
                candidate = Path.Combine(dir, $"{stem} ({i}).{cleanExt}");
                i++;
            }
            return candidate;
        }
    }
}
