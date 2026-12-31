# 只记录绑定项目与差异数，宿主绝对路径仅用于本次 CLI 调用。
function Confirm-PlaytestWorkspace($Status, [scriptblock]$ReadCli, $Preflight) {
  $Preflight.passed = $false
  $workspace = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
  if ($LASTEXITCODE -ne 0) { throw "请在仓库根运行并绑定 SE 宿主" }
  $project = Get-Content -LiteralPath (Join-Path $workspace "eggy.json") -Raw | ConvertFrom-Json
  $Preflight.projectID = $project.projectID
  if (-not $project.projectID -or $project.projectID -ne $Status.map_id -or -not $Status.is_se_mode) {
    throw "试玩目标与绑定的 SE 地图不一致"
  }
  $diff = (& $ReadCli @("code", "diff", "--workspace", $workspace)).data.changelist
  if (-not $diff -or -not $diff.PSObject.Properties.Name) { throw "未收到绑定宿主与编辑器的代码差异清单" }
  $Preflight.codeDiff = [ordered]@{
    differs = $diff.differs.Count
    'only-on-map' = $diff.'only-on-map'.Count
    'only-local' = $diff.'only-local'.Count
  }
  if ($Preflight.codeDiff.Values -gt 0) { throw "请先核对绑定宿主与编辑器的代码差异" }
  $Preflight.passed = $true
}

function Confirm-PlaytestExit($Idle, [string]$LogPath) {
  $trace = (Invoke-CliJson @("log", "trace", "--play-session", $report.play_session, "--log-path", $LogPath,
    "--max-bytes", "16777216")).Data
  $trace | ConvertTo-Json -Depth 10 | Set-Content -LiteralPath (Join-Path $OutDir "closed-trace.json") -Encoding utf8NoBOM
  $report.exitCheck = [ordered]@{
    trace = $trace.freshness.status
    errors = $trace.summary.errorCount
    warnings = $trace.summary.warningCount
    dirty = (Invoke-CliJson @("map", "dirty")).Data.dirty
  }
  Confirm-PlaytestWorkspace $Idle { param($cliArgs) (Invoke-CliJson -CliArgs $cliArgs).Data } $report.exitCheck
  if ($trace.freshness.status -ne "FRESH_COMPLETE" -or $trace.summary.errorCount -ne 0 -or
      $trace.summary.warningCount -ne 0 -or $report.exitCheck.dirty -ne $false) {
    throw "退出后日志未收全、存在异常或地图未保存"
  }
}
