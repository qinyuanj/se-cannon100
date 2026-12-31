# M4-C2（#87）定向故障恢复与发布审计入口。缺省 dry-run 零写入，-Apply -TestGate 才使用临时隔离 Stage 实机采集。
param(
  [ValidateSet("all", "capacity_rotation", "disconnect_takeover", "lease_late_write", "shutdown_abrupt", "normal_entry", "compat_config_commerce_telemetry")]
  [string]$Drill = "all",
  [string]$EditorInstance = "百人海战大乱斗",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [string]$OutDir = "tmp/m4-fault-audit",
  [switch]$Apply,
  [switch]$TestGate,
  [switch]$SelfTest,
  [switch]$WriteChecklist,
  [string]$SummaryPath = "",
  [string]$ChecklistPath = ""
)

$ErrorActionPreference = "Stop"
$utf8 = [System.Text.UTF8Encoding]::new($false)
[Console]::OutputEncoding = $utf8
$OutputEncoding = $utf8
$repo = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
if ((Get-Location).ProviderPath -ne $repo) { throw "请在仓库根运行" }
$allDrills = @(
  "capacity_rotation",
  "disconnect_takeover",
  "lease_late_write",
  "shutdown_abrupt",
  "normal_entry",
  "compat_config_commerce_telemetry"
)
$placeholderWorkspace = "D:/path/to/LuaSource_<你的地图名>"

function Get-ReleaseInfo {
  $json = & lua -e "local r=require('common.domain.release_manifest'); local v=r.get_versions(); v.fingerprint=r.fingerprint(v); print(require('dkjson').encode(v))"
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($json)) { throw "读取 release_manifest 版本失败" }
  return ($json | ConvertFrom-Json)
}

function Build-StageMainText([string]$Source, [string]$Scope) {
  if ($Scope -cnotmatch '^m4_fault_audit_[a-z0-9]+$' -or $Scope.Length -gt 50) { throw "隔离域无效 $Scope" }
  $modeAnchor = 'local TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE'
  $botAnchor = 'local LOCAL_BOT_AUTO_MODE = "autonomous"'
  $scopeAnchor = @'
local storageScope = runtime.resolve_storage_scope({
  mode = TEST_GATE_MODE,
  isStudio = bootContext.isStudio,
  hostIdentity = bootContext.hostIdentity,
})
'@
  $bridgeAnchor = @'
local profileBridge = datastore_bridge.new({
  bootContext = bootContext,
  storageScope = storageScope,
})
'@
  foreach ($anchor in $modeAnchor, $botAnchor, $scopeAnchor, $bridgeAnchor) {
    if (-not $Source.Contains($anchor)) { throw "server/main.lua 缺少默认入口锚点: $anchor" }
  }
  $isolatedScope = @"
assert(game:GetService("RunService"):IsStudio(), "m4 fault audit requires Studio")
local storageScope = {
  mode = TEST_GATE_MODE,
  production = false,
  environment = "studio_test",
  testScope = "$Scope",
  dataStoreName = "se_cannon100_m0_profiles",
  reason = "m4_fault_audit_isolation",
}
"@
  $guardedBridge = @"
assert(storageScope.testScope:match("^m4_fault_audit_%w+$"))
$bridgeAnchor
"@
  $result = $Source.Replace($modeAnchor, 'local TEST_GATE_MODE = "test"')
  $result = $result.Replace($botAnchor, 'local LOCAL_BOT_AUTO_MODE = "manual"')
  $result = $result.Replace($scopeAnchor, $isolatedScope)
  $result = $result.Replace($bridgeAnchor, $guardedBridge)
  return $result
}

function ConvertTo-EvidenceRef([string]$Path) {
  if ([string]::IsNullOrWhiteSpace($Path)) { return "summary.json" }
  $normalized = $Path.Replace('\', '/')
  if ($normalized -match '^[A-Za-z]:/' -or $normalized.StartsWith('/')) {
    return [IO.Path]::GetFileName($Path)
  }
  return $normalized
}

function Format-MetricCell($Metrics) {
  if ($null -eq $Metrics) { return "-" }
  try {
    $text = ($Metrics | ConvertTo-Json -Depth 8 -Compress)
  } catch {
    $text = [string]$Metrics
  }
  $text = ($text -replace '\|', '\|') -replace '\s+', ' '
  if ($text.Length -gt 220) { $text = $text.Substring(0, 217) + "..." }
  return $text
}

function Get-ChecklistMarkdown($Summary, [string]$SummaryRef = "summary.json") {
  $release = $Summary.release
  if ($null -eq $release) { $release = Get-ReleaseInfo }
  $versions = if ($release.versions) { $release.versions } else { $release }
  $fingerprint = if ($release.fingerprint) { $release.fingerprint } elseif ($versions.fingerprint) { $versions.fingerprint } else { "release_manifest" }
  $drills = @($Summary.drills)
  $summaryRef = ConvertTo-EvidenceRef $SummaryRef
  $playSession = if ($Summary.play_session) { [string]$Summary.play_session } else { "missing" }
  $runtime = $Summary.runtime
  $runId = "missing"
  $build = [string]$versions.build
  $protocol = [string]$versions.protocol
  if ($runtime) {
    if ($runtime.runId) { $runId = [string]$runtime.runId }
    elseif ($runtime.server -and $runtime.server.runId) { $runId = [string]$runtime.server.runId }
    if ($runtime.build) { $build = [string]$runtime.build }
    if ($runtime.protocol) { $protocol = [string]$runtime.protocol }
  }
  $trace = $Summary.log_trace
  $traceFreshness = if ($trace -and $trace.freshness) { [string]$trace.freshness } else { "missing" }
  $traceErrors = if ($trace -and $null -ne $trace.errorCount) { [string]$trace.errorCount } else { "missing" }
  $traceWarnings = if ($trace -and $null -ne $trace.warningCount) { [string]$trace.warningCount } else { "missing" }
  $diffAfter = $Summary.code_diff_after
  $diffText = if ($diffAfter) { "$($diffAfter.differs)/$($diffAfter.'only-on-map')/$($diffAfter.'only-local')" } else { "missing" }
  $scope = if ($Summary.scope) { [string]$Summary.scope } else { "m4_fault_audit_unknown" }
  $lines = [Collections.Generic.List[string]]::new()
  $lines.Add("# M4 发布前检查表（#87 实机回执）")
  $lines.Add("")
  $lines.Add("本表由 ``tools/e2e/m4_fault_and_audit.ps1`` 从已验证的机器回执生成；仅记录真实执行结果，平台与人工验收保持 pending。")
  $lines.Add("")
  $lines.Add("## 固定候选版本（release_manifest）")
  $lines.Add("- 地图：``$($versions.map)``")
  $lines.Add("- 预设：``$($versions.preset)``")
  $lines.Add("- 构建 / 协议：``$build`` / ``$protocol``")
  $lines.Add("- 策划表指纹：``$($versions.design)``")
  $lines.Add("- 主档格式：``$($versions.profileSchema)``")
  $lines.Add("- 商品目录：``$($versions.catalog)``")
  $lines.Add("- 清单指纹：``$fingerprint``")
  $lines.Add("")
  $lines.Add("## 机器证据与运行态回执")
  $lines.Add("- 汇总回执：``$summaryRef``（``summary.json``）")
  $lines.Add("- 隔离作用域：``$scope``，``TEST_GATE_MODE=`"test`"``，无 ``boot_context`` shim")
  $lines.Add("- 试玩会话 / 服务端运行号：``$playSession`` / ``$runId``")
  $lines.Add("- 绑定宿主工作区：``$placeholderWorkspace``")
  $lines.Add("- 退出日志：``log trace --max-bytes 16777216`` freshness=``$traceFreshness``，errorCount=``$traceErrors``，warningCount=``$traceWarnings``（``closed-trace.json``）")
  $lines.Add("- 修复后宿主代码差异：``$diffText``（differs/only-on-map/only-local，``code-diff-after.json``）")
  $lines.Add("- 推送审阅证据：``push-dry-run.txt``、``push.json``、``drill-result.json``")
  $lines.Add("")
  $lines.Add("## 定向演练结果（#87）")
  $lines.Add("| 演练 | 结果 | 耗时(s) | 关键指标 |")
  $lines.Add("| --- | --- | ---: | --- |")
  foreach ($drill in $drills) {
    $status = if ($drill.ok -eq $true) { "PASS" } else { "FAIL" }
    $duration = if ($null -ne $drill.durationSeconds) { [string]$drill.durationSeconds } else { "-" }
    $lines.Add("| ``$($drill.id)`` | $status | $duration | $(Format-MetricCell $drill.metrics) |")
  }
  $lines.Add("")
  $lines.Add("## 已验证清单")
  foreach ($drill in $drills) {
    if ($drill.ok -eq $true) {
      $lines.Add("- [x] ``$($drill.id)`` 在隔离测试作用域通过")
    } else {
      $lines.Add("- [ ] ``$($drill.id)`` 未通过，需用 ``-Drill $($drill.id)`` 定向重跑")
    }
  }
  $lines.Add("- [x] 24 项商品目录对账、300 钻石 5 动作修复重放与机器人埋点隔离已由机器回执核对")
  $lines.Add("")
  $lines.Add("## 平台与人工待办（platform-pending）")
  $lines.Add("- [ ] ``platform-pending`` 真实平台扣款、支付回调、补发到账与 24 项商品人工可售/审核状态回执。")
  $lines.Add("- [ ] ``platform-pending`` 线上同服 100 人容量、真实跨服租约接管与正式作用域发布核实。")
  $lines.Add("- [ ] ``platform-pending`` 关测后正式作用域正常入口复走，并留存 PC 战斗节奏、打击感、操作手感三项签收。")
  $lines.Add("- [ ] ``platform-pending`` 移动端帧率/内存/交互与 1920×1080 原始视口实拍目视签收。")
  $lines.Add("- [ ] ``platform-pending`` 地图与 24 项商品同版提交审核、平台可见状态登记与发布归档。")
  $lines.Add("")
  return ($lines -join "`n")
}

function Test-SummaryVerified($Summary) {
  if ($null -eq $Summary) { return $false }
  if ($Summary.all_passed -ne $true) { return $false }
  if ($Summary.offline -ne $false) { return $false }
  if ($Summary.mode -and $Summary.mode -cne "live") { return $false }
  if ($Summary.complete_suite -eq $false) { return $false }
  $drills = @($Summary.drills)
  if ($drills.Count -eq 0) { return $false }
  foreach ($drill in $drills) {
    if ($null -eq $drill -or $drill.ok -ne $true) { return $false }
  }
  return $true
}

function Invoke-SelfTest {
  $checks = [Collections.Generic.List[object]]::new()
  function Add-SelfCheck([string]$Id, [bool]$Ok, [string]$Detail = "") {
    $checks.Add([ordered]@{ id = $Id; ok = $Ok; detail = $Detail })
  }
  $command = Get-Command -Name $PSCommandPath
  $drillAttr = @($command.Parameters["Drill"].Attributes | Where-Object { $_ -is [Management.Automation.ValidateSetAttribute] })
  $drillValues = if ($drillAttr.Count -gt 0) { @($drillAttr[0].ValidValues) } else { @() }
  $expectedValues = @("all") + $allDrills
  $missing = @($expectedValues | Where-Object { $_ -notin $drillValues })
  Add-SelfCheck "drill_parameter" ($drillAttr.Count -eq 1 -and $drillValues.Count -eq $expectedValues.Count -and
    $missing.Count -eq 0 -and $Drill -eq "all") ($drillValues -join ",")

  $probePath = Join-Path $repo "tools/e2e/m4_fault_and_audit_probe.lua"
  $probeText = Get-Content -Raw -Encoding utf8 -LiteralPath $probePath
  $probeIdsOk = $true
  foreach ($id in $allDrills) { if (-not $probeText.Contains("`"$id`"")) { $probeIdsOk = $false } }
  Add-SelfCheck "probe_has_six_drills" $probeIdsOk "tools/e2e/m4_fault_and_audit_probe.lua"

  $release = Get-ReleaseInfo
  $mainText = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $repo "server/main.lua")
  $staged = Build-StageMainText $mainText "m4_fault_audit_selftest"
  $stageOk = $staged.Contains('local TEST_GATE_MODE = "test"') -and $staged.Contains('testScope = "m4_fault_audit_selftest"') -and
    $staged.Contains("production = false") -and $staged.Contains('environment = "studio_test"') -and
    $staged.Contains('local LOCAL_BOT_AUTO_MODE = "manual"') -and $staged.Contains('require("server.host.boot_context")') -and
    -not $staged.Contains("boot_context_shim") -and -not $staged.Contains("local boot_context = {")
  Add-SelfCheck "stage_isolation_without_boot_context_shim" $stageOk "temporary stage patch only"

  $fixture = [ordered]@{
    issue = 87; phase = "complete"; mode = "live"; offline = $false; all_passed = $true; complete_suite = $true
    scope = "m4_fault_audit_selftest"; play_session = "selftest-session"
    runtime = [ordered]@{ runId = "srv-selftest"; build = [string]$release.build; protocol = [int]$release.protocol }
    release = [ordered]@{ manifest = "release_manifest"; versions = $release; fingerprint = $release.fingerprint }
    code_diff_after = [ordered]@{ differs = 0; "only-on-map" = 0; "only-local" = 0; unchanged = 1 }
    log_trace = [ordered]@{ freshness = "FRESH_COMPLETE"; errorCount = 0; warningCount = 0; max_bytes = 16777216 }
    drills = @($allDrills | ForEach-Object { [ordered]@{ id = $_; ok = $true; durationSeconds = 0.01; metrics = @{ ok = $true } } })
  }
  $markdown = Get-ChecklistMarkdown $fixture "tmp/m4-fault-audit/summary.json"
  $renderOk = $markdown.Contains($placeholderWorkspace) -and $markdown.Contains("platform-pending") -and
    $markdown.Contains("release_manifest") -and $markdown.Contains("summary.json") -and
    $markdown.Contains("closed-trace.json") -and $markdown.Contains("code-diff-after.json") -and
    -not $markdown.Contains("se-cannon100-wt") -and -not $markdown.Contains($repo)
  Add-SelfCheck "checklist_render" $renderOk "placeholder and pending contract"
  $badSummary = [pscustomobject]@{ all_passed = $false; offline = $false; drills = @() }
  Add-SelfCheck "rejects_unverified_summary" (-not (Test-SummaryVerified $badSummary)) "failed summary is not renderable"
  Add-SelfCheck "dry_run_contract" ($true -and -not $Apply -and -not $WriteChecklist -and $Drill -eq "all") "plan zero writes"
  $cleanPush = [pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $true; deletions_skipped = @(); deletions_protected = @() } }
  }
  $skippedDeletePush = [pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $true; deletions_skipped = @("server/old.lua"); deletions_protected = @() } }
  }
  $protectedDeletePush = [pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $true; deletions_skipped = @(); deletions_protected = @("server/_trigger/a.lua") } }
  }
  $notDryPush = [pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $false; deletions_skipped = @(); deletions_protected = @() } }
  }
  $cleanApplyPush = [pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $false; deletions_skipped = @(); deletions_protected = @() } }
  }
  $missingGuardPush = [pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{ ok = $true; data = [pscustomobject]@{ dry_run = $true } }
  }
  $noPayloadPush = [pscustomobject]@{
    ExitCode = 0
    Data = [pscustomobject]@{ ok = $true; data = $null }
  }
  $failedPush = [pscustomobject]@{
    ExitCode = 1
    Data = [pscustomobject]@{ ok = $false; data = [pscustomobject]@{ dry_run = $true; deletions_skipped = @(); deletions_protected = @() } }
  }
  Add-SelfCheck "push_receipt_accepts_clean_dry_run" (Test-CodePushReceipt $cleanPush -DryRun) "dry_run=true and no deletion leftovers"
  Add-SelfCheck "push_receipt_accepts_clean_apply" (Test-CodePushReceipt $cleanApplyPush) "dry_run=false and no deletion leftovers"
  Add-SelfCheck "push_receipt_rejects_skipped_deletes" (-not (Test-CodePushReceipt $skippedDeletePush -DryRun)) "deletions_skipped must be empty"
  Add-SelfCheck "push_receipt_rejects_protected_deletes" (-not (Test-CodePushReceipt $protectedDeletePush -DryRun)) "deletions_protected must be empty"
  Add-SelfCheck "push_receipt_requires_dry_run_flag" (-not (Test-CodePushReceipt $notDryPush -DryRun)) "dry-run evidence must be a dry run"
  Add-SelfCheck "push_receipt_rejects_dry_run_for_apply" (-not (Test-CodePushReceipt $cleanPush)) "apply evidence must not be a dry run"
  Add-SelfCheck "push_receipt_rejects_missing_guard_fields" (-not (Test-CodePushReceipt $missingGuardPush -DryRun)) "deletion guard fields must be present"
  Add-SelfCheck "push_receipt_rejects_missing_payload" (-not (Test-CodePushReceipt $noPayloadPush -DryRun)) "data payload must be present"
  Add-SelfCheck "push_receipt_rejects_failed_exit" (-not (Test-CodePushReceipt $failedPush)) "non-zero exit or ok=false rejected"
  $failed = @($checks | Where-Object { -not $_.ok })
  return [ordered]@{
    issue = 87; phase = "selftest"; all_passed = ($failed.Count -eq 0); writes = 0
    checks = @($checks); checklistMarkdown = $markdown
  }
}

function Write-ChecklistFromSummary([string]$InputSummaryPath, [string]$OutputChecklistPath) {
  if (-not (Test-Path -LiteralPath $InputSummaryPath)) { throw "找不到 summary.json: $InputSummaryPath" }
  $summary = Get-Content -Raw -Encoding utf8 -LiteralPath $InputSummaryPath | ConvertFrom-Json
  if (-not (Test-SummaryVerified $summary)) { throw "summary.json 未通过验证（需要 live 且全部演练通过），拒绝写入发布检查表" }
  $markdown = Get-ChecklistMarkdown $summary ([IO.Path]::GetFileName($InputSummaryPath))
  $parent = Split-Path -Parent $OutputChecklistPath
  if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
  [IO.File]::WriteAllText($OutputChecklistPath, $markdown, [Text.UTF8Encoding]::new($false))
  return [ordered]@{ phase = "checklist"; writes = 1; checklist = [IO.Path]::GetFileName($OutputChecklistPath); all_passed = $true }
}

function Invoke-CliRaw {
  param([string[]]$CliArgs, [switch]$Json, [switch]$AllowFail, [string]$WorkingDirectory = $repo)
  $all = @()
  if ($Json) { $all += "--json" }
  $all += @("--timeout", "60")
  if ($EditorInstance -ne "") { $all += @("--editor-instance", $EditorInstance) }
  $all += $CliArgs
  Push-Location -LiteralPath $WorkingDirectory
  try {
    $raw = & $CliPath @all 2>&1 | Out-String
    $code = $LASTEXITCODE
  } finally {
    Pop-Location
  }
  if (-not $AllowFail -and $code -ne 0) { throw "editor-cli failed (exit=$code): $($CliArgs -join ' ')`n$raw" }
  return [pscustomobject]@{ ExitCode = $code; Raw = $raw }
}

function Invoke-CliJson {
  param([string[]]$CliArgs, [switch]$AllowFail, [string]$WorkingDirectory = $repo)
  $res = Invoke-CliRaw -CliArgs $CliArgs -Json -AllowFail:$AllowFail -WorkingDirectory $WorkingDirectory
  $parsed = $null
  $start = $res.Raw.IndexOf("{")
  if ($start -ge 0) {
    try { $parsed = $res.Raw.Substring($start) | ConvertFrom-Json } catch { $parsed = $null }
  }
  return [pscustomobject]@{ ExitCode = $res.ExitCode; Raw = $res.Raw; Data = $parsed }
}

function Get-ChangelistCounts($DiffEnvelope) {
  $cl = $null
  if ($DiffEnvelope) {
    if ($DiffEnvelope.data -and $DiffEnvelope.data.changelist) { $cl = $DiffEnvelope.data.changelist }
    elseif ($DiffEnvelope.changelist) { $cl = $DiffEnvelope.changelist }
  }
  if ($null -eq $cl) { throw "code diff 缺少 changelist" }
  return [ordered]@{
    differs = @($cl.differs).Count
    "only-on-map" = @($cl.'only-on-map').Count
    "only-local" = @($cl.'only-local').Count
    unchanged = if ($null -ne $cl.unchanged) { [int]$cl.unchanged } else { 0 }
  }
}

function Test-ZeroDiff($Counts) {
  return ($Counts.differs -eq 0 -and $Counts.'only-on-map' -eq 0 -and $Counts.'only-local' -eq 0)
}

function Test-EmptyReceiptValue($Value) {
  if ($null -eq $Value) { return $true }
  if ($Value -is [string]) { return $Value.Length -eq 0 }
  if ($Value -is [System.Collections.IDictionary]) { return $Value.Count -eq 0 }
  if ($Value -is [System.Collections.IEnumerable]) { return @($Value).Count -eq 0 }
  if ($Value -is [System.Management.Automation.PSCustomObject]) {
    return @($Value.PSObject.Properties).Count -eq 0
  }
  return $false
}

function Test-CodePushReceipt {
  param($Response, [switch]$DryRun)
  if (-not $Response -or $Response.ExitCode -ne 0) { return $false }
  $envelope = $Response.Data
  if (-not $envelope -or $envelope.ok -ne $true -or -not $envelope.data) { return $false }
  $payload = $envelope.data
  if ($DryRun -and $payload.dry_run -ne $true) { return $false }
  if (-not $DryRun -and $payload.dry_run -ne $false) { return $false }
  $isDictionary = $payload -is [System.Collections.IDictionary]
  $propertyNames = if ($isDictionary) { @($payload.Keys) } else { @($payload.PSObject.Properties.Name) }
  foreach ($key in @("deletions_skipped", "deletions_protected")) {
    if ($propertyNames -notcontains $key) { return $false }
    $value = if ($isDictionary) { $payload[$key] } else { $payload.$key }
    if (-not (Test-EmptyReceiptValue $value)) { return $false }
  }
  return $true
}

function Enter-HostEditorLock {
  $mutex = [System.Threading.Mutex]::new($false, "Local\SeCannon100.HostEditor")
  $acquired = $false
  try {
    $acquired = $mutex.WaitOne(0)
  } catch [System.Threading.AbandonedMutexException] {
    $acquired = $true
  }
  if (-not $acquired) {
    $mutex.Dispose()
    throw "HOST_EDITOR_LOCK 被其他任务占用，拒绝并发操作绑定宿主编辑器"
  }
  return $mutex
}

function Get-CodeDiff([string]$SourceDir, [string]$Workspace) {
  $res = Invoke-CliJson -CliArgs @("code", "diff", "--workspace", $Workspace) -WorkingDirectory $SourceDir
  return [pscustomobject]@{ Data = $res.Data; Raw = $res.Raw; Counts = (Get-ChangelistCounts $res.Data) }
}

function Get-EditorStatus {
  $deadline = [DateTime]::UtcNow.AddSeconds(180)
  do {
    $res = Invoke-CliJson -CliArgs @("status") -AllowFail
    if ($res.ExitCode -eq 0 -and $res.Data) { return $res.Data }
    if ($res.Raw -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR|RPC_ERROR|main thread busy|-32011" -or
        [DateTime]::UtcNow -ge $deadline) {
      if (-not $res.Data) { throw "status 未返回 JSON: $($res.Raw)" }
      throw "status 失败: $($res.Raw)"
    }
    Start-Sleep -Seconds 2
  } while ($true)
}

function Wait-EditorState([string]$Target, [int]$TimeoutSec = 90) {
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    $d = Get-EditorStatus
    if ($Target -eq "playing" -and $d.in_game_runtime -eq $true -and $d.editor_state -eq "playing") { return $d }
    if ($Target -eq "idle" -and $d.edit_mode -eq $true -and $d.in_game_runtime -eq $false -and $d.editor_state -eq "idle") { return $d }
    Start-Sleep -Milliseconds 700
  }
  throw "等待编辑器状态超时: $Target"
}

function Save-JsonFile([string]$Path, $Value) {
  $parent = Split-Path -Parent $Path
  if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
  $json = if ($Value -is [string]) { $Value } else { $Value | ConvertTo-Json -Depth 24 }
  $temp = "$Path.$PID.tmp"
  [IO.File]::WriteAllText($temp, $json, [Text.UTF8Encoding]::new($false))
  [IO.File]::Move($temp, $Path, $true)
}

function Get-WorkspacePath {
  $ws = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
  if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($ws)) { throw "无法解析绑定宿主工作区" }
  return ([string]$ws).Trim()
}

function Invoke-Apply {
  if (-not $TestGate) { throw "-Apply 必须同时传 -TestGate 以启用隔离测试作用域" }
  if ([string]::IsNullOrWhiteSpace($EditorInstance)) { throw "-Apply 需要 -EditorInstance" }
  if (-not (Test-Path -LiteralPath $CliPath)) { throw "找不到 editor-cli: $CliPath" }
  $outAbs = [IO.Path]::GetFullPath($OutDir, $repo)
  $summaryFile = Join-Path $outAbs "summary.json"
  $checklistFile = if ($ChecklistPath) { [IO.Path]::GetFullPath($ChecklistPath, $repo) } else { Join-Path $repo "docs/m4-release-checklist.md" }
  New-Item -ItemType Directory -Force -Path $outAbs | Out-Null
  $token = [guid]::NewGuid().ToString("N").Substring(0, 12)
  $scope = "m4_fault_audit_$token"
  $selectedDrills = if ($Drill -eq "all") { $allDrills } else { @($Drill) }
  $release = Get-ReleaseInfo
  $head = (& git -C $repo rev-parse --verify HEAD 2>$null)
  $originalBinding = $env:EGGY_WORKSPACE
  $stage = [IO.Directory]::CreateTempSubdirectory("m4-fault-audit-").FullName
  $startedPlay = $false
  $serverRun = $null
  $playSession = $null
  $logFile = $null
  $probeReport = $null
  $probeError = $null
  $traceInfo = $null
  $preflightDiff = $null
  $postPushDiff = $null
  $finalDiff = $null
  $pushDry = $null
  $pushResult = $null
  $restoreResult = $null
  $restoreError = $null
  $cleanupError = $null
  $deployOk = $false
  $restoreNeeded = $false
  $editorLock = $null
  $summary = [ordered]@{
    issue = 87; phase = "starting"; mode = "live"; offline = $false; all_passed = $false
    complete_suite = $false; drill = $Drill; selected_drills = @($selectedDrills)
    started_at = [DateTimeOffset]::Now.ToString("o"); git_head = if ($head) { [string]$head } else { $null }
    scope = $scope; release = [ordered]@{ manifest = "release_manifest"; versions = $release; fingerprint = $release.fingerprint }
    stage = [ordered]@{ isolated_save_scope = $scope; test_gate_mode = "test"; boot_context_shim = $false; background_bot_auto = $false }
    workspace = [ordered]@{ placeholder = $placeholderWorkspace }
    editor = [ordered]@{ instance = $EditorInstance }
    deploy = [ordered]@{ preflight = $preflightDiff; push_dry_run = $null; push = $null; post_push = $postPushDiff }
    play_session = $null; runtime = $null; drills = @(); probe = $null; probe_error = $null
    log_trace = $null; code_diff_after = $null; restore = $null; error = $null
  }
  try {
    $editorLock = Enter-HostEditorLock
    Write-Host "[M4-87] 隔离域 $scope 定向：$($selectedDrills -join ',')"
    $workspace = Get-WorkspacePath
    $env:EGGY_WORKSPACE = $workspace
    $project = Get-Content -LiteralPath (Join-Path $workspace "eggy.json") -Raw | ConvertFrom-Json
    if ($project.projectID) { $summary.workspace.project_id = [string]$project.projectID }
    $st = Get-EditorStatus
    if (-not $st.edit_mode -or $st.in_game_runtime -or $st.editor_state -ne "idle") { throw "部署前编辑器必须空闲且退出试玩" }
    if ((Invoke-CliJson @("map", "dirty")).Data.dirty -ne $false) { throw "部署前地图必须已保存" }
    if ($project.projectID -and $project.projectID -ne $st.map_id) { throw "试玩目标与绑定地图不一致" }
    $summary.editor.map_id = [string]$st.map_id
    if ($st.cli_build -and $st.cli_build.version) { $summary.editor.version = [string]$st.cli_build.version }

    . "$PSScriptRoot/playtest_workspace.ps1"
    $binding = [ordered]@{ passed = $false }
    Confirm-PlaytestWorkspace $st { param($cliArgs) (Invoke-CliJson -CliArgs $cliArgs).Data } $binding
    $preDiff = Get-CodeDiff $repo $workspace
    Save-JsonFile (Join-Path $outAbs "code-diff-before.json") $preDiff.Data
    if (-not (Test-ZeroDiff $preDiff.Counts)) { throw "部署前宿主代码差异非零 $($preDiff.Counts | ConvertTo-Json -Compress)" }
    $preflightDiff = [ordered]@{ differs = $preDiff.Counts.differs; "only-on-map" = $preDiff.Counts.'only-on-map'; "only-local" = $preDiff.Counts.'only-local'; unchanged = $preDiff.Counts.unchanged }
    $summary.deploy.preflight = $preflightDiff

    foreach ($realm in "client", "common", "server") { Copy-Item -LiteralPath (Join-Path $repo $realm) -Destination $stage -Recurse }
    $mainPath = Join-Path $stage "server/main.lua"
    $stagedMain = Build-StageMainText (Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $repo "server/main.lua")) $scope
    [IO.File]::WriteAllText($mainPath, $stagedMain, [Text.UTF8Encoding]::new($false))
    & luac -p $mainPath
    if ($LASTEXITCODE -ne 0) { throw "临时 Stage 的 server/main.lua 语法错误" }

    $stageDiff = Get-CodeDiff $stage $workspace
    Save-JsonFile (Join-Path $outAbs "code-diff-stage.json") $stageDiff.Data
    $dry = Invoke-CliJson -CliArgs @("code", "push", "--dry-run", "--show-diff", "--workspace", $workspace) -AllowFail -WorkingDirectory $stage
    $dryOk = Test-CodePushReceipt $dry -DryRun
    $pushDry = [ordered]@{ exit = $dry.ExitCode; reviewed = $dryOk; evidence = "push-dry-run.txt" }
    [IO.File]::WriteAllText((Join-Path $outAbs "push-dry-run.txt"), $dry.Raw, [Text.UTF8Encoding]::new($false))
    if (-not [string]::IsNullOrWhiteSpace($dry.Raw)) { Write-Host $dry.Raw }
    $summary.deploy.push_dry_run = $pushDry
    if (-not $dryOk) { throw "code push --dry-run 审阅未通过（退出码或删除守卫异常）" }

    $restoreNeeded = $true
    $push = Invoke-CliJson -CliArgs @("code", "push", "--workspace", $workspace) -AllowFail -WorkingDirectory $stage
    [IO.File]::WriteAllText((Join-Path $outAbs "push.json"), $push.Raw, [Text.UTF8Encoding]::new($false))
    $pushOk = Test-CodePushReceipt $push
    $pushResult = [ordered]@{ exit = $push.ExitCode; ok = $pushOk; evidence = "push.json" }
    $summary.deploy.push = $pushResult
    if (-not $pushOk) { throw "code push 失败或存在未处理删除项 $($push.Raw)" }
    $postDiff = Get-CodeDiff $stage $workspace
    Save-JsonFile (Join-Path $outAbs "code-diff-stage.json") $postDiff.Data
    $postPushDiff = [ordered]@{ differs = $postDiff.Counts.differs; "only-on-map" = $postDiff.Counts.'only-on-map'; "only-local" = $postDiff.Counts.'only-local'; unchanged = $postDiff.Counts.unchanged }
    $summary.deploy.post_push = $postPushDiff
    if (-not (Test-ZeroDiff $postDiff.Counts)) { throw "Stage 推送后代码差异非零 $($postPushDiff | ConvertTo-Json -Compress)" }
    $deployOk = $true

    $probeSource = Get-Content -Raw -Encoding utf8 -LiteralPath (Join-Path $repo "tools/e2e/m4_fault_and_audit_probe.lua")
    $wrapperTemplate = @'
local probe = (function(...)
__PROBE_SOURCE__
end)("tools.e2e.m4_fault_and_audit_probe")
local report = probe.run({ offline = false, drill = "__DRILL__" })
return "M4_FAULT_AUDIT_RESULT " .. probe.encode_json(report)
'@
    $wrapper = $wrapperTemplate.Replace("__PROBE_SOURCE__", $probeSource).Replace("__DRILL__", $Drill)
    $wrapperPath = Join-Path $outAbs "probe-drill.lua"
    [IO.File]::WriteAllText($wrapperPath, $wrapper, [Text.UTF8Encoding]::new($false))

    $playStart = Invoke-CliJson -CliArgs @("play", "start") -AllowFail
    if ($playStart.ExitCode -ne 0) { throw "play start 失败 $($playStart.Raw)" }
    $startedPlay = $true
    $stNow = Wait-EditorState -Target "playing" -TimeoutSec 90
    $playSession = [string]$stNow.play_session
    $logFile = [string]$stNow.log_file
    $summary.play_session = $playSession
    Start-Sleep -Seconds 3

    $probeRes = $null
    $deadline = [DateTime]::UtcNow.AddSeconds(75)
    do {
      $probeRes = Invoke-CliJson -CliArgs @("exec", "--platform", "server", "--file", $wrapperPath, "--exec-timeout", "110") -AllowFail
      $text = if ($probeRes.Data -and $null -ne $probeRes.Data.result) { [string]$probeRes.Data.result } else { "" }
      if ($probeRes.ExitCode -eq 0 -and $probeRes.Data -and $probeRes.Data.success -eq $true -and $text.Contains("M4_FAULT_AUDIT_RESULT ")) { break }
      $rawErr = "$($probeRes.Raw)"
      if ($rawErr -notmatch "GAME_VM_NOT_RUNNING|game VM|not ready|RPC_ERROR|main thread busy|-32011" -or [DateTime]::UtcNow -ge $deadline) {
        throw "服务端定向探针执行失败: $rawErr"
      }
      Start-Sleep -Seconds 1
    } while ($true)
    $text = [string]$probeRes.Data.result
    $marker = $text.IndexOf("M4_FAULT_AUDIT_RESULT ")
    if ($marker -lt 0) { throw "未收到 M4_FAULT_AUDIT_RESULT" }
    $probeJson = $text.Substring($marker + "M4_FAULT_AUDIT_RESULT ".Length).Trim()
    [IO.File]::WriteAllText((Join-Path $outAbs "drill-result.json"), $probeJson, [Text.UTF8Encoding]::new($false))
    $probeReport = $probeJson | ConvertFrom-Json
    $summary.probe = $probeReport
    $summary.drills = @($probeReport.results)
    $summary.runtime = $probeReport.runtime
    if ($probeReport.runtime -and $probeReport.runtime.runId) { $serverRun = [string]$probeReport.runtime.runId }
  } catch {
    $probeError = [string]$_
    $summary.error = $probeError
    Write-Warning "[M4-87] $probeError"
  } finally {
    if ($startedPlay) {
      try {
        Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") -AllowFail | Out-Null
        $idle = Wait-EditorState -Target "idle" -TimeoutSec 90
        if ($playSession -and $logFile) {
          $traceRes = Invoke-CliJson -CliArgs @("log", "trace", "--play-session", $playSession, "--log-path", $logFile, "--max-bytes", "16777216") -AllowFail
          Save-JsonFile (Join-Path $outAbs "closed-trace.json") $traceRes.Data
          $trace = $traceRes.Data
          $traceInfo = [ordered]@{
            freshness = if ($trace -and $trace.freshness) { [string]$trace.freshness.status } else { "missing" }
            errorCount = if ($trace -and $trace.summary) { [int]$trace.summary.errorCount } else { -1 }
            warningCount = if ($trace -and $trace.summary) { [int]$trace.summary.warningCount } else { -1 }
            max_bytes = 16777216
            evidence = "closed-trace.json"
          }
          $summary.log_trace = $traceInfo
        }
        $dirty = (Invoke-CliJson -CliArgs @("map", "dirty")).Data.dirty
        if ($dirty -ne $false) { $cleanupError = "试玩停止后地图仍为 dirty" }
      } catch {
        $cleanupError = [string]$_
        Write-Warning "[M4-87] 退出或日志核对失败 $cleanupError"
      }
    }
    if ($restoreNeeded) {
      try {
        $restore = Invoke-CliJson -CliArgs @("code", "push", "--workspace", $workspace) -AllowFail
        Save-JsonFile (Join-Path $outAbs "restore-push.json") $restore.Raw
        $restorePushOk = Test-CodePushReceipt $restore
        $final = Get-CodeDiff $repo $workspace
        Save-JsonFile (Join-Path $outAbs "code-diff-after.json") $final.Data
        $finalDiff = [ordered]@{ differs = $final.Counts.differs; "only-on-map" = $final.Counts.'only-on-map'; "only-local" = $final.Counts.'only-local'; unchanged = $final.Counts.unchanged }
        $summary.code_diff_after = $finalDiff
        $restoreResult = [ordered]@{ exit = $restore.ExitCode; ok = $restorePushOk; diff_zero = (Test-ZeroDiff $final.Counts); counts = $finalDiff }
        $summary.restore = $restoreResult
        $restoreFailures = [Collections.Generic.List[string]]::new()
        if (-not $restorePushOk) { $restoreFailures.Add("恢复宿主代码的 code push 回执未通过删除守卫或执行失败（exit=$($restore.ExitCode)）") }
        if (-not (Test-ZeroDiff $final.Counts)) { $restoreFailures.Add("恢复宿主代码后 code diff 非 0/0/0: $($finalDiff | ConvertTo-Json -Compress)") }
        if ($restoreFailures.Count -gt 0) { $restoreError = $restoreFailures -join "；" }
      } catch {
        $restoreError = [string]$_
        Write-Warning "[M4-87] 恢复宿主代码失败 $restoreError"
      }
    }
    $env:EGGY_WORKSPACE = $originalBinding
    try {
      $resolved = (Resolve-Path -LiteralPath $stage -ErrorAction SilentlyContinue).ProviderPath
      if ($resolved -and (Split-Path $resolved -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\', '/') -and
          (Split-Path $resolved -Leaf) -like "m4-fault-audit-*") {
        Remove-Item -LiteralPath $resolved -Recurse -Force
      }
    } catch { }
    if ($editorLock) {
      try { $editorLock.ReleaseMutex() } catch { Write-Warning "[M4-87] 释放 HOST_EDITOR_LOCK 失败 $_" } finally { $editorLock.Dispose() }
    }
  }

  $drillResults = @($summary.drills)
  $probeOk = ($null -ne $probeReport) -and $probeReport.ok -eq $true -and $drillResults.Count -eq $selectedDrills.Count
  if ($probeOk) {
    foreach ($item in $drillResults) { if ($null -eq $item -or $item.ok -ne $true) { $probeOk = $false } }
  }
  $traceOk = $traceInfo -and $traceInfo.freshness -eq "FRESH_COMPLETE" -and $traceInfo.errorCount -eq 0 -and $traceInfo.warningCount -eq 0
  $restoreOk = ($null -ne $finalDiff) -and (Test-ZeroDiff $finalDiff)
  $completeSuite = ($Drill -eq "all") -and ($drillResults.Count -eq $allDrills.Count)
  $allPassed = [bool]($deployOk -and $probeOk -and $traceOk -and $restoreOk -and -not $cleanupError -and -not $restoreError -and -not $probeError)
  $summary.complete_suite = [bool]($completeSuite -and $allPassed)
  $summary.all_passed = $allPassed
  $summary.phase = if ($allPassed) { "complete" } else { "failed" }
  $summary.updated_at = [DateTimeOffset]::Now.ToString("o")
  if ($cleanupError) { $summary["cleanup_error"] = $cleanupError }
  if ($restoreError) { $summary["restore_error"] = $restoreError }
  $summary["metrics"] = [ordered]@{ selectedDrills = $selectedDrills.Count; passedDrills = @($drillResults | Where-Object { $_.ok -eq $true }).Count }
  Save-JsonFile $summaryFile $summary
  if ($allPassed -and $summary.complete_suite) {
    $checklistRef = [IO.Path]::GetRelativePath((Split-Path -Parent $checklistFile), $summaryFile).Replace('\', '/')
    if ($checklistRef.StartsWith("..")) { $checklistRef = "summary.json" }
    $markdown = Get-ChecklistMarkdown $summary $checklistRef
    $parent = Split-Path -Parent $checklistFile
    if ($parent -and -not (Test-Path -LiteralPath $parent)) { New-Item -ItemType Directory -Force -Path $parent | Out-Null }
    [IO.File]::WriteAllText($checklistFile, $markdown, [Text.UTF8Encoding]::new($false))
    $summary["checklist"] = [IO.Path]::GetRelativePath($repo, $checklistFile).Replace('\', '/')
    Save-JsonFile $summaryFile $summary
  }
  Write-Output ($summary | ConvertTo-Json -Depth 24 -Compress)
  if (-not $allPassed) { exit 1 }
  if ($Drill -eq "all" -and -not $summary.complete_suite) { exit 1 }
}

if ($SelfTest) {
  $report = Invoke-SelfTest
  Write-Output ($report | ConvertTo-Json -Depth 16 -Compress)
  if (-not $report.all_passed) { exit 1 }
  exit 0
}
if ($WriteChecklist) {
  $inputSummary = if ($SummaryPath) { [IO.Path]::GetFullPath($SummaryPath, $repo) } else { Join-Path ([IO.Path]::GetFullPath($OutDir, $repo)) "summary.json" }
  $outputChecklist = if ($ChecklistPath) { [IO.Path]::GetFullPath($ChecklistPath, $repo) } else { Join-Path $repo "docs/m4-release-checklist.md" }
  try {
    $result = Write-ChecklistFromSummary $inputSummary $outputChecklist
    Write-Output ($result | ConvertTo-Json -Depth 10 -Compress)
    exit 0
  } catch {
    Write-Error $_
    exit 1
  }
}
if ($Apply) {
  Invoke-Apply
  exit 0
}

$release = Get-ReleaseInfo
$selected = if ($Drill -eq "all") { $allDrills } else { @($Drill) }
$plan = [ordered]@{
  issue = 87; phase = "plan"; applied = $false; writes = 0; mode = "dry-run"
  drill = $Drill; defaultDrill = "all"; drills = $allDrills; selectedDrills = @($selected)
  profiles = 100; reserves = 10
  testGateIsolation = $true; noBootContextShim = $true; checklistFromVerifiedSummary = $true; backgroundBotAuto = $false
  outDir = $OutDir; release = $release
}
Write-Output ($plan | ConvertTo-Json -Depth 12 -Compress)
