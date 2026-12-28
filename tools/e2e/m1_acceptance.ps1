# 在仓库根运行。默认列出计划，-Apply 才部署和试玩。-VerifyOnly 离线复查已归档的运行。
param(
  [string]$EditorInstance = "百人海战大乱斗",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [string]$OutDir = "tmp/m1-acceptance",
  [string]$Only,
  [switch]$Apply,
  [switch]$Resume,
  [switch]$VerifyOnly
)

$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
if ((Get-Location).ProviderPath -ne $repo) { throw "请在仓库根运行" }
. "$PSScriptRoot/playtest_workspace.ps1"
. "$PSScriptRoot/m1_cases.ps1"
. "$PSScriptRoot/m1_evidence.ps1"
. "$PSScriptRoot/m1_stage.ps1"
$cases = Get-M1Cases
$plan = @($cases.Keys)
if ($Only) {
  if (-not $cases.Contains($Only)) { throw "未知场景 $Only，可选 $($plan -join ', ')" }
  $plan = @($plan | Where-Object { $_ -in $Only, $cases[$Only].previous })
}
if ($Apply -and $VerifyOnly) { throw "-VerifyOnly 和 -Apply 分别执行" }
if (-not $Apply -and -not $VerifyOnly) {
  Write-Host "计划 $($plan.Count) 局，输出 $OutDir"
  Write-Host ($plan -join " → ")
  Write-Host "加 -Apply 执行。每局核对绑定图、部署计划、双端运行编号、截图和退出日志，结束后恢复默认主档。"
  return
}
$OutDir = [IO.Path]::GetFullPath($OutDir, $repo)
$indexPath = Join-Path $OutDir "index.json"

function Get-M1SourceHash {
  $sources = Get-ChildItem client,common,server,tools/e2e,tests/tla,tools/check_gameplay.ps1,tools/check_mutations.ps1,
    tests/unit/se_cannon100/slow/m1_random_replay_test.lua -Recurse -File -Include *.lua,*.ps1,*.tla,*.cfg |
    Sort-Object FullName
  $manifest = foreach ($file in $sources) {
    $relative = [IO.Path]::GetRelativePath($repo, $file.FullName).Replace('\', '/')
    "$relative $((Get-FileHash -LiteralPath $file.FullName).Hash)"
  }
  $bytes = [Text.Encoding]::UTF8.GetBytes(($manifest -join "`n"))
  return [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData($bytes))
}

function Invoke-M1Gates {
  $checks = [ordered]@{
    fast = { lua tools/cli.lua test fast --compact }
    tlc = { & "$PSScriptRoot/../check_gameplay.ps1" -SelfTest }
    mutations = { & "$PSScriptRoot/../check_mutations.ps1" }
    full = { lua tools/cli.lua test full --compact }
    emmylua = { lua tools/cli.lua emmylua }
    lint = { luacheck . --no-color --codes --quiet }
    syntax = {
      $files = Get-ChildItem client,common,server,tools,tests,data -Recurse -Filter *.lua
      foreach ($file in $files) {
        & luac -p $file.FullName
        if ($LASTEXITCODE -ne 0) { throw "语法检查失败 $($file.Name)" }
      }
      Write-Output "luac -p 通过 $($files.Count) 个文件"
    }
    diff = { git diff --check HEAD }
    powershell = {
      $files = Get-ChildItem tools/e2e -Filter *.ps1
      foreach ($file in $files) {
        $errors = $null
        $null = [Management.Automation.Language.Parser]::ParseFile($file.FullName, [ref]$null, [ref]$errors)
        if ($errors) { throw "$($file.Name) 语法错误 $errors" }
      }
      Write-Output "PowerShell 解析通过 $($files.Count) 个文件"
    }
  }
  foreach ($key in $checks.Keys) {
    Write-Host "[M1] $key"
    $path = Join-Path $OutDir "$key.log"
    $output = & $checks[$key] 2>&1
    $status = $LASTEXITCODE
    $output | Out-File -Encoding utf8NoBOM -LiteralPath $path
    if ($status -ne 0) { throw "$key 失败，查看 $path" }
    $suite.gates[$key] = (Get-FileHash -LiteralPath $path).Hash
  }
  Save-M1Json $indexPath $suite
}

function Invoke-M1Case([string]$Name) {
  $token = [guid]::NewGuid().ToString("N").Substring(0, 12)
  $folder = "$Name-$token"
  $path = Join-Path $OutDir $folder
  $scope = "m1_contest_$token"
  $previous = $cases[$Name].previous
  if ($previous) { $scope = $suite.runs[$previous].scope }
  $suite.current = $folder
  Save-M1Json $indexPath $suite
  Write-Host "[M1] $folder"
  if ($Name -eq "Default") {
    $scope = "m0_test"
    $deploy = Install-M1Build $repo
  } else {
    Set-M1Stage $stage $scope ($Name -eq "Join")
    $deploy = Install-M1Build $stage
  }
  $smokeArgs = @("-CliPath", $CliPath, "-EditorInstance", $EditorInstance, "-OutDir", $path,
    "-Scenario", $Name, "-TestScope", $scope)
  if ($previous) {
    $smokeArgs += @("-PreviousSummary", (Join-Path $OutDir (Join-Path $suite.runs[$previous].folder "summary.json")))
  }
  & pwsh -NoProfile -File "$PSScriptRoot/m0_smoke.ps1" @smokeArgs
  if ($LASTEXITCODE -ne 0) { throw "$Name 失败，检查 $folder/summary.json 后使用 -Resume" }
  $summary = Read-M1Json (Join-Path $path "summary.json")
  $row = [ordered]@{
    folder = $folder; scope = $scope; session = $summary.play_session
    server = $summary.runtime.server.run; client = $summary.runtime.client.run
    deploy = $deploy; screenshots = @($summary.captures.Keys); hashes = @{}
  }
  $files = @("summary.json", "play.log", "closed-trace.json")
  if ($cases[$Name].ending) { $files += "step7.json" }
  foreach ($file in $files) { $row.hashes[$file] = (Get-FileHash -LiteralPath (Join-Path $path $file)).Hash }
  Confirm-M1Run $Name $row
  $suite.runs[$Name] = $row
  $suite.current = $null
  Save-M1Json $indexPath $suite
}

function Reset-M1InterruptedPair {
  if (-not $suite.current) { return }
  $name = ($suite.current -split "-", 2)[0]
  if ($name -notin $plan) { throw "未知的中断场景 $name" }
  $previous = $cases[$name].previous
  if ($previous) {
    $suite.runs.Remove($previous)
    Write-Host "[M1] $name 中断，将从 $previous 的新隔离档重新采集两局"
  }
  $suite.current = $null
  Save-M1Json $indexPath $suite
}

function Confirm-M1Index {
  if ($suite.head -cnotmatch '^[0-9a-f]{40}$' -or $suite.sourceHash -cnotmatch '^[A-F0-9]{64}$' -or
      $suite.mode -cne "SE Studio PC" -or -not $suite.build -or -not $suite.protocol -or -not $suite.map) {
    throw "归档缺少候选构建、提交、源码摘要、模式或地图"
  }
  foreach ($aspect in "pacing", "impact", "controls") {
    if ($suite.manualReview[$aspect] -notin "pending", "approved", "changes_requested") { throw "缺少体验签收记录 $aspect" }
  }
  if (($suite.plan -join ",") -cne ($plan -join ",")) { throw "验收清单不符" }
  foreach ($key in "fast", "tlc", "mutations", "full", "emmylua", "lint", "syntax", "diff", "powershell") {
    $path = Join-Path $OutDir "$key.log"
    if (-not $Only -and (Get-FileHash -LiteralPath $path).Hash -cne $suite.gates[$key]) {
      throw "$key 门禁回执缺失或发生变化"
    }
  }
  $seen = @{}
  foreach ($name in $plan) {
    $row = $suite.runs[$name]
    if (-not $row) { throw "缺少 $name 回执" }
    Confirm-M1Run $name $row
    $ids = @($row.session, $row.server, $row.client)
    if (-not $cases[$name].previous) { $ids += $row.scope }
    foreach ($id in $ids) {
      if (-not $id -or $seen[$id]) { throw "$name 中的会话、运行号或独立域重复 $id" }
      $seen[$id] = $name
    }
  }
  if ($suite.current -or $suite.runs.Count -ne $plan.Count) { throw "清单还有未结束的场景 $($suite.current)" }
}

if ($VerifyOnly) {
  $suite = Read-M1Json $indexPath
  Confirm-M1Index
  if (-not $suite.passed) { throw "验收未结束" }
  Write-Host "[M1] 归档复核通过 $($suite.runs.Count) 局 $indexPath"
  return
}

$head = & git rev-parse HEAD
if ($LASTEXITCODE -ne 0) { throw "无法读取候选提交" }
$sourceHash = Get-M1SourceHash
$map = Confirm-M1Editor
if ($Resume) {
  $suite = Read-M1Json $indexPath
  if ($suite.head -cne $head -or $suite.sourceHash -cne $sourceHash -or $suite.map -cne $map -or
      ($suite.plan -join ",") -cne ($plan -join ",")) {
    throw "候选提交、三端代码、验收脚本、地图或场景已变，请另选结果目录"
  }
  foreach ($name in $suite.runs.Keys) { Confirm-M1Run $name $suite.runs[$name] }
  if (-not $suite.passed) { Reset-M1InterruptedPair }
} else {
  if (Test-Path -LiteralPath $indexPath) { throw "已存在 $indexPath，使用 -Resume 或另选结果目录" }
  New-Item -ItemType Directory -Force -Path $OutDir | Out-Null
  $build = & lua -e 'print(require("common.m0.constants").BUILD_TAG)'
  $protocol = & lua -e 'print(require("common.m0.constants").PROTOCOL_VERSION)'
  $suite = [ordered]@{
    head = $head; sourceHash = $sourceHash; build = $build; protocol = $protocol; map = $map; mode = "SE Studio PC"
    manualReview = [ordered]@{ pacing = "pending"; impact = "pending"; controls = "pending" }
    plan = $plan; gates = [ordered]@{}; runs = [ordered]@{}; current = $null; passed = $false
  }
  Save-M1Json $indexPath $suite
}

if ($suite.passed) {
  Confirm-M1Index
  Write-Host "[M1] 已有完整归档 $indexPath"
  return
}
if (-not $Only) { Invoke-M1Gates }
$originalBinding = $env:EGGY_WORKSPACE
$stage = [IO.Directory]::CreateTempSubdirectory("m1-acceptance-").FullName
try {
  $env:EGGY_WORKSPACE = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
  if ($LASTEXITCODE -ne 0) { throw "宿主绑定失败" }
  foreach ($realm in "client", "common", "server") { Copy-Item -LiteralPath $realm -Destination $stage -Recurse }
  foreach ($name in $plan) {
    if (-not $suite.runs[$name]) { Invoke-M1Case $name }
  }
  if ($suite.sourceHash -cne (Get-M1SourceHash)) { throw "验收期间源码或脚本变化，需重新采集" }
  Confirm-M1Index
} finally {
  try {
    if ($suite.current -or $Only) { Install-M1Build $repo | Out-Null }
  } finally {
    $env:EGGY_WORKSPACE = $originalBinding
    $resolved = (Resolve-Path -LiteralPath $stage).ProviderPath
    if ((Split-Path $resolved -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\', '/') -and
        (Split-Path $resolved -Leaf) -like 'm1-acceptance-*') {
      Remove-Item -LiteralPath $resolved -Recurse -Force
    }
  }
}
$suite.passed = $true
Save-M1Json $indexPath $suite
Write-Host "[M1] 通过 $($plan.Count) 局 $indexPath"
