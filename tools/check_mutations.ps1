<#
.SYNOPSIS
  三类关键守卫的定向变异门禁（防重、旧包拒绝、账本重放）。
.DESCRIPTION
  在系统临时目录复制最小仓库子集，先用 .busted 的 mutate 任务跑对应行为用例基线，
  再逐一生成变异副本。只有 luac -p 通过且 Busted 出现断言失败、0 error 才算杀除。
  默认固定阈值 100%，存活、基线失败、锚点异常或工具/语法错误均返回非零退出码。
.EXAMPLE
  pwsh -NoProfile -File tools/check_mutations.ps1
#>
[CmdletBinding()]
param(
  [ValidateRange(0.0, 1.0)]
  [double]$Threshold = 1.0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Windows 上的 busted 启动器会按本地代码页读取参数。用 ASCII 标签匹配中文用例。
$mutants = @(
  @{
    Id = 'dedup-input-seq'
    Category = '防重'
    Module = 'server/rules/ship_control.lua'
    Anchor = 'if not newConnection and payload.inputSeq <= ship.lastInputSeq then'
    Replacement = 'if not newConnection and payload.inputSeq < ship.lastInputSeq then'
    Spec = 'tests/unit/se_cannon100/ship_control_test.lua'
    Filter = '#dedup_input_seq'
  },
  @{
    Id = 'reject-stale-connection'
    Category = '旧包拒绝'
    Module = 'server/rules/ship_control.lua'
    Anchor = 'if payload.connectionEpoch < ship.lastInputEpoch then'
    Replacement = 'if false and payload.connectionEpoch < ship.lastInputEpoch then'
    Spec = 'tests/unit/se_cannon100/ship_control_test.lua'
    Filter = '#reject_stale_connection'
  },
  @{
    Id = 'ledger-idempotent-replay'
    Category = '账本重放'
    Module = 'server/rules/profile_store.lua'
    Anchor = "  local opId = params.opId`n  if is_non_empty_string(opId) and draft.processedOps[opId] ~= nil then"
    Replacement = "  local opId = params.opId`n  if false and is_non_empty_string(opId) and draft.processedOps[opId] ~= nil then"
    Spec = 'tests/unit/se_cannon100/integration/profile_store_test.lua'
    Filter = '#ledger_idempotent_replay'
  }
)

function Get-LiteralCount {
  param([string]$Text, [string]$Value)
  return [regex]::Matches($Text, [regex]::Escape($Value)).Count
}

function Write-Utf8NoBom {
  param([string]$Path, [string]$Text)
  $encoding = New-Object System.Text.UTF8Encoding($false)
  [System.IO.File]::WriteAllText($Path, $Text, $encoding)
}

function Invoke-BehaviorCase {
  param(
    [string]$SandboxRoot,
    [string]$BustedPath,
    [string]$Spec,
    [string]$Filter
  )

  $bustedArgs = @('--run=mutate', '--output=plainTerminal', "--filter=$Filter", $Spec)
  $stopwatch = [System.Diagnostics.Stopwatch]::StartNew()
  $previousPreference = $ErrorActionPreference
  Push-Location $SandboxRoot
  try {
    $ErrorActionPreference = 'Continue'
    $raw = & $BustedPath @bustedArgs 2>&1
    $exitCode = $LASTEXITCODE
  } finally {
    $ErrorActionPreference = $previousPreference
    Pop-Location
    $stopwatch.Stop()
  }

  $output = ($raw | ForEach-Object { $_.ToString() }) -join "`n"
  $pattern = '(\d+)\s+success\w*\s*/\s*(\d+)\s+failure\w*\s*/\s*(\d+)\s+error\w*\s*/\s*(\d+)\s+pending'
  $summaries = [regex]::Matches($output, $pattern)
  if ($summaries.Count -eq 0) {
    return @{
      SummaryFound = $false
      ExitCode = $exitCode
      Successes = 0
      Failures = 0
      Errors = 0
      Seconds = $stopwatch.Elapsed.TotalSeconds
      Output = $output
    }
  }

  $summary = $summaries[$summaries.Count - 1]
  return @{
    SummaryFound = $true
    ExitCode = $exitCode
    Successes = [int]$summary.Groups[1].Value
    Failures = [int]$summary.Groups[2].Value
    Errors = [int]$summary.Groups[3].Value
    Seconds = $stopwatch.Elapsed.TotalSeconds
    Output = $output
  }
}

function Format-SummaryLine {
  param([hashtable]$Result)
  return "exit=$($Result.ExitCode) success=$($Result.Successes) failures=$($Result.Failures) errors=$($Result.Errors) seconds=$('{0:F2}' -f $Result.Seconds)"
}

$repoRoot = (Resolve-Path (Join-Path $PSScriptRoot '..')).Path
$sandbox = $null
$exitCode = 0
$savedEnv = @{}
$envNames = @('LUA_PATH', 'LUA_PATH_5_4', 'LUA_INIT', 'LUA_INIT_5_4')

try {
  $bustedCommand = Get-Command busted -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  $luacCommand = Get-Command luac -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  if (-not $bustedCommand -or -not $luacCommand) {
    throw '找不到 busted 或 luac，请先配置仓库固定 Lua 5.4 / LuaRocks 工具链 PATH'
  }
  $bustedPath = $bustedCommand.Source
  $luacPath = $luacCommand.Source

  $qualityPath = Join-Path $repoRoot 'uml-quality.json'
  $quality = Get-Content -LiteralPath $qualityPath -Raw -Encoding UTF8 | ConvertFrom-Json
  $dryerOptions = @($quality.standardTools.dryerOptions)
  $dryerThreshold = 'unknown'
  for ($i = 0; $i -lt $dryerOptions.Count - 1; $i++) {
    if ($dryerOptions[$i] -eq '--threshold') { $dryerThreshold = [string]$dryerOptions[$i + 1] }
  }

  $utf8 = New-Object System.Text.UTF8Encoding($false)
  $originals = @{}
  $modules = @($mutants | ForEach-Object { $_.Module } | Sort-Object -Unique)
  foreach ($module in $modules) {
    $path = Join-Path $repoRoot $module
    if (-not (Test-Path -LiteralPath $path -PathType Leaf)) {
      throw "目标模块不存在: $module"
    }
    $originals[$module] = [System.IO.File]::ReadAllText($path, $utf8)
  }

  foreach ($mutant in $mutants) {
    $specPath = Join-Path $repoRoot $mutant.Spec
    if (-not (Test-Path -LiteralPath $specPath -PathType Leaf)) {
      throw "行为用例不存在: $($mutant.Spec)"
    }
    $count = Get-LiteralCount $originals[$mutant.Module] $mutant.Anchor
    if ($count -ne 1) {
      throw "锚点必须恰好匹配 1 次（实际 $count 次）: $($mutant.Id) $($mutant.Module)"
    }
  }

  $tempBase = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
  $sandbox = Join-Path $tempBase ('se-cannon100-mutate-' + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $sandbox -Force | Out-Null
  foreach ($item in @('.busted', 'AGENTS.md', 'common', 'server', 'tests')) {
    Copy-Item -LiteralPath (Join-Path $repoRoot $item) -Destination $sandbox -Recurse -Force
  }

  foreach ($name in $envNames) {
    $savedEnv[$name] = [Environment]::GetEnvironmentVariable($name, 'Process')
    [Environment]::SetEnvironmentVariable($name, $null, 'Process')
  }

  Write-Output ("MUTATION_GATE task=busted:mutate fixed_count={0} threshold={1}% uml_quality_dryer_threshold={2}" -f `
      $mutants.Count, ($Threshold * 100).ToString('0.##'), $dryerThreshold)

  $baselineTotalSeconds = 0.0
  foreach ($mutant in $mutants) {
    $result = Invoke-BehaviorCase $sandbox $bustedPath $mutant.Spec $mutant.Filter
    $baselineTotalSeconds += $result.Seconds
    $line = "BASELINE id=$($mutant.Id) $(Format-SummaryLine $result)"
    Write-Output $line
    if (-not $result.SummaryFound -or $result.ExitCode -ne 0 -or $result.Successes -lt 1 -or $result.Failures -ne 0 -or $result.Errors -ne 0) {
      Write-Output $result.Output
      throw "基线未通过: $($mutant.Id)"
    }
  }

  $killed = 0
  $mutationTotalSeconds = 0.0
  foreach ($mutant in $mutants) {
    $modulePath = Join-Path $sandbox $mutant.Module
    $mutatedText = $originals[$mutant.Module].Replace($mutant.Anchor, $mutant.Replacement)
    Write-Utf8NoBom $modulePath $mutatedText

    $previousPreference = $ErrorActionPreference
    try {
      $ErrorActionPreference = 'Continue'
      $syntaxOutput = & $luacPath -p $modulePath 2>&1
      $syntaxCode = $LASTEXITCODE
    } finally {
      $ErrorActionPreference = $previousPreference
    }
    if ($syntaxCode -ne 0) {
      Write-Output (($syntaxOutput | ForEach-Object { $_.ToString() }) -join "`n")
      throw "变异产生语法错误，不计杀除: $($mutant.Id)"
    }

    $result = Invoke-BehaviorCase $sandbox $bustedPath $mutant.Spec $mutant.Filter
    Write-Utf8NoBom $modulePath $originals[$mutant.Module]
    $mutationTotalSeconds += $result.Seconds

    $status = 'INVALID'
    if ($result.SummaryFound -and $result.ExitCode -eq 0 -and $result.Successes -ge 1 -and $result.Failures -eq 0 -and $result.Errors -eq 0) {
      $status = 'SURVIVED'
    } elseif ($result.SummaryFound -and $result.ExitCode -ne 0 -and $result.Failures -gt 0 -and $result.Errors -eq 0) {
      $status = 'KILLED'
      $killed++
    }

    Write-Output ("MUTANT id={0} category={1} module={2} threshold={3}% status={4} {5}" -f `
        $mutant.Id, $mutant.Category, $mutant.Module, ($Threshold * 100).ToString('0.##'), $status, (Format-SummaryLine $result))
    if ($status -eq 'INVALID') {
      Write-Output $result.Output
      throw "变异运行出现工具错误、运行时 error 或无有效汇总，不计杀除: $($mutant.Id)"
    }
  }

  $total = $mutants.Count
  $killRate = if ($total -gt 0) { [double]$killed / [double]$total } else { 0.0 }
  $passed = $killed -eq $total -and $killRate -ge $Threshold
  $killRateText = ($killRate * 100).ToString('0.00', [System.Globalization.CultureInfo]::InvariantCulture) + '%'
  Write-Output ("SUMMARY killed={0}/{1} kill_rate={2} threshold={3:P2} baseline_seconds={4:F2} mutation_seconds={5:F2} result={6}" -f `
      $killed, $total, $killRateText, $Threshold, $baselineTotalSeconds, $mutationTotalSeconds, $(if ($passed) { 'PASS' } else { 'FAIL' }))
  if (-not $passed) { $exitCode = 1 }
} catch {
  Write-Output ("ERROR: " + $_.Exception.Message)
  $exitCode = 2
} finally {
  foreach ($name in $envNames) {
    if ($savedEnv.ContainsKey($name)) {
      [Environment]::SetEnvironmentVariable($name, $savedEnv[$name], 'Process')
    }
  }
  if ($sandbox -and (Test-Path -LiteralPath $sandbox)) {
    $resolvedSandbox = (Resolve-Path -LiteralPath $sandbox).Path
    $tempBase = [System.IO.Path]::GetFullPath([System.IO.Path]::GetTempPath())
    if ($resolvedSandbox.StartsWith($tempBase, [System.StringComparison]::OrdinalIgnoreCase) -and
        (Split-Path $resolvedSandbox -Leaf).StartsWith('se-cannon100-mutate-')) {
      Remove-Item -LiteralPath $resolvedSandbox -Recurse -Force -ErrorAction SilentlyContinue
    }
  }
}

exit $exitCode
