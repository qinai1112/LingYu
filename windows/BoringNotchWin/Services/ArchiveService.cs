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

    }
}
