# 每艘船单独注入，避免把整批装配塞进一次同步执行的时间预算。
function Get-AssetPreviews($Entry) {
  $key = $Entry.key
  $files = @("front", "side", "top") | ForEach-Object {
    "orthographic/$key/${key}_$($_)_1280x720.png"
  }
  if ($Entry.skinNumber) {
    $files += "shop/$key/${key}_shop_hero_1024x1024.png"
    $files += "shop/$key/${key}_shop_card_512x512.png"
  }
  foreach ($file in $files) {
    $path = Join-Path $PreviewDir $file
    $valid = $false
    if (Test-Path -LiteralPath $path -PathType Leaf) {
      $header = Get-Content -LiteralPath $path -AsByteStream -TotalCount 24
      if ($header.Count -eq 24 -and
          [BitConverter]::ToString($header, 0, 16) -eq "89-50-4E-47-0D-0A-1A-0A-00-00-00-0D-49-48-44-52") {
        $width = [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($header, 16))
        $height = [Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($header, 20))
        $valid = $file.EndsWith("_$($width)x$height.png")
      }
    }
    [ordered]@{ file = $file; dimensions_ok = $valid }
  }
}

function Read-ReopenEvidence {
  if (-not $ReopenDir) { return }
  $sessions = Get-Content -LiteralPath (Join-Path $ReopenDir "sessions.json") -Raw | ConvertFrom-Json
  if ($sessions.cleanBefore -isnot [bool] -or -not $sessions.cleanBefore -or
      $sessions.cleanAfter -isnot [bool] -or -not $sessions.cleanAfter -or
      [int]$sessions.oldPid -le 0 -or [int]$sessions.newPid -le 0 -or
      [int]$sessions.oldPid -eq [int]$sessions.newPid) { throw "重开证据缺少干净的前后独立实例" }
  $saved = Get-Content -LiteralPath (Join-Path $ReopenDir "saved.json") -Raw | ConvertFrom-Json -AsHashtable
  $reopened = Get-Content -LiteralPath (Join-Path $ReopenDir "reopened.json") -Raw | ConvertFrom-Json -AsHashtable
  if ($saved.dirty -or $reopened.dirty) { throw "保存或重开的地图仍有未保存修改" }
  if (-not $saved.prefabs.Count -or $saved.prefabs.Count -ne $reopened.prefabs.Count) { throw "重开预设数量不一致" }
  foreach ($uri in $saved.prefabs.Keys) {
    if ($reopened.prefabs[$uri] -cne $saved.prefabs[$uri]) { throw "重开预设名称或 URI 不一致 $uri" }
  }
  return $reopened.prefabs
}

function Invoke-IslandProbe([string]$Source, [string]$FilePath) {
  $name = "M0_island_" + [guid]::NewGuid().ToString("N")
  $stage = $Source.Replace('local probeName = ""', ('local probeName = "' + $name + '"'))
  try {
    Set-Content -LiteralPath $FilePath -Value $stage -Encoding utf8NoBOM
    $move = Invoke-Probe -Platform server -FilePath $FilePath
    if (-not $move.ok -or -not $move.text.StartsWith("M0_STAGE ready=true ")) { throw $move.text }
    Start-Sleep -Milliseconds 250
    $rays = $stage.Replace('local action = "move"', 'local action = "rays"')
    Set-Content -LiteralPath $FilePath -Value $rays -Encoding utf8NoBOM
    return Invoke-Probe -Platform server -FilePath $FilePath
  } finally {
    $cleanup = $stage.Replace('local action = "move"', 'local action = "cleanup"')
    Set-Content -LiteralPath $FilePath -Value $cleanup -Encoding utf8NoBOM
    $removed = Invoke-Probe -Platform server -FilePath $FilePath
    if (-not $removed.ok -or $removed.text -ne "M0_CLEAN ok=true") { throw "清理 $name 失败 $($removed.text)" }
  }
}

function Invoke-Assets {
  $previewsMissing = 0
  $reopened = Read-ReopenEvidence
  $entries = & lua -e 'local m = require("common.assets.migrated_manifest"); print(require("dkjson").encode(m.list_entries()))'
  if ($LASTEXITCODE -ne 0) { throw "读取资产清单失败" }
  $entries = $entries | ConvertFrom-Json
  if (-not $entries.Count) { throw "空资产清单" }
  $report.assets = [ordered]@{
    expected = $entries.Count
    results = @()
    pending = @($entries.key)
    reopen_dir = $ReopenDir
    preview_dir = $PreviewDir
    evidence_complete = $false
  }
  Save-Report
  $ship = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $scriptDir "ship_assembly_probe.lua")
  $world = Get-Content -Encoding UTF8 -Raw -LiteralPath (Join-Path $scriptDir "world_asset_probe.lua")
  $probeFile = [IO.Path]::GetTempFileName()
  try {
    foreach ($entry in $entries) {
      $key = $entry.key
      if ($key -cnotmatch '^[a-z0-9_]+$') { throw "非法业务键 $key" }
      $isShip = $entry.category -eq "ship"
      if ($isShip) {
        $source = $ship.Replace('local shipKey = "ship_lv1"', ('local shipKey = "' + $key + '"'))
        $prefix = "M0_ASSEMBLY"
      } else {
        $source = $world.Replace('local assetKey = "projectile_normal"', ('local assetKey = "' + $key + '"'))
        $prefix = "M0_ASSET"
      }
      if ($entry.category -eq "island") {
        $probe = Invoke-IslandProbe $source $probeFile
      } else {
        Set-Content -LiteralPath $probeFile -Value $source -Encoding utf8NoBOM
        $probe = Invoke-Probe -Platform client -FilePath $probeFile
      }
      if (-not $probe.ok) { throw "$key $($probe.text)" }
      $row = Read-ProbeFields $probe.text $prefix
      if ($row.ok -ne "true" -or $row.key -cne $key -or $row.directions -ne "4") { throw "$key 回执不匹配 $($probe.text)" }
      if ($isShip) {
        $expected = [int]$entry.sourceBaseline.childCount + 2 * [int]$entry.sourceBaseline.splineRecordCount
        if ($expected -le 0 -or [int]$row.normal -ne $expected -or [int]$row.scaled -ne $expected) {
          throw "$key 两档件数与清单不符，期望 $expected，实际 $($row.normal)/$($row.scaled)"
        }
      }
      $images = @(Get-AssetPreviews $entry)
      $previewsMissing += @($images | Where-Object { -not $_.dimensions_ok }).Count
      $reopenStatus = "pending"
      if ($reopened) {
        if (-not $reopened[$entry.prefabUri]) { throw "$key 重开后缺少预设" }
        $reopenStatus = "matched"
      }
      $report.assets.results += [ordered]@{
        key = $key
        uri = $entry.prefabUri
        batch = $entry.batch
        runtime = $row
        reopen = $reopenStatus
        previews = $images
        gaps = @($entry.appearanceGaps | Where-Object { -not $_.resolved })
      }
      $report.assets.pending = @($report.assets.pending | Where-Object { $_ -ne $key })
      Save-Report
      Write-Host "[M0] $($probe.text)"
    }
  } finally {
    Remove-Item -LiteralPath $probeFile -ErrorAction SilentlyContinue
  }
  $report.assets.missing_previews = $previewsMissing
  $report.assets.evidence_complete = ($null -ne $reopened -and $previewsMissing -eq 0)
  if (-not $reopened) { Write-Warning "重开回执待核对" }
  if ($previewsMissing -gt 0) { Write-Warning "$previewsMissing 张预览图缺失或尺寸不符" }
}
