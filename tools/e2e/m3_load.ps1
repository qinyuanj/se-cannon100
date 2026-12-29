# M3-P1 完整五岛四港 4 档 × 5 场景（20 组）实景压测入口（#80）。
# 缺省只列计划；-Apply 才逐组部署独立隔离档、起试玩、注入探针、加载 60 秒观察并回收。
# 用法（仓库根）：pwsh -NoProfile -File tools/e2e/m3_load.ps1 [-Size 8,32,64,100] [-Scenario scatter,gather,volley,autoaim,reentry] [-OutDir tmp/m3-load] [-EditorInstance 百人海战大乱斗] [-Initial] [-Persistent] [-Resume] [-Apply]
param(
  [string]$EditorInstance = "百人海战大乱斗",
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor/cli/editor-cli.exe"),
  [string]$OutDir = "tmp/m3-load",
  [ValidateSet(8, 32, 64, 100)][int[]]$Size = @(8, 32, 64, 100),
  [ValidateSet("scatter", "gather", "volley", "autoaim", "reentry")][string[]]$Scenario = @("scatter", "gather", "volley", "autoaim", "reentry"),
  [switch]$Initial,
  [switch]$Persistent,
  [switch]$Resume,
  [switch]$KeepPlaying,
  [switch]$Apply
)

$ErrorActionPreference = "Stop"
$repo = (Resolve-Path "$PSScriptRoot/../..").ProviderPath
if ((Get-Location).ProviderPath -ne $repo) { throw "请在仓库根运行" }
$tier = if ($Initial) { 1 } else { 7 }
$storage = if ($Persistent) { "DataStore" } else { "Snapshot" }
Write-Host "计划 $($Size -join '/') 艘 × $($Scenario -join '/') 共 $($Size.Count * $Scenario.Count) 组，舰体 $tier 阶，独立 $storage，输出 $OutDir"
if (-not $Apply) { return }

$scriptDir = $PSScriptRoot
$script:baseArgs = @("--timeout", "60")
if ($EditorInstance -ne "") { $script:baseArgs += @("--editor-instance", $EditorInstance) }
$script:report = $null
$script:summaryPath = $null
$script:folder = $null
$script:sizeValue = 0
$script:scenarioName = ""
$script:sizeLabel = ""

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

function Save-Report {
  $script:report.updated_at = [DateTimeOffset]::Now.ToString("o")
  $tempPath = "$script:summaryPath.$PID.tmp"
  try {
    $script:report | ConvertTo-Json -Depth 18 | Set-Content -Encoding utf8NoBOM -LiteralPath $tempPath
    [IO.File]::Move($tempPath, $script:summaryPath, $true)
  } finally {
    if (Test-Path -LiteralPath $tempPath) { Remove-Item -LiteralPath $tempPath }
  }
}

function Save-M3Step([string]$Name, $Data) {
  $script:report.steps[$Name] = $Data
  Save-Report
  Write-Host "[M3] $script:scenarioName $script:sizeValue $Name"
}

function Read-M3Load([string]$Command = "read()") {
  $code = "return require('server.main').m3LoadProbe.$Command"
  $deadline = [DateTime]::UtcNow.AddSeconds(105)
  do {
    try {
      $line = Invoke-DuelCode server $code
      break
    } catch {
      if ("$_" -notmatch "EDITOR_MAIN_THREAD_BUSY|RPC_TIMEOUT|CONNECTION_ERROR|RPC_ERROR|main thread busy|-32011" -or
          [DateTime]::UtcNow -ge $deadline) { throw }
      Start-Sleep -Seconds 2
    }
  } while ($true)
  $sample = Read-ProbeFields $line "M3_LOAD"
  if ($sample.run -cne $script:report.runtime.server.run -or $sample.clients -ne "1") {
    throw "运行号或实连人数不匹配 $line"
  }
  if ($sample.error -ne "none") { throw "负载调度失败 $line" }
  if ($sample.phase -ne "idle" -and ($sample.size -ne "$script:sizeValue" -or $sample.scenario -cne $script:scenarioName)) {
    throw "场景或档位不符 $line"
  }
  return $sample
}

function Read-M3View([string]$Method) {
  $code = "return require('client.main').m3LoadView.$Method"
  $line = Invoke-DuelCode client $code
  $view = Read-ProbeFields $line "M3_VIEW"
  if ($view.run -cne $script:report.runtime.client.run) { throw "客户端性能运行号不匹配 $line" }
  return $view
}

function ConvertFrom-M3FrameBounds([string]$Bounds) {
  $spans = [ordered]@{}
  if (-not $Bounds -or $Bounds -eq "none") { return $spans }
  foreach ($segment in ($Bounds -split ",")) {
    if ($segment -notmatch '^([a-zA-Z]+):([0-9.eE+-]+):([0-9.eE+-]+)$') { throw "帧窗边界格式异常 $Bounds" }
    $spans[$Matches[1]] = @{
      start = [double]::Parse($Matches[2], [Globalization.CultureInfo]::InvariantCulture)
      end = [double]::Parse($Matches[3], [Globalization.CultureInfo]::InvariantCulture)
    }
  }
  return $spans
}

function Get-M3Literal([double]$Value) {
  return [string]::Format([Globalization.CultureInfo]::InvariantCulture, "{0:G17}", $Value)
}

function Resolve-M3SessionLog([string]$LogPath, [string]$Session) {
  if (!(Test-Path -LiteralPath "$LogPath.old")) { return $LogPath }
  $stamp = '(?m)^\[\d\d:\d\d:\d\d\.\d{3}\] '
  $id = [regex]::Escape($Session) + '\r?$'
  $start = $stamp + '\[info/editor\] playtest start, id=' + $id
  $current = Get-Content -LiteralPath $LogPath -Raw -Encoding utf8
  if ($current -cmatch $start) { return $LogPath }
  $previous = Get-Content -LiteralPath "$LogPath.old" -Raw -Encoding utf8
  $match = [regex]::Match($previous, $start)
  if (!$match.Success) { return $LogPath }
  $text = $previous.Substring($match.Index) + $current
  $stop = [regex]::Match($text, $stamp + '\[info/client\] playtest stop, id=' + $id)
  if ($stop.Success) { $text = $text.Substring(0, $stop.Index + $stop.Length) }
  if ([regex]::Matches($text, $stamp + '\[info/editor\] playtest start, id=').Count -ne 1) {
    return $LogPath
  }
  $combined = Join-Path $script:folder "play-session-rotated.log"
  [IO.File]::WriteAllText($combined, $text)
  return $combined
}

function Save-PlayLog([string]$LogPath) {
  $session = $script:report.play_session
  $log = (Invoke-CliJson @("log", "latest", "--play-session", $session, "--log-path", $LogPath,
    "--max-bytes", "4194304")).Data
  if ($log.freshness.status -cne "FRESH_COMPLETE" -or $log.playSession -cne $session -or $log.truncated) {
    throw "会话 $session 的双端日志不完整"
  }
  $log.rawText | Set-Content -LiteralPath (Join-Path $script:folder "play.log") -Encoding utf8NoBOM
  foreach ($side in "server", "client") {
    $banner = $script:report.runtime[$side]
    $tag = "build=$($banner.build) proto=$($banner.protocol) side=$side "
    $lines = @($log.rawText -split "\r?\n" | Where-Object { $_.Contains($tag) })
    if ($lines.Count -ne 1 -or -not $lines[0].Contains("run=$($banner.run)")) {
      throw "$side 启动日志与游戏运行编号不一致 $lines"
    }
  }
  $errors = @(($log.rawText -split "\r?\n") | Where-Object { $_ -match "\[error/" })
  $script:report.logs = [ordered]@{
    play_session = $session
    client_error_count = @($errors | Where-Object { $_ -match "\[error/client\]" }).Count
    server_error_count = @($errors | Where-Object { $_ -match "\[error/server\]" }).Count
    error_samples = @($errors | Select-Object -First 8)
  }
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

function Confirm-M3Runtime {
  $script:report.runtime = [ordered]@{}
  foreach ($side in "server", "client") {
    $source = @"
local m = require('$side.main')
local b = m.runtime.banner
local scope = m.profileBridge and m.profileBridge.isolation.testScope or '-'
return string.format("M3_RUN side=%s build=%s protocol=%s run=%s scope=%s", b.side, b.buildTag,
  b.protocolVersion, b.runId, scope)
"@
    $banner = Read-ProbeFields (Invoke-DuelCode $side $source) "M3_RUN"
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
}

function Wait-M3PlayerReady {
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
return string.format("M3_READY count=%d inHarbor=%d outside=%d", count, inHarbor, outside)
'@
  $deadline = [DateTime]::UtcNow.AddSeconds(45)
  do {
    $line = Invoke-DuelCode server $source
    $fields = Read-ProbeFields $line "M3_READY"
    if ($fields.count -eq "1" -and $fields.inHarbor -eq "1") { return $fields }
    Start-Sleep -Milliseconds 500
  } while ([DateTime]::UtcNow -lt $deadline)
  throw "实连船未在港内就绪，最后回执 $line"
}

$m3ViewSource = @'
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsClient(), "仅限 Studio 客户端")
local main = require("client.main")
if main.m3LoadView then return main.m3LoadView.read() end
local world = game:GetService("World")
local profileService = game:GetService("ProfileService")
local players = game:GetService("Players")
local startRun = main.runtime.banner.runId
local SCENE_KEYS = { "model_prim_num", "model_dp_num", "prim_num", "dp_num", "fx_dp_num", "logic_rate", "render_rate" }
local frames, samples = {}, {}
local injectAt = world:GetServerTime()
local lastFrameAt
local nextSample = injectAt
local function heap_kib()
  if type(collectgarbage) == "function" then
    local ok, value = pcall(collectgarbage, "count")
    if ok and type(value) == "number" then return value end
  end
end
local startHeap = heap_kib()
local function sample()
  local at = world:GetServerTime()
  local row = { at = at }
  local ok, scene = pcall(function() return profileService:GetSceneProfileData() end)
  if ok and type(scene) == "table" then
    for _, key in ipairs(SCENE_KEYS) do
      local value = scene[key]
      if type(value) == "number" and value == value then row[key] = value end
    end
  end
  local okPlayer, player = pcall(function() return players.LocalPlayer end)
  if okPlayer and player then
    local okPing, ping = pcall(function() return player:GetNetworkPing() end)
    if okPing and type(ping) == "number" and ping == ping then
      row.ping_ms = ping * 1000
    else
      row.ping_missing = 1
    end
  end
  samples[#samples + 1] = row
end
sample()
local connection = run.Heartbeat:Connect(function(deltaTime)
  if not (deltaTime > 0 and deltaTime < math.huge) then return end
  local at = world:GetServerTime()
  if lastFrameAt and at < lastFrameAt then return end
  lastFrameAt = at
  if #frames < 131072 then frames[#frames + 1] = at end
  if at >= nextSample then
    nextSample = at + 1
    sample()
  end
end)
local function fmt(value, pattern)
  if value == nil then return "none" end
  return string.format(pattern or "%.3f", value)
end
local function window_stats(label, startAt, endAt)
  assert(main.runtime.banner.runId == startRun, "运行号已切换")
  local count, maxGap, prev, over50 = 0, 0, startAt, 0
  local gaps = {}
  for _, at in ipairs(frames) do
    if at > startAt and at <= endAt then
      count = count + 1
      local gap = at - prev
      if gap > maxGap then maxGap = gap end
      if gap > 0.05 then over50 = over50 + 1 end
      if gap > 0 then gaps[#gaps + 1] = gap end
      prev = at
    end
  end
  if count > 0 then
    local tail = endAt - prev
    if tail > maxGap then maxGap = tail end
    if tail > 0.05 then over50 = over50 + 1 end
  end
  local seconds = endAt - startAt
  local fps = seconds > 0 and count / seconds or nil
  local low1
  if #gaps > 0 then
    table.sort(gaps)
    local want = math.max(1, math.floor(#gaps * 0.01))
    local sum = 0
    for i = 1, want do sum = sum + gaps[#gaps - i + 1] end
    low1 = want / sum
  end
  local acc = { n = 0 }
  local pingMissing = 0
  local function add(key, value)
    if value == nil then return end
    local entry = acc[key]
    if not entry then
      entry = { n = 0, sum = 0, max = value, min = value }
      acc[key] = entry
    end
    entry.n = entry.n + 1
    entry.sum = entry.sum + value
    if value > entry.max then entry.max = value end
    if value < entry.min then entry.min = value end
  end
  for _, row in ipairs(samples) do
    if row.at > startAt and row.at <= endAt then
      acc.n = acc.n + 1
      for _, key in ipairs(SCENE_KEYS) do add(key, row[key]) end
      add("ping_ms", row.ping_ms)
      if row.ping_missing then pingMissing = pingMissing + 1 end
    end
  end
  local function mean(key) local e = acc[key] return e and e.n > 0 and e.sum / e.n or nil end
  local function peak(key) local e = acc[key] return e and e.max or nil end
  local function lowest(key) local e = acc[key] return e and e.min or nil end
  local fields = {
    "M3_VIEW", "run=" .. startRun, "label=" .. label,
    "start=" .. string.format("%.6f", startAt), "end=" .. string.format("%.6f", endAt),
    "seconds=" .. fmt(seconds, "%.6f"), "frames=" .. tostring(count),
    "fps=" .. fmt(fps), "low1_fps=" .. fmt(low1), "max_frame_ms=" .. fmt(maxGap * 1000),
    "over50ms=" .. tostring(over50), "samples=" .. tostring(acc.n),
    "render_rate_avg=" .. fmt(mean("render_rate")), "render_rate_min=" .. fmt(lowest("render_rate")),
    "logic_rate_avg=" .. fmt(mean("logic_rate")),
    "prim_avg=" .. fmt(mean("prim_num"), "%.1f"), "prim_max=" .. fmt(peak("prim_num"), "%.1f"),
    "dp_avg=" .. fmt(mean("dp_num"), "%.1f"), "dp_max=" .. fmt(peak("dp_num"), "%.1f"),
    "model_prim_avg=" .. fmt(mean("model_prim_num"), "%.1f"), "model_prim_max=" .. fmt(peak("model_prim_num"), "%.1f"),
    "model_dp_avg=" .. fmt(mean("model_dp_num"), "%.1f"), "model_dp_max=" .. fmt(peak("model_dp_num"), "%.1f"),
    "fx_dp_avg=" .. fmt(mean("fx_dp_num"), "%.1f"), "fx_dp_max=" .. fmt(peak("fx_dp_num"), "%.1f"),
    "ping_avg_ms=" .. fmt(mean("ping_ms")), "ping_max_ms=" .. fmt(peak("ping_ms")),
    "ping_missing=" .. tostring(pingMissing),
    "lua_kib=" .. fmt(heap_kib()), "start_heap_kib=" .. fmt(startHeap),
  }
  return table.concat(fields, " ")
end
local probe = {}
function probe.window(startAt, endAt)
  return window_stats("window", tonumber(startAt), tonumber(endAt))
end
function probe.read()
  return window_stats("total", injectAt, world:GetServerTime())
end
function probe.stop()
  if connection then connection:Disconnect() connection = nil end
  main.m3LoadView = nil
  return probe.read()
end
main.m3LoadView = probe
return probe.read()
'@

. "$PSScriptRoot/playtest_workspace.ps1"
. "$PSScriptRoot/m1_stage.ps1"
. "$PSScriptRoot/m1_duel.ps1"
. "$PSScriptRoot/m1_helm.ps1"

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

function Invoke-M3Group {
  param([int]$SizeValue, [string]$ScenarioName, [string]$Folder, [string]$Scope, [string]$Token)
  $script:sizeValue = $SizeValue
  $script:scenarioName = $ScenarioName
  $script:folder = $Folder
  $script:summaryPath = Join-Path $Folder "summary.json"
  $OutDir = $Folder
  New-Item -ItemType Directory -Force -Path $Folder | Out-Null
  $cannonPerShip = if ($Initial) { 3 } else { 18 }
  $torpedoPerShip = if ($Initial) { 1 } else { 2 }
  $script:report = [ordered]@{
    issue = 80
    git_head = $script:head
    worktree_dirty = $script:worktreeDirty
    requested = [ordered]@{
      size = $SizeValue; scenario = $ScenarioName; full_tier = (-not $Initial); persistent = [bool]$Persistent
    }
    machine = $script:machine
    editor = [ordered]@{ instance = $EditorInstance; pid = $script:editorPid; version = $script:editorVersion }
    map_name = $script:mapName
    map_id = $script:mapId
    scope = $Scope
    token = $Token
    folder = $Folder
    started_at = [DateTimeOffset]::Now.ToString("o")
    phase = "starting"
    play_session = $null
    first_skill = $null
    runtime = $null
    c3 = [ordered]@{ sailing = @(); passed = $false }
    steps = [ordered]@{}
    perf = [ordered]@{}
    volley = $null
    observation = $null
    cleanup = $null
    clientCleanup = $null
    logs = $null
    exitCheck = $null
    all_passed = $false
    error = $null
  }
  Save-Report
  $passed = $false
  $serverProbeLoaded = $false
  $clientProbeLoaded = $false
  $helmStarted = $false
  $startedPlay = $false
  $stageDeployAttempted = $false
  $stNow = $null
  try {
    Write-Host "[M3] 部署 $ScenarioName $SizeValue scope=$Scope"
    Set-M1Stage $script:stage $Scope $false -FullTier:(-not $Initial) -Persistent:$Persistent
    $stageDeployAttempted = $true
    Install-M1Build $script:stage | Out-Null
    if ((Get-EditorStatus).editor_state -ne "idle") { throw "部署后编辑器不是空闲编辑态" }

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

    Confirm-M3Runtime
    Save-Report
    Confirm-FirstSkill
    Wait-M3PlayerReady | Out-Null
    $script:report.phase = "probes"
    Save-Report

    Read-DuelProbe server m3_load_probe | Out-Null
    $serverProbeLoaded = $true
    Read-DuelProbe client m2_load_client | Out-Null
    $clientProbeLoaded = $true
    Invoke-DuelCode client $m3ViewSource | Out-Null

    $script:report.phase = "forming"
    $script:report.steps.start = Read-M3Load "start($SizeValue,'$ScenarioName')"
    Save-Report

    # 五场景统一把实连船移泊至外海 (206.25,100)，避免集结船流把港内实连船挤出门线。
    Start-C3Helm
    $helmStarted = $true
    Move-C3Ship A 206.25 100

    $formed = Wait-Duel {
      $sample = Read-M3Load
      if ($sample.phase -eq "ready" -and $sample.outside -eq "$SizeValue" -and $sample.playerX -ne "none") { return $sample }
      return $null
    } "分泊出港未完成" 420
    Save-M3Step "formed" $formed
    if ([int]$formed.ships -ne $SizeValue -or [int]$formed.units -ne $SizeValue -or
        [int]$formed.occupied -ne $SizeValue) {
      throw "集结时 ships/units/occupied 异常 $($formed.ships)/$($formed.units)/$($formed.occupied)"
    }
    $expectedOutside = $SizeValue
    if ([int]$formed.outside -ne $expectedOutside) {
      throw "集结时港外舰数异常 $($formed.outside)，预期 $expectedOutside"
    }
    if (-not $Initial -and [int]$formed.fullShips -ne $SizeValue) { throw "满阶舰数量异常 $($formed.fullShips)" }
    if ([double]$formed.formed -le 0) { throw "集结耗时无效 $($formed.formed)" }

    $script:report.phase = "observing"
    $begin = Read-M3Load "begin()"
    $script:report.steps.begin = $begin
    Save-Report
    if ($ScenarioName -eq "volley" -or $ScenarioName -eq "autoaim") {
      if ([int]$begin.volleyShips -ne $SizeValue -or [int]$begin.volleyPlayers -ne 1 -or
          [int]$begin.volleyCannon -ne $cannonPerShip * $SizeValue -or
          [int]$begin.volleyTorpedo -ne $torpedoPerShip * $SizeValue -or
          [int]$begin.peakInFlight -ne ($cannonPerShip + $torpedoPerShip) * $SizeValue) {
        throw "同刻齐射或在途登记数不符 $($begin.volleyShips)/$($begin.volleyPlayers)/$($begin.volleyCannon)/$($begin.volleyTorpedo)/$($begin.peakInFlight)"
      }
      $script:report.volley = [ordered]@{
        ships = [int]$begin.volleyShips; players = [int]$begin.volleyPlayers
        cannon = [int]$begin.volleyCannon; torpedo = [int]$begin.volleyTorpedo
        peakInFlight = [int]$begin.peakInFlight; submitMs = [double]$begin.volleyMs
      }
    }
    if ($ScenarioName -eq "autoaim") {
      Wait-Duel {
        $sample = Read-M3Load
        if ($sample.inFlight -eq "0") { return $sample }
        return $null
      } "首轮齐射未结算" 60 | Out-Null
      $script:report.phase = "arming"
      $script:report.steps.aim = Read-M3Load "aim()"
      Save-Report
    }
    $observed = Wait-Duel {
      $sample = Read-M3Load
      if ($sample.phase -eq "observed") { return $sample }
      return $null
    } "60 秒观察窗未结束" 260
    $script:report.observation = $observed
    Save-Report
    if ([double]$observed.windowSeconds -lt 59.5) { throw "观察窗仅 $($observed.windowSeconds) 秒" }
    if ($ScenarioName -eq "autoaim" -and [int]$observed.enabled -ne $SizeValue) {
      throw "自瞄开启数异常 $($observed.enabled)"
    }
    if ($ScenarioName -eq "autoaim" -and [int]$observed.autoCannon -le 0) { throw "自瞄无实发炮弹" }
    if ($ScenarioName -eq "autoaim" -and [int]$observed.autoTorpedo -le 0) { throw "自瞄无实发鱼雷" }
    if ($ScenarioName -eq "reentry" -and [int]$observed.reentries -le 0) { throw "反复进出未发生重进" }

    $spans = ConvertFrom-M3FrameBounds $observed.frameBounds
    $observeLabel = switch ($ScenarioName) {
      "volley" { "volley" }
      "autoaim" { "autoAim" }
      default { "observe" }
    }
    if ($spans.Contains($observeLabel)) {
      $span = $spans[$observeLabel]
      $script:report.perf.windowTag = $observeLabel
      $script:report.perf.window = Read-M3View ("window(" + (Get-M3Literal $span.start) + "," + (Get-M3Literal $span.end) + ")")
      Save-Report
    } else {
      throw "服务端缺少观察窗帧边界 $($observed.frameBounds)"
    }
    if ($spans.Contains("sailing")) {
      $span = $spans["sailing"]
      $script:report.perf.sailing = Read-M3View ("window(" + (Get-M3Literal $span.start) + "," + (Get-M3Literal $span.end) + ")")
    }

    $script:report.phase = "cleanup"
    $script:report.steps.stopRequested = Read-M3Load "stop()"
    Save-Report
    $cleaned = Wait-Duel {
      $sample = Read-M3Load
      $viewLine = Invoke-DuelCode client "return require('client.main').loadView.read()"
      $view = Read-ProbeFields $viewLine "M2_VIEW"
      if ($view.run -cne $script:report.runtime.client.run) { throw "客户端清场运行号不匹配 $viewLine" }
      $script:report.clientCleanup = $view
      if ($sample.cleaned -eq "true" -and $view.cleaned -eq "true") { return $sample }
      return $null
    } "双端清场未完成" 150
    $script:report.cleanup = $cleaned
    if ([int]$cleaned.ships -gt 1 -or [int]$cleaned.units -ne [int]$cleaned.ships -or
        [int]$cleaned.occupied -ne 1 -or [int]$cleaned.botLeases -ne 0 -or [int]$cleaned.pending -ne 0 -or
        [int]$cleaned.unresolved -ne 0 -or [int]$cleaned.inFlight -ne 0 -or [int]$cleaned.listeners -ne 0) {
      throw "清场回收计数异常 $($cleaned | ConvertTo-Json -Compress)"
    }
    $script:report.perf.total = Read-M3View "read()"
    Save-M3Step "cleaned" $cleaned
    $passed = $true
  } catch {
    $script:report.error = [string]$_
    $script:report.failed_at = $_.ScriptStackTrace
    Write-Warning "[M3] $ScenarioName $SizeValue 失败: $_"
  } finally {
    if ($helmStarted) {
      try { Stop-C3Helm } catch { Write-Warning "[M3] 停止引航失败 $_" }
    }
    if ($serverProbeLoaded -and -not $passed) {
      try { Invoke-DuelCode server "return require('server.main').m3LoadProbe.stop()" | Out-Null } catch { }
      Start-Sleep -Milliseconds 500
    }
    if ($startedPlay -and -not $KeepPlaying) {
      try {
        $stEnd = Get-EditorStatus
        if ($stEnd.in_game_runtime -eq $true) {
          if ($stNow -and $stEnd.play_session -ne $script:report.play_session) { throw "试玩会话已切换" }
          Invoke-CliJson -CliArgs @("play", "stop", "--wait-idle") | Out-Null
          $idle = Wait-EditorState -Target "idle" -TimeoutSec 90
          $logPath = Resolve-M3SessionLog ([string]$stNow.log_file) ([string]$script:report.play_session)
          Confirm-PlaytestExit $idle $logPath
          if ($serverProbeLoaded) {
            try { Save-PlayLog $logPath } catch { $script:report.log_error = [string]$_ }
          }
        } elseif (-not $serverProbeLoaded) {
          $script:report.note = "试玩未等到探针注入即结束"
        }
      } catch {
        $script:report.cleanup_error = [string]$_
        Write-Warning "[M3] 退出或日志核对失败 $_"
      }
    }
    if ($stageDeployAttempted) {
      try {
        $restoredBuild = $false
        for ($restoreTry = 0; $restoreTry -lt 3 -and -not $restoredBuild; $restoreTry++) {
          try {
            Install-M1Build $repo -Restore | Out-Null
            $restoredBuild = $true
          } catch {
            if ($restoreTry -ge 2) { throw }
            Start-Sleep -Seconds 2
          }
        }
      } catch {
        $script:report.restore_error = [string]$_
        Write-Warning "[M3] 恢复仓库版本失败 $_"
      }
    }
  }
  $exitOk = $script:report.exitCheck -and $script:report.exitCheck.trace -eq "FRESH_COMPLETE" -and
    $script:report.exitCheck.errors -eq 0 -and $script:report.exitCheck.warnings -eq 0 -and
    $script:report.exitCheck.dirty -eq $false
  $logOk = $script:report.logs -and $script:report.logs.client_error_count -eq 0 -and
    $script:report.logs.server_error_count -eq 0
  $script:report.all_passed = $passed -and -not $script:report.cleanup_error -and -not $script:report.restore_error -and
    -not $script:report.log_error -and $exitOk -and $logOk
  if ($script:report.all_passed) { $script:report.phase = "complete" }
  Save-Report
  Write-Host "[M3] $ScenarioName $SizeValue all_passed=$($script:report.all_passed)"
  return [bool]$script:report.all_passed
}

$script:suite = @{ map = (Confirm-M1Editor) }
$stInit = Get-EditorStatus
$script:mapId = [string]$stInit.map_id
$script:mapName = [string]$stInit.map_name
$script:editorVersion = if ($stInit.cli_build) { [string]$stInit.cli_build.version } else { "unknown" }
$list = (Invoke-CliJson @("editor-instances", "list")).Data
$candidates = @($list.instances | Where-Object {
  $_.map_id -ceq $script:mapId -and $_.status -eq "alive" -and $_.pid -gt 0
})
if ($candidates.Count -gt 1) {
  $candidates = @($candidates | Where-Object { $EditorInstance -in [string]$_.pid, [string]$_.http_port })
}
$script:editorPid = if ($candidates.Count -eq 1) { [int]$candidates[0].pid } else { $null }
$script:head = $null
$script:worktreeDirty = $null
try {
  $script:head = (& git -C $repo rev-parse --verify HEAD 2>$null)
  $changes = & git -C $repo status --porcelain 2>$null
  $script:worktreeDirty = [bool]$changes
} catch {
  $script:head = $null
}
$os = [Environment]::OSVersion.VersionString
$totalBytes = $null
try { $totalBytes = [int64](Get-CimInstance Win32_ComputerSystem -ErrorAction Stop).TotalPhysicalMemory } catch { $totalBytes = $null }
$script:machine = [ordered]@{
  host = [Environment]::MachineName
  os = $os
  processors = [Environment]::ProcessorCount
  memory_bytes = $totalBytes
  studio = "SE Studio PC"
}

$originalBinding = $env:EGGY_WORKSPACE
$script:stage = [IO.Directory]::CreateTempSubdirectory("m3-load-").FullName
$results = [ordered]@{}
try {
  $env:EGGY_WORKSPACE = & lua -e 'print((assert(require("tools.eggy_workspace").resolve())))'
  if ($LASTEXITCODE -ne 0) { throw "宿主绑定失败" }
  foreach ($realm in "client", "common", "server") {
    Copy-Item -LiteralPath $realm -Destination $script:stage -Recurse
  }
  foreach ($sizeValue in $Size) {
    foreach ($scenarioName in $Scenario) {
      $prefix = "$sizeValue-$scenarioName-lv$tier-$storage-"
      $existing = @(Get-ChildItem -LiteralPath $OutDir -Directory -ErrorAction SilentlyContinue |
        Where-Object { $_.Name -like "$prefix*" -and $_.Name -match "^$([regex]::Escape($prefix))([a-z0-9]+)$" } |
        Sort-Object LastWriteTime -Descending)
      $selected = $null
      if ($Resume) {
        foreach ($dir in $existing) {
          $summaryFile = Join-Path $dir.FullName "summary.json"
          if (Test-Path -LiteralPath $summaryFile) {
            try {
              $old = Get-Content -LiteralPath $summaryFile -Raw | ConvertFrom-Json
              if ($old.all_passed -eq $true) {
                Write-Host "[M3] 已完成，跳过 $scenarioName $sizeValue ($($dir.Name))"
                $results["$sizeValue-$scenarioName"] = [ordered]@{ folder = $dir.FullName; all_passed = $true; skipped = $true }
                $selected = "skip"
                break
              }
              if (-not $Persistent -and -not $selected) { $selected = $dir }
            } catch { }
          }
        }
      }
      if ($selected -eq "skip") { continue }
      $reuse = $selected
      $attempt = 0
      while ($true) {
        $attempt++
        $token = if ($reuse -and $attempt -eq 1) { $reuse.Name.Substring($prefix.Length) } else { [guid]::NewGuid().ToString("N").Substring(0, 12) }
        $folder = if ($reuse -and $attempt -eq 1) { $reuse.FullName } else { Join-Path $OutDir "$prefix$token" }
        if (-not [IO.Path]::IsPathRooted($folder)) { $folder = Join-Path $repo $folder }
        $scope = "m1_contest_load$token"
        Write-Host "[M3] 开始 $scenarioName $sizeValue $folder"
        try {
          $ok = Invoke-M3Group $sizeValue $scenarioName $folder $scope $token
        } catch {
          Write-Warning "[M3] 组外异常 $scenarioName $sizeValue $_"
          $ok = $false
        }
        $results["$sizeValue-$scenarioName"] = [ordered]@{ folder = $folder; scope = $scope; all_passed = [bool]$ok; attempt = $attempt }
        if ($ok -or $attempt -ge 3) { break }
        $errText = "$($script:report.error) $($script:report.cleanup_error) $($script:report.restore_error)"
        if ($errText -notmatch "GAME_VM_NOT_RUNNING|game VM|play start 未进入试玩|请先核对绑定宿主与编辑器的代码差异|试玩会话已切换|运行号或实连人数不匹配|运行号不匹配|部署后编辑器不是空闲编辑态|部署预检未通过|RPC_ERROR|main thread busy|-32011|编辑器调用失败") { break }
        Write-Warning "[M3] 检测到外部干扰，$scenarioName $sizeValue 第 $attempt 次失败，清理后重试"
        Start-Sleep -Seconds 5
        for ($wait = 0; $wait -lt 60; $wait++) {
          try {
            $stWait = Get-EditorStatus
            if ($stWait.editor_state -eq "idle" -and -not $stWait.in_game_runtime) { break }
          } catch { }
          Start-Sleep -Seconds 2
        }
        $retryRestored = $false
        for ($retryTry = 0; $retryTry -lt 3 -and -not $retryRestored; $retryTry++) {
          try {
            Install-M1Build $repo -Restore | Out-Null
            $retryRestored = $true
          } catch {
            Start-Sleep -Seconds 2
          }
        }
        if (-not $retryRestored) { Write-Warning "[M3] 重试前恢复仓库版本失败" }
      }
    }
  }
} finally {
  $env:EGGY_WORKSPACE = $originalBinding
  $resolved = (Resolve-Path -LiteralPath $script:stage).ProviderPath
  if ((Split-Path $resolved -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\', '/') -and
      (Split-Path $resolved -Leaf) -like 'm3-load-*') {
    Remove-Item -LiteralPath $resolved -Recurse -Force
  }
}
$matrix = [ordered]@{
  issue = 80
  git_head = $script:head
  worktree_dirty = $script:worktreeDirty
  updated_at = [DateTimeOffset]::Now.ToString("o")
  tier = $tier
  storage = $storage
  groups = $results
}
$matrixPath = Join-Path $OutDir "matrix.json"
$matrixTemp = "$matrixPath.$PID.tmp"
$matrix | ConvertTo-Json -Depth 12 | Set-Content -Encoding utf8NoBOM -LiteralPath $matrixTemp
[IO.File]::Move($matrixTemp, $matrixPath, $true)
$failed = @($results.Values | Where-Object { -not $_.all_passed })
Write-Host "[M3] 完成 $($results.Count - $failed.Count)/$($results.Count) 组，清单 $matrixPath"
if ($failed.Count -gt 0) { exit 1 }
exit 0
