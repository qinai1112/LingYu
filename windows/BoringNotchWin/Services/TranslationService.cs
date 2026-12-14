using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Media;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using BoringNotchWin.Interop;
using BoringNotchWin.Models;
using Windows.Media.SpeechSynthesis;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Dual-engine Windows translation service (1:1 macOS TranslationManager):
    /// 1) Free Keyless Online Auto-Translator (Google public translate + MyMemory fallback)
    /// 2) Custom OpenAI-compatible AI API (DeepSeek / Gemini / OpenAI / Ollama)
    /// Plus non-destructive Alt+T selection capture, 20-item persistent history, and native WinRT TTS playback.
    /// </summary>
    public sealed class TranslationService : IDisposable
    {

        private static readonly HttpClient Http = new HttpClient { Timeout = TimeSpan.FromSeconds(18) };
        private static readonly CookieContainer BingCookies = new CookieContainer();
        private static readonly HttpClient BingHttp = new HttpClient(new HttpClientHandler
        {
            CookieContainer = BingCookies,
            UseCookies = true,
            AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate
        })
        {
            Timeout = TimeSpan.FromSeconds(8)
        };
        private static readonly SemaphoreSlim BingSessionLock = new(1, 1);
        private static readonly Regex BingIgRegex = new(@"IG:""([^""]+)""", RegexOptions.Compiled);
        private static readonly Regex BingIidRegex = new(@"data-iid=""([^""]+)""", RegexOptions.Compiled);
        private static readonly Regex BingParamsRegex = new(@"params_AbusePreventionHelper\s*=\s*\[(\d+),""([^""]+)""", RegexOptions.Compiled);

        public static TranslationService Shared { get; } = new TranslationService();
        private const string BrowserUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36 Edg/131.0.0.0";

        private static string? _bingIg;
        private static string? _bingIid;
        private static string? _bingKey;
        private static string? _bingToken;
        private static DateTime _bingSessionUtc = DateTime.MinValue;
        private static int _bingSeq;

        private readonly string _historyPath;
        private readonly List<TranslationHistoryItem> _history = new();
        private CancellationTokenSource? _activeCts;
        private SoundPlayer? _soundPlayer;
        private MemoryStream? _ttsStream;

        public string SourceText { get; set; } = "";
        public string TranslatedText { get; private set; } = "";
        public string? ErrorMessage { get; private set; }
        public string? StatusMessage { get; private set; }
        public bool IsTranslating { get; private set; }
        public bool IsRecognizingOcr { get; private set; }
        public bool IsSpeaking { get; private set; }
        public string ResolvedPairLabel { get; private set; } = "英→中";
        public IReadOnlyList<TranslationHistoryItem> History => _history;

        public event Action? StateChanged;

        static TranslationService()
        {
            Http.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", BrowserUserAgent);
            BingHttp.DefaultRequestHeaders.TryAddWithoutValidation("User-Agent", BrowserUserAgent);
        }

        private TranslationService()
        {
            string appData = AppPaths.LocalDataDir;
            Directory.CreateDirectory(appData);
            _historyPath = Path.Combine(appData, "translation_history.json");
            if (SettingsService.Shared.Current.SaveTranslationHistory) LoadHistory();
        }

        public void CycleDirection()
        {
            var s = SettingsService.Shared.Current;
            s.TranslationDirection = s.TranslationDirection switch
            {
                TranslationDirection.Auto => TranslationDirection.EnToZh,
                TranslationDirection.EnToZh => TranslationDirection.ZhToEn,
                _ => TranslationDirection.Auto
            };
            SettingsService.Shared.Save();
            if (!string.IsNullOrWhiteSpace(SourceText))
            {
                _ = TranslateAsync(SourceText);
            }
            else
            {
                StateChanged?.Invoke();
            }
        }

        public async Task GrabSelectionAndTranslateAsync()
        {
            // Non-destructive Ctrl+C selection capture using clipboard sequence number polling:
            // Never calls Clipboard.Clear() so images/files on the user's clipboard are preserved if nothing is selected!
            uint seqBefore = Win32Native.GetClipboardSequenceNumber();
            string? backupText = null;
            bool hadText = false;
            try
            {
                if (Clipboard.ContainsText())
                {
                    hadText = true;
                    backupText = Clipboard.GetText();
                }
            }
            catch { }

            string? grabbed = null;
            bool clipboardChanged = false;
            try
            {
                ClipboardService.Shared.SuppressNextUpdate(650);
                Win32Native.SimulateCtrlC();

                // Poll up to 220ms for target app to populate the clipboard
                for (int i = 0; i < 11; i++)
                {
                    await Task.Delay(20);
                    if (Win32Native.GetClipboardSequenceNumber() != seqBefore)
                    {
                        clipboardChanged = true;
                        break;
                    }
                }

                if (clipboardChanged && Clipboard.ContainsText())
                {
                    grabbed = Clipboard.GetText()?.Trim();
                }
            }
            catch { }
            finally
            {
                // Restore original text clipboard only if Ctrl+C actually overwrote it
                if (clipboardChanged && hadText && backupText != null)
                {
                    try
                    {
                        ClipboardService.Shared.SuppressNextUpdate(650);
                        Clipboard.SetText(backupText);
                    }
                    catch { }
                }
            }

            if (string.IsNullOrWhiteSpace(grabbed))
            {
                grabbed = backupText?.Trim();
            }

            if (string.IsNullOrWhiteSpace(grabbed))
            {
                StatusMessage = "请先选中文字或复制内容后再按快捷键";
                StateChanged?.Invoke();
                return;
            }

            StatusMessage = "已取词";
            await TranslateAsync(grabbed);
        }

        public async Task RecognizeAndTranslateImageAsync(string imagePath)
        {
            IsRecognizingOcr = true;
            ErrorMessage = null;
            StatusMessage = "正在离线识别图中文字…";
            StateChanged?.Invoke();

            var (ok, textOrErr) = await ImageToolsService.RecognizeTextOfflineAsync(imagePath);
            IsRecognizingOcr = false;

            if (!ok)
            {
                ErrorMessage = textOrErr;
                StatusMessage = null;
                StateChanged?.Invoke();
                return;
            }

            StatusMessage = "OCR 识别完成";
            await TranslateAsync(textOrErr);
        }

        public async Task TranslateAsync(string text)
        {
            string trimmed = text?.Trim() ?? "";
            SourceText = text ?? "";
            ErrorMessage = null;

            if (string.IsNullOrWhiteSpace(trimmed))
            {
                TranslatedText = "";
                IsTranslating = false;
                StateChanged?.Invoke();
                return;
            }

            _activeCts?.Cancel();
            _activeCts?.Dispose();
            var cts = new CancellationTokenSource();
            _activeCts = cts;

            bool targetIsEnglish = DecideTargetIsEnglish(trimmed);
            ResolvedPairLabel = targetIsEnglish ? "中→英" : "英→中";

            IsTranslating = true;
            StateChanged?.Invoke();

            try
            {
                var s = SettingsService.Shared.Current;
                string result;
                if (s.TranslationEngine == TranslationEngine.CustomAI)
                {
                    result = await TranslateViaCustomAiAsync(trimmed, targetIsEnglish, cts.Token);
                }
                else
                {
                    result = await TranslateViaFreeOnlineAsync(trimmed, targetIsEnglish, cts.Token);
                }

                if (cts.IsCancellationRequested) return;

                TranslatedText = result.Trim();
                ErrorMessage = null;
                StatusMessage = null;
                AddHistoryEntry(trimmed, TranslatedText, ResolvedPairLabel);
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (Exception ex)
            {
                if (cts.IsCancellationRequested) return;
                ErrorMessage = ex.Message;
            }
            finally
            {
                if (!cts.IsCancellationRequested)
                {
                    IsTranslating = false;
                    StateChanged?.Invoke();
                }
            }
        }

        private static bool DecideTargetIsEnglish(string text)
        {
            var dir = SettingsService.Shared.Current.TranslationDirection;
            if (dir == TranslationDirection.EnToZh) return false;
            if (dir == TranslationDirection.ZhToEn) return true;

            int cjk = 0, latin = 0, kanaOrHangul = 0;
            foreach (char c in text)
            {
                if ((c >= 0x3040 && c <= 0x30FF) || (c >= 0xAC00 && c <= 0xD7AF)) kanaOrHangul++;
                else if (c >= 0x4E00 && c <= 0x9FFF) cjk++;
                else if ((c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z')) latin++;
            }
            // Japanese (Hiragana/Katakana) or Korean (Hangul) should always translate into Chinese
            if (kanaOrHangul > 0) return false;
            return cjk > 0 && cjk >= latin / 3;
        }

        private static async Task<string> TranslateViaFreeOnlineAsync(string text, bool toEnglish, CancellationToken ct)
        {
            // Tier 1 (China-direct + Global Neural MT): Microsoft Bing CN Translator (zero VPN needed!)
            try
            {
                string? bingRes = await TranslateViaBingCnAsync(text, toEnglish, ct);
                if (!string.IsNullOrWhiteSpace(bingRes)) return bingRes;
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch { }

            // Tier 2 (Global fast Chrome dict endpoint): Google clients5
            string tl = toEnglish ? "en" : "zh-CN";
            try
            {
                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(4));
                string url = $"https://clients5.google.com/translate_a/t?client=dict-chrome-ex&sl=auto&tl={tl}&q={Uri.EscapeDataString(text)}";
                using var resp = await Http.GetAsync(url, tCts.Token);
                if (resp.IsSuccessStatusCode)
                {
                    string json = await resp.Content.ReadAsStringAsync(tCts.Token);
                    using var doc = JsonDocument.Parse(json);
                    if (doc.RootElement.ValueKind == JsonValueKind.Array && doc.RootElement.GetArrayLength() > 0)
                    {
                        var first = doc.RootElement[0];
                        if (first.ValueKind == JsonValueKind.String)
                        {
                            string val = first.GetString() ?? "";
                            if (!string.IsNullOrWhiteSpace(val)) return val;
                        }
                        else if (first.ValueKind == JsonValueKind.Array && first.GetArrayLength() > 0 &&
                                 first[0].ValueKind == JsonValueKind.String)
                        {
                            string val = first[0].GetString() ?? "";
                            if (!string.IsNullOrWhiteSpace(val)) return val;
                        }
                    }
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch { }

            // Tier 3: Google GTX (short 3.5s timeout so mainland China networks never hang)
            try
            {
                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(3.5));
                string url = $"https://translate.googleapis.com/translate_a/single?client=gtx&sl=auto&tl={tl}&dt=t&q={Uri.EscapeDataString(text)}";
                using var resp = await Http.GetAsync(url, tCts.Token);
                if (resp.IsSuccessStatusCode)
                {
                    string json = await resp.Content.ReadAsStringAsync(tCts.Token);
                    using var doc = JsonDocument.Parse(json);
                    if (doc.RootElement.ValueKind == JsonValueKind.Array && doc.RootElement.GetArrayLength() > 0)
                    {
                        var segments = doc.RootElement[0];
                        if (segments.ValueKind == JsonValueKind.Array)
                        {
                            var sb = new StringBuilder();
                            foreach (var seg in segments.EnumerateArray())
                            {
                                if (seg.ValueKind == JsonValueKind.Array && seg.GetArrayLength() > 0 &&
                                    seg[0].ValueKind == JsonValueKind.String)
                                {
                                    sb.Append(seg[0].GetString());
                                }
                            }
                            if (sb.Length > 0) return sb.ToString();
                        }
                    }
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch { }

            // Tier 4: MyMemory keyless universal fallback
            try
            {
                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(6));
                string pair = toEnglish ? "zh-CN|en" : "en|zh-CN";
                string clipped = text.Length > 450 ? text.Substring(0, 450) : text;
                string mmUrl = $"https://api.mymemory.translated.net/get?q={Uri.EscapeDataString(clipped)}&langpair={pair}";
                using var resp = await Http.GetAsync(mmUrl, tCts.Token);
                if (resp.IsSuccessStatusCode)
                {
                    string json = await resp.Content.ReadAsStringAsync(tCts.Token);
                    using var doc = JsonDocument.Parse(json);
                    if (doc.RootElement.TryGetProperty("responseData", out var rd) &&
                        rd.TryGetProperty("translatedText", out var tt) &&
                        tt.ValueKind == JsonValueKind.String)
                    {
                        string val = tt.GetString() ?? "";
                        if (!string.IsNullOrWhiteSpace(val) && !val.Contains("MYMEMORY WARNING", StringComparison.OrdinalIgnoreCase))
                            return val;
                    }
                }
            }
            catch (OperationCanceledException) when (ct.IsCancellationRequested) { throw; }
            catch { }

            throw new InvalidOperationException("在线翻译请求失败，请检查网络连接，或点击下方打开设置切换 DeepSeek 等自定义 AI 接口");
        }

        private static async Task<string?> TranslateViaBingCnAsync(string text, bool toEnglish, CancellationToken ct)
        {
            string toLang = toEnglish ? "en" : "zh-Hans";

            for (int attempt = 0; attempt < 2; attempt++)
            {
                await EnsureBingSessionAsync(forceRefresh: attempt > 0, ct);
                if (string.IsNullOrEmpty(_bingIg) || string.IsNullOrEmpty(_bingIid) ||
                    string.IsNullOrEmpty(_bingKey) || string.IsNullOrEmpty(_bingToken))
                {
                    continue;
                }

                int seq = Interlocked.Increment(ref _bingSeq);
                string url = $"https://cn.bing.com/ttranslatev3?isVertical=1&&IG={_bingIg}&IID={_bingIid}.{seq}";

                using var form = new FormUrlEncodedContent(new[]
                {
                    new KeyValuePair<string, string>("fromLang", "auto-detect"),
                    new KeyValuePair<string, string>("text", text),
                    new KeyValuePair<string, string>("to", toLang),
                    new KeyValuePair<string, string>("token", _bingToken),
                    new KeyValuePair<string, string>("key", _bingKey),
                    new KeyValuePair<string, string>("tryFetchingGenderDebiasedTranslations", "true")
                });

                using var req = new HttpRequestMessage(HttpMethod.Post, url) { Content = form };
                req.Headers.Referrer = new Uri("https://cn.bing.com/translator");

                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(6));

                using var resp = await BingHttp.SendAsync(req, tCts.Token);
                if (!resp.IsSuccessStatusCode)
                {
                    _bingSessionUtc = DateTime.MinValue;
                    continue;
                }

                string body = await resp.Content.ReadAsStringAsync(tCts.Token);
                if (string.IsNullOrWhiteSpace(body) || !body.TrimStart().StartsWith("["))
                {
                    _bingSessionUtc = DateTime.MinValue;
                    continue;
                }

                using var doc = JsonDocument.Parse(body);
                if (doc.RootElement.ValueKind == JsonValueKind.Array && doc.RootElement.GetArrayLength() > 0 &&
                    doc.RootElement[0].TryGetProperty("translations", out var translations) &&
                    translations.ValueKind == JsonValueKind.Array && translations.GetArrayLength() > 0 &&
                    translations[0].TryGetProperty("text", out var translatedProp) &&
                    translatedProp.ValueKind == JsonValueKind.String)
                {
                    string val = translatedProp.GetString() ?? "";
                    if (!string.IsNullOrWhiteSpace(val)) return val;
                }

                _bingSessionUtc = DateTime.MinValue;
            }

            return null;
        }

        private static async Task EnsureBingSessionAsync(bool forceRefresh, CancellationToken ct)
        {
            if (!forceRefresh && !string.IsNullOrEmpty(_bingToken) && (DateTime.UtcNow - _bingSessionUtc).TotalMinutes < 10)
            {
                return;
            }

            await BingSessionLock.WaitAsync(ct);
            try
            {
                if (!forceRefresh && !string.IsNullOrEmpty(_bingToken) && (DateTime.UtcNow - _bingSessionUtc).TotalMinutes < 10)
                {
                    return;
                }

                using var tCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
                tCts.CancelAfter(TimeSpan.FromSeconds(6));
                string html = await BingHttp.GetStringAsync("https://cn.bing.com/translator", tCts.Token);

                var igMatch = BingIgRegex.Match(html);
                var iidMatch = BingIidRegex.Match(html);
                var paramMatch = BingParamsRegex.Match(html);
                if (igMatch.Success && iidMatch.Success && paramMatch.Success)
                {
                    _bingIg = igMatch.Groups[1].Value;
                    _bingIid = iidMatch.Groups[1].Value;
                    _bingKey = paramMatch.Groups[1].Value;
                    _bingToken = paramMatch.Groups[2].Value;
                    _bingSessionUtc = DateTime.UtcNow;
                    _bingSeq = 0;
                }
            }
            finally
            {
                BingSessionLock.Release();
            }
        }

        private static async Task<string> TranslateViaCustomAiAsync(string text, bool toEnglish, CancellationToken ct)
        {
            var s = SettingsService.Shared.Current;
            string baseUrl = (s.TranslationAIBaseUrl ?? "").Trim().TrimEnd('/');
            string model = (s.TranslationAIModel ?? "").Trim();
            string apiKey = (s.TranslationAIApiKey ?? "").Trim();

            if (string.IsNullOrWhiteSpace(baseUrl) || string.IsNullOrWhiteSpace(model))
                throw new InvalidOperationException("请先在「设置 → 翻译」填写 AI 接口地址和模型名称");

            string endpoint = baseUrl.EndsWith("/chat/completions", StringComparison.OrdinalIgnoreCase)
                ? baseUrl
                : $"{baseUrl}/chat/completions";

            string sysPrompt = toEnglish
                ? "You are a concise translator. Translate the user's text naturally into fluent English. Output ONLY the translation without explanation."
                : "你是一位专业翻译官。请将用户输入自然准确地翻译为简体中文，只输出译文，不要附加解释。";

            string lowerModel = model.ToLowerInvariant();
            bool isReasoningModel =
                lowerModel.Contains("reasoner") ||
                lowerModel.Contains("deepseek-r1") ||
                lowerModel.StartsWith("o1") ||
                lowerModel.StartsWith("o3") ||
                lowerModel.StartsWith("o4");

            var bodyDict = new Dictionary<string, object>
            {
                ["model"] = model,
                ["messages"] = new[]
                {
                    new { role = "system", content = sysPrompt },
                    new { role = "user", content = text }
                }
            };
            if (!isReasoningModel)
            {
                bodyDict["temperature"] = 0.2;
            }

            string jsonPayload = JsonSerializer.Serialize(bodyDict);
            HttpResponseMessage? resp = null;
            string body = "";
            for (int attempt = 0; attempt < 2; attempt++)
            {
                using var req = new HttpRequestMessage(HttpMethod.Post, endpoint);
                if (!string.IsNullOrWhiteSpace(apiKey))
                {
                    req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", apiKey);
                }
                req.Content = new StringContent(jsonPayload, Encoding.UTF8, "application/json");

                resp?.Dispose();
                resp = await Http.SendAsync(req, ct);
                body = await resp.Content.ReadAsStringAsync(ct);
                int code = (int)resp.StatusCode;
                if (resp.IsSuccessStatusCode || (code != 429 && code < 500) || attempt == 1)
                {
                    break;
                }
                await Task.Delay(500, ct);
            }
            using (resp)
            {
                if (resp == null || !resp.IsSuccessStatusCode)
                {
                    int code = resp != null ? (int)resp.StatusCode : 0;
                    throw new InvalidOperationException($"AI 接口返回错误 ({code})");
                }
            }

            using var doc = JsonDocument.Parse(body);
            if (doc.RootElement.TryGetProperty("choices", out var choices) &&
                choices.ValueKind == JsonValueKind.Array && choices.GetArrayLength() > 0 &&
                choices[0].TryGetProperty("message", out var msg) &&
                msg.TryGetProperty("content", out var content) &&
                content.ValueKind == JsonValueKind.String)
            {
                string raw = content.GetString() ?? "";
                raw = Regex.Replace(raw, @"<think>[\s\S]*?</think>", "", RegexOptions.IgnoreCase);
                return raw.Trim();
            }
            throw new InvalidOperationException("AI 接口返回格式无法解析");
        }

        public async Task<(bool Ok, string Message)> TestCustomAiConnectionAsync()
        {
            try
            {
                using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(12));
                string reply = await TranslateViaCustomAiAsync("Hello world", toEnglish: false, cts.Token);
                return (true, $"连接成功：{reply}");
            }
            catch (Exception ex)
            {
                return (false, ex.Message);
            }
        }

        public async Task ToggleSpeakAsync()
        {
            if (IsSpeaking)
            {
                StopSpeaking();
                return;
            }
            if (string.IsNullOrWhiteSpace(TranslatedText)) return;

            try
            {
                IsSpeaking = true;
                StateChanged?.Invoke();

                using var synth = new SpeechSynthesizer();
                using var speechStream = await synth.SynthesizeTextToStreamAsync(TranslatedText);
                using var readStream = speechStream.AsStreamForRead();
                var ms = new MemoryStream();
                await readStream.CopyToAsync(ms);
                ms.Position = 0;

                StopSpeaking();
                _ttsStream = ms;
                _soundPlayer = new SoundPlayer(ms);
                IsSpeaking = true;
                StateChanged?.Invoke();

                await Task.Run(() =>
                {
                    try { _soundPlayer.PlaySync(); } catch { }
                });
            }
            catch { }
            finally
            {
                StopSpeaking();
            }
        }

        public void StopSpeaking()
        {
            try { _soundPlayer?.Stop(); } catch { }
            try { _soundPlayer?.Dispose(); } catch { }
            _soundPlayer = null;
            try { _ttsStream?.Dispose(); } catch { }
            _ttsStream = null;
            if (IsSpeaking)
            {
                IsSpeaking = false;
                StateChanged?.Invoke();
            }
        }

        public void ApplyHistoryItem(TranslationHistoryItem entry)
        {
            SourceText = entry.SourceText;
            TranslatedText = entry.TranslatedText;
            ResolvedPairLabel = entry.PairLabel;
            ErrorMessage = null;
            StatusMessage = null;
            StateChanged?.Invoke();
        }

        public void DeleteHistoryItem(string id)
        {
            if (_history.RemoveAll(h => h.Id == id) > 0)
            {
                SaveHistory();
                StateChanged?.Invoke();
            }
        }

        public void ClearHistory()
        {
            _history.Clear();
            SaveHistory();
            StateChanged?.Invoke();
        }

        public void ClearAll()
        {
            _activeCts?.Cancel();
            StopSpeaking();
            SourceText = "";
            TranslatedText = "";
            ErrorMessage = null;
            StatusMessage = null;
            IsTranslating = false;
            StateChanged?.Invoke();
        }

        private void AddHistoryEntry(string src, string dst, string pair)
        {
            if (!SettingsService.Shared.Current.SaveTranslationHistory) return;
            _history.RemoveAll(h => string.Equals(h.SourceText, src, StringComparison.Ordinal));
            _history.Insert(0, new TranslationHistoryItem
            {
                SourceText = src,
                TranslatedText = dst,
                PairLabel = pair,
                Timestamp = DateTime.Now
            });
            while (_history.Count > 20)
            {
                _history.RemoveAt(_history.Count - 1);
            }
            SaveHistory();
        }

        private void LoadHistory()
        {
            try
            {
                if (!File.Exists(_historyPath)) return;
                var loaded = JsonSerializer.Deserialize<List<TranslationHistoryItem>>(File.ReadAllText(_historyPath));
                if (loaded != null)
                {
                    _history.Clear();
                    _history.AddRange(loaded.Take(20));
                }
            }
            catch { }
        }

        private void SaveHistory()
        {
            try
            {
                File.WriteAllText(_historyPath, JsonSerializer.Serialize(_history));
            }
            catch { }
        }

        public void Dispose()
        {
            _activeCts?.Cancel();
            StopSpeaking();
        }
    }
}
