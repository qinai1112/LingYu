using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Media.Imaging;

namespace BoringNotchWin.Services;

internal enum Recipe { Pdf, Share, Batch, Send }

internal sealed class ChainJob(string[] files, Recipe recipe, int option, bool followUp = true)
{
    internal string[] Files { get; } = files;
    internal Recipe Recipe { get; } = recipe;
    internal int Option { get; } = option;
    internal bool FollowUp { get; } = followUp;
    internal string Status = "等待执行";
    internal string? Output;
    internal bool Finished, Stopping;
}

internal sealed class FileChains
{
    internal static readonly FileChains Shared = new();
    internal readonly List<ChainJob> History = new();
    private ChainJob? _current;
    private SmartFileProcessorService? _worker;
    internal event Action? Changed;

    internal static bool Accepts(string[] files, Recipe recipe)
    {
        if (files.Length == 0) return false;
        bool images = files.All(f => Path.GetExtension(f).ToLowerInvariant() is ".png" or ".jpg" or ".jpeg");
        return recipe switch
        {
            Recipe.Pdf => files.Length == 1 && files[0].EndsWith(".pdf", StringComparison.OrdinalIgnoreCase),
            Recipe.Share => files.Length == 1 && images,
            Recipe.Batch => images,
            Recipe.Send => true,
            _ => false
        };
    }

    internal void Stop(ChainJob job)
    {
        if (job == _current)
        {
            job.Stopping = true;
            job.Status = "正在停止 · 已开始的 PDF 仅保留副本";
            _worker?.Cancel();
        }
        else if (!job.Finished) History.Remove(job);
        Changed?.Invoke();
    }

    internal bool Enqueue(ChainJob job)
    {
        if (!Accepts(job.Files, job.Recipe) || job.Recipe == Recipe.Send || job.Option is < 0 or > 2 ||
            History.Any(x => !x.Finished && x.Recipe == job.Recipe && x.Option == job.Option && x.FollowUp == job.FollowUp &&
              x.Files.SequenceEqual(job.Files, StringComparer.OrdinalIgnoreCase))) return false;
        History.Insert(0, job);
        while (History.Count > 30 && History[^1].Finished) History.RemoveAt(History.Count-1);
        Changed?.Invoke();
        if (_current == null) _ = RunQueueAsync();
        return true;
    }

    private async Task RunQueueAsync()
    {
        while (History.LastOrDefault(x => !x.Finished) is ChainJob job)
        {
            _current = job;
            try
            {
                while (SmartFileProcessorService.Shared.IsBusy || PdfToolboxService.Shared.IsBusy)
                {
                    if (job.Stopping) throw new OperationCanceledException();
                    await Task.Delay(300);
                }
                if (job.Files.Any(f => !File.Exists(f) || File.GetAttributes(f).HasFlag(FileAttributes.ReparsePoint)))
                    throw new IOException("文件已移动或为链接，请重新选择");
                if (job.Recipe == Recipe.Pdf)
                {
                    var pdf = new PdfToolboxService();
                    pdf.InputPaths.AddRange(job.Files);
                    pdf.RunCompress(new[] { "light","balanced","extreme" }[job.Option]);
                    await WaitForAsync(job, () => pdf.IsBusy, () => pdf.StageText);
                    if (pdf.Phase != SmartFilePhase.Completed) throw new IOException(pdf.ErrorMessage);
                    job.Output = pdf.OutputPath;
                    if (job.Stopping) throw new OperationCanceledException();
                    if (job.FollowUp) ShelfService.Shared.AddPaths(new[] { job.Output });
                    job.Status = pdf.SummaryText + (job.FollowUp ? " · 已加入暂存架" : "");
                }
                else
                {
                    _worker = new SmartFileProcessorService();
                    _worker.LoadPaths(job.Files);
                    if (_worker.InputPaths.Count != job.Files.Length) throw new IOException("请移除重复或失效文件");
                    var options = new SmartFileOptions { RenameEnabled = true, StripExif = true };
                    if (job.Recipe == Recipe.Batch)
                    {
                        options.ResizeMode = "maxEdge";
                        options.ResizeMaxEdge = new[] {1280,1920,2560}[job.Option];
                        options.RenameEnabled = job.FollowUp;
                        options.RenameTemplate = "图片_{001}";
                        options.PackageAsZip = true;
                    }
                    else
                    {
                        options.TargetMaxBytes = new[] {1L,2L,5L}[job.Option] * 1048576;
                        options.RenameSuffix = "_分享";
                    }
                    _worker.RunAsync(options);
                    await WaitForAsync(job, () => _worker.IsBusy, () => _worker.StageText);
                    if (_worker.Phase == SmartFilePhase.Idle) throw new OperationCanceledException();
                    if (_worker.Phase != SmartFilePhase.Completed) throw new IOException(_worker.ErrorMessage);
                    job.Output = _worker.OutputPath;
                    if (job.Stopping) throw new OperationCanceledException();
                    job.Status = _worker.SummaryText;
                    if (job.Recipe == Recipe.Share && job.FollowUp)
                    {
                        using var file = File.OpenRead(job.Output);
                        var bitmap = BitmapFrame.Create(file, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
                        bitmap.Freeze();
                        Clipboard.SetImage(bitmap);
                        job.Status += file.Length > options.TargetMaxBytes ? " · 已复制，未达目标" : " · 已复制";
                    }
                }
            }
            catch (OperationCanceledException)
            {
                job.Status = job.Output == null ? "已取消" : "已停止后续操作，已生成副本";
            }
            catch (Exception ex) { job.Status = "未完成 · " + ex.Message; }
            finally
            {
                job.Finished = true;
                if(job.Output!=null) OperationFeedback.Saved(job.Status,job.Output);
                else if(!job.Stopping && job.Status!="已取消")
                    OperationFeedback.Post(job.Status,"重试",()=>Enqueue(new ChainJob(job.Files,job.Recipe,job.Option,job.FollowUp)));
                _worker = null;
                _current = null;
                Changed?.Invoke();
            }
        }
    }

    private async Task WaitForAsync(ChainJob job, Func<bool> busy, Func<string> status)
    {
        while (busy())
        {
            if (!job.Stopping && status() != job.Status) { job.Status = status(); Changed?.Invoke(); }
            await Task.Delay(250);
        }
    }
}
