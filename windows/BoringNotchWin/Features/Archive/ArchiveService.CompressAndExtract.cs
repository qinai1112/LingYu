using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net.Http;
using System.Security.Cryptography;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed partial class ArchiveService
    {
        // MARK: - Compress Dispatch

        public async Task StartCompressAsync(string format)
        {
            if (InputPaths.Count == 0 || IsBusy) return;
            format = format.ToLowerInvariant();

            string pwd = EncryptEnabled ? CompressPassword : "";
            if (EncryptEnabled && string.IsNullOrEmpty(pwd))
            {
                Phase = ArchivePhase.Failed;
                ErrorMessage = "已开启加密，请先输入密码或关闭加密开关";
                ErrorCode = "";
                Notify();
                return;
            }

            bool wantsEncryption = !string.IsNullOrEmpty(pwd);
            bool wantsSplit = SplitVolumeMB > 0;
            bool needs7z = format == "7z" || wantsEncryption || wantsSplit || TotalBytes >= 3_800_000_000L;

            RefreshEngineAvailability();
            if (needs7z && !Has7Zip)
            {
                string reason = wantsEncryption ? "AES-256 密码加密" : (wantsSplit ? "分卷压缩" : $"{format.ToUpperInvariant()} 压缩");
                Phase = ArchivePhase.Failed;
                ErrorMessage = $"{reason}需要 7-Zip 完整引擎，点击下方「一键配置 7-Zip」即可免管理员自动安装";
                ErrorCode = "needs7zz";
                Notify();
                return;
            }

            if (format == "tar.gz" && !wantsEncryption && !wantsSplit && LocateSystemTar() == null && !Has7Zip)
            {
                Phase = ArchivePhase.Failed;
                ErrorMessage = "系统未检测到 tar.exe，请先点击「一键配置 7-Zip」";
                ErrorCode = "needs7zz";
                Notify();
                return;
            }

            CancelActive();
            var cts = new CancellationTokenSource();
            _activeCts = cts;
            var ct = cts.Token;

            var sources = InputPaths.ToList();
            string first = sources[0];
            string outDir = ConverterService.ResolveWritableOutputDirectory(first);
            string baseName = BuildDefaultArchiveBaseName(sources);

            Phase = ArchivePhase.Running;
            ActiveActionTitle = $"压 {format.ToUpperInvariant()}";
            Progress = 0.03;
            StageText = $"正在启动 {format.ToUpperInvariant()} 压缩…";
            ErrorMessage = "";
            ErrorCode = "";
            LastResult = null;
            Notify();

            try
            {
                ArchiveCompletionInfo result;
                if (format == "zip" && !needs7z)
                {
                    result = await Task.Run(() => RunNativeZipCompress(sources, outDir, baseName, CleanJunkFiles, ct), ct);
                }
                else if (format == "tar.gz" && !wantsEncryption && !wantsSplit && LocateSystemTar() != null)
                {
                    result = await RunTarGzCompressAsync(sources, outDir, baseName, CleanJunkFiles, ct);
                }
                else
                {
                    result = await Run7ZipCompressAsync(sources, outDir, baseName, format, pwd, EncryptFileNames, SplitVolumeMB, CleanJunkFiles, ct);
                }

                LastResult = result;
                Progress = 1.0;
                StageText = result.SummaryText;
                Phase = ArchivePhase.Completed;
                ShowClosedDoneBanner($"打包完成：{result.PrimaryName}");
            }
            catch (OperationCanceledException)
            {
                CleanupTrackedTemps();
                ReturnToReadyState();
                return;
            }
            catch (Exception ex)
            {
                CleanupTrackedTemps();
                Phase = ArchivePhase.Failed;
                ErrorMessage = ex.Message;
                ErrorCode = "";
            }
            finally
            {
                _activeProcess = null;
                Notify();
            }
        }

        private ArchiveCompletionInfo RunNativeZipCompress(List<string> sources, string outDir, string baseName, bool cleanJunk, CancellationToken ct)
        {
            ReportProgress(0.03, "正在收集文件清单…");
            var entries = CollectFilesForZip(sources, cleanJunk, ct);
            if (entries.Count == 0)
                throw new InvalidOperationException("没有可压缩的有效文件（可能全部为系统隐藏文件）");

            long totalBytes = Math.Max(1, entries.Sum(e => e.Size));
            string finalPath = UniqueFilePath(outDir, baseName, ".zip");
            string tempPath = Path.Combine(outDir, $".{Path.GetFileName(finalPath)}.lingyu.tmp");
            TrackTemp(tempPath);

            long written = 0;
            int fileCount = 0;
            var sw = Stopwatch.StartNew();
            byte[] buf = new byte[65536];

            using (var fs = new FileStream(tempPath, FileMode.Create, FileAccess.ReadWrite, FileShare.None))
            using (var zip = new ZipArchive(fs, ZipArchiveMode.Create, leaveOpen: false, Encoding.UTF8))
            {
                for (int i = 0; i < entries.Count; i++)
                {
                    ct.ThrowIfCancellationRequested();
                    var item = entries[i];
                    if (item.IsDirectory)
                    {
                        string dirKey = item.ArchivePath.EndsWith("/") ? item.ArchivePath : item.ArchivePath + "/";
                        zip.CreateEntry(dirKey, CompressionLevel.NoCompression);
                        continue;
                    }

                    fileCount++;
                    var level = AlreadyCompressedExts.Contains(Path.GetExtension(item.SourcePath)) || item.Size < 128
                        ? CompressionLevel.NoCompression
                        : CompressionLevel.Optimal;

                    var entry = zip.CreateEntry(item.ArchivePath, level);
                    try { entry.LastWriteTime = File.GetLastWriteTime(item.SourcePath); } catch { }

                    using var entryStream = entry.Open();
                    using var srcStream = new FileStream(item.SourcePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                    int n;
                    while ((n = srcStream.Read(buf, 0, buf.Length)) > 0)
                    {
                        ct.ThrowIfCancellationRequested();
                        entryStream.Write(buf, 0, n);
                        written += n;
                        if (sw.ElapsedMilliseconds >= 80)
                        {
                            sw.Restart();
                            double frac = Math.Clamp((double)written / totalBytes, 0.04, 0.97);
                            ReportProgress(frac, $"正在压缩 ZIP · 第 {i + 1}/{entries.Count} 项");
                        }
                    }
                }
            }

            ct.ThrowIfCancellationRequested();
            File.Move(tempPath, finalPath, overwrite: true);
            ClearTempTracking();

            long outSize = SafeFileSize(finalPath);
            return new ArchiveCompletionInfo
            {
                IsExtract = false,
                OutputPath = finalPath,
                OutputPaths = new List<string> { finalPath },
                InputBytes = totalBytes,
                OutputBytes = outSize,
                ItemCount = fileCount,
                SummaryText = "ZIP 压缩完成"
            };
        }

        private async Task<ArchiveCompletionInfo> RunTarGzCompressAsync(List<string> sources, string outDir, string baseName, bool cleanJunk, CancellationToken ct)
        {
            string tarExe = LocateSystemTar()!;
            string finalPath = UniqueFilePath(outDir, baseName, ".tar.gz");
            string tempPath = Path.Combine(outDir, $".{Path.GetFileName(finalPath)}.lingyu.tmp");
            TrackTemp(tempPath);

            var psi = new ProcessStartInfo
            {
                FileName = tarExe,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            psi.ArgumentList.Add("-czf");
            psi.ArgumentList.Add(tempPath);
            if (cleanJunk)
            {
                foreach (var pattern in new[] { ".DS_Store", "__MACOSX", "._*", "Thumbs.db", "desktop.ini" })
                {
                    psi.ArgumentList.Add($"--exclude={pattern}");
                }
            }
            foreach (var p in sources)
            {
                string trimmed = p.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                string parent = Path.GetDirectoryName(trimmed) ?? outDir;
                string name = Path.GetFileName(trimmed);
                psi.ArgumentList.Add("-C");
                psi.ArgumentList.Add(parent);
                psi.ArgumentList.Add(name);
            }

            ReportProgress(0.15, "正在打包 TAR.GZ…");
            using var proc = Process.Start(psi) ?? throw new InvalidOperationException("无法启动系统 tar.exe");
            _activeProcess = proc;
            var errTask = proc.StandardError.ReadToEndAsync(ct);

            long inBytes = Math.Max(1, TotalBytes);
            while (!proc.HasExited)
            {
                await Task.Delay(140, ct);
                long cur = SafeFileSize(tempPath);
                if (cur > 0)
                {
                    double est = Math.Clamp((double)cur / (inBytes * 0.65), 0.15, 0.94);
                    ReportProgress(est, $"正在打包 TAR.GZ… {(int)Math.Round(est * 100)}%");
                }
            }
            await proc.WaitForExitAsync(ct);
            _activeProcess = null;

            string err = (await errTask).Trim();
            if (proc.ExitCode != 0 || !File.Exists(tempPath))
                throw new InvalidOperationException($"TAR.GZ 打包失败：{(string.IsNullOrEmpty(err) ? $"退出码 {proc.ExitCode}" : err[..Math.Min(100, err.Length)])}");

            File.Move(tempPath, finalPath, overwrite: true);
            ClearTempTracking();

            return new ArchiveCompletionInfo
            {
                IsExtract = false,
                OutputPath = finalPath,
                OutputPaths = new List<string> { finalPath },
                InputBytes = TotalBytes,
                OutputBytes = SafeFileSize(finalPath),
                ItemCount = sources.Count,
                SummaryText = "TAR.GZ 打包完成"
            };
        }

        private async Task<ArchiveCompletionInfo> Run7ZipCompressAsync(
            List<string> sources,
            string outDir,
            string baseName,
            string format,
            string password,
            bool encryptNames,
            int splitMB,
            bool cleanJunk,
            CancellationToken ct)
        {
            string exe = SevenZipPath!;
            string ext = format == "7z" ? "7z" : "zip";
            bool isSplit = splitMB > 0;

            string stageDir = Path.Combine(outDir, $".lingyu_pack_{Guid.NewGuid():N}"[..20]);
            Directory.CreateDirectory(stageDir);
            TryHideDirectory(stageDir);
            TrackTemp(stageDir);

            string uniqueBase = UniqueArchiveBaseName(outDir, baseName, ext, isSplit);
            string stagedOut = Path.Combine(stageDir, $"{uniqueBase}.{ext}");

            var args = new List<string> { "a", "-y", "-bsp1", "-mmt=on", $"-t{ext}" };
            if (!string.IsNullOrEmpty(password))
            {
                args.Add($"-p{password}");
                if (ext == "7z" && encryptNames) args.Add("-mhe=on");
                else if (ext == "zip") args.Add("-mem=AES256");
            }
            if (isSplit) args.Add($"-v{splitMB}m");
            if (cleanJunk)
            {
                args.AddRange(new[] { "-xr!.DS_Store", "-xr!__MACOSX", "-xr!._*", "-xr!Thumbs.db", "-xr!desktop.ini" });
            }
            args.Add(stagedOut);
            args.AddRange(sources);

            var (exitCode, _, stderr) = await Run7ZipStreamingAsync(exe, args, $"正在压缩 {ext.ToUpperInvariant()}", ct);
            if (exitCode != 0)
            {
                string msg = string.IsNullOrWhiteSpace(stderr) ? $"退出码 {exitCode}" : stderr.Trim();
                throw new InvalidOperationException($"7-Zip 压缩失败：{(msg.Length > 110 ? msg[..110] : msg)}");
            }

            var produced = Directory.GetFiles(stageDir).OrderBy(f => f, StringComparer.OrdinalIgnoreCase).ToList();
            if (produced.Count == 0)
                throw new InvalidOperationException("未检测到压缩产物");

            var finalPaths = new List<string>();
            long outBytes = 0;
            foreach (var srcFile in produced)
            {
                string dst = Path.Combine(outDir, Path.GetFileName(srcFile));
                if (File.Exists(dst)) File.Delete(dst);
                File.Move(srcFile, dst);
                finalPaths.Add(dst);
                outBytes += SafeFileSize(dst);
            }
            try { Directory.Delete(stageDir, true); } catch { }
            ClearTempTracking();

            return new ArchiveCompletionInfo
            {
                IsExtract = false,
                OutputPath = finalPaths[0],
                OutputPaths = finalPaths,
                InputBytes = TotalBytes,
                OutputBytes = outBytes,
                ItemCount = sources.Count,
                SummaryText = finalPaths.Count > 1 ? $"{ext.ToUpperInvariant()} 分卷完成（共 {finalPaths.Count} 卷）" : $"{ext.ToUpperInvariant()} 压缩完成"
            };
        }

        // MARK: - Extract Dispatch

        public async Task StartExtractAsync(bool toDesktop)
        {
            if (string.IsNullOrEmpty(PrimaryPath) || !File.Exists(PrimaryPath) || IsBusy) return;

            var vol = DetectVolumeGroup(PrimaryPath);
            if (vol.IsVolumeSet && !string.IsNullOrEmpty(vol.MissingMessage))
            {
                Phase = ArchivePhase.Failed;
                ErrorMessage = vol.MissingMessage;
                ErrorCode = "missingVolume";
                Notify();
                return;
            }

            string effectivePath = vol.IsVolumeSet ? vol.FirstVolumePath : PrimaryPath;
            string lower = Path.GetFileName(effectivePath).ToLowerInvariant();
            string baseName = vol.IsVolumeSet ? vol.BaseName : StripArchiveBaseName(Path.GetFileName(effectivePath));
            string targetParent = toDesktop
                ? Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory)
                : ConverterService.ResolveWritableOutputDirectory(effectivePath);

            bool canNativeZip = false;
            ZipInspectInfo? zipInfo = null;
            if (lower.EndsWith(".zip") && !vol.IsVolumeSet)
            {
                zipInfo = InspectZipCentralDirectory(effectivePath);
                if (zipInfo != null && !zipInfo.IsEncrypted && !zipInfo.Needs7Zip)
                {
                    canNativeZip = true;
                }
            }

            bool canSystemTar = !canNativeZip && IsTarFamily(lower) && !vol.IsVolumeSet && LocateSystemTar() != null;

            RefreshEngineAvailability();
            if (!canNativeZip && !canSystemTar && !Has7Zip)
            {
                string tag = DetectFormatTag(effectivePath);
                Phase = ArchivePhase.Failed;
                ErrorMessage = $"解压 {tag} 需要 7-Zip 完整引擎，点击下方「一键配置 7-Zip」即可免管理员自动安装";
                ErrorCode = "needs7zz";
                Notify();
                return;
            }

            CancelActive();
            var cts = new CancellationTokenSource();
            _activeCts = cts;
            var ct = cts.Token;

            string fmtTag = string.IsNullOrEmpty(ArchiveFormatTag) ? "归档" : ArchiveFormatTag;
            Phase = ArchivePhase.Running;
            ActiveActionTitle = $"解 {fmtTag}";
            Progress = 0.03;
            StageText = toDesktop ? "正在解压到桌面…" : "正在智能解压…";
            ErrorMessage = "";
            ErrorCode = "";
            LastResult = null;
            Notify();

            try
            {
                ArchiveCompletionInfo result;
                if (canNativeZip && zipInfo != null)
                {
                    result = await Task.Run(() => RunNativeZipExtract(effectivePath, targetParent, baseName, zipInfo, ct), ct);
                }
                else if (canSystemTar)
                {
                    result = await RunTarExtractAsync(effectivePath, targetParent, baseName, ct);
                }
                else
                {
                    result = await Run7ZipExtractAsync(effectivePath, targetParent, baseName, ExtractPassword, ct);
                }

                LastResult = result;
                Progress = 1.0;
                StageText = result.SummaryText;
                Phase = ArchivePhase.Completed;
                ShowClosedDoneBanner($"解压完成：{result.PrimaryName}");
            }
            catch (OperationCanceledException)
            {
                CleanupTrackedTemps();
                ReturnToReadyState();
                return;
            }
            catch (ArchivePasswordRequiredException pex)
            {
                CleanupTrackedTemps();
                IsEncrypted = true;
                Phase = ArchivePhase.Failed;
                ErrorMessage = pex.Message;
                ErrorCode = "needsPassword";
            }
            catch (Exception ex)
            {
                CleanupTrackedTemps();
                Phase = ArchivePhase.Failed;
                ErrorMessage = ex.Message;
                ErrorCode = "";
            }
            finally
            {
                _activeProcess = null;
                Notify();
            }
        }

        private sealed class ArchivePasswordRequiredException : Exception
        {
            public ArchivePasswordRequiredException(string msg) : base(msg) { }
        }

        private ArchiveCompletionInfo RunNativeZipExtract(string archivePath, string targetParent, string baseName, ZipInspectInfo zipInfo, CancellationToken ct)
        {
            string stageDir = Path.Combine(targetParent, $".lingyu_unzip_{Guid.NewGuid():N}"[..22]);
            Directory.CreateDirectory(stageDir);
            TryHideDirectory(stageDir);
            TrackTemp(stageDir);

            Encoding encoding = zipInfo.HasLegacyEncoding ? ResolveLegacyEncoding() : Encoding.UTF8;
            string stageFullWithSep = Path.GetFullPath(stageDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) + Path.DirectorySeparatorChar;
            string prefixLabel = zipInfo.HasLegacyEncoding ? "已自动修中文编码 · 正在解压" : "正在解压 ZIP";

            long totalUncomp = 1;
            long written = 0;
            int fileCount = 0;
            var sw = Stopwatch.StartNew();
            byte[] buf = new byte[65536];

            using (var fs = new FileStream(archivePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var zip = new ZipArchive(fs, ZipArchiveMode.Read, leaveOpen: false, encoding))
            {
                var active = zip.Entries.Where(e => !IsIgnoredExtractedPath(e.FullName)).ToList();

                // Zip Slip pre-validation
                foreach (var entry in active)
                {
                    string rel = entry.FullName.Replace('/', Path.DirectorySeparatorChar).TrimStart(Path.DirectorySeparatorChar);
                    if (string.IsNullOrEmpty(rel)) continue;
                    string dest = Path.GetFullPath(Path.Combine(stageDir, rel));
                    if (!dest.StartsWith(stageFullWithSep, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidOperationException("检测到不安全的路径穿越条目（Zip Slip），已拦截解压");
                }

                totalUncomp = Math.Max(1, active.Sum(e => e.Length));
                for (int i = 0; i < active.Count; i++)
                {
                    ct.ThrowIfCancellationRequested();
                    var entry = active[i];
                    string rel = entry.FullName.Replace('/', Path.DirectorySeparatorChar).TrimStart(Path.DirectorySeparatorChar);
                    if (string.IsNullOrEmpty(rel)) continue;

                    string dest = Path.GetFullPath(Path.Combine(stageDir, rel));
                    if (entry.FullName.EndsWith("/") || entry.FullName.EndsWith("\\"))
                    {
                        Directory.CreateDirectory(dest);
                        continue;
                    }

                    string? parentDir = Path.GetDirectoryName(dest);
                    if (!string.IsNullOrEmpty(parentDir)) Directory.CreateDirectory(parentDir);

                    using var inStream = entry.Open();
                    using var outStream = new FileStream(dest, FileMode.Create, FileAccess.Write, FileShare.None);
                    int n;
                    while ((n = inStream.Read(buf, 0, buf.Length)) > 0)
                    {
                        ct.ThrowIfCancellationRequested();
                        outStream.Write(buf, 0, n);
                        written += n;
                        if (sw.ElapsedMilliseconds >= 80)
                        {
                            sw.Restart();
                            double frac = Math.Clamp((double)written / totalUncomp, 0.04, 0.96);
                            ReportProgress(frac, $"{prefixLabel} · 第 {i + 1}/{active.Count} 项");
                        }
                    }
                    try { File.SetLastWriteTime(dest, entry.LastWriteTime.DateTime); } catch { }
                    fileCount++;
                }
            }

            ct.ThrowIfCancellationRequested();
            ReportProgress(0.98, "正在整理输出目录…");
            string finalPath = FinalizeAntiBombExtraction(stageDir, targetParent, baseName);
            ClearTempTracking();

            return new ArchiveCompletionInfo
            {
                IsExtract = true,
                OutputPath = finalPath,
                OutputPaths = new List<string> { finalPath },
                InputBytes = SafeFileSize(archivePath),
                OutputBytes = written,
                ItemCount = Math.Max(1, fileCount),
                SummaryText = zipInfo.HasLegacyEncoding ? "解压完成（已自动修复中文编码）" : "ZIP 解压完成"
            };
        }

        private async Task<ArchiveCompletionInfo> RunTarExtractAsync(string archivePath, string targetParent, string baseName, CancellationToken ct)
        {
            string tarExe = LocateSystemTar()!;
            ReportProgress(0.08, "正在校验 TAR 归档安全性…");

            // List entries first for Zip Slip protection
            var listPsi = new ProcessStartInfo
            {
                FileName = tarExe,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            listPsi.ArgumentList.Add("-tf");
            listPsi.ArgumentList.Add(archivePath);

            int entryCount = 0;
            using (var lp = Process.Start(listPsi) ?? throw new InvalidOperationException("无法启动 tar.exe"))
            {
                _activeProcess = lp;
                string listing = await lp.StandardOutput.ReadToEndAsync(ct);
                await lp.WaitForExitAsync(ct);
                _activeProcess = null;
                foreach (var rawLine in listing.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
                {
                    entryCount++;
                    string norm = rawLine.Replace('\\', '/');
                    if (norm.StartsWith("/") || norm.Contains(':') || norm.Split('/').Contains(".."))
                        throw new InvalidOperationException("检测到不安全的路径穿越条目（Zip Slip），已拦截解压");
                }
            }

            string stageDir = Path.Combine(targetParent, $".lingyu_untar_{Guid.NewGuid():N}"[..22]);
            Directory.CreateDirectory(stageDir);
            TryHideDirectory(stageDir);
            TrackTemp(stageDir);

            ReportProgress(0.28, "正在解压 TAR 归档…");
            var psi = new ProcessStartInfo
            {
                FileName = tarExe,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            psi.ArgumentList.Add("-xf");
            psi.ArgumentList.Add(archivePath);
            psi.ArgumentList.Add("-C");
            psi.ArgumentList.Add(stageDir);

            using (var proc = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 tar.exe"))
            {
                _activeProcess = proc;
                string err = await proc.StandardError.ReadToEndAsync(ct);
                await proc.WaitForExitAsync(ct);
                _activeProcess = null;
                if (proc.ExitCode != 0)
                    throw new InvalidOperationException($"TAR 解压失败：{(string.IsNullOrWhiteSpace(err) ? $"退出码 {proc.ExitCode}" : err.Trim()[..Math.Min(100, err.Trim().Length)])}");
            }

            ReportProgress(0.96, "正在整理输出目录…");
            string finalPath = FinalizeAntiBombExtraction(stageDir, targetParent, baseName);
            ClearTempTracking();

            return new ArchiveCompletionInfo
            {
                IsExtract = true,
                OutputPath = finalPath,
                OutputPaths = new List<string> { finalPath },
                InputBytes = SafeFileSize(archivePath),
                OutputBytes = ComputeTotalSize(new[] { finalPath }, 8000),
                ItemCount = Math.Max(1, entryCount),
                SummaryText = "归档解压完成"
            };
        }

        private async Task<ArchiveCompletionInfo> Run7ZipExtractAsync(string archivePath, string targetParent, string baseName, string password, CancellationToken ct)
        {
            string exe = SevenZipPath!;
            string stageDir = Path.Combine(targetParent, $".lingyu_7zx_{Guid.NewGuid():N}"[..20]);
            Directory.CreateDirectory(stageDir);
            TryHideDirectory(stageDir);
            TrackTemp(stageDir);

            var args = new List<string> { "x", "-y", "-bsp1", $"-p{password}", $"-o{stageDir}", archivePath };
            string tag = DetectFormatTag(archivePath);
            var (exitCode, stdout, stderr) = await Run7ZipStreamingAsync(exe, args, $"正在解压 {tag}", ct);

            if (exitCode != 0)
            {
                string combined = stderr + "\n" + stdout;
                if (combined.Contains("Wrong password", StringComparison.OrdinalIgnoreCase) ||
                    combined.Contains("encrypted", StringComparison.OrdinalIgnoreCase) ||
                    (combined.Contains("DATA ERROR", StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(password)))
                {
                    string msg = string.IsNullOrEmpty(password) ? "此压缩包受密码保护，请输入密码后解压" : "密码错误，请重新输入正确密码";
                    throw new ArchivePasswordRequiredException(msg);
                }
                string brief = string.IsNullOrWhiteSpace(stderr) ? $"退出码 {exitCode}" : stderr.Trim();
                throw new InvalidOperationException($"解压失败：{(brief.Length > 110 ? brief[..110] : brief)}");
            }

            ReportProgress(0.97, "正在整理输出目录…");
            string finalPath = FinalizeAntiBombExtraction(stageDir, targetParent, baseName);
            ClearTempTracking();

            return new ArchiveCompletionInfo
            {
                IsExtract = true,
                OutputPath = finalPath,
                OutputPaths = new List<string> { finalPath },
                InputBytes = SafeFileSize(archivePath),
                OutputBytes = ComputeTotalSize(new[] { finalPath }, 8000),
                ItemCount = CountExtractedItems(finalPath),
                SummaryText = $"{tag} 解压完成"
            };
        }

        private async Task<(int ExitCode, string Stdout, string Stderr)> Run7ZipStreamingAsync(
            string exe,
            List<string> args,
            string actionLabel,
            CancellationToken ct)
        {
            var psi = new ProcessStartInfo
            {
                FileName = exe,
                UseShellExecute = false,
                CreateNoWindow = true,
                RedirectStandardOutput = true,
                RedirectStandardError = true
            };
            foreach (var a in args) psi.ArgumentList.Add(a);

            using var proc = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 7z.exe");
            _activeProcess = proc;

            var stderrTask = proc.StandardError.ReadToEndAsync(ct);
            var stdoutSb = new StringBuilder();

            var stdoutTask = Task.Run(async () =>
            {
                var stream = proc.StandardOutput.BaseStream;
                byte[] buf = new byte[1024];
                var lineBytes = new List<byte>(256);
                var sw = Stopwatch.StartNew();

                int n;
                while ((n = await stream.ReadAsync(buf, ct)) > 0)
                {
                    for (int i = 0; i < n; i++)
                    {
                        byte b = buf[i];
                        if (b == (byte)'\r' || b == (byte)'\n')
                        {
                            if (lineBytes.Count > 0)
                            {
                                string line = Encoding.UTF8.GetString(lineBytes.ToArray());
                                if (stdoutSb.Length < 48000) stdoutSb.AppendLine(line);
                                if (sw.ElapsedMilliseconds >= 80)
                                {
                                    var m = PctRegex.Match(line);
                                    if (m.Success && int.TryParse(m.Groups[1].Value, out int pct))
                                    {
                                        sw.Restart();
                                        int clamped = Math.Clamp(pct, 1, 99);
                                        ReportProgress(clamped / 100.0, $"{actionLabel}… {clamped}%");
                                    }
                                }
                                lineBytes.Clear();
                            }
                        }
                        else if (lineBytes.Count < 512)
                        {
                            lineBytes.Add(b);
                        }
                    }
                }
            }, ct);

            await Task.WhenAll(stdoutTask, stderrTask);
            await proc.WaitForExitAsync(ct);
            _activeProcess = null;

            return (proc.ExitCode, stdoutSb.ToString(), stderrTask.Result);
        }

        private static bool Probe7ZipEncrypted(string exe, string archivePath)
        {
            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = exe,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                };
                psi.ArgumentList.Add("l");
                psi.ArgumentList.Add("-slt");
                psi.ArgumentList.Add("-y");
                psi.ArgumentList.Add("-p");
                psi.ArgumentList.Add(archivePath);

                using var proc = Process.Start(psi);
                if (proc == null) return false;
                string stdout = proc.StandardOutput.ReadToEnd();
                string stderr = proc.StandardError.ReadToEnd();
                proc.WaitForExit(3500);
                string combined = stdout + "\n" + stderr;
                return combined.Contains("Encrypted = +", StringComparison.Ordinal) ||
                       combined.Contains("Wrong password", StringComparison.OrdinalIgnoreCase) ||
                       combined.Contains("Cannot open encrypted archive", StringComparison.OrdinalIgnoreCase);
            }
            catch
            {
                return false;
            }
        }

    }
}
