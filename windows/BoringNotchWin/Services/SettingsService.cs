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
        private readonly object _saveLock = new();
        private string SecretPath => Path.Combine(Path.GetDirectoryName(_settingsPath)!, "translation-key.dpapi");
        private string? _savedKey;
        private bool _unreadableSettings;
        public bool TranslationKeyError { get; private set; }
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
            string? legacy = null;
            try
            {
                if (File.Exists(_settingsPath))
                {
                    string json = File.ReadAllText(_settingsPath);
                    loaded = JsonSerializer.Deserialize<AppSettings>(json, _jsonOptions);
                    using var doc = JsonDocument.Parse(json);
                    foreach (var prop in doc.RootElement.EnumerateObject())
                        if (prop.Name.Equals("TranslationAIApiKey", StringComparison.OrdinalIgnoreCase))
                            legacy = prop.Value.GetString() ?? "";
                }
            }
            catch
            {
                _unreadableSettings = true;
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
            try
            {
                if (File.Exists(SecretPath))
                {
                    _savedKey = UserSecrets.UnprotectDpapi(File.ReadAllText(SecretPath));
                    if (string.IsNullOrEmpty(_savedKey)) throw new IOException();
                }
                else _savedKey = "";
                if (!string.IsNullOrEmpty(legacy) && _savedKey.Length > 0 && legacy != _savedKey)
                    throw new IOException("检测到不同的旧版翻译密钥，已保留原设置");
                settings.TranslationAIApiKey = _savedKey.Length > 0 ? _savedKey : legacy ?? "";
                dirty |= legacy != null;
            }
            catch
            {
                _savedKey = null;
                TranslationKeyError = true;
                settings.TranslationAIApiKey = legacy ?? "";
                if (!string.IsNullOrEmpty(legacy)) _unreadableSettings = true;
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
            if (string.IsNullOrWhiteSpace(settings.NotchExpandedSize)) { settings.NotchExpandedSize = "standard"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.AiEdgeHudSize)) { settings.AiEdgeHudSize = "standard"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.NotchSurfaceMaterial)) { settings.NotchSurfaceMaterial = "smoked"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.ClosedNotchCenterStyle)) { settings.ClosedNotchCenterStyle = "floatingCapsule"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.ClosedLyricsDisplayMode)) { settings.ClosedLyricsDisplayMode = "detached"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.ClosedNotchLeftMicroWidget)) { settings.ClosedNotchLeftMicroWidget = "aiTodayTokens"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.ClosedNotchRightMicroWidget)) { settings.ClosedNotchRightMicroWidget = "aiTodayCost"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.ClosedNotchRightCapsuleLeftWidget)) { settings.ClosedNotchRightCapsuleLeftWidget = "aiTodayTokens"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.ClosedNotchRightCapsuleRightWidget)) { settings.ClosedNotchRightCapsuleRightWidget = "aiTodayCost"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HomeSlot0)) { settings.HomeSlot0 = "player"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HomeSlot1)) { settings.HomeSlot1 = "lyrics"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HomeSlot2)) { settings.HomeSlot2 = "clock"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HomePlayerSkin)) { settings.HomePlayerSkin = "cassette"; dirty = true; }
            if (string.IsNullOrWhiteSpace(settings.HomeClockSkin)) { settings.HomeClockSkin = "saturn"; dirty = true; }
            if (settings.HomeLauncherAppPaths == null) { settings.HomeLauncherAppPaths = new System.Collections.Generic.List<string>(); dirty = true; }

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
            lock (_saveLock)
            {
                if (_unreadableSettings) return;
                var temp = _settingsPath + $".{Guid.NewGuid():N}.tmp";
                try
                {
                    string key = settings.TranslationAIApiKey;
                    if (_savedKey != null && _savedKey != key)
                    {
                        TranslationKeyError = true;
                        if (key.Length == 0) File.Delete(SecretPath);
                        else
                        {
                            string blob = UserSecrets.ProtectDpapi(key);
                            if (blob.Length == 0) return;
                            File.WriteAllText(temp, blob);
                            if (UserSecrets.UnprotectDpapi(File.ReadAllText(temp)) != key) return;
                            File.Move(temp, SecretPath, true);
                            if (UserSecrets.UnprotectDpapi(File.ReadAllText(SecretPath)) != key) return;
                        }
                        _savedKey = key;
                        TranslationKeyError = false;
                    }
                    File.WriteAllText(temp, JsonSerializer.Serialize(settings, _jsonOptions));
                    File.Move(temp, _settingsPath, true);
                }
                catch { /* Keep the last complete settings file for retry. */ }
                finally { try { File.Delete(temp); } catch { } }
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
