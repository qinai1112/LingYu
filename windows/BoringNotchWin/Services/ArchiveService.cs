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
    public enum ConvertTabSubMode
    {
        Convert,
        Smart,
        Pdf,
        Archive
    }

    public enum ArchivePhase
    {
        Idle,
        ReadyCompress,
        ReadyExtract,
        Running,
        Completed,
        Failed
    }

    public sealed class ArchivePreviewEntry
    {
        public string Path { get; init; } = "";
        public string Name { get; init; } = "";
        public bool IsDir { get; init; }
        public long Size { get; init; }
        public long PackedSize { get; init; }

        public string ParentPath
        {
            get
            {
                int idx = Path.LastIndexOf('/');
                return idx > 0 ? Path[..idx] : "";
            }
        }
    }

    public sealed class ArchiveListResult
    {
        public bool Ok { get; init; }
        public string Error { get; init; } = "";
        public string ErrorCode { get; init; } = "";
        public string Format { get; init; } = "";
        public string ArchivePath { get; init; } = "";
        public int TotalFiles { get; init; }
        public long TotalBytes { get; init; }
        public long PackedBytes { get; init; }
        public bool HasLegacyEncoding { get; init; }
        public List<ArchivePreviewEntry> Entries { get; init; } = new();
    }

    public sealed class ArchiveCompletionInfo
    {
        public bool IsExtract { get; init; }
        public string OutputPath { get; init; } = "";
        public List<string> OutputPaths { get; init; } = new();
        public long InputBytes { get; init; }
        public long OutputBytes { get; init; }
        public int ItemCount { get; init; }
        public string SummaryText { get; init; } = "";

        public string PrimaryName => Path.GetFileName(OutputPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));

        public string DetailLabel
        {
            get
            {
                if (IsExtract)
                {
                    string sz = OutputBytes > 0 ? $" · {ShelfFileItem.FormatBytes(OutputBytes)}" : "";
                    return $"已解压 {Math.Max(1, ItemCount)} 项{sz}";
                }
                var parts = new List<string>();
                if (OutputPaths.Count > 1) parts.Add($"共 {OutputPaths.Count} 卷");
                if (OutputBytes > 0)
                {
                    parts.Add(ShelfFileItem.FormatBytes(OutputBytes));
                    if (InputBytes > 0 && OutputBytes < InputBytes)
                    {
                        int saved = (int)Math.Round((1.0 - (double)OutputBytes / InputBytes) * 100.0);
                        if (saved >= 3) parts.Add($"省 {saved}%");
                    }
                }
                return parts.Count > 0 ? string.Join(" · ", parts) : SummaryText;
            }
        }
    }

    /// <summary>
    /// 1:1 macOS-parity dual-layer archive engine for Windows (Medium Integrity, zero hooks, zero UAC):
    /// - L1 (Zero-download built-in):
    ///     * .NET 8 ZipArchive with Bit-11 UTF-8 + automatic GB18030/Shift-JIS Chinese filename recovery,
    ///       Zip Slip protection, smart anti-bomb extraction, and macOS/Windows junk filtering.
    ///     * Built-in Windows tar.exe for TAR / TAR.GZ / TAR.BZ2 / TAR.XZ.
    /// - L2 (On-demand official 7-Zip full CLI: 7z.exe + 7z.dll):
    ///     * Auto-reuses existing 7-Zip installation or silently extracts official 7z2606-x64.exe via 7zr.exe
    ///       with SHA-256 verification into %LocalAppData%\BoringNotch\tools\7zip (zero admin required).
    ///     * Full support for 7z / RAR (incl. multi-volume) / AES-256 encryption / split volumes / ISO / DMG / CAB / ZSTD.
    /// </summary>
    public sealed class ArchiveService
    {

        private const string Primary7zrUrl = "https://www.7-zip.org/a/7zr.exe";
        private const string Fallback7zrUrl = "https://github.com/ip7z/7zip/releases/download/26.06/7zr.exe";
        private const string Primary7zX64Url = "https://www.7-zip.org/a/7z2606-x64.exe";
        private const string Fallback7zX64Url = "https://github.com/ip7z/7zip/releases/download/26.06/7z2606-x64.exe";
        private const string Expected7zX64Sha256 = "9b697f65ecc2d9b0152f5ee96d72dde522a7827690349d9307935dacf40f42ec";

        private static readonly HashSet<string> SingleArchiveExts = new(StringComparer.OrdinalIgnoreCase)
        {
            ".zip", ".7z", ".rar", ".tar", ".tgz", ".tbz2", ".tbz", ".txz", ".tzst",
            ".gz", ".bz2", ".xz", ".zst", ".lzma", ".lz4", ".iso", ".dmg", ".cab", ".wim", ".cpio", ".zipx"
        };

        private static readonly HashSet<string> JunkNames = new(StringComparer.OrdinalIgnoreCase)
        {
            ".DS_Store", "__MACOSX", "Thumbs.db", "desktop.ini", ".Spotlight-V100", ".Trashes"
        };

        private static readonly HashSet<string> AlreadyCompressedExts = new(StringComparer.OrdinalIgnoreCase)
        {
            ".jpg", ".jpeg", ".png", ".gif", ".webp", ".heic", ".heif", ".avif",
            ".mp4", ".mov", ".mkv", ".avi", ".webm", ".m4v",
            ".mp3", ".m4a", ".aac", ".ogg", ".opus", ".flac",
            ".zip", ".7z", ".rar", ".gz", ".bz2", ".xz", ".zst", ".dmg", ".docx", ".xlsx", ".pptx", ".pdf"
        };

        private static readonly Regex PctRegex = new(@"(?:^|\s)(\d{1,3})%", RegexOptions.Compiled);
        private static readonly Regex SplitNumericRegex = new(@"^(.+)\.(\d{3})$", RegexOptions.Compiled | RegexOptions.IgnoreCase);
        private static readonly Regex SplitPartRarRegex = new(@"^(.+)\.part(\d+)\.rar$", RegexOptions.Compiled | RegexOptions.IgnoreCase);
        private static readonly Regex SplitZRegex = new(@"^(.+)\.z(\d{2})$", RegexOptions.Compiled | RegexOptions.IgnoreCase);

        public static ArchiveService Shared { get; } = new ArchiveService();

        private readonly string _managed7zDir;
        private readonly string _managed7zExe;
        private readonly List<string> _tempCleanupPaths = new();
        private readonly object _cleanupLock = new();
        private Process? _activeProcess;
        private CancellationTokenSource? _activeCts;
        private CancellationTokenSource? _doneBannerCts;

        // Public UI State
        public ConvertTabSubMode ActiveSubMode { get; set; } = ConvertTabSubMode.Convert;
        public ArchivePhase Phase { get; private set; } = ArchivePhase.Idle;
        public List<string> InputPaths { get; } = new();
        public string PrimaryPath { get; private set; } = "";
        public string PrimaryName { get; private set; } = "";
        public long TotalBytes { get; private set; }
        public bool HasDirectory { get; private set; }
        public string ArchiveFormatTag { get; private set; } = "";
        public bool IsEncrypted { get; private set; }
        public bool Requires7Zip { get; private set; }
        public bool IsVolumeSet { get; private set; }
        public int VolumeCount { get; private set; }
        public string MissingVolumeMessage { get; private set; } = "";
        public bool HasLegacyEncoding { get; private set; }

        public string? SevenZipPath { get; private set; }
        public bool Has7Zip => !string.IsNullOrEmpty(SevenZipPath) && File.Exists(SevenZipPath);
        public bool IsInstalling7Zip { get; private set; }

        // User options
        public bool CleanJunkFiles { get; set; } = true;
        public int SplitVolumeMB { get; set; } = 0; // 0=none, 25, 95, 500, 4096
        public bool EncryptEnabled { get; set; } = false;
        public bool EncryptFileNames { get; set; } = true;
        public string CompressPassword { get; set; } = "";
        public string ExtractPassword { get; set; } = "";

        // Live progress & result
        public double Progress { get; private set; }
        public string StageText { get; private set; } = "";
        public string ActiveActionTitle { get; private set; } = "";
        public ArchiveCompletionInfo? LastResult { get; private set; }
        public string ErrorMessage { get; private set; } = "";
        public string ErrorCode { get; private set; } = ""; // "", "needs7zz", "needsPassword", "missingVolume"
        public string? ClosedDoneBanner { get; private set; }

        public bool IsBusy => Phase == ArchivePhase.Running;
        public bool ShouldShowClosedBanner => IsBusy || !string.IsNullOrEmpty(ClosedDoneBanner);

        public string PrimaryDisplayName => InputPaths.Count > 1 && !IsVolumeSet
            ? $"{PrimaryName} 等 {InputPaths.Count} 项"
            : PrimaryName;

        public string PrimaryBadgeText
        {
            get
            {
                if (IsVolumeSet) return $"{ArchiveFormatTag} · {VolumeCount}卷";
                if (Phase == ArchivePhase.ReadyExtract) return string.IsNullOrEmpty(ArchiveFormatTag) ? "归档" : ArchiveFormatTag;
                if (InputPaths.Count > 1) return $"{InputPaths.Count} 项";
                if (HasDirectory) return "文件夹";
                string ext = Path.GetExtension(PrimaryPath).TrimStart('.').ToUpperInvariant();
                return string.IsNullOrEmpty(ext) ? "FILE" : ext;
            }
        }

        public string TotalSizeLabel => ShelfFileItem.FormatBytes(TotalBytes);

        public event Action? StateChanged;

        static ArchiveService()
        {
            try { Encoding.RegisterProvider(CodePagesEncodingProvider.Instance); } catch { }
        }

        private ArchiveService()
        {
            _managed7zDir = Path.Combine(AppPaths.LocalDataDir, "tools", "7zip");
            _managed7zExe = Path.Combine(_managed7zDir, "7z.exe");
            RefreshEngineAvailability();
        }

        private void Notify() => StateChanged?.Invoke();

        // MARK: - Static Classification Helpers

        public static bool LooksLikeArchive(string path)
        {
            if (Directory.Exists(path)) return false;
            string lower = Path.GetFileName(path).ToLowerInvariant();
            if (lower.EndsWith(".tar.gz") || lower.EndsWith(".tar.bz2") || lower.EndsWith(".tar.xz") || lower.EndsWith(".tar.zst") || lower.EndsWith(".tar.lz4"))
                return true;
            if (SplitPartRarRegex.IsMatch(lower) || SplitZRegex.IsMatch(lower))
                return true;
            var numMatch = SplitNumericRegex.Match(lower);
            if (numMatch.Success)
            {
                string prefix = numMatch.Groups[1].Value;
                if (prefix.EndsWith(".7z") || prefix.EndsWith(".zip") || prefix.EndsWith(".rar") || prefix.EndsWith(".tar"))
                    return true;
            }
            return SingleArchiveExts.Contains(Path.GetExtension(path));
        }

        private static bool IsTarFamily(string lowerName) =>
            lowerName.EndsWith(".tar") || lowerName.EndsWith(".tar.gz") || lowerName.EndsWith(".tgz") ||
            lowerName.EndsWith(".tar.bz2") || lowerName.EndsWith(".tbz2") || lowerName.EndsWith(".tbz") ||
            lowerName.EndsWith(".tar.xz") || lowerName.EndsWith(".txz");

        // MARK: - Engine Discovery

        public void RefreshEngineAvailability()
        {
            SevenZipPath = Locate7Zip();
            Notify();
        }

        private string? Locate7Zip()
        {
            if (File.Exists(_managed7zExe) && File.Exists(Path.Combine(_managed7zDir, "7z.dll")))
                return _managed7zExe;

            string[] common =
            {
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "7-Zip", "7z.exe"),
                Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFilesX86), "7-Zip", "7z.exe"),
                @"C:\Program Files\7-Zip\7z.exe",
                @"C:\Program Files (x86)\7-Zip\7z.exe"
            };
            foreach (var c in common)
            {
                if (File.Exists(c)) return c;
            }

            string pathEnv = Environment.GetEnvironmentVariable("PATH") ?? "";
            foreach (string dir in pathEnv.Split(Path.PathSeparator, StringSplitOptions.RemoveEmptyEntries))
            {
                try
                {
                    string candidate = Path.Combine(dir.Trim(), "7z.exe");
                    if (File.Exists(candidate)) return candidate;
                }
                catch { }
            }
            return null;
        }

        private static string? LocateSystemTar()
        {
            string sys = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.System), "tar.exe");
            return File.Exists(sys) ? sys : null;
        }

        // MARK: - Sub-Mode Switching & Smart Routing

        public void SwitchSubMode(ConvertTabSubMode newMode, bool carryExistingFiles = true)
        {
            if (ActiveSubMode == newMode) return;
            var prev = ActiveSubMode;
            ActiveSubMode = newMode;
            if (carryExistingFiles)
            {
                List<string> existing = prev switch
                {
                    ConvertTabSubMode.Convert => ConverterService.Shared.InputPaths.ToList(),
                    ConvertTabSubMode.Smart => SmartFileProcessorService.Shared.InputPaths.ToList(),
                    ConvertTabSubMode.Pdf => PdfToolboxService.Shared.InputPaths.ToList(),
                    ConvertTabSubMode.Archive => InputPaths.ToList(),
                    _ => new List<string>()
                };
                if (existing.Count > 0)
                {
                    if (newMode == ConvertTabSubMode.Archive && !IsBusy)
                    {
                        LoadPaths(existing);
                        return;
                    }
                    else if (newMode == ConvertTabSubMode.Smart && !SmartFileProcessorService.Shared.IsBusy)
                    {
                        var files = existing.Where(File.Exists).ToList();
                        if (files.Count > 0) SmartFileProcessorService.Shared.LoadPaths(files);
                    }
                    else if (newMode == ConvertTabSubMode.Pdf && !PdfToolboxService.Shared.IsBusy)
                    {
                        var pdfs = existing.Where(p => File.Exists(p) && p.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase)).ToList();
                        if (pdfs.Count > 0) PdfToolboxService.Shared.LoadPaths(pdfs);
                    }
                    else if (newMode == ConvertTabSubMode.Convert)
                    {
                        if (!HasDirectory && existing.All(File.Exists) && !LooksLikeArchive(existing[0]) &&
                            ConverterService.IsConvertibleExtension(Path.GetExtension(existing[0])))
                        {
                            ConverterService.Shared.LoadFiles(existing);
                        }
                    }
                }
            }
            Notify();
        }

        /// <summary>
        /// Unified drag-and-drop / file-picker smart router for the shared Convert tab.
        /// Supports explicit preferredMode across [ 格式转换 | 智能处理 | PDF 工具 | 压缩解压 ].
        /// </summary>
        public void RouteIncomingPaths(IEnumerable<string> rawPaths, ConvertTabSubMode? preferredMode = null)
        {
            var valid = rawPaths
                .Where(p => !string.IsNullOrWhiteSpace(p) && (File.Exists(p) || Directory.Exists(p)))
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
            if (valid.Count == 0) return;

            var targetMode = preferredMode ?? ActiveSubMode;
            bool hasDir = valid.Any(Directory.Exists);
            bool anyArchive = valid.Any(LooksLikeArchive);
            bool allPdfs = !hasDir && valid.All(p => p.EndsWith(".pdf", StringComparison.OrdinalIgnoreCase));
            bool allImages = !hasDir && valid.All(p => ConverterService.IsImageExtension(Path.GetExtension(p)));
            bool isMixedMulti = valid.Count > 1 && !allImages && !allPdfs;
            bool singleConvertible = !hasDir && valid.Count == 1 && !anyArchive &&
                                     ConverterService.IsConvertibleExtension(Path.GetExtension(valid[0]));

            if (targetMode == ConvertTabSubMode.Smart && !hasDir)
            {
                if (SmartFileProcessorService.Shared.IsBusy) return;
                ActiveSubMode = ConvertTabSubMode.Smart;
                SmartFileProcessorService.Shared.LoadPaths(valid);
                Notify();
                return;
            }

            if ((targetMode == ConvertTabSubMode.Pdf || (allPdfs && valid.Count > 1)) && allPdfs)
            {
                if (PdfToolboxService.Shared.IsBusy) return;
                ActiveSubMode = ConvertTabSubMode.Pdf;
                bool append = targetMode == ConvertTabSubMode.Pdf && PdfToolboxService.Shared.InputPaths.Count > 0;
                PdfToolboxService.Shared.LoadPaths(valid, append: append);
                Notify();
                return;
            }

            bool shouldUseArchive;
            if (preferredMode == ConvertTabSubMode.Archive)
            {
                shouldUseArchive = true;
            }
            else if (preferredMode == ConvertTabSubMode.Convert)
            {
                shouldUseArchive = hasDir || anyArchive || isMixedMulti || (!singleConvertible && !allImages);
            }
            else
            {
                shouldUseArchive =
                    hasDir || anyArchive || isMixedMulti ||
                    ActiveSubMode == ConvertTabSubMode.Archive ||
                    (!singleConvertible && !allImages);
            }

            if (shouldUseArchive)
            {
                if (IsBusy) return;
                ActiveSubMode = ConvertTabSubMode.Archive;
                LoadPaths(valid);
            }
            else
            {
                ActiveSubMode = ConvertTabSubMode.Convert;
                ConverterService.Shared.LoadFiles(valid);
                Notify();
            }
        }

        public async void QuickPackToZip(IEnumerable<string> paths)
        {
            var list = paths.Where(p => File.Exists(p) || Directory.Exists(p)).ToList();
            if (list.Count == 0 || IsBusy) return;
            ActiveSubMode = ConvertTabSubMode.Archive;
            LoadPaths(list);
            await StartCompressAsync("zip");
        }

        // MARK: - Load & Inspect Paths

        public void LoadPaths(IEnumerable<string> rawPaths)
        {
            if (IsBusy) return;
            var valid = rawPaths
                .Where(p => !string.IsNullOrWhiteSpace(p) && (File.Exists(p) || Directory.Exists(p)))
                .Select(Path.GetFullPath)
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .ToList();
            if (valid.Count == 0) return;

            RefreshEngineAvailability();
            InputPaths.Clear();
            InputPaths.AddRange(valid);
            ExtractPassword = "";
            LastResult = null;
            ErrorMessage = "";
            ErrorCode = "";
            Progress = 0;
            StageText = "";

            HasDirectory = valid.Any(Directory.Exists);
            TotalBytes = ComputeTotalSize(valid, 8000);
            PrimaryPath = valid[0];
            ArchiveFormatTag = "";
            IsEncrypted = false;
            Requires7Zip = false;
            IsVolumeSet = false;
            VolumeCount = 0;
            MissingVolumeMessage = "";
            HasLegacyEncoding = false;

            bool isArchive = false;
            if (valid.Count == 1 && !HasDirectory)
            {
                var vol = DetectVolumeGroup(valid[0]);
                if (vol.IsVolumeSet)
                {
                    isArchive = true;
                    IsVolumeSet = true;
                    PrimaryPath = vol.FirstVolumePath;
                    VolumeCount = vol.AllVolumePaths.Count;
                    MissingVolumeMessage = vol.MissingMessage;
                    ArchiveFormatTag = DetectFormatTag(PrimaryPath);
                    Requires7Zip = true;
                    TotalBytes = vol.AllVolumePaths.Sum(vp => SafeFileSize(vp));
                }
                else if (LooksLikeArchive(valid[0]))
                {
                    isArchive = true;
                    PrimaryPath = valid[0];
                    ArchiveFormatTag = DetectFormatTag(PrimaryPath);
                }
            }
            else if (valid.Count > 1 && !HasDirectory)
            {
                var vol = DetectVolumeGroup(valid[0]);
                if (vol.IsVolumeSet)
                {
                    var volSet = new HashSet<string>(vol.AllVolumePaths, StringComparer.OrdinalIgnoreCase);
                    if (valid.All(volSet.Contains))
                    {
                        isArchive = true;
                        IsVolumeSet = true;
                        PrimaryPath = vol.FirstVolumePath;
                        VolumeCount = vol.AllVolumePaths.Count;
                        MissingVolumeMessage = vol.MissingMessage;
                        ArchiveFormatTag = DetectFormatTag(PrimaryPath);
                        Requires7Zip = true;
                        TotalBytes = vol.AllVolumePaths.Sum(vp => SafeFileSize(vp));
                    }
                }
            }

            PrimaryName = Path.GetFileName(PrimaryPath.TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar));

            if (isArchive)
            {
                if (!string.IsNullOrEmpty(MissingVolumeMessage))
                {
                    Phase = ArchivePhase.Failed;
                    ErrorMessage = MissingVolumeMessage;
                    ErrorCode = "missingVolume";
                }
                else
                {
                    InspectArchiveQuick(PrimaryPath);
                    Phase = ArchivePhase.ReadyExtract;
                }
            }
            else
            {
                Phase = ArchivePhase.ReadyCompress;
            }
            Notify();
        }

        private void InspectArchiveQuick(string archivePath)
        {
            string lower = Path.GetFileName(archivePath).ToLowerInvariant();
            if (lower.EndsWith(".zip") && !IsVolumeSet)
            {
                var zipInfo = InspectZipCentralDirectory(archivePath);
                if (zipInfo != null)
                {
                    IsEncrypted = zipInfo.IsEncrypted;
                    HasLegacyEncoding = zipInfo.HasLegacyEncoding;
                    Requires7Zip = zipInfo.IsEncrypted || zipInfo.Needs7Zip;
                }
                else
                {
                    Requires7Zip = true;
                }
            }
            else if (IsTarFamily(lower) && !IsVolumeSet && LocateSystemTar() != null)
            {
                Requires7Zip = false;
            }
            else
            {
                Requires7Zip = true;
                if (Has7Zip)
                {
                    IsEncrypted = Probe7ZipEncrypted(SevenZipPath!, archivePath);
                }
            }
        }

        public void ClearFiles()
        {
            CancelActive();
            InputPaths.Clear();
            PrimaryPath = "";
            PrimaryName = "";
            TotalBytes = 0;
            HasDirectory = false;
            ArchiveFormatTag = "";
            IsEncrypted = false;
            Requires7Zip = false;
            IsVolumeSet = false;
            VolumeCount = 0;
            MissingVolumeMessage = "";
            HasLegacyEncoding = false;
            CompressPassword = "";
            ExtractPassword = "";
            EncryptEnabled = false;
            SplitVolumeMB = 0;
            LastResult = null;
            ErrorMessage = "";
            ErrorCode = "";
            Progress = 0;
            StageText = "";
            Phase = ArchivePhase.Idle;
            Notify();
        }

        public void ReturnToReadyState()
        {
            Progress = 0;
            StageText = "";
            ErrorMessage = "";
            ErrorCode = "";
            LastResult = null;
            if (InputPaths.Count == 0)
            {
                Phase = ArchivePhase.Idle;
            }
            else if (!string.IsNullOrEmpty(MissingVolumeMessage))
            {
                Phase = ArchivePhase.Failed;
                ErrorMessage = MissingVolumeMessage;
                ErrorCode = "missingVolume";
            }
            else if (!string.IsNullOrEmpty(ArchiveFormatTag) && !HasDirectory)
            {
                Phase = ArchivePhase.ReadyExtract;
            }
            else
            {
                Phase = ArchivePhase.ReadyCompress;
            }
            Notify();
        }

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
