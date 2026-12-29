# 在仓库根执行。缺省仅盘点；保存和重开由操作者在全图比对通过后分别执行。
[CmdletBinding()]
param(
  [ValidateSet("Plan","Before","Place","Check","Snapshot","Verify")]
  [string]$Action = "Plan",
  [ValidatePattern('^[a-z_]+$')][string]$Site,
  [string]$OutDir = "tmp/m3-scene",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [switch]$Apply
)

$ErrorActionPreference = "Stop"
$root = (Resolve-Path "$PSScriptRoot/../..").Path
if ((Get-Location).Path -ne $root) { throw "请在仓库根目录执行" }
$workspace = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
if ($LASTEXITCODE -ne 0) { throw "请先绑定本图" }
$project = Get-Content -Raw -LiteralPath (Join-Path $workspace "eggy.json") | ConvertFrom-Json
$target = "百人海战大乱斗"
$dir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$beforeFile = Join-Path $dir "Before.json"

function Read-Editor([string[]]$Arguments) {
  $reply = & $CliPath --editor-instance $target --json --timeout 70 @Arguments | ConvertFrom-Json
  if ($LASTEXITCODE -ne 0 -or $reply.success -eq $false) { throw "$($Arguments[0]) $($reply.error.message)" }
  return $reply
}

function Assert-Target {
  $st = Read-Editor @("status")
  if (!$project.projectID -or $project.projectID -ne $st.map_id -or $st.map_name -cne $target -or
      !$st.is_se_mode -or !$st.edit_mode -or $st.in_game_runtime -or $st.editor_state -ne "idle") {
    throw "目标必须是绑定的 SE 百人图空闲编辑态"
  }
}

# 仅序列化本地公开配置。编辑态不读取仓库或宿主模块。
$plan = & lua -e '
  local function literal(value)
    if type(value) ~= "table" then return string.format("%q", value) end
    local fields = {}
    for k,v in pairs(value) do
      fields[#fields+1] = "[" .. literal(k) .. "]=" .. literal(v)
    end
    table.sort(fields)
    return "{" .. table.concat(fields, ",") .. "}"
  end
  print(literal(require("tools.e2e.m3_scene").plan()))'
if ($LASTEXITCODE -ne 0) { throw "无法读取海图" }
$script = Get-Content -Raw -LiteralPath "$PSScriptRoot/m3_scene.lua"

function Invoke-Scene([string]$Mode) {
  Assert-Target
  $lua = @"
local scene = (function()
$script
end)()
local plan = $plan
local world = editor:GetService("World")
local rows = {}
if "$Mode" == "Check" then
  local selected = "$Site"
  if selected == "" then selected = nil end
  return table.concat(scene.check(world, editor:GetService("DebugService"), Vector3.New, plan, selected), "~")
end
for _, site in ipairs(plan.sites) do
  if "$Site" == "" or "$Site" == site.id then
    local state = scene.inspect(world, site)
    if "$Mode" == "Place" then
      local added = scene.place(world, Vector3.New, site)
      if added > 0 then editor:GetService("Selection"):Set({}) end
      state = "created=" .. added
    end
    if "$Mode" == "Owned" then
      if state == "owned" then rows[#rows+1] = site.root end
    else
      rows[#rows+1] = site.id .. "|" .. state
    end
  end
end
assert(#rows > 0, "海图中没有该岛港")
return table.concat(rows, "~")
"@
  $file = Join-Path $dir "current.lua"
  Set-Content -LiteralPath $file -Value $lua -Encoding utf8NoBOM
  $r = Read-Editor @("exec","--platform","editor","--expect-edit-mode","--file",$file,"--exec-timeout","55")
  if ($r.execution_mode -ne "sync_eval" -or $r.result_truncated -or $r.result -isnot [string]) {
    throw "未取得完整同步回执，请先核对当前场景"
  }
  return $r.result.Split("~")
}

# 使用 M1 的分页盘点和原图专项检查，逐项比较，保留两个同名出生点。
function Read-Inventory {
  & "$PSScriptRoot/m1_scene.ps1" -EditorInstance $target -Action Check -OutDir "$dir/inventory" -CliPath $CliPath | Out-Null
  $result = Get-Content -Raw -LiteralPath "$dir/inventory/Check.json" | ConvertFrom-Json
  if ($result.prefabs.Count -ne 92 -or !$result.objects) { throw "场景或预设基线异常" }
  $result | Add-Member projectID $project.projectID
  return $result
}

function Read-Before {
  $before = Get-Content -Raw -LiteralPath $beforeFile | ConvertFrom-Json
  if ($before.projectID -ne $project.projectID -or $before.dirty -or !$before.objects) { throw "非本图有效基线" }
  return $before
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
$dirty = (Read-Editor @("map","dirty")).dirty
if ($null -eq $dirty) { throw "未取得地图保存状态" }
$states = @(Invoke-Scene "Plan")
if ($Action -eq "Plan" -or ($Action -eq "Place" -and !$Apply)) {
  $states
  return
}
if ($Action -eq "Place") {
  if (!$Site -or !(Test-Path -LiteralPath $beforeFile)) { throw "请指定单个岛港并先保存 Before" }
  Read-Before | Out-Null
  Invoke-Scene "Place"
  Start-Sleep -Milliseconds 250
  Invoke-Scene "Check"
  return
}
if ($Action -eq "Check") {
  Invoke-Scene "Check"
  return
}
if ($Site) { throw "全图盘点请省略 Site" }
if ($Action -eq "Before") {
  if ($dirty -or ($states -match '\|owned$') -or (Test-Path -LiteralPath $beforeFile)) {
    throw "首次盘点须从已保存的空闲原图开始，复跑请复用原目录"
  }
  $before = Read-Inventory
  if ($before.dirty) { throw "盘点过程中场景发生变化" }
  $before | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $beforeFile
  "before objects=$($before.objects.Count) roots=$($before.roots.Count) prefabs=$($before.prefabs.Count)"
  return
}

$before = Read-Before
$checks = @(Invoke-Scene "Check")
$now = Read-Inventory
$now | Add-Member geometry $checks
$now | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$dir/current.json"
Assert-Same $before $now @("prefabs","poses","checks")
# 逐行保留原场景，新增件只能位于海图指定的七棵子树。
$added = @(Invoke-Scene "Owned" | ForEach-Object { [regex]::Escape($_) }) -join '|'
$pattern = "^(?:[^/|]+\|(?:$added)(?:\||$)|(?:$added)/)"
$original = @($now.objects -cnotmatch $pattern)
Assert-Same $before @{ objects = $original } @("objects")
$islandCount = 1 + @($before.objects -cmatch '^海岛2/').Count
$portCount = 1 + @($before.objects -cmatch '^harbor_east/').Count
$expected = $before.objects.Count + 4 * $islandCount + 3 * $portCount
if ($now.roots.Count -ne $before.roots.Count + 7 -or $now.objects.Count -ne $expected) {
  throw "岛港数量、子树结构或临时件异常"
}

$snapshot = Join-Path $dir "Snapshot.json"
if ($Action -eq "Snapshot" -and !(Test-Path -LiteralPath $snapshot)) {
  Copy-Item -LiteralPath "$dir/current.json" -Destination $snapshot
} else {
  $saved = Get-Content -Raw -LiteralPath $snapshot | ConvertFrom-Json
  if ($saved.projectID -ne $project.projectID) { throw "快照属于其他地图" }
  Assert-Same $saved $now @("objects","prefabs","roots","poses","checks","geometry")
  if ($Action -eq "Verify" -and ($dirty -or $now.dirty)) { throw "重开后地图有未保存修改" }
  Copy-Item -LiteralPath "$dir/current.json" -Destination "$dir/$Action-compared.json" -Force
  "差异 objects=0 prefabs=0 roots=0 poses=0 checks=0 geometry=0"
}
"$Action objects=$($now.objects.Count) roots=$($now.roots.Count) prefabs=$($now.prefabs.Count) dirty=$($now.dirty)"
