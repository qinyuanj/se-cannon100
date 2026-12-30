# M4-C1 100 名本地机器人 600 秒（60×10s）持续交火实机编排（issue #86）。
# 缺省只打印计划；-Apply 才部署 M4 独立隔离档、起试玩、注入双端探针、跑满 600 秒并归档恢复。
# 用法（仓库根）：
#   pwsh -NoProfile -File tools/e2e/m4_soak600.ps1
#   pwsh -NoProfile -File tools/e2e/m4_soak600.ps1 -Apply [-EditorInstance 19857] [-OutDir tmp/m4-soak600-xxx]
param(
  [string]$EditorInstance = "19857",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [string]$OutDir = "",
  [switch]$Persistent,
  [switch]$KeepPlaying,
  [switch]$Apply
)

$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
if ((Get-Location).ProviderPath -ne $repo) { throw "请在仓库根运行" }
$storage = if ($Persistent) { "DataStore" } else { "Snapshot" }
$outLabel = if ($OutDir) { $OutDir } else { "tmp/m4-soak600-<yyyyMMdd-HHmmss>" }
Write-Host "计划 M4-C1 100 名本地机器人 + 10 候补，600 秒（60×10s），满阶独立 $storage 隔离档，编辑器实例 $EditorInstance，输出 $outLabel"
if (-not $Apply) {
  Write-Host "dry-run：未部署、未起试玩、未写任何文件；加 -Apply 执行。"
  return
}

if (-not $OutDir) { $OutDir = "tmp/m4-soak600-" + (Get-Date -Format "yyyyMMdd-HHmmss") }
if (-not [IO.Path]::IsPathRooted($OutDir)) { $OutDir = Join-Path $repo $OutDir }
$OutDir = (New-Item -ItemType Directory -Force -Path $OutDir).FullName
$scriptDir = $PSScriptRoot
$script:baseArgs = @("--timeout", "60")
if ($EditorInstance -ne "") { $script:baseArgs += @("--editor-instance", $EditorInstance) }
$script:report = $null
$script:summaryPath = Join-Path $OutDir "summary.json"
$script:serverRun = $null
$script:clientRun = $null
$script:editorPid = $null
$script:editorCreated = $null
$script:head = $null
$script:worktreeDirty = $null

function Invoke-CliRaw {
  param([string[]]$CliArgs, [switch]$Json, [switch]$AllowFail)
  $all = @()
  if ($Json) { $all += "--json" }
  $all += $script:baseArgs
  $all += $CliArgs
  $raw = & $CliPath @all 2>&1 | Out-String
  $code = $LASTEXITCODE
  if (-not $AllowFail -and $code -ne 0) {
    throw "editor-cli failed (exit=$code): $($CliArgs -join ' ')`n$raw"
  }
  return [pscustomobject]@{ ExitCode = $code; Raw = $raw }
}

function Invoke-CliJson {
  param([string[]]$CliArgs, [switch]$AllowFail)
  $res = Invoke-CliRaw -CliArgs $CliArgs -Json -AllowFail:$AllowFail
  $parsed = $null
  $start = $res.Raw.IndexOf("{")
  if ($start -ge 0) {
    try { $parsed = $res.Raw.Substring($start) | ConvertFrom-Json } catch { $parsed = $null }
  }
  return [pscustomobject]@{ ExitCode = $res.ExitCode; Raw = $res.Raw; Data = $parsed }
}

function Get-EditorStatus {
  $deadline = [DateTime]::UtcNow.AddSeconds(180)
  do {
    $res = Invoke-CliJson -CliArgs @("status") -AllowFail
    if ($res.ExitCode -eq 0 -and $res.Data) { return $res.Data }
    if ($res.Raw -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR|RPC_ERROR|main thread busy|-32011" -or
        [DateTime]::UtcNow -ge $deadline) {
      if (-not $res.Data) { throw "status did not return JSON: $($res.Raw)" }
      throw "status 失败: $($res.Raw)"
    }
    Start-Sleep -Seconds 2
  } while ($true)
}

function Start-Playtest {
  $deadline = [DateTime]::UtcNow.AddSeconds(90)
  do {
    $res = Invoke-CliJson -CliArgs @("play", "start") -AllowFail
    if ($res.ExitCode -eq 0) { return }
    if ($res.Raw -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR|RPC_ERROR|main thread busy|-32011" -or
        [DateTime]::UtcNow -ge $deadline) {
      throw "play start 失败 $($res.Raw)"
    }
    Start-Sleep -Seconds 2
  } while ($true)
}

function Wait-EditorState {
  param([string]$Target, [int]$TimeoutSec = 90)
  $deadline = (Get-Date).AddSeconds($TimeoutSec)
  while ((Get-Date) -lt $deadline) {
    $d = Get-EditorStatus
    if ($Target -eq "playing" -and $d.in_game_runtime -eq $true -and $d.editor_state -eq "playing") { return $d }
    if ($Target -eq "idle" -and $d.edit_mode -eq $true -and $d.in_game_runtime -eq $false -and $d.editor_state -eq "idle") { return $d }
    Start-Sleep -Milliseconds 700
  }
  throw "Timed out waiting for editor state: $Target"
}

function Invoke-Probe {
  param([string]$Platform, [string]$FilePath)
  $res = Invoke-CliJson -CliArgs @("exec", "--platform", $Platform, "--file", $FilePath, "--exec-timeout", "55") -AllowFail
  if ($res.ExitCode -ne 0 -or $res.Data.success -ne $true -or
      $res.Data.execution_mode -ne "sync_eval" -or $res.Data.result_truncated) {
    $msg = if ($res.Data -and $res.Data.error) { [string]$res.Data.error.message } else { $res.Raw }
    return [pscustomobject]@{ ok = $false; text = $msg }
  }
  return [pscustomobject]@{ ok = $true; text = [string]$res.Data.result }
}

function Read-ProbeFields([string]$Text, [string]$Prefix) {
  if (-not $Text.StartsWith("$Prefix ")) { throw "未收到 $Prefix 回执，实际为 $Text" }
  $fields = @{}
  foreach ($token in ($Text -split "\s+")) {
    if ($token -match "^([a-zA-Z_][a-zA-Z0-9_]*)=(.+)$") { $fields[$Matches[1]] = $Matches[2] }
  }
  return $fields
}

function Save-JsonFile {
  param([string]$Path, $Data)
  $tempPath = "$Path.$PID.tmp"
  try {
    $json = $Data | ConvertTo-Json -Depth 18
    [IO.File]::WriteAllText($tempPath, $json, [Text.UTF8Encoding]::new($false))
    [IO.File]::Move($tempPath, $Path, $true)
  } finally {
    if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath }
  }
}

function Save-Report {
  $script:report.updated_at = [DateTimeOffset]::Now.ToString("o")
  Save-JsonFile $script:summaryPath $script:report
}

# 满载期间编辑器主线程可能短暂忙，统一在此重试并保留原始报错。
function Invoke-DuelCode([string]$Platform, [string]$Source) {
  $deadline = [DateTime]::UtcNow.AddSeconds(100)
  do {
    try {
      $res = Invoke-CliJson @("exec", "--platform", $Platform, $Source, "--exec-timeout", "55")
      if (-not $res.Data.success -or $res.Data.execution_mode -ne "sync_eval" -or $res.Data.result_truncated) {
        throw "$Platform 执行失败 $($res.Raw)"
      }
      return ([string]$res.Data.result).Trim()
    } catch {
      if ("$_" -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR|RPC_ERROR|main thread busy|-32011" -or
          [DateTime]::UtcNow -ge $deadline) { throw }
      Start-Sleep -Milliseconds 400
    }
  } while ($true)
}

function Read-DuelProbe([string]$Platform, [string]$Name) {
  $res = Invoke-Probe $Platform (Join-Path $scriptDir "$Name.lua")
  if (-not $res.ok) { throw "$Name 失败 $($res.text)" }
  return $res.text.Trim()
}

function ConvertTo-M4Literal([double]$Value) {
  return [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:G17}", $Value)
}

$m4ViewSource = @'
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsClient(), "仅限 Studio 客户端")
local main = require("client.main")
if main.m4SoakView then return main.m4SoakView.read() end
local world = game:GetService("World")
local profileService = game:GetService("ProfileService")
local startRun = main.runtime.banner.runId
local HISTOGRAM_SLOTS = 1001
local function heap_kib()
  if type(collectgarbage) == "function" then
    local ok, value = pcall(collectgarbage, "count")
    if ok and type(value) == "number" then return value end
  end
end
local function new_state()
  return {
    samples = 0, sumDt = 0, maxDt = 0, over50 = 0, counts = {}, sums = {},
    renderSamples = 0, renderSum = 0, renderMin = nil,
    started = world:GetServerTime(), startHeap = heap_kib(),
  }
end
local total = new_state()
local window = nil
local nextSample = 1
local function sample_render()
  local ok, scene = pcall(profileService.GetSceneProfileData, profileService)
  local rate = ok and scene and scene.render_rate
  local function add(state)
    if type(rate) == "number" and rate > 0 then
      state.renderSamples = state.renderSamples + 1
      state.renderSum = state.renderSum + rate
      if state.renderMin == nil or rate < state.renderMin then state.renderMin = rate end
    end
  end
  add(total)
  if window then add(window) end
end
local function sample_frame(state, deltaTime)
  state.samples = state.samples + 1
  state.sumDt = state.sumDt + deltaTime
  if deltaTime > state.maxDt then state.maxDt = deltaTime end
  if deltaTime > 0.05 then state.over50 = state.over50 + 1 end
  local slot = math.min(HISTOGRAM_SLOTS, math.floor(deltaTime * 1000) + 1)
  state.counts[slot] = (state.counts[slot] or 0) + 1
  state.sums[slot] = (state.sums[slot] or 0) + deltaTime
end
local function low1_fps(state)
  if state.samples == 0 then return nil end
  local want = math.max(1, math.floor(state.samples * 0.01))
  local remaining, totalDt = want, 0
  for i = HISTOGRAM_SLOTS, 1, -1 do
    local count = state.counts[i] or 0
    if count > 0 then
      if remaining >= count then
        totalDt = totalDt + state.sums[i]
        remaining = remaining - count
      else
        totalDt = totalDt + state.sums[i] * (remaining / count)
        remaining = 0
      end
      if remaining == 0 then break end
    end
  end
  if totalDt > 0 then return want / totalDt end
end
sample_render()
local connection = run.Heartbeat:Connect(function(deltaTime)
  if not (deltaTime > 0 and deltaTime < math.huge) then return end
  sample_frame(total, deltaTime)
  if window then sample_frame(window, deltaTime) end
  if total.sumDt >= nextSample then
    nextSample = total.sumDt + 1
    sample_render()
  end
end)
local probe = {}
local final
local function report(state, label)
  assert(main.runtime.banner.runId == startRun, "运行号已切换")
  local fields = { "M4_VIEW", "run=" .. startRun, "label=" .. label, "clock=Heartbeat" }
  local function add(key, value)
    fields[#fields + 1] = key .. "=" .. (value and string.format("%.6f", value) or "none")
  end
  add("duration_s", world:GetServerTime() - state.started)
  add("sample_count", state.samples)
  add("avg_fps", state.samples > 0 and state.samples / state.sumDt or nil)
  add("low1_fps", low1_fps(state))
  add("max_frame_ms", state.samples > 0 and state.maxDt * 1000 or nil)
  add("over_50ms_count", state.over50)
  add("render_samples", state.renderSamples)
  add("render_fps_avg", state.renderSamples > 0 and state.renderSum / state.renderSamples or nil)
  add("render_fps_min", state.renderMin)
  add("lua_kib", heap_kib())
  add("lua_start_kib", state.startHeap)
  return table.concat(fields, " ")
end
function probe.read() return report(window or total, window and "window" or "total") end
function probe.split()
  local line = report(window or total, window and "window" or "total")
  window = new_state()
  return line
end
function probe.camera(x, y, z, tx, ty, tz)
  local ok, result = pcall(function()
    local svc = game:GetService("CameraService")
    local cam = svc.MainCamera or svc.LiveCamera
    assert(cam, "no_camera")
    cam:PivotTo(CFrame.LookAt(Vector3.New(x, y, z), Vector3.New(tx, ty, tz), Vector3.New(0, 1, 0)))
    if svc.ManualRefresh then svc:ManualRefresh() end
    return "ok"
  end)
  return "M4_CAM " .. (ok and "ok" or ("error=" .. tostring(result):gsub("%s+", "_")))
end
function probe.stop()
  if not final then
    if connection then connection:Disconnect() connection = nil end
    final = report(total, "total")
    main.m4SoakView = nil
  end
  return final
end
main.m4SoakView = probe
return probe.read()
'@

. "$PSScriptRoot/playtest_workspace.ps1"
. "$PSScriptRoot/m1_stage.ps1"

function Confirm-M4Runtime {
  $script:report.runtime = [ordered]@{}
  foreach ($side in "server", "client") {
    $source = @"
local m = require('$side.main')
local b = m.runtime.banner
local scope = m.profileBridge and m.profileBridge.isolation.testScope or '-'
return string.format("M4_RUN side=%s build=%s protocol=%s run=%s scope=%s", b.side, b.buildTag,
  b.protocolVersion, b.runId, scope)
"@
    $banner = Read-ProbeFields (Invoke-DuelCode $side $source) "M4_RUN"
    if ($banner.side -cne $side -or -not $banner.run -or -not $banner.build -or -not $banner.protocol) {
      throw "$side 缺运行编号、构建或协议"
    }
    $script:report.runtime[$side] = $banner
  }
  $server = $script:report.runtime.server
  $client = $script:report.runtime.client
  if ($server.scope -cne $script:report.scope -or $server.build -cne $client.build -or
      $server.protocol -ne $client.protocol) {
    throw "隔离域应为 $($script:report.scope)，双端实测 $($script:report.runtime | ConvertTo-Json -Compress)"
  }
  $script:serverRun = $server.run
  $script:clientRun = $client.run
}

function Confirm-FirstSkill {
  $probe = @"
if not game:GetService('RunService'):IsStudio() then return 'unavailable' end
local m = require('client.main')
local snapshot = m.runtime.syncState.currentSnapshot
local growth = snapshot and snapshot.combat.growth
if not growth or snapshot.combat.death then return 'waiting' end
if #growth.skills > 0 and snapshot.controllable then return 'ready ' .. growth.skills[1] end
for _, choice in ipairs(m.skillPanel:get_interactables().list) do
  if choice.index and choice.skillId == 10 and choice.available and choice.center then
    return string.format('choose %.0f %.0f', choice.center.x, choice.center.y)
  end
end
return 'waiting'
"@
  $deadline = [DateTime]::UtcNow.AddSeconds(30)
  $sent = $false
  do {
    $res = Invoke-CliJson @("exec", "--platform", "client", $probe)
    if (-not $res.Data.success -or $res.Data.execution_mode -ne "sync_eval") { throw $res.Raw }
    $state = ([string]$res.Data.result).Trim()
    if ($state -match '^ready (\d+)$') {
      if ($sent -and [int]$Matches[1] -ne 10) { throw "首选回执不符，实测技能为 $($Matches[1])" }
      $script:report.first_skill = @{ selected = [int]$Matches[1]; tapped = $sent }
      return
    }
    if (-not $sent -and $state -match '^choose (\d+) (\d+)$') {
      $tap = Invoke-CliJson @("input", "touch", $Matches[1], $Matches[2], "--phase", "tap")
      if (-not $tap.Data.success) { throw $tap.Raw }
      $sent = $true
    }
    Start-Sleep -Milliseconds 300
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "等待首选回执或恢复驾驶超时，最后状态为 $state"
}

function Wait-M4PlayerReady {
  $source = @'
local m = require('server.main')
local registry = require('server.rules.session_registry')
local geometry = require('server.rules.combat_geometry')
local scene = require('common.domain.sea_map').get_scene()
local count, inHarbor, outside = 0, 0, 0
for _, s in ipairs(registry.list_active_sessions(m.runtime.registry)) do
  if s.shipPosition and s.combat then
    count = count + 1
    if geometry.in_harbor(scene, s.shipPosition) then inHarbor = inHarbor + 1 else outside = outside + 1 end
  end
end
return string.format("M4_READY count=%d inHarbor=%d outside=%d", count, inHarbor, outside)
'@
  $deadline = [DateTime]::UtcNow.AddSeconds(45)
  do {
    $line = Invoke-DuelCode server $source
    $fields = Read-ProbeFields $line "M4_READY"
    if ([int]$fields.count -ge 1 -and [int]$fields.inHarbor -ge 1) { return $fields }
    Start-Sleep -Milliseconds 500
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "PC 观察端未在港内就绪，最后回执 $line"
}

function Read-M4Probe([string]$Command = "read()") {
  $line = Invoke-DuelCode server "return require('server.main').m4Soak600Probe.$Command"
  $fields = Read-ProbeFields $line "M4_SOAK"
  if ($fields.run -cne $script:serverRun) { throw "服务端运行号不匹配 $line" }
  if ($fields.phase -ne "idle" -and $fields.error -ne "none") { throw "探针失败 $line" }
  return $fields
}

function Read-M4Segment([int]$Index) {
  $line = Invoke-DuelCode server "return require('server.main').m4Soak600Probe.segment($Index)"
  $fields = Read-ProbeFields $line "M4_SEG"
  if ($fields.run -cne $script:serverRun) { throw "分段运行号不匹配 $line" }
  return $fields
}

function Read-M4Detail {
  $rows = @()
  $pages = 1
  for ($page = 1; $page -le $pages; $page++) {
    $line = Invoke-DuelCode server "return require('server.main').m4Soak600Probe.detail($page)"
    $fields = Read-ProbeFields $line "M4_DETAIL"
    if ($fields.run -cne $script:serverRun) { throw "明细运行号不匹配 $line" }
    if ($fields.error) { throw "明细分页失败 $line" }
    $pages = [int]$fields.pages
    foreach ($row in ($fields.rows -split "\|")) {
      $parts = $row -split ":"
      if ($parts.Count -ne 2) { continue }
      $numbers = $parts[1] -split "/"
      $rows += [ordered]@{
        index = [int]$parts[0]
        acceptedFires = [int]$numbers[0]
        shipHits = [int]$numbers[1]
        kills = [int]$numbers[2]
        deaths = [int]$numbers[3]
        respawns = [int]$numbers[4]
        repairs = [int]$numbers[5]
        operated = ($numbers[6] -eq "true")
      }
    }
  }
  return $rows
}

function Read-M4View([string]$Method = "read()") {
  $line = Invoke-DuelCode client "return require('client.main').m4SoakView.$Method"
  if ($Method -like "camera(*") { return $line }
  $view = Read-ProbeFields $line "M4_VIEW"
  if ($view.run -cne $script:clientRun) { throw "客户端性能运行号不匹配 $line" }
  return $view
}

function ConvertTo-M4Number {
  param($Value)
  if ($null -eq $Value -or "$Value" -eq "none") { return $null }
  if ($Value -is [int] -or $Value -is [long] -or $Value -is [double] -or $Value -is [decimal]) { return [double]$Value }
  return [double]::Parse([string]$Value, [Globalization.CultureInfo]::InvariantCulture)
}

function Get-M4EditorProcess {
  $list = (Invoke-CliJson @("editor-instances", "list")).Data
  $candidates = @($list.instances | Where-Object {
    $_.map_id -ceq $script:report.map_id -and $_.status -eq "alive" -and $_.pid -gt 0
  })
  if ($candidates.Count -gt 1) {
    $candidates = @($candidates | Where-Object { $EditorInstance -in [string]$_.pid, [string]$_.http_port })
  }
  if ($candidates.Count -ne 1) { throw "无法唯一定位本图编辑器进程" }
  $proc = Get-Process -Id $candidates[0].pid -ErrorAction Stop
  return $proc
}

function Read-M4PrivateMemory {
  $proc = Get-Process -Id $script:editorPid -ErrorAction Stop
  if ($proc.StartTime -ne $script:editorCreated) { throw "编辑器进程已切换" }
  return [int64]$proc.PrivateMemorySize64
}

function Capture-M4Shot {
  param([string]$Name, [string]$Category, [hashtable]$Meta = @{})
  $fileName = "$Name.png"
  $dest = Join-Path $OutDir $fileName
  $status = $null
  for ($attempt = 1; $attempt -le 3; $attempt++) {
    $res = Invoke-CliJson -CliArgs @("screenshot", "game", "--output", $dest) -AllowFail
    $v = $null
    if ($res.Data -and $res.Data.validation) { $v = $res.Data.validation }
    if ($v -and $v.valid -eq $true -and $v.reason_code -eq "FRAME_VALID") {
      $status = "valid"
      $hash = if (Test-Path -LiteralPath $dest) { (Get-FileHash -LiteralPath $dest -Algorithm SHA256).Hash } else { $null }
      $shot = [ordered]@{
        name = $Name; file = $fileName; category = $Category; valid = $true
        reason_code = [string]$v.reason_code; attempts = $attempt; sha256 = $hash
        captured_at = [DateTimeOffset]::Now.ToString("o")
        server_run = $script:serverRun; client_run = $script:clientRun
        server_segment = $Meta.server_segment; elapsed = $Meta.elapsed; camera = $Meta.camera
      }
      $script:report.screenshots += $shot
      Save-Report
      return $shot
    }
    Start-Sleep -Milliseconds 400
  }
  $shot = [ordered]@{
    name = $Name; file = $fileName; category = $Category; valid = $false
    reason_code = if ($v) { [string]$v.reason_code } else { "VALIDATION_FAILED" }
    attempts = 3; sha256 = $null; captured_at = [DateTimeOffset]::Now.ToString("o")
    server_run = $script:serverRun; client_run = $script:clientRun
    server_segment = $Meta.server_segment; elapsed = $Meta.elapsed; camera = $Meta.camera
  }
  $script:report.screenshots += $shot
  Save-Report
  Write-Warning "[M4] 截图无效 $Name $($shot.reason_code)"
  return $shot
}

function Try-M4Camera {
  param([double]$X, [double]$Y, [double]$Z, [double]$TX, [double]$TY, [double]$TZ)
  $coordArgs = @(
    (ConvertTo-M4Literal $X), (ConvertTo-M4Literal $Y), (ConvertTo-M4Literal $Z),
    (ConvertTo-M4Literal $TX), (ConvertTo-M4Literal $TY), (ConvertTo-M4Literal $TZ)
  ) -join ","
  try {
    $line = Read-M4View "camera($coordArgs)"
    return $line
  } catch {
    return "M4_CAM error=" + (("$_") -replace "\s+", "_")
  }
}

function Get-M4Anchors {
  $source = @'
local ok, value = pcall(function()
  local map = require('common.domain.sea_map').get_scene()
  local harbor = map.harbors[1]
  local gate = harbor and harbor.gates and harbor.gates[1]
  local gx, gz = 0, 0
  if gate then gx, gz = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2 end
  local chest = map.chests and map.chests[1]
  local cx, cz = 0, 0
  if chest then
    if chest.position then cx, cz = chest.position.x, chest.position.z
    elseif chest.x then cx, cz = chest.x, chest.z end
  end
  return string.format("M4_ANCHOR gateX=%.1f gateZ=%.1f chestX=%.1f chestZ=%.1f seaY=%.1f", gx, gz, cx, cz, map.sea.y or 0)
end)
if not ok then return "M4_ANCHOR error=1" end
return value
'@
  $anchor = @{ gateX = "0"; gateZ = "0"; chestX = "0"; chestZ = "0"; seaY = "0" }
  try {
    $parsed = Read-ProbeFields (Invoke-DuelCode server $source) "M4_ANCHOR"
    foreach ($key in @("gateX", "gateZ", "chestX", "chestZ", "seaY")) {
      if ($parsed[$key] -and ([string]$parsed[$key]) -match '^-?[0-9]+(\.[0-9]+)?$') { $anchor[$key] = [string]$parsed[$key] }
    }
  } catch { }
  return $anchor
}

function Save-M4Segment {
  param([int]$Index, [switch]$FinalFlush, [switch]$NoClientSplit)
  $seg = Read-M4Segment $Index
  $client = $null
  if (-not $NoClientSplit) {
    $client = Read-M4View "split()"
  }
  $memory = Read-M4PrivateMemory
  $obj = [ordered]@{
    index = $Index
    start = (ConvertTo-M4Number $seg.start)
    end = (ConvertTo-M4Number $seg.end)
    acceptedFires = [int]$seg.acceptedFires
    rejectedFires = [int]$seg.rejectedFires
    shipToShipHits = [int]$seg.shipHits
    nonShipHits = [int]$seg.nonShipHits
    cannon = [int]$seg.cannon
    torpedo = [int]$seg.torpedo
    hits = [int]$seg.hits
    respawns = [int]$seg.respawns
    redepartures = [int]$seg.redepartures
    repairs = [int]$seg.repairs
    igniteHits = [int]$seg.igniteHits
    igniteTicks = [int]$seg.igniteTicks
    chests = [int]$seg.chests
    bottles = [int]$seg.bottles
    kills = [int]$seg.kills
    godlike = [int]$seg.godlike
    gateEntries = [int]$seg.gateIn
    gateExits = [int]$seg.gateOut
    purchaseRequests = [int]$seg.purchaseReq
    selectRequests = [int]$seg.selectReq
    server = [ordered]@{
      step_samples = [int]$seg.stepN
      step_p95_ms = (ConvertTo-M4Number $seg.stepP95)
      step_max_ms = (ConvertTo-M4Number $seg.stepMax)
      battle_samples = [int]$seg.battleN
      battle_p95_ms = (ConvertTo-M4Number $seg.battleP95)
      battle_max_ms = (ConvertTo-M4Number $seg.battleMax)
    }
    editor = [ordered]@{ pid = $script:editorPid; private_memory_bytes = $memory }
    client = $null
  }
  if ($client) {
    $obj.client = [ordered]@{
      duration_s = (ConvertTo-M4Number $client.duration_s)
      sample_count = [int]$client.sample_count
      avg_fps = (ConvertTo-M4Number $client.avg_fps)
      low1_fps = (ConvertTo-M4Number $client.low1_fps)
      max_frame_ms = (ConvertTo-M4Number $client.max_frame_ms)
      over_50ms_count = [int]$client.over_50ms_count
      render_fps_avg = (ConvertTo-M4Number $client.render_fps_avg)
      render_fps_min = (ConvertTo-M4Number $client.render_fps_min)
      lua_kib = (ConvertTo-M4Number $client.lua_kib)
      lua_start_kib = (ConvertTo-M4Number $client.lua_start_kib)
      missing_fields = @($client.GetEnumerator() | Where-Object { $_.Key -notin @("run", "label", "clock") -and $_.Value -eq "none" } | ForEach-Object { $_.Key })
    }
  }
  $dir = Join-Path $OutDir "segments"
  New-Item -ItemType Directory -Force -Path $dir | Out-Null
  Save-JsonFile (Join-Path $dir ("{0:D2}.json" -f $Index)) $obj
  $script:report.segments += $obj
  Save-Report
  return $obj
}

function Save-M4PlayLog([string]$LogPath) {
  $session = $script:report.play_session
  $log = (Invoke-CliJson @("log", "latest", "--play-session", $session, "--log-path", $LogPath,
    "--max-bytes", "16777216")).Data
  if (-not $log) { throw "log latest 未返回结果" }
  $text = [string]$log.rawText
  [IO.File]::WriteAllText((Join-Path $OutDir "play.log"), $text, [Text.UTF8Encoding]::new($false))
  $lines = $text -split "\r?\n"
  $errors = @($lines | Where-Object { $_ -match "\[error/" })
  $warnings = @($lines | Where-Object { $_ -match "\[warning/" })
  $script:report.logs = [ordered]@{
    play_session = $session
    freshness = [string]$log.freshness.status
    truncated = [bool]$log.truncated
    error_count = $log.errorCount
    warning_count = $log.warningCount
    client_error_count = @($errors | Where-Object { $_ -match "\[error/client\]" }).Count
    server_error_count = @($errors | Where-Object { $_ -match "\[error/server\]" }).Count
    client_warning_count = @($warnings | Where-Object { $_ -match "\[warning/client\]" }).Count
    server_warning_count = @($warnings | Where-Object { $_ -match "\[warning/server\]" }).Count
    error_samples = @($errors | Select-Object -First 8)
    warning_samples = @($warnings | Select-Object -First 8)
    complete = $false
  }
  if ($log.freshness.status -cne "FRESH_COMPLETE" -or $log.playSession -cne $session -or $log.truncated) {
    throw "会话 $session 的双端日志不完整 freshness=$($log.freshness.status) truncated=$($log.truncated)"
  }
  foreach ($side in "server", "client") {
    $banner = $script:report.runtime[$side]
    $tag = "build=$($banner.build) proto=$($banner.protocol) side=$side "
    $matched = @($lines | Where-Object { $_.Contains($tag) })
    if ($matched.Count -ne 1 -or -not $matched[0].Contains("run=$($banner.run)")) {
      throw "$side 启动日志与游戏运行编号不一致 $matched"
    }
  }
  $script:report.logs.complete = $true
}

$script:head = $null
$script:worktreeDirty = $null
try {
  $script:head = (& git -C $repo rev-parse --verify HEAD 2>$null)
  $changes = & git -C $repo status --porcelain 2>$null
  $script:worktreeDirty = [bool]$changes
} catch {
  $script:head = $null
}
$stInit = Get-EditorStatus
$script:mapId = [string]$stInit.map_id
$script:mapName = [string]$stInit.map_name
$editorVersion = if ($stInit.cli_build) { [string]$stInit.cli_build.version } else { "unknown" }
$script:report = [ordered]@{
  issue = 86
  git_head = $script:head
  worktree_dirty = $script:worktreeDirty
  machine = [ordered]@{
    host = [Environment]::MachineName
    os = [Environment]::OSVersion.VersionString
    processors = [Environment]::ProcessorCount
    memory_bytes = $null
    studio = "SE Studio PC"
  }
  editor = [ordered]@{ instance = $EditorInstance; pid = $null; version = $editorVersion }
  map_id = $script:mapId
  map_name = $script:mapName
  scope = $null
  token = $null
  folder = $OutDir
  started_at = [DateTimeOffset]::Now.ToString("o")
  requested = [ordered]@{ bots = 100; reserves = 10; window_seconds = 600; segments = 60; persistent = [bool]$Persistent }
  phase = "starting"
  play_session = $null
  log_file = $null
  first_skill = $null
  runtime = $null
  anchors = $null
  formation = $null
  begin = $null
  segments = @()
  result = $null
  roster = @()
  roster_summary = $null
  screenshots = @()
  logs = $null
  exitCheck = $null
  restore = $null
  cleanup = $null
  client_cleanup = $null
  gaps = @()
  error = $null
  cleanup_error = $null
  restore_error = $null
  log_error = $null
  all_passed = $false
}
try { $script:report.machine.memory_bytes = [int64](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory } catch { }
Save-Report

$originalBinding = $env:EGGY_WORKSPACE
$script:stage = [IO.Directory]::CreateTempSubdirectory("m4-soak600-").FullName
$passed = $false
$serverProbeLoaded = $false
$clientProbeLoaded = $false
$startedPlay = $false
$stageDeployAttempted = $false
$playStopped = $false
$stNow = $null

try {
  $env:EGGY_WORKSPACE = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
  if ($LASTEXITCODE -ne 0) { throw "宿主绑定失败" }
  foreach ($realm in "client", "common", "server") {
    Copy-Item -LiteralPath $realm -Destination $script:stage -Recurse
  }
  $token = [guid]::NewGuid().ToString("N").Substring(0, 12)
  $scope = "m1_contest_loadm4$token"
  $script:report.scope = $scope
  $script:report.token = $token
  $script:suite = @{ map = $script:mapId }
  Save-Report

  Write-Host "[M4] 部署 M4 隔离档 scope=$scope"
  Set-M1Stage $script:stage $scope $false -FullTier -Persistent:$Persistent
  # 宿主机兼容垫片（仅临时 stage）：当前 integration HEAD 的 boot_context.lua 有两处 SE 宿主不兼容：
  # 1) 使用全局 rawequal，而 Studio 服务端沙箱不暴露该全局，server.main 加载即失败；
  # 2) safe_get_service / probe_host_identity / read_server_time 用 Lua 原生 type() 判断
  #    table/userdata/function，而 SE 的 game/World/RunService 是自定义类型，导致 World 被判空、
  #    spawn_points=0。
  # 这里只在临时 stage 副本中补齐等价行为（原始相等比较 + 仅判 nil，后续调用仍在 pcall 内），
  # 不改动仓库文件，并在 summary.host_compat 中如实记录。
  $bootContextPath = Join-Path $script:stage "server/host/boot_context.lua"
  if (Test-Path -LiteralPath $bootContextPath) {
    $bootContext = [IO.File]::ReadAllText($bootContextPath)
    $shimFlags = [ordered]@{ rawequal_shim = $false; host_type_guard_shim = $false; scope = "temporary_stage_only" }
    if ($bootContext -match '\brawequal\(' -and $bootContext -notmatch 'M4_SOAK_HOST_COMPAT_RAWEQUAL') {
      $shim = "-- M4_SOAK_HOST_COMPAT_RAWEQUAL`nlocal rawequal = rawequal or function(first, second) return first == second end`n"
      $bootContext = $shim + $bootContext
      $shimFlags.rawequal_shim = $true
    }
    $guardOne = "  if type(gameObject) ~= `"table`" and type(gameObject) ~= `"userdata`" then`n    return nil`n  end"
    if ($bootContext.Contains($guardOne)) {
      $bootContext = $bootContext.Replace($guardOne, "  if gameObject == nil then return nil end")
      $shimFlags.host_type_guard_shim = $true
    }
    $bootContext = $bootContext.Replace(
      'if runService == nil or type(runService.IsStudio) ~= "function" then',
      'if runService == nil then')
    $bootContext = $bootContext.Replace(
      'if world == nil or type(world.GetServerTime) ~= "function" then',
      'if world == nil then')
    [IO.File]::WriteAllText($bootContextPath, $bootContext, [Text.UTF8Encoding]::new($false))
    $shimFlags.reason = "SE Studio host lacks global rawequal and exposes custom userdata types that fail Lua type() guards in boot_context.lua at HEAD"
    $script:report.host_compat = $shimFlags
  }
  # 关测开关兼容（仅临时 stage）：HEAD 起 DEFAULT_TEST_GATE_MODE 为 production，m3 时期的
  # Set-M1Stage(..., $false) 不再打开 TEST_GATE_MODE，runtime:register_bot 会以 test_mode_disabled 拒绝。
  # 这里与 Set-M1Stage 的 Join 分支一致地设为 "test"，但不注入 Join 分支的拦人等待机器人逻辑。
  $stagedMainPath = Join-Path $script:stage "server/main.lua"
  $stagedMain = [IO.File]::ReadAllText($stagedMainPath)
  $defaultModeLine = 'local TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE'
  if ($stagedMain.Contains($defaultModeLine)) {
    $stagedMain = $stagedMain.Replace($defaultModeLine, 'local TEST_GATE_MODE = "test"')
    [IO.File]::WriteAllText($stagedMainPath, $stagedMain, [Text.UTF8Encoding]::new($false))
    $script:report.host_compat.test_gate_shim = $true
  } else {
    $script:report.host_compat.test_gate_shim = $false
  }
  $idleDeadline = [DateTime]::UtcNow.AddSeconds(40)
  while ($true) {
    $pre = Get-EditorStatus
    if ($pre.edit_mode -eq $true -and $pre.in_game_runtime -eq $false -and $pre.editor_state -eq "idle") {
      $dirtyProbe = Invoke-CliJson -CliArgs @("map", "dirty") -AllowFail
      if ($dirtyProbe.ExitCode -eq 0 -and $dirtyProbe.Data.dirty -eq $false) { break }
    }
    if ([DateTime]::UtcNow -ge $idleDeadline) { throw "部署前编辑器未回到空闲且已保存状态" }
    Start-Sleep -Milliseconds 800
  }
  $stageDeployAttempted = $true
  Install-M1Build $script:stage | Out-Null
  if ((Get-EditorStatus).editor_state -ne "idle") { throw "部署后编辑器不是空闲编辑态" }
  $proc = Get-M4EditorProcess
  $script:editorPid = $proc.Id
  $script:editorCreated = $proc.StartTime
  $script:report.editor.pid = $proc.Id
  Save-Report

  $script:report.phase = "play"
  Save-Report
  Start-Playtest
  $startedPlay = $true
  try {
    $stNow = Wait-EditorState -Target "playing" -TimeoutSec 90
  } catch {
    $stLate = Get-EditorStatus
    if ($stLate.editor_state -eq "idle" -and $stLate.in_game_runtime -ne $true) {
      throw "play start 未进入试玩，编辑器仍为空闲"
    }
    throw
  }
  $script:report.play_session = [string]$stNow.play_session
  $script:report.log_file = [string]$stNow.log_file
  if (-not $script:report.play_session) { throw "试玩会话标识为空" }
  Save-Report
  Start-Sleep -Seconds 3

  Confirm-M4Runtime
  Save-Report
  try {
    $diagSource = @'
local main = require('server.main')
local world = game:GetService('World')
local ctx = main.runtime.hooks and main.runtime.hooks.bootContext
local desc = world:GetDescendants() or {}
local spawns = 0
for i = 1, #desc do
  local unit = desc[i]
  local ok, isSpawn = pcall(function() return unit:IsA('SpawnLocationUnit') end)
  if ok and isSpawn then spawns = spawns + 1 end
end
local gates = main.testGates or {}
return string.format('M4_DIAG spawnPoints=%d desc=%d nowSpawns=%d ctxWorld=%s isStudio=%s host=%s localBot=%s gateReason=%s',
  #main.runtime.registry.spawnPoints, #desc, spawns, tostring(ctx and ctx.world ~= nil),
  tostring(ctx and ctx.isStudio), tostring(ctx and ctx.hostIdentity),
  tostring(gates.localBotEnabled), tostring(gates.reason))
'@
    $script:report.boot_diag = Invoke-DuelCode server $diagSource
    Save-Report
  } catch {
    $script:report.boot_diag = "error: " + [string]$_
    Save-Report
  }
  Confirm-FirstSkill
  Wait-M4PlayerReady | Out-Null
  $script:report.anchors = Get-M4Anchors
  $script:report.phase = "probes"
  Save-Report

  Read-DuelProbe server m4_soak600_probe | Out-Null
  $serverProbeLoaded = $true
  $viewLine = Invoke-DuelCode client $m4ViewSource
  $initialView = Read-ProbeFields $viewLine "M4_VIEW"
  if ($initialView.run -cne $script:clientRun) { throw "客户端探针运行号不匹配 $viewLine" }
  $clientProbeLoaded = $true

  $script:report.phase = "forming"
  $startFields = Read-M4Probe "start()"
  if ($startFields.phase -notin @("forming", "arming", "ready", "soaking")) { throw "探针启动阶段异常 $($startFields.phase)" }
  $formationDeadline = [DateTime]::UtcNow.AddSeconds(480)
  $formation = $null
  $aimArmed = $false
  while ([DateTime]::UtcNow -lt $formationDeadline) {
    $sample = Read-M4Probe "read()"
    $formation = $sample
    if ($sample.phase -in @("ready", "soaking")) { break }
    if ($sample.phase -eq "failed" -or $sample.error -ne "none") { throw "集结失败 $($sample.error)" }
    if ($sample.phase -eq "formed" -and -not $aimArmed) {
      $armFields = Read-M4Probe "arm()"
      $aimArmed = $true
      $formation = $armFields
      if ($armFields.error -ne "none") { throw "自瞄开启失败 $($armFields.error)" }
      continue
    }
    Start-Sleep -Milliseconds 600
  }
  if (-not $formation -or $formation.phase -notin @("ready", "soaking")) { throw "集结或自瞄开启超时" }
  $script:report.formation = [ordered]@{
    spawned = [int]$formation.spawned
    departed = [int]$formation.departed
    enabled = [int]$formation.enabled
    formed8 = (ConvertTo-M4Number $formation.formed8)
    formed32 = (ConvertTo-M4Number $formation.formed32)
    formed64 = (ConvertTo-M4Number $formation.formed64)
    formed100 = (ConvertTo-M4Number $formation.formed100)
    formed = (ConvertTo-M4Number $formation.formed)
    aim_wait = (ConvertTo-M4Number $formation.aimWait)
    capacity = [int]$formation.capacity
    capacity_mode = $formation.capacityMode
    observer = $formation.observer
  }
  Save-Report

  $beginFields = Read-M4Probe "begin()"
  if ($beginFields.phase -ne "soaking" -or $beginFields.state -ne "running") { throw "600 秒窗口未启动 $($beginFields.state)" }
  $script:report.begin = [ordered]@{
    attempt = [int]$beginFields.attempt
    window_start = (ConvertTo-M4Number $beginFields.windowStart)
    roster = [int]$beginFields.roster
    capacity = [int]$beginFields.capacity
    observer = $beginFields.observer
  }
  $script:report.phase = "soaking"
  Save-Report
  # 丢弃注入到 begin 之间的初始客户端窗，之后每段 split 与实际 10 秒段对齐。
  Read-M4View "split()" | Out-Null

  $shotPlan = @(
    @{ key = "p1_far"; at = 12; name = "01-phase1-far"; category = "远景全海域"; cam = @(0, 150, 320, 0, 0, 58) },
    @{ key = "p1_gate"; at = 55; name = "02-phase1-gate"; category = "港门拦截"; cam = $null },
    @{ key = "p2_melee"; at = 150; name = "03-phase2-melee"; category = "中岛混战复杂皮肤同屏"; cam = @(0, 24, 112, 0, 0, 68) },
    @{ key = "p2_tree"; at = 210; name = "04-phase2-tree"; category = "树干遮挡/岛屿近景"; cam = $null },
    @{ key = "p3_auto"; at = 335; name = "05-phase3-auto-repair-ignite"; category = "港外自瞄损管点燃"; cam = @(-56, 20, 100, 0, 0, 68) },
    @{ key = "p4_revive"; at = 505; name = "06-phase4-staggered-revive"; category = "错开阵亡采购复活"; cam = @(56, 26, 110, 0, 0, 68) },
    @{ key = "final_near"; at = 588; name = "07-final-near"; category = "近景复查"; cam = @(10, 12, 92, 0, 0, 66) }
  )
  $shotsTaken = @{}
  $anchors = $script:report.anchors
  $nextSeg = 1
  $loopStart = [DateTime]::UtcNow
  while ($true) {
    $read = Read-M4Probe "read()"
    if ($read.error -ne "none") { throw "探针失败 $($read.error)" }
    if ($read.phase -eq "soaking") {
      $segNow = [int]$read.segment
      while ($nextSeg -lt $segNow -and $nextSeg -le 60) {
        Save-M4Segment $nextSeg | Out-Null
        $nextSeg++
      }
      $elapsed = ConvertTo-M4Number $read.elapsed
      foreach ($shot in $shotPlan) {
        if (-not $shotsTaken.ContainsKey($shot.key) -and $elapsed -ge [double]$shot.at) {
          $cameraLine = "default"
          if ($shot.cam) {
            $cameraLine = Try-M4Camera $shot.cam[0] $shot.cam[1] $shot.cam[2] $shot.cam[3] $shot.cam[4] $shot.cam[5]
          } elseif ($shot.key -eq "p1_gate") {
            $gx = ConvertTo-M4Number $anchors.gateX
            $gz = ConvertTo-M4Number $anchors.gateZ
            $cameraLine = Try-M4Camera ($gx + 26) 22 ($gz + 26) $gx 0 $gz
          } elseif ($shot.key -eq "p2_tree") {
            $cx = ConvertTo-M4Number $anchors.chestX
            $cz = ConvertTo-M4Number $anchors.chestZ
            $cameraLine = Try-M4Camera ($cx + 18) 12 ($cz + 18) $cx 0 $cz
          }
          Capture-M4Shot -Name $shot.name -Category $shot.category -Meta @{
            server_segment = $segNow; elapsed = $elapsed; camera = $cameraLine
          } | Out-Null
          $shotsTaken[$shot.key] = $true
        }
      }
      if ($elapsed -gt 660) { throw "600 秒窗口超时 elapsed=$elapsed" }
    } elseif ($read.phase -eq "completed") {
      while ($nextSeg -le 60) {
        $isLast = ($nextSeg -eq 60)
        Save-M4Segment $nextSeg -FinalFlush -NoClientSplit:(-not $isLast) | Out-Null
        $nextSeg++
      }
      $script:report.result = $read
      break
    } elseif ($read.phase -eq "failed" -or $read.phase -eq "stopped") {
      throw "探针提前终止 phase=$($read.phase) state=$($read.state)"
    }
    if ((([DateTime]::UtcNow - $loopStart).TotalSeconds) -gt 720) { throw "600 秒编排循环超时" }
    Start-Sleep -Milliseconds 1000
  }
  Save-Report

  $script:report.phase = "cleanup"
  Save-Report
  Read-M4Probe "stop()" | Out-Null
  $cleanDeadline = [DateTime]::UtcNow.AddSeconds(240)
  $finalLine = $null
  while ([DateTime]::UtcNow -lt $cleanDeadline) {
    $sample = Read-M4Probe "read()"
    $finalLine = $sample
    if ($sample.cleaned -eq "true") { break }
    Start-Sleep -Milliseconds 1500
  }
  if (-not $finalLine -or $finalLine.cleaned -ne "true") {
    throw "服务端清场超时 ships=$($finalLine.ships) occupied=$($finalLine.occupied) inFlight=$($finalLine.inFlight) botLeases=$($finalLine.botLeases) pending=$($finalLine.pending) unresolved=$($finalLine.unresolved)"
  }
  $script:report.result = $finalLine
  $script:report.cleanup = $finalLine
  Save-Report

  $roster = Read-M4Detail
  $script:report.roster = $roster
  $fired = @($roster | Where-Object { $_.acceptedFires -ge 1 }).Count
  $operatedFired = @($roster | Where-Object { $_.acceptedFires -ge 1 -and $_.operated }).Count
  $script:report.roster_summary = [ordered]@{
    total = $roster.Count
    fired_once = $fired
    operated_and_fired_once = $operatedFired
  }
  Save-Report

  # 客户端探针最终指标与清理
  try {
    $clientStop = [string](Invoke-DuelCode client "local p = require('client.main').m4SoakView if p then return p.stop() end return 'M4_VIEW stopped'")
    $script:report.client_cleanup = $clientStop
  } catch {
    $script:report.client_cleanup = "error: " + [string]$_
  }
  Save-Report

  if ($startedPlay -and -not $KeepPlaying) {
    $stEnd = Get-EditorStatus
    if ($stEnd.in_game_runtime -eq $true) {
      if ($stNow -and $stEnd.play_session -ne $script:report.play_session) { throw "试玩会话已切换" }
      Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") | Out-Null
      $idle = Wait-EditorState -Target "idle" -TimeoutSec 90
      $playStopped = $true
      $logPath = [string]$stNow.log_file
      Confirm-PlaytestExit $idle $logPath
      try {
        Save-M4PlayLog $logPath
      } catch {
        $script:report.log_error = [string]$_
        Write-Warning "[M4] 日志归档失败 $_"
      }
    }
  }
  $passed = $true
} catch {
  $script:report.error = [string]$_
  $script:report.failed_at = $_.ScriptStackTrace
  Write-Warning "[M4] 失败: $_"
} finally {
  if ($serverProbeLoaded -and -not $playStopped) {
    try {
      $cur = Invoke-DuelCode server "local p = require('server.main').m4Soak600Probe if p then return p.read() end return 'M4_SOAK gone'"
      if ($cur -notmatch "cleaned=true" -or $cur -notmatch "phase=stoppedClean") {
        Invoke-DuelCode server "return require('server.main').m4Soak600Probe.stop()" | Out-Null
      }
    } catch { }
  }
  if ($startedPlay -and -not $playStopped -and -not $KeepPlaying) {
    try {
      $stEnd = Get-EditorStatus
      if ($stEnd.in_game_runtime -eq $true) {
        Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") | Out-Null
        $idle = Wait-EditorState -Target "idle" -TimeoutSec 90
        $playStopped = $true
        $logPath = [string]$stNow.log_file
        Confirm-PlaytestExit $idle $logPath
        if ($serverProbeLoaded) {
          try { Save-M4PlayLog $logPath } catch { $script:report.log_error = [string]$_ }
        }
      }
    } catch {
      $script:report.cleanup_error = [string]$_
      Write-Warning "[M4] 退出或日志核对失败 $_"
    }
  }
  if ($stageDeployAttempted) {
    try {
      $restored = $false
      for ($tryIndex = 0; $tryIndex -lt 3 -and -not $restored; $tryIndex++) {
        try {
          Install-M1Build $repo -Restore | Out-Null
          $restored = $true
        } catch {
          if ($tryIndex -ge 2) { throw }
          Start-Sleep -Seconds 2
        }
      }
      $workspace = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
      $diff = (Invoke-CliJson -CliArgs @("code", "diff", "--workspace", $workspace)).Data.changelist
      $diffCount = [int]$diff.differs.Count + [int]$diff.'only-on-map'.Count + [int]$diff.'only-local'.Count
      $savedAfterRestore = $false
      $dirtyAfterRestore = (Invoke-CliJson -CliArgs @("map", "dirty") -AllowFail).Data.dirty
      if ($dirtyAfterRestore -eq $true) {
        Invoke-CliJson -CliArgs @("map", "save") | Out-Null
        $savedAfterRestore = $true
      }
      $script:report.restore = [ordered]@{
        editor_verified = $true; code_diff_total = $diffCount; saved_after_restore = $savedAfterRestore
      }
      if ($diffCount -ne 0) { throw "恢复后绑定宿主与编辑器仍有 $diffCount 处代码差异" }
    } catch {
      $script:report.restore_error = [string]$_
      Write-Warning "[M4] 恢复仓库版本失败 $_"
    }
  }
  $env:EGGY_WORKSPACE = $originalBinding
  try {
    $resolved = (Resolve-Path -LiteralPath $script:stage).ProviderPath
    if ((Split-Path $resolved -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\', '/') -and
        (Split-Path $resolved -Leaf) -like 'm4-soak600-*') {
      Remove-Item -LiteralPath $resolved -Recurse -Force
    }
  } catch { }
}

# ===== 汇总与判定 =====
$segments = @($script:report.segments)
$segOk = @($segments | Where-Object { $_.acceptedFires -ge 1 -and $_.shipToShipHits -ge 1 }).Count
$result = $script:report.result
$rosterSummary = $script:report.roster_summary
$shotBad = @($script:report.screenshots | Where-Object { -not $_.valid })
$exitOk = $script:report.exitCheck -and $script:report.exitCheck.trace -eq "FRESH_COMPLETE" -and
  $script:report.exitCheck.errors -eq 0 -and $script:report.exitCheck.warnings -eq 0 -and
  $script:report.exitCheck.dirty -eq $false
$exitCodeDiff = $script:report.exitCheck -and $script:report.exitCheck.codeDiff -and
  [int]$script:report.exitCheck.codeDiff.differs -eq 0 -and [int]$script:report.exitCheck.codeDiff.'only-on-map' -eq 0 -and
  [int]$script:report.exitCheck.codeDiff.'only-local' -eq 0
$logOk = $script:report.logs -and $script:report.logs.complete -eq $true -and
  $script:report.logs.client_error_count -eq 0 -and $script:report.logs.server_error_count -eq 0 -and
  $script:report.logs.client_warning_count -eq 0 -and $script:report.logs.server_warning_count -eq 0
$resultOk = $result -and $result.cleaned -eq "true" -and $result.state -eq "completed_pass" -and
  $result.allSegmentsFireHit -eq "true"
$rosterOk = $rosterSummary -and $rosterSummary.total -eq 100 -and $rosterSummary.operated_and_fired_once -eq 100
$segmentsOk = ($segOk -eq 60 -and $segments.Count -eq 60)
$restoreOk = $script:report.restore -and $script:report.restore.code_diff_total -eq 0
$shotsOk = ($script:report.screenshots.Count -ge 5) -and ($shotBad.Count -eq 0)

$gaps = @()
if (-not $segmentsOk) { $gaps += "分段未满 60/60 且每段有火有命中：有效段 $segOk/$($segments.Count)" }
if (-not $rosterOk) { $gaps += "100 名机器人并非每人均有 oper+accepted fire：$($rosterSummary.operated_and_fired_once)/$($rosterSummary.total)" }
if ($result) {
  if ([int]$result.godlike -eq 0) { $gaps += "未实测触发十杀（godlike=0），maxStreak=$($result.maxStreak)" }
  if ([int]$result.repairs -eq 0) { $gaps += "未收到受理的损管 repair（repairReq=$($result.repairReq)，拒绝原因 $($result.repairReject)）" }
  if ([int]$result.igniteHits -eq 0) { $gaps += "未实测点燃命中（igniteHits=0，igniteTicks=$($result.igniteTicks)）" }
  if ([int]$result.ammoSelected -eq 0) { $gaps += "未实测切到点燃弹药 5（ammoSelected=0，ammoOwned=$($result.ammoOwned)）" }
  if ([int]$result.chests -eq 0) { $gaps += "未实测宝箱争抢（chests=0）" }
  if ([int]$result.reserves -lt 10) { $gaps += "候补机器人仅入场 $($result.reserves)/10（$($result.reserveBlocked)）" }
}
if ($shotBad.Count -gt 0) { $gaps += "截图无效/失败 $($shotBad.Count) 张：" + (($shotBad | ForEach-Object { $_.name + ":" + $_.reason_code }) -join ",") }
if ($script:report.logs) {
  if ($script:report.logs.error_count -gt 0 -or $script:report.logs.warning_count -gt 0) {
    $gaps += "双端日志 error=$($script:report.logs.error_count) warning=$($script:report.logs.warning_count)"
  }
  if ($script:report.logs.truncated) { $gaps += "play.log 被 max-bytes 截断" }
}
if ($script:report.exitCheck -and $script:report.exitCheck.warnings -gt 0) {
  $gaps += "closed trace warning=$($script:report.exitCheck.warnings)"
}
$script:report.gaps = $gaps
$script:report.all_passed = $passed -and -not $script:report.error -and -not $script:report.cleanup_error -and
  -not $script:report.restore_error -and -not $script:report.log_error -and
  $resultOk -and $rosterOk -and $segmentsOk -and $exitOk -and $exitCodeDiff -and $logOk -and
  $restoreOk -and $shotsOk
if ($script:report.all_passed) { $script:report.phase = "complete" }
Save-Report
Write-Host "[M4] all_passed=$($script:report.all_passed) segments=$segOk/60 roster=$($rosterSummary.operated_and_fired_once)/100 screenshots_valid=$($script:report.screenshots.Count - $shotBad.Count)/$($script:report.screenshots.Count) 目录 $OutDir"
if ($gaps.Count -gt 0) { Write-Host "[M4] 缺口 $($gaps.Count) 条："; foreach ($gap in $gaps) { Write-Host "  - $gap" } }
if (-not $script:report.all_passed) { exit 1 }
exit 0
