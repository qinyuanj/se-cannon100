# 每个外观组合在普通与十杀尺寸下各运行一次，单独注入、回收并记录回执。

function Set-M2HullProbeLine([string]$Source, [string]$AnchorLine, [string]$ReplacementLine) {
  $pattern = "(?m)^" + [regex]::Escape($AnchorLine) + "(?=\r?$)"
  $matches = [regex]::Matches($Source, $pattern)
  if ($matches.Count -ne 1) { throw "m2_hull_probe.lua 锚点数量异常 ($($matches.Count)): $AnchorLine" }
  return [regex]::Replace($Source, $pattern, [System.Text.RegularExpressions.MatchEvaluator] { param($m) $ReplacementLine }, 1)
}

function Invoke-Hulls {
  param([int]$CaseIntervalMs = 120)

  foreach ($name in @("Save-Report", "Invoke-Probe", "Read-ProbeFields")) {
    if (-not (Get-Command $name -ErrorAction SilentlyContinue)) { throw "缺少共享函数 $name" }
  }
  $probeDir = (Get-Variable -Name scriptDir -ValueOnly -ErrorAction SilentlyContinue)
  if ([string]::IsNullOrWhiteSpace($probeDir)) { $probeDir = $PSScriptRoot }
  $probePath = Join-Path $probeDir "m2_hull_probe.lua"
  if (-not (Test-Path -LiteralPath $probePath -PathType Leaf)) { throw "缺少探针文件 $probePath" }

  $expectedCannons = @(3, 4, 8, 10, 10, 12, 18)
  $expectedTorpedoes = @(1, 1, 1, 1, 2, 2, 2)
  $skins = [ordered]@{ skin_01 = "前进梅丽号"; skin_07 = "飞翔的荷兰人号"; skin_10 = "努力号" }
  $variants = @("base") + @($skins.Keys)
  $combinationCount = $expectedCannons.Count * $variants.Count
  $stateCount = $combinationCount * 2
  $caseSpecs = @()
  foreach ($scaled in @($false, $true)) {
    $tiers = if ($scaled) { @(7..1) } else { @(1..7) }
    foreach ($tier in $tiers) {
      foreach ($variant in $variants) {
        $skinKey = if ($variant -eq "base") { "" } else { $variant }
        $modelKey = if ($variant -eq "base") { "ship_lv$tier" } else { $variant }
        $fromKey = if ($variant -eq "base") {
          if ($tier -lt 7) { "ship_lv$($tier + 1)" } else { "ship_lv6" }
        } elseif ($variant -eq "skin_01") {
          "ship_lv$tier"
        } else {
          "skin_01"
        }
        $sizeLabel = if ($scaled) { "tenkill" } else { "normal" }
        $caseSpecs += [ordered]@{
          id = "t${tier}_${variant}_${sizeLabel}"
          tier = $tier
          scaled = [bool]$scaled
          skinKey = $skinKey
          skinLabel = $variant
          modelKey = $modelKey
          fromKey = $fromKey
          direction = if ($scaled) { "down" } else { "up" }
          tierSource = if ($scaled) { "death_penalty" } else { "card_choose" }
          presetUri = $null
          expectedCannon = $expectedCannons[$tier - 1]
          expectedTorpedo = $expectedTorpedoes[$tier - 1]
        }
      }
    }
  }
  if ($combinationCount -ne 28 -or $caseSpecs.Count -ne $stateCount) { throw "需覆盖 28 组外观的两种尺寸" }

  $report.hulls = [ordered]@{
    passed = $false
    combinations = $combinationCount
    expected = $stateCount
    completed = 0
    passedCount = 0
    results = @()
    pending = @($caseSpecs | ForEach-Object { $_.id })
    skins = $skins
    caliber = [ordered]@{
      matrix = "七阶各测基础舰和三款整船皮肤，每组测普通与十杀尺寸"
      progression = "普通组经 grant_xp 与 choose 推导舰体阶数。十杀组由七阶经 apply_death_penalty 逐次降阶"
      model = "基础舰按阶切换预设，三款皮肤各自跨阶共用一套预设。每例从另一款预设切换"
      lifecycle = "快照切换预设并重复一次，心跳跟随船体，最后用同外观换船、阵亡快照或实体销毁解除绑定"
      mount = "核对四向枢轴跟随、甲板和炮口标定、临时对象回收。弹道采用对应阶基础舰炮口"
      shots = "客户端核对单舷炮数、单轮雷数、在途序号与弹道采样。服务端实弹另见 -Duel"
      tenKill = "十杀尺寸按 ∛1.5 构造，连杀触发与服务端碰撞另验"
    }
  }
  Save-Report

  $probeFile = $null
  try {
    $manifestJson = & lua -e 'local m = require("common.assets.migrated_manifest"); local t = {}; for i = 1, 7 do t[#t + 1] = m.get_entry("ship_lv" .. i) end; for _, k in ipairs({"skin_01", "skin_07", "skin_10"}) do t[#t + 1] = m.get_entry(k) end; print(require("dkjson").encode(t))'
    if ($LASTEXITCODE -ne 0) { throw "读取本地舰船资产清单失败" }
    $entries = @($manifestJson | ConvertFrom-Json)
    if ($entries.Count -ne 10) { throw "清单应返回 7 艘基础舰和 3 款皮肤，实际 $($entries.Count)" }
    $byKey = @{}
    foreach ($entry in $entries) { $byKey[$entry.key] = $entry }
    $readyStatuses = @("migrated", "migrated_with_gaps", "fallback_rebuilt")
    foreach ($spec in $caseSpecs) {
      $manifestEntry = $byKey[$spec.modelKey]
      if (-not $manifestEntry -or $readyStatuses -notcontains $manifestEntry.status -or
          [string]::IsNullOrWhiteSpace([string]$manifestEntry.prefabUri)) {
        throw "外观资产未就绪，无法做预设交叉验证: $($spec.modelKey) status=$($manifestEntry.status)"
      }
      $spec.presetUri = [string]$manifestEntry.prefabUri
    }
    foreach ($skin in $skins.Keys) {
      if ($byKey[$skin].sourceName -cne $skins[$skin] -or $byKey[$skin].skinNumber -cne $skin.Substring(5)) {
        throw "$skin 业务键核对失败，实测 $($byKey[$skin].sourceName)"
      }
    }
    if (@($entries | ForEach-Object { $_.prefabUri } | Sort-Object -Unique).Count -ne $entries.Count) {
      throw "7 艘基础舰与 3 款皮肤的预设 URI 应互不相同"
    }

    $template = Get-Content -LiteralPath $probePath -Raw -Encoding UTF8
    # 现行 ship_presentation 按快照连杀重算体积，M2 模板只在创建时传入倍率。
    $snapshot = '  ownSnapshot.combat = { hp = ship.maxHp, hullTier = ship.hullTier, skin = ship.skinKey }'
    $streak = '  ownSnapshot.combat.streak = tenKillScaled and require("common.domain.bounty_rules").GODLIKE_STREAK or 0'
    $template = Set-M2HullProbeLine $template $snapshot ($snapshot + "`n" + $streak)
    $probeFile = [IO.Path]::GetTempFileName()
    for ($caseIndex = 0; $caseIndex -lt $caseSpecs.Count; $caseIndex++) {
      $spec = $caseSpecs[$caseIndex]
      $source = $template
      $scaledText = $spec.scaled.ToString().ToLowerInvariant()
      foreach ($pair in @(
        @("local targetTier = 1", "local targetTier = $($spec.tier)"),
        @('local skinKey = ""', "local skinKey = `"$($spec.skinKey)`""),
        @("local tenKillScaled = false", "local tenKillScaled = $scaledText"),
        @('local direction = "up"', "local direction = `"$($spec.direction)`""),
        @('local fromKey = "ship_lv2"', "local fromKey = `"$($spec.fromKey)`""),
        @('local expectedPresetUri = ""', "local expectedPresetUri = `"$($spec.presetUri)`""),
        @("local expectedCannon = 3", "local expectedCannon = $($spec.expectedCannon)"),
        @("local expectedTorpedo = 1", "local expectedTorpedo = $($spec.expectedTorpedo)"),
        @('local runTag = "offline"', "local runTag = `"$($spec.id)`"")
      )) {
        $source = Set-M2HullProbeLine $source $pair[0] $pair[1]
      }

      Set-Content -LiteralPath $probeFile -Value $source -Encoding utf8NoBOM
      $watch = [System.Diagnostics.Stopwatch]::StartNew()
      try {
        $probe = Invoke-Probe -Platform client -FilePath $probeFile
        $watch.Stop()
        if (-not $probe.ok) { throw "探针传输失败: $($probe.text)" }
        $row = Read-ProbeFields $probe.text "M2_HULL"
        if ($row.ok -ne "true") { throw $probe.text }
        $problems = @()
        if ($row.case -cne $spec.id -or [int]$row.tier -ne $spec.tier -or
            $row.skin -cne $spec.skinLabel -or $row.scaled -ne $scaledText) {
          $problems += "矩阵标识不符"
        }
        if ($row.direction -cne $spec.direction -or $row.tierSource -cne $spec.tierSource) {
          $problems += "升降阶来源不符 ($($row.direction)/$($row.tierSource))"
        }
        if ($row.key -cne $spec.modelKey -or $row.resolvedKey -cne $spec.modelKey -or
            $row.presetUri -cne $spec.presetUri -or $row.fromKey -cne $spec.fromKey) {
          $problems += "预设切换或 URI 不符 (key=$($row.key) uri=$($row.presetUri))"
        }
        if ([int]$row.cannon -ne $spec.expectedCannon -or [int]$row.torpedo -ne $spec.expectedTorpedo) {
          $problems += "炮雷发数不符 ($($row.cannon)/$($row.torpedo))"
        }
        $expectedDetach = if ($spec.skinKey -eq "skin_10") { "destroy" } elseif ($spec.scaled) { "death" } else { "voyage" }
        if ($row.detach -cne $expectedDetach) { $problems += "解绑路径不符 ($($row.detach))" }
        if ([int]$row.follows -ne 4 -or [double]$row.pivotErr -ge 0.001 -or
            [int]$row.residual -ne 0 -or $row.cleanup -cne "ok") {
          $problems += "跟随或回收不符 (follows=$($row.follows) err=$($row.pivotErr) residual=$($row.residual) cleanup=$($row.cleanup))"
        }
        if ($problems.Count -gt 0) { throw ($problems -join "；") + " | " + $probe.text }

        $k = if ($spec.scaled) { [Math]::Pow(1.5, 1.0 / 3.0) } else { 1.0 }
        $report.hulls.results += [ordered]@{
          id = $spec.id
          ok = $true
          tier = $spec.tier
          skinKey = $spec.skinKey
          scaled = $spec.scaled
          direction = $spec.direction
          tierSource = $row.tierSource
          growthLevel = [int]$row.level
          growthSkills = [int]$row.skills
          tierTrace = $row.trace
          penalties = [int]$row.penalties
          modelKey = $row.key
          resolvedKey = $row.resolvedKey
          fromKey = $row.fromKey
          presetUri = $row.presetUri
          planScale = [double]$row.scale
          linearScaleFactor = $k
          cannonCount = [int]$row.cannon
          torpedoCount = [int]$row.torpedo
          pivotMaxError = [double]$row.pivotErr
          detach = $row.detach
          elapsedMs = [int][Math]::Round($watch.Elapsed.TotalMilliseconds)
          residual = [int]$row.residual
          cleanup = $row.cleanup
          receipt = $probe.text
        }
        $report.hulls.passedCount += 1
        $report.hulls.completed = @($report.hulls.results).Count
        $report.hulls.pending = @($report.hulls.pending | Where-Object { $_ -ne $spec.id })
        Save-Report
        $lastRow = $report.hulls.results[-1]
        Write-Host ("[M2] hull {0}/$stateCount {1} ok={2} cannon={3} torpedo={4} elapsedMs={5}" -f `
          $report.hulls.completed, $spec.id, $row.ok, $row.cannon, $row.torpedo, $lastRow.elapsedMs)
      } catch {
        $watch.Stop()
        $report.hulls.results += [ordered]@{
          id = $spec.id
          ok = $false
          error = [string]$_
          elapsedMs = [int][Math]::Round($watch.Elapsed.TotalMilliseconds)
        }
        $report.hulls.completed = @($report.hulls.results).Count
        $report.hulls.passed = $false
        Save-Report
        throw "$($spec.id) 失败: $_"
      }
      if ($caseIntervalMs -gt 0 -and $caseIndex -lt $caseSpecs.Count - 1) {
        Start-Sleep -Milliseconds $CaseIntervalMs
      }
    }

    foreach ($scaled in @($false, $true)) {
      $baseRows = @($report.hulls.results | Where-Object { $_.skinKey -eq "" -and $_.scaled -eq $scaled })
      if ($baseRows.Count -ne 7 -or @($baseRows.presetUri | Sort-Object -Unique).Count -ne 7) {
        throw "基础舰同尺寸 7 阶预设交叉核对失败 scaled=$scaled"
      }
      foreach ($skin in $skins.Keys) {
        $skinRows = @($report.hulls.results | Where-Object { $_.skinKey -ceq $skin -and $_.scaled -eq $scaled })
        if ($skinRows.Count -ne 7 -or @($skinRows.presetUri | Sort-Object -Unique).Count -ne 1) {
          throw "皮肤跨 7 阶应复用同一预设 URI: $skin scaled=$scaled"
        }
        foreach ($tier in 1..7) {
          $row = $skinRows | Where-Object { $_.tier -eq $tier } | Select-Object -First 1
          if (-not $row -or $row.cannonCount -ne $expectedCannons[$tier - 1] -or
              $row.torpedoCount -ne $expectedTorpedoes[$tier - 1]) {
            throw "皮肤同阶炮雷数交叉核对失败: $skin tier=$tier scaled=$scaled"
          }
        }
      }
    }

    if (@($report.hulls.pending).Count -ne 0 -or $report.hulls.passedCount -ne $stateCount) {
      throw "$stateCount 例未全部完成"
    }
    $report.hulls.crossChecks = [ordered]@{
      baseModelChangesWithTier = $true
      skinModelFixedAcrossTiers = $true
      skinCountsFollowTier = $true
      allCleanedUp = $true
    }
    $report.hulls.passed = $true
    Save-Report
  } catch {
    $report.hulls.passed = $false
    Save-Report
    throw
  } finally {
    if ($probeFile) { Remove-Item -LiteralPath $probeFile -ErrorAction SilentlyContinue }
  }
}
