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
        // MARK: - L2 One-Click 7-Zip Full Engine Installer (7z.exe + 7z.dll, Zero UAC)

        public async Task Install7ZipOneClickAsync()
        {
            if (IsInstalling7Zip || IsBusy) return;
            CancelActive();
            var cts = new CancellationTokenSource();
            _activeCts = cts;
            var ct = cts.Token;

            IsInstalling7Zip = true;
            Phase = ArchivePhase.Running;
            ActiveActionTitle = "配置 7-Zip";
            Progress = 0.04;
            StageText = "正在连接 7-Zip 官方源（免管理员权限）…";
            ErrorMessage = "";
            ErrorCode = "";
            Notify();

            string tempDir = Path.Combine(Path.GetTempPath(), $"lingyu_7z_{Guid.NewGuid():N}");
            TrackTemp(tempDir);

            try
            {
                Directory.CreateDirectory(tempDir);
                Directory.CreateDirectory(_managed7zDir);

                string path7zr = Path.Combine(tempDir, "7zr.exe");
                string pathInstaller = Path.Combine(tempDir, "7z2606-x64.exe");

                StageText = "正在下载提取器 (1/2)…";
                Progress = 0.08;
                Notify();
                await DownloadWithFallbackAsync(new[] { Primary7zrUrl, Fallback7zrUrl }, path7zr, 0.08, 0.30, "下载提取器", ct);

                StageText = "正在下载官方 7-Zip 26.06 完整引擎 (2/2)…";
                Progress = 0.32;
                Notify();
                await DownloadWithFallbackAsync(new[] { Primary7zX64Url, Fallback7zX64Url }, pathInstaller, 0.32, 0.78, "下载 7-Zip", ct);

                Progress = 0.82;
                StageText = "正在校验 SHA-256 完整性…";
                Notify();
                string actualSha = await ComputeSha256HexAsync(pathInstaller, ct);
                if (!string.Equals(actualSha, Expected7zX64Sha256, StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidOperationException("7-Zip 官方包 SHA-256 校验未通过，已中止安装");
                }

                Progress = 0.88;
                StageText = "正在免安装提取 7z.exe + 7z.dll…";
                Notify();
                string extractDir = Path.Combine(tempDir, "out");
                Directory.CreateDirectory(extractDir);

                var psi = new ProcessStartInfo
                {
                    FileName = path7zr,
                    UseShellExecute = false,
                    CreateNoWindow = true,
                    RedirectStandardOutput = true,
                    RedirectStandardError = true
                };
                psi.ArgumentList.Add("x");
                psi.ArgumentList.Add("-y");
                psi.ArgumentList.Add($"-o{extractDir}");
                psi.ArgumentList.Add(pathInstaller);
                psi.ArgumentList.Add("7z.exe");
                psi.ArgumentList.Add("7z.dll");

                using (var proc = Process.Start(psi) ?? throw new InvalidOperationException("无法启动 7zr 提取器"))
                {
                    _activeProcess = proc;
                    await proc.WaitForExitAsync(ct);
                    _activeProcess = null;
                    if (proc.ExitCode != 0)
                        throw new InvalidOperationException($"提取 7-Zip 失败（退出码 {proc.ExitCode}）");
                }

                string srcExe = Path.Combine(extractDir, "7z.exe");
                string srcDll = Path.Combine(extractDir, "7z.dll");
                if (!File.Exists(srcExe) || !File.Exists(srcDll))
                    throw new InvalidOperationException("安装包中未找到 7z.exe / 7z.dll");

                File.Copy(srcExe, Path.Combine(_managed7zDir, "7z.exe"), overwrite: true);
                File.Copy(srcDll, Path.Combine(_managed7zDir, "7z.dll"), overwrite: true);

                RefreshEngineAvailability();
                if (!Has7Zip)
                    throw new InvalidOperationException("7-Zip 验证未通过");

                ShowClosedDoneBanner("7-Zip 完整引擎已就绪");
                if (InputPaths.Count > 0)
                {
                    var reload = InputPaths.ToList();
                    IsInstalling7Zip = false;
                    Phase = ArchivePhase.Idle;
                    LoadPaths(reload);
                }
                else
                {
                    Phase = ArchivePhase.Idle;
                    Progress = 1.0;
                    StageText = "7-Zip 已就绪";
                }
            }
            catch (OperationCanceledException)
            {
                ReturnToReadyState();
            }
            catch (Exception ex)
            {
                Phase = ArchivePhase.Failed;
                ErrorMessage = $"配置 7-Zip 失败：{ex.Message}";
                ErrorCode = "needs7zz";
            }
            finally
            {
                IsInstalling7Zip = false;
                _activeProcess = null;
                CleanupTrackedTemps();
                Notify();
            }
        }

        private async Task DownloadWithFallbackAsync(string[] urls, string destPath, double pStart, double pEnd, string label, CancellationToken ct)
        {
            Exception? lastEx = null;
            using var http = new HttpClient { Timeout = TimeSpan.FromMinutes(3) };
            http.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", "LingYu/4.4");

            foreach (var url in urls)
            {
                try
                {
                    using var resp = await http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, ct);
                    resp.EnsureSuccessStatusCode();
                    long total = resp.Content.Headers.ContentLength ?? 0;

                    await using var net = await resp.Content.ReadAsStreamAsync(ct);
                    await using var fs = File.Create(destPath);
                    byte[] buf = new byte[65536];
                    long readSum = 0;
                    int n;
                    while ((n = await net.ReadAsync(buf, ct)) > 0)
                    {
                        await fs.WriteAsync(buf.AsMemory(0, n), ct);
                        readSum += n;
                        if (total > 0)
                        {
                            double frac = Math.Clamp((double)readSum / total, 0, 1);
                            double p = pStart + frac * (pEnd - pStart);
                            if (Math.Abs(p - Progress) >= 0.02)
                            {
                                Progress = p;
                                StageText = $"正在{label}… {(int)Math.Round(frac * 100)}%";
                                Notify();
                            }
                        }
                    }
                    return;
                }
                catch (OperationCanceledException) { throw; }
                catch (Exception ex)
                {
                    lastEx = ex;
                    try { if (File.Exists(destPath)) File.Delete(destPath); } catch { }
                }
            }
            throw lastEx ?? new InvalidOperationException("下载失败");
        }

        private static async Task<string> ComputeSha256HexAsync(string path, CancellationToken ct)
        {
            await using var fs = File.OpenRead(path);
            byte[] hash = await SHA256.HashDataAsync(fs, ct);
            return Convert.ToHexString(hash).ToLowerInvariant();
        }


        // MARK: - Smart Anti-Bomb Extraction Finalizer

        private static string FinalizeAntiBombExtraction(string stageDir, string targetParent, string baseName)
        {
            // Strip top-level Mac/Win junk
            foreach (var entry in Directory.GetFileSystemEntries(stageDir))
            {
                if (IsJunkName(Path.GetFileName(entry)))
                {
                    try
                    {
                        if (Directory.Exists(entry)) Directory.Delete(entry, true);
                        else File.Delete(entry);
                    }
                    catch { }
                }
            }

            var remaining = Directory.GetFileSystemEntries(stageDir);
            if (remaining.Length == 1)
            {
                string single = remaining[0];
                string itemName = Path.GetFileName(single);
                string dest;
                if (Directory.Exists(single))
                {
                    dest = UniqueDirectoryPath(targetParent, itemName);
                    Directory.Move(single, dest);
                }
                else
                {
                    string stem = Path.GetFileNameWithoutExtension(itemName);
                    string ext = Path.GetExtension(itemName);
                    dest = UniqueFilePath(targetParent, string.IsNullOrEmpty(stem) ? itemName : stem, ext);
                    File.Move(single, dest);
                }
                try { Directory.Delete(stageDir, true); } catch { }
                return dest;
            }

            // Multiple loose items: keep wrapped inside archive-named folder (un-hide it!)
            string wrapped = UniqueDirectoryPath(targetParent, baseName);
            try
            {
                var attrs = File.GetAttributes(stageDir);
                if ((attrs & FileAttributes.Hidden) != 0)
                    File.SetAttributes(stageDir, attrs & ~FileAttributes.Hidden);
            }
            catch { }
            Directory.Move(stageDir, wrapped);
            return wrapped;
        }

        // MARK: - ZIP Central Directory Inspector (Encryption & GB18030 Detection)

        private sealed class ZipInspectInfo
        {
            public bool IsEncrypted { get; init; }
            public bool Needs7Zip { get; init; }
            public bool HasLegacyEncoding { get; init; }
        }

        private static ZipInspectInfo? InspectZipCentralDirectory(string path)
        {
            try
            {
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                if (fs.Length < 22) return null;

                int tailLen = (int)Math.Min(65557, fs.Length);
                fs.Seek(fs.Length - tailLen, SeekOrigin.Begin);
                byte[] tail = new byte[tailLen];
                int read = fs.Read(tail, 0, tailLen);
                if (read < 22) return null;

                int eocdIdx = -1;
                for (int i = read - 22; i >= 0; i--)
                {
                    if (tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06)
                    {
                        eocdIdx = i;
                        break;
                    }
                }
                if (eocdIdx < 0) return null;

                ushort totalEntries = BitConverter.ToUInt16(tail, eocdIdx + 10);
                uint cdSize = BitConverter.ToUInt32(tail, eocdIdx + 12);
                uint cdOffset = BitConverter.ToUInt32(tail, eocdIdx + 16);

                if (totalEntries == 0xFFFF || cdSize == 0xFFFFFFFF || cdOffset == 0xFFFFFFFF)
                    return new ZipInspectInfo { IsEncrypted = false, Needs7Zip = true, HasLegacyEncoding = false };

                if ((long)cdOffset + cdSize > fs.Length) return null;

                fs.Seek(cdOffset, SeekOrigin.Begin);
                byte[] cd = new byte[cdSize];
                if (fs.Read(cd, 0, cd.Length) < cd.Length) return null;

                bool encrypted = false;
                bool needs7z = false;
                bool hasLegacy = false;
                var strictUtf8 = new UTF8Encoding(false, throwOnInvalidBytes: true);

                int cursor = 0;
                while (cursor + 46 <= cd.Length)
                {
                    if (cd[cursor] != 0x50 || cd[cursor + 1] != 0x4B || cd[cursor + 2] != 0x01 || cd[cursor + 3] != 0x02)
                        break;

                    ushort flags = BitConverter.ToUInt16(cd, cursor + 8);
                    ushort method = BitConverter.ToUInt16(cd, cursor + 10);
                    int nameLen = BitConverter.ToUInt16(cd, cursor + 28);
                    int extraLen = BitConverter.ToUInt16(cd, cursor + 30);
                    int commentLen = BitConverter.ToUInt16(cd, cursor + 32);

                    if ((flags & 0x0001) != 0) encrypted = true;
                    if (method != 0 && method != 8) needs7z = true;

                    int nameStart = cursor + 46;
                    if (nameStart + nameLen <= cd.Length && (flags & 0x0800) == 0)
                    {
                        bool hasHighBit = false;
                        for (int k = 0; k < nameLen; k++)
                        {
                            if (cd[nameStart + k] >= 0x80) { hasHighBit = true; break; }
                        }
                        if (hasHighBit)
                        {
                            try { _ = strictUtf8.GetString(cd, nameStart, nameLen); }
                            catch { hasLegacy = true; }
                        }
                    }

                    cursor = nameStart + nameLen + extraLen + commentLen;
                }

                return new ZipInspectInfo
                {
                    IsEncrypted = encrypted,
                    Needs7Zip = needs7z,
                    HasLegacyEncoding = hasLegacy
                };
            }
            catch
            {
                return null;
            }
        }

        private static Encoding ResolveLegacyEncoding()
        {
            try { return Encoding.GetEncoding("GB18030"); } catch { }
            try { return Encoding.GetEncoding(936); } catch { }
            return Encoding.UTF8;
        }

        // MARK: - Multi-Volume Detection & Missing Part Diagnostics

        private sealed class VolumeGroupInfo
        {
            public bool IsVolumeSet { get; init; }
            public string FirstVolumePath { get; init; } = "";
            public List<string> AllVolumePaths { get; init; } = new();
            public string MissingMessage { get; init; } = "";
            public string BaseName { get; init; } = "";
        }

        private static VolumeGroupInfo DetectVolumeGroup(string path)
        {
            string dir = Path.GetDirectoryName(path) ?? "";
            string name = Path.GetFileName(path);
            if (string.IsNullOrEmpty(dir) || !Directory.Exists(dir))
                return new VolumeGroupInfo { IsVolumeSet = false, FirstVolumePath = path, AllVolumePaths = new() { path }, BaseName = StripArchiveBaseName(name) };

            string[] siblings = Directory.GetFiles(dir).Select(Path.GetFileName).Where(n => !string.IsNullOrEmpty(n)).ToArray()!;

            // Pattern 1: .7z.001 / .zip.001
            var numMatch = SplitNumericRegex.Match(name);
            if (numMatch.Success)
            {
                string prefix = numMatch.Groups[1].Value;
                string lowerPrefix = prefix.ToLowerInvariant();
                if (lowerPrefix.EndsWith(".7z") || lowerPrefix.EndsWith(".zip") || lowerPrefix.EndsWith(".rar") || lowerPrefix.EndsWith(".tar"))
                {
                    var map = new SortedDictionary<int, string>();
                    foreach (var s in siblings)
                    {
                        if (s.StartsWith(prefix + ".", StringComparison.OrdinalIgnoreCase))
                        {
                            string suf = s[(prefix.Length + 1)..];
                            if (suf.Length == 3 && int.TryParse(suf, out int n) && n >= 1)
                                map[n] = Path.Combine(dir, s);
                        }
                    }
                    if (map.Count > 0)
                    {
                        int max = map.Keys.Max();
                        string missing = "";
                        for (int i = 1; i <= max; i++)
                        {
                            if (!map.ContainsKey(i))
                            {
                                missing = $"缺少分卷 {prefix}.{i:D3}，请补齐后再解压";
                                break;
                            }
                        }
                        return new VolumeGroupInfo
                        {
                            IsVolumeSet = true,
                            FirstVolumePath = map.TryGetValue(1, out var first) ? first : map.Values.First(),
                            AllVolumePaths = map.Values.ToList(),
                            MissingMessage = missing,
                            BaseName = StripArchiveBaseName(prefix)
                        };
                    }
                }
            }

            // Pattern 2: .part1.rar / .part01.rar
            var rarMatch = SplitPartRarRegex.Match(name);
            if (rarMatch.Success)
            {
                string stem = rarMatch.Groups[1].Value;
                int digits = rarMatch.Groups[2].Value.Length;
                var map = new SortedDictionary<int, string>();
                foreach (var s in siblings)
                {
                    var sm = SplitPartRarRegex.Match(s);
                    if (sm.Success && string.Equals(sm.Groups[1].Value, stem, StringComparison.OrdinalIgnoreCase) &&
                        int.TryParse(sm.Groups[2].Value, out int n) && n >= 1)
                    {
                        map[n] = Path.Combine(dir, s);
                    }
                }
                if (map.Count > 0)
                {
                    int max = map.Keys.Max();
                    string missing = "";
                    for (int i = 1; i <= max; i++)
                    {
                        if (!map.ContainsKey(i))
                        {
                            missing = $"缺少分卷 {stem}.part{i.ToString().PadLeft(digits, '0')}.rar，请补齐后再解压";
                            break;
                        }
                    }
                    return new VolumeGroupInfo
                    {
                        IsVolumeSet = true,
                        FirstVolumePath = map.TryGetValue(1, out var first) ? first : map.Values.First(),
                        AllVolumePaths = map.Values.ToList(),
                        MissingMessage = missing,
                        BaseName = stem
                    };
                }
            }

            // Pattern 3: .z01/.z02 + .zip
            var zMatch = SplitZRegex.Match(name);
            string? splitZipStem = zMatch.Success ? zMatch.Groups[1].Value : null;
            if (splitZipStem == null && name.EndsWith(".zip", StringComparison.OrdinalIgnoreCase))
            {
                string cand = name[..^4];
                if (siblings.Any(s => string.Equals(s, $"{cand}.z01", StringComparison.OrdinalIgnoreCase)))
                    splitZipStem = cand;
            }
            if (splitZipStem != null)
            {
                var map = new SortedDictionary<int, string>();
                string? mainZip = null;
                foreach (var s in siblings)
                {
                    if (string.Equals(s, $"{splitZipStem}.zip", StringComparison.OrdinalIgnoreCase))
                    {
                        mainZip = Path.Combine(dir, s);
                    }
                    else
                    {
                        var zm = SplitZRegex.Match(s);
                        if (zm.Success && string.Equals(zm.Groups[1].Value, splitZipStem, StringComparison.OrdinalIgnoreCase) &&
                            int.TryParse(zm.Groups[2].Value, out int n) && n >= 1)
                        {
                            map[n] = Path.Combine(dir, s);
                        }
                    }
                }
                int max = map.Count > 0 ? map.Keys.Max() : 1;
                string missing = "";
                if (mainZip == null) missing = $"缺少主分卷 {splitZipStem}.zip，请补齐后再解压";
                else
                {
                    for (int i = 1; i <= max; i++)
                    {
                        if (!map.ContainsKey(i))
                        {
                            missing = $"缺少分卷 {splitZipStem}.z{i:D2}，请补齐后再解压";
                            break;
                        }
                    }
                }
                var all = map.Values.ToList();
                if (mainZip != null) all.Add(mainZip);
                return new VolumeGroupInfo
                {
                    IsVolumeSet = true,
                    FirstVolumePath = mainZip ?? (all.FirstOrDefault() ?? path),
                    AllVolumePaths = all,
                    MissingMessage = missing,
                    BaseName = splitZipStem
                };
            }

            return new VolumeGroupInfo { IsVolumeSet = false, FirstVolumePath = path, AllVolumePaths = new() { path }, BaseName = StripArchiveBaseName(name) };
        }

        // MARK: - Helpers

        private sealed class ZipCollectItem
        {
            public string SourcePath { get; init; } = "";
            public string ArchivePath { get; init; } = "";
            public bool IsDirectory { get; init; }
            public long Size { get; init; }
        }

        private static List<ZipCollectItem> CollectFilesForZip(List<string> sources, bool cleanJunk, CancellationToken ct)
        {
            var results = new List<ZipCollectItem>();
            var usedTopNames = new HashSet<string>(StringComparer.OrdinalIgnoreCase);

            foreach (var raw in sources)
            {
                ct.ThrowIfCancellationRequested();
                string std = raw.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
                bool isDir = Directory.Exists(std);
                if (!isDir && !File.Exists(std)) continue;

                string topName = Path.GetFileName(std);
                if (usedTopNames.Contains(topName))
                {
                    string stem = isDir ? topName : Path.GetFileNameWithoutExtension(topName);
                    string ext = isDir ? "" : Path.GetExtension(topName);
                    int idx = 2;
                    while (usedTopNames.Contains($"{stem} ({idx}){ext}")) idx++;
                    topName = $"{stem} ({idx}){ext}";
                }
                usedTopNames.Add(topName);

                if (!isDir)
                {
                    if (cleanJunk && IsJunkName(Path.GetFileName(std))) continue;
                    results.Add(new ZipCollectItem { SourcePath = std, ArchivePath = topName, IsDirectory = false, Size = SafeFileSize(std) });
                    continue;
                }

                results.Add(new ZipCollectItem { SourcePath = std, ArchivePath = topName + "/", IsDirectory = true, Size = 0 });
                CollectDirectoryRecursive(std, topName, cleanJunk, results, ct);
            }
            return results;
        }

        private static void CollectDirectoryRecursive(string dirPath, string relPrefix, bool cleanJunk, List<ZipCollectItem> list, CancellationToken ct)
        {
            ct.ThrowIfCancellationRequested();
            IEnumerable<string> children;
            try { children = Directory.EnumerateFileSystemEntries(dirPath); } catch { return; }

            foreach (var child in children)
            {
                ct.ThrowIfCancellationRequested();
                string name = Path.GetFileName(child);
                if (cleanJunk && IsJunkName(name)) continue;

                try
                {
                    var attrs = File.GetAttributes(child);
                    if ((attrs & FileAttributes.ReparsePoint) != 0) continue; // Avoid symlink loops
                    string entryRel = $"{relPrefix}/{name}";
                    if ((attrs & FileAttributes.Directory) != 0)
                    {
                        list.Add(new ZipCollectItem { SourcePath = child, ArchivePath = entryRel + "/", IsDirectory = true, Size = 0 });
                        CollectDirectoryRecursive(child, entryRel, cleanJunk, list, ct);
                    }
                    else
                    {
                        list.Add(new ZipCollectItem { SourcePath = child, ArchivePath = entryRel, IsDirectory = false, Size = SafeFileSize(child) });
                    }
                }
                catch { }
            }
        }

        private static string DetectFormatTag(string path)
        {
            string lower = Path.GetFileName(path).ToLowerInvariant();
            if (lower.EndsWith(".tar.gz") || lower.EndsWith(".tgz")) return "TAR.GZ";
            if (lower.EndsWith(".tar.bz2") || lower.EndsWith(".tbz2") || lower.EndsWith(".tbz")) return "TAR.BZ2";
            if (lower.EndsWith(".tar.xz") || lower.EndsWith(".txz")) return "TAR.XZ";
            if (lower.EndsWith(".tar.zst") || lower.EndsWith(".tzst")) return "TAR.ZST";
            if (SplitPartRarRegex.IsMatch(lower)) return "RAR 分卷";
            if (SplitZRegex.IsMatch(lower)) return "ZIP 分卷";
            if (SplitNumericRegex.IsMatch(lower))
            {
                if (lower.Contains(".7z.")) return "7Z 分卷";
                if (lower.Contains(".zip.")) return "ZIP 分卷";
                if (lower.Contains(".rar.")) return "RAR 分卷";
            }
            string ext = Path.GetExtension(path).TrimStart('.').ToUpperInvariant();
            return string.IsNullOrEmpty(ext) ? "ARCHIVE" : ext;
        }

        private static string StripArchiveBaseName(string fileName)
        {
            string lower = fileName.ToLowerInvariant();
            foreach (var ext in new[] { ".tar.gz", ".tar.bz2", ".tar.xz", ".tar.zst", ".tar.lz4" })
            {
                if (lower.EndsWith(ext)) return fileName[..^ext.Length];
            }
            string stem = Path.GetFileNameWithoutExtension(fileName);
            return string.IsNullOrEmpty(stem) ? "归档文件" : stem;
        }

        private static string BuildDefaultArchiveBaseName(List<string> sources)
        {
            string first = sources[0].TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar);
            if (sources.Count == 1)
            {
                if (Directory.Exists(first)) return Path.GetFileName(first);
                string stem = Path.GetFileNameWithoutExtension(first);
                return string.IsNullOrEmpty(stem) ? Path.GetFileName(first) : stem;
            }
            string s = Directory.Exists(first) ? Path.GetFileName(first) : Path.GetFileNameWithoutExtension(first);
            if (string.IsNullOrEmpty(s)) s = Path.GetFileName(first);
            return $"{s} 等{sources.Count}项";
        }

        private static bool IsJunkName(string name) => JunkNames.Contains(name) || name.StartsWith("._", StringComparison.Ordinal);

        private static bool IsIgnoredExtractedPath(string entryName)
        {
            var parts = entryName.Replace('\\', '/').Split('/', StringSplitOptions.RemoveEmptyEntries);
            if (parts.Length == 0) return true;
            if (string.Equals(parts[0], "__MACOSX", StringComparison.OrdinalIgnoreCase)) return true;
            return IsJunkName(parts[^1]);
        }

        private static string UniqueFilePath(string dir, string baseName, string extWithDot)
        {
            string cand = Path.Combine(dir, $"{baseName}{extWithDot}");
            int i = 2;
            while (File.Exists(cand) || Directory.Exists(cand))
            {
                cand = Path.Combine(dir, $"{baseName} ({i}){extWithDot}");
                i++;
            }
            return cand;
        }

        private static string UniqueDirectoryPath(string dir, string baseName)
        {
            string cand = Path.Combine(dir, baseName);
            int i = 2;
            while (Directory.Exists(cand) || File.Exists(cand))
            {
                cand = Path.Combine(dir, $"{baseName} ({i})");
                i++;
            }
            return cand;
        }

        private static string UniqueArchiveBaseName(string dir, string baseName, string ext, bool isSplit)
        {
            bool Exists(string stem) =>
                File.Exists(Path.Combine(dir, $"{stem}.{ext}")) ||
                (isSplit && File.Exists(Path.Combine(dir, $"{stem}.{ext}.001")));

            if (!Exists(baseName)) return baseName;
            int i = 2;
            while (Exists($"{baseName} ({i})")) i++;
            return $"{baseName} ({i})";
        }

        private static void TryHideDirectory(string dir)
        {
            try { File.SetAttributes(dir, File.GetAttributes(dir) | FileAttributes.Hidden); } catch { }
        }

        private static long SafeFileSize(string path)
        {
            try { return File.Exists(path) ? new FileInfo(path).Length : 0; } catch { return 0; }
        }

        private static long ComputeTotalSize(IEnumerable<string> paths, int fileLimit)
        {
            long total = 0;
            int count = 0;
            foreach (var p in paths)
            {
                if (count >= fileLimit) break;
                if (File.Exists(p))
                {
                    total += SafeFileSize(p);
                    count++;
                }
                else if (Directory.Exists(p))
                {
                    try
                    {
                        foreach (var f in Directory.EnumerateFiles(p, "*", SearchOption.AllDirectories))
                        {
                            total += SafeFileSize(f);
                            count++;
                            if (count >= fileLimit) break;
                        }
                    }
                    catch { }
                }
            }
            return total;
        }

        private static int CountExtractedItems(string path)
        {
            if (File.Exists(path)) return 1;
            if (!Directory.Exists(path)) return 0;
            try { return Math.Max(1, Directory.EnumerateFileSystemEntries(path, "*", SearchOption.AllDirectories).Take(50000).Count()); }
            catch { return 1; }
        }

        private void ReportProgress(double p, string stage)
        {
            Progress = Math.Clamp(p, 0.02, 0.99);
            StageText = stage;
            Notify();
        }

        private void ShowClosedDoneBanner(string msg)
        {
            try { _doneBannerCts?.Cancel(); } catch { }
            var cts = new CancellationTokenSource();
            _doneBannerCts = cts;
            ClosedDoneBanner = msg;
            Notify();

            _ = Task.Run(async () =>
            {
                try
                {
                    await Task.Delay(2600, cts.Token);
                    if (!cts.IsCancellationRequested)
                    {
                        ClosedDoneBanner = null;
                        Notify();
                    }
                }
                catch { }
            });
        }

        public void DismissClosedDoneBanner()
        {
            try { _doneBannerCts?.Cancel(); } catch { }
            if (ClosedDoneBanner != null)
            {
                ClosedDoneBanner = null;
                Notify();
            }
        }

        private void TrackTemp(string path)
        {
            lock (_cleanupLock) _tempCleanupPaths.Add(path);
        }

        private void ClearTempTracking()
        {
            lock (_cleanupLock) _tempCleanupPaths.Clear();
        }

        private void CleanupTrackedTemps()
        {
            List<string> list;
            lock (_cleanupLock)
            {
                list = _tempCleanupPaths.ToList();
                _tempCleanupPaths.Clear();
            }
            foreach (var p in list)
            {
                try
                {
                    if (Directory.Exists(p)) Directory.Delete(p, true);
                    else if (File.Exists(p)) File.Delete(p);
                }
                catch { }
            }
        }

        public void CancelActive()
        {
            try { _activeCts?.Cancel(); } catch { }
            try { if (_activeProcess != null && !_activeProcess.HasExited) _activeProcess.Kill(entireProcessTree: true); } catch { }
            _activeProcess = null;
            CleanupTrackedTemps();
        }
    }
}
