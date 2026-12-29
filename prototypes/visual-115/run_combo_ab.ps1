$ErrorActionPreference = "Stop"
$CLI = Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"
$inst = "百人海战大乱斗"
$baseDir = $PSScriptRoot
$shotDir = Join-Path $baseDir "shots\combo"
New-Item -ItemType Directory -Force -Path $shotDir | Out-Null
$tpl = Get-Content -Raw -LiteralPath (Join-Path $baseDir "combo_ab.lua")

function Wait-Shot([string]$Path, [int]$TimeoutMs = 6000) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path).Length -gt 1024)) { return $true }
    Start-Sleep -Milliseconds 150
  }
  return $false
}

function Run-Lua([string]$Action, [string]$Variant = "CA") {
  $lua = $tpl.Replace("__ACTION__", $Action).Replace("__VARIANT__", $Variant).Replace("__OUTDIR__", ($shotDir -replace "\\", "/"))
  $runFile = Join-Path $baseDir "run_combo_${Action}_${Variant}.lua"
  Set-Content -LiteralPath $runFile -Value $lua -Encoding utf8NoBOM
  $r = & $CLI --editor-instance $inst --json --timeout 65 exec --platform editor --expect-edit-mode --file $runFile --exec-timeout 55 | ConvertFrom-Json
  if (($r.ok -eq $false) -or ($r.success -eq $false) -or $r.execution_mode -ne "sync_eval") {
    throw "Combo $Action/$Variant failed: $($r | ConvertTo-Json -Compress)"
  }
  if ($r.result -is [string]) { return $r.result }
  return $r.result.representation.Trim('"')
}

$manifest = @()
try {
  # 1. Calib with 1s load wait
  Write-Output (Run-Lua "PREP_CALIB" "CA")
  Start-Sleep -Milliseconds 1200
  $cRes = Run-Lua "SNAP_CALIB" "CA"
  $parts = $cRes -split "=", 2
  if ($parts.Count -eq 2 -and (Wait-Shot $parts[1] 6000)) {
    $dst = Join-Path $shotDir "buoy_calib.png"
    Move-Item -Force -LiteralPath $parts[1] -Destination $dst
    $manifest += [pscustomobject]@{ variant = "CALIB"; cam = "calib"; path = $dst }
  }

  # 2. Combo CA / CB / CC (Extended Sea + Water-B + Fog + 0/65m/28m buoys)
  foreach ($v in @("CA", "CB", "CC")) {
    Write-Output (Run-Lua "PREP_COMBO" $v)
    Start-Sleep -Milliseconds 1200
    $sRes = Run-Lua "SNAP_COMBO" $v
    foreach ($item in ($sRes -split "\|")) {
      $p = $item -split "=", 2
      if ($p.Count -eq 2 -and (Wait-Shot $p[1] 6000)) {
        $dst = Join-Path $shotDir ("combo_" + $v + "_" + $p[0] + ".png")
        Move-Item -Force -LiteralPath $p[1] -Destination $dst
        $manifest += [pscustomobject]@{ variant = $v; cam = $p[0]; path = $dst }
      } else {
        Write-Warning "Missing: $item"
      }
    }
  }
} finally {
  Write-Output (Run-Lua "RESTORE" "CA")
}

$manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $shotDir "manifest.json") -Encoding utf8
$manifest | Format-Table -AutoSize

