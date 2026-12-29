# M0 实机冒烟：经 editor-cli 在 SE 试玩中核对服务端权威状态、客户端同步与样品商店 UI、有效截图与零错误日志。
# 用法（仓库根）：pwsh -File tools/e2e/m0_smoke.ps1 [-EditorInstance <pid|http-port|map-name>] [-FirstSkill 10] [-Assets] [-Voyage|-Duel|-Contest] [-Scenario <场景> -TestScope <隔离域>] [-Growth] [-Hulls] [-KeepPlaying]
# -Assets 检查清单装配，可用 -ReopenDir 指定保存重开回执目录。-Voyage 会按正常航行规则增加测试进度。
# 退出码：0 全部通过 / 1 有断言失败 / 3 外部工具或探针缺失。
param(
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"),
  [string]$EditorInstance = "",
  [string]$OutDir = "",
  [int]$PlayTimeoutSec = 90,
  [int]$SettleSeconds = 3,
  [ValidateSet(1, 10, 23)][int]$FirstSkill = 10,
  [switch]$Assets,
  [string]$ReopenDir,
  [string]$PreviewDir = "tmp/asset-previews",
  [switch]$Voyage,
  [switch]$Duel,
  [switch]$Contest,
  [ValidateSet("A", "B")][string]$PlayerSide = "A",
  [string]$Scenario,
  [string]$TestScope,
  [switch]$FullTier,
  [switch]$Persistent,
  [string]$PreviousSummary = "",
  [switch]$Growth,
  [switch]$Hulls,
  [switch]$KeepPlaying
)

$ErrorActionPreference = "Stop"

if (-not (Test-Path -LiteralPath $CliPath -PathType Leaf)) {
  Write-Error "找不到 editor-cli.exe，路径为 $CliPath" -ErrorAction Continue
  exit 3
}
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Ending = "None"
if ($Scenario) {
  if ($KeepPlaying -or $Assets -or $Duel -or $Contest -or $Growth -or $Hulls -or $Voyage) {
    throw "指定场景时由该场景独占一次完整试玩"
  }
  . (Join-Path $scriptDir "m1_cases.ps1")
  . (Join-Path $scriptDir "m1_metrics.ps1")
  . (Join-Path $scriptDir "m1_helm.ps1")
  if ($Scenario -cmatch '^Load(8|32|64|100)$') {
    if ($TestScope -cnotmatch '^m1_contest_load[a-z0-9]+$') { throw "负载场景需要独立测试域" }
    $case = @{ script = "m2_load.ps1"; invoke = "Invoke-M2Load"; screenshots = "formed volley impact autoImpact firing cleared" }
  } else {
    $case = (Get-M1Cases)[$Scenario]
  }
  if (-not $case -or -not $TestScope) { throw "需要有效的 -Scenario 和 -TestScope" }
  if ($TestScope -like "m1_contest_gm*") { throw "GM 调试局不能用于 M1 验收" }
  $Duel = $Scenario -eq "Duel"
  $Growth = $Scenario -eq "Legacy"
  $Voyage = $Scenario -eq "Voyage"
  $Contest = [bool]$case.ending
  if ($Contest) {
    $PlayerSide = $case.side
    $Ending = $case.ending
  }
  if ($case.skill) { $FirstSkill = $case.skill }
  if ($case.settle) { $SettleSeconds = $case.settle }
  if ($case.script) { . (Join-Path $scriptDir $case.script) }
}
$serverProbe = Join-Path $scriptDir "m0_server_probe.lua"
$clientProbe = Join-Path $scriptDir "m0_client_probe.lua"
$required = @($serverProbe, $clientProbe)
if ($Assets) {
  $required += Join-Path $scriptDir "m0_assets.ps1"
  $required += Join-Path $scriptDir "ship_assembly_probe.lua"
  $required += Join-Path $scriptDir "world_asset_probe.lua"
}
if ($Voyage -or $Duel -or $Contest) {
  $required += Join-Path $scriptDir "m0_voyage.ps1"
  $required += Join-Path $scriptDir "voyage_probe.lua"
}
if ($Contest) {
  if ($Voyage -or $Duel -or $FirstSkill -ne 10) { throw "七步剧本需要独立新航次和首选 10" }
  foreach ($file in "m1_contest.ps1", "m1_duel.ps1", "m1_contest_probe.lua", "m1_story_probe.lua",
      "m1_helm_probe.lua", "m1_weapon_probe.lua", "m1_shop_probe.lua", "m1_combat_probe.lua", "m1_progression_probe.lua") {
    $required += Join-Path $scriptDir $file
  }
}
if ($Duel) {
  if ($Voyage) { throw "绕岛与双船交火分别需要一轮新航次" }
  foreach ($file in "m1_duel.ps1", "m1_duel_probe.lua", "m1_weapon_probe.lua", "m1_combat_probe.lua", "m1_scene_probe.lua") {
    $required += Join-Path $scriptDir $file
  }
}
if ($Growth) {
  foreach ($file in "m1_growth.ps1", "m1_profile_probe.lua", "m2_growth_probe.lua") {
    $required += Join-Path $scriptDir $file
  }
}
if ($Hulls) {
  $required += Join-Path $scriptDir "m2_hulls.ps1"
  $required += Join-Path $scriptDir "m2_hull_probe.lua"
}
foreach ($probe in $required) {
  if (-not (Test-Path -LiteralPath $probe -PathType Leaf)) {
    Write-Error "找不到探针文件 $probe" -ErrorAction Continue
    exit 3
  }
}
if ($Assets) { . (Join-Path $scriptDir "m0_assets.ps1") }
if ($Voyage -or $Duel -or $Contest -or $Scenario) { . (Join-Path $scriptDir "m0_voyage.ps1") }
if ($Duel -or $Contest -or $Scenario) { . (Join-Path $scriptDir "m1_duel.ps1") }
if ($Contest -or $Scenario) { . (Join-Path $scriptDir "m1_contest.ps1") }
if ($Growth) { . (Join-Path $scriptDir "m1_growth.ps1") }
if ($Hulls) { . (Join-Path $scriptDir "m2_hulls.ps1") }
if ([string]::IsNullOrWhiteSpace($OutDir)) {
  $OutDir = Join-Path (Get-Location) "tmp\m0-smoke"
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$baseArgs = @("--timeout", "60")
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

function Confirm-FirstSkill {
  $probe = @"
if not game:GetService('RunService'):IsStudio() then return 'unavailable' end
local m = require('client.main')
local snapshot = m.runtime.syncState.currentSnapshot
local growth = snapshot and snapshot.combat.growth
if not growth or snapshot.combat.death then return 'waiting' end
if #growth.skills > 0 and snapshot.controllable then return 'ready ' .. growth.skills[1] end
for _, choice in ipairs(m.skillPanel:get_interactables().list) do
  if choice.index and choice.skillId == $FirstSkill and choice.available and choice.center then
    return string.format('choose %.0f %.0f', choice.center.x, choice.center.y)
  end
end
return 'waiting'
"@
  $deadline = [DateTime]::UtcNow.AddSeconds(30)
  $sent = $false
  do {
    $res = Invoke-CliJson @("exec", "--platform", "client", $probe)
    if (-not $res.Data.success -or $res.Data.execution_mode -ne "sync_eval") { throw $res.Raw }
    $state = ([string]$res.Data.result).Trim()
    if ($state -match '^ready (\d+)$') {
      $learned = [int]$Matches[1]
      if ($sent -and $learned -ne $FirstSkill) { throw "首选回执不符，实测技能为 $learned" }
      $report.first_skill = @{ selected = $learned; tapped = $sent }
      return
    }
    if (-not $sent -and $state -match '^choose (\d+) (\d+)$') {
      $pointX, $pointY = $Matches[1], $Matches[2]
      $shot = Capture-ValidShot "first_skill.png"
      if (-not $shot.valid) { throw "首选截图无效" }
      $tap = Invoke-CliJson @("input", "touch", $pointX, $pointY, "--phase", "tap")
      if (-not $tap.Data.success) { throw $tap.Raw }
      $sent = $true
    }
    Start-Sleep -Milliseconds 300
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "等待首选回执或恢复驾驶超时，最后状态为 $state"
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
  $res = Invoke-CliJson -CliArgs @("exec", "--platform", $Platform, "--file", $FilePath, "--exec-timeout", "55") -AllowFail
  if ($res.ExitCode -ne 0 -or $res.Data.success -ne $true -or
      $res.Data.execution_mode -ne "sync_eval" -or $res.Data.result_truncated) {
    $msg = if ($res.Data -and $res.Data.error) { [string]$res.Data.error.message } else { $res.Raw }
    return [pscustomobject]@{ ok = $false; text = $msg }
  }
  return [pscustomobject]@{ ok = $true; text = [string]$res.Data.result }
}

function Read-ProbeFields([string]$Text, [string]$Prefix) {
  if (-not $Text.StartsWith("$Prefix ")) { throw "未收到 $Prefix 回执，实际为 $Text" }
  $fields = @{}
  foreach ($token in ($Text -split "\s+")) {
    if ($token -match "^([a-zA-Z_][a-zA-Z0-9_]*)=(.+)$") { $fields[$Matches[1]] = $Matches[2] }
  }
  return $fields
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
      if ($Scenario) { $report.captures[$FileName] = (Get-FileHash -LiteralPath $dest).Hash }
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
if (-not $stInit.running) { Write-Error "编辑器实例未运行" -ErrorAction Continue; exit 3 }
$preflight = [ordered]@{}
$checkExit = $Duel -or $Contest -or $Growth -or $Hulls -or $Scenario
if ($Scenario -and ($stInit.in_game_runtime -or $stInit.editor_state -ne "idle")) { throw "请从编辑态开始本场景" }
if (($Contest -or $Scenario) -and (Test-Path -LiteralPath (Join-Path $OutDir "summary.json"))) {
  throw "目录中已有剧本检查点。先核对 summary.json 与原隔离档，再用新目录重建剧本。"
}
if ($Assets -or $Voyage -or $checkExit) {
  . (Join-Path $scriptDir "playtest_workspace.ps1")
  Confirm-PlaytestWorkspace $stInit { param($cliArgs) (Invoke-CliJson -CliArgs $cliArgs).Data } $preflight
}

$head = $null
$worktreeDirty = $null
if (Get-Command git -CommandType Application -ErrorAction SilentlyContinue) {
  $head = & git -C $scriptDir rev-parse --verify HEAD 2>$null
  if ($LASTEXITCODE -eq 0) {
    $changes = & git -C $scriptDir status --porcelain 2>$null
    if ($LASTEXITCODE -eq 0) { $worktreeDirty = [bool]$changes }
  }
}
$startedPlay = $false
$report = [ordered]@{
  git_head          = $head
  worktree_dirty    = $worktreeDirty
  requested         = [ordered]@{
    assets = [bool]$Assets; voyage = [bool]$Voyage; duel = [bool]$Duel; contest = [bool]$Contest; growth = [bool]$Growth; hulls = [bool]$Hulls
  }
  preflight         = $preflight
  editor_instance   = $EditorInstance
  map_name          = [string]$stInit.map_name
  map_id            = $stInit.map_id
  editor_state      = $stInit.editor_state
  play_session      = $null
  started_play      = $false
  server_probe      = $null
  client_probe      = $null
  entry_voyage_match = $false
  screenshot        = $null
  logs              = $null
  phase             = "starting"
  all_passed        = $false
}

if ($Scenario) {
  $report.c3 = [ordered]@{ scenario = $Scenario; passed = $false; screenshots = @(); steps = @() }
  $report.captures = [ordered]@{}
}

$summaryPath = Join-Path (Resolve-Path -LiteralPath $OutDir).ProviderPath "summary.json"
function Save-Report {
  $report.updated_at = [DateTimeOffset]::Now.ToString("o")
  # 每次完整写好再替换，长任务中断时仍能读取上一份检查点。
  $tempPath = "$summaryPath.$PID.tmp"
  try {
    $report | ConvertTo-Json -Depth 16 | Set-Content -Encoding utf8NoBOM -LiteralPath $tempPath
    [IO.File]::Move($tempPath, $summaryPath, $true)
  } finally {
    if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath }
  }
}

try {
  Save-Report
  if ($stInit.in_game_runtime -ne $true) {
    Write-Host "[M0] starting play session..."
    Invoke-CliJson -CliArgs @("play", "start") | Out-Null
    $startedPlay = $true
    $report.started_play = $true
  }
  $stNow = Wait-EditorState -Target "playing" -TimeoutSec $PlayTimeoutSec
  $report.editor_state = $stNow.editor_state
  $report.play_session = [string]$stNow.play_session
  if (-not $report.play_session) { throw "试玩会话标识为空" }
  $report.phase = "smoke"
  Save-Report
  Write-Host ("[M0] playing session=" + $report.play_session + " map=" + $stNow.map_name)
  if ($startedPlay -or $stInit.editor_state -ne "playing") {
    Start-Sleep -Seconds ([Math]::Max(1, $SettleSeconds))
  }

  if ($Scenario) {
    Confirm-M1Runtime
    $metricsHandle = Start-M1Metrics
  }
  if ($Contest) { Confirm-ContestStart }
  Confirm-FirstSkill
  $serverRes = Invoke-Probe -Platform "server" -FilePath $serverProbe
  $report.server_probe = $serverRes.text
  $serverOk = $serverRes.ok -and ((Get-ProbeField $serverRes.text "ok") -eq "true")
  Write-Host ("[M0] server probe transport={0} ok={1}" -f $serverRes.ok, $serverOk)

  $clientRes = Invoke-Probe -Platform "client" -FilePath $clientProbe
  $report.client_probe = $clientRes.text
  $clientOk = $clientRes.ok -and ((Get-ProbeField $clientRes.text "ok") -eq "true")
  Write-Host ("[M0] client probe transport={0} ok={1}" -f $clientRes.ok, $clientOk)
  if (-not $clientOk) { Write-Warning $clientRes.text }

  $serverPlayerLine = Get-ProbeLine -Text $serverRes.text -Prefix "M0_SERVER_PLAYER"
  $clientLine = Get-ProbeLine -Text $clientRes.text -Prefix "M0_CLIENT"
  $serverEntry = Get-ProbeField -Text $serverPlayerLine -Key "entry"
  $serverVoyage = Get-ProbeField -Text $serverPlayerLine -Key "voyage"
  $clientEntry = Get-ProbeField -Text $clientLine -Key "syncEntry"
  $clientVoyage = Get-ProbeField -Text $clientLine -Key "syncVoyage"
  $match = ($serverEntry -ne $null) -and ($serverEntry -ne "nil") -and $serverVoyage -and ($serverVoyage -ne "nil") -and
    ($serverEntry -eq $clientEntry) -and ($serverVoyage -eq $clientVoyage)
  $report.entry_voyage_match = $match
  Write-Host ("[M0] entry/voyage match={0} server={1}/{2} client={3}/{4}" -f $match, $serverEntry, $serverVoyage, $clientEntry, $clientVoyage)

  $shot = Capture-ValidShot -FileName "m0_smoke.png"
  $report.screenshot = $shot
  Write-Host ("[M0] screenshot {0} attempts={1}" -f $shot.reason_code, $shot.attempts)
  $smokeOk = $serverOk -and $clientOk -and $match -and $shot.valid
  if ($smokeOk -and $Assets) {
    $report.phase = "assets"
    Save-Report
    Invoke-Assets
  }
  if ($smokeOk -and $Voyage) {
    $report.phase = "voyage"
    Save-Report
    Invoke-Voyage
  }
  if ($smokeOk -and $Duel) { Invoke-Duel }
  if ($smokeOk -and $Contest) { Invoke-Contest }
  if ($smokeOk -and $Growth) { Invoke-Growth }
  if ($smokeOk -and $Hulls) {
    $report.phase = "hulls"
    Save-Report
    Invoke-Hulls
  }

  if ($smokeOk -and $Scenario) {
    if ($case.invoke) {
      try { & $case.invoke } finally { Stop-C3Helm }
    } elseif (-not $Contest) {
      $report.c3.passed = $true
    }
  }

  if ($Scenario) { $report.metrics = Read-M1Metrics $metricsHandle -Stop }
  $session = $report.play_session
  $after = Get-EditorStatus
  $report.editor_state = $after.editor_state
  if ($after.play_session -ne $session -or -not $after.in_game_runtime -or $after.editor_state -ne "playing") {
    throw "检查期间试玩会话已结束或切换"
  }
  if ($smokeOk) { $report.phase = "logs" }
  Save-Report
  $logArgs = @("--play-session", $session)
  if ($case.invoke -eq "Invoke-M2Load") {
    $logArgs += @("--log-path", (Resolve-M2SessionLog $stNow.log_file $session))
  }
  $traceRes = Invoke-CliJson -CliArgs (@("log", "trace") + $logArgs)
  $latest = Invoke-CliRaw -CliArgs (@("log", "latest", "--level", "error") + $logArgs)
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
  $report.all_passed = $smokeOk -and $clientErrors.Count -eq 0 -and $serverErrors.Count -eq 0
  if (($Duel -and -not $report.duel.passed) -or ($Contest -and -not $report.contest.passed) -or
      ($Scenario -and -not $report.c3.passed) -or
      ($Growth -and -not $report.growth.passed) -or
      ($Hulls -and -not $report.hulls.passed) -or
      ($checkExit -and $traceSummary.errorCount -ne 0)) { $report.all_passed = $false }
} catch {
  $report.all_passed = $false
  $report.error = [string]$_
  $report.failed_at = $_.ScriptStackTrace
  Write-Warning $_
} finally {
  if ($metricsHandle -and -not $report.metrics) {
    try { $report.metrics = Read-M1Metrics $metricsHandle -Stop } catch { $report.metrics_error = [string]$_ }
  }
  if ($startedPlay -and -not $KeepPlaying) {
    try {
      $stEnd = Get-EditorStatus
      $report.editor_state = $stEnd.editor_state
      if ($stEnd.in_game_runtime -and $report.play_session -and $stEnd.play_session -ne $report.play_session) {
        throw "试玩会话已切换"
      }
      if ($stEnd.in_game_runtime -eq $true) {
        Write-Host "[M0] stopping play session and waiting for idle..."
        Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") | Out-Null
        $idle = Wait-EditorState -Target "idle" -TimeoutSec $PlayTimeoutSec
        $report.editor_state = $idle.editor_state
        $logPath = $stNow.log_file
        if ($case.invoke -eq "Invoke-M2Load") {
          $logPath = Resolve-M2SessionLog $logPath $report.play_session
        }
        if ($checkExit) { Confirm-PlaytestExit $idle $logPath }
        if ($Scenario) { Save-M1Log $logPath }
      } elseif ($Scenario) {
        throw "退出前会话已结束，无法确认本次完整日志"
      }
    } catch {
      $report.all_passed = $false
      $report.cleanup_error = [string]$_
      Write-Warning "Failed to cleanly stop play session: $_"
    }
  }
}

if ($FullTier -and $case.invoke -eq "Invoke-M2Load" -and $report.c3.passed -and !$report.cleanup_error) {
  try {
    Confirm-M2StudioFrames
  } catch {
    $report.all_passed = $false
    $report.c3.passed = $false
    $report.frameError = [string]$_
    Write-Warning $report.frameError
  }
}
if ($report.all_passed) { $report.phase = "complete" }
Save-Report
Write-Host "[M0] summary=$summaryPath all_passed=$($report.all_passed)"
if (-not $report.all_passed) { exit 1 }
exit 0
