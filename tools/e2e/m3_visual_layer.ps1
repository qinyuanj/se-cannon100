# M3 五岛四港视觉层静态布景编辑态脚本。
# 缺省 Plan 零写入；任何写操作须显式传 -Apply，任何删除须同时传 -AllowDelete：
# -Apply（或 -Action Apply -Apply）幂等落盘（清理多余旧件须额外传 -AllowDelete）；
# -Check（或 -Action Check）只读校验；
# -Rollback / -Action Rollback 缺省只读回滚预演，显式传 -Apply -AllowDelete 执行回滚（支持 -Group / -Batch 局部回滚）；
# -Action Snapshot / Verify 用于保存重开前后逐行全量比对（含 Lighting/Fog 持久化核查）。
[CmdletBinding()]
param(
  [ValidateSet("Plan","Apply","Check","Rollback","Snapshot","Verify")]
  [string]$Action = "Plan",
  [string]$Batch = "v1",
  [ValidateSet("","harbor_markers","island_landmarks","sea_boundaries")]
  [string]$Group = "",
  [string]$OutDir = "tmp/m3-visual-layer",
  [string]$EditorInstance = "百人海战大乱斗",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [switch]$Apply,
  [switch]$Check,
  [switch]$Rollback,
  [switch]$AllowDelete
)

$ErrorActionPreference = "Stop"
$root = (Resolve-Path "$PSScriptRoot/../..").Path
if ((Get-Location).Path -ne $root) { throw "请在仓库根目录执行" }
$workspace = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
if ($LASTEXITCODE -ne 0) { throw "请先绑定本图" }
$project = Get-Content -Raw -LiteralPath (Join-Path $workspace "eggy.json") | ConvertFrom-Json
$targetName = "百人海战大乱斗"
$dir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$batchExplicit = $PSBoundParameters.ContainsKey("Batch")

$effectiveAction = $Action
if ($Rollback) { $effectiveAction = "Rollback" }
elseif ($Check) { $effectiveAction = "Check" }
elseif ($Action -eq "Plan" -and $Apply) { $effectiveAction = "Apply" }

# AGENTS.md 安全默认值：写操作必须显式传 -Apply，删除计划必须同时传 -AllowDelete。
if ($effectiveAction -eq "Apply" -and !$Apply) {
  $effectiveAction = "Plan"
}
if ($effectiveAction -eq "Rollback") {
  if (!$Apply) {
    $effectiveAction = "RollbackPlan"
  } elseif (!$AllowDelete) {
    throw "执行 Rollback 删除视觉层节点须同时传 -Apply -AllowDelete"
  }
}

function Read-Editor([string[]]$Arguments) {
  $raw = & $CliPath --editor-instance $EditorInstance --json --timeout 70 @Arguments
  $reply = $raw | ConvertFrom-Json
  if ($LASTEXITCODE -ne 0 -or $reply.success -eq $false) {
    throw "$($Arguments[0]) $($reply.error.message)"
  }
  return $reply
}

function Assert-Target {
  $st = Read-Editor @("status")
  if (!$project.projectID -or $project.projectID -ne $st.map_id -or $st.map_name -cne $targetName -or
      !$st.is_se_mode -or !$st.edit_mode -or $st.in_game_runtime -or $st.editor_state -ne "idle") {
    throw "目标必须是绑定的 SE 百人图空闲编辑态"
  }
}

# 仅序列化本地纯 Lua 规划表，编辑态不直接 require 仓库模块。
$planLua = & lua -e '
  local function literal(value)
    if type(value) ~= "table" then return string.format("%q", value) end
    local fields = {}
    for k, v in pairs(value) do
      fields[#fields + 1] = "[" .. literal(k) .. "]=" .. literal(v)
    end
    table.sort(fields)
    return "{" .. table.concat(fields, ",") .. "}"
  end
  print(literal(require("tools.e2e.m3_visual_layer").plan()))'
if ($LASTEXITCODE -ne 0) { throw "无法生成视觉层规划表" }
$scriptSource = Get-Content -Raw -LiteralPath "$PSScriptRoot/m3_visual_layer.lua"

function Invoke-Visual([string]$Mode) {
  Assert-Target
  $batchLiteral = $Batch.Replace('\', '\\').Replace('"', '\"')
  $groupLiteral = $Group.Replace('\', '\\').Replace('"', '\"')
  $allowDeleteFlag = if ($AllowDelete) { "true" } else { "false" }
  $batchExplicitFlag = if ($batchExplicit) { "true" } else { "false" }
  $lua = @"
local visual = (function()
$scriptSource
end)()
local plan = $planLua
local color4 = (Color and Color.New) or function(r, g, b, a) return Color3.FromRGB(r, g, b) end
local opts = {
  batch = "$batchLiteral",
  batchExplicit = $batchExplicitFlag,
  group = "$groupLiteral" ~= "" and "$groupLiteral" or nil,
  allowDelete = $allowDeleteFlag,
}
local rows = visual.run(editor, Vector3.New, Quaternion.New, Color3.FromRGB, color4, MaterialParam.New, plan, "$Mode", "$batchLiteral", opts)
return table.concat(rows, "~")
"@
  $file = Join-Path $dir "visual-run.lua"
  Set-Content -LiteralPath $file -Value $lua -Encoding utf8NoBOM
  $reply = Read-Editor @("exec", "--platform", "editor", "--expect-edit-mode", "--file", $file, "--exec-timeout", "55")
  if ($reply.execution_mode -ne "sync_eval" -or $reply.result_truncated -or $reply.result -isnot [string]) {
    throw "未取得完整同步回执，请先核对当前场景"
  }
  return $reply.result.Split("~")
}

function Read-FogState {
  Assert-Target
  $lua = @'
local lighting = editor:GetService("Lighting")
local fogs = {}
for _, child in ipairs(lighting:GetChildren()) do
  if child:GetUnitType() == "Fog" then
    local okE, en = pcall(function() return child:GetProperty("Enabled") end)
    local okD, den = pcall(function() return child:GetProperty("AtmosphericDensity") end)
    local okS, sd = pcall(function() return child:GetProperty("AtmosphericStartDistance") end)
    local okF, ed = pcall(function() return child:GetProperty("AtmosphericEndDistance") end)
    fogs[#fogs + 1] = string.format("%s|enabled=%s|density=%s|start=%s|end=%s",
      child.Name, tostring(okE and en or nil), tostring(okD and den or nil),
      tostring(okS and sd or nil), tostring(okF and ed or nil))
  end
end
return "fog_count=" .. tostring(#fogs) .. (#fogs > 0 and ("~" .. table.concat(fogs, "~")) or "")
'@
  $file = Join-Path $dir "fog-inspect.lua"
  Set-Content -LiteralPath $file -Value $lua -Encoding utf8NoBOM
  $reply = Read-Editor @("exec", "--platform", "editor", "--expect-edit-mode", "--file", $file, "--exec-timeout", "30")
  if ($reply.execution_mode -ne "sync_eval" -or $reply.result -isnot [string]) {
    throw "无法读取 Lighting/Fog 状态"
  }
  return $reply.result.Split("~")
}

function Read-FullSnapshot {
  & "$PSScriptRoot/m1_scene.ps1" -EditorInstance $EditorInstance -Action Check -OutDir "$dir/inventory" -CliPath $CliPath | Out-Null
  $inv = Get-Content -Raw -LiteralPath "$dir/inventory/Check.json" | ConvertFrom-Json
  if ($inv.prefabs.Count -lt 92 -or !$inv.objects) { throw "场景或预设基线异常" }
  $geom = @(& "$PSScriptRoot/m3_scene.ps1" -EditorInstance $EditorInstance -Action Check -OutDir "$dir/m3-check" -CliPath $CliPath)
  $fog = @(Read-FogState)
  $inv | Add-Member projectID $project.projectID
  $inv | Add-Member geometry $geom
  $inv | Add-Member fogState $fog
  return $inv
}

function Assert-Same($Old, $New, $Keys) {
  foreach ($key in $Keys) {
    $delta = @(Compare-Object $Old.$key $New.$key -CaseSensitive)
    if ($delta.Count) {
      $delta | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath "$dir/delta-$key.json"
      throw "$key 存在 $($delta.Count) 条差异"
    }
  }
}

Assert-Target
if ($effectiveAction -in "Plan", "Apply", "Check", "RollbackPlan", "Rollback") {
  Invoke-Visual $effectiveAction
  return
}

$dirty = (Read-Editor @("map", "dirty")).dirty
if ($null -eq $dirty) { throw "未取得地图保存状态" }
$now = Read-FullSnapshot
$now | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$dir/current.json" -Encoding utf8NoBOM
$snapshotFile = Join-Path $dir "Snapshot.json"

if ($effectiveAction -eq "Snapshot") {
  Copy-Item -LiteralPath "$dir/current.json" -Destination $snapshotFile -Force
  "Snapshot objects=$($now.objects.Count) roots=$($now.roots.Count) prefabs=$($now.prefabs.Count) dirty=$($now.dirty) $($now.fogState -join ' ')"
  return
}

if (!(Test-Path -LiteralPath $snapshotFile)) { throw "缺少保存前快照 $snapshotFile" }
$saved = Get-Content -Raw -LiteralPath $snapshotFile | ConvertFrom-Json
if ($saved.projectID -ne $project.projectID) { throw "快照属于其他地图" }
Assert-Same $saved $now @("objects", "prefabs", "roots", "poses", "checks", "geometry", "fogState")
if ($dirty -or $now.dirty) { throw "重开后地图有未保存修改" }
Copy-Item -LiteralPath "$dir/current.json" -Destination "$dir/Verify-compared.json" -Force
"差异 objects=0 prefabs=0 roots=0 poses=0 checks=0 geometry=0 fogState=0"
"Verify objects=$($now.objects.Count) roots=$($now.roots.Count) prefabs=$($now.prefabs.Count) dirty=$($now.dirty) $($now.fogState -join ' ')"
