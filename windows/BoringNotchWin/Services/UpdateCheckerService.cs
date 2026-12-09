using System;
using System.Diagnostics;
using System.Net.Http;
using System.Reflection;
using System.Text.Json;
using System.Threading.Tasks;
using System.Windows;

namespace BoringNotchWin.Services
{
    public sealed class UpdateReleaseInfo
    {
        public string TagName { get; set; } = "";
        public string Version { get; set; } = "";
        public string Title { get; set; } = "";
        public string Notes { get; set; } = "";
        public string ReleasePageUrl { get; set; } = "https://github.com/qinai1112/LingYu/releases/latest";
        public string SetupDownloadUrl { get; set; } = "";
    }

    public sealed class UpdateCheckerService
    {
        public const string RepoUrl = "https://github.com/qinai1112/LingYu";
        public const string ReleasesPageUrl = "https://github.com/qinai1112/LingYu/releases/latest";
        private const string ReleasesApiUrl = "https://api.github.com/repos/qinai1112/LingYu/releases/latest";

        // IMPORTANT: Must be declared BEFORE Shared so .cctor initializes Http before UpdateCheckerService() runs!
        private static readonly HttpClient Http = new()
        {
            Timeout = TimeSpan.FromSeconds(12)
        };

        public static UpdateCheckerService Shared { get; } = new UpdateCheckerService();

        private bool _isChecking;

        public string CurrentVersion { get; }
        public string StatusMessage { get; private set; } = "";
        public bool HasUpdateAvailable { get; private set; }
        public UpdateReleaseInfo? LatestRelease { get; private set; }

        public event Action? StateChanged;

        private UpdateCheckerService()
        {
            var v = Assembly.GetExecutingAssembly().GetName().Version;
            CurrentVersion = v != null ? $"{v.Major}.{v.Minor}.{Math.Max(0, v.Build)}" : "4.5.0";
            Http.DefaultRequestHeaders.UserAgent.ParseAdd($"LingYu-Windows/{CurrentVersion}");
            Http.DefaultRequestHeaders.Accept.ParseAdd("application/vnd.github+json");
        }

        public void CheckOnLaunchIfNeeded()
        {
            var cfg = SettingsService.Shared.Current;
            if (!cfg.AutoCheckUpdates) return;
            long now = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
            if (now - cfg.LastUpdateCheckUnix < 24 * 3600) return;

            _ = Task.Run(async () =>
            {
                await Task.Delay(6000).ConfigureAwait(false);
                await CheckForUpdatesAsync(interactive: false).ConfigureAwait(false);
            });
        }

        public async Task CheckForUpdatesAsync(bool interactive)
        {
            if (_isChecking) return;
            _isChecking = true;
            if (interactive)
            {
                StatusMessage = "正在检查灵屿最新版本…";
                StateChanged?.Invoke();
            }

            try
            {
                using var resp = await Http.GetAsync(ReleasesApiUrl).ConfigureAwait(false);
                if (!resp.IsSuccessStatusCode)
                {
                    if (interactive)
                    {
                        StatusMessage = $"检查更新失败（HTTP {(int)resp.StatusCode}）";
                        StateChanged?.Invoke();
                        ShowMessageOnUi($"检查更新失败（HTTP {(int)resp.StatusCode}），请检查网络或代理设置后重试。", "检查更新", openPageOnYes: true);
                    }
                    return;
                }

                string json = await resp.Content.ReadAsStringAsync().ConfigureAwait(false);
                using var doc = JsonDocument.Parse(json);
                var root = doc.RootElement;
                string tag = root.TryGetProperty("tag_name", out var t) ? (t.GetString() ?? "") : "";
                if (string.IsNullOrWhiteSpace(tag)) return;

                SettingsService.Shared.Current.LastUpdateCheckUnix = DateTimeOffset.UtcNow.ToUnixTimeSeconds();
                SettingsService.Shared.SaveSilent();

                string remoteVer = NormalizeVersion(tag);
                string pageUrl = root.TryGetProperty("html_url", out var h) ? (h.GetString() ?? ReleasesPageUrl) : ReleasesPageUrl;
                string name = root.TryGetProperty("name", out var n) ? (n.GetString() ?? tag) : tag;
                string body = root.TryGetProperty("body", out var b) ? (b.GetString() ?? "") : "";
                string setupUrl = "";

                if (root.TryGetProperty("assets", out var assets) && assets.ValueKind == JsonValueKind.Array)
                {
                    foreach (var asset in assets.EnumerateArray())
                    {
                        string aname = asset.TryGetProperty("name", out var an) ? (an.GetString() ?? "") : "";
                        string dl = asset.TryGetProperty("browser_download_url", out var ad) ? (ad.GetString() ?? "") : "";
                        if (aname.EndsWith("Setup.exe", StringComparison.OrdinalIgnoreCase) && !string.IsNullOrWhiteSpace(dl))
                        {
                            setupUrl = dl;
                            break;
                        }
                    }
                }

                var info = new UpdateReleaseInfo
                {
                    TagName = tag,
                    Version = remoteVer,
                    Title = name,
                    Notes = body,
                    ReleasePageUrl = pageUrl,
                    SetupDownloadUrl = setupUrl
                };
                LatestRelease = info;

                if (IsRemoteNewer(remoteVer, CurrentVersion))
                {
                    HasUpdateAvailable = true;
                    StatusMessage = $"发现新版本 {tag}";
                    StateChanged?.Invoke();
                    PromptUpdateOnUi(info);
                }
                else
                {
                    HasUpdateAvailable = false;
                    StatusMessage = $"当前已是最新版本（v{CurrentVersion}）";
                    StateChanged?.Invoke();
                    if (interactive)
                    {
                        ShowMessageOnUi($"当前安装的灵屿 v{CurrentVersion} 已是最新版本（远端最新：{tag}）。", "已是最新版本", openPageOnYes: false);
                    }
                }
            }
            catch (Exception ex)
            {
                if (interactive)
                {
                    StatusMessage = "检查更新失败，请检查网络";
                    StateChanged?.Invoke();
                    ShowMessageOnUi($"检查更新失败：{ex.Message}\n是否打开 GitHub 发布页查看？", "检查更新失败", openPageOnYes: true);
                }
            }
            finally
            {
                _isChecking = false;
            }
        }

        public void OpenLatestDownload()
        {
            string url = !string.IsNullOrWhiteSpace(LatestRelease?.SetupDownloadUrl)
                ? LatestRelease!.SetupDownloadUrl
                : (LatestRelease?.ReleasePageUrl ?? ReleasesPageUrl);
            OpenUrl(url);
        }

        public static void OpenUrl(string url)
        {
            try
            {
                Process.Start(new ProcessStartInfo(url) { UseShellExecute = true });
            }
            catch { }
        }

        private void PromptUpdateOnUi(UpdateReleaseInfo info)
        {
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                string[] lines = info.Notes.Replace("\r\n", "\n").Split('\n');
                string summary = string.Join("\n", lines.Length > 10 ? lines[..10] : lines).Trim();
                if (string.IsNullOrWhiteSpace(summary)) summary = "包含最新功能优化与问题修复。";

                string prompt =
                    $"发现灵屿新版本 {info.TagName}（当前：v{CurrentVersion}）\n\n" +
                    $"{summary}\n\n" +
                    "点击「是」立即下载新版 Windows 安装包（Setup.exe），点击「否」稍后提醒。";

                var res = MessageBox.Show(prompt, "发现灵屿新版本", MessageBoxButton.YesNo, MessageBoxImage.Information, MessageBoxResult.Yes);
                if (res == MessageBoxResult.Yes)
                {
                    OpenLatestDownload();
                }
            });
        }

        private static void ShowMessageOnUi(string msg, string title, bool openPageOnYes)
        {
            Application.Current?.Dispatcher.BeginInvoke(() =>
            {
                if (openPageOnYes)
                {
                    var r = MessageBox.Show(msg, title, MessageBoxButton.YesNo, MessageBoxImage.Information, MessageBoxResult.No);
                    if (r == MessageBoxResult.Yes) OpenUrl(ReleasesPageUrl);
                }
                else
                {
                    MessageBox.Show(msg, title, MessageBoxButton.OK, MessageBoxImage.Information);
                }
            });
        }

        public static string NormalizeVersion(string raw)
        {
            string s = (raw ?? "").Trim();
            if (s.StartsWith("v", StringComparison.OrdinalIgnoreCase)) s = s[1..];
            int dash = s.IndexOf('-');
            if (dash > 0) s = s[..dash];
            return s;
        }

        public static bool IsRemoteNewer(string remote, string local)
        {
            string[] rp = NormalizeVersion(remote).Split('.');
            string[] lp = NormalizeVersion(local).Split('.');
            int n = Math.Max(rp.Length, lp.Length);
            for (int i = 0; i < n; i++)
            {
                int rv = i < rp.Length && int.TryParse(rp[i], out int a) ? a : 0;
                int lv = i < lp.Length && int.TryParse(lp[i], out int b) ? b : 0;
                if (rv != lv) return rv > lv;
            }
            return false;
        }
    }
}
