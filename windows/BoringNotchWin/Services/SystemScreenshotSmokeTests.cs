using System;
using System.IO;
using System.Threading.Tasks;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace BoringNotchWin.Services
{
    internal static class SystemScreenshotSmokeTests
    {
        internal static async Task RunAsync()
        {
            RunStitcherTests();

            if (!SystemScreenshotImport.IsSnippingTool("SnippingTool") ||
                !SystemScreenshotImport.IsSnippingTool("ScreenClippingHost") ||
                SystemScreenshotImport.IsSnippingTool("Photos") ||
                !SystemScreenshotImport.IsScreenshotName("屏幕截图 2026-12-14 230415.png") ||
                !SystemScreenshotImport.IsScreenshotName("Screenshot (17).png") ||
                SystemScreenshotImport.IsScreenshotName("photo.png"))
                throw new InvalidOperationException("System snip source filtering failed");

            // Exercise the actual file watcher and gallery only in an empty, isolated CI profile.
            if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable("LINGYU_DATA_DIR")) ||
                ScreenshotService.Shared.Items.Count != 0) return;
            string dir = Directory.CreateDirectory(Path.Combine(AppPaths.LocalDataDir, "FakeSystemSnips")).FullName;
            var image = BitmapSource.Create(64, 32, 96, 96, PixelFormats.Bgr24, null, new byte[64 * 32 * 3], 64 * 3);
            image.Freeze();
            using var importer = new SystemScreenshotImport();
            importer.Enable(true, dir);
            string file = Path.Combine(dir, "屏幕截图 2026-12-14 230415.png");
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(image));
            using (var output = File.Create(file)) encoder.Save(output);
            for (int i = 0; i < 40 && ScreenshotService.Shared.Items.Count == 0; i++) await Task.Delay(100);
            if (ScreenshotService.Shared.Items.Count != 1 || !File.Exists(file) ||
                ScreenshotService.Shared.Items[0].PixelWidth != 64)
                throw new InvalidOperationException("System screenshot did not enter the gallery");
            await importer.ImportAsync(image);
            importer.Enable(false);
            File.Copy(file, Path.Combine(dir, "Screenshot (23).png"), true);
            await Task.Delay(350);
            if (ScreenshotService.Shared.Items.Count != 1)
                throw new InvalidOperationException("Duplicate or disabled screenshot import");
        }

        private static void RunStitcherTests()
        {
            const int w = 240;
            const int h = 320;
            const int docH = 900;

            // Build a deterministic richly-textured synthetic document (text-like rows + distinct colors)
            byte[] doc = new byte[w * docH * 4];
            for (int y = 0; y < docH; y++)
            {
                bool isLine = (y % 18) >= 4 && (y % 18) <= 10;
                int lineId = y / 18;
                for (int x = 0; x < w; x++)
                {
                    int idx = (y * w + x) * 4;
                    byte bg = 245;
                    if (isLine && x >= 16 && x < w - 16)
                    {
                        int hHash = ((lineId * 131 + (x / 7) * 37) ^ (lineId * 17)) & 0xFF;
                        bool ink = hHash < 110;
                        doc[idx] = ink ? (byte)((lineId * 53) & 0x7F) : bg;
                        doc[idx + 1] = ink ? (byte)((lineId * 97) & 0x7F) : bg;
                        doc[idx + 2] = ink ? (byte)((lineId * 29) & 0x7F) : bg;
                    }
                    else
                    {
                        doc[idx] = bg;
                        doc[idx + 1] = bg;
                        doc[idx + 2] = bg;
                    }
                    doc[idx + 3] = 255;
                }
            }

            static byte[] SliceFrame(byte[] src, int width, int startY, int height)
            {
                byte[] buf = new byte[width * height * 4];
                Buffer.BlockCopy(src, startY * width * 4, buf, 0, buf.Length);
                return buf;
            }

            // 1. Hover-only tiny change on Frame 1 must NOT poison sticky detection, then real scrolls stitch cleanly
            var s1 = new ScrollingImageStitcher();
            if (s1.AppendBgraBuffer(SliceFrame(doc, w, 0, h), w, h) != StitchStepOutcome.InitialFrame)
                throw new InvalidOperationException("Stitcher failed initial frame");
            var hoverFrame = SliceFrame(doc, w, 0, h);
            for (int y = 120; y < 160; y++)
                for (int x = 80; x < 160; x++)
                {
                    int idx = (y * w + x) * 4;
                    hoverFrame[idx] = 200; hoverFrame[idx + 1] = 220; hoverFrame[idx + 2] = 250;
                }
            var hoverRes = s1.AppendBgraBuffer(hoverFrame, w, h);
            if (hoverRes != StitchStepOutcome.Identical || s1.StickyTop != 0 || s1.StickyBottom != 0)
                throw new InvalidOperationException($"Hover-only change poisoned stitcher: {hoverRes}");
            if (s1.AppendBgraBuffer(SliceFrame(doc, w, 110, h), w, h) != StitchStepOutcome.Stitched || s1.LastStitchedRows != 110)
                throw new InvalidOperationException($"Stitcher missed dy=110 (got {s1.LastStitchedRows})");
            if (s1.AppendBgraBuffer(SliceFrame(doc, w, 240, h), w, h) != StitchStepOutcome.Stitched || s1.LastStitchedRows != 130)
                throw new InvalidOperationException($"Stitcher missed dy=130 (got {s1.LastStitchedRows})");
            if (s1.EstimatedOutputHeight != h + 240)
                throw new InvalidOperationException($"Unexpected stitched height {s1.EstimatedOutputHeight}");

            // 2. Upward scroll detection
            if (s1.AppendBgraBuffer(SliceFrame(doc, w, 160, h), w, h) != StitchStepOutcome.ScrolledBackward)
                throw new InvalidOperationException("Stitcher failed to detect upward scroll");

            // 3. Fixed semi-transparent wallpaper (45% fixed gradient/stripes + 55% scrolling text)
            byte[] wallpaper = new byte[w * h * 4];
            for (int y = 0; y < h; y++)
                for (int x = 0; x < w; x++)
                {
                    int idx = (y * w + x) * 4;
                    wallpaper[idx] = (byte)((x * 255) / w);
                    wallpaper[idx + 1] = (byte)((y * 255) / h);
                    wallpaper[idx + 2] = (byte)(((x + y) * 127) / (w + h));
                    wallpaper[idx + 3] = 255;
                }
            static byte[] BlendWithWallpaper(byte[] fg, byte[] wp, int width, int height)
            {
                byte[] res = new byte[width * height * 4];
                for (int i = 0; i < res.Length; i += 4)
                {
                    res[i] = (byte)(0.45 * wp[i] + 0.55 * fg[i]);
                    res[i + 1] = (byte)(0.45 * wp[i + 1] + 0.55 * fg[i + 1]);
                    res[i + 2] = (byte)(0.45 * wp[i + 2] + 0.55 * fg[i + 2]);
                    res[i + 3] = 255;
                }
                return res;
            }

            var s2 = new ScrollingImageStitcher();
            s2.AppendBgraBuffer(BlendWithWallpaper(SliceFrame(doc, w, 0, h), wallpaper, w, h), w, h);
            var wpRes = s2.AppendBgraBuffer(BlendWithWallpaper(SliceFrame(doc, w, 96, h), wallpaper, w, h), w, h);
            if (wpRes != StitchStepOutcome.Stitched || Math.Abs(s2.LastStitchedRows - 96) > 2)
                throw new InvalidOperationException($"Fixed-wallpaper stitch failed: {wpRes}, dy={s2.LastStitchedRows}");
        }
    }
}
