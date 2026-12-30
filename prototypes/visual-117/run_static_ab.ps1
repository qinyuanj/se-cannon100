[CmdletBinding()]
param(
  [string]$EditorInstance = "19858",
  [string[]]$Stages = @("Inventory", "Calib", "ChestBeam", "Clutter", "Shots", "BottleRing"),
  [string]$BeamMode = "mesh_54531",
  [string]$RingMode = "mesh_59269",
  [double]$CrownTopY = 11.11,
  [string]$CliPath = (Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe")
)

$ErrorActionPreference = "Stop"
$Stages = @($Stages | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ -ne "" })
$baseDir = $PSScriptRoot
$shotDir = Join-Path $baseDir "shots"
$tmpLuaDir = Join-Path $baseDir "_run_lua"
New-Item -ItemType Directory -Force -Path $shotDir, $tmpLuaDir | Out-Null
$tpl = Get-Content -Raw -LiteralPath (Join-Path $baseDir "editor_ab.lua")

function Wait-Shot([string]$Path, [int]$TimeoutMs = 8000) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path).Length -gt 2048)) { return $true }
    Start-Sleep -Milliseconds 150
  }
  return $false
}

function Invoke-EditorLua {
  param(
    [string]$Action,
    [string]$Variant = "BEAM_0",
    [string]$Clutter = "NONE"
  )
  $lua = $tpl
  $lua = $lua.Replace("__ACTION__", $Action)
  $lua = $lua.Replace("__VARIANT__", $Variant)
  $lua = $lua.Replace("__CLUTTER__", $Clutter)
  $lua = $lua.Replace("__BEAM_MODE__", $BeamMode)
  $lua = $lua.Replace("__RING_MODE__", $RingMode)
  $lua = $lua.Replace("__CROWN_TOP_Y__", ([string]$CrownTopY))
  $lua = $lua.Replace("__OUTDIR__", ($shotDir -replace "\\", "/"))
  $runFile = Join-Path $tmpLuaDir "run_${Action}_${Variant}_${Clutter}.lua"
  Set-Content -LiteralPath $runFile -Value $lua -Encoding utf8NoBOM
  $raw = & $CliPath --editor-instance $EditorInstance --json --timeout 70 exec --platform editor --expect-edit-mode --file $runFile --exec-timeout 60
  if ($LASTEXITCODE -ne 0) { throw "CLI failed ($Action/$Variant/$Clutter): $raw" }
  $r = $raw | ConvertFrom-Json
  if (($r.ok -eq $false) -or ($r.success -eq $false) -or $r.execution_mode -ne "sync_eval") {
    throw "Editor exec failed ($Action/$Variant/$Clutter): $($r | ConvertTo-Json -Compress)"
  }
  if ($r.result -is [string]) { return $r.result }
  if ($null -ne $r.result.representation) { return $r.result.representation.Trim('"') }
  return [string]$r.result
}

function Collect-Shots([string]$ShotResult, [string]$Prefix, [string]$Category, [string]$VariantLabel, [ref]$List) {
  foreach ($item in ($ShotResult -split "\|")) {
    $parts = $item -split "=", 2
    if ($parts.Count -eq 2 -and (Wait-Shot $parts[1] 8000)) {
      $dst = Join-Path $shotDir ("${Prefix}_" + $parts[0] + ".png")
      Move-Item -Force -LiteralPath $parts[1] -Destination $dst
      $List.Value += [pscustomobject]@{
        category = $Category
        variant = $VariantLabel
        cam = $parts[0]
        path = $dst
      }
    } else {
      Write-Warning "Shot missing or empty: $item"
    }
  }
}

# 入口安全检查：确认绑定目标为空闲编辑态
$st = (& $CliPath --editor-instance $EditorInstance --json --timeout 15 status) | ConvertFrom-Json
if (!$st.is_se_mode -or !$st.edit_mode -or $st.in_game_runtime -or $st.editor_state -ne "idle") {
  throw "编辑器未处于空闲 SE 编辑态: $($st | ConvertTo-Json -Compress)"
}

$records = [ordered]@{
  editorInstance = $EditorInstance
  mapName = $st.map_name
  beamMode = $BeamMode
  ringMode = $RingMode
  crownTopY = $CrownTopY
  inventory = $null
  calib = $null
  chestLog = @()
  clutterLog = @()
  shotsRegression = $null
  bottleLog = @()
  restore = $null
  screenshots = @()
}
$shotList = @()

try {
  if ($Stages -contains "Inventory") {
    $inv = Invoke-EditorLua -Action "INVENTORY"
    $records.inventory = $inv
    Write-Output "=== INVENTORY ==="
    Write-Output $inv
  }

  if ($Stages -contains "Calib") {
    $cPrep = Invoke-EditorLua -Action "PREP_CALIB"
    $records.calib = $cPrep
    Write-Output $cPrep
    Start-Sleep -Milliseconds 1400
    $cSnap = Invoke-EditorLua -Action "SNAP_CALIB"
    Collect-Shots -ShotResult $cSnap -Prefix "calib" -Category "calib" -VariantLabel "CALIB" -List ([ref]$shotList)
  }

  if ($Stages -contains "ChestBeam") {
    foreach ($v in @("BEAM_0", "BEAM_A", "BEAM_B", "BEAM_C")) {
      $p = Invoke-EditorLua -Action "PREP_CHEST" -Variant $v -Clutter "NONE"
      $records.chestLog += $p
      Write-Output $p
      Start-Sleep -Milliseconds 1200
      $s = Invoke-EditorLua -Action "SNAP_CHEST" -Variant $v -Clutter "NONE"
      Collect-Shots -ShotResult $s -Prefix ("chest_" + $v.ToLower()) -Category "chest_beam" -VariantLabel $v -List ([ref]$shotList)

      if ($v -ne "BEAM_0") {
        $pr = Invoke-EditorLua -Action "PREP_CHEST_RULER" -Variant $v -Clutter "NONE"
        Write-Output $pr
        Start-Sleep -Milliseconds 1000
        $sr = Invoke-EditorLua -Action "SNAP_CHEST_RULER" -Variant $v -Clutter "NONE"
        Collect-Shots -ShotResult $sr -Prefix ("chest_" + $v.ToLower()) -Category "chest_beam_ruler" -VariantLabel $v -List ([ref]$shotList)
      }
    }
  }

  if ($Stages -contains "Clutter") {
    foreach ($cl in @("NONE", "LIGHT", "FULL")) {
      $p = Invoke-EditorLua -Action "PREP_CHEST" -Variant "BEAM_B" -Clutter $cl
      $records.clutterLog += $p
      Write-Output $p
      Start-Sleep -Milliseconds 1000
      $s = Invoke-EditorLua -Action "SNAP_CHEST" -Variant "BEAM_B" -Clutter $cl
      Collect-Shots -ShotResult $s -Prefix ("clutter_" + $cl.ToLower()) -Category "island_clutter" -VariantLabel ("BEAM_B+" + $cl) -List ([ref]$shotList)
    }
  }

  if ($Stages -contains "Shots") {
    # 在 BEAM_B + FULL 清理开启状态下回归东北岛 shots[1..3] 三炮射界
    $null = Invoke-EditorLua -Action "PREP_CHEST" -Variant "BEAM_B" -Clutter "FULL"
    $reg = Invoke-EditorLua -Action "CHECK_SHOTS"
    $records.shotsRegression = $reg
    Write-Output "=== SHOTS REGRESSION ==="
    Write-Output $reg
  }

  if ($Stages -contains "BottleRing") {
    foreach ($rv in @("RING_A", "RING_B", "RING_C")) {
      $p = Invoke-EditorLua -Action "PREP_BOTTLE" -Variant $rv
      $records.bottleLog += $p
      Write-Output $p
      Start-Sleep -Milliseconds 1200
      $s = Invoke-EditorLua -Action "SNAP_BOTTLE" -Variant $rv
      Collect-Shots -ShotResult $s -Prefix ("bottle_" + $rv.ToLower()) -Category "bottle_ring" -VariantLabel $rv -List ([ref]$shotList)
    }
  }
} finally {
  try {
    $rest = Invoke-EditorLua -Action "RESTORE"
    $records.restore = $rest
    Write-Output "=== RESTORE ==="
    Write-Output $rest
  } catch {
    Write-Error "RESTORE FAILED: $_"
  }
}

$records.screenshots = $shotList
$outJson = Join-Path $baseDir "static_results.json"
$records | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $outJson -Encoding utf8
Write-Output "Saved static results to $outJson (shots=$($shotList.Count))"

