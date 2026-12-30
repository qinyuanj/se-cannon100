param(
  [string[]]$Stages = @("All"),
  [string]$EditorInstance = "19857",
  [int]$WaitMs = 1200
)

$ErrorActionPreference = "Stop"
$Stages = @($Stages | ForEach-Object { $_ -split "," } | ForEach-Object { $_.Trim() } | Where-Object { $_ })
$validStages = @("All", "Inspect", "Calib", "Shadow", "GateScale", "Shore", "Color", "Ships", "Audit", "Restore")
foreach ($st in $Stages) {
  if ($validStages -notcontains $st) { throw "Invalid stage: $st" }
}
$CLI = Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"
$baseDir = $PSScriptRoot
$shotDir = Join-Path $baseDir "shots"
New-Item -ItemType Directory -Force -Path $shotDir | Out-Null
$tpl = Get-Content -Raw -LiteralPath (Join-Path $baseDir "proto116.lua")

function Wait-Shot([string]$Path, [int]$TimeoutMs = 8000) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path).Length -gt 1024)) { return $true }
    Start-Sleep -Milliseconds 150
  }
  return $false
}

function Run-Lua([string]$Action, [string]$Variant = "DEFAULT") {
  $lua = $tpl.Replace("__ACTION__", $Action).Replace("__VARIANT__", $Variant).Replace("__OUTDIR__", ($shotDir -replace "\\", "/"))
  $runFile = Join-Path $baseDir ("_run_{0}_{1}.lua" -f $Action, $Variant)
  Set-Content -LiteralPath $runFile -Value $lua -Encoding utf8NoBOM
  $r = & $CLI --editor-instance $EditorInstance --json --timeout 65 exec --platform editor --expect-edit-mode --file $runFile --exec-timeout 55 | ConvertFrom-Json
  if (($r.ok -eq $false) -or ($r.success -eq $false) -or $r.execution_mode -ne "sync_eval") {
    throw "proto116 $Action/$Variant failed: $($r | ConvertTo-Json -Compress)"
  }
  if ($r.result -is [string]) { return $r.result }
  return $r.result.representation.Trim('"')
}

$records = [System.Collections.Generic.List[object]]::new()
$logs = [System.Collections.Generic.List[string]]::new()

function Capture-Batch([string]$Stage, [string]$PrepAction, [string]$SnapAction, [string]$Variant, [string]$Prefix) {
  $prepOut = Run-Lua $PrepAction $Variant
  $logs.Add("[$Stage/$Variant] $prepOut")
  Write-Output "[$Stage/$Variant] $prepOut"
  Start-Sleep -Milliseconds $WaitMs
  $snapOut = Run-Lua $SnapAction $Variant
  foreach ($item in ($snapOut -split "\|")) {
    $p = $item -split "=", 2
    if ($p.Count -eq 2 -and (Wait-Shot $p[1] 8000)) {
      $dst = Join-Path $shotDir ("{0}_{1}.png" -f $Prefix, $p[0])
      Move-Item -Force -LiteralPath $p[1] -Destination $dst
      $records.Add([pscustomobject]@{
        stage = $Stage
        variant = $Variant
        cam = $p[0]
        path = ($dst -replace "\\", "/")
      })
    } else {
      Write-Warning "Missing shot: $Stage/$Variant -> $item"
    }
  }
}

$runAll = $Stages -contains "All"
$shouldRestore = -not ($Stages.Count -eq 1 -and $Stages[0] -eq "Inspect")

try {
  if ($runAll -or ($Stages -contains "Inspect")) {
    $baseOut = Run-Lua "INSPECT_BASELINE" "BASE"
    $logs.Add("[Inspect] $baseOut")
    Write-Output "[Inspect] $baseOut"
  }

  if ($runAll -or ($Stages -contains "Calib")) {
    Capture-Batch "Calib" "PREP_CALIB" "SNAP_CALIB" "CALIB" "00_calib"
  }

  if ($runAll -or ($Stages -contains "Shadow")) {
    foreach ($v in @("G0_base", "G1_noshadow", "G2_tuned")) {
      Capture-Batch "Shadow" "PREP_SHADOW" "SNAP_SHADOW" $v ("01_shadow_" + $v)
    }
  }

  if ($runAll -or ($Stages -contains "GateScale")) {
    foreach ($v in @("S1", "S2", "S3")) {
      Capture-Batch "GateScale" "PREP_GATE_SCALE" "SNAP_GATE_SCALE" $v ("02_gate_" + $v)
    }
  }

  if ($runAll -or ($Stages -contains "Shore")) {
    foreach ($v in @("D0", "D1", "D2", "D3")) {
      Capture-Batch "Shore" "PREP_SHORE" "SNAP_SHORE" $v ("03_shore_" + $v)
    }
  }

  if ($runAll -or ($Stages -contains "Color")) {
    foreach ($v in @("CA_unified", "CB_accent")) {
      Capture-Batch "Color" "PREP_COLOR" "SNAP_COLOR" $v ("04_color_" + $v)
    }
  }

  if ($runAll -or ($Stages -contains "Ships")) {
    Capture-Batch "Ships" "PREP_SHIPS" "SNAP_SHIPS" "SHIPS" "05_ships"
  }

  if ($runAll -or ($Stages -contains "Audit")) {
    $auditOut = Run-Lua "AUDIT" "AUDIT"
    $logs.Add("[Audit] $auditOut")
    Write-Output "[Audit] $auditOut"
  }
} finally {
  if ($shouldRestore) {
    $restoreOut = Run-Lua "RESTORE" "CLEAN"
    $logs.Add("[Restore] $restoreOut")
    Write-Output "[Restore] $restoreOut"
  }
}

$manifestPath = Join-Path $baseDir "manifest_run.json"
[pscustomobject]@{
  editorInstance = $EditorInstance
  stages = $Stages
  logs = $logs
  shots = $records
} | ConvertTo-Json -Depth 5 | Set-Content -LiteralPath $manifestPath -Encoding utf8
Write-Output "Saved run manifest to $manifestPath ($($records.Count) shots)"

