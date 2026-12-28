# 在已启动的单人 PC 试玩中核对 M1-A4 同名通道与补发，复用当前正常入口。
param(
  [string]$EditorInstance = "百人海战大乱斗",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"),
  [string]$OutDir = "tmp/m1-sync",
  [int]$TimeoutSeconds = 15
)

$ErrorActionPreference = "Stop"
. (Join-Path $PSScriptRoot "playtest_workspace.ps1")
$runId = [guid]::NewGuid().ToString("N")
$source = Get-Content -Raw -Encoding UTF8 -LiteralPath (Join-Path $PSScriptRoot "m1_sync_probe.lua")
New-Item -ItemType Directory -Path $OutDir -Force | Out-Null
$reportPath = Join-Path $OutDir "$runId.json"
$probePath = Join-Path $OutDir "$runId.lua"
$report = [ordered]@{
  run_id = $runId
  git_head = git -C $PSScriptRoot rev-parse HEAD
  play_session = $null
  map_id = $null
  preflight = [ordered]@{}
  samples = @()
  passed = $false
}

function Invoke-SyncCli([string[]]$Arguments) {
  $raw = & $CliPath --json --editor-instance $EditorInstance --timeout 60 @Arguments 2>&1 | Out-String
  if ($LASTEXITCODE -ne 0 -or $raw.IndexOf("{") -lt 0) { throw "editor-cli 执行失败 $raw" }
  return $raw.Substring($raw.IndexOf("{")) | ConvertFrom-Json
}

function Confirm-Session {
  $status = Invoke-SyncCli @("status")
  if (-not $status.in_game_runtime -or $status.editor_state -ne "playing" -or -not $status.is_se_mode -or
      $status.map_name -ne "百人海战大乱斗" -or -not $status.map_id -or -not $status.play_session) {
    throw "需要在《百人海战大乱斗》的 SE 正常入口启动单人 PC 试玩"
  }
  if (-not $report.play_session) {
    $report.play_session = $status.play_session
    $report.map_id = $status.map_id
    Confirm-PlaytestWorkspace $status ${function:Invoke-SyncCli} $report.preflight
    $version = & lua -e 'local c=require("common.core.constants"); print(c.PROTOCOL_VERSION); print(c.BUILD_TAG)'
    if ($LASTEXITCODE -ne 0 -or $version.Count -ne 2) { throw "无法读取仓库协议与构建标记" }
    $report.protocol, $report.build = $version
  }
  if ($report.play_session -ne $status.play_session -or $report.map_id -ne $status.map_id) {
    throw "试玩会话或目标地图已经切换，请重新采集"
  }
}

function Read-SyncProbe([string]$Side, [string]$Phase) {
  Confirm-Session
  $source.Replace("__SIDE__", $Side).Replace("__PHASE__", $Phase).Replace("__RUN_ID__", $runId) |
    Set-Content -Encoding utf8NoBOM -LiteralPath $probePath
  $result = Invoke-SyncCli @("exec", "--platform", $Side, "--file", $probePath, "--exec-timeout", "55")
  $line = ([string]$result.result).Trim()
  if (-not $result.success -or $result.result_truncated -or $result.execution_mode -ne "sync_eval" -or
      -not $line.StartsWith("M1_SYNC $Phase run=$runId side=$Side ")) {
    throw "探针回执无效 $Side $Phase $line $($result.error.message)"
  }
  Write-Host $line
  $report.samples += $line
  $report | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -LiteralPath $reportPath
  $fields = @{}
  foreach ($item in $line.Split(" ")) {
    if ($item -match "^([a-zA-Z]+)=(.+)$") { $fields[$Matches[1]] = $Matches[2] }
  }
  foreach ($key in @("listeners", "weapons", "areas", "operation", "request", "entry", "voyage", "build",
                     "runtime", "protocol", "version", "pending", "reason")) {
    if (-not $fields.ContainsKey($key)) { throw "$Side 缺少 $key" }
  }
  if ($fields.listeners -ne "1") { throw "$Side 监听次数异常" }
  if ($fields.protocol -cne $report.protocol -or $fields.build -cne $report.build) {
    throw "$Side 运行中的协议或构建标记与仓库不一致"
  }
  return $fields
}

try {
  $serverStart = Read-SyncProbe "server" "BEGIN"
  $clientStart = Read-SyncProbe "client" "BEGIN"
  if ($clientStart.pending -ne "true" -or $clientStart.operation -eq "nil" -or $clientStart.request -eq "nil") {
    throw "客户端没有成功发起操作及模拟漏发"
  }
  $deadline = [DateTime]::UtcNow.AddSeconds($TimeoutSeconds)
  do {
    Start-Sleep -Milliseconds 600
    $clientEnd = Read-SyncProbe "client" "RESULT"
  } while ($clientEnd.pending -eq "true" -and [DateTime]::UtcNow -lt $deadline)
  $serverEnd = Read-SyncProbe "server" "RESULT"
  Confirm-Session
  foreach ($sample in @($clientStart, $serverEnd, $clientEnd)) {
    foreach ($key in @("entry", "voyage", "protocol", "build")) {
      if ($sample[$key] -ne $serverStart[$key]) { throw "双端 $key 不一致" }
    }
  }
  foreach ($side in @("server", "client")) {
    $before, $after = if ($side -eq "server") { $serverStart, $serverEnd } else { $clientStart, $clientEnd }
    if ($after.runtime -ne $before.runtime -or $after.request -ne $clientStart.request -or
        $after.operation -ne $clientStart.operation -or [int]$after.weapons - [int]$before.weapons -ne 1 -or
        [int]$after.areas - [int]$before.areas -ne 1) {
      throw "$side 运行编号、操作回执或同号补发收包次数异常"
    }
  }
  if ($clientEnd.pending -ne "false" -or $clientEnd.reason -ne "in_harbor" -or $serverEnd.reason -ne "in_harbor" -or
      $serverEnd.version -ne $clientEnd.version -or [int]$clientEnd.version -le [int]$clientStart.version) {
    throw "本人裁定或补发后的版本不一致"
  }
  $report.passed = $true
  Write-Host "M1-A4 通过，回执 $reportPath"
} catch {
  $report.error = $_.Exception.Message
  throw
} finally {
  $report | ConvertTo-Json -Depth 5 | Set-Content -Encoding utf8NoBOM -LiteralPath $reportPath
  if (Test-Path -LiteralPath $probePath) { Remove-Item -LiteralPath $probePath }
}
