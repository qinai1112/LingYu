if (!$env:RUNNER_TEMP) { throw 'RUNNER_TEMP is required' }
function Invoke-SmokeTest {
  param([string]$Label, [string]$ExePath, [string]$SeedJson)
  $dataDir = Join-Path "$env:RUNNER_TEMP" "smoke-$Label"
  $logPath = Join-Path "$env:RUNNER_TEMP" "smoke-$Label.log"
  Remove-Item -Recurse -Force $dataDir -ErrorAction SilentlyContinue
  Remove-Item -Force $logPath -ErrorAction SilentlyContinue
  New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
  if ($SeedJson) {
    Set-Content -Path (Join-Path $dataDir "settings.json") -Value $SeedJson -Encoding UTF8
  }
  $env:LINGYU_DATA_DIR = $dataDir
  $env:LINGYU_SMOKE_LOG = $logPath
  Write-Host "=== Running WPF Smoke Test [$Label]: $ExePath ==="
  $p = Start-Process -FilePath $ExePath -ArgumentList "--smoke-test" -PassThru
  $exited = $p.WaitForExit(30000)
  if (-not $exited) {
    try { $p.Kill($true) } catch {}
    Write-Error "Smoke test [$Label] timed out after 30s!"
    if (Test-Path $logPath) { Get-Content $logPath }
    exit 1
  }
  if (Test-Path $logPath) { Get-Content $logPath }
  $crashLog = Join-Path $dataDir "crash.log"
  if (Test-Path $crashLog) {
    Write-Host "--- crash.log [$Label] ---"
    Get-Content $crashLog
  }
  Write-Host "Smoke test [$Label] exit code: $($p.ExitCode)"
  if ($p.ExitCode -ne 0) {
    Write-Error "Smoke test [$Label] FAILED with exit code $($p.ExitCode)"
    exit $p.ExitCode
  }
}

Invoke-SmokeTest -Label "setup-fresh" -ExePath "$env:RUNNER_TEMP\LingYu-Windows-SetupSrc\LingYu.exe" -SeedJson ""

$legacyJson = '{"DockPosition":0,"AccentColorHex":null,"DeviceName":null,"TransferSaveDirectory":"Z:\\NonExistentDrive\\LingYuOld","TranslationAIBaseUrl":null,"TranslationAIModel":null,"TranslationAIApiKey":null,"HotkeyToggleNotch":null,"HotkeyScreenshot":"Alt+A","SmartInputAppRules":null,"SmartInputDomainRules":null}'
Invoke-SmokeTest -Label "portable-legacy" -ExePath "$env:RUNNER_TEMP\LingYu-Windows-Portable\LingYu.exe" -SeedJson $legacyJson
