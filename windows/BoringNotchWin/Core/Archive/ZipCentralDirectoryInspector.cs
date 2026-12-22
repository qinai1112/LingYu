using System;
using System.IO;
using System.Text;

namespace BoringNotchWin.Core.Archive
{
    public sealed class ZipCentralDirectoryInspectInfo
    {
        public bool IsEncrypted { get; init; }
        public bool Needs7Zip { get; init; }
        public bool HasLegacyEncoding { get; init; }
    }

    /// <summary>
    /// Pure System.IO/System.Text ZIP Central Directory inspector (zero WPF/Win32 dependencies).
    /// Detects traditional/AES encryption flags, non-Store/Deflate compression methods,
    /// ZIP64 headers, and legacy non-UTF-8 (e.g. GB18030) entry filenames.
    /// </summary>
    public static class ZipCentralDirectoryInspector
    {
        public static ZipCentralDirectoryInspectInfo? Inspect(string path)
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
                {
                    return new ZipCentralDirectoryInspectInfo
                    {
                        IsEncrypted = false,
                        Needs7Zip = true,
                        HasLegacyEncoding = false
                    };
                }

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

                return new ZipCentralDirectoryInspectInfo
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
    }
}
