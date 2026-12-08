using System;
using System.Collections.Generic;
using System.IO;
using System.Text.Json;

namespace BoringNotchWin.Services
{
    public sealed class KvmTrustedPeerRecord
    {
        public string PeerId { get; set; } = "";
        public string DeviceName { get; set; } = "";
        public string Platform { get; set; } = "macOS";
        public string LastIp { get; set; } = "";
        public int TcpPort { get; set; } = 18768;
        public int UdpPort { get; set; } = 18769;
        public string Secret { get; set; } = "";
    }

    public sealed class KvmDiscoveredPeerRecord
    {
        public string PeerId { get; set; } = "";
        public string DeviceName { get; set; } = "";
        public string Platform { get; set; } = "macOS";
        public string Ip { get; set; } = "";
        public int TcpPort { get; set; } = 18768;
        public int UdpPort { get; set; } = 18769;
        public bool LockScreenCapable { get; set; }
        public double LastSeenUnix { get; set; }
    }

    public sealed class KvmConfigData
    {
        public string PeerId { get; set; } = "";
        public string DeviceName { get; set; } = "";
        public bool Enabled { get; set; } = true;
        public bool LinkDisplaySwitch { get; set; } = true;
        public int LocalInputSource { get; set; } = 0x0F; // Default DP on Windows
        public int RemoteInputSource { get; set; } = 0x11; // Default HDMI 1 (Mac) when linking display switch
        public bool SyncClipboard { get; set; } = true;
        public bool MapCmdToCtrl { get; set; } = true;
        public bool InvertScroll { get; set; } = true;
        public bool OnlyPairedMode { get; set; } = false;
        public string PreferredPeerId { get; set; } = "";
        public Dictionary<string, KvmTrustedPeerRecord> TrustedPeers { get; set; } = new();
    }

    /// <summary>
    /// Shared KVM configuration store accessible to BOTH LocalSystem LingYuKvmService (Session 0/1)
    /// and the standard user desktop WPF app (%ProgramData%\BoringNotch\kvm_config.json with
    /// automatic %LocalAppData%\BoringNotch fallback for Portable ZIP mode).
    /// </summary>
    public static class KvmConfigStore
    {
        private static readonly object FileLock = new();
        private static readonly JsonSerializerOptions JsonOpts = new()
        {
            WriteIndented = true,
            PropertyNameCaseInsensitive = true
        };

        public static string SharedConfigPath => Path.Combine(AppPaths.SharedProgramDataDir, "kvm_config.json");
        public static string LegacySharedConfigPath => Path.Combine(AppPaths.LegacySharedProgramDataDir, "kvm_config.json");
        public static string UserFallbackConfigPath => Path.Combine(AppPaths.LocalDataDir, "kvm_config.json");

        public static KvmConfigData Load()
        {
            lock (FileLock)
            {
                KvmConfigData? cfg = TryRead(SharedConfigPath)
                    ?? TryRead(LegacySharedConfigPath)
                    ?? TryRead(UserFallbackConfigPath);
                bool dirty = cfg == null || !File.Exists(SharedConfigPath);
                cfg ??= new KvmConfigData();

                if (string.IsNullOrWhiteSpace(cfg.PeerId))
                {
                    cfg.PeerId = Guid.NewGuid().ToString("D");
                    dirty = true;
                }
                if (string.IsNullOrWhiteSpace(cfg.DeviceName))
                {
                    string host = Environment.MachineName;
                    cfg.DeviceName = string.IsNullOrWhiteSpace(host) ? "Windows PC" : host;
                    dirty = true;
                }
                cfg.TrustedPeers ??= new Dictionary<string, KvmTrustedPeerRecord>();

                if (dirty)
                {
                    SaveInternal(cfg);
                }
                return cfg;
            }
        }

        public static void Save(KvmConfigData cfg)
        {
            lock (FileLock)
            {
                SaveInternal(cfg);
            }
        }

        private static KvmConfigData? TryRead(string path)
        {
            try
            {
                if (!File.Exists(path)) return null;
                string json = File.ReadAllText(path);
                return JsonSerializer.Deserialize<KvmConfigData>(json, JsonOpts);
            }
            catch
            {
                return null;
            }
        }

        private static void SaveInternal(KvmConfigData cfg)
        {
            string json = JsonSerializer.Serialize(cfg, JsonOpts);
            bool wroteShared = TryWrite(SharedConfigPath, json);
            if (!wroteShared)
            {
                TryWrite(UserFallbackConfigPath, json);
            }
            else
            {
                // Keep user fallback mirrored when running as interactive user
                try
                {
                    string userDir = Path.GetDirectoryName(UserFallbackConfigPath) ?? "";
                    if (!string.IsNullOrEmpty(userDir) && Directory.Exists(userDir))
                    {
                        File.WriteAllText(UserFallbackConfigPath, json);
                    }
                }
                catch { }
            }
        }

        private static bool TryWrite(string path, string content)
        {
            try
            {
                string? dir = Path.GetDirectoryName(path);
                if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
                string tmp = path + ".tmp";
                File.WriteAllText(tmp, content);
                File.Move(tmp, path, overwrite: true);
                return true;
            }
            catch
            {
                return false;
            }
        }
    }
}
