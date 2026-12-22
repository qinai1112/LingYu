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
        // MARK: - V2 Archive Preview: List Entries, Single-File Drag Extract & Selected Extract

        public async Task<ArchiveListResult> ListEntriesAsync(string archivePath, string password)
        {
            return await Task.Run(() => ListEntriesCore(archivePath, password));
        }

        private ArchiveListResult ListEntriesCore(string archivePath, string password)
        {
            if (string.IsNullOrWhiteSpace(archivePath) || !File.Exists(archivePath))
                return new ArchiveListResult { Ok = false, Error = "压缩包不存在" };

            var vol = DetectVolumeGroup(archivePath);
            if (vol.IsVolumeSet && !string.IsNullOrEmpty(vol.MissingMessage))
                return new ArchiveListResult { Ok = false, Error = vol.MissingMessage, ErrorCode = "missingVolume" };

            string effectivePath = vol.IsVolumeSet ? vol.FirstVolumePath : archivePath;
            string lower = Path.GetFileName(effectivePath).ToLowerInvariant();
            string formatTag = DetectFormatTag(effectivePath);
            long archiveBytes = SafeFileSize(effectivePath);

            // L1 Fast Path: ZIP via .NET ZipArchive (with GB18030 detection)
            if (lower.EndsWith(".zip") && !vol.IsVolumeSet)
            {
                var zipInfo = InspectZipCentralDirectory(effectivePath);
                if (zipInfo != null)
                {
                    if (zipInfo.IsEncrypted && string.IsNullOrEmpty(password))
                    {
                        return new ArchiveListResult
                        {
                            Ok = false,
                            Format = formatTag,
                            Error = "此压缩包受密码保护，请输入密码后查看包内目录",
                            ErrorCode = "needsPassword"
                        };
                    }
                    if (!zipInfo.Needs7Zip && !zipInfo.IsEncrypted)
                    {
                        try
                        {
                            Encoding enc = zipInfo.HasLegacyEncoding ? ResolveLegacyEncoding() : Encoding.UTF8;
                            var list = new List<ArchivePreviewEntry>();
                            int fileCount = 0;
                            long totalBytes = 0;
                            long packedBytes = 0;

                            using var fs = new FileStream(effectivePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                            using var zip = new ZipArchive(fs, ZipArchiveMode.Read, false, enc);
                            foreach (var e in zip.Entries)
                            {
                                string norm = e.FullName.Replace('\\', '/').Trim('/');
                                if (string.IsNullOrEmpty(norm) || IsIgnoredExtractedPath(e.FullName)) continue;
                                bool isDir = e.FullName.EndsWith("/") || e.FullName.EndsWith("\\");
                                if (!isDir)
                                {
                                    fileCount++;
                                    totalBytes += e.Length;
                                    packedBytes += e.CompressedLength;
                                }
                                if (list.Count < 15000)
                                {
                                    list.Add(new ArchivePreviewEntry
                                    {
                                        Path = norm,
                                        Name = Path.GetFileName(norm),
                                        IsDir = isDir,
                                        Size = e.Length,
                                        PackedSize = e.CompressedLength
                                    });
                                }
                            }
                            return new ArchiveListResult
                            {
                                Ok = true,
                                Format = formatTag,
                                ArchivePath = effectivePath,
                                TotalFiles = fileCount,
                                TotalBytes = totalBytes,
                                PackedBytes = packedBytes > 0 ? packedBytes : archiveBytes,
                                HasLegacyEncoding = zipInfo.HasLegacyEncoding,
                                Entries = list
                            };
                        }
                        catch { }
                    }
                }
            }

            // L1 Fast Path: TAR via tar.exe -tvf
            if (IsTarFamily(lower) && !vol.IsVolumeSet && LocateSystemTar() is string tarExe)
            {
                try
                {
                    var psi = new ProcessStartInfo
                    {
                        FileName = tarExe,
                        UseShellExecute = false,
                        CreateNoWindow = true,
                        RedirectStandardOutput = true,
                        RedirectStandardError = true,
                        StandardOutputEncoding = Encoding.UTF8
                    };
                    psi.ArgumentList.Add("-tvf");
                    psi.ArgumentList.Add(effectivePath);
                    using var p = Process.Start(psi);
                    if (p != null)
                    {
                        string stdout = p.StandardOutput.ReadToEnd();
                        p.WaitForExit(10000);
                        if (p.ExitCode == 0)
                        {
                            var list = new List<ArchivePreviewEntry>();
                            int fileCount = 0;
                            long totalBytes = 0;
                            var tarRx = new Regex(@"^([\-dlcbps][rwxstST\-]{9}[+@]?)\s+\d+\s+\S+\s+\S+\s+(\d+)\s+\S+\s+\d+\s+\S+\s+(.+)$");
                            foreach (var raw in stdout.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries))
                            {
                                var m = tarRx.Match(raw);
                                if (!m.Success) continue;
                                bool isDir = m.Groups[1].Value.StartsWith("d");
                                long.TryParse(m.Groups[2].Value, out long sz);
                                string rp = m.Groups[3].Value.Replace('\\', '/');
                                int arrow = rp.IndexOf(" -> ", StringComparison.Ordinal);
                                if (arrow > 0) rp = rp[..arrow];
                                if (rp.StartsWith("./")) rp = rp[2..];
                                rp = rp.Trim('/');
                                if (string.IsNullOrEmpty(rp) || IsIgnoredExtractedPath(rp)) continue;
                                if (!isDir) { fileCount++; totalBytes += sz; }
                                if (list.Count < 15000)
                                    list.Add(new ArchivePreviewEntry { Path = rp, Name = Path.GetFileName(rp), IsDir = isDir, Size = sz });
                            }
                            return new ArchiveListResult
                            {
                                Ok = true,
                                Format = formatTag,
                                ArchivePath = effectivePath,
                                TotalFiles = fileCount,
                                TotalBytes = totalBytes,
                                PackedBytes = archiveBytes,
                                Entries = list
                            };
                        }
                    }
                }
                catch { }
            }

            // L2 Path: 7z.exe l -slt
            RefreshEngineAvailability();
            if (!Has7Zip)
            {
                return new ArchiveListResult
                {
                    Ok = false,
                    Format = formatTag,
                    Error = $"预览 {formatTag} 需要 7-Zip 完整引擎，点击一键配置即可免管理员安装",
                    ErrorCode = "needs7zz"
                };
            }

            try
            {
                var psi = new ProcessStartInfo
                {
                    FileName = SevenZipPath!,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true,
                    StandardOutputEncoding = Encoding.UTF8
                };
                psi.ArgumentList.Add("l");
                psi.ArgumentList.Add("-slt");
                psi.ArgumentList.Add("-y");
                psi.ArgumentList.Add($"-p{password}");
                psi.ArgumentList.Add(effectivePath);

                using var proc = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 7z.exe");
                string stdout = proc.StandardOutput.ReadToEnd();
                string stderr = proc.StandardError.ReadToEnd();
                proc.WaitForExit(15000);

                string combined = stdout + "\n" + stderr;
                if (proc.ExitCode != 0)
                {
                    if (combined.Contains("Wrong password", StringComparison.OrdinalIgnoreCase) ||
                        combined.Contains("encrypted", StringComparison.OrdinalIgnoreCase))
                    {
                        return new ArchiveListResult
                        {
                            Ok = false,
                            Format = formatTag,
                            Error = string.IsNullOrEmpty(password) ? "此压缩包受密码保护，请输入密码后预览" : "密码错误，请重新输入",
                            ErrorCode = "needsPassword"
                        };
                    }
                    string brief = string.IsNullOrWhiteSpace(stderr) ? $"退出码 {proc.ExitCode}" : stderr.Trim();
                    return new ArchiveListResult { Ok = false, Format = formatTag, Error = $"无法预览归档：{(brief.Length > 100 ? brief[..100] : brief)}" };
                }

                var list = new List<ArchivePreviewEntry>();
                int fileCount = 0;
                long totalBytes = 0;
                long packedBytes = 0;
                bool inEntries = false;
                string curPath = "";
                long curSize = 0;
                long curPacked = 0;
                bool curIsDir = false;

                void FlushCurrent()
                {
                    if (string.IsNullOrEmpty(curPath)) return;
                    string norm = curPath.Replace('\\', '/').Trim('/');
                    if (!string.IsNullOrEmpty(norm) && !IsIgnoredExtractedPath(norm))
                    {
                        if (!curIsDir)
                        {
                            fileCount++;
                            totalBytes += curSize;
                            packedBytes += curPacked;
                        }
                        if (list.Count < 15000)
                        {
                            list.Add(new ArchivePreviewEntry
                            {
                                Path = norm,
                                Name = Path.GetFileName(norm),
                                IsDir = curIsDir,
                                Size = curSize,
                                PackedSize = curPacked
                            });
                        }
                    }
                    curPath = "";
                    curSize = 0;
                    curPacked = 0;
                    curIsDir = false;
                }

                foreach (var rawLine in stdout.Split(new[] { "\r\n", "\n" }, StringSplitOptions.None))
                {
                    string line = rawLine.Trim();
                    if (line == "----------") { inEntries = true; continue; }
                    if (!inEntries) continue;
                    if (string.IsNullOrEmpty(line)) { FlushCurrent(); continue; }
                    if (line.StartsWith("Path = ")) curPath = line[7..];
                    else if (line.StartsWith("Size = ")) long.TryParse(line[7..], out curSize);
                    else if (line.StartsWith("Packed Size = ")) long.TryParse(line[14..], out curPacked);
                    else if (line == "Folder = +") curIsDir = true;
                    else if (line.StartsWith("Attributes = ") && line[13..].StartsWith("D")) curIsDir = true;
                }
                FlushCurrent();

                return new ArchiveListResult
                {
                    Ok = true,
                    Format = formatTag,
                    ArchivePath = effectivePath,
                    TotalFiles = fileCount,
                    TotalBytes = totalBytes,
                    PackedBytes = packedBytes > 0 ? packedBytes : archiveBytes,
                    Entries = list
                };
            }
            catch (Exception ex)
            {
                return new ArchiveListResult { Ok = false, Format = formatTag, Error = $"读取归档失败：{ex.Message}" };
            }
        }

        public async Task<string?> ExtractSingleEntryForDragAsync(string archivePath, string password, string entryPath)
        {
            return await Task.Run(() => ExtractSingleEntryCore(archivePath, password, entryPath));
        }

        private string? ExtractSingleEntryCore(string archivePath, string password, string entryPath)
        {
            string normEntry = entryPath.Replace('\\', '/').Trim('/');
            if (string.IsNullOrEmpty(normEntry) || normEntry.Split('/').Contains("..")) return null;

            var vol = DetectVolumeGroup(archivePath);
            string effectivePath = vol.IsVolumeSet ? vol.FirstVolumePath : archivePath;
            if (!File.Exists(effectivePath)) return null;

            string basePreviewDir = Path.Combine(Path.GetTempPath(), "LingYuArchivePreview");
            try
            {
                Directory.CreateDirectory(basePreviewDir);
                DateTime cutoff = DateTime.Now.AddMinutes(-15);
                foreach (var d in Directory.GetDirectories(basePreviewDir))
                {
                    try { if (Directory.GetLastWriteTime(d) < cutoff) Directory.Delete(d, true); } catch { }
                }
            }
            catch { return null; }

            string sessionDir = Path.Combine(basePreviewDir, Guid.NewGuid().ToString("N")[..8]);
            Directory.CreateDirectory(sessionDir);

            string fileName = Path.GetFileName(normEntry);
            if (string.IsNullOrEmpty(fileName) || fileName is "." or "..") return null;
            string outFile = Path.Combine(sessionDir, fileName);
            string lower = Path.GetFileName(effectivePath).ToLowerInvariant();

            // L1 Fast Path: Direct ZIP single-entry extract
            if (lower.EndsWith(".zip") && !vol.IsVolumeSet)
            {
                var zipInfo = InspectZipCentralDirectory(effectivePath);
                if (zipInfo != null && !zipInfo.IsEncrypted && !zipInfo.Needs7Zip)
                {
                    try
                    {
                        Encoding enc = zipInfo.HasLegacyEncoding ? ResolveLegacyEncoding() : Encoding.UTF8;
                        using var fs = new FileStream(effectivePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                        using var zip = new ZipArchive(fs, ZipArchiveMode.Read, false, enc);
                        var target = zip.Entries.FirstOrDefault(e =>
                            string.Equals(e.FullName.Replace('\\', '/').Trim('/'), normEntry, StringComparison.OrdinalIgnoreCase) &&
                            !e.FullName.EndsWith("/") && !e.FullName.EndsWith("\\"));
                        if (target != null)
                        {
                            target.ExtractToFile(outFile, overwrite: true);
                            return outFile;
                        }
                    }
                    catch { }
                }
            }

            // L1 Fast Path: TAR single-entry extract
            if (IsTarFamily(lower) && !vol.IsVolumeSet && LocateSystemTar() is string tarExe)
            {
                string sub = Path.Combine(sessionDir, "_tar");
                Directory.CreateDirectory(sub);
                try
                {
                    var psi = new ProcessStartInfo { FileName = tarExe, UseShellExecute = false, CreateNoWindow = true };
                    psi.ArgumentList.Add("-xf");
                    psi.ArgumentList.Add(effectivePath);
                    psi.ArgumentList.Add("-C");
                    psi.ArgumentList.Add(sub);
                    psi.ArgumentList.Add(normEntry);
                    using var p = Process.Start(psi);
                    p?.WaitForExit(15000);
                    string extracted = Path.Combine(sub, normEntry.Replace('/', Path.DirectorySeparatorChar));
                    if (File.Exists(extracted))
                    {
                        File.Move(extracted, outFile, overwrite: true);
                        try { Directory.Delete(sub, true); } catch { }
                        return outFile;
                    }
                }
                catch { }
                try { Directory.Delete(sub, true); } catch { }
            }

            // L2 Path: 7z.exe flat extract (`7z e`)
            RefreshEngineAvailability();
            if (!Has7Zip) return null;
            try
            {
                var psi = new ProcessStartInfo { FileName = SevenZipPath!, UseShellExecute = false, CreateNoWindow = true };
                psi.ArgumentList.Add("e");
                psi.ArgumentList.Add("-y");
                psi.ArgumentList.Add($"-p{password}");
                psi.ArgumentList.Add($"-o{sessionDir}");
                psi.ArgumentList.Add(effectivePath);
                psi.ArgumentList.Add("--");
                psi.ArgumentList.Add(normEntry);
                using var proc = Process.Start(psi);
                proc?.WaitForExit(30000);
                if (File.Exists(outFile)) return outFile;
                var first = Directory.GetFiles(sessionDir).FirstOrDefault();
                if (!string.IsNullOrEmpty(first)) return first;
            }
            catch { }

            try { Directory.Delete(sessionDir, true); } catch { }
            return null;
        }

        public async Task StartExtractSelectedAsync(string archivePath, string password, List<string> selectedPaths, bool toDesktop)
        {
            var clean = selectedPaths
                .Select(p => p.Replace('\\', '/').Trim('/'))
                .Where(p => !string.IsNullOrEmpty(p) && !p.Split('/').Contains(".."))
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
            if (clean.Count == 0 || !File.Exists(archivePath) || IsBusy) return;

            var vol = DetectVolumeGroup(archivePath);
            if (vol.IsVolumeSet && !string.IsNullOrEmpty(vol.MissingMessage))
            {
                Phase = ArchivePhase.Failed;
                ErrorMessage = vol.MissingMessage;
                ErrorCode = "missingVolume";
                Notify();
                return;
            }

            string effectivePath = vol.IsVolumeSet ? vol.FirstVolumePath : archivePath;
            string lower = Path.GetFileName(effectivePath).ToLowerInvariant();
            string baseName = (vol.IsVolumeSet ? vol.BaseName : StripArchiveBaseName(Path.GetFileName(effectivePath))) + "_已选";
            string targetParent = toDesktop
                ? Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory)
                : ConverterService.ResolveWritableOutputDirectory(effectivePath);

            CancelActive();
            var cts = new CancellationTokenSource();
            _activeCts = cts;
            var ct = cts.Token;

            Phase = ArchivePhase.Running;
            ActiveActionTitle = $"提取 {clean.Count} 项";
            Progress = 0.04;
            StageText = toDesktop ? "正在提取所选到桌面…" : "正在提取所选条目…";
            ErrorMessage = "";
            ErrorCode = "";
            LastResult = null;
            Notify();

            try
            {
                ArchiveCompletionInfo result;
                var zipInfo = (lower.EndsWith(".zip") && !vol.IsVolumeSet) ? InspectZipCentralDirectory(effectivePath) : null;
                if (zipInfo != null && !zipInfo.IsEncrypted && !zipInfo.Needs7Zip)
                {
                    result = await Task.Run(() => RunNativeZipExtractSelected(effectivePath, targetParent, baseName, zipInfo, clean, ct), ct);
                }
                else if (IsTarFamily(lower) && !vol.IsVolumeSet && LocateSystemTar() is string tarExe)
                {
                    result = await RunTarExtractSelectedAsync(tarExe, effectivePath, targetParent, baseName, clean, ct);
                }
                else
                {
                    RefreshEngineAvailability();
                    if (!Has7Zip) throw new InvalidOperationException("提取此归档需要 7-Zip 完整引擎");
                    result = await Run7ZipExtractSelectedAsync(effectivePath, targetParent, baseName, password, clean, ct);
                }

                LastResult = result;
                Progress = 1.0;
                StageText = result.SummaryText;
                Phase = ArchivePhase.Completed;
                ShowClosedDoneBanner($"已提取：{result.PrimaryName}");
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

        private ArchiveCompletionInfo RunNativeZipExtractSelected(string archivePath, string targetParent, string baseName, ZipInspectInfo zipInfo, List<string> selectedPaths, CancellationToken ct)
        {
            string stageDir = Path.Combine(targetParent, $".lingyu_sel_{Guid.NewGuid():N}"[..20]);
            Directory.CreateDirectory(stageDir);
            TryHideDirectory(stageDir);
            TrackTemp(stageDir);

            Encoding enc = zipInfo.HasLegacyEncoding ? ResolveLegacyEncoding() : Encoding.UTF8;
            string stageFullWithSep = Path.GetFullPath(stageDir).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar) + Path.DirectorySeparatorChar;
            var selSet = new HashSet<string>(selectedPaths, StringComparer.OrdinalIgnoreCase);

            long written = 0;
            int fileCount = 0;
            byte[] buf = new byte[65536];

            using (var fs = new FileStream(archivePath, FileMode.Open, FileAccess.Read, FileShare.ReadWrite))
            using (var zip = new ZipArchive(fs, ZipArchiveMode.Read, false, enc))
            {
                var matched = zip.Entries.Where(e =>
                {
                    string norm = e.FullName.Replace('\\', '/').Trim('/');
                    if (string.IsNullOrEmpty(norm) || IsIgnoredExtractedPath(e.FullName)) return false;
                    return selSet.Contains(norm) || selectedPaths.Any(p => norm.StartsWith(p + "/", StringComparison.OrdinalIgnoreCase));
                }).ToList();

                if (matched.Count == 0) throw new InvalidOperationException("未在压缩包中找到所选条目");

                long total = Math.Max(1, matched.Sum(e => e.Length));
                for (int i = 0; i < matched.Count; i++)
                {
                    ct.ThrowIfCancellationRequested();
                    var e = matched[i];
                    string rel = e.FullName.Replace('/', Path.DirectorySeparatorChar).TrimStart(Path.DirectorySeparatorChar);
                    string dest = Path.GetFullPath(Path.Combine(stageDir, rel));
                    if (!dest.StartsWith(stageFullWithSep, StringComparison.OrdinalIgnoreCase))
                        throw new InvalidOperationException("检测到不安全的路径穿越条目（Zip Slip），已拦截");
                    if (e.FullName.EndsWith("/") || e.FullName.EndsWith("\\"))
                    {
                        Directory.CreateDirectory(dest);
                        continue;
                    }
                    string? parent = Path.GetDirectoryName(dest);
                    if (!string.IsNullOrEmpty(parent)) Directory.CreateDirectory(parent);
                    using var ins = e.Open();
                    using var outs = new FileStream(dest, FileMode.Create, FileAccess.Write, FileShare.None);
                    int n;
                    while ((n = ins.Read(buf, 0, buf.Length)) > 0)
                    {
                        ct.ThrowIfCancellationRequested();
                        outs.Write(buf, 0, n);
                        written += n;
                    }
                    fileCount++;
                    ReportProgress(Math.Clamp((double)written / total, 0.05, 0.96), $"正在提取所选 · {i + 1}/{matched.Count}");
                }
            }

            string finalPath = FinalizeAntiBombExtraction(stageDir, targetParent, baseName);
            ClearTempTracking();
            return new ArchiveCompletionInfo
            {
                IsExtract = true,
                OutputPath = finalPath,
                OutputPaths = new List<string> { finalPath },
                OutputBytes = written,
                ItemCount = Math.Max(1, fileCount),
                SummaryText = $"已提取所选 {fileCount} 项"
            };
        }

        private async Task<ArchiveCompletionInfo> RunTarExtractSelectedAsync(string tarExe, string archivePath, string targetParent, string baseName, List<string> selectedPaths, CancellationToken ct)
        {
            string stageDir = Path.Combine(targetParent, $".lingyu_sel_{Guid.NewGuid():N}"[..20]);
            Directory.CreateDirectory(stageDir);
            TryHideDirectory(stageDir);
            TrackTemp(stageDir);

            var psi = new ProcessStartInfo { FileName = tarExe, UseShellExecute = false, CreateNoWindow = true, RedirectStandardError = true };
            psi.ArgumentList.Add("-xf");
            psi.ArgumentList.Add(archivePath);
            psi.ArgumentList.Add("-C");
            psi.ArgumentList.Add(stageDir);
            foreach (var p in selectedPaths) psi.ArgumentList.Add(p);

            using var proc = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 tar.exe");
            _activeProcess = proc;
            string err = await proc.StandardError.ReadToEndAsync(ct);
            await proc.WaitForExitAsync(ct);
            _activeProcess = null;
            if (proc.ExitCode != 0) throw new InvalidOperationException($"提取失败：{(string.IsNullOrWhiteSpace(err) ? $"退出码 {proc.ExitCode}" : err.Trim())}");

            string finalPath = FinalizeAntiBombExtraction(stageDir, targetParent, baseName);
            ClearTempTracking();
            return new ArchiveCompletionInfo
            {
                IsExtract = true,
                OutputPath = finalPath,
                OutputPaths = new List<string> { finalPath },
                OutputBytes = ComputeTotalSize(new[] { finalPath }, 8000),
                ItemCount = selectedPaths.Count,
                SummaryText = $"已提取所选 {selectedPaths.Count} 项"
            };
        }

        private async Task<ArchiveCompletionInfo> Run7ZipExtractSelectedAsync(string archivePath, string targetParent, string baseName, string password, List<string> selectedPaths, CancellationToken ct)
        {
            string stageDir = Path.Combine(targetParent, $".lingyu_sel_{Guid.NewGuid():N}"[..20]);
            Directory.CreateDirectory(stageDir);
            TryHideDirectory(stageDir);
            TrackTemp(stageDir);

            string listFile = Path.Combine(Path.GetTempPath(), $"lingyu_sel_{Guid.NewGuid():N}.txt");
            TrackTemp(listFile);
            await File.WriteAllLinesAsync(listFile, selectedPaths, new UTF8Encoding(false), ct);

            var args = new List<string> { "x", "-y", "-bsp1", $"-p{password}", $"-o{stageDir}", archivePath, $"@{listFile}" };
            var (exitCode, stdout, stderr) = await Run7ZipStreamingAsync(SevenZipPath!, args, "正在提取所选项", ct);
            try { File.Delete(listFile); } catch { }

            if (exitCode != 0)
            {
                string combined = stderr + "\n" + stdout;
                if (combined.Contains("Wrong password", StringComparison.OrdinalIgnoreCase) || combined.Contains("encrypted", StringComparison.OrdinalIgnoreCase))
                    throw new ArchivePasswordRequiredException("密码错误，请重新输入");
                throw new InvalidOperationException($"提取所选项失败：{(string.IsNullOrWhiteSpace(stderr) ? $"退出码 {exitCode}" : stderr.Trim())}");
            }

            string finalPath = FinalizeAntiBombExtraction(stageDir, targetParent, baseName);
            ClearTempTracking();
            return new ArchiveCompletionInfo
            {
                IsExtract = true,
                OutputPath = finalPath,
                OutputPaths = new List<string> { finalPath },
                OutputBytes = ComputeTotalSize(new[] { finalPath }, 8000),
                ItemCount = selectedPaths.Count,
                SummaryText = $"已提取所选 {selectedPaths.Count} 项"
            };
        }

    }
}
