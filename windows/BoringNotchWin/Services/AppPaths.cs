using System;
using System.IO;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Centralized LingYu application directories with automatic zero-data-loss migration
    /// from legacy %LocalAppData%\BoringNotch and %ProgramData%\BoringNotch folders.
    /// </summary>
    internal static class AppPaths
    {
        private static readonly object InitLock = new();
        private static bool _migrated;

        public static string LocalDataDir
        {
            get
            {
                string? overrideDir = Environment.GetEnvironmentVariable("LINGYU_DATA_DIR");
                if (!string.IsNullOrWhiteSpace(overrideDir))
                {
                    try { Directory.CreateDirectory(overrideDir); } catch { }
                    return overrideDir;
                }
                string dir = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                    "LingYu");
                EnsureMigrated(dir);
                return dir;
            }
        }

        public static string LegacyLocalDataDir => Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "BoringNotch");

        public static string SharedProgramDataDir => Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
            "LingYu");

        public static string LegacySharedProgramDataDir => Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData),
            "BoringNotch");

        private static void EnsureMigrated(string targetDir)
        {
            if (_migrated) return;
            lock (InitLock)
            {
                if (_migrated) return;
                _migrated = true;
                try
                {
                    Directory.CreateDirectory(targetDir);
                    string legacy = LegacyLocalDataDir;
                    string targetSettings = Path.Combine(targetDir, "settings.json");
                    if (!Directory.Exists(legacy) || File.Exists(targetSettings)) return;

                    // Copy core config files and media subfolders without deleting legacy backup
                    foreach (string file in new[] { "settings.json", "kvm_config.json", "translation_history.json", "clipboard.json", "quick_notes.json", "shelf.json", "calculator_history.json", "transfer_history.json", "timer_state.json" })
                    {
                        string src = Path.Combine(legacy, file);
                        string dst = Path.Combine(targetDir, file);
                        if (File.Exists(src) && !File.Exists(dst))
                        {
                            try { File.Copy(src, dst, overwrite: false); } catch { }
                        }
                    }

                    foreach (string sub in new[] { "tools", "Screenshots", "Recordings", "ClipboardImages" })
                    {
                        string srcSub = Path.Combine(legacy, sub);
                        string dstSub = Path.Combine(targetDir, sub);
                        if (Directory.Exists(srcSub) && !Directory.Exists(dstSub))
                        {
                            CopyDirectorySafe(srcSub, dstSub);
                        }
                    }
                }
                catch { }
            }
        }

        private static void CopyDirectorySafe(string srcDir, string dstDir)
        {
            try
            {
                Directory.CreateDirectory(dstDir);
                foreach (string file in Directory.GetFiles(srcDir))
                {
                    try
                    {
                        string dst = Path.Combine(dstDir, Path.GetFileName(file));
                        if (!File.Exists(dst)) File.Copy(file, dst, overwrite: false);
                    }
                    catch { }
                }
                foreach (string sub in Directory.GetDirectories(srcDir))
                {
                    CopyDirectorySafe(sub, Path.Combine(dstDir, Path.GetFileName(sub)));
                }
            }
            catch { }
        }
    }
}
