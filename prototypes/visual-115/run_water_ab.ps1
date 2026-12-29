$ErrorActionPreference = "Stop"
$CLI = Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"
$inst = "百人海战大乱斗"
$baseDir = $PSScriptRoot
$shotDir = Join-Path $baseDir "shots\water"
New-Item -ItemType Directory -Force -Path $shotDir | Out-Null
$tpl = Get-Content -Raw -LiteralPath (Join-Path $baseDir "water_ab.lua")

$manifest = @()
foreach ($v in @("A", "B", "C")) {
  $lua = $tpl.Replace("__VARIANT__", $v).Replace("__OUTDIR__", ($shotDir -replace "\\", "/"))
  $runFile = Join-Path $baseDir "run_water_$v.lua"
  Set-Content -LiteralPath $runFile -Value $lua -Encoding utf8NoBOM
  $r = & $CLI --editor-instance $inst --json --timeout 65 exec --platform editor --expect-edit-mode --file $runFile --exec-timeout 55 | ConvertFrom-Json
  if (($r.ok -eq $false) -or ($r.success -eq $false) -or $r.execution_mode -ne "sync_eval") {
    throw "Water variant $v failed: $($r | ConvertTo-Json -Compress)"
  }
  $resStr = if ($r.result -is [string]) { $r.result } else { $r.result.representation.Trim('"') }
  foreach ($item in ($resStr -split "\|")) {
    $parts = $item -split "=", 2
    if ($parts.Count -eq 2 -and (Test-Path -LiteralPath $parts[1])) {
      $dst = Join-Path $shotDir ("water_" + $v + "_" + $parts[0] + ".png")
      Move-Item -Force -LiteralPath $parts[1] -Destination $dst
      $manifest += [pscustomobject]@{ variant = $v; cam = $parts[0]; path = $dst }
    } else {
      Write-Warning "Missing screenshot: $item"
    }
  }
}

# 立即还原基线 A
$restoreLua = $tpl.Replace("__VARIANT__", "RESTORE").Replace("__OUTDIR__", ($shotDir -replace "\\", "/"))
$restoreFile = Join-Path $baseDir "run_water_RESTORE.lua"
Set-Content -LiteralPath $restoreFile -Value $restoreLua -Encoding utf8NoBOM
$rr = & $CLI --editor-instance $inst --json --timeout 30 exec --platform editor --expect-edit-mode --file $restoreFile | ConvertFrom-Json
Write-Output ("RESTORE: " + $rr.result)
$manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $shotDir "manifest.json") -Encoding utf8
$manifest | Format-Table -AutoSize

