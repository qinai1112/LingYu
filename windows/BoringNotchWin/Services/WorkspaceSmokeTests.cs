using System;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Threading.Tasks;
using BoringNotchWin.Views;

namespace BoringNotchWin.Services;

internal static class WorkspaceSmokeTests
{
    internal static async Task RunAsync()
    {
        static async Task Until(Func<bool> ready)
        {
            for (int i = 0; i < 60; i++)
            {
                if (ready()) return;
                await Task.Delay(75);
            }
            throw new TimeoutException("Workspace task timed out");
        }
        var dir = Directory.CreateTempSubdirectory("LingYu-workspace").FullName;
        var settings = SettingsService.Shared.Current;
        var original = (settings.DownloadFolder, settings.WatchDownloads, settings.DownloadAlerts);
        var center = DownloadCenter.Shared;
        var view = new WorkspaceWindow();
        try
        {
            settings.DownloadFolder = dir;
            settings.WatchDownloads = true;
            settings.DownloadAlerts = true;
            center.Restart();
            view.Show();
            string path = Path.Combine(dir,"test.png");
            byte[] data;
            using (var image = new System.Drawing.Bitmap(40, 40))
            {
                using var stream = new MemoryStream();
                image.Save(stream, System.Drawing.Imaging.ImageFormat.Png);
                data = stream.ToArray();
            }
            await File.WriteAllBytesAsync(path+".crdownload", data);
            await Until(() => center.Items.Any(i => i.Running));
            File.Move(path+".crdownload", path);
            await Until(() => center.Items.Any(i => i.Ready && i.Path == path));
            await File.WriteAllBytesAsync(path+".part", data);
            await Until(() => center.Items.Any(i => i.Running));
            File.Delete(path+".part");
            await Until(() => !center.Items.Any(i => i.Running));
            if (center.Items.Count() != 1 || DownloadCenter.IsPartial(".bn_upload_1.part"))
                throw new InvalidDataException("False completion");
            view.Display(1);
            if (FileChains.Accepts(new[] { path }, Recipe.Pdf) || FileChains.Accepts(new[] {path,path}, Recipe.Share))
                throw new InvalidDataException("Unexpected template match");
            var job = new ChainJob(new[] { path }, Recipe.Batch, 1);
            if (!FileChains.Shared.Enqueue(job)) throw new InvalidOperationException("Batch not accepted");
            await Until(() => job.Finished);
            if (job.Output == null || !File.ReadAllBytes(path).SequenceEqual(data)) throw new InvalidDataException(job.Status);
            using (var zip = ZipFile.OpenRead(job.Output))
                if (zip.Entries.Count != 1 || zip.Entries[0].Name != "图片_001.png") throw new InvalidDataException("Unexpected ZIP contents");
            var plain = new ChainJob(new[] { path }, Recipe.Share, 1, false);
            if (!FileChains.Shared.Enqueue(plain)) throw new InvalidOperationException("Share not accepted");
            await Until(() => plain.Finished);
            if (plain.Output == null || !File.Exists(plain.Output) || !File.ReadAllBytes(path).SequenceEqual(data))
                throw new InvalidDataException(plain.Status);
            view.Display(2);
            await Task.Delay(150);
            view.Display(0);
        }
        finally
        {
            view.Close();
            center.Dispose();
            (settings.DownloadFolder, settings.WatchDownloads, settings.DownloadAlerts) = original;
            Directory.Delete(dir,true);
        }
    }
}
