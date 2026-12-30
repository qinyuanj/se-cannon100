# 统一门禁入口。pwsh -NoProfile -File tools/check.ps1 [-Page Contracts,Lint] [-Tier l0,l1] [-All] [-Fresh]
# 输入未变的页面复用上次通过的结果。缺省跳过 slow 页，-Tier 按层级筛选，-All 包含慢页，-Fresh 忽略已有结果（无 -Tier/-Page 时包含慢页）。
[CmdletBinding(PositionalBinding = $false)]
param(
  [string[]]$Page,
  [string[]]$Tier,
  [switch]$All,
  [switch]$Fresh,
  [string]$WikiDir = "$PSScriptRoot/agnesse"
)

$ErrorActionPreference = "Stop"
$validTiers = @('l0', 'l1', 'l2', 'l2.5', 'l3')
$wantedPages = @()
if ($Page) {
  $wantedPages = @(
    $Page |
      ForEach-Object { $_ -split ',' } |
      ForEach-Object { $_.Trim() } |
      Where-Object { $_ -ne '' } |
      Select-Object -Unique
  )
  if ($wantedPages.Count -eq 0) { throw "参数错误：-Page 不能为空" }
  $invalidPages = @($wantedPages | Where-Object { $_ -notmatch '^[A-Za-z]+$' })
  if ($invalidPages.Count -gt 0) {
    throw "无效页面名 $($invalidPages -join '、')，仅允许字母"
  }
}
$wantedTiers = @()
if ($Tier) {
  $wantedTiers = @(
    $Tier |
      ForEach-Object { $_ -split ',' } |
      ForEach-Object { $_.Trim().ToLowerInvariant() } |
      Where-Object { $_ -ne '' } |
      Select-Object -Unique
  )
  if ($wantedTiers.Count -eq 0) { throw "参数错误：-Tier 不能为空" }
  $invalidTiers = @($wantedTiers | Where-Object { $_ -notin $validTiers })
  if ($invalidTiers.Count -gt 0) {
    throw "无效层级 $($invalidTiers -join '、')，合法值：$($validTiers -join '、')"
  }
}
if ($wantedPages.Count -gt 0 -and $wantedTiers.Count -gt 0) { throw "参数冲突：-Page 与 -Tier 不能同时使用" }
if ($wantedPages.Count -gt 0 -and $All) { throw "参数冲突：-Page 与 -All 不能同时使用" }
if ($All -and $wantedTiers.Count -gt 0) { throw "参数冲突：-All 与 -Tier 不能同时使用" }
$repo = (Resolve-Path "$PSScriptRoot/..").ProviderPath
$wiki = (Resolve-Path $WikiDir).ProviderPath
$agnesseCommit = "13961544a8352622a6d740254d67efbeba3da14c"

# 同一仓库的所有 worktree 共用主检出的工具缓存。
$common = & git -C $repo rev-parse --path-format=absolute --git-common-dir
if ($LASTEXITCODE -ne 0) { throw "无法定位 Git 公共目录" }
$cache = Join-Path (Split-Path $common -Parent) ".toolcache"

$javaHome = $env:JAVA_HOME_21_X64
if (-not $javaHome) {
  $javaHome = "$cache/java/jdk-21.0.13.1+2"
  if (-not (Test-Path -LiteralPath "$javaHome/bin/javac.exe")) {
    $zip = "$cache/java/jdk.$PID.zip"
    New-Item -ItemType Directory -Force -Path "$cache/java" | Out-Null
    try {
      Write-Host "[check] 下载 Temurin JDK 21"
      Invoke-WebRequest -OutFile $zip -TimeoutSec 600 `
        -Uri "https://github.com/adoptium/temurin21-binaries/releases/download/jdk-21.0.13.1%2B2/OpenJDK21U-jdk_x64_windows_hotspot_21.0.13.1_2.zip"
      if ((Get-FileHash -LiteralPath $zip).Hash -ne "bbebea1469996b276683c9299c227b294f85c847039c82633218186a4ad4fbf2") {
        throw "JDK 下载校验失败"
      }
      Expand-Archive -LiteralPath $zip -DestinationPath "$cache/java" -Force
    } finally {
      if (Test-Path -LiteralPath $zip) { Remove-Item -LiteralPath $zip }
    }
  }
}
$java = (Get-Command "$javaHome/bin/java" -CommandType Application | Select-Object -First 1).Source

$agnesse = "$cache/agnesse/$agnesseCommit"
if (-not (Test-Path -LiteralPath "$agnesse/agnesse.jar")) {
  & "$PSScriptRoot/agnesse/build.ps1" -Commit $agnesseCommit -Destination $agnesse -JavaHome $javaHome
}

function Get-GateTags([string]$Path) {
  $raw = Get-Content -Raw -LiteralPath $Path
  $start = 0
  while ($start -lt $raw.Length -and [char]::IsWhiteSpace($raw[$start])) { $start++ }
  if ($start -ge $raw.Length -or $raw[$start] -ne '{') {
    throw "门禁页面 $Path 缺少开头的 JSON 头"
  }
  $depth = 0
  $inString = $false
  $escape = $false
  $end = -1
  for ($i = $start; $i -lt $raw.Length; $i++) {
    $ch = $raw[$i]
    if ($inString) {
      if ($escape) { $escape = $false }
      elseif ($ch -eq '\') { $escape = $true }
      elseif ($ch -eq '"') { $inString = $false }
    } else {
      if ($ch -eq '"') { $inString = $true }
      elseif ($ch -eq '{') { $depth++ }
      elseif ($ch -eq '}') {
        $depth--
        if ($depth -eq 0) { $end = $i; break }
      }
    }
  }
  if ($end -lt 0) { throw "门禁页面 $Path 的 JSON 头未闭合" }
  $header = $raw.Substring($start, $end - $start + 1)
  try {
    $meta = $header | ConvertFrom-Json -ErrorAction Stop
  } catch {
    throw "门禁页面 $Path 的 JSON 头解析失败：$($_.Exception.Message)"
  }
  if ($null -eq $meta -or $null -eq $meta.tags) { return @() }
  return @($meta.tags | Where-Object { $null -ne $_ } | ForEach-Object { "$($_)".ToLowerInvariant() })
}

$pages = @(Get-ChildItem -LiteralPath "$wiki/AgNesseRoot/Gates" -Filter *.md | Sort-Object BaseName)
$pageMeta = @($pages | ForEach-Object {
  [pscustomobject]@{
    File = $_
    Name = $_.BaseName
    Tags = @(Get-GateTags $_.FullName)
  }
})

$skipped = @()
if ($wantedPages.Count -gt 0) {
  $available = @($pageMeta | ForEach-Object Name)
  $missingPages = @($wantedPages | Where-Object { $_ -notin $available })
  if ($missingPages.Count -gt 0) { throw "没有门禁页面 $($missingPages -join '、')" }
  $expected = @($pageMeta | Where-Object { $_.Name -in $wantedPages } | ForEach-Object Name)
} elseif ($wantedTiers.Count -gt 0) {
  $expected = @($pageMeta | Where-Object {
    $tags = $_.Tags
    @($wantedTiers | Where-Object { $_ -in $tags }).Count -gt 0
  } | ForEach-Object Name)
  if ($expected.Count -eq 0) { throw "没有匹配层级 $($wantedTiers -join '、') 的门禁页面" }
} elseif ($All -or $Fresh) {
  $expected = @($pageMeta | ForEach-Object Name)
} else {
  $skipped = @($pageMeta | Where-Object { 'slow' -in $_.Tags } | ForEach-Object Name)
  $expected = @($pageMeta | Where-Object { $_.Name -notin $skipped } | ForEach-Object Name)
  if ($expected.Count -eq 0) { throw "没有可运行的默认门禁页面" }
}
$target = if ($expected.Count -eq 1) { "Gates.$($expected[0])?test" } else { "Gates?suite" }

$run = Join-Path $repo "tmp/agnesse/$([guid]::NewGuid().ToString('N'))"
New-Item -ItemType Directory -Path $run | Out-Null
# AgNesse 会在 wiki 旁写 .agnesse/，用副本运行可避免并发争写和污染工作区。
Copy-Item -LiteralPath "$wiki/AgNesseRoot" -Destination $run -Recurse
foreach ($meta in $pageMeta) {
  if ($meta.Name -notin $expected) {
    Remove-Item -LiteralPath "$run/AgNesseRoot/Gates/$($meta.File.Name)"
  }
}

$settings = @{
  JAVA_HOME_21_X64 = $javaHome; SE_AGNESSE_SLIM = "$agnesse/slim.py"; SE_AGNESSE_RUN = $run; SE_AGNESSE_REPO = $repo
  SE_AGNESSE_RECEIPTS = "$cache/receipts"; SE_AGNESSE_FRESH = if ($Fresh) { "1" } else { "0" }
  PYTHONUTF8 = "1"; PYTHONDONTWRITEBYTECODE = "1"
  # 按版本而非路径识别工具，终端与 Git hook 的 PATH 不同也能共用回执。
  SE_AGNESSE_TOOLS = @("lua -v", "busted --version", "luacheck --version", "emmylua_check --version", "git --version" |
    ForEach-Object -Parallel {
      $tool, $flag = $_ -split " "
      $text = (& $tool $flag 2>&1 | Out-String).Trim()
      if ($LASTEXITCODE -ne 0) { throw "无法读取 $tool 版本" }
      "$tool $text"
    } | Sort-Object) + "pwsh $($PSVersionTable.PSVersion)" -join "`n"
}
$saved = @{}
foreach ($name in $settings.Keys) {
  $saved[$name] = [Environment]::GetEnvironmentVariable($name)
  [Environment]::SetEnvironmentVariable($name, $settings[$name])
}
$watch = [Diagnostics.Stopwatch]::StartNew()
Push-Location -LiteralPath $repo
try {
  $output = @(& $java "-Dstdout.encoding=UTF-8" -jar "$agnesse/agnesse.jar" -d $run -c $target 2>&1 |
    ForEach-Object { $_.ToString() })
  $code = $LASTEXITCODE
} finally {
  Pop-Location
  foreach ($name in $saved.Keys) { [Environment]::SetEnvironmentVariable($name, $saved[$name]) }
}
$output | Set-Content -LiteralPath "$run/agnesse.log" -Encoding utf8NoBOM

# 测试系统异常终止时 AgNesse 仍可能退出 0，因此逐页核对结果与断言计数。
$start = [Array]::IndexOf($output, "{")
$json = if ($start -ge 0) {
  try { ($output[$start..($output.Count - 1)] -join "`n") | ConvertFrom-Json } catch { $null }
}
$passed = $code -eq 0
foreach ($name in $expected) {
  $rows = @($json.run.pages | Where-Object { $_.path -eq "Gates.$name" })
  $ok = $rows.Count -eq 1 -and $rows[0].status -eq "pass" -and $rows[0].counts.right -ge 1 -and
    $rows[0].counts.wrong -eq 0 -and $rows[0].counts.exceptions -eq 0
  $log = "$run/$name.log"
  $cached = (Test-Path -LiteralPath $log) -and "$(Get-Content -LiteralPath $log -TotalCount 1)".StartsWith("[cached]")
  $seconds = if ($cached) { "未变" } elseif ($rows.Count) { "{0:F1}s" -f ($rows[0].durationMillis / 1000) } else { "无结果" }
  Write-Output "[check] $(if ($ok) { 'PASS' } else { 'FAIL' }) $name $seconds"
  if (-not $ok) {
    $passed = $false
    if (Test-Path -LiteralPath $log) { Get-Content -LiteralPath $log -Tail 60 }
  }
}
if (-not $json -or ($code -ne 0 -and @(Get-ChildItem -LiteralPath $run -Filter "*.log").Count -le 1)) {
  $output | Select-Object -First 40
}
if ($skipped) { Write-Output "[check] 跳过慢页 $($skipped -join '、')，加 -All 运行" }
Write-Output ("[check] {0} {1:F1}s 日志 {2}" -f $(if ($passed) { "通过" } else { "失败" }),
  $watch.Elapsed.TotalSeconds, $run)
exit $(if ($passed) { 0 } else { 1 })
