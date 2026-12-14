using System;
using System.Collections.Generic;
using BoringNotchWin.Interop;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Win32 RegisterHotKey global shortcut manager hooked into NotchWindow's WndProc.
    /// Zero keyboard hooks, 100% anti-cheat safe.
    /// </summary>
    public sealed class GlobalHotkeyService
    {
        public const int IdToggleNotch = 9001;
        public const int IdScreenshot = 9002;
        public const int IdTranslate = 9003;
        public const int IdCenterWindow = 9004;
        public const int IdPinWindow = 9005;
        public const int IdScrollingScreenshot = 9006;
        public const int IdQuickNote = 9007;
        public const int IdDdcVolumeUp = 9010;
        public const int IdDdcVolumeDown = 9011;
        public const int IdDdcVolumeMute = 9012;

        private const uint VkVolumeMute = 0xAD;
        private const uint VkVolumeDown = 0xAE;
        private const uint VkVolumeUp = 0xAF;

        public static readonly string[] ToggleNotchPresets =
        {
            "Alt+Space", "Ctrl+Shift+Space", "Alt+`", "禁用"
        };

        public static readonly string[] ScreenshotPresets =
        {
            "Alt+A", "Ctrl+Shift+A", "Alt+Shift+S", "F1", "禁用"
        };

        public static readonly string[] ScrollingScreenshotPresets =
        {
            "Alt+Shift+L", "Ctrl+Alt+L", "Alt+L", "F4", "禁用"
        };

        public static readonly string[] TranslatePresets =
        {
            "Alt+T", "Ctrl+Shift+T", "Alt+D", "Alt+Q", "禁用"
        };

        public static readonly string[] CenterWindowPresets =
        {
            "Alt+Shift+C", "Ctrl+Alt+C", "Alt+C", "F2", "禁用"
        };

        public static readonly string[] PinWindowPresets =
        {
            "Alt+Shift+T", "Ctrl+Alt+T", "Alt+P", "F3", "禁用"
        };

        public static readonly string[] QuickNotePresets =
        {
            "Alt+N", "Ctrl+Alt+N", "Alt+Shift+N", "禁用"
        };

        private IntPtr _hwnd;
        private readonly HashSet<int> _registeredIds = new();
        private bool _ddcVolumeHotkeysEnabled;

        public event Action? ToggleNotchTriggered;
        public event Action? ScreenshotTriggered;
        public event Action? TranslateTriggered;
        public event Action? CenterWindowTriggered;
        public event Action? PinWindowTriggered;
        public event Action? ScrollingScreenshotTriggered;
        public event Action? QuickNoteTriggered;
        public event Action? VolumeUpTriggered;
        public event Action? VolumeDownTriggered;
        public event Action? VolumeMuteTriggered;

        public void Attach(IntPtr hwnd)
        {
            _hwnd = hwnd;
            ReloadFromSettings();
        }

        public void ReloadFromSettings()
        {
            if (_hwnd == IntPtr.Zero) return;
            bool keepDdcVolume = _ddcVolumeHotkeysEnabled;
            UnregisterAll();

            var s = SettingsService.Shared.Current;
            TryRegister(IdToggleNotch, s.HotkeyToggleNotch);
            TryRegister(IdScreenshot, s.HotkeyScreenshot);
            TryRegister(IdTranslate, s.HotkeyTranslate);
            TryRegister(IdCenterWindow, s.HotkeyCenterWindow);
            TryRegister(IdPinWindow, s.HotkeyPinWindow);
            TryRegister(IdScrollingScreenshot, s.HotkeyScrollingScreenshot);
            TryRegister(IdQuickNote, s.HotkeyQuickNote);

            if (keepDdcVolume)
            {
                SetDdcVolumeHotkeysEnabled(true);
            }
        }

        public void SetDdcVolumeHotkeysEnabled(bool enabled)
        {
            _ddcVolumeHotkeysEnabled = enabled;
            if (_hwnd == IntPtr.Zero) return;

            UnregisterId(IdDdcVolumeUp);
            UnregisterId(IdDdcVolumeDown);
            UnregisterId(IdDdcVolumeMute);

            if (!enabled) return;

            // Allow key-repeat on Up/Down for smooth continuous adjustment; no-repeat on Mute toggle
            if (Win32Native.RegisterHotKey(_hwnd, IdDdcVolumeUp, 0, VkVolumeUp))
                _registeredIds.Add(IdDdcVolumeUp);
            if (Win32Native.RegisterHotKey(_hwnd, IdDdcVolumeDown, 0, VkVolumeDown))
                _registeredIds.Add(IdDdcVolumeDown);
            if (Win32Native.RegisterHotKey(_hwnd, IdDdcVolumeMute, Win32Native.MOD_NOREPEAT, VkVolumeMute))
                _registeredIds.Add(IdDdcVolumeMute);
        }

        private void UnregisterId(int id)
        {
            if (_registeredIds.Remove(id) && _hwnd != IntPtr.Zero)
            {
                Win32Native.UnregisterHotKey(_hwnd, id);
            }
        }

        public bool HandleHotkeyMessage(int hotkeyId)
        {
            switch (hotkeyId)
            {
                case IdToggleNotch:
                    ToggleNotchTriggered?.Invoke();
                    return true;
                case IdScreenshot:
                    ScreenshotTriggered?.Invoke();
                    return true;
                case IdTranslate:
                    TranslateTriggered?.Invoke();
                    return true;
                case IdCenterWindow:
                    CenterWindowTriggered?.Invoke();
                    return true;
                case IdPinWindow:
                    PinWindowTriggered?.Invoke();
                    return true;
                case IdScrollingScreenshot:
                    ScrollingScreenshotTriggered?.Invoke();
                    return true;
                case IdQuickNote:
                    QuickNoteTriggered?.Invoke();
                    return true;
                case IdDdcVolumeUp:
                    VolumeUpTriggered?.Invoke();
                    return true;
                case IdDdcVolumeDown:
                    VolumeDownTriggered?.Invoke();
                    return true;
                case IdDdcVolumeMute:
                    VolumeMuteTriggered?.Invoke();
                    return true;
                default:
                    return false;
            }
        }

        public void UnregisterAll()
        {
            if (_hwnd == IntPtr.Zero) return;
            foreach (int id in _registeredIds)
            {
                Win32Native.UnregisterHotKey(_hwnd, id);
            }
            _registeredIds.Clear();
        }

        private void TryRegister(int id, string? spec)
        {
            if (string.IsNullOrWhiteSpace(spec) || spec == "禁用") return;
            if (!TryParseHotkey(spec, out uint mods, out uint vk)) return;

            if (Win32Native.RegisterHotKey(_hwnd, id, mods | Win32Native.MOD_NOREPEAT, vk))
            {
                _registeredIds.Add(id);
            }
        }

        private static bool TryParseHotkey(string spec, out uint modifiers, out uint vk)
        {
            modifiers = 0;
            vk = 0;
            var parts = spec.Split('+', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries);
            if (parts.Length == 0) return false;

            for (int i = 0; i < parts.Length - 1; i++)
            {
                switch (parts[i].ToUpperInvariant())
                {
                    case "ALT": modifiers |= Win32Native.MOD_ALT; break;
                    case "CTRL":
                    case "CONTROL": modifiers |= Win32Native.MOD_CONTROL; break;
                    case "SHIFT": modifiers |= Win32Native.MOD_SHIFT; break;
                    case "WIN": modifiers |= Win32Native.MOD_WIN; break;
                }
            }

            string key = parts[^1].ToUpperInvariant();
            vk = key switch
            {
                "SPACE" => 0x20,
                "`" => 0xC0,
                "F1" => 0x70,
                "F2" => 0x71,
                "F3" => 0x72,
                "F4" => 0x73,
                _ when key.Length == 1 && key[0] >= 'A' && key[0] <= 'Z' => key[0],
                _ when key.Length == 1 && key[0] >= '0' && key[0] <= '9' => key[0],
                _ => 0
            };

            return vk != 0;
        }
    }
}
