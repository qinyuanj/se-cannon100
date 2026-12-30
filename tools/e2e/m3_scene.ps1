# 现图沿用同一 -OutDir：Before → Repair -Apply → StaticVisual -Apply → StaticObstacles -Apply
# → Check → Snapshot → 保存重开 → Verify。静态回退按第二阶段、第一阶段逆序执行。
# Rollback 预演后显式加 -Apply -AllowDelete，仅删除本批浅滩。旧样板仍走 Before → Place -Site ... -Apply。
[CmdletBinding()]
param(
  [ValidateSet("Plan","Before","Place","Repair","Rollback","StaticVisual","StaticObstacles",
    "RollbackStaticVisual","RollbackStaticObstacles","Check","Snapshot","Verify")]
  [string]$Action = "Plan",
  [ValidatePattern('^[a-z_]+$')][string]$Site,
  [string]$OutDir = "tmp/m3-scene",
  [string]$EditorInstance = "百人海战大乱斗",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [switch]$Apply,
  [switch]$AllowDelete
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
  $reply = & $CliPath --editor-instance $EditorInstance --json --timeout 70 @Arguments | ConvertFrom-Json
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

function Invoke-Scene([string]$Mode, [string]$Batch, [int]$Group) {
  Assert-Target
  $revision = if ($Batch) { '"{0:N}"' -f [guid]$Batch } else { 'nil' }
  $static = $Mode -in "PlanVisual","ApplyVisual","CheckVisual","RollbackVisual",
    "PlanObstacles","ApplyObstacles","CheckObstacles","RollbackObstacles","CheckAll"
  $staticFlag = if ($static) { "true" } else { "false" }
  $lua = @"
local scene = (function()
$script
end)()
local plan = $plan
local world = editor:GetService("World")
local rows = {}
if $staticFlag then
  return table.concat(scene.static_optimize(world, plan, "$Mode"), "~")
end
if "$Mode" == "Check" or "$Mode" == "GeometryCheck" then
  local selected = "$Site"
  if selected == "" then selected = nil end
  local requireStatic = "$Mode" == "Check"
  return table.concat(scene.check(world, editor:GetService("DebugService"), Vector3.New, plan, selected, $revision, requireStatic), "~")
end
if "$Mode" ~= "Sites" and "$Mode" ~= "Place" and "$Mode" ~= "Owned" then
  local result = scene.repair(world, Vector3.New, plan, "$Mode", $revision, $Group)
  if result then return table.concat(result, "~") end
  editor:GetService("Selection"):Set({})
  return "$Mode"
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
  & "$PSScriptRoot/m1_scene.ps1" -EditorInstance $EditorInstance -Action Check -OutDir "$dir/inventory" -CliPath $CliPath | Out-Null
  $result = Get-Content -Raw -LiteralPath "$dir/inventory/Check.json" | ConvertFrom-Json
  # M1 迁入后有 92 个预设，现图已追加界面等资源。保存重开逐行比对本次盘点。
  if ($result.prefabs.Count -lt 92 -or !$result.objects) { throw "场景或预设基线异常" }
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

# 只在与修订前比对时略去 Check 已逐项核验的字段。快照与重开始终逐行全量比对。
function Get-BaselineObjects($Rows) {
  :objects foreach ($row in $Rows) {
    $fields = $row.Split('|')
    switch -Regex -CaseSensitive ($row) {
      '^sea_environment/RenderUnit\|shoal_(island_(center|northwest|southwest|southeast)|harbor_(north|south|west)_[1-4])\|' { continue objects }
      '^WorldUnit\|大地板\|' {
        $fields[2] = $fields[2] -replace ',[^,]+,',',Y,'
        $fields[6] = $fields[7] = ''
      }
      '^harbor_(\w+)/RenderUnit\|harbor_\1_gate_[1-4]\|' { $fields[2] = $fields[4] = '' }
      # #110 在几何修订之后关闭双出生点查询。
      '^SpawnLocationUnit\|出生点\|' { $fields[9] = '' }
      # #110 两阶段静态优化是预期变化，快照与重开仍按真实值逐行比对。
      '(?:^|/)WorldUnit\|' { $fields[12] = '' }
      '(?:^|/)RenderUnit\|' { $fields[8] = '' }
      '^绕岛试航水面/SkinUnit\|' { $fields[3] = '' }
    }
    $fields -join '|'
  }
}

Assert-Target
$dirty = (Read-Editor @("map","dirty")).dirty
if ($null -eq $dirty) { throw "未取得地图保存状态" }
if ($Site -and $Action -notin "Plan","Place","Check") { throw "全图操作请省略 Site" }
$states = @(Invoke-Scene "Sites")
$expanded = @($states -match '\|owned$').Count -eq 7
if ($Action -eq "Plan" -or ($Action -eq "Place" -and !$Apply)) {
  $states
  if ($expanded) { Invoke-Scene "Plan" }
  return
}
if ($Action -in "Repair","Rollback") {
  if (!$expanded) { throw "修订需要完整五岛四港" }
  if ($Action -eq "Repair" -and !$Apply) {
    Invoke-Scene "Plan"
    return
  }
  $before = Read-Before
  if (!$before.revision) { throw "请先从现图创建独立的 Before 回执" }
  if ($Action -eq "Rollback") {
    Invoke-Scene "UndoPlan" $before.revision
    if (!$Apply) { return }
    if (!$AllowDelete) { throw "回退删除本批浅滩须同时传 -Apply -AllowDelete" }
    Invoke-Scene "Rollback" $before.revision
    Invoke-Scene "GeometryCheck"
    $now = Read-Inventory
    Assert-Same $before $now @("prefabs","roots","poses","checks")
    Assert-Same @{ objects = @(Get-BaselineObjects $before.objects) } `
      @{ objects = @(Get-BaselineObjects $now.objects) } @("objects")
    return
  }
  Invoke-Scene "Floor" $before.revision
  foreach ($group in 1,2) {
    Invoke-Scene "Shoals" $before.revision $group
    Start-Sleep -Milliseconds 250
  }
  Invoke-Scene "Walls" $before.revision
  Invoke-Scene "GeometryCheck" $before.revision
  return
}
if ($Action -in "StaticVisual","StaticObstacles") {
  if (!$expanded) { throw "静态优化需要完整五岛四港" }
  $stage = if ($Action -eq "StaticVisual") { "Visual" } else { "Obstacles" }
  if (!$Apply) {
    Invoke-Scene "Plan$stage"
    return
  }
  $before = Read-Before
  Invoke-Scene "GeometryCheck" $before.revision
  Invoke-Scene "Apply$stage"
  Invoke-Scene "Check$stage"
  Invoke-Scene "GeometryCheck" $before.revision
  return
}
if ($Action -in "RollbackStaticVisual","RollbackStaticObstacles") {
  if (!$expanded) { throw "静态回退需要完整五岛四港" }
  $stage = if ($Action -eq "RollbackStaticVisual") { "Visual" } else { "Obstacles" }
  if (!$Apply) {
    Invoke-Scene "CheckAll"
    "回退预演 $stage：显式传 -Apply 执行"
    return
  }
  $before = Read-Before
  Invoke-Scene "Rollback$stage"
  if ($stage -eq "Obstacles") { Invoke-Scene "CheckVisual" }
  Invoke-Scene "GeometryCheck" $before.revision
  return
}
if ($Action -eq "Place") {
  if (!$Site -or !(Test-Path -LiteralPath $beforeFile)) { throw "请指定单个岛港并先保存 Before" }
  Read-Before | Out-Null
  Invoke-Scene "Place"
  Start-Sleep -Milliseconds 250
  Invoke-Scene "GeometryCheck"
  return
}
if ($Action -eq "Check") {
  if ((Test-Path -LiteralPath $beforeFile) -and !(Read-Before).revision) {
    Invoke-Scene "GeometryCheck"
  } else {
    Invoke-Scene "Check"
  }
  return
}
if ($Action -eq "Before") {
  if ($dirty -or (!$expanded -and ($states -match '\|owned$')) -or (Test-Path -LiteralPath $beforeFile)) {
    throw "首次盘点须从已保存的样板或完整五岛四港开始，复跑请复用原目录"
  }
  if ($expanded) {
    $checks = @(Invoke-Scene "GeometryCheck")
    if ($checks -match '^revision=') { throw "现图已修订，请复用原目录" }
  }
  $before = Read-Inventory
  if ($expanded) {
    if ($before.roots.Count -ne 16 -or $before.objects.Count -ne 2126) { throw "五岛四港基线异常" }
    $before | Add-Member revision ([guid]::NewGuid().ToString("N"))
  }
  if ($before.dirty) { throw "盘点过程中场景发生变化" }
  $before | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $beforeFile
  "before objects=$($before.objects.Count) roots=$($before.roots.Count) prefabs=$($before.prefabs.Count)"
  return
}

$before = Read-Before
# 旧一岛一港样板扩建后没有修订批次，只做场景几何检查；现图修订后同时校验两阶段静态标记。
$checkMode = if ($before.revision) { "Check" } else { "GeometryCheck" }
$checks = @(Invoke-Scene $checkMode $before.revision)
$now = Read-Inventory
$now | Add-Member geometry $checks
$now | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath "$dir/current.json"
if ($before.revision) {
  Assert-Same $before $now @("prefabs","poses","roots")
  $expectedChecks = $before.checks -creplace '^sea_env\|seabed=1 shoals=5$', 'sea_env|seabed=1 shoals=21'
  Assert-Same @{ checks = $expectedChecks } $now @("checks")
  Assert-Same @{ objects = @(Get-BaselineObjects $before.objects) } `
    @{ objects = @(Get-BaselineObjects $now.objects) } @("objects")
} else {
  Assert-Same $before $now @("prefabs","poses","checks")
  # 一岛一港首次扩建只允许新增海图指定的七棵子树。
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
