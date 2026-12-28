# pwsh -NoProfile -File tools/e2e/gm.ps1 Start -Setup 'Warp;Speed 10;Give 2;Beri 500'
# pwsh -NoProfile -File tools/e2e/gm.ps1 Batch 'Ready;Build 10,19;Hp 300;Drop 15'
# pwsh -NoProfile -File tools/e2e/gm.ps1 Stop

param(
  [Parameter(Position = 0)][string]$Action,
  [Parameter(Position = 1)][string]$Value = "",
  [ValidateSet(1, 10, 23)][int]$FirstSkill = 10,
  [string]$Setup = "",
  [string]$EditorInstance = "百人海战大乱斗",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"),
  [int]$TimeoutSec = 30,
  [Alias("h")][switch]$Help,
  [Parameter(ValueFromRemainingArguments = $true)][string[]]$ExtraArgs
)

$ErrorActionPreference = "Stop"
$repo = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "../..")).ProviderPath
$probePath = Join-Path $PSScriptRoot "gm_probe.lua"
. (Join-Path $PSScriptRoot "playtest_workspace.ps1")
. (Join-Path $PSScriptRoot "m1_stage.ps1")
. (Join-Path $PSScriptRoot "gm_wait.ps1")

function Show-GmHelp {
  Write-Host @"
SE 单人 PC 调试局，独立存档。玩家路径验收请运行 m1_acceptance.ps1。
pwsh -NoProfile -File tools/e2e/gm.ps1 <动作> [参数] [-EditorInstance <地图名|pid|端口>]

Start  新建调试局。首选 -FirstSkill 1、10（默认）或 23，可加 -Setup 'Warp;Speed 10;Give 2;Beri 500'
Batch  在当前调试局依次执行操作，如 Batch 'Ready;Build 10,19;Hp 300;Drop 15'
Status 查看生命、舰级、技能、余额、装备、位置与剩余冷却
Ready  立即完成当前冷却             Speed  冷却倍率 1..100，1 恢复正常
NextChest  停船且场上无在途弹时，让已领取宝箱的刷新计时到期
NextRevive  唯一阵亡船的倒计时快进至末秒，遵守原有暂停条件
Give   发放装备编号 1..28            Beri   增加 1..1000000 万贝里
Hp     设置当前生命 1 至上限         Drop   领取奖励表第 2..18 行
Level  等级 1..32，按前置补齐技能     Build  按顺序指定整套技能，如 '10,19'
Warp   停船后指定 'x,z,朝向'，默认 '120,60,270'
Stop   结束本次调试，核对日志并恢复默认部署
"@
}

$scriptDir = $PSScriptRoot
$actionKey = if ($Action) { $Action.ToLowerInvariant() } else { "" }
$setupActions = "status", "ready", "speed", "give", "beri", "hp", "drop", "level", "build", "warp", "nextchest", "nextrevive"
$validActions = $setupActions + @("start","stop","batch")
if ($Help -or $actionKey -in @("", "-h", "--help", "help")) {
  Show-GmHelp
  exit 0
}
if ($actionKey -notin $validActions) {
  Show-GmHelp
  [Console]::Error.WriteLine("未知动作: $Action")
  exit 2
}
if ($ExtraArgs -and $ExtraArgs.Count -gt 0) {
  if ($Value -eq "" -and $ExtraArgs.Count -eq 1 -and $ExtraArgs[0].StartsWith("-")) {
    $Value = $ExtraArgs[0]
  } else {
    [Console]::Error.WriteLine("无法识别的多余参数: $($ExtraArgs -join ' ')")
    exit 2
  }
}
if ($actionKey -eq "batch" -and [string]::IsNullOrWhiteSpace($Value)) {
  [Console]::Error.WriteLine("Batch 需要操作列表，如 'Ready;Hp 300'")
  exit 2
}
if ($Setup -ne "" -and $actionKey -ne "start") {
  [Console]::Error.WriteLine("-Setup 仅用于 Start")
  exit 2
}
if (-not (Test-Path -LiteralPath $CliPath -PathType Leaf)) {
  [Console]::Error.WriteLine("找不到 editor-cli.exe: $CliPath")
  exit 3
}
$CliPath = (Resolve-Path -LiteralPath $CliPath).ProviderPath

function Invoke-CliJson([string[]]$CliArgs) {
  $raw = & $CliPath --json --timeout 60 --editor-instance $EditorInstance @CliArgs 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0 -or $raw.IndexOf("{") -lt 0) { throw "editor-cli 调用失败 $raw" }
  return @{ Data = $raw.Substring($raw.IndexOf("{")) | ConvertFrom-Json }
}

function Get-GmStatus {
  $st = (Invoke-CliJson @("status")).Data
  if (-not $st.is_se_mode -or $st.map_id -cne $suite.map) { throw "当前实例与绑定的 SE 地图不符" }
  return $st
}

function Invoke-GmServer([string]$Code, [string]$File) {
  $params = @("exec", "--platform", "server", "--exec-timeout", "15")
  if ($File) { $params += @("--file", $File) } else { $params += $Code }
  $reply = (Invoke-CliJson $params).Data
  if (-not $reply.success -or $reply.execution_mode -ne "sync_eval" -or $reply.result_truncated) {
    throw "服务端执行失败 $($reply.error.message)"
  }
  return ([string]$reply.result).Trim()
}

function Invoke-GmAction([string]$Name, [string]$RawValue) {
  if ($Name -notin $setupActions -and $Name -ne "stop") { throw "未知调试动作 $Name" }
  $argument = $RawValue.Trim()
  switch ($Name) {
    { $_ -in "nextchest", "nextrevive" } {
      if ($argument) { throw "$Name 无需参数" }
      $kind = if ($Name -eq "nextchest") { "chest" } else { "revival" }
      return Invoke-GmWait $kind
    }
    "build" {
      $list = $argument -replace '\s*,\s*', ','
      if ($list -cnotmatch '^[0-9]+(,[0-9]+){0,31}$') { throw "Build 需要用逗号分隔的技能编号" }
      $literal = "'$list'"
    }
    "warp" {
      $coord = if ($argument) { $argument -replace '\s*,\s*', ',' } else { "120,60,270" }
      if ($coord -cnotmatch '^-?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:,-?(?:[0-9]+\.?[0-9]*|\.[0-9]+)){2}$') {
        throw "Warp 需要三项数字 'x,z,朝向'"
      }
      $literal = "'$coord'"
    }
    { $_ -in "status", "ready", "stop" } {
      if ($argument) { throw "$Name 无需参数" }
      $literal = "0"
    }
    default {
      if ($argument -cnotmatch '^[0-9]+$') { throw "$Name 需要整数参数" }
      $literal = [int]$argument
    }
  }
  $id = [guid]::NewGuid().ToString("N")
  $reply = Invoke-GmServer "return require('server.main').gm.run('$Name', $literal, '$id')"
  $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
  while ($reply -like "PENDING *") {
    if ([DateTime]::UtcNow -ge $deadline) { throw "等待操作 $id 超时" }
    Start-Sleep -Milliseconds 150
    $reply = Invoke-GmServer "return require('server.main').gm.result('$id')"
  }
  if ($reply -notlike "OK *") { throw $reply }
  return $reply
}

function Invoke-GmSetup([string]$SetupText) {
  if ([string]::IsNullOrWhiteSpace($SetupText)) { return }
  foreach ($rawStep in $SetupText.Split(';')) {
    $step = $rawStep.Trim()
    if (-not $step) { continue }
    $parts = $step -split '\s+', 2
    $stepName = $parts[0].ToLowerInvariant()
    if ($stepName -notin $setupActions) {
      throw "-Setup 不支持步骤 '$step'，可选: $($setupActions -join ', ')"
    }
    $stepValue = if ($parts.Count -gt 1) { $parts[1].Trim() } else { "" }
    $reply = Invoke-GmAction $stepName $stepValue
    Write-Host "[Setup] $step -> $reply"
  }
}

function Stop-GmSession($State) {
  $st = Get-GmStatus
  if ($st.in_game_runtime) {
    $liveScope = Invoke-GmServer "return require('server.main').profileBridge.isolation.testScope"
    if ($liveScope -cne $State.scope -or ($State.playSession -and $st.play_session -cne $State.playSession)) {
      throw "当前试玩与本次 GM 会话不符"
    }
    $State.playSession = $st.play_session
    $State.logFile = $st.log_file
    try { Invoke-GmAction "stop" "" | Out-Null } catch { Write-Warning $_ }
    Invoke-CliJson @("play", "stop", "--wait-idle") | Out-Null
    $st = Get-GmStatus
  }
  if ($st.in_game_runtime -or $st.editor_state -ne "idle") { throw "请等编辑器回到空闲态再执行 Stop" }
  try {
    if ($State.playSession) {
      $report = [ordered]@{ play_session = $State.playSession }
      $OutDir = Join-Path $stateDir $State.scope
      Confirm-PlaytestExit $st $State.logFile
      Write-Host "退出日志 $($report.exitCheck.trace)，错误 0，警告 0"
    }
  } finally {
    Install-M1Build $repo | Out-Null
    Remove-Item -LiteralPath $statePath -ErrorAction SilentlyContinue
    Write-Host "默认部署已恢复"
  }
}

function Start-GmSession {
  if ((Confirm-M1Editor) -cne $suite.map) { throw "请核对地图绑定" }
  if (Test-Path -LiteralPath $statePath) { throw "上次 GM 局尚未清理，请先执行 Stop" }
  $scope = "m1_contest_gm" + [guid]::NewGuid().ToString("N").Substring(0, 12)
  $outDir = Join-Path $stateDir $scope
  $stage = [IO.Directory]::CreateTempSubdirectory("gm-stage-").FullName
  $state = [ordered]@{ scope = $scope; playSession = $null; logFile = $null }
  try {
    foreach ($realm in "client", "common", "server") {
      Copy-Item -LiteralPath $realm -Destination $stage -Recurse
    }
    Set-M1Stage $stage $scope $false
    New-Item -ItemType Directory -Force -Path $outDir | Out-Null
    $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8NoBOM
    Install-M1Build $stage | Out-Null
    & pwsh -NoProfile -File "$scriptDir/m0_smoke.ps1" -CliPath $CliPath -EditorInstance $EditorInstance `
      -OutDir $outDir -FirstSkill $FirstSkill -KeepPlaying
    if ($LASTEXITCODE -ne 0) { throw "请检查 $outDir/summary.json" }
    $summary = Get-Content -LiteralPath "$outDir/summary.json" -Raw | ConvertFrom-Json
    $st = Get-GmStatus
    if (-not $summary.all_passed -or -not $st.in_game_runtime -or $st.play_session -cne $summary.play_session) {
      throw "冒烟未通过或试玩会话已切换"
    }
    $state.playSession = $st.play_session
    $state.logFile = $st.log_file
    $state | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8NoBOM
    $initial = Invoke-GmServer -File $probePath
    if ($initial -notlike "OK *scope=$scope *") { throw "GM 启动失败 $initial" }
    Write-Host "$initial session=$($state.playSession)"
    Invoke-GmSetup $Setup
  } catch {
    if (Test-Path -LiteralPath $statePath) { Stop-GmSession $state }
    throw
  } finally {
    $resolved = (Resolve-Path -LiteralPath $stage).ProviderPath
    if ((Split-Path $resolved -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\', '/') -and
        (Split-Path $resolved -Leaf) -like 'gm-stage-*') {
      Remove-Item -LiteralPath $resolved -Recurse -Force
    }
  }
}

$oldWs = $env:EGGY_WORKSPACE
$oldCli = $env:EGGITOR_CLI
Push-Location -LiteralPath $repo
try {
  $workspace = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
  if ($LASTEXITCODE -ne 0) { throw "请核对宿主绑定" }
  $env:EGGY_WORKSPACE = $workspace
  $env:EGGITOR_CLI = $CliPath
  $project = Get-Content -LiteralPath (Join-Path $workspace "eggy.json") -Raw | ConvertFrom-Json
  $suite = @{ map = $project.projectID }
  $stateDir = Join-Path $repo "tmp/gm"
  $statePath = Join-Path $stateDir "$($suite.map).json"
  if ($actionKey -eq "start") {
    Start-GmSession
  } else {
    if (-not (Test-Path -LiteralPath $statePath)) { throw "请先执行 gm.ps1 Start" }
    $state = Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
    if ($state.scope -cnotmatch '^m1_contest_gm[0-9a-f]{12}$') { throw "GM 局记录无效" }
    if ($actionKey -eq "stop") {
      Stop-GmSession $state
    } else {
      $st = Get-GmStatus
      if (-not $st.in_game_runtime -or $st.play_session -cne $state.playSession) { throw "GM 会话已结束或切换" }
      if ($actionKey -eq "batch") {
        Invoke-GmSetup $Value
      } else {
        Write-Host (Invoke-GmAction $actionKey $Value)
      }
    }
  }
} catch {
  [Console]::Error.WriteLine($_.Exception.Message)
  exit 1
} finally {
  $env:EGGY_WORKSPACE = $oldWs
  $env:EGGITOR_CLI = $oldCli
  Pop-Location
}
