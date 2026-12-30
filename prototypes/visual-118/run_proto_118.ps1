param(
  [ValidateSet("Probe", "CalibOnly", "Full", "Restore")]
  [string]$Phase = "Probe",
  [double]$HeightB = 17.5,
  [double]$HeightC = 29.5,
  [double]$Rock55308H = 10.0,
  [double]$Peak7000099H = 22.0,
  [string[]]$Variants = @("A", "B", "C")
)

$ErrorActionPreference = "Stop"
$CLI = Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"
$Instance = "19858"
$baseDir = $PSScriptRoot
$shotDir = Join-Path $baseDir "shots"
$tmpLuaDir = Join-Path $baseDir "_run_lua"
New-Item -ItemType Directory -Force -Path $shotDir | Out-Null
New-Item -ItemType Directory -Force -Path $tmpLuaDir | Out-Null

$tpl = Get-Content -Raw -LiteralPath (Join-Path $baseDir "proto_118.lua")

function Wait-Shot([string]$Path, [int]$TimeoutMs = 8000) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path).Length -gt 2048)) {
      return $true
    }
    Start-Sleep -Milliseconds 150
  }
  return $false
}

function Run-Lua([string]$Action, [string]$Variant = "A", [string]$Mode = "none") {
  $lua = $tpl.
    Replace("__ACTION__", $Action).
    Replace("__VARIANT__", $Variant).
    Replace("__MODE__", $Mode).
    Replace("__OUTDIR__", ($shotDir -replace "\\", "/")).
    Replace("__HEIGHT_B__", ([string]$HeightB)).
    Replace("__HEIGHT_C__", ([string]$HeightC)).
    Replace("__ROCK_55308_H__", ([string]$Rock55308H)).
    Replace("__PEAK_7000099_H__", ([string]$Peak7000099H))
  $runFile = Join-Path $tmpLuaDir ("run_${Action}_${Variant}_${Mode}.lua")
  Set-Content -LiteralPath $runFile -Value $lua -Encoding utf8NoBOM
  $raw = & $CLI --editor-instance $Instance --json --timeout 70 exec --platform editor --expect-edit-mode --file $runFile --exec-timeout 60
  if ($LASTEXITCODE -ne 0) {
    throw "CLI failed ($Action/$Variant/$Mode): $raw"
  }
  $r = $raw | ConvertFrom-Json
  if (($r.ok -eq $false) -or ($r.success -eq $false) -or $r.execution_mode -ne "sync_eval") {
    throw "Lua exec failed ($Action/$Variant/$Mode): $($r | ConvertTo-Json -Compress)"
  }
  if ($r.result -is [string]) { return $r.result }
  return $r.result.representation.Trim('"')
}

function Collect-Shots([string]$ShotOutput, [string]$Prefix, [string]$Variant, [string]$Group, [ref]$List) {
  foreach ($item in ($ShotOutput -split "\|")) {
    if ([string]::IsNullOrWhiteSpace($item)) { continue }
    $p = $item -split "=", 2
    if ($p.Count -eq 2 -and (Wait-Shot $p[1] 8000)) {
      $dstName = "${Prefix}_$($p[0]).png"
      $dst = Join-Path $shotDir $dstName
      Move-Item -Force -LiteralPath $p[1] -Destination $dst
      $List.Value += [pscustomobject]@{
        group   = $Group
        variant = $Variant
        cam     = $p[0]
        file    = $dstName
        path    = $dst
      }
      Write-Output "SHOT_OK|$dstName"
    } else {
      Write-Warning "SHOT_MISSING|$item"
    }
  }
}

$records = @()
$verifies = @()
$baseline = $null
$restored = $null

if ($Phase -eq "Restore") {
  $restored = Run-Lua "RESTORE" "A" "none"
  Write-Output $restored
  exit 0
}

try {
  $baseline = Run-Lua "INSPECT_BASELINE" "A" "none"
  Write-Output "BASELINE|$baseline"

  if ($Phase -eq "Probe") {
    Write-Output (Run-Lua "PREP_ASSET_PROBE" "A" "probe")
    Start-Sleep -Milliseconds 1500
    $sOut = Run-Lua "SNAP_ASSET_PROBE" "A" "probe"
    Collect-Shots $sOut "probe" "PROBE" "asset_probe" ([ref]$records)
  }
  elseif ($Phase -eq "CalibOnly") {
    foreach ($v in @("B", "C")) {
      Write-Output (Run-Lua "PREP_VARIANT" $v "calib")
      Start-Sleep -Milliseconds 1500
      $ver = Run-Lua "VERIFY_CONTRACTS" $v "calib"
      $verifies += $ver
      Write-Output $ver
      $cOut = Run-Lua "SNAP_CALIB" $v "calib"
      Collect-Shots $cOut ("calib_" + $v) $v "calib" ([ref]$records)
    }
  }
  elseif ($Phase -eq "Full") {
    foreach ($v in $Variants) {
      # 1. 1x1x1m 标尺标定图
      Write-Output (Run-Lua "PREP_VARIANT" $v "calib")
      Start-Sleep -Milliseconds 1500
      $ver = Run-Lua "VERIFY_CONTRACTS" $v "calib"
      $verifies += $ver
      Write-Output $ver
      $cOut = Run-Lua "SNAP_CALIB" $v "calib"
      Collect-Shots $cOut ("calib_" + $v) $v "calib" ([ref]$records)

      # 2. 187.5m 远望 + 三级高度秩序 + 80m 中距接近图（无标尺）
      Write-Output (Run-Lua "PREP_VARIANT" $v "far_mid")
      Start-Sleep -Milliseconds 1500
      $fOut = Run-Lua "SNAP_FAR_MID" $v "far_mid"
      Collect-Shots $fOut ("view_" + $v) $v "far_mid" ([ref]$records)

      # 3. 36m 轨道四象限（东/南/西/北）Lv1 & Lv7 十杀实船巡航背侧无遮挡验证
      foreach ($q in @("orbit_east", "orbit_south", "orbit_west", "orbit_north")) {
        Write-Output (Run-Lua "PREP_VARIANT" $v $q)
        Start-Sleep -Milliseconds 1800
        $oOut = Run-Lua "SNAP_ORBIT" $v $q
        Collect-Shots $oOut ("orbit_" + $v) $v $q ([ref]$records)
      }
    }
  }
} finally {
  try {
    $restored = Run-Lua "RESTORE" "A" "none"
    Write-Output "FINALLY|$restored"
  } catch {
    Write-Error "RESTORE_FAILED: $_"
  }
}

$summary = [pscustomobject]@{
  phase        = $Phase
  heightB      = $HeightB
  heightC      = $HeightC
  rock55308H   = $Rock55308H
  peak7000099H = $Peak7000099H
  baseline     = $baseline
  verifies     = $verifies
  restored     = $restored
  shots        = $records
}
$summaryPath = Join-Path $baseDir ("run_summary_" + $Phase.ToLower() + ".json")
$summary | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $summaryPath -Encoding utf8
Write-Output "SUMMARY_WRITTEN|$summaryPath|shots=$($records.Count)"

