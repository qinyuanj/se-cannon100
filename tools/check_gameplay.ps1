# pwsh -NoProfile -File tools/check_gameplay.ps1 [-Model EntryFence] [-Java <java 路径>] [-SelfTest]
param(
  [ValidateSet("EntryFence", "ChestRace", "CounterKill")]
  [string[]]$Model = @("EntryFence", "ChestRace", "CounterKill"),
  [string]$Java,
  [switch]$SelfTest,
  [string]$ModelDir = "$PSScriptRoot/../tests/tla"
)

$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot/..").ProviderPath
$version = "1.8.0"
$hash = "660e7b331afbf57249801377f8352d12d953c838bf94e1dedd6b4c42bc6766c8"
$cache = Join-Path $repo ".toolcache/tlc/$version"
$jar = Join-Path $cache "tla2tools.jar"
if (-not $Java) {
  $javaRoot = $env:JAVA_HOME_21_X64 ?? $env:JAVA_HOME
  $Java = if ($javaRoot) { Join-Path $javaRoot "bin/java" } else { "java" }
}
$javaExe = (Get-Command $Java -CommandType Application -ErrorAction Stop | Select-Object -First 1).Source

if (-not (Test-Path -LiteralPath $jar)) {
  New-Item -ItemType Directory -Force -Path $cache | Out-Null
  $part = "$jar.$PID.part"
  try {
    $url = "https://github.com/tlaplus/tlaplus/releases/download/v$version/tla2tools.jar"
    Invoke-WebRequest -Uri $url -OutFile $part -TimeoutSec 60
    if ((Get-FileHash -LiteralPath $part).Hash -ne $hash) { throw "TLC 下载校验失败" }
    [IO.File]::Move($part, $jar, $true)
  } finally {
    if (Test-Path -LiteralPath $part) { Remove-Item -LiteralPath $part }
  }
}
if ((Get-FileHash -LiteralPath $jar).Hash -ne $hash) { throw "TLC 文件校验失败，请移除 $jar 后重试" }

$run = Join-Path $repo "tmp/tlc/$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $run | Out-Null
Write-Output "[TLC] $run"
foreach ($name in $Model) {
  foreach ($extension in "tla", "cfg") {
    $source = Join-Path $ModelDir "$name.$extension"
    if (-not (Test-Path -LiteralPath $source -PathType Leaf)) { throw "缺少玩法模型 $name.$extension" }
    Copy-Item -LiteralPath $source -Destination $run
  }
}
Push-Location -LiteralPath $repo
try {
  if ($Model -contains "EntryFence") {
    $entryRules = & lua tests/tla/entry_rules.lua
    if ($LASTEXITCODE -ne 0) { throw "Lua 入场和操作转移表生成失败" }
    $entryRules | Set-Content -LiteralPath "$run/LuaEntry.tla" -Encoding utf8NoBOM
  }
  if ($Model -contains "ChestRace" -or $Model -contains "CounterKill") {
    $rules = & lua tests/tla/gameplay_rules.lua
    if ($LASTEXITCODE -ne 0) { throw "Lua 争宝、反杀和复活参数生成失败" }
    $rules | Set-Content -LiteralPath "$run/LuaRules.tla" -Encoding utf8NoBOM
  }
} finally {
  Pop-Location
}

# TLC 只读取本目录的模型、配置与导出表，内容相同则结论相同。Lua 改动没有改变导出表时直接复用。
$parts = @($hash, (Get-FileHash -LiteralPath $PSCommandPath).Hash, "$SelfTest") + @(Get-ChildItem -LiteralPath $run -File |
  Sort-Object Name | ForEach-Object { "$($_.Name) $((Get-FileHash -LiteralPath $_.FullName).Hash)" })
$key = [Convert]::ToHexString([Security.Cryptography.SHA256]::HashData([Text.Encoding]::UTF8.GetBytes($parts -join "`n")))
$receipt = Join-Path $repo "tmp/tlc/receipts/$key"
if ($env:SE_AGNESSE_FRESH -ne "1" -and (Test-Path -LiteralPath $receipt)) {
  Write-Output "[TLC] 模型与 Lua 导出表未变，沿用已通过的结果"
  exit 0
}

$script = $PSCommandPath
$negativeJob = if ($SelfTest) {
  Start-ThreadJob {
    $ErrorActionPreference = "Stop"
    # 在临时目录中通过同一命令入口验证退出码与原因。只改模型副本。
    $negative = New-Item -ItemType Directory -Path "$using:run/negative"
    $argsCommon = @("-NoProfile", "-File", $using:script, "-Model", "CounterKill",
      "-Java", $using:javaExe, "-ModelDir", $negative.FullName)
    $missing = & pwsh @argsCommon 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -or $missing -notmatch "CounterKill\.tla") {
      throw "缺失模型时应失败并指明 CounterKill.tla $missing"
    }
    Copy-Item -LiteralPath "$using:ModelDir/CounterKill.cfg" -Destination $negative.FullName
    $modelText = Get-Content -Raw -LiteralPath "$using:ModelDir/CounterKill.tla"
    $broken = $modelText.Replace("IF prof.clue # 1 THEN prof", "IF prof.clue = 0 THEN prof")
    if ($broken -ceq $modelText) { throw "请更新重复发奖负例，防重守卫已变化" }
    $broken | Set-Content -LiteralPath "$negative/CounterKill.tla" -Encoding utf8NoBOM
    $failure = & pwsh @argsCommon 2>&1 | Out-String
    if ($LASTEXITCODE -eq 0 -or $failure -notmatch "Invariant WalletCreditInv is violated") {
      throw "删除击沉防重后应报告 WalletCreditInv 反例 $failure"
    }
    Write-Output "[TLC] 自测通过，缺失模型和重复发奖均返回非零退出码"
  }
}
$results = $Model | ForEach-Object -Parallel {
  $name = $_
  Set-Location -LiteralPath $using:run
  $output = & $using:javaExe -XX:+UseParallelGC -Xmx512m -cp $using:jar tlc2.TLC -workers 1 -noGenerateSpecTE `
    -metadir "$name-states" -dumpTrace json "$name-trace.json" "$name.tla" 2>&1 | ForEach-Object { "$_" }
  $code = $LASTEXITCODE
  $output | Set-Content -LiteralPath "$name.log" -Encoding utf8NoBOM
  [pscustomobject]@{ Name = $name; Code = $code; Output = $output }
}
$failed = @()
foreach ($row in $results) {
  $counts = @($row.Output | Select-String 'states generated, .* distinct states found')
  if ($row.Code -ne 0 -or -not $counts -or -not ($row.Output -match 'Model checking completed. No error has been found')) {
    $row.Output | Select-Object -Last 50 | Out-Host
    $row.Output | Select-String "Invariant .* is violated" | ForEach-Object { Write-Host $_.Line }
    $failed += "$($row.Name)，完整日志见 $run/$($row.Name).log"
    continue
  }
  Write-Output "[TLC] $($row.Name) 通过 $($counts[-1].Line)"
}
if ($negativeJob) { Receive-Job $negativeJob -Wait -ErrorAction Stop }
if ($failed) { throw "验证失败 $($failed -join '；')" }
New-Item -ItemType Directory -Force -Path (Split-Path $receipt -Parent) | Out-Null
Set-Content -LiteralPath $receipt -Value ($Model -join " ")
