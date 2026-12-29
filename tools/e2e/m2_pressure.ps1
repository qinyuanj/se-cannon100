# SE Studio PC 负载。预览只列计划，-Apply 才部署独立域、试玩并恢复默认入口。
param(
  [string]$EditorInstance = "百人海战大乱斗",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [string]$OutDir = "tmp/m2-load",
  [ValidateSet(8, 32, 64, 100)][int[]]$Size = @(8, 32, 64, 100),
  [switch]$Initial,
  [switch]$Persistent,
  [switch]$Apply
)

$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
if ((Get-Location).ProviderPath -ne $repo) { throw "请在仓库根运行" }
$tier = if ($Initial) { 1 } else { 7 }
$storage = if ($Persistent) { "DataStore" } else { "Snapshot" }
Write-Host "计划 $($Size -join ' → ') 艘，舰体 $tier 阶，独立 $storage，输出 $OutDir"
if (-not $Apply) { return }

. "$PSScriptRoot/playtest_workspace.ps1"
. "$PSScriptRoot/m1_stage.ps1"
$suite = @{ map = Confirm-M1Editor }
$originalBinding = $env:EGGY_WORKSPACE
$stage = [IO.Directory]::CreateTempSubdirectory("m2-load-").FullName
try {
  $env:EGGY_WORKSPACE = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
  if ($LASTEXITCODE -ne 0) { throw "宿主绑定失败" }
  foreach ($realm in "client", "common", "server") {
    Copy-Item -LiteralPath $realm -Destination $stage -Recurse
  }
  foreach ($count in $Size) {
    $token = [guid]::NewGuid().ToString("N").Substring(0, 12)
    $scope = "m1_contest_load$token"
    $folder = Join-Path $OutDir "$count-lv$tier-$storage-$token"
    Write-Host "Load$count $scope $folder"
    Set-M1Stage $stage $scope $false -FullTier:(!$Initial) -Persistent:$Persistent
    $options = @("-EditorInstance", $EditorInstance, "-CliPath", $CliPath, "-OutDir", $folder,
      "-Scenario", "Load$count", "-TestScope", $scope)
    if (-not $Initial) { $options += "-FullTier" }
    if ($Persistent) { $options += "-Persistent" }
    try {
      Install-M1Build $stage | Out-Null
      & pwsh -NoProfile -File "$PSScriptRoot/m0_smoke.ps1" @options
      if ($LASTEXITCODE -ne 0) { throw "Load$count 失败，检查 $folder/summary.json" }
    } finally {
      Install-M1Build $repo -Restore | Out-Null
    }
  }
} finally {
  $env:EGGY_WORKSPACE = $originalBinding
  $resolved = (Resolve-Path -LiteralPath $stage).ProviderPath
  if ((Split-Path $resolved -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\', '/') -and
      (Split-Path $resolved -Leaf) -like 'm2-load-*') {
    Remove-Item -LiteralPath $resolved -Recurse -Force
  }
}
