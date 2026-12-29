$ErrorActionPreference = "Stop"
$CLI = Join-Path $env:USERPROFILE ".eggitor\cli\editor-cli.exe"
$inst = "百人海战大乱斗"
$baseDir = $PSScriptRoot
$shotDir = Join-Path $baseDir "shots\edge"
New-Item -ItemType Directory -Force -Path $shotDir | Out-Null
$tpl = Get-Content -Raw -LiteralPath (Join-Path $baseDir "edge_ab.lua")

function Wait-Shot([string]$Path, [int]$TimeoutMs = 5000) {
  $sw = [System.Diagnostics.Stopwatch]::StartNew()
  while ($sw.ElapsedMilliseconds -lt $TimeoutMs) {
    if ((Test-Path -LiteralPath $Path) -and ((Get-Item -LiteralPath $Path).Length -gt 1024)) {
      return $true
    }
    Start-Sleep -Milliseconds 150
  }
  return $false
}

$manifest = @()
try {
  foreach ($m in @("CALIB", "E0", "EA", "EB", "EC")) {
    $lua = $tpl.Replace("__MODE__", $m).Replace("__OUTDIR__", ($shotDir -replace "\\", "/"))
    $runFile = Join-Path $baseDir "run_edge_$m.lua"
    Set-Content -LiteralPath $runFile -Value $lua -Encoding utf8NoBOM
    $r = & $CLI --editor-instance $inst --json --timeout 65 exec --platform editor --expect-edit-mode --file $runFile --exec-timeout 55 | ConvertFrom-Json
    if (($r.ok -eq $false) -or ($r.success -eq $false) -or $r.execution_mode -ne "sync_eval") {
      throw "Edge mode $m failed: $($r | ConvertTo-Json -Compress)"
    }
    $resStr = if ($r.result -is [string]) { $r.result } else { $r.result.representation.Trim('"') }
    foreach ($item in ($resStr -split "\|")) {
      $parts = $item -split "=", 2
      if ($parts.Count -eq 2 -and $parts[0] -ne "buoys") {
        if (Wait-Shot $parts[1] 6000) {
          $dst = Join-Path $shotDir ("edge_" + $m + "_" + $parts[0] + ".png")
          Move-Item -Force -LiteralPath $parts[1] -Destination $dst
          $manifest += [pscustomobject]@{ mode = $m; cam = $parts[0]; path = $dst }
        } else {
          Write-Warning "Timed out waiting for screenshot: $item"
        }
      }
    }
  }
} finally {
  $cleanLua = $tpl.Replace("__MODE__", "CLEANUP").Replace("__OUTDIR__", ($shotDir -replace "\\", "/"))
  $cleanFile = Join-Path $baseDir "run_edge_CLEANUP.lua"
  Set-Content -LiteralPath $cleanFile -Value $cleanLua -Encoding utf8NoBOM
  $cr = & $CLI --editor-instance $inst --json --timeout 30 exec --platform editor --expect-edit-mode --file $cleanFile | ConvertFrom-Json
  Write-Output ("CLEANUP: " + $cr.result)
}

$manifest | ConvertTo-Json -Depth 4 | Set-Content -LiteralPath (Join-Path $shotDir "manifest.json") -Encoding utf8
$manifest | Format-Table -AutoSize

