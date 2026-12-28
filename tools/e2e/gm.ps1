# GM 调试工具（仅用于本图 SE 单人 PC 试玩的 m1_contest_gm 隔离域，不改仓库源码）。
# 常用示例（在仓库根用 pwsh 执行）：
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Start
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Start -FirstSkill 23 -EditorInstance 百人海战大乱斗
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Speed 10        # 持续 10 倍速（1..100）
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Ready           # 立即完成冷却
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Give 5          # 装备编号 1..28
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Beri 100        # 补 100 万贝里（1..1000000）
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Hp 500          # 调整当前生命
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Drop 2          # 触发奖励表 2..18
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Level 8         # 等级 1..32
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Build '10,19'   # 按顺序学习的技能编号（1..32）
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Warp            # 默认 '120,60,270' 一步出港，也可传 'x,z,heading'
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Start -Setup 'Warp;Speed 10;Give 2;Beri 500'
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Status
#   pwsh -NoProfile -File tools/e2e/gm.ps1 Stop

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

function Show-GmHelp {
  Write-Host @"
用法: pwsh -NoProfile -File tools/e2e/gm.ps1 <动作> [参数] [-EditorInstance <地图名|pid|端口>] [-FirstSkill 1|10|23] [-Setup '步骤1;步骤2']

动作:
  Start   从已绑定同图空闲编辑态启动 GM 隔离局（m1_contest_gm<12位hex>），首选默认 -FirstSkill 10，自动注入探针
  Status  读取当前 GM 状态（优先重复注入 gm_probe.lua）
  Ready   立即完成冷却
  Speed   持续倍速 1..100（未传整数值按 0 交由服务端校验）
  Give    装备指定道具编号 1..28
  Beri    补充贝里（单位万）1..1000000
  Hp      调整当前生命
  Drop    触发奖励表 2..18
  Level   等级 1..32
  Build   按顺序学习的技能编号列表（每个 1..32），如 Build '10,19'（PowerShell 交互时请加引号）
  Warp    传送 'x,z,heading'（允许负数和小数），省略参数默认 '120,60,270'
  Stop    校验是本图 GM 隔离局后停到 idle、查退出 trace 并恢复默认部署（已手动停止也可恢复）

-Setup 仅用于 Start，按分号分隔依次执行活跃命令（如 -Setup 'Warp;Speed 10;Give 2;Beri 500'），任一失败即停止并恢复默认。
其他参数: -CliPath <editor-cli.exe>（默认 ~/.eggitor/cli/editor-cli.exe），-TimeoutSec <PENDING 轮询秒数，默认 30>
"@
}

$scriptDir = $PSScriptRoot
$actionKey = if ($Action) { $Action.ToLowerInvariant() } else { "" }
$validActions = @("start", "status", "ready", "speed", "give", "beri", "hp", "drop", "level", "build", "warp", "stop")
$setupActions = @("status", "ready", "speed", "give", "beri", "hp", "drop", "level", "build", "warp")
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
if ($Setup -ne "" -and $actionKey -ne "start") {
  [Console]::Error.WriteLine("-Setup 仅用于 Start")
  exit 2
}
if (-not (Test-Path -LiteralPath $CliPath -PathType Leaf)) {
  [Console]::Error.WriteLine("找不到 editor-cli.exe: $CliPath")
  exit 3
}
$CliPath = (Resolve-Path -LiteralPath $CliPath).ProviderPath
$baseArgs = @("--timeout", "60", "--editor-instance", $EditorInstance)

function Invoke-CliRaw {
  param([string[]]$CliArgs, [switch]$Json, [switch]$AllowFail)
  $all = @()
  if ($Json) { $all += "--json" }
  $all += $baseArgs
  $all += $CliArgs
  $raw = & $CliPath @all 2>&1 | Out-String
  $code = $LASTEXITCODE
  if (-not $AllowFail -and $code -ne 0) {
    throw "editor-cli 执行失败 (exit=$code): $($CliArgs -join ' ')`n$raw"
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

function Get-GmStatus {
  $res = Invoke-CliJson -CliArgs @("status")
  if (-not $res.Data -or -not $res.Data.map_id) { throw "status 回执无效: $($res.Raw)" }
  return $res.Data
}

function Wait-GmEditorState([string]$Target, [int]$Seconds = 90) {
  $deadline = [DateTime]::UtcNow.AddSeconds($Seconds)
  while ([DateTime]::UtcNow -lt $deadline) {
    $d = Get-GmStatus
    if ($Target -eq "idle" -and $d.edit_mode -eq $true -and $d.in_game_runtime -eq $false -and $d.editor_state -eq "idle") {
      return $d
    }
    Start-Sleep -Milliseconds 700
  }
  throw "等待编辑器进入 $Target 超时"
}

function Get-GmWorkspace {
  Push-Location -LiteralPath $repo
  try {
    $ws = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))' 2>&1 | Out-String
    if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ws)) { throw "未解析到绑定的 SE 宿主目录，请先核对绑定" }
    $ws = $ws.Trim()
    $project = Get-Content -LiteralPath (Join-Path $ws "eggy.json") -Raw | ConvertFrom-Json
    if (-not $project.projectID) { throw "绑定宿主 eggy.json 缺少 projectID" }
    return [pscustomobject]@{ Path = $ws; ProjectId = [string]$project.projectID }
  } finally {
    Pop-Location
  }
}

function New-GmHex([int]$Length = 32) {
  return [guid]::NewGuid().ToString("N").Substring(0, $Length)
}

function Invoke-GmServerExec([string]$Code, [string]$File = "") {
  $argsList = @("exec", "--platform", "server", "--exec-timeout", "15")
  if ($File) { $argsList += @("--file", $File) } else { $argsList += $Code }
  $res = Invoke-CliJson -CliArgs $argsList -AllowFail
  $d = $res.Data
  if ($res.ExitCode -ne 0 -or -not $d -or $d.success -ne $true -or $d.execution_mode -ne "sync_eval" -or $d.result_truncated) {
    $why = if ($d -and $d.error) { [string]$d.error.message } else { $res.Raw }
    throw "服务端执行失败: $why"
  }
  return ([string]$d.result).Trim()
}

function Invoke-GmServerCode([string]$Code) {
  return Invoke-GmServerExec $Code
}

function Resolve-GmReply([string]$Text, [string]$RequestId) {
  if ($Text.StartsWith("OK")) { return $Text }
  if ($Text.StartsWith("ERROR")) { throw "GM 返回错误: $Text" }
  if (-not $Text.StartsWith("PENDING")) { throw "无法识别的 GM 回执: $Text" }
  $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSec)
  do {
    Start-Sleep -Milliseconds 300
    $Text = Invoke-GmServerCode ("return require('server.main').gm.result('{0}')" -f $RequestId)
    if ($Text.StartsWith("OK")) { return $Text }
    if ($Text.StartsWith("ERROR")) { throw "GM 执行失败: $Text" }
    if (-not $Text.StartsWith("PENDING")) { throw "无法识别的 GM 轮询回执: $Text" }
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "等待 GM 结果超时 ($RequestId): $Text"
}

function Invoke-GmRun([string]$Name, [int]$ArgValue) {
  $id = New-GmHex
  $code = "return require('server.main').gm.run('{0}', {1}, '{2}')" -f $Name, $ArgValue, $id
  return Resolve-GmReply (Invoke-GmServerCode $code) $id
}

function ConvertTo-GmInt([string]$Raw) {
  if ([string]::IsNullOrWhiteSpace($Raw)) { return 0 }
  $text = $Raw.Trim()
  $num = 0
  if (-not [int]::TryParse($text, [ref]$num)) { throw "需要整数值，实际为: '$Raw'" }
  return $num
}

function Invoke-GmRunString([string]$Name, [string]$ArgValue) {
  $id = New-GmHex
  $escaped = $ArgValue.Replace("\", "\\").Replace("'", "\'")
  $code = "return require('server.main').gm.run('$Name', '$escaped', '$id')"
  return Resolve-GmReply (Invoke-GmServerCode $code) $id
}

function Invoke-GmAction([string]$Name, [string]$RawValue) {
  switch ($Name) {
    "status" {
      if (Test-Path -LiteralPath $probePath -PathType Leaf) {
        $text = Invoke-GmServerExec "" $probePath
        if (-not $text.StartsWith("OK")) { throw "状态探针回执异常: $text" }
        return $text
      }
      return Invoke-GmRun "status" 0
    }
    "ready" { return Invoke-GmRun "ready" 0 }
    "speed" { return Invoke-GmRun "speed" (ConvertTo-GmInt $RawValue) }
    "give"  { return Invoke-GmRun "give" (ConvertTo-GmInt $RawValue) }
    "beri"  { return Invoke-GmRun "beri" (ConvertTo-GmInt $RawValue) }
    "hp"    { return Invoke-GmRun "hp" (ConvertTo-GmInt $RawValue) }
    "drop"  { return Invoke-GmRun "drop" (ConvertTo-GmInt $RawValue) }
    "level" { return Invoke-GmRun "level" (ConvertTo-GmInt $RawValue) }
    "build" {
      $list = $RawValue.Trim() -replace '[,\s]+', ','
      if ($list -cnotmatch '^\d+(,\d+)*$') { throw "Build 需要 1..32 的数字逗号列表（如 '10,19'），实际为 '$RawValue'" }
      foreach ($part in $list.Split(',')) {
        $n = 0
        if (-not [int]::TryParse($part, [ref]$n) -or $n -lt 1 -or $n -gt 32) { throw "Build 编号须在 1..32: '$part'" }
      }
      return Invoke-GmRunString "build" $list
    }
    "warp" {
      $coord = if ([string]::IsNullOrWhiteSpace($RawValue)) { "120,60,270" } else { $RawValue.Trim() -replace '\s*,\s*', ',' -replace '\s+', ',' }
      if ($coord -cnotmatch '^-?(?:\d+\.?\d*|\.\d+)(?:,-?(?:\d+\.?\d*|\.\d+)){2}$') {
        throw "Warp 需要 'x,z,heading' 数字格式（允许负数和小数），实际为 '$RawValue'"
      }
      return Invoke-GmRunString "warp" $coord
    }
    default { throw "不支持的 GM 活跃命令: $Name" }
  }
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

function Read-GmLiveScope {
  try {
    $s = Invoke-GmServerCode "local b = require('server.main').profileBridge return tostring(b and b.isolation and b.isolation.testScope)"
    if ($s -cmatch '^m1_contest_gm[0-9a-f]{12}$') { return $s }
  } catch { }
  return $null
}

$stateDir = Join-Path $repo "tmp/gm"
$instanceHash = [Convert]::ToHexString(
  [Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($EditorInstance))).Substring(0, 16).ToLowerInvariant()
$statePath = Join-Path $stateDir "$instanceHash.json"

function Read-GmState {
  if (-not (Test-Path -LiteralPath $statePath -PathType Leaf)) { return $null }
  return Get-Content -LiteralPath $statePath -Raw | ConvertFrom-Json
}

function Confirm-GmExitTrace([string]$Session, [string]$LogFile, [string]$OutDir) {
  if (-not $Session) { throw "缺少 GM 会话编号，无法核对退出 trace" }
  $traceArgs = @("log", "trace", "--play-session", $Session)
  if ($LogFile) { $traceArgs += @("--log-path", $LogFile) }
  $res = Invoke-CliJson -CliArgs $traceArgs
  $trace = $res.Data
  if (-not $trace -or -not $trace.freshness -or -not $trace.summary) { throw "退出 trace 回执无效: $($res.Raw)" }
  if ($OutDir -and (Test-Path -LiteralPath $OutDir -PathType Container)) {
    $trace | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $OutDir "closed-trace.json") -Encoding utf8NoBOM
  }
  if ($trace.freshness.status -ne "FRESH_COMPLETE" -or [int]$trace.summary.errorCount -ne 0 -or [int]$trace.summary.warningCount -ne 0) {
    throw "退出 trace 未通过: freshness=$($trace.freshness.status) error=$($trace.summary.errorCount) warn=$($trace.summary.warningCount)"
  }
  return "FRESH_COMPLETE, error=0, warn=0"
}

function Restore-GmDefault([string]$MapId, [string]$WorkspacePath) {
  $script:suite = [ordered]@{ map = $MapId }
  $oldWs = $env:EGGY_WORKSPACE
  $oldCli = $env:EGGITOR_CLI
  try {
    $env:EGGY_WORKSPACE = $WorkspacePath
    $env:EGGITOR_CLI = $CliPath
    $null = Install-M1Build $repo
  } finally {
    $env:EGGY_WORKSPACE = $oldWs
    $env:EGGITOR_CLI = $oldCli
  }
}

try {
  Push-Location -LiteralPath $repo
  try {
    $bound = Get-GmWorkspace

    if ($actionKey -eq "start") {
      $mapId = Confirm-M1Editor
      if ($mapId -cne $bound.ProjectId) { throw "当前地图 $mapId 与绑定项目 $($bound.ProjectId) 不一致" }
      $scope = "m1_contest_gm" + (New-GmHex 12)
      $outDir = Join-Path $repo ("tmp/gm-" + (New-GmHex 12))
      $stage = [IO.Directory]::CreateTempSubdirectory("gm-stage-").FullName
      $deployAttempted = $false
      $restored = $false
      $oldWsEnv = $env:EGGY_WORKSPACE
      $oldCliEnv = $env:EGGITOR_CLI
      try {
        $env:EGGY_WORKSPACE = $bound.Path
        $env:EGGITOR_CLI = $CliPath
        foreach ($realm in "client", "common", "server") {
          Copy-Item -LiteralPath (Join-Path $repo $realm) -Destination $stage -Recurse
        }
        Set-M1Stage $stage $scope $false
        $script:suite = [ordered]@{ map = $mapId }
        $deployAttempted = $true
        $null = Install-M1Build $stage

        if (-not (Test-Path -LiteralPath $probePath -PathType Leaf)) { throw "缺少服务端探针 $probePath" }
        & pwsh -NoProfile -File (Join-Path $scriptDir "m0_smoke.ps1") -CliPath $CliPath -EditorInstance $EditorInstance `
          -OutDir $outDir -FirstSkill $FirstSkill -KeepPlaying
        if ($LASTEXITCODE -ne 0) { throw "m0_smoke 失败，退出码 $LASTEXITCODE，详见 $outDir/summary.json" }
        $summary = Get-Content -LiteralPath (Join-Path $outDir "summary.json") -Raw | ConvertFrom-Json
        if (-not $summary.all_passed -or -not $summary.play_session) { throw "m0_smoke 摘要未通过: $outDir" }

        $st = Get-GmStatus
        if ($st.in_game_runtime -ne $true -or $st.editor_state -ne "playing" -or
            $st.play_session -cne [string]$summary.play_session -or $st.map_id -cne $mapId) {
          throw "冒烟结束后试玩会话已变化"
        }
        $probeText = Invoke-GmServerExec "" $probePath
        if (-not $probeText.StartsWith("OK")) { throw "注入 gm_probe.lua 失败: $probeText" }
        Invoke-GmSetup $Setup

        New-Item -ItemType Directory -Force -Path $stateDir | Out-Null
        [ordered]@{
          mapId         = $mapId
          scope         = $scope
          playSession   = [string]$st.play_session
          logFile       = [string]$st.log_file
          outDir        = $outDir
          editorInstance = $EditorInstance
          startedAt     = [DateTimeOffset]::Now.ToString("o")
        } | ConvertTo-Json | Set-Content -LiteralPath $statePath -Encoding utf8NoBOM
        Write-Host "OK 已启动 GM 调试局 scope=$scope session=$($st.play_session) 回执=$outDir"
        Write-Host "可直接执行: Status / Ready / Speed 10 / Give 编号 / Beri 万 / Hp 生命 / Level 等级 / Build '10,19' / Warp / Drop 表 / Stop"
      } catch {
        $original = $_.Exception.Message
        $recover = @()
        if ($deployAttempted) {
          try {
            $stNow = Get-GmStatus
            $smokeSummaryPath = Join-Path $outDir "summary.json"
            $smokeSession = if (Test-Path -LiteralPath $smokeSummaryPath) {
              [string](Get-Content -LiteralPath $smokeSummaryPath -Raw | ConvertFrom-Json).play_session
            } else { $null }
            if ($stNow.in_game_runtime) {
              $liveScope = Read-GmLiveScope
              if ($liveScope -eq $scope -or ($smokeSession -and $stNow.play_session -ceq $smokeSession)) {
                Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") | Out-Null
                $null = Wait-GmEditorState "idle"
              } else {
                $recover += "当前试玩会话无法确认为本次 GM 局，未代为停止"
              }
            }
            $stIdle = Get-GmStatus
            if (-not $stIdle.in_game_runtime -and $stIdle.editor_state -ne "idle") {
              $stIdle = Wait-GmEditorState "idle" 30
            }
            if (-not $stIdle.in_game_runtime -and $stIdle.editor_state -eq "idle") {
              Restore-GmDefault $mapId $bound.Path
              $restored = $true
            } else {
              $recover += "编辑器未回到空闲态，未代为恢复部署"
            }
          } catch {
            $recover += "自动恢复未完成: $($_.Exception.Message)（可在空闲后执行 gm.ps1 Stop 重试恢复）"
          }
        }
        throw ($original + $(if ($recover.Count) { "；" + ($recover -join "；") } elseif ($restored) { "（已恢复默认部署）" } else { "" }))
      } finally {
        $env:EGGY_WORKSPACE = $oldWsEnv
        $env:EGGITOR_CLI = $oldCliEnv
        $resolvedStage = (Resolve-Path -LiteralPath $stage -ErrorAction SilentlyContinue).ProviderPath
        if ($resolvedStage -and
            (Split-Path $resolvedStage -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\', '/') -and
            (Split-Path $resolvedStage -Leaf) -like 'gm-stage-*') {
          Remove-Item -LiteralPath $resolvedStage -Recurse -Force -ErrorAction SilentlyContinue
        }
      }
      exit 0
    }

    $st = Get-GmStatus
    if ($st.map_id -cne $bound.ProjectId) { throw "目标实例地图 $($st.map_id) 与绑定项目 $($bound.ProjectId) 不一致" }

    if ($actionKey -eq "stop") {
      $state = Read-GmState
      $session = if ($state) { [string]$state.playSession } else { [string]$st.play_session }
      $logFile = if ($state -and $state.logFile) { [string]$state.logFile } else { [string]$st.log_file }
      $outDir = if ($state -and $state.outDir) { [string]$state.outDir } else { $null }
      $issues = @()
      $deployRestored = $false

      if ($st.in_game_runtime -or $st.editor_state -ne "idle") {
        if ($st.in_game_runtime -or $st.editor_state -eq "playing") {
          $liveScope = Read-GmLiveScope
          if (-not $liveScope) { throw "当前试玩不在 m1_contest_gm 隔离域或尚未就绪，拒绝停止" }
          if ($state -and $state.scope -and $state.scope -cne $liveScope) { throw "当前隔离域 $liveScope 与 GM 记录不符，拒绝停止" }
          if ($state -and $state.playSession -and $state.playSession -cne $st.play_session) {
            throw "当前试玩会话 $($st.play_session) 与 GM 记录 $($state.playSession) 不符，拒绝停止"
          }
          try { $null = Invoke-GmRun "stop" 0 } catch { Write-Warning "释放 GM 监听未完成，继续停止试玩: $($_.Exception.Message)" }
          Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") | Out-Null
          $st = Wait-GmEditorState "idle"
        } else {
          $st = Wait-GmEditorState "idle" 30
        }
      }

      try {
        $traceSummary = Confirm-GmExitTrace $session $logFile $outDir
        Write-Host "退出 trace 通过: $traceSummary"
      } catch {
        $issues += $_.Exception.Message
      }
      try {
        Restore-GmDefault $st.map_id $bound.Path
        $deployRestored = $true
      } catch {
        $issues += "恢复默认部署失败: $($_.Exception.Message)"
      }
      if ($deployRestored) {
        if (Test-Path -LiteralPath $statePath) { Remove-Item -LiteralPath $statePath -Force }
      }
      if ($issues.Count) { throw (($issues -join "；") + $(if ($deployRestored) { "（默认部署已恢复）" } else { "" })) }
      Write-Host "OK 已回到空闲编辑态并恢复默认部署（trace 完整）"
      exit 0
    }

    if ($st.in_game_runtime -ne $true -or $st.editor_state -ne "playing") {
      throw "当前不在试玩中，请先执行 gm.ps1 Start"
    }
    Write-Host (Invoke-GmAction $actionKey $Value)
    exit 0
  } finally {
    Pop-Location
  }
} catch {
  [Console]::Error.WriteLine($_.Exception.Message)
  exit 1
}
