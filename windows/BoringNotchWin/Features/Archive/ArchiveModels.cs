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
}
