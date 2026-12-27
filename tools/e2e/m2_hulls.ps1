# M2 七阶 × (基础 + 前进梅丽号 skin_01 + 努力号 skin_10) × (普通 + 十杀) = 42 例外观交叉验证。
# 由 m0_smoke.ps1 dot-source 后调用 Invoke-Hulls；共享 $scriptDir、$report、Save-Report、Invoke-Probe、Read-ProbeFields。
# 每例单独 sync_eval 注入并回收临时对象，不依赖或重复执行 -Assets 的全量子件巡检。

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
  $variants = @("base", "skin_01", "skin_10")
  $caseSpecs = @()
  foreach ($scaled in @($false, $true)) {
    $tiers = if ($scaled) { @(7..1) } else { @(1..7) }
    foreach ($tier in $tiers) {
      foreach ($variant in $variants) {
        $skinKey = if ($variant -eq "base") { "" } else { $variant }
        $skinLabel = if ($variant -eq "base") { "base" } else { $variant }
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
          skinLabel = $skinLabel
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
  if ($caseSpecs.Count -ne 42) { throw "用例矩阵应为 42，实际 $($caseSpecs.Count)" }

  $report.hulls = [ordered]@{
    passed = $false
    expected = 42
    completed = 0
    passedCount = 0
    results = @()
    pending = @($caseSpecs | ForEach-Object { $_.id })
    keys = [ordered]@{
      merry = "skin_01"
      merrySourceName = "前进梅丽号"
      endeavor = "skin_10"
      endeavorSourceName = "努力号"
    }
    caliber = [ordered]@{
      matrix = "7 阶 × 3 外观（基础舰、skin_01、skin_10）× 2 尺寸（普通、十杀）= 42 例；其中皮肤组合 28 组、基础对照 14 组"
      progression = "普通 21 例经正式 grant_xp + choose 必出舰体技能卡升阶；十杀 21 例由正式 7 阶选卡状态经 apply_death_penalty 降阶；均以 ship_stats.resolve 与 growth.hull_tier 推导并核对 hullTier，不直接给 ship 赋 hullTier"
      model = "基础外观核对按推导阶切换 ship_lv1..7 预设；皮肤外观核对跨 7 阶固定挂接同一款整船预设（skin_01 或 skin_10），同例内先从另一预设切换且预设 URI 不同，不将回退简化模型计为通过"
      mount = "挂点跟随核对预设根挂于临时船体、四组平移+四向偏航下 root 局部枢轴对齐 localPivot，以及十杀缩放后的 adapter.deckOffset/muzzleOffset；皮肤弹道发射点按战斗规则使用对应阶基础舰 muzzleOffset，不使用皮肤美术 muzzleOffset"
      shots = "炮数指单舷单轮齐射弹数（3/4/8/10/10/12/18，非左右双舷合计、非模型炮管件数），雷数指单轮鱼雷齐射枚数（1/1/1/1/2/2/2）；核对 weapons.snapshot、ballistics.project 的 count、salvo.inFlight 与逐序采样落点不重叠，未向服务端实发弹体、未验伤害或命中"
      tenKill = "十杀口径为外观标定与弹道 pose.scale 同乘 TEN_KILL_LINEAR_SCALE（∛1.5≈1.144714），由参数化状态构造，未通过连杀榜累计触发；碰撞体放大由服务端规则负责，本脚本不测碰撞体"
      childScan = "按任务边界不做全量子件网格、染色、镜像与缩放逐件扫描（由 m0_smoke.ps1 -Assets 覆盖），仅做根挂接、切换、四向枢轴跟随与父子/场景零残留断言"
    }
  }
  Save-Report

  $probeFile = $null
  try {
    $manifestJson = & lua -e 'local m = require("common.assets.migrated_manifest"); local t = {}; for i = 1, 7 do t[#t + 1] = m.get_entry("ship_lv" .. i) end; for _, k in ipairs({"skin_01", "skin_10"}) do t[#t + 1] = m.get_entry(k) end; print(require("dkjson").encode(t))'
    if ($LASTEXITCODE -ne 0) { throw "读取本地舰船资产清单失败" }
    $entries = @($manifestJson | ConvertFrom-Json)
    if ($entries.Count -ne 9) { throw "清单应返回 7 艘基础舰和 2 款皮肤，实际 $($entries.Count)" }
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
    if ($byKey["skin_01"].sourceName -cne "前进梅丽号" -or $byKey["skin_01"].skinNumber -ne "01") {
      throw "skin_01 业务键核对失败: $($byKey['skin_01'].sourceName)"
    }
    if ($byKey["skin_10"].sourceName -cne "努力号" -or $byKey["skin_10"].skinNumber -ne "10") {
      throw "skin_10 业务键核对失败: $($byKey['skin_10'].sourceName)"
    }
    if (@($entries | ForEach-Object { $_.prefabUri } | Sort-Object -Unique).Count -ne 9) {
      throw "7 艘基础舰与 2 款皮肤的预设 URI 应互不相同"
    }

    $template = Get-Content -LiteralPath $probePath -Raw -Encoding UTF8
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
        $problems = @()
        if ($row.ok -ne "true") { $problems += "ok=$($row.ok) err=$($row.err) detail=$($row.detail)" }
        if ([int]$row.tier -ne $spec.tier -or $row.skin -cne $spec.skinLabel -or $row.scaled -ne $scaledText) {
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
        if ([int]$row.follows -ne 4 -or [double]$row.pivotErr -ge 0.001 -or
            [int]$row.residual -ne 0 -or $row.cleanup -cne "ok") {
          $problems += "跟随或回收不符 (follows=$($row.follows) err=$($row.pivotErr) residual=$($row.residual) cleanup=$($row.cleanup))"
        }
        if ($problems.Count -gt 0) { throw ($problems -join "；") + " | " + $probe.text }

        $k = if ($spec.scaled) { [Math]::Pow(1.5, 1.0 / 3.0) } else { 1.0 }
        $modelScope = if ($spec.skinKey -eq "") {
          "基础舰模型随推导阶切换为 $($spec.modelKey)，并核对与其他阶预设 URI 不同"
        } else {
          "本阶外观键为 $($spec.skinKey)，实际挂接整船皮肤预设 $($spec.modelKey)（跨阶共用同一模型，不随阶换皮模型）"
        }
        $progressionScope = if ($spec.direction -eq "up") {
          "正式 grant_xp 达最低等级 + choose 选必出舰体技能卡升阶，trace=$($row.trace)，level=$($row.level)"
        } else {
          "正式 7 阶选卡样本经 apply_death_penalty 降阶至目标阶（penalties=$($row.penalties)），trace=$($row.trace)，level=$($row.level)"
        }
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
          modelKey = $row.key
          resolvedKey = $row.resolvedKey
          fromKey = $row.fromKey
          presetUri = $row.presetUri
          planScale = [double]$row.scale
          linearScaleFactor = $k
          cannonCount = [int]$row.cannon
          torpedoCount = [int]$row.torpedo
          pivotMaxError = [double]$row.pivotErr
          elapsedMs = [int][Math]::Round($watch.Elapsed.TotalMilliseconds)
          residual = [int]$row.residual
          cleanup = $row.cleanup
          receipt = $probe.text
          scope = [ordered]@{
            progression = $progressionScope
            model = $modelScope
            mount = "视觉挂点核对 localPivot 四向跟随及 ×$($k.ToString('F6')) 的 deckOffset/muzzleOffset；弹道炮口核对基础舰 ship_lv$($spec.tier) 的 muzzleOffset ×$($k.ToString('F6'))（与皮肤美术炮口分开）"
            shots = "单舷单轮火炮 $([int]$row.cannon) 发、单轮鱼雷 $([int]$row.torpedo) 枚；核对 snapshot、project.count、inFlight 与弹序采样位置，不数模型炮管、不算双舷总和、不实发弹体"
            tenKill = if ($spec.scaled) { "十杀参数态：外观标定和弹道 scale 同乘 ∛1.5，未走连杀榜" } else { "普通尺寸态：缩放系数 1，未走连杀榜" }
            omitted = "未逐件扫描子件（-Assets 覆盖），未测碰撞边界、伤害结算与真实连杀触发"
          }
        }
        $report.hulls.passedCount += 1
        $report.hulls.completed = @($report.hulls.results).Count
        $report.hulls.pending = @($report.hulls.pending | Where-Object { $_ -ne $spec.id })
        Save-Report
        $lastRow = $report.hulls.results[-1]
        Write-Host ("[M2] hull {0}/42 {1} ok={2} cannon={3} torpedo={4} elapsedMs={5}" -f `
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
      foreach ($skin in @("skin_01", "skin_10")) {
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

    if (@($report.hulls.pending).Count -ne 0 -or $report.hulls.passedCount -ne 42) {
      throw "42 例未全部完成"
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
