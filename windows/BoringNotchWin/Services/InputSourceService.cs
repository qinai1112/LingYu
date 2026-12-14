using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.Linq;
using System.Runtime.InteropServices;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using BoringNotchWin.Views;

namespace BoringNotchWin.Services
{
    public sealed class RunningWinAppInfo
    {
        public string ProcessName { get; set; } = "";
        public string DisplayName { get; set; } = "";
    }

    /// <summary>
    /// Anti-cheat safe Smart IME Auto-Switcher (ZERO WH_KEYBOARD_LL / WH_MOUSE_LL hooks).
    /// Uses official SetWinEventHook(EVENT_SYSTEM_FOREGROUND) + low-overhead 260ms IMM32 status polling.
    /// Supports both single-layout Chinese IMEs (Microsoft Pinyin, WeType, Sogou, Rime) via WM_IME_CONTROL
    /// and separate English keyboard layouts (0x0409) via WM_INPUTLANGCHANGEREQUEST.
    /// </summary>
    public sealed class InputSourceService
    {

        private static readonly HashSet<string> BrowserProcessNames = new(StringComparer.OrdinalIgnoreCase)
        {
            "chrome", "msedge", "brave", "firefox", "arc", "vivaldi", "opera", "360chrome", "360se", "qqbrowser"
        };

        public static InputSourceService Shared { get; } = new InputSourceService();

        private readonly FullscreenMonitorService _fullscreenMonitor = new();
        private readonly Dictionary<string, InputTargetLanguage> _rememberedByProcess = new(StringComparer.OrdinalIgnoreCase);
        private readonly object _stateLock = new();

        private IntPtr _winEventHook = IntPtr.Zero;
        private Win32Native.WinEventDelegate? _winEventDelegate;
        private CancellationTokenSource? _pollCts;
        private InputSourceHudWindow? _hudWindow;

        private bool _isStarted;
        private bool _isScreenLocked;
        private IntPtr _activeHwnd = IntPtr.Zero;
        private string _activeProcessName = "";
        private string _lastBrowserRuleKey = "";
        private InputTargetLanguage? _lastObservedLanguage;
        private DateTime _suppressManualUntilUtc = DateTime.MinValue;

        public InputTargetLanguage CurrentLanguage { get; private set; } = InputTargetLanguage.English;
        public string LastContextSummary { get; private set; } = "";

        public event Action<InputTargetLanguage>? NotchBadgeFlashed;
        public event Action? StateChanged;

        private InputSourceService() { }

        public void Start()
        {
            if (_isStarted) return;
            _isStarted = true;

            var dispatcher = Application.Current?.Dispatcher;
            if (dispatcher == null) return;

            dispatcher.BeginInvoke(() =>
            {
                try
                {
                    _winEventDelegate = OnForegroundWinEvent;
                    _winEventHook = Win32Native.SetWinEventHook(
                        Win32Native.EVENT_SYSTEM_FOREGROUND,
                        Win32Native.EVENT_SYSTEM_FOREGROUND,
                        IntPtr.Zero,
                        _winEventDelegate,
                        0,
                        0,
                        Win32Native.WINEVENT_OUTOFCONTEXT | Win32Native.WINEVENT_SKIPOWNPROCESS);
                }
                catch { }
            });

            _pollCts = new CancellationTokenSource();
            var token = _pollCts.Token;
            _ = Task.Run(() => PollLoopAsync(token), token);
        }

        public void Stop()
        {
            if (!_isStarted) return;
            _isStarted = false;

            try { _pollCts?.Cancel(); } catch { }
            try { _pollCts?.Dispose(); } catch { }
            _pollCts = null;

            var dispatcher = Application.Current?.Dispatcher;
            if (dispatcher != null && !dispatcher.HasShutdownStarted)
            {
                dispatcher.BeginInvoke(() =>
                {
                    if (_winEventHook != IntPtr.Zero)
                    {
                        try { Win32Native.UnhookWinEvent(_winEventHook); } catch { }
                        _winEventHook = IntPtr.Zero;
                    }
                    try { _hudWindow?.Close(); } catch { }
                    _hudWindow = null;
                });
            }
        }

        public void SetScreenLocked(bool locked)
        {
            _isScreenLocked = locked;
            if (locked)
            {
                Application.Current?.Dispatcher.BeginInvoke(() =>
                {
                    try { _hudWindow?.HideImmediately(); } catch { }
                });
            }
        }

        public void PreviewHud(InputTargetLanguage language)
        {
            TriggerHudFeedback(language, caretPoint: null, bypassEnvironmentChecks: true);
        }

        public void ResetDefaultRules()
        {
            var s = SettingsService.Shared.Current;
            s.SmartInputAppRules = InputAppRule.CreateDefaultRules();
            s.SmartInputDomainRules = InputDomainRule.CreateDefaultRules();
            SettingsService.Shared.Save();
            StateChanged?.Invoke();
        }

        public List<RunningWinAppInfo> GetRunningVisibleApps()
        {
            var dict = new Dictionary<string, RunningWinAppInfo>(StringComparer.OrdinalIgnoreCase);
            uint ownPid = (uint)Environment.ProcessId;
            try
            {
                Win32Native.EnumWindows((hwnd, _) =>
                {
                    try
                    {
                        if (!Win32Native.IsWindowVisible(hwnd) || Win32Native.IsWindowCloaked(hwnd)) return true;
                        Win32Native.GetWindowThreadProcessId(hwnd, out uint pid);
                        if (pid == 0 || pid == ownPid) return true;
                        string title = Win32Native.ReadWindowTitle(hwnd);
                        if (string.IsNullOrWhiteSpace(title)) return true;
                        string procName = SafeGetProcessName(pid);
                        if (string.IsNullOrWhiteSpace(procName)) return true;
                        if (string.Equals(procName, "explorer", StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(procName, "TextInputHost", StringComparison.OrdinalIgnoreCase) ||
                            string.Equals(procName, "ApplicationFrameHost", StringComparison.OrdinalIgnoreCase))
                        {
                            return true;
                        }
                        if (!dict.ContainsKey(procName))
                        {
                            dict[procName] = new RunningWinAppInfo
                            {
                                ProcessName = procName,
                                DisplayName = procName
                            };
                        }
                    }
                    catch { }
                    return true;
                }, IntPtr.Zero);
            }
            catch { }

            return dict.Values.OrderBy(a => a.ProcessName, StringComparer.OrdinalIgnoreCase).ToList();
        }

        private void OnForegroundWinEvent(
            IntPtr hWinEventHook,
            uint eventType,
            IntPtr hwnd,
            int idObject,
            int idChild,
            uint dwEventThread,
            uint dwmsEventTime)
        {
            try
            {
                if (hwnd == IntPtr.Zero || !_isStarted) return;
                _ = Task.Run(() => HandleForegroundChanged(hwnd));
            }
            catch { }
        }

        private void HandleForegroundChanged(IntPtr fgHwnd)
        {
            try
            {
                var s = SettingsService.Shared.Current;
                if (!s.SmartInputEnabled) return;
                if (ShouldSuppressForEnvironment()) return;

                Win32Native.GetWindowThreadProcessId(fgHwnd, out uint pid);
                if (pid == 0 || pid == (uint)Environment.ProcessId) return;

                string procName = SafeGetProcessName(pid);
                if (string.IsNullOrWhiteSpace(procName)) return;

                // Save leaving app's language before updating active state
                lock (_stateLock)
                {
                    if (s.SmartInputAutoRemember &&
                        !string.IsNullOrWhiteSpace(_activeProcessName) &&
                        !string.Equals(_activeProcessName, procName, StringComparison.OrdinalIgnoreCase) &&
                        FindAppRule(_activeProcessName) == null &&
                        _lastObservedLanguage.HasValue)
                    {
                        _rememberedByProcess[_activeProcessName] = _lastObservedLanguage.Value;
                    }

                    _activeHwnd = fgHwnd;
                    _activeProcessName = procName;
                    _lastBrowserRuleKey = "";
                }

                // Small 30ms settle so target app's IMM/TSF focus finishes activating
                Thread.Sleep(30);
                if (Win32Native.GetForegroundWindow() != fgHwnd) return;

                // Browser title/domain rule evaluation first
                if (s.SmartInputEnableBrowserDomains && BrowserProcessNames.Contains(procName))
                {
                    string title = Win32Native.ReadWindowTitle(fgHwnd);
                    var domainRule = FindDomainRule(title);
                    if (domainRule != null)
                    {
                        lock (_stateLock)
                        {
                            _lastBrowserRuleKey = $"domain:{domainRule.Pattern}:{domainRule.Target}";
                        }
                        LastContextSummary = $"{domainRule.Pattern} → {(domainRule.Target == InputTargetLanguage.Chinese ? "中文" : "英文")}";
                        ApplyLanguageToWindow(fgHwnd, domainRule.Target, showHudIfChanged: true);
                        return;
                    }
                }

                // App rule next
                var appRule = FindAppRule(procName);
                if (appRule != null)
                {
                    LastContextSummary = $"{appRule.DisplayName} → {(appRule.Target == InputTargetLanguage.Chinese ? "中文" : "英文")}";
                    ApplyLanguageToWindow(fgHwnd, appRule.Target, showHudIfChanged: true);
                    return;
                }

                // Auto-remember fallback
                if (s.SmartInputAutoRemember)
                {
                    InputTargetLanguage remembered;
                    bool hasMemory;
                    lock (_stateLock)
                    {
                        hasMemory = _rememberedByProcess.TryGetValue(procName, out remembered);
                    }
                    if (hasMemory)
                    {
                        LastContextSummary = $"{procName} (记忆) → {(remembered == InputTargetLanguage.Chinese ? "中文" : "英文")}";
                        ApplyLanguageToWindow(fgHwnd, remembered, showHudIfChanged: true);
                        return;
                    }
                }

                // Refresh observed baseline for this new window
                var detected = ReadForegroundLanguage(fgHwnd);
                if (detected.HasValue)
                {
                    lock (_stateLock)
                    {
                        _lastObservedLanguage = detected.Value;
                        CurrentLanguage = detected.Value;
                    }
                }
            }
            catch { }
        }

        private async Task PollLoopAsync(CancellationToken token)
        {
            int tick = 0;
            while (!token.IsCancellationRequested)
            {
                try
                {
                    await Task.Delay(260, token).ConfigureAwait(false);
                    if (token.IsCancellationRequested) break;

                    var s = SettingsService.Shared.Current;
                    if (!s.SmartInputEnabled || ShouldSuppressForEnvironment()) continue;

                    IntPtr fg = Win32Native.GetForegroundWindow();
                    if (fg == IntPtr.Zero) continue;

                    Win32Native.GetWindowThreadProcessId(fg, out uint pid);
                    if (pid == 0 || pid == (uint)Environment.ProcessId) continue;

                    tick++;

                    // Check browser tab title switch every ~1.0s while a browser is active
                    if (s.SmartInputEnableBrowserDomains && (tick % 4 == 0))
                    {
                        string proc;
                        string lastKey;
                        lock (_stateLock)
                        {
                            proc = _activeProcessName;
                            lastKey = _lastBrowserRuleKey;
                        }
                        if (fg == _activeHwnd && BrowserProcessNames.Contains(proc))
                        {
                            string title = Win32Native.ReadWindowTitle(fg);
                            var domainRule = FindDomainRule(title);
                            if (domainRule != null)
                            {
                                string newKey = $"domain:{domainRule.Pattern}:{domainRule.Target}";
                                if (!string.Equals(newKey, lastKey, StringComparison.OrdinalIgnoreCase))
                                {
                                    lock (_stateLock) { _lastBrowserRuleKey = newKey; }
                                    LastContextSummary = $"{domainRule.Pattern} → {(domainRule.Target == InputTargetLanguage.Chinese ? "中文" : "英文")}";
                                    ApplyLanguageToWindow(fg, domainRule.Target, showHudIfChanged: true);
                                    continue;
                                }
                            }
                        }
                    }

                    // Detect manual IME switches via IMM32 / HKL status delta (zero keyboard hook!)
                    var detected = ReadForegroundLanguage(fg);
                    if (!detected.HasValue) continue;

                    bool changedManually = false;
                    string procForMemory = "";
                    lock (_stateLock)
                    {
                        bool sameWindow = (fg == _activeHwnd);
                        if (_lastObservedLanguage.HasValue &&
                            _lastObservedLanguage.Value != detected.Value &&
                            sameWindow &&
                            DateTime.UtcNow >= _suppressManualUntilUtc)
                        {
                            changedManually = true;
                            procForMemory = _activeProcessName;
                        }
                        _lastObservedLanguage = detected.Value;
                        CurrentLanguage = detected.Value;
                    }

                    if (changedManually)
                    {
                        if (s.SmartInputAutoRemember &&
                            !string.IsNullOrWhiteSpace(procForMemory) &&
                            FindAppRule(procForMemory) == null)
                        {
                            lock (_stateLock)
                            {
                                _rememberedByProcess[procForMemory] = detected.Value;
                            }
                        }

                        if (s.SmartInputShowHudOnManualSwitch)
                        {
                            var caret = TryGetCaretScreenPoint(fg);
                            TriggerHudFeedback(detected.Value, caret, bypassEnvironmentChecks: false);
                        }
                        StateChanged?.Invoke();
                    }
                }
                catch (OperationCanceledException)
                {
                    break;
                }
                catch { }
            }
        }

        private InputTargetLanguage? ReadForegroundLanguage(IntPtr fgHwnd)
        {
            if (fgHwnd == IntPtr.Zero) return null;
            uint tid = Win32Native.GetWindowThreadProcessId(fgHwnd, out _);
            if (tid == 0) return null;

            IntPtr targetHwnd = fgHwnd;
            var gui = new Win32Native.GUITHREADINFO { cbSize = Marshal.SizeOf<Win32Native.GUITHREADINFO>() };
            if (Win32Native.GetGUIThreadInfo(tid, ref gui) && gui.hwndFocus != IntPtr.Zero)
            {
                targetHwnd = gui.hwndFocus;
            }

            IntPtr hkl = Win32Native.GetKeyboardLayout(tid);
            ushort langId = (ushort)((long)hkl & 0xFFFF);
            ushort primaryLang = (ushort)(langId & 0x03FF);

            // Non-Chinese keyboard layout (e.g. 0x0409 English US)
            if (primaryLang != 0x04)
            {
                return InputTargetLanguage.English;
            }

            // Chinese layout (Microsoft Pinyin / WeType / Sogou / Rime): query IMM32 default IME window
            IntPtr imeWnd = Win32Native.ImmGetDefaultIMEWnd(targetHwnd);
            if (imeWnd == IntPtr.Zero && targetHwnd != fgHwnd)
            {
                imeWnd = Win32Native.ImmGetDefaultIMEWnd(fgHwnd);
            }
            if (imeWnd == IntPtr.Zero)
            {
                return InputTargetLanguage.Chinese;
            }

            bool openOk = Win32Native.SendMessageTimeout(
                imeWnd,
                Win32Native.WM_IME_CONTROL,
                (IntPtr)Win32Native.IMC_GETOPENSTATUS,
                IntPtr.Zero,
                Win32Native.SMTO_ABORTIFHUNG,
                90,
                out IntPtr openRes) != IntPtr.Zero;

            bool convOk = Win32Native.SendMessageTimeout(
                imeWnd,
                Win32Native.WM_IME_CONTROL,
                (IntPtr)Win32Native.IMC_GETCONVERSIONMODE,
                IntPtr.Zero,
                Win32Native.SMTO_ABORTIFHUNG,
                90,
                out IntPtr convRes) != IntPtr.Zero;

            if (!openOk && !convOk) return null;

            bool isOpen = !openOk || openRes != IntPtr.Zero;
            bool isNative = !convOk || (((long)convRes & Win32Native.IME_CMODE_NATIVE) != 0);
            return (isOpen && isNative) ? InputTargetLanguage.Chinese : InputTargetLanguage.English;
        }

        private void ApplyLanguageToWindow(IntPtr fgHwnd, InputTargetLanguage target, bool showHudIfChanged)
        {
            var before = ReadForegroundLanguage(fgHwnd);
            if (before.HasValue && before.Value == target)
            {
                lock (_stateLock)
                {
                    _lastObservedLanguage = target;
                    CurrentLanguage = target;
                }
                return;
            }

            uint tid = Win32Native.GetWindowThreadProcessId(fgHwnd, out _);
            if (tid == 0) return;

            IntPtr targetHwnd = fgHwnd;
            var gui = new Win32Native.GUITHREADINFO { cbSize = Marshal.SizeOf<Win32Native.GUITHREADINFO>() };
            if (Win32Native.GetGUIThreadInfo(tid, ref gui) && gui.hwndFocus != IntPtr.Zero)
            {
                targetHwnd = gui.hwndFocus;
            }

            IntPtr hkl = Win32Native.GetKeyboardLayout(tid);
            ushort langId = (ushort)((long)hkl & 0xFFFF);
            ushort primaryLang = (ushort)(langId & 0x03FF);

            lock (_stateLock)
            {
                _suppressManualUntilUtc = DateTime.UtcNow.AddMilliseconds(700);
            }

            if (target == InputTargetLanguage.English)
            {
                if (primaryLang == 0x04)
                {
                    // First try flipping IME_CMODE_NATIVE off in the current Chinese IME (ideal for Microsoft Pinyin / WeType / Sogou)
                    IntPtr imeWnd = Win32Native.ImmGetDefaultIMEWnd(targetHwnd);
                    if (imeWnd == IntPtr.Zero && targetHwnd != fgHwnd) imeWnd = Win32Native.ImmGetDefaultIMEWnd(fgHwnd);

                    if (imeWnd != IntPtr.Zero)
                    {
                        long curMode = 0;
                        if (Win32Native.SendMessageTimeout(
                                imeWnd, Win32Native.WM_IME_CONTROL,
                                (IntPtr)Win32Native.IMC_GETCONVERSIONMODE, IntPtr.Zero,
                                Win32Native.SMTO_ABORTIFHUNG, 90, out IntPtr modeRes) != IntPtr.Zero)
                        {
                            curMode = (long)modeRes;
                        }
                        long engMode = curMode & ~Win32Native.IME_CMODE_NATIVE;
                        Win32Native.SendMessageTimeout(
                            imeWnd, Win32Native.WM_IME_CONTROL,
                            (IntPtr)Win32Native.IMC_SETCONVERSIONMODE, (IntPtr)engMode,
                            Win32Native.SMTO_ABORTIFHUNG, 90, out _);
                    }

                    // Verify after 55ms; if stubborn TSF IME ignored conversion mode, fall back to installed English layout (0x0409)
                    Thread.Sleep(55);
                    if (ReadForegroundLanguage(fgHwnd) != InputTargetLanguage.English)
                    {
                        IntPtr engHkl = FindInstalledKeyboardLayout(wantChinese: false);
                        if (engHkl != IntPtr.Zero)
                        {
                            Win32Native.PostMessage(targetHwnd, Win32Native.WM_INPUTLANGCHANGEREQUEST, IntPtr.Zero, engHkl);
                            if (targetHwnd != fgHwnd)
                                Win32Native.PostMessage(fgHwnd, Win32Native.WM_INPUTLANGCHANGEREQUEST, IntPtr.Zero, engHkl);
                        }
                    }
                }
            }
            else
            {
                // Target Chinese
                if (primaryLang != 0x04)
                {
                    IntPtr zhHkl = FindInstalledKeyboardLayout(wantChinese: true);
                    if (zhHkl != IntPtr.Zero)
                    {
                        Win32Native.PostMessage(targetHwnd, Win32Native.WM_INPUTLANGCHANGEREQUEST, IntPtr.Zero, zhHkl);
                        if (targetHwnd != fgHwnd)
                            Win32Native.PostMessage(fgHwnd, Win32Native.WM_INPUTLANGCHANGEREQUEST, IntPtr.Zero, zhHkl);
                        Thread.Sleep(60);
                    }
                }

                IntPtr imeWnd = Win32Native.ImmGetDefaultIMEWnd(targetHwnd);
                if (imeWnd == IntPtr.Zero && targetHwnd != fgHwnd) imeWnd = Win32Native.ImmGetDefaultIMEWnd(fgHwnd);
                if (imeWnd != IntPtr.Zero)
                {
                    Win32Native.SendMessageTimeout(
                        imeWnd, Win32Native.WM_IME_CONTROL,
                        (IntPtr)Win32Native.IMC_SETOPENSTATUS, (IntPtr)1,
                        Win32Native.SMTO_ABORTIFHUNG, 90, out _);

                    long curMode = 0;
                    if (Win32Native.SendMessageTimeout(
                            imeWnd, Win32Native.WM_IME_CONTROL,
                            (IntPtr)Win32Native.IMC_GETCONVERSIONMODE, IntPtr.Zero,
                            Win32Native.SMTO_ABORTIFHUNG, 90, out IntPtr modeRes) != IntPtr.Zero)
                    {
                        curMode = (long)modeRes;
                    }
                    long zhMode = curMode | Win32Native.IME_CMODE_NATIVE;
                    Win32Native.SendMessageTimeout(
                        imeWnd, Win32Native.WM_IME_CONTROL,
                        (IntPtr)Win32Native.IMC_SETCONVERSIONMODE, (IntPtr)zhMode,
                        Win32Native.SMTO_ABORTIFHUNG, 90, out _);
                }
            }

            lock (_stateLock)
            {
                _lastObservedLanguage = target;
                CurrentLanguage = target;
            }

            if (showHudIfChanged && (!before.HasValue || before.Value != target))
            {
                var caret = TryGetCaretScreenPoint(fgHwnd);
                TriggerHudFeedback(target, caret, bypassEnvironmentChecks: false);
            }
            StateChanged?.Invoke();
        }

        private static IntPtr FindInstalledKeyboardLayout(bool wantChinese)
        {
            try
            {
                int count = Win32Native.GetKeyboardLayoutList(0, null);
                if (count <= 0) return IntPtr.Zero;
                var list = new IntPtr[count];
                int actual = Win32Native.GetKeyboardLayoutList(count, list);
                for (int i = 0; i < actual; i++)
                {
                    ushort langId = (ushort)((long)list[i] & 0xFFFF);
                    ushort primary = (ushort)(langId & 0x03FF);
                    if (wantChinese && primary == 0x04) return list[i];
                    if (!wantChinese && primary == 0x09) return list[i];
                }
                if (!wantChinese)
                {
                    for (int i = 0; i < actual; i++)
                    {
                        ushort langId = (ushort)((long)list[i] & 0xFFFF);
                        ushort primary = (ushort)(langId & 0x03FF);
                        if (primary != 0x04) return list[i];
                    }
                }
            }
            catch { }
            return IntPtr.Zero;
        }

        private static Win32Native.POINT? TryGetCaretScreenPoint(IntPtr fgHwnd)
        {
            try
            {
                uint tid = Win32Native.GetWindowThreadProcessId(fgHwnd, out _);
                if (tid == 0) return null;
                var gui = new Win32Native.GUITHREADINFO { cbSize = Marshal.SizeOf<Win32Native.GUITHREADINFO>() };
                if (!Win32Native.GetGUIThreadInfo(tid, ref gui)) return null;
                if (gui.hwndCaret == IntPtr.Zero) return null;
                if (gui.rcCaret.Height <= 0 || gui.rcCaret.Height > 220) return null;
                if (gui.rcCaret.Left == 0 && gui.rcCaret.Top == 0 && gui.rcCaret.Right == 0 && gui.rcCaret.Bottom == 0)
                    return null;

                var pt = new Win32Native.POINT
                {
                    X = (gui.rcCaret.Left + gui.rcCaret.Right) / 2,
                    Y = gui.rcCaret.Top
                };
                if (Win32Native.ClientToScreen(gui.hwndCaret, ref pt))
                {
                    if (pt.X != 0 || pt.Y != 0)
                    {
                        return pt;
                    }
                }
            }
            catch { }
            return null;
        }

        private void TriggerHudFeedback(InputTargetLanguage language, Win32Native.POINT? caretPoint, bool bypassEnvironmentChecks)
        {
            var mode = SettingsService.Shared.Current.SmartInputHudMode;
            if (mode == InputHudDisplayMode.Off) return;
            if (!bypassEnvironmentChecks && ShouldSuppressForEnvironment()) return;

            if (mode == InputHudDisplayMode.Notch || mode == InputHudDisplayMode.Both)
            {
                NotchBadgeFlashed?.Invoke(language);
            }

            if (mode == InputHudDisplayMode.Cursor || mode == InputHudDisplayMode.Both)
            {
                Application.Current?.Dispatcher.BeginInvoke(() =>
                {
                    try
                    {
                        _hudWindow ??= new InputSourceHudWindow();
                        _hudWindow.ShowLanguagePill(language, caretPoint);
                    }
                    catch { }
                });
            }
        }

        private bool ShouldSuppressForEnvironment()
        {
            if (_isScreenLocked) return true;
            if (KvmService.Shared.IsActiveSession) return true;
            if (_fullscreenMonitor.IsFullscreenAppActiveOnPrimaryMonitor(IntPtr.Zero)) return true;
            return false;
        }

        private static InputAppRule? FindAppRule(string processName)
        {
            var rules = SettingsService.Shared.Current.SmartInputAppRules;
            if (rules == null || rules.Count == 0) return null;
            return rules.FirstOrDefault(r => string.Equals(r.ProcessName, processName, StringComparison.OrdinalIgnoreCase));
        }

        private static InputDomainRule? FindDomainRule(string windowTitle)
        {
            if (string.IsNullOrWhiteSpace(windowTitle)) return null;
            var rules = SettingsService.Shared.Current.SmartInputDomainRules;
            if (rules == null || rules.Count == 0) return null;

            string lowerTitle = windowTitle.ToLowerInvariant();
            foreach (var rule in rules)
            {
                string pat = (rule.Pattern ?? "").Trim().ToLowerInvariant();
                if (string.IsNullOrEmpty(pat)) continue;
                if (lowerTitle.Contains(pat)) return rule;

                string? stem = ResolveDomainTitleStem(pat);
                if (!string.IsNullOrEmpty(stem) && lowerTitle.Contains(stem))
                {
                    return rule;
                }
            }
            return null;
        }

        private static string? ResolveDomainTitleStem(string pattern) => pattern switch
        {
            "github.com" => "github",
            "stackoverflow.com" => "stack overflow",
            "learn.microsoft.com" => "microsoft learn",
            "zhihu.com" => "知乎",
            "wx.qq.com" => "微信",
            "feishu.cn" => "飞书",
            "bilibili.com" => "哔哩哔哩",
            "docs.qq.com" => "腾讯文档",
            "xiaohongshu.com" => "小红书",
            "weibo.com" => "微博",
            "baidu.com" => "百度",
            _ => null
        };

        private static string SafeGetProcessName(uint pid)
        {
            try
            {
                using var proc = Process.GetProcessById((int)pid);
                return proc.ProcessName ?? "";
            }
            catch
            {
                return "";
            }
        }
    }
}
