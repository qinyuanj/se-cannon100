# 从固定的 master commit 构建 AgNesse，产物缓存后复用。由 tools/check.ps1 调用。
param(
  [Parameter(Mandatory)][string]$Commit,
  [Parameter(Mandatory)][string]$Destination,
  [Parameter(Mandatory)][string]$JavaHome
)

$ErrorActionPreference = "Stop"
$source = Join-Path ([IO.Path]::GetTempPath()) "agn-$([guid]::NewGuid().ToString('N').Substring(0, 8))"
$previousJava = $env:JAVA_HOME
New-Item -ItemType Directory -Path $source | Out-Null
Push-Location -LiteralPath $source
try {
  Write-Host "[check] 首次构建 AgNesse $Commit"
  # 上游构建用 git ls-files 收集内置 wiki，必须是 Git 检出。wiki 目录很深，需放开 Windows 路径长度限制。
  foreach ($step in @(
      @("init", "-q"),
      @("config", "core.longpaths", "true"),
      @("-c", "core.autocrlf=false", "fetch", "-q", "--depth", "1", "https://github.com/unclebob/agnesse.git", $Commit),
      @("-c", "core.autocrlf=false", "checkout", "-q", "FETCH_HEAD"))) {
    & git @step | Out-Host
    if ($LASTEXITCODE -ne 0) { throw "获取 AgNesse 源码失败 git $step" }
  }
  if ((& git rev-parse HEAD) -cne $Commit) { throw "AgNesse 源码 commit 不符" }
  $env:JAVA_HOME = $JavaHome
  & ./gradlew.bat --no-daemon --quiet standaloneJar | Out-Host
  if ($LASTEXITCODE -ne 0) { throw "AgNesse 构建失败" }
  $jars = @(Get-ChildItem build/libs -Filter *-standalone.jar)
  if ($jars.Count -ne 1) { throw "AgNesse 构建产物数量异常 $($jars.Count)" }
  New-Item -ItemType Directory -Force -Path $Destination | Out-Null
  Copy-Item -LiteralPath slim/python/slim.py -Destination $Destination -Force
  # jar 最后就位，它存在即表示构建完整。
  $part = Join-Path $Destination "agnesse.$PID.part"
  Copy-Item -LiteralPath $jars[0].FullName -Destination $part
  [IO.File]::Move($part, (Join-Path $Destination "agnesse.jar"), $true)
} finally {
  Pop-Location
  $env:JAVA_HOME = $previousJava
  Remove-Item -LiteralPath $source -Recurse -Force -ErrorAction SilentlyContinue
}
