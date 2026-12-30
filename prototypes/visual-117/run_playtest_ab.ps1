[CmdletBinding()]
param(
  [string]$EditorInstance = "19858",
  [string]$ChestMode = "beam_a",
  [string]$BottleMode = "ring_b",
  [double]$CrownTopY = 11.11,
  [int]$PerfSeconds = 10,
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe")
)

$ErrorActionPreference = "Stop"
$baseDir = $PSScriptRoot
$shotDir = Join-Path $baseDir "shots"
New-Item -ItemType Directory -Force -Path $shotDir | Out-Null
$workspace = (& lua -e 'print((assert(require("tools.eggy_workspace").resolve())))').Trim()
if ($LASTEXITCODE -ne 0 -or [string]::IsNullOrWhiteSpace($workspace)) {
  throw "无法从 tools.eggy_workspace 解析绑定宿主目录"
}

function Invoke-CliJson([string[]]$CliArgs, [int]$Timeout = 35) {
  $raw = & $CliPath --editor-instance $EditorInstance --json --timeout $Timeout @CliArgs
  if ($LASTEXITCODE -ne 0) { throw "CLI error ($($CliArgs -join ' ')): $raw" }
  return ($raw | ConvertFrom-Json)
}

function Assert-CodeClean([string]$Phase) {
  $diff = Invoke-CliJson @("code", "diff", "--workspace", $workspace) 30
  $c = if ($null -ne $diff.data -and $null -ne $diff.data.changelist) { $diff.data.changelist } else { $diff.changelist }
  if ($null -eq $c) { throw "code diff schema unexpected at ${Phase}" }
  $differs = @($c.differs | Where-Object { $_ -ne $null })
  $onlyLocalRaw = if ($null -ne $c.'only-local') { $c.'only-local' } else { $c.only_local }
  $onlyLocal = @($onlyLocalRaw | Where-Object { $_ -ne $null -and $_ -notmatch '^unit_scripts/' })
  $onlyMapRaw = if ($null -ne $c.'only-on-map') { $c.'only-on-map' } else { $c.only_on_map }
  $onlyMap = @($onlyMapRaw | Where-Object { $_ -ne $null })
  $d1, $d2, $d3 = $differs.Count, $onlyLocal.Count, $onlyMap.Count
  if ($d1 -ne 0 -or $d2 -ne 0 -or $d3 -ne 0) {
    throw "code diff not clean at ${Phase}: differs=$d1 only_local=$d2 only_on_map=$d3"
  }
  return [pscustomobject]@{ differs = $d1; only_local = $d2; only_on_map = $d3; unchanged = $c.unchanged }
}

function Wait-Runtime([bool]$WantPlaying, [int]$TimeoutSec = 90) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
    try {
      $raw = & $CliPath --editor-instance $EditorInstance --json --timeout 10 status 2>$null
      if ($LASTEXITCODE -eq 0 -and $raw) {
        $st = $raw | ConvertFrom-Json
        if ($WantPlaying -and $st.in_game_runtime) { return $st }
        if (!$WantPlaying -and $st.edit_mode -and !$st.in_game_runtime -and $st.editor_state -eq "idle") { return $st }
      }
    } catch { }
    Start-Sleep -Milliseconds 1000
  }
  throw "Timeout waiting runtime=$WantPlaying"
}

function Exec-Client([string]$Code, [string]$FilePath = "") {
  if ($FilePath -ne "") {
    $null = Invoke-CliJson @("exec", "--platform", "client", "--file", $FilePath) 25
  } else {
    $null = Invoke-CliJson @("exec", "--platform", "client", $Code) 25
  }
}

function Wait-Log([string]$Pattern, [string]$SessionId, [int]$TimeoutSec = 25) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.Elapsed.TotalSeconds -lt $TimeoutSec) {
    $args = @("log", "grep", $Pattern, "--play-session", $SessionId, "--json")
    if ($script:logFilePath) { $args += @("--log-path", $script:logFilePath) }
    $raw = & $CliPath @args 2>$null
    if ($LASTEXITCODE -eq 0 -and $raw) {
      $j = $raw | ConvertFrom-Json
      $matches = if ($null -ne $j.data -and $null -ne $j.data.matches) { $j.data.matches } else { $j.matches }
      if ($matches -and $matches.Count -gt 0) {
        $last = $matches[$matches.Count - 1]
        if ($null -ne $last.line) { return $last.line }
        if ($null -ne $last.text) { return $last.text }
        if ($null -ne $last.message) { return $last.message }
        return [string]$last
      }
    }
    Start-Sleep -Milliseconds 350
  }
  throw "Timeout waiting log pattern '$Pattern' in session $SessionId"
}

function Take-GameShot([string]$Name) {
  $dst = Join-Path $shotDir $Name
  $null = & $CliPath --editor-instance $EditorInstance --timeout 25 screenshot game -o $dst
  if ($LASTEXITCODE -ne 0 -or !(Test-Path -LiteralPath $dst) -or (Get-Item -LiteralPath $dst).Length -lt 2048) {
    throw "screenshot game failed: $Name"
  }
  return $dst
}

# 1. 试玩前强制闸门：空闲编辑态 + code diff 三类差异为 0
$stBefore = Invoke-CliJson @("status") 20
$script:logFilePath = $stBefore.log_file
if (!$stBefore.is_se_mode -or !$stBefore.edit_mode -or $stBefore.in_game_runtime -or $stBefore.editor_state -ne "idle") {
  throw "试玩前必须为空闲编辑态: $($stBefore | ConvertTo-Json -Compress)"
}
$codeBefore = Assert-CodeClean "before_play"
Write-Output "PRECHECK OK: code diff clean (unchanged=$($codeBefore.unchanged)), edit_mode=true"

$results = [ordered]@{
  sessionId = $null
  codeBefore = $codeBefore
  chestMode = $ChestMode
  bottleMode = $BottleMode
  chestLifecycle = [ordered]@{}
  bottleLifecycle = [ordered]@{}
  perfWindows = [ordered]@{}
  cleanup = [ordered]@{}
  trace = $null
  codeAfter = $null
  screenshots = @()
}

$playStarted = $false
$sessionId = $null
$editorTouched = $false
$editorTpl = Get-Content -Raw -LiteralPath (Join-Path $baseDir "editor_ab.lua")
function Run-EditorOverlay([string]$Action) {
  $lua = $editorTpl.Replace("__ACTION__", $Action).Replace("__VARIANT__", "BEAM_0").Replace("__CLUTTER__", "NONE").Replace("__BEAM_MODE__", "mesh_54531").Replace("__RING_MODE__", "mesh_59269").Replace("__CROWN_TOP_Y__", ([string]$CrownTopY)).Replace("__OUTDIR__", ($shotDir -replace "\\", "/"))
  $f = Join-Path $baseDir "_run_lua\pt_${Action}.lua"
  New-Item -ItemType Directory -Force -Path (Split-Path $f) | Out-Null
  Set-Content -LiteralPath $f -Value $lua -Encoding utf8NoBOM
  $r = Invoke-CliJson @("exec", "--platform", "editor", "--expect-edit-mode", "--file", $f, "--exec-timeout", "45") 55
  return [string]$r.result
}

try {
  # 试玩前在编辑态套用 Water-B + 岛心减噪（中央岛 LIGHT 4/15、东北岛 FULL 9/15），绝不保存地图
  $ov = Run-EditorOverlay "PREP_PLAYTEST_OVERLAY"
  $editorTouched = $true
  Write-Output "EDITOR OVERLAY: $ov"
  $results.editorOverlay = $ov

  $ps = Invoke-CliJson @("play", "start") 45
  $playStarted = $true
  $sessionId = if ($ps.session) { $ps.session } elseif ($ps.play_session) { $ps.play_session } elseif ($ps.data -and $ps.data.session) { $ps.data.session } elseif ($ps.data -and $ps.data.play_session) { $ps.data.play_session } else { $null }
  $stRun = Wait-Runtime $true 90
  if (!$sessionId -and $stRun.play_session) { $sessionId = $stRun.play_session }
  if ($stRun.log_file) { $script:logFilePath = $stRun.log_file }
  $results.sessionId = $sessionId
  Write-Output "PLAY READY: session=$sessionId"

  # 等待客户端主模块初始化完毕（轮询注入直到成功）
  $injected = $false
  for ($try = 1; $try -le 12; $try++) {
    Start-Sleep -Seconds 2
    try {
      Exec-Client "" (Join-Path $baseDir "playtest_client_probe.lua")
      $results.clientInit = Wait-Log "P117_CLIENT\|" $sessionId 6
      $injected = $true
      break
    } catch {
      Write-Output "Waiting client runtime ready (attempt $try)..."
    }
  }
  if (!$injected) { throw "Client probe injection timed out" }
  Write-Output "CLIENT PROBE READY: $($results.clientInit)"

  Exec-Client "require('client.main').proto117Client.set_modes('$ChestMode','$BottleMode',$CrownTopY)"
  Start-Sleep -Milliseconds 500

  # ==================== 场景 1：真实东北岛 海岛2 (150,0,150) 宝箱击破熄灭 -> 刷新自动重亮 ====================
  # 先留出 2s 让客户端流式块随相机加载完整东北岛，相机置于 36m 绕岛南检查点跟随视角 (150, 14, 96) -> (150, 4.5, 150)
  Exec-Client "require('client.main').proto117Client.set_camera_look(150, 14.0, 96, 150, 4.5, 150)"
  $null = Wait-Log "P117_CAM\|" $sessionId 10
  Start-Sleep -Milliseconds 1800
  Exec-Client "print('MARK_CHEST_LIT ' .. require('client.main').proto117Client.push_ne_chest(1))"
  $results.chestLifecycle.lit = Wait-Log "MARK_CHEST_LIT " $sessionId 10
  Start-Sleep -Milliseconds 1200
  $results.screenshots += (Take-GameShot "dyn_chest_01_lit.png")

  # 模拟宝箱被击破移出区域 -> 主模型与光柱即时熄灭，orphan = 0
  Exec-Client "print('MARK_CHEST_OFF ' .. require('client.main').proto117Client.push_objects({}))"
  $results.chestLifecycle.extinguished = Wait-Log "MARK_CHEST_OFF " $sessionId 10
  Start-Sleep -Milliseconds 1000
  $results.screenshots += (Take-GameShot "dyn_chest_02_extinguished.png")

  # 模拟 180s 后宝箱以 batch=2 刷新 -> 新宝箱与光柱自动重亮
  Exec-Client "print('MARK_CHEST_RELIT ' .. require('client.main').proto117Client.push_ne_chest(2))"
  $results.chestLifecycle.relit = Wait-Log "MARK_CHEST_RELIT " $sessionId 10
  Start-Sleep -Milliseconds 1200
  $results.screenshots += (Take-GameShot "dyn_chest_03_relit.png")

  # 实机验证 #114 碎花草 ModelVisible=false + IsStaticOptimization=true 在试玩运行态的效果：
  # 1) 真实海岛2 FULL (9/15 南侧隐藏) 18m 近景
  Exec-Client "require('client.main').proto117Client.set_camera_look(150, 8.2, 132, 150, 2.0, 150)"
  Start-Sleep -Milliseconds 1200
  $results.screenshots += (Take-GameShot "dyn_clutter_full_ne_close.png")
  # 2) 同构中央宝箱岛 LIGHT (4/15 正南核心隐藏) 18m 近景
  Exec-Client "require('client.main').proto117Client.set_camera_look(0, 8.2, -18, 0, 2.0, 0)"
  Start-Sleep -Milliseconds 1200
  $results.screenshots += (Take-GameShot "dyn_clutter_light_center_close.png")

  # ==================== 场景 2：漂流瓶 15/40/60m 真实视角 + 炮弹落水花 2638 同框区分度 + 移除零孤儿 ====================
  Exec-Client "print('MARK_BOTTLE_ON ' .. require('client.main').proto117Client.push_single_bottle(175, 75, 1))"
  $results.bottleLifecycle.spawned = Wait-Log "MARK_BOTTLE_ON " $sessionId 10
  Start-Sleep -Milliseconds 800

  $bCams = @(
    @{ d = 15; ey = 6.2; ez = 60 },
    @{ d = 40; ey = 14.0; ez = 35 },
    @{ d = 60; ey = 18.0; ez = 15 }
  )
  foreach ($c in $bCams) {
    Exec-Client "require('client.main').proto117Client.set_camera_look(175, $($c.ey), $($c.ez), 175, 0.2, 75)"
    Start-Sleep -Milliseconds 800
    $results.screenshots += (Take-GameShot "dyn_bottle_${BottleMode}_dist$($c.d).png")
  }

  # 距瓶 15m 旁侧 4.0m 处触发正式炮弹落水特效 official://effect/2638 (Scale=0.6) 同框对比区分度
  Exec-Client "require('client.main').proto117Client.set_camera_look(177, 6.8, 59, 177, 0.4, 75)"
  Exec-Client "require('client.main').proto117Client.spawn_splash_compare(179.0, 0.1, 75)"
  $null = Wait-Log "P117_SPLASH\|" $sessionId 10
  Start-Sleep -Milliseconds 800
  $results.screenshots += (Take-GameShot "dyn_bottle_vs_splash_2638.png")
  Exec-Client "require('client.main').proto117Client.clear_temp_fx()"
  Start-Sleep -Milliseconds 400

  # 模拟漂流瓶被拾取/销毁 -> 主模型与水圈同步移除，orphan = 0
  Exec-Client "print('MARK_BOTTLE_OFF ' .. require('client.main').proto117Client.push_objects({}))"
  $results.bottleLifecycle.afterRemove = Wait-Log "MARK_BOTTLE_OFF " $sessionId 10

  # ==================== 场景 3：50 只漂流瓶（<100m 视野内）同时在线三窗性能压测与零孤儿回收 ====================
  # 相机置于 (175, 16, 36) 望向正北前方 18~82m 的 50 瓶扇区中心 (175, 0.2, 95)
  Exec-Client "require('client.main').proto117Client.set_camera_look(175, 16.0, 36, 175, 0.2, 95)"
  Start-Sleep -Milliseconds 800

  # 3a) 基线窗（0 只漂流瓶）
  Exec-Client "require('client.main').proto117Client.start_perf('baseline_0')"
  $null = Wait-Log "P117_PERF_START\|label=baseline_0" $sessionId 10
  Start-Sleep -Seconds $PerfSeconds
  Exec-Client "require('client.main').proto117Client.stop_perf()"
  $results.perfWindows.baseline_0 = Wait-Log "P117_PERF\|label=baseline_0" $sessionId 10
  Write-Output "PERF BASELINE: $($results.perfWindows.baseline_0)"

  # 3b) 50 只纯瓶对照组（无水圈）
  Exec-Client "require('client.main').proto117Client.set_modes('$ChestMode','none',$CrownTopY)"
  Exec-Client "print('MARK_STRESS50_NORING ' .. require('client.main').proto117Client.push_stress50(175, 50))"
  $results.perfWindows.stress50_noring_inspect = Wait-Log "MARK_STRESS50_NORING " $sessionId 10
  Start-Sleep -Milliseconds 1200
  Exec-Client "require('client.main').proto117Client.start_perf('stress50_noring')"
  $null = Wait-Log "P117_PERF_START\|label=stress50_noring" $sessionId 10
  Start-Sleep -Seconds $PerfSeconds
  Exec-Client "require('client.main').proto117Client.stop_perf()"
  $results.perfWindows.stress50_noring = Wait-Log "P117_PERF\|label=stress50_noring" $sessionId 10
  Write-Output "PERF 50 NO-RING: $($results.perfWindows.stress50_noring)"

  # 3c) 50 只带推荐水圈压测组（RING_B 1.8m 单环）
  Exec-Client "require('client.main').proto117Client.set_modes('$ChestMode','$BottleMode',$CrownTopY)"
  Start-Sleep -Milliseconds 1200
  Exec-Client "print('MARK_STRESS50_RING ' .. require('client.main').proto117Client.inspect())"
  $results.perfWindows.stress50_ring_inspect = Wait-Log "MARK_STRESS50_RING " $sessionId 10
  $results.screenshots += (Take-GameShot "dyn_stress50_${BottleMode}.png")
  Exec-Client "require('client.main').proto117Client.start_perf('stress50_ring')"
  $null = Wait-Log "P117_PERF_START\|label=stress50_ring" $sessionId 10
  Start-Sleep -Seconds $PerfSeconds
  Exec-Client "require('client.main').proto117Client.stop_perf()"
  $results.perfWindows.stress50_ring = Wait-Log "P117_PERF\|label=stress50_ring" $sessionId 10
  Write-Output "PERF 50 RING_B: $($results.perfWindows.stress50_ring)"

  # 3d) 全量移除 50 只 -> 验证零孤儿回收 + 卸载探针
  Exec-Client "print('MARK_AFTER_CLEAN ' .. require('client.main').proto117Client.push_objects({}))"
  $results.cleanup.afterClear50 = Wait-Log "MARK_AFTER_CLEAN " $sessionId 10
  Write-Output "CLEANUP 50: $($results.cleanup.afterClear50)"
  Exec-Client "require('client.main').proto117Client.uninstall()"
  $results.cleanup.clientUninstall = Wait-Log "P117_CLIENT_UNINSTALLED\|" $sessionId 10
} finally {
  if ($playStarted) {
    try {
      $null = & $CliPath --editor-instance $EditorInstance --json --timeout 45 play stop --wait-idle
    } catch {
      Write-Warning "play stop warning: $_"
    }
    $stAfter = Wait-Runtime $false 45
    $results.cleanup.editModeAfter = $stAfter.edit_mode
    $results.cleanup.editorStateAfter = $stAfter.editor_state
  }
  if ($editorTouched) {
    try {
      $rest = Run-EditorOverlay "RESTORE"
      $results.cleanup.editorRestore = $rest
      Write-Output "EDITOR RESTORE: $rest"
    } catch {
      Write-Warning "editor restore warning: $_"
    }
  }
}

if ($sessionId) {
  $traceArgs = @("log", "trace", "--play-session", $sessionId)
  if ($script:logFilePath) { $traceArgs += @("--log-path", $script:logFilePath) }
  $traceRaw = & $CliPath @traceArgs
  if ($LASTEXITCODE -eq 0 -and $traceRaw) {
    $results.trace = ($traceRaw | ConvertFrom-Json)
  }
}
$results.codeAfter = Assert-CodeClean "after_play"

$outJson = Join-Path $baseDir "playtest_results.json"
$results | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $outJson -Encoding utf8
Write-Output "Saved playtest results to $outJson"

