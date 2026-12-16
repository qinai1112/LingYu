using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Threading;
using System.Threading.Tasks;
using BoringNotchWin.Models;

namespace BoringNotchWin.Services
{
    public sealed class CodingAgentMonitorService : IDisposable
    {
        public int PollSeconds {get;private set;}=8;
        public long PollCount {get;private set;}
        public double LastPollMs {get;private set;}
        private int nextPoll;

        // Singleton Shared MUST be declared after all static readonly fields.
        public static readonly CodingAgentMonitorService Shared = new();

        private sealed class TrackedTurn
        {
            public string SessionKey { get; set; } = "";
            public DateTimeOffset StartedAt { get; set; }
            public DateTimeOffset LastSeenAt { get; set; }
        }

        private readonly object _lock = new();
        private readonly Dictionary<string, TrackedTurn> _activeTurnsById = new(StringComparer.Ordinal);
        private readonly HashSet<string> _managedIds = new(StringComparer.Ordinal);
        private CancellationTokenSource? _cts;
        private bool _isSuspended;

        public bool ClaudeHooksInstalled => CheckClaudeHooksInstalled();
        public string LastHookMessage { get; private set; } = "";

        public event Action? StateChanged;

        private CodingAgentMonitorService() { }

        public void StartIfEnabled()
        {
            if (!SettingsService.Shared.Current.CodingAgentMonitorEnabled)
            {
                Stop();
                return;
            }
            if (_isSuspended) return;

            lock (_lock)
            {
                if (_cts != null) return;
                _cts = new CancellationTokenSource();
                var token = _cts.Token;
                _ = Task.Run(() => PollLoopAsync(token), token);
            }
        }

        public void Stop()
        {
            List<string> toRemove;
            lock (_lock)
            {
                try { _cts?.Cancel(); } catch { }
                try { _cts?.Dispose(); } catch { }
                _cts = null;
                toRemove = _managedIds.ToList();
                _managedIds.Clear();
                _activeTurnsById.Clear();
            }
            foreach (string id in toRemove)
            {
                LiveActivityHub.Shared.RemoveExternal(id);
            }
            StateChanged?.Invoke();
        }

        public void SetSuspended(bool suspended)
        {
            _isSuspended = suspended;
            if (suspended)
            {
                lock (_lock)
                {
                    try { _cts?.Cancel(); } catch { }
                    try { _cts?.Dispose(); } catch { }
                    _cts = null;
                }
            }
            else if (SettingsService.Shared.Current.CodingAgentMonitorEnabled)
            {
                StartIfEnabled();
            }
        }

        public void Dispose() => Stop();

        public bool CheckClaudeHooksInstalled()
        {
            try
            {
                string path = Path.Combine(
                    Environment.GetFolderPath(Environment.SpecialFolder.UserProfile),
                    ".claude",
                    "settings.json");
                if (!File.Exists(path)) return false;
                string text = File.ReadAllText(path, Encoding.UTF8);
                return text.Contains("claude-hook.ps1", StringComparison.OrdinalIgnoreCase);
            }
            catch
            {
                return false;
            }
        }

        public string InstallClaudeHooks(bool includePermissionHook)
        {
            try
            {
                string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                string lingyuDir = Path.Combine(home, ".lingyu");
                string claudeDir = Path.Combine(home, ".claude");
                Directory.CreateDirectory(lingyuDir);
                Directory.CreateDirectory(claudeDir);

                string scriptPath = Path.Combine(lingyuDir, "claude-hook.ps1");
                string scriptBody = @"param([string]$EventName = 'PreToolUse')
$ErrorActionPreference = 'SilentlyContinue'
$cfgPath = Join-Path $env:USERPROFILE '.lingyu\api.json'
if (-not (Test-Path $cfgPath)) { exit 0 }
$cfg = Get-Content $cfgPath -Raw | ConvertFrom-Json
$rawIn = [Console]::In.ReadToEnd()
$data = $null
if ($rawIn -and $rawIn.Trim().Length -gt 0) { $data = $rawIn | ConvertFrom-Json }
$tool = if ($data.tool_name) { [string]$data.tool_name } elseif ($data.tool) { [string]$data.tool } else { '' }
$sid = if ($data.session_id) { ([string]$data.session_id).Substring(0, [Math]::Min(64, ([string]$data.session_id).Length)) } else { 'default' }
$actId = ""agent.claude.$sid""
$hdrs = @{ Authorization = ""Bearer $($cfg.token)"" }
if ($EventName -eq 'PermissionRequest') {
    $body = @{ id = ""approval.claude.$sid""; title = ""Claude 待确认：$(if ($tool) { $tool } else { '执行操作' })""; compactText = '待审批'; timeoutSeconds = 55 } | ConvertTo-Json -Compress
    $res = Invoke-RestMethod -Method Post -Uri ""http://127.0.0.1:$($cfg.port)/v1/approvals"" -Headers $hdrs -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 58
    if ($res.decision -eq 'allow' -or $res.decision -eq 'deny') {
        @{ hookSpecificOutput = @{ hookEventName = 'PermissionRequest'; decision = @{ behavior = $res.decision } } } | ConvertTo-Json -Depth 4 -Compress
    }
} elseif ($EventName -eq 'Stop') {
    $msg = if ($data.last_assistant_message) { [string]$data.last_assistant_message } elseif ($data.message) { [string]$data.message } else { '本轮任务已完成' }
    $msg = ($msg -replace '\r?\n',' ').Trim()
    if ($msg.Length -gt 18) { $msg = $msg.Substring(0, 18) }
    $body = @{ id = $actId; source = 'ai_agent'; priority = 64; status = 'success'; title = ""Claude 完成 · $msg""; compactText = '✓'; icon = 'claude'; accentHex = '#22C55E'; ttlSeconds = 6; dismissible = $true } | ConvertTo-Json -Compress
    Invoke-RestMethod -Method Post -Uri ""http://127.0.0.1:$($cfg.port)/v1/activities"" -Headers $hdrs -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 3 | Out-Null
} elseif ($EventName -eq 'Notification') {
    $msg = if ($data.message) { [string]$data.message } else { '需要你的注意' }
    $msg = ($msg -replace '\r?\n',' ').Trim()
    if ($msg.Length -gt 24) { $msg = $msg.Substring(0, 24) }
    $body = @{ id = $actId; source = 'ai_agent'; priority = 96; status = 'waiting'; title = ""Claude · $msg""; compactText = '待确认'; icon = 'claude'; accentHex = '#F59E0B'; ttlSeconds = 45; dismissible = $true } | ConvertTo-Json -Compress
    Invoke-RestMethod -Method Post -Uri ""http://127.0.0.1:$($cfg.port)/v1/activities"" -Headers $hdrs -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 3 | Out-Null
} else {
    $label = if ($tool) { ""使用 $tool"" } else { '处理任务中' }
    $shortTool = if ($tool.Length -gt 10) { $tool.Substring(0, 10) } else { $tool }
    $running = @{ id = $actId; source = 'ai_agent'; priority = 60; status = 'running'; isIndeterminate = $true; title = ""Claude · $label""; compactText = $(if ($shortTool) { $shortTool } else { '运行中' }); icon = 'claude'; accentHex = '#A855F7'; ttlSeconds = 90; dismissible = $true }
    if ($EventName -eq 'UserPromptSubmit') { $running.startedAt = [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
    $body = $running | ConvertTo-Json -Compress
    Invoke-RestMethod -Method Post -Uri ""http://127.0.0.1:$($cfg.port)/v1/activities"" -Headers $hdrs -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec 3 | Out-Null
}
";

                string settingsPath = Path.Combine(claudeDir, "settings.json");
                JsonObject root = File.Exists(settingsPath)
                    ? (JsonNode.Parse(File.ReadAllText(settingsPath, Encoding.UTF8)) as JsonObject ?? throw new InvalidDataException("Claude 配置无法解析，已保留原文件"))
                    : new JsonObject();

                if (root["hooks"] != null && root["hooks"] is not JsonObject)
                    throw new InvalidDataException("Claude Hooks 配置格式异常，已保留原文件");
                var hooks = root["hooks"] as JsonObject ?? new JsonObject();
                root["hooks"] = hooks;

                string[] allEvents = { "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "PermissionRequest" };
                foreach (string ev in allEvents)
                {
                    if (hooks[ev] != null && hooks[ev] is not JsonArray)
                        throw new InvalidDataException($"Claude {ev} 配置格式异常，已保留原文件");
                    if (hooks[ev] is JsonArray existing)
                    {
                        var kept = new JsonArray();
                        foreach (var node in existing)
                        {
                            if (node != null && !node.ToJsonString().Contains("claude-hook.ps1", StringComparison.OrdinalIgnoreCase))
                            {
                                kept.Add(node.DeepClone());
                            }
                        }
                        hooks[ev] = kept;
                    }
                }

                string[] targetEvents = includePermissionHook
                    ? allEvents
                    : new[] { "UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop" };

                foreach (string ev in targetEvents)
                {
                    var arr = hooks[ev] as JsonArray ?? new JsonArray();
                    arr.Add(new JsonObject
                    {
                        ["matcher"] = "",
                        ["hooks"] = new JsonArray
                        {
                            new JsonObject
                            {
                                ["type"] = "command",
                                ["command"] = $"powershell.exe -NoProfile -ExecutionPolicy Bypass -File \"{scriptPath}\" {ev}"
                            }
                        }
                    });
                    hooks[ev] = arr;
                }

                string temp = settingsPath + $".{Guid.NewGuid():N}.tmp";
                try
                {
                    File.WriteAllText(temp, root.ToJsonString(new JsonSerializerOptions { WriteIndented = true }), new UTF8Encoding(false));
                    File.WriteAllText(scriptPath, scriptBody, new UTF8Encoding(true));
                    File.Move(temp, settingsPath, true);
                }
                finally { if (File.Exists(temp)) File.Delete(temp); }
                LastHookMessage = includePermissionHook
                    ? "已安装 Claude Code Hooks（含胶囊内允许/拒绝审批）"
                    : "已安装 Claude Code Hooks（实时状态提示）";
            }
            catch (Exception ex)
            {
                LastHookMessage = $"安装失败：{ex.Message}";
            }

            StateChanged?.Invoke();
            return LastHookMessage;
        }

        public string UninstallClaudeHooks()
        {
            try
            {
                string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
                string scriptPath = Path.Combine(home, ".lingyu", "claude-hook.ps1");
                if (File.Exists(scriptPath)) File.Delete(scriptPath);

                string settingsPath = Path.Combine(home, ".claude", "settings.json");
                if (File.Exists(settingsPath) &&
                    JsonNode.Parse(File.ReadAllText(settingsPath, Encoding.UTF8)) is JsonObject root &&
                    root["hooks"] is JsonObject hooks)
                {
                    foreach (var key in hooks.Select(kv => kv.Key).ToList())
                    {
                        if (hooks[key] is JsonArray arr)
                        {
                            var kept = new JsonArray();
                            foreach (var node in arr)
                            {
                                if (node != null && !node.ToJsonString().Contains("claude-hook.ps1", StringComparison.OrdinalIgnoreCase))
                                    kept.Add(node.DeepClone());
                            }
                            if (kept.Count == 0) hooks.Remove(key);
                            else hooks[key] = kept;
                        }
                    }
                    if (hooks.Count == 0) root.Remove("hooks");
                    File.WriteAllText(settingsPath, root.ToJsonString(new JsonSerializerOptions { WriteIndented = true }), new UTF8Encoding(false));
                }
                LastHookMessage = "已卸载灵屿 Claude Code Hooks";
            }
            catch (Exception ex)
            {
                LastHookMessage = $"卸载失败：{ex.Message}";
            }

            StateChanged?.Invoke();
            return LastHookMessage;
        }

        private async Task PollLoopAsync(CancellationToken ct)
        {
            string home = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
            using var ag = new SessionIndex(Path.Combine(home, ".gemini", "antigravity", "brain"), "transcript.jsonl");
            using var codex = new SessionIndex(Path.Combine(home, ".codex", "sessions"), "*.jsonl");
            while (!ct.IsCancellationRequested && SettingsService.Shared.Current.CodingAgentMonitorEnabled && !_isSuspended)
            {
                nextPoll=8;
                long begin=System.Diagnostics.Stopwatch.GetTimestamp();
                try { PollOnce(ag, codex, ct); } catch { }
                PollSeconds=nextPoll;
                LastPollMs=System.Diagnostics.Stopwatch.GetElapsedTime(begin).TotalMilliseconds;
                PollCount++;
                try { await Task.Delay(TimeSpan.FromSeconds(PollSeconds), ct).ConfigureAwait(false); }
                catch (OperationCanceledException) { break; }
            }
        }

        private void PollOnce(SessionIndex ag, SessionIndex codex, CancellationToken cancellationToken)
        {
            var now = DateTimeOffset.UtcNow;
            var currentIds = new HashSet<string>(StringComparer.Ordinal);

            // 1. Antigravity tail check (anchor overall task start from latest USER_INPUT)
            var agFile = ag.Newest();
            cancellationToken.ThrowIfCancellationRequested();
            if (agFile != null)
            {
                double age = (now - agFile.LastWriteTimeUtc).TotalSeconds;
                if (age <= 90)
                {
                    var lines = ReadTailLines(agFile.FullName, 131_072);
                    string status = "running";
                    string action = "思考处理中";
                    string summary = "";
                    DateTimeOffset? turnStartedAt = null;
                    string? lastToolAction = null;
                    DateTimeOffset? explicitFallback = null;

                    for (int i = lines.Count - 1; i >= 0; i--)
                    {
                        try
                        {
                            using var doc = JsonDocument.Parse(lines[i]);
                            var r = doc.RootElement;
                            string t = r.TryGetProperty("type", out var tp) ? (tp.GetString() ?? "") : "";
                            string src = r.TryGetProperty("source", out var sp) ? (sp.GetString() ?? "") : "";
                            if (lastToolAction == null &&
                                r.TryGetProperty("tool_calls", out var tcArr) &&
                                tcArr.ValueKind == JsonValueKind.Array &&
                                tcArr.GetArrayLength() > 0)
                            {
                                var first = tcArr[0];
                                if (first.TryGetProperty("name", out var fn) && fn.ValueKind == JsonValueKind.String)
                                    lastToolAction = MapToolAction(fn.GetString() ?? "");
                            }
                            if (t.Length == 0 && src == "USER_EXPLICIT" && !explicitFallback.HasValue &&
                                r.TryGetProperty("created_at", out var stamp) && DateTimeOffset.TryParse(stamp.GetString(), out var fallback))
                                explicitFallback = fallback.ToUniversalTime();
                            if (t == "USER_INPUT")
                            {
                                if (r.TryGetProperty("created_at", out var ca) &&
                                    ca.ValueKind == JsonValueKind.String &&
                                    DateTimeOffset.TryParse(ca.GetString(), out var parsed))
                                {
                                    turnStartedAt = parsed.ToUniversalTime();
                                }
                                break;
                            }
                        }
                        catch { }
                    }

                    turnStartedAt ??= explicitFallback;
                    if (lines.Count > 0)
                    {
                        try
                        {
                            using var doc = JsonDocument.Parse(lines[^1]);
                            var r = doc.RootElement;
                            string typeStr = r.TryGetProperty("type", out var tp) ? (tp.GetString() ?? "") : "";
                            string stStr = r.TryGetProperty("status", out var st) ? (st.GetString() ?? "") : "";
                            bool hasTools = r.TryGetProperty("tool_calls", out var tc) && tc.ValueKind == JsonValueKind.Array && tc.GetArrayLength() > 0;
                            string content = r.TryGetProperty("content", out var ct) && ct.ValueKind == JsonValueKind.String ? (ct.GetString() ?? "").Trim() : "";

                            if (hasTools)
                            {
                                status = "running";
                                action = lastToolAction ?? "调用工具中";
                            }
                            else if (typeStr == "PLANNER_RESPONSE" && !stStr.Equals("RUNNING", StringComparison.OrdinalIgnoreCase) && !string.IsNullOrEmpty(content) && age >= 4)
                            {
                                status = "success";
                                action = "已完成回复";
                                string cleaned = content.Replace('\r', ' ').Replace('\n', ' ');
                                summary = cleaned.Length > 18 ? cleaned[..18] : cleaned;
                            }
                            else if (stStr.Equals("RUNNING", StringComparison.OrdinalIgnoreCase) || age <= 28)
                            {
                                status = "running";
                                action = lastToolAction ?? MapToolAction(typeStr);
                            }
                            else
                            {
                                status = "idle";
                            }
                        }
                        catch { }
                    }

                    string sessionKey = agFile.Directory?.Parent?.Parent?.Name ?? agFile.FullName;
                    if (status=="idle" && age>28 && turnStartedAt.HasValue)status="running";
                    if (status == "running" || (status == "success" && age <= 12))
                    {
                        cancellationToken.ThrowIfCancellationRequested();
                        PublishAgentSession("agent.antigravity", "antigravity", "Antigravity", status, action, summary, "#38BDF8", "Antigravity", sessionKey, turnStartedAt, now, agFile.LastWriteTimeUtc);
                        currentIds.Add("agent.antigravity");
                    }
                }
            }

            // 2. Codex CLI tail check (anchor overall task_started; NEVER treat item_completed/agent_message as task end!)
            var cxFile = codex.Newest();
            cancellationToken.ThrowIfCancellationRequested();
            if (cxFile != null)
            {
                double age = (now - cxFile.LastWriteTimeUtc).TotalSeconds;
                if (age <= 90)
                {
                    var lines = ReadTailLines(cxFile.FullName, 131_072);
                    string status = "running";
                    string action = "执行任务中";
                    string summary = "";
                    DateTimeOffset? turnStartedAt = null;
                    string? latestActionHint = null;

                    for (int i = lines.Count - 1; i >= 0; i--)
                    {
                        try
                        {
                            using var doc = JsonDocument.Parse(lines[i]);
                            var r = doc.RootElement;
                            string topType = (r.TryGetProperty("type", out var tp) ? (tp.GetString() ?? "") : "").ToLowerInvariant();
                            string pType = topType;
                            string fnName = "";
                            if (r.TryGetProperty("payload", out var pl) && pl.ValueKind == JsonValueKind.Object)
                            {
                                if (pl.TryGetProperty("type", out var ptp)) pType = (ptp.GetString() ?? topType).ToLowerInvariant();
                                if (pl.TryGetProperty("name", out var nm) && nm.ValueKind == JsonValueKind.String) fnName = nm.GetString() ?? "";
                            }

                            if (latestActionHint == null)
                            {
                                if (!string.IsNullOrEmpty(fnName))
                                    latestActionHint = MapToolAction(fnName);
                                else if (pType.Contains("exec") || pType.Contains("shell") || pType.Contains("command") || pType.Contains("patch") || pType.Contains("edit"))
                                    latestActionHint = MapToolAction(pType);
                            }

                            if (pType == "task_started" || pType == "user_message" || topType == "turn_context")
                            {
                                if (r.TryGetProperty("timestamp", out var tsEl) &&
                                    tsEl.ValueKind == JsonValueKind.String &&
                                    DateTimeOffset.TryParse(tsEl.GetString(), out var parsed))
                                {
                                    turnStartedAt = parsed.ToUniversalTime();
                                }
                                if (pType == "task_started" || pType == "user_message") break;
                            }
                        }
                        catch { }
                    }

                    if (lines.Count > 0)
                    {
                        try
                        {
                            using var doc = JsonDocument.Parse(lines[^1]);
                            var r = doc.RootElement;
                            string pType = r.TryGetProperty("type", out var tp) ? (tp.GetString() ?? "") : "";
                            string msg = "";
                            if (r.TryGetProperty("payload", out var pl) && pl.ValueKind == JsonValueKind.Object)
                            {
                                if (pl.TryGetProperty("type", out var ptp)) pType = ptp.GetString() ?? pType;
                                if (pl.TryGetProperty("last_agent_message", out var lam) && lam.ValueKind == JsonValueKind.String) msg = lam.GetString() ?? "";
                                else if (pl.TryGetProperty("message", out var pm) && pm.ValueKind == JsonValueKind.String) msg = pm.GetString() ?? "";
                            }
                            string lower = pType.ToLowerInvariant();
                            if (lower == "task_complete" || lower == "turn_complete" || lower == "turn_aborted")
                            {
                                status = "success";
                                action = "任务已完成";
                                string cleaned = msg.Trim().Replace('\r', ' ').Replace('\n', ' ');
                                summary = cleaned.Length > 18 ? cleaned[..18] : cleaned;
                            }
                            else if (age <= 28)
                            {
                                status = "running";
                                action = latestActionHint ?? MapToolAction(lower);
                            }
                            else
                            {
                                status = "idle";
                            }
                        }
                        catch { }
                    }

                    if (status=="idle" && age>28 && turnStartedAt.HasValue)status="running";
                    if (status == "running" || (status == "success" && age <= 12))
                    {
                        cancellationToken.ThrowIfCancellationRequested();
                        PublishAgentSession("agent.codex", "codex", "Codex", status, action, summary, "#A855F7", "WindowsTerminal", cxFile.Name, turnStartedAt, now, cxFile.LastWriteTimeUtc);
                        currentIds.Add("agent.codex");
                    }
                }
            }

            List<string> stale;
            lock (_lock)
            {
                cancellationToken.ThrowIfCancellationRequested();
                stale = _managedIds.Where(id => !currentIds.Contains(id)).ToList();
                foreach (string id in stale)
                {
                    _managedIds.Remove(id);
                }
                foreach (var key in _activeTurnsById.Where(p => (now - p.Value.LastSeenAt).TotalHours >= 24).Select(p => p.Key).ToArray())
                    _activeTurnsById.Remove(key);
                foreach (string id in currentIds) _managedIds.Add(id);
            }
            foreach (string id in stale) LiveActivityHub.Shared.RemoveExternal(id);
        }

        private void PublishAgentSession(
            string id,
            string icon,
            string label,
            string status,
            string action,
            string summary,
            string defaultHex,
            string focusApp,
            string sessionKey,
            DateTimeOffset? turnStartedAt,
            DateTimeOffset now, DateTimeOffset progress)
        {
            bool quiet=status=="running" && (now-progress).TotalSeconds>28;
            if(status=="running") nextPoll=Math.Min(nextPoll,quiet?6:3);
            if(quiet)action="等待新输出";
            bool isSuccess = status == "success";
            string key = id + ":" + sessionKey;
            DateTimeOffset start;
            lock (_lock)
            {
                if (turnStartedAt.HasValue && turnStartedAt.Value <= now && (now - turnStartedAt.Value).TotalHours < 24)
                {
                    start = turnStartedAt.Value;
                }
                else if (_activeTurnsById.TryGetValue(key, out var prev))
                {
                    start = prev.StartedAt;
                }
                else
                {
                    start = now;
                }

                if (!isSuccess || icon == "antigravity")
                {
                    _activeTurnsById[key] = new TrackedTurn
                    {
                        SessionKey = sessionKey,
                        StartedAt = start,
                        LastSeenAt = now
                    };
                }
            }

            string elapsed = LiveActivityItem.FormatLiveElapsed(start, now);
            string title = isSuccess && !string.IsNullOrEmpty(summary)
                ? $"{label} 完成 · {summary}"
                : $"{label} · {action}";

            LiveActivityHub.Shared.UpsertExternal(new LiveActivityItem
            {
                Id = id,
                TurnKey=sessionKey+":"+(turnStartedAt??(isSuccess?progress:start)).ToUnixTimeMilliseconds(),
                Source = LiveActivitySource.AiAgent,
                Priority = isSuccess ? 64 : LiveActivityPriority.CodingAgent,
                Status = isSuccess ? LiveActivityStatus.Success : LiveActivityStatus.Running,
                Progress = isSuccess ? 1.0 : null,
                IsIndeterminate = !isSuccess,
                Title = title,
                CompactText = isSuccess ? "✓" : elapsed,
                Icon = icon,
                AccentHex = isSuccess ? "#22C55E" : defaultHex,
                Actions = new[]
                {
                    new LiveActivityAction { Label = "切回", Type = LiveActivityActionType.FocusApp, AppIdentifier = focusApp, AccentHex = isSuccess ? "#22C55E" : defaultHex }
                },
                StartedAt = isSuccess ? null : start,
                UpdatedAt = now,
                ExpiresAt = now.AddSeconds(isSuccess ? 8 : 34),
                Dismissible = true
            });

            if (isSuccess && icon != "antigravity")
            {
                lock (_lock) { _activeTurnsById.Remove(key); }
            }
        }

        // One watcher per root for the lifetime of the poll loop. File callbacks never read logs.
        private sealed class SessionIndex : IDisposable
        {
            private readonly string _root;
            private readonly string _pattern;
            private readonly HashSet<string> _changed = new(StringComparer.OrdinalIgnoreCase);
            private FileSystemWatcher? _watcher;
            private FileInfo? _newest;
            private long _nextScan;
            private bool _reset;

            public SessionIndex(string root, string pattern)
            {
                _root = root;
                _pattern = pattern;
            }

            private void Changed(object sender, FileSystemEventArgs e)
            {
                lock (_changed)
                {
                    if (_changed.Count >= 256 || e.ChangeType == WatcherChangeTypes.Renamed)
                        _reset = true;
                    else
                        _changed.Add(e.FullPath);
                }
            }

            public FileInfo? Newest()
            {
                if (!Directory.Exists(_root))
                {
                    Dispose();
                    return _newest = null;
                }
                string[] updates;
                bool reset;
                lock (_changed)
                {
                    updates = _changed.ToArray();
                    _changed.Clear();
                    reset = _reset;
                    _reset = false;
                }
                if (reset) Dispose();
                bool scan = _watcher == null || Environment.TickCount64 >= _nextScan;
                if (_watcher == null)
                {
                    try
                    {
                        _watcher = new FileSystemWatcher(_root, _pattern);
                        _watcher.IncludeSubdirectories = true;
                        _watcher.NotifyFilter = NotifyFilters.LastWrite | NotifyFilters.Size | NotifyFilters.FileName;
                        _watcher.Created += Changed;
                        _watcher.Changed += Changed;
                        _watcher.Renamed += Changed;
                        _watcher.Error += (_, _) => { lock (_changed) _reset = true; };
                        _watcher.EnableRaisingEvents = true;
                    }
                    catch { Dispose(); } // Fall back to scanning on unsupported volumes.
                }
                if (_newest != null)
                {
                    var previous = _newest.LastWriteTimeUtc;
                    _newest.Refresh();
                    scan |= !_newest.Exists || _newest.LastWriteTimeUtc < previous;
                }
                if (scan)
                {
                    var options = new EnumerationOptions {
                        RecurseSubdirectories = true, IgnoreInaccessible = true,
                        AttributesToSkip = FileAttributes.ReparsePoint
                    };
                    _newest = new DirectoryInfo(_root).EnumerateFiles(_pattern, options)
                        .MaxBy(f => f.LastWriteTimeUtc);
                    _nextScan = Environment.TickCount64 + 300_000;
                }
                else
                {
                    foreach (string path in updates)
                    {
                        var file = new FileInfo(path);
                        if (file.Exists && !file.Attributes.HasFlag(FileAttributes.ReparsePoint) &&
                            (_newest == null || file.LastWriteTimeUtc > _newest.LastWriteTimeUtc))
                            _newest = file;
                    }
                }
                return _newest;
            }

            public void Dispose()
            {
                _watcher?.Dispose();
                _watcher = null;
            }
        }

        private static List<string> ReadTailLines(string path, int maxBytes = 6144)
        {
            var result = new List<string>();
            try
            {
                using var fs = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                long start = Math.Max(0, fs.Length - maxBytes);
                fs.Seek(start, SeekOrigin.Begin);
                using var sr = new StreamReader(fs, Encoding.UTF8);
                string text = sr.ReadToEnd();
                var parts = text.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
                int firstIdx = (start > 0 && parts.Length > 1) ? 1 : 0;
                for (int i = firstIdx; i < parts.Length; i++)
                {
                    if (!string.IsNullOrWhiteSpace(parts[i]))
                        result.Add(parts[i]);
                }
            }
            catch { }
            return result;
        }

        private static string MapToolAction(string raw)
        {
            string lower = (raw ?? "").ToLowerInvariant();
            if (lower.Contains("command") || lower.Contains("bash") || lower.Contains("exec") || lower.Contains("shell")) return "执行终端命令";
            if (lower.Contains("edit") || lower.Contains("write") || lower.Contains("patch")) return "编辑代码中";
            if (lower.Contains("read") || lower.Contains("grep") || lower.Contains("find")) return "检索代码库";
            return "思考处理中";
        }
    }
}
