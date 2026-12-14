using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;

namespace BoringNotchWin.Services
{
    /// <summary>
    /// Installs/uninstalls the privacy-preserving `lyrun` PowerShell wrapper function into the user's
    /// PowerShell profile(s) (both Windows PowerShell 5.1 and PowerShell 7 if present).
    /// Strictly reports ONLY custom task name (or command executable basename), start/end timestamps,
    /// heartbeat renewal, exit code, and terminal process focus name — NEVER command arguments or output.
    /// </summary>
    public static class LongTaskWrapperService
    {
        private const string StartMarker = "# >>> LingYu Long-Task Wrapper >>>";
        private const string EndMarker = "# <<< LingYu Long-Task Wrapper <<<";

        private static List<string> GetProfilePaths()
        {
            string docs = Environment.GetFolderPath(Environment.SpecialFolder.MyDocuments);
            var paths = new List<string>
            {
                Path.Combine(docs, "WindowsPowerShell", "Microsoft.PowerShell_profile.ps1"),
                Path.Combine(docs, "PowerShell", "Microsoft.PowerShell_profile.ps1")
            };
            return paths;
        }

        public static bool IsInstalled()
        {
            foreach (string path in GetProfilePaths())
            {
                try
                {
                    if (!File.Exists(path)) continue;
                    string txt = File.ReadAllText(path, Encoding.UTF8);
                    if (txt.Contains(StartMarker, StringComparison.Ordinal) &&
                        txt.Contains(EndMarker, StringComparison.Ordinal))
                    {
                        return true;
                    }
                }
                catch { }
            }
            return false;
        }

        public static string SampleUsageCommand => "lyrun \"打包项目\" dotnet build";

        public static string BuildWrapperBlock()
        {
            return StartMarker + "\r\n" +
@"# 灵屿长任务完成提醒包装命令（隐私安全：仅上报自定义名称、起止与退出码，绝不采集命令参数或输出）
function lyrun {
    param(
        [Parameter(ValueFromRemainingArguments=$true)]
        [string[]]$RawArgs
    )
    if (-not $RawArgs -or $RawArgs.Count -eq 0) {
        Write-Host '用法: lyrun [""任务名称""] <命令...>  (选项: -f 强制短任务也提醒 | --no-sound)' -ForegroundColor Yellow
        return
    }
    $taskName = ''
    $force = $false
    $playSound = $true
    $idx = 0
    while ($idx -lt $RawArgs.Count) {
        $a = $RawArgs[$idx]
        if ($a -eq '-n' -or $a -eq '--name') {
            if ($idx + 1 -lt $RawArgs.Count) { $taskName = $RawArgs[$idx + 1]; $idx += 2; continue }
        } elseif ($a -eq '-f' -or $a -eq '--force') {
            $force = $true; $idx += 1; continue
        } elseif ($a -eq '--no-sound') {
            $playSound = $false; $idx += 1; continue
        } elseif ($a -eq '--') {
            $idx += 1; break
        }
        break
    }
    $cmdSlice = @()
    if ($idx -lt $RawArgs.Count) { $cmdSlice = $RawArgs[$idx..($RawArgs.Count - 1)] }
    if ($cmdSlice.Count -eq 0) { return }

    if ([string]::IsNullOrWhiteSpace($taskName) -and $cmdSlice.Count -ge 2) {
        if (-not (Get-Command $cmdSlice[0] -ErrorAction SilentlyContinue)) {
            $taskName = $cmdSlice[0]
            $cmdSlice = $cmdSlice[1..($cmdSlice.Count - 1)]
        }
    }
    $exe = $cmdSlice[0]
    $exeArgs = if ($cmdSlice.Count -gt 1) { $cmdSlice[1..($cmdSlice.Count - 1)] } else { @() }
    if ([string]::IsNullOrWhiteSpace($taskName)) {
        $taskName = [System.IO.Path]::GetFileNameWithoutExtension($exe)
    }

    $cfgPath = Join-Path $HOME '.lingyu\api.json'
    if (-not (Test-Path $cfgPath)) {
        & $exe @exeArgs
        return
    }
    try {
        $cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
        $port = $cfg.port
        $tok = $cfg.token
        if (-not $port -or -not $tok) { & $exe @exeArgs; return }
    } catch {
        & $exe @exeArgs
        return
    }

    $id = ""longtask.$PID.$([System.Guid]::NewGuid().ToString('N').Substring(0,6))""
    $startEpoch = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds()
    $baseUrl = ""http://127.0.0.1:$port""
    $headers = @{ Authorization = ""Bearer $tok"" }
    $termApp = if ($env:WT_SESSION) { 'WindowsTerminal' } else { (Get-Process -Id $PID -ErrorAction SilentlyContinue).ProcessName }
    if ([string]::IsNullOrWhiteSpace($termApp)) { $termApp = 'WindowsTerminal' }
    $actions = @(@{ label = '切回终端'; type = 'focus_app'; appIdentifier = $termApp })

    try {
        $initBody = (@{
            id = $id; title = $taskName; compactText = '运行中'; status = 'running';
            priority = 66; icon = 'terminal'; accentHex = '#38BDF8';
            startedAt = $startEpoch; ttlSeconds = 90; actions = $actions
        } | ConvertTo-Json -Depth 4 -Compress)
        Invoke-RestMethod -Uri ""$baseUrl/v1/activities"" -Method Post -Headers $headers -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($initBody)) -TimeoutSec 1 -ErrorAction SilentlyContinue | Out-Null
    } catch {}

    # Lightweight background heartbeat renewer (renews TTL every 30s without exposing any args)
    $hbCts = [System.Threading.CancellationTokenSource]::new()
    $hbTask = [System.Threading.Tasks.Task]::Run([Action]{
        $hc = [System.Net.Http.HttpClient]::new()
        $hc.Timeout = [TimeSpan]::FromSeconds(1)
        try {
            while (-not $hbCts.Token.IsCancellationRequested) {
                $hbCts.Token.WaitHandle.WaitOne(30000) | Out-Null
                if ($hbCts.Token.IsCancellationRequested) { break }
                try {
                    $req = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, ""$baseUrl/v1/activities/$id/renew"")
                    $req.Headers.Add('Authorization', ""Bearer $tok"")
                    $req.Content = [System.Net.Http.StringContent]::new('{""ttlSeconds"":90}', [System.Text.Encoding]::UTF8, 'application/json')
                    $hc.SendAsync($req).GetAwaiter().GetResult() | Out-Null
                } catch {}
            }
        } finally { $hc.Dispose() }
    })

    $exitCode = 0
    try {
        $global:LASTEXITCODE = 0
        & $exe @exeArgs
        if ($null -ne $global:LASTEXITCODE) { $exitCode = [int]$global:LASTEXITCODE }
        elseif (-not $?) { $exitCode = 1 }
    } catch {
        $exitCode = 1
        Write-Error $_
    } finally {
        try { $hbCts.Cancel() } catch {}
        try { $hbTask.Wait(400) | Out-Null } catch {}
        $hbCts.Dispose()

        $dur = [Math]::Max(0, [int]([DateTimeOffset]::UtcNow.ToUnixTimeSeconds() - $startEpoch))
        $fmt = ""{0:D2}:{1:D2}"" -f [int]($dur / 60), ($dur % 60)
        try {
            if ($exitCode -eq 0 -and $dur -lt 3 -and -not $force) {
                Invoke-RestMethod -Uri ""$baseUrl/v1/activities/$id"" -Method Delete -Headers $headers -TimeoutSec 1 -ErrorAction SilentlyContinue | Out-Null
            } else {
                $ok = ($exitCode -eq 0)
                $endBody = (@{
                    id = $id
                    title = if ($ok) { ""✓ $taskName"" } else { ""✕ $taskName (退出码 $exitCode)"" }
                    compactText = $fmt
                    status = if ($ok) { 'success' } else { 'error' }
                    priority = if ($ok) { 84 } else { 90 }
                    icon = if ($ok) { 'check' } else { 'warning' }
                    accentHex = if ($ok) { '#22C55E' } else { '#EF4444' }
                    ttlSeconds = if ($ok) { 15 } else { 25 }
                    playSound = $playSound
                    actions = $actions
                } | ConvertTo-Json -Depth 4 -Compress)
                Invoke-RestMethod -Uri ""$baseUrl/v1/activities"" -Method Post -Headers $headers -ContentType 'application/json; charset=utf-8' -Body ([System.Text.Encoding]::UTF8.GetBytes($endBody)) -TimeoutSec 1 -ErrorAction SilentlyContinue | Out-Null
            }
        } catch {}
    }
    $global:LASTEXITCODE = $exitCode
}
Set-Alias -Name lingyu-run -Value lyrun -Force
" + EndMarker;
        }

        public static string Install() => UpdateProfiles(true);
        public static string Uninstall() => UpdateProfiles(false);

        private static string UpdateProfiles(bool install)
        {
            var results = new List<string>();
            foreach (string path in GetProfilePaths())
            {
                try
                {
                    UpdateProfile(path, install);
                    results.Add($"{path}：{(install ? "已安装，新开终端生效" : "已移除或未安装")}");
                }
                catch (Exception ex) { results.Add($"{path}：失败，{ex.Message}"); }
            }
            return string.Join(Environment.NewLine, results);
        }

        internal static void UpdateProfile(string path, bool install)
        {
            const string insertedNewline = "# LingYu: inserted newline";
            byte[]? raw = null;
            try { raw = File.ReadAllBytes(path); }
            catch (FileNotFoundException) { }
            catch (DirectoryNotFoundException) { }
            if (raw == null && !install) return;
            if (raw != null && (File.GetAttributes(path) & (FileAttributes.ReadOnly | FileAttributes.ReparsePoint)) != 0)
                throw new IOException("不修改只读文件或链接");

            Encoding encoding = new UTF8Encoding(raw == null, true);
            var bytes = raw ?? Array.Empty<byte>();
            int offset = 0;
            foreach (var candidate in new Encoding[] { new UTF32Encoding(false,true,true), new UTF32Encoding(true,true,true),
                         new UnicodeEncoding(false,true,true), new UnicodeEncoding(true,true,true), new UTF8Encoding(true,true) })
            {
                if (!bytes.AsSpan().StartsWith(candidate.GetPreamble())) continue;
                encoding = candidate;
                offset = candidate.GetPreamble().Length;
                break;
            }
            string text = encoding.GetString(bytes, offset, bytes.Length - offset);
            if (text.Contains('\0')) throw new IOException("无法确定原文件编码");
            string nl = text.Contains('\n') && !text.Contains("\r\n") ? "\n" : "\r\n";
            int start = text.IndexOf(StartMarker, StringComparison.Ordinal);
            int end = text.IndexOf(EndMarker, StringComparison.Ordinal);
            if (start >= 0 || end >= 0)
            {
                if (start < 0 || end < start || start != text.LastIndexOf(StartMarker, StringComparison.Ordinal)
                    || end != text.LastIndexOf(EndMarker, StringComparison.Ordinal))
                    throw new IOException("已有配置标记不完整");
                if (text[start..end].Contains(insertedNewline) && start > 0 && text[start - 1] == '\n')
                {
                    start--;
                    if (start > 0 && text[start - 1] == '\r') start--;
                }
                end += EndMarker.Length;
                if (end < text.Length && text[end] == '\r') end++;
                if (end < text.Length && text[end] == '\n') end++;
                text = text.Remove(start, end - start);
            }
            if (install)
            {
                string block = BuildWrapperBlock().ReplaceLineEndings(nl);
                if (text.Length > 0 && !text.EndsWith('\n'))
                {
                    text += nl;
                    block = block.Replace(StartMarker, StartMarker + nl + insertedNewline);
                }
                text += block + nl;
            }
            byte[] updated = encoding.GetPreamble().Concat(encoding.GetBytes(text)).ToArray();
            if (updated.SequenceEqual(bytes)) return;
            Directory.CreateDirectory(Path.GetDirectoryName(path)!);
            string temp = path + $".{Guid.NewGuid():N}.tmp";
            try
            {
                File.WriteAllBytes(temp, updated);
                if (raw == null) File.Move(temp, path);
                else
                {
                    if (!File.ReadAllBytes(path).SequenceEqual(raw)) throw new IOException("配置已变化，请重试");
                    File.Replace(temp, path, path + $".lingyu-{Guid.NewGuid():N}.bak");
                }
            }
            finally { if (File.Exists(temp)) File.Delete(temp); }
        }
    }
}
