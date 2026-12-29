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
$scene = Get-Content -Raw -LiteralPath "$root/common/domain/scene_config.lua"
$script = Get-Content -Raw -LiteralPath "$PSScriptRoot/m1_scene.lua"
$assets = & lua -e '
  local m = require("common.assets.migrated_manifest")
  local gate = require("common.assets.official_catalog").get_entry("scene_harbor_forcefield_gate")
  local muzzle = m.get_entry(m.DEFAULT_SHIP_KEY).calibration.muzzleOffset
  local ballistics = require("common.domain.ballistics")
  local ARC_SEGMENTS = 200
  local arc = {}
  for i = 0, ARC_SEGMENTS do arc[i + 1] = ballistics.cannon_arc(i / ARC_SEGMENTS) end
  print(string.format("{island=%q,reef=%q,rock=%q,gate=%q,muzzleY=%g,arc={%s}}",
    m.get_entry("island_2").prefabUri, m.get_entry("island_460").prefabUri, m.get_entry("island_431").prefabUri,
    gate.assetUri, muzzle.y, table.concat(arc, ",")))'
if ($LASTEXITCODE -ne 0) { throw "读取场景资源清单失败" }

function Invoke-Scene([string]$Mode, [string]$Restore = "", [string]$Owned = "") {
  if ($Restore.Contains("]]") -or $Owned.Contains("]]")) { throw "非法回执" }
  Assert-Target
  $layout = if ($Mode -eq "check") {
    Get-Content -Raw -LiteralPath "$PSScriptRoot/m3_scene.lua"
  }
  $lua = @"
local scene = (function()
$scene
end)().get_scene()
local run = (function()
$script
end)()
local m3 = (function()
$layout
end)()
return run(editor, Vector3.New, Quaternion.New, scene, $assets, "$Mode", [[$Restore]], [[$Owned]], Color3.FromRGB, MaterialParam.New, m3)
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
    objects = @(Read-Objects)
  }
}

function Read-Objects {
  $objects = @()
  $count = 0
  do {
    $total, $page = Invoke-Scene "objects$($objects.Count + 1)"
    if (-not $page -or ($objects.Count -and $count -ne [int]$total)) { throw "盘点过程中对象数量发生变化" }
    $count = [int]$total
    $objects += $page
  } while ($objects.Count -lt $count)
  if ($objects.Count -ne $count) { throw "盘点记录数与场景对象数不符" }
  return $objects
}

function Get-AddedObjects($Rows) {
  @($Rows) -cmatch '^(?:[^/|]+\|harbor_east(?:\||$)|harbor_east/|[^/|]+\|sea_environment(?:\||$)|sea_environment/|绕岛试航水面/SkinUnit\|水体材质(?:\||$)|海岛2/[^/|]+\|AG5(?:\||$)|海岛2/AG5/)'
}

function Get-Structure($Rows) {
  foreach ($row in $Rows) { ($row -split '\|', 3)[0..1] -join '|' }
}

Assert-Target
$report = Read-Scene
if ($Action -eq "Inspect") {
  $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$dir/inspect.json"
  return $report.roots
}
$before = $null
$applied = $null
$createdPath = Join-Path $dir "created.json"
$applyPath = Join-Path $dir "Apply.json"
if (Test-Path -LiteralPath $applyPath) {
  $applied = Get-Content -Raw -LiteralPath $applyPath | ConvertFrom-Json
  if (!$applied.objects) {
    # 早期回执把保存前的 Inspect 全量行另存为分页文本。
    $pages = Get-ChildItem -LiteralPath $dir -Filter "built-*.txt" -File |
      Where-Object BaseName -Match '^built-\d+$' | Sort-Object { [int]($_.BaseName -split '-')[1] }
    if ($pages) { $applied | Add-Member objects @(Get-Content -LiteralPath $pages.FullName) }
  }
}
$checks = @()
if (Test-Path -LiteralPath $baseline) {
  $before = Get-Content -Raw -LiteralPath $baseline | ConvertFrom-Json
  if (Compare-Object $before.prefabs $report.prefabs -CaseSensitive) { throw "预设已变化，请先复查差集" }
  if ($before.projectID -and $before.projectID -ne $project.projectID) { throw "回退基线属于其他地图" }
  if (!$before.objects -and (Test-Path -LiteralPath "$dir/original.json")) {
    $original = Get-Content -Raw -LiteralPath "$dir/original.json" | ConvertFrom-Json
    $before | Add-Member objects $original.objects
  } elseif (!$before.objects -and (Test-Path -LiteralPath "$dir/original.txt")) {
    $before | Add-Member objects @(Get-Content -LiteralPath "$dir/original.txt")
  }
}
if ($Action -in "Apply", "Rollback") {
  $added = @(Get-AddedObjects $report.objects)
  if (!$before) {
    if ($Action -eq "Rollback" -or $report.dirty -or $added.Count -or $applied -or (Test-Path -LiteralPath $createdPath)) {
      throw "首次布景需从已保存且无 AG5 和东港的原场景建立回退基线，复跑请使用原回执目录"
    }
    $report.projectID = $project.projectID
    $report | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $baseline
    $before = $report
  }
  if (!$before.objects -or (Get-AddedObjects $before.objects)) { throw "原场景缺少全量基线或已有同名子树" }
  if ($added.Count) {
    $created = if (Test-Path -LiteralPath $createdPath) {
      Get-Content -Raw -LiteralPath $createdPath | ConvertFrom-Json
    } elseif ($applied.objects) {
      # 历史布景按原场景和首次成功布景的全量差集认领。
      Get-AddedObjects $applied.objects
    }
    if (!$created -or (Compare-Object @(Get-Structure $created) @(Get-Structure $added) -CaseSensitive)) {
      throw "当前子树与本批创建记录不符"
    }
  }
}
if ($Action -eq "Apply") {
  if (!$added.Count) {
    if (Compare-Object $before.poses $report.poses -CaseSensitive) { throw "原场景位姿发生变化" }
    Invoke-Scene "prepare"
    $created = @(Get-AddedObjects @(Read-Objects))
    if (!$created.Count) { throw "缺少本批新增子树" }
    $created | ConvertTo-Json | Set-Content -LiteralPath $createdPath
  }
  foreach ($step in @("island", "berths")) {
    Invoke-Scene $step
    Start-Sleep -Milliseconds 250
  }
}
if ($Action -eq "Rollback") {
  $owned = @(Get-AddedObjects $applied.objects)
  if (!$owned.Count -or (Compare-Object $owned $added -CaseSensitive)) {
    throw "回退前需核对成功布景回执与当前新增子树的完整差集"
  }
  Invoke-Scene "rollback" ($before.poses -join "~") ($owned -join "~")
} else {
  $checks = @(Invoke-Scene "check")
  $checks
}
$after = if ($Action -eq "Check") { $report } else { Read-Scene }
$after.checks = $checks
if ($before) {
  $after.rootDiff = @(Compare-Object $before.roots $after.roots -CaseSensitive)
  $after.prefabDiff = @(Compare-Object $before.prefabs $after.prefabs -CaseSensitive)
  if ($after.prefabDiff.Count) { throw "本轮预设发生变化" }
  if ($Action -eq "Rollback" -and ($after.rootDiff.Count -or (Compare-Object $before.poses $after.poses -CaseSensitive))) {
    throw "回退后原场景与基线不符"
  }
  if ($Action -eq "Rollback" -and $before.projectID -and (Compare-Object $before.objects $after.objects -CaseSensitive)) {
    throw "回退后全图对象与基线不符"
  }
}
if ($Action -in "Apply", "Check" -and $applied) {
  $after.applyDiff = [ordered]@{}
  $after.objectsCompared = [bool]$applied.objects
  $keys = @("roots", "prefabs", "poses", "checks")
  if ($after.objectsCompared) { $keys += "objects" }
  foreach ($key in $keys) {
    $after.applyDiff[$key] = @(Compare-Object $applied.$key $after.$key -CaseSensitive).Count
  }
}
$changed = $after.applyDiff -and ($after.applyDiff.Values -ne 0)
$name = if ($changed -and $Action -eq "Apply") { "Apply-mismatch" } else { $Action }
$after | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$dir/$name.json"
if ($changed) { throw "与布景回执存在差异，请查看 $name.json" }
