# M0 实机冒烟：经 editor-cli 在 SE 试玩中核对服务端权威状态、客户端同步与样品商店 UI、有效截图与零错误日志。
# 用法（仓库根）：pwsh -File tools/e2e/m0_smoke.ps1 [-EditorInstance <pid|http-port|map-name>] [-KeepPlaying]
# 退出码：0 全部通过 / 1 有断言失败 / 3 外部工具或探针缺失。
param(
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"),
  [string]$EditorInstance = "",
  [string]$OutDir = "",
  [int]$PlayTimeoutSec = 90,
  [int]$SettleSeconds = 3,
  [switch]$KeepPlaying
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path $CliPath)) { Write-Error "editor-cli.exe not found at $CliPath"; exit 3 }
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$serverProbe = Join-Path $scriptDir "m0_server_probe.lua"
$clientProbe = Join-Path $scriptDir "m0_client_probe.lua"
foreach ($probe in @($serverProbe, $clientProbe)) {
  if (-not (Test-Path $probe)) { Write-Error "probe not found: $probe"; exit 3 }
}
if ([string]::IsNullOrWhiteSpace($OutDir)) {
  $OutDir = Join-Path (Get-Location) "tmp\m0-smoke"
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$baseArgs = @("--timeout", "30")
if ($EditorInstance -ne "") { $baseArgs += @("--editor-instance", $EditorInstance) }

function Invoke-CliRaw {
  param([string[]]$CliArgs, [switch]$Json, [switch]$AllowFail)
  $all = @()
  if ($Json) { $all += "--json" }
  $all += $baseArgs
  $all += $CliArgs
  $raw = & $CliPath @all 2>&1 | Out-String
  $code = $LASTEXITCODE
  if (-not $AllowFail -and $code -ne 0) {
    throw "editor-cli failed (exit=$code): $($CliArgs -join ' ')`n$raw"
  }
  return [pscustomobject]@{ ExitCode = $code; Raw = $raw }
}

function Invoke-CliJson {
  param([string[]]$CliArgs, [switch]$AllowFail)
  $res = Invoke-CliRaw -CliArgs $CliArgs -Json -AllowFail:$AllowFail
  $parsed = $null
  $start = $res.Raw.IndexOf("{")
  if ($start -ge 0) {
    try { $parsed = $res.Raw.Substring($start) | ConvertFrom-Json } catch { $parsed = $null }
  }
  return [pscustomobject]@{ ExitCode = $res.ExitCode; Raw = $res.Raw; Data = $parsed }
}

function Get-EditorStatus {
  $res = Invoke-CliJson -CliArgs @("status")
  if (-not $res.Data) { throw "status did not return JSON: $($res.Raw)" }
  return $res.Data
}

function Wait-EditorState {
  param([string]$Target, [int]$TimeoutSec = 90)
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    $d = Get-EditorStatus
    if ($Target -eq "playing" -and $d.in_game_runtime -eq $true -and $d.editor_state -eq "playing") { return $d }
    if ($Target -eq "idle" -and $d.edit_mode -eq $true -and $d.in_game_runtime -eq $false -and $d.editor_state -eq "idle") { return $d }
    Start-Sleep -Milliseconds 700
  }
  throw "Timed out waiting for editor state: $Target"
}

function Invoke-Probe {
  param([string]$Platform, [string]$FilePath)
  $res = Invoke-CliJson -CliArgs @("exec", "--platform", $Platform, "--file", $FilePath) -AllowFail
  if (-not $res.Data -or $res.Data.success -ne $true) {
    $msg = if ($res.Data -and $res.Data.error) { [string]$res.Data.error.message } else { $res.Raw }
    return [pscustomobject]@{ ok = $false; text = $msg }
  }
  return [pscustomobject]@{ ok = $true; text = [string]$res.Data.result }
}

function Get-ProbeField {
  param([string]$Text, [string]$Key)
  if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
  $m = [regex]::Match($Text, "(?:^|\s)" + [regex]::Escape($Key) + "=([^\s]+)")
  if ($m.Success) { return $m.Groups[1].Value }
  return $null
}

function Get-ProbeLine {
  param([string]$Text, [string]$Prefix)
  if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
  return @($Text -split "`r?`n" | Where-Object { $_ -match ("^" + [regex]::Escape($Prefix) + " ") } | Select-Object -First 1)[0]
}

function Capture-ValidShot {
  param([string]$FileName)
  $dest = Join-Path $OutDir $FileName
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    $res = Invoke-CliJson -CliArgs @("screenshot", "game", "--output", $dest) -AllowFail
    $v = $null
    if ($res.Data -and $res.Data.validation) { $v = $res.Data.validation }
    if ($v -and $v.valid -eq $true -and $v.reason_code -eq "FRAME_VALID") {
      return [pscustomobject]@{
        file        = $FileName
        path        = $dest
        valid       = $true
        reason_code = [string]$v.reason_code
        attempts    = $attempt
      }
    }
    Start-Sleep -Milliseconds 400
  }
  return [pscustomobject]@{
    file        = $FileName
    path        = $dest
    valid       = $false
    reason_code = "VALIDATION_FAILED"
    attempts    = 3
  }
}

$stInit = Get-EditorStatus
if (-not $stInit.running) { Write-Error "Editor instance is not running."; exit 3 }

$startedPlay = $false
$report = [ordered]@{
  editor_instance   = $EditorInstance
  map_name          = [string]$stInit.map_name
  play_session      = $null
  started_play      = $false
  server_probe      = $null
  client_probe      = $null
  entry_voyage_match = $false
  screenshot        = $null
  logs              = $null
  all_passed        = $true
}

try {
  if ($stInit.in_game_runtime -ne $true) {
    Write-Host "[M0] starting play session..."
    Invoke-CliJson -CliArgs @("play", "start") | Out-Null
    $startedPlay = $true
  }
  $stNow = Wait-EditorState -Target "playing" -TimeoutSec $PlayTimeoutSec
  $report.started_play = $startedPlay
  $report.play_session = [string]$stNow.play_session
  Write-Host ("[M0] playing session=" + $report.play_session + " map=" + $stNow.map_name)
  if ($startedPlay -or $stInit.editor_state -ne "playing") {
    Start-Sleep -Seconds ([Math]::Max(1, $SettleSeconds))
  }

  $serverRes = Invoke-Probe -Platform "server" -FilePath $serverProbe
  $report.server_probe = $serverRes.text
  $serverOk = $serverRes.ok -and ((Get-ProbeField $serverRes.text "ok") -eq "true")
  Write-Host ("[M0] server probe transport={0} ok={1}" -f $serverRes.ok, $serverOk)
  if (-not $serverOk) { $report.all_passed = $false }

  $clientRes = Invoke-Probe -Platform "client" -FilePath $clientProbe
  $report.client_probe = $clientRes.text
  $clientOk = $clientRes.ok -and ((Get-ProbeField $clientRes.text "ok") -eq "true")
  Write-Host ("[M0] client probe transport={0} ok={1}" -f $clientRes.ok, $clientOk)
  if (-not $clientOk) { $report.all_passed = $false }

  $serverPlayerLine = Get-ProbeLine -Text $serverRes.text -Prefix "M0_SERVER_PLAYER"
  $clientLine = Get-ProbeLine -Text $clientRes.text -Prefix "M0_CLIENT"
  $serverEntry = Get-ProbeField -Text $serverPlayerLine -Key "entry"
  $serverVoyage = Get-ProbeField -Text $serverPlayerLine -Key "voyage"
  $clientEntry = Get-ProbeField -Text $clientLine -Key "syncEntry"
  $clientVoyage = Get-ProbeField -Text $clientLine -Key "syncVoyage"
  $match = ($serverEntry -ne $null) -and ($serverEntry -ne "nil") -and
    ($serverEntry -eq $clientEntry) -and ($serverVoyage -eq $clientVoyage)
  $report.entry_voyage_match = $match
  Write-Host ("[M0] entry/voyage match={0} server={1}/{2} client={3}/{4}" -f $match, $serverEntry, $serverVoyage, $clientEntry, $clientVoyage)
  if (-not $match) { $report.all_passed = $false }

  $shot = Capture-ValidShot -FileName "m0_smoke.png"
  $report.screenshot = $shot
  Write-Host ("[M0] screenshot {0} attempts={1}" -f $shot.reason_code, $shot.attempts)
  if (-not $shot.valid) { $report.all_passed = $false }

  $session = $report.play_session
  $traceRes = Invoke-CliJson -CliArgs @("log", "trace", "--play-session", $session) -AllowFail
  $latest = Invoke-CliRaw -CliArgs @("log", "latest", "--play-session", $session, "--level", "error") -AllowFail
  $errLines = @()
  if (-not [string]::IsNullOrWhiteSpace($latest.Raw)) {
    $errLines = @(($latest.Raw -split "`r?`n") | Where-Object { $_ -match "\[error/" })
  }
  $clientErrors = @($errLines | Where-Object { $_ -match "\[error/client\]" })
  $serverErrors = @($errLines | Where-Object { $_ -match "\[error/server\]" })
  $traceSummary = $null
  if ($traceRes.Data -and $traceRes.Data.summary) { $traceSummary = $traceRes.Data.summary }
  $report.logs = [ordered]@{
    play_session       = $session
    trace_summary      = $traceSummary
    client_error_count = $clientErrors.Count
    server_error_count = $serverErrors.Count
    client_errors      = $clientErrors
    server_errors      = $serverErrors
  }
  Write-Host ("[M0] logs session={0} clientErrors={1} serverErrors={2}" -f $session, $clientErrors.Count, $serverErrors.Count)
  if ($clientErrors.Count -gt 0 -or $serverErrors.Count -gt 0) { $report.all_passed = $false }
} catch {
  $report.all_passed = $false
  $report.error = [string]$_
  Write-Warning $_
} finally {
  if ($startedPlay -and -not $KeepPlaying) {
    try {
      $stEnd = Get-EditorStatus
      if ($stEnd -and $stEnd.in_game_runtime -eq $true) {
        Write-Host "[M0] stopping play session and waiting for idle..."
        Invoke-CliJson -CliArgs @("play", "stop") -AllowFail | Out-Null
        Wait-EditorState -Target "idle" -TimeoutSec $PlayTimeoutSec | Out-Null
      }
    } catch {
      Write-Warning "Failed to cleanly stop play session: $_"
    }
  }
}

$summaryPath = Join-Path $OutDir "summary.json"
$report | ConvertTo-Json -Depth 8 | Set-Content -Encoding UTF8 -Path $summaryPath
Write-Host "[M0] summary=$summaryPath all_passed=$($report.all_passed)"
if (-not $report.all_passed) { exit 1 }
exit 0
