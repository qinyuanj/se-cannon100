# 只作用于显式选中的本图空闲编辑器。保存和重开由操作者在核对回执后单独执行。
param(
  [Parameter(Mandatory)][string]$EditorInstance,
  [ValidateSet("Inspect","Apply","Check","Rollback")][string]$Action = "Check",
  [string]$OutDir = "tmp/m1-scene",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe")
)

$ErrorActionPreference = "Stop"
$root = (Resolve-Path "$PSScriptRoot/../..").Path
if ((Get-Location).Path -ne $root) { throw "请在仓库根目录执行" }
$workspace = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
if ($LASTEXITCODE -ne 0) { throw "请先绑定本图" }
$project = Get-Content -Raw -LiteralPath (Join-Path $workspace "eggy.json") | ConvertFrom-Json
$dir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$baseline = Join-Path $dir "before.json"

function Invoke-Editor([string[]]$Arguments) {
  $raw = & $CliPath --editor-instance $EditorInstance --json --timeout 60 @Arguments
  $reply = $raw | ConvertFrom-Json
  if ($LASTEXITCODE -ne 0 -or $reply.success -eq $false) { throw "$($Arguments[0]) $($reply.error.message)" }
  return $reply
}

function Assert-Target {
  $st = Invoke-Editor @("status")
  if (!$project.projectID -or $project.projectID -ne $st.map_id -or $st.map_name -ne "百人海战大乱斗" -or
      !$st.is_se_mode -or !$st.edit_mode -or $st.in_game_runtime -or $st.editor_state -ne "idle") {
    throw "目标必须是绑定的 SE 百人图，且处于空闲编辑态"
  }
}

# 编辑态没有地图运行时的 require，注入同一份纯 Lua 配置和清单中已选配的 URI。
$scene = Get-Content -Raw -LiteralPath "$root/common/m1/scene_config.lua"
$script = Get-Content -Raw -LiteralPath "$PSScriptRoot/m1_scene.lua"
$assets = & lua -e '
  local m = require("common.assets.migrated_manifest")
  local gate = require("common.assets.official_catalog").get_entry("scene_harbor_forcefield_gate")
  print(string.format("{island=%q,reef=%q,rock=%q,gate=%q}",
    m.get_entry("island_2").prefabUri, m.get_entry("island_460").prefabUri, m.get_entry("island_431").prefabUri, gate.assetUri))'
if ($LASTEXITCODE -ne 0) { throw "读取场景资源清单失败" }

function Invoke-Scene([string]$Mode, [string]$Restore = "") {
  Assert-Target
  $lua = @"
local scene = (function()
$scene
end)().get_scene()
local run = (function()
$script
end)()
return run(editor, Vector3.New, Quaternion.New, scene, $assets, "$Mode", [[$Restore]])
"@
  $file = Join-Path $dir "scene-run.lua"
  Set-Content -LiteralPath $file -Value $lua -Encoding utf8NoBOM
  $result = Invoke-Editor @("exec","--platform","editor","--expect-edit-mode","--file",$file,"--exec-timeout","50")
  if ($result.execution_mode -ne "sync_eval" -or $result.result_truncated -or $result.result -isnot [string]) {
    throw "未取得完整同步回执，请先检查本轮对象再重试"
  }
  return $result.result.Split("~")
}

function Read-Scene {
  $dirty = Invoke-Editor @("map","dirty")
  if ($null -eq $dirty.dirty) { throw "无法确认地图保存状态" }
  return [ordered]@{
    dirty = $dirty.dirty
    roots = @(Invoke-Scene "roots")
    prefabs = @(Invoke-Scene "prefabs")
    poses = @(Invoke-Scene "poses")
  }
}

Assert-Target
$report = Read-Scene
if ($Action -eq "Inspect") {
  $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$dir/inspect.json"
  return $report.roots
}
if ($Action -eq "Apply") {
  if (!(Test-Path -LiteralPath $baseline)) {
    if ($report.dirty -or ($report.roots -contains "Folder|harbor_east")) {
      throw "首次布景需从已保存的原场景建立回退基线，复跑请使用原回执目录"
    }
    $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $baseline
  }
  foreach ($step in @("island", "harbor", "berths")) {
    Invoke-Scene $step
    Start-Sleep -Milliseconds 250
  }
}
if ($Action -eq "Rollback") {
  $before = Get-Content -Raw -LiteralPath $baseline | ConvertFrom-Json
  if (Compare-Object $before.prefabs $report.prefabs) { throw "预设已变化，请先复查差集" }
  $poses = $before.poses -join "~"
  if ($poses.Contains("]]")) { throw "非法回执" }
  Invoke-Scene "rollback" $poses
} else {
  $checks = @(Invoke-Scene "check")
  $checks
}
$after = Read-Scene
$after.checks = $checks
if (Test-Path -LiteralPath $baseline) {
  $before = Get-Content -Raw -LiteralPath $baseline | ConvertFrom-Json
  $after.rootDiff = @(Compare-Object $before.roots $after.roots)
  $after.prefabDiff = @(Compare-Object $before.prefabs $after.prefabs)
  if ($after.prefabDiff.Count) { throw "本轮预设发生变化" }
  if ($Action -eq "Rollback" -and ($after.rootDiff.Count -or (Compare-Object $before.poses $after.poses))) {
    throw "回退后原场景与基线不符"
  }
}
$after | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$dir/$Action.json"
