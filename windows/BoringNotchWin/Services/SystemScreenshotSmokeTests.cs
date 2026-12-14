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
    }
}
