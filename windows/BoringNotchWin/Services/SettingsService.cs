using System;
using System.Diagnostics;
using System.IO;
using System.Text.Json;
using BoringNotchWin.Models;
using Microsoft.Win32;

namespace BoringNotchWin.Services
{
    public sealed class SettingsService
    {
        public static SettingsService Shared { get; } = new SettingsService();

        private const string RunKeyPath = @"Software\Microsoft\Windows\CurrentVersion\Run";
        private const string RunValueName = "LingYu";
        private const string LegacyRunValueName = "BoringNotchWin";

        private readonly string _settingsPath;
        private bool _lastAppliedStartWithWindows;
        private readonly JsonSerializerOptions _jsonOptions = new JsonSerializerOptions
        {
            WriteIndented = true,
            PropertyNameCaseInsensitive = true
        };

        public AppSettings Current { get; private set; }
        public event Action? SettingsChanged;

        private SettingsService()
        {
            string appData = AppPaths.LocalDataDir;
            Directory.CreateDirectory(appData);
            _settingsPath = Path.Combine(appData, "settings.json");

            Current = LoadOrCreate();
        }

        private AppSettings LoadOrCreate()
        {
            AppSettings? loaded = null;
            try
            {
                if (File.Exists(_settingsPath))
                {
                    string json = File.ReadAllText(_settingsPath);
                    loaded = JsonSerializer.Deserialize<AppSettings>(json, _jsonOptions);
                }
            }
            catch
            {
                loaded = null;
            }

            var settings = loaded ?? new AppSettings();
            bool dirty = loaded == null;

            if (string.IsNullOrWhiteSpace(settings.PeerId))
            {
                settings.PeerId = Guid.NewGuid().ToString("D");
                dirty = true;
            }

            if (string.IsNullOrWhiteSpace(settings.DeviceName))
            {
                string host = Environment.MachineName;
                settings.DeviceName = string.IsNullOrWhiteSpace(host) ? "Windows PC" : host;
                dirty = true;
            }

            if (string.IsNullOrWhiteSpace(settings.TransferSaveDirectory) ||
                settings.TransferSaveDirectory.EndsWith("BoringNotch快传", StringComparison.OrdinalIgnoreCase))
            {
                settings.TransferSaveDirectory = GetDefaultTransferDirectory();
                dirty = true;
            }

            if (string.IsNullOrWhiteSpace(settings.AccentColorHex))
            {
                settings.AccentColorHex = "#FF38BDF8";
                dirty = true;
            }
            if (settings.TranslationAIBaseUrl == null)
            {
                settings.TranslationAIBaseUrl = "https://api.deepseek.com/v1";
                dirty = true;
            }
            if (settings.TranslationAIModel == null)
            {
                settings.TranslationAIModel = "deepseek-chat";
                dirty = true;
            }
            if (settings.TranslationAIApiKey == null)
            {
                settings.TranslationAIApiKey = "";
                dirty = true;
            }
            if (string.IsNullOrWhiteSpace(settings.HotkeyToggleNotch)) { settings.HotkeyToggleNotch = "Alt+Space"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HotkeyScreenshot)) { settings.HotkeyScreenshot = "Alt+A"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HotkeyScrollingScreenshot)) { settings.HotkeyScrollingScreenshot = "Alt+Shift+L"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HotkeyTranslate)) { settings.HotkeyTranslate = "Alt+T"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HotkeyCenterWindow)) { settings.HotkeyCenterWindow = "Alt+Shift+C"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HotkeyPinWindow)) { settings.HotkeyPinWindow = "Alt+Shift+T"; dirty = true; }

            if (settings.SmartInputAppRules == null)
            {
                settings.SmartInputAppRules = InputAppRule.CreateDefaultRules();
                dirty = true;
            }
            if (settings.SmartInputDomainRules == null)
            {
                settings.SmartInputDomainRules = InputDomainRule.CreateDefaultRules();
                dirty = true;
            }

            // Synchronize StartWithWindows with actual HKCU\Run registry key on first load so
            // Inno Setup's default startup task is NEVER wiped when the user changes unrelated settings!
            bool regAutoStart = IsStartWithWindowsRegistered();
            if (loaded == null)
            {
                settings.StartWithWindows = regAutoStart;
                dirty = true;
            }
            _lastAppliedStartWithWindows = regAutoStart;

            if (dirty)
            {
                SaveInternal(settings);
            }

            return settings;
        }

        public static bool IsStartWithWindowsRegistered()
        {
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: false);
                if (key == null) return false;
                object? val = key.GetValue(RunValueName);
                return val is string s && !string.IsNullOrWhiteSpace(s);
            }
            catch
            {
                return false;
            }
        }

        public static string GetDefaultTransferDirectory()
        {
            string profile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            string downloads = Path.Combine(profile, "Downloads");
            if (!Directory.Exists(downloads))
            {
                downloads = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
            }
            return Path.Combine(downloads, "灵屿快传");
        }

        public string EnsureTransferSaveDirectory()
        {
            string dir = string.IsNullOrWhiteSpace(Current.TransferSaveDirectory)
                ? GetDefaultTransferDirectory()
                : Current.TransferSaveDirectory;
            try
            {
                Directory.CreateDirectory(dir);
            }
            catch
            {
                dir = GetDefaultTransferDirectory();
                try { Directory.CreateDirectory(dir); } catch { }
            }
            return dir;
        }

        public void Save()
        {
            SaveInternal(Current);
            if (Current.StartWithWindows != _lastAppliedStartWithWindows)
            {
                ApplyStartWithWindows(Current.StartWithWindows);
                _lastAppliedStartWithWindows = Current.StartWithWindows;
            }
            SettingsChanged?.Invoke();
        }

        public void SaveSilent()
        {
            SaveInternal(Current);
        }

        private void SaveInternal(AppSettings settings)
        {
            try
            {
                string? parent = Path.GetDirectoryName(_settingsPath);
                if (!string.IsNullOrEmpty(parent))
                {
                    Directory.CreateDirectory(parent);
                }
                string json = JsonSerializer.Serialize(settings, _jsonOptions);
                File.WriteAllText(_settingsPath, json);
            }
            catch
            {
                // Non-fatal
            }
        }

        public void ApplyStartWithWindows(bool enable)
        {
            try
            {
                using var key = Registry.CurrentUser.OpenSubKey(RunKeyPath, writable: true);
                if (key == null) return;

                if (enable)
                {
                    key.DeleteValue(LegacyRunValueName, throwOnMissingValue: false);
                    string? exePath = Process.GetCurrentProcess().MainModule?.FileName;
                    if (!string.IsNullOrWhiteSpace(exePath))
                    {
                        key.SetValue(RunValueName, $"\"{exePath}\"");
                    }
                }
                else
                {
                    key.DeleteValue(RunValueName, throwOnMissingValue: false);
                    key.DeleteValue(LegacyRunValueName, throwOnMissingValue: false);
                }
            }
            catch
            {
                // Ignore registry errors on restricted systems
            }
        }
    }
}
