local migrated_manifest = require("common.assets.migrated_manifest")

local pilotNames = {
  ship_lv1 = "战舰Lv1",
  island_2 = "海岛2",
  projectile_normal = "普通弹",
  projectile_rocket = "火箭弹",
  projectile_torpedo = "鱼雷",
}

describe("common.assets.migrated_manifest", function()
  it("预留全部 17 艘战舰、3 种弹体与 3 套岛礁模板且未迁入项显式留空", function()
    local all = migrated_manifest.list_entries()
    local ships = migrated_manifest.list_entries("ship")
    local projectiles = migrated_manifest.list_entries("projectile")
    local islands = migrated_manifest.list_entries("island")

    assert.are.equal(23, #all)
    assert.are.equal(17, #ships)
    assert.are.equal(3, #projectiles)
    assert.are.equal(3, #islands)

    -- 核对十杀体积线性缩放具名常量：∛1.5 ≈ 1.144714
    assert.is_true(math.abs(migrated_manifest.TEN_KILL_LINEAR_SCALE ^ 3 - 1.5) < 1e-9)

    local hostModels = require("data.ModelPrefab")
    local seenKeys = {}
    local seenUris = {}
    local pilotCount = 0
    local totalShipChildren = 0
    local totalUnmatched = 0
    for _, entry in ipairs(all) do
      assert.is_nil(seenKeys[entry.key], "重复业务键: " .. tostring(entry.key))
      seenKeys[entry.key] = true
      local name = pilotNames[entry.key]
      if name then
        pilotCount = pilotCount + 1
        assert.are.equal("pilot", entry.batch)
        assert.are.equal("fallback_rebuilt", entry.status)
        assert.matches("^map://preset/[%w_]+$", hostModels[name], name)
        assert.are.equal(hostModels[name], entry.prefabUri, name)
        assert.is_nil(seenUris[entry.prefabUri], name)
        seenUris[entry.prefabUri] = true
        assert.is_nil(entry.prefabId)
        assert.is_true(entry.collisionCleaned)
        assert.are.equal(1, entry.calibration.uniformScale)
        assert.are.equal(0, entry.calibration.forwardYawDeg)
        assert.are.same({ x = 0, y = 0, z = 0 }, entry.calibration.localOffset)
      else
        assert.are.equal("pending", entry.status)
        assert.is_nil(entry.prefabId)
        assert.is_nil(entry.prefabUri)
        assert.is_false(entry.collisionCleaned)
      end
      assert.are.same({}, entry.appearanceGaps)
      if entry.category == "ship" then
        totalShipChildren = totalShipChildren + entry.sourceBaseline.childCount
        totalUnmatched = totalUnmatched + entry.sourceBaseline.unmatchedMeshRecordCount
      end
    end

    assert.are.equal(5, pilotCount)
    assert.are.equal(5048, totalShipChildren)
    assert.are.equal(23, totalUnmatched)

    -- 抽样核对关键业务键、原图名称、批次与未匹配基线
    local lv1 = migrated_manifest.get_entry("ship_lv1")
    assert.is_table(lv1)
    assert.are.equal("战舰Lv1", lv1.sourceName)
    assert.are.equal("pilot", lv1.batch)
    assert.are.equal(62, lv1.sourceBaseline.childCount)

    local dutchman = migrated_manifest.get_entry("skin_07")
    assert.is_table(dutchman)
    assert.are.equal("飞翔的荷兰人号", dutchman.sourceName)
    assert.are.equal("batch1_rest", dutchman.batch)
    assert.are.equal(437, dutchman.sourceBaseline.childCount)
    assert.are.equal(10, dutchman.sourceBaseline.unmatchedMeshRecordCount)

    local moby = migrated_manifest.get_entry("skin_04")
    assert.are.equal("莫比迪克号", moby.sourceName)
    assert.are.equal("batch3", moby.batch)
    assert.are.equal(9, moby.sourceBaseline.unmatchedMeshRecordCount)

    local silentMary = migrated_manifest.get_entry("skin_09")
    assert.are.equal("沉默玛丽号", silentMary.sourceName)
    assert.are.equal(4, silentMary.sourceBaseline.unmatchedMeshRecordCount)

    local island2 = migrated_manifest.get_entry("island_2")
    assert.are.equal("island", island2.category)
    assert.are.equal("pilot", island2.batch)
    assert.are.equal(0, island2.calibration.groundOffsetY)

    local torpedo = migrated_manifest.get_entry("projectile_torpedo")
    assert.are.equal("projectile", torpedo.category)
    assert.are.equal("鱼雷", torpedo.sourceName)
    assert.are.equal("pilot", torpedo.batch)

    assert.is_nil(migrated_manifest.get_entry("non_existent_key"))
  end)

  it("get_entry 与 list_entries 返回独立深拷贝，修改返回值不污染内部真源", function()
    local lv1 = migrated_manifest.get_entry("ship_lv1")
    lv1.status = "migrated"
    lv1.prefabUri = "map://preset/fake"
    lv1.calibration.localOffset.y = 999
    lv1.calibration.deckOffset.z = -50
    lv1.appearanceGaps[1] = { partName = "mutated" }
    lv1.sourceBaseline.childCount = 1

    local fresh = migrated_manifest.get_entry("ship_lv1")
    assert.are.equal("fallback_rebuilt", fresh.status)
    assert.are.equal(require("data.ModelPrefab")["战舰Lv1"], fresh.prefabUri)
    assert.are.equal(0, fresh.calibration.localOffset.y)
    assert.are.equal(-1.57, fresh.calibration.deckOffset.z)
    assert.are.same({}, fresh.appearanceGaps)
    assert.are.equal(62, fresh.sourceBaseline.childCount)

    local listed = migrated_manifest.list_entries("island")
    listed[1].calibration.groundOffsetY = 123
    local freshIsland = migrated_manifest.get_entry("island_2")
    assert.are.equal(0, freshIsland.calibration.groundOffsetY)
  end)

  it("resolve_ship_appearance 对未迁入项安全回退，对已迁入项返回预设与标定且支持皮肤回退同阶基础舰与十杀缩放", function()
    local pendingRes = migrated_manifest.resolve_ship_appearance("ship_lv2")
    assert.are.equal("fallback_simplified", pendingRes.mode)
    assert.are.equal("ship_lv2", pendingRes.key)
    assert.are.equal("not_migrated", pendingRes.reason)
    assert.is_nil(pendingRes.presetUri)

    -- 2) 非法键或非船体键安全回退
    local unknownRes = migrated_manifest.resolve_ship_appearance("island_2")
    assert.are.equal("fallback_simplified", unknownRes.mode)
    assert.are.equal("unknown_ship_key", unknownRes.reason)

    -- 3) 已迁入基础舰返回 preset 模式并携带标定深拷贝
    local custom = migrated_manifest.get_manifest()
    local lv1Entry, lv3Entry
    for _, entry in ipairs(custom.entries) do
      if entry.key == "ship_lv1" then
        lv1Entry = entry
      elseif entry.key == "ship_lv3" then
        lv3Entry = entry
      end
    end
    lv1Entry.status = "migrated"
    lv1Entry.prefabId = 1001
    lv1Entry.prefabUri = "map://preset/ship_lv1"
    lv1Entry.collisionCleaned = true
    lv1Entry.calibration = {
      waterlineOffsetY = -0.35,
      localOffset = { x = 0, y = 0.5, z = 0.2 },
      forwardYawDeg = -90,
      uniformScale = 0.25,
      deckOffset = { x = 1.0, y = 0.7, z = 0 },
      muzzleOffset = { x = 0.8, y = 0.4, z = 1.2 },
    }
    lv3Entry.status = "migrated"
    lv3Entry.prefabId = 1003
    lv3Entry.prefabUri = "map://preset/ship_lv3"
    lv3Entry.collisionCleaned = true

    local migratedRes = migrated_manifest.resolve_ship_appearance("ship_lv1", { manifest = custom })
    assert.are.equal("preset", migratedRes.mode)
    assert.are.equal("ship_lv1", migratedRes.key)
    assert.are.equal("map://preset/ship_lv1", migratedRes.presetUri)
    assert.are.equal(1001, migratedRes.prefabId)
    assert.are.equal(-0.35, migratedRes.calibration.waterlineOffsetY)
    assert.are.equal(-90, migratedRes.calibration.forwardYawDeg)
    assert.are.equal(0.25, migratedRes.calibration.uniformScale)
    assert.are.same({ x = 1.0, y = 0.7, z = 0 }, migratedRes.calibration.deckOffset)
    assert.are.same({ x = 0.8, y = 0.4, z = 1.2 }, migratedRes.calibration.muzzleOffset)
    assert.are.equal(1, migratedRes.scaleMultiplier)

    -- 4) 皮肤未迁入时优先回退同阶已迁入基础舰，同阶未迁入再回退简化船体
    local skinFallbackToBase = migrated_manifest.resolve_ship_appearance("skin_07", {
      manifest = custom,
      fallbackShipKey = "ship_lv3",
    })
    assert.are.equal("preset", skinFallbackToBase.mode)
    assert.are.equal("ship_lv3", skinFallbackToBase.key)
    assert.are.equal("skin_07", skinFallbackToBase.fallbackFrom)
    assert.are.equal("skin_not_migrated", skinFallbackToBase.fallbackReason)
    assert.are.equal("map://preset/ship_lv3", skinFallbackToBase.presetUri)

    local skinFallbackToSimplified = migrated_manifest.resolve_ship_appearance("skin_07", {
      manifest = custom,
      fallbackShipKey = "ship_lv2",
    })
    assert.are.equal("fallback_simplified", skinFallbackToSimplified.mode)
    assert.are.equal("skin_07", skinFallbackToSimplified.key)
    assert.are.equal("not_migrated", skinFallbackToSimplified.reason)

    -- 5) 十杀体积缩放同乘 ∛1.5
    local scaledRes = migrated_manifest.resolve_ship_appearance("ship_lv1", {
      manifest = custom,
      tenKillScaled = true,
    })
    local k = migrated_manifest.TEN_KILL_LINEAR_SCALE
    assert.is_true(scaledRes.tenKillScaled)
    assert.is_true(math.abs(scaledRes.scaleMultiplier - k) < 1e-12)
    assert.is_true(math.abs(scaledRes.calibration.uniformScale - 0.25 * k) < 1e-12)
    assert.is_true(math.abs(scaledRes.calibration.waterlineOffsetY - (-0.35 * k)) < 1e-12)
    assert.is_true(math.abs(scaledRes.calibration.deckOffset.x - (1.0 * k)) < 1e-12)
    assert.is_true(math.abs(scaledRes.calibration.muzzleOffset.z - (1.2 * k)) < 1e-12)
    -- 确认未修改 custom 原值
    assert.are.equal(0.25, lv1Entry.calibration.uniformScale)
  end)

  it("list_appearance_gaps 返回全部登记了外观缺口的资产与独立深拷贝明细", function()
    assert.are.same({}, migrated_manifest.list_appearance_gaps())

    local custom = migrated_manifest.get_manifest()
    for _, entry in ipairs(custom.entries) do
      if entry.key == "skin_07" then
        entry.status = "migrated_with_gaps"
        entry.prefabUri = "map://preset/skin_07"
        entry.appearanceGaps = {
          {
            partName = "幽灵船首雕像",
            meshId = 7000612,
            recordCount = 6,
            severity = "minor",
            note = "官方库缺同号网格，待集中精修",
            resolved = false,
          },
        }
      elseif entry.key == "skin_09" then
        entry.status = "migrated_with_gaps"
        entry.prefabUri = "map://preset/skin_09"
        entry.appearanceGaps = {
          {
            partName = "船尾破损栏杆",
            meshId = 7000609,
            recordCount = 4,
            severity = "major",
            note = "轮廓完整可先入库，远景细件待补",
            resolved = false,
          },
        }
      end
    end

    local gaps = migrated_manifest.list_appearance_gaps(custom)
    assert.are.equal(2, #gaps)
    assert.are.equal("skin_07", gaps[1].key)
    assert.are.equal("飞翔的荷兰人号", gaps[1].sourceName)
    assert.are.equal(1, gaps[1].gapCount)
    assert.are.equal(7000612, gaps[1].gaps[1].meshId)
    assert.are.equal("skin_09", gaps[2].key)
    assert.are.equal("沉默玛丽号", gaps[2].sourceName)

    -- 修改返回值不影响原清单
    gaps[1].gaps[1].partName = "tampered"
    local freshGaps = migrated_manifest.list_appearance_gaps(custom)
    assert.are.equal("幽灵船首雕像", freshGaps[1].gaps[1].partName)
  end)

  it("validate_manifest 校验内置清单通过，并拦截重复键、非法标定、状态与 URI 冲突及非法缺口记录", function()
    local function has_error_code(errors, expectedCode)
      for _, err in ipairs(errors or {}) do
        if err.code == expectedCode then
          return true
        end
      end
      return false
    end

    -- 1) 内置清单零错误
    local okDefault, defaultErrors = migrated_manifest.validate_manifest(migrated_manifest.get_manifest())
    assert.is_true(okDefault)
    assert.are.same({}, defaultErrors)

    -- 2) 非法入参与空清单
    local okNil, nilErrors = migrated_manifest.validate_manifest(nil)
    assert.is_false(okNil)
    assert.is_true(has_error_code(nilErrors, "invalid_manifest"))

    local okEmpty, emptyErrors = migrated_manifest.validate_manifest({ entries = {} })
    assert.is_false(okEmpty)
    assert.is_true(has_error_code(emptyErrors, "empty_manifest"))

    -- 3) 重复业务键
    local dupManifest = migrated_manifest.get_manifest()
    dupManifest.entries[#dupManifest.entries + 1] = migrated_manifest.get_entry("ship_lv1")
    local okDup, dupErrors = migrated_manifest.validate_manifest(dupManifest)
    assert.is_false(okDup)
    assert.is_true(has_error_code(dupErrors, "duplicate_key"))

    -- 4) pending 状态携带 prefabUri / prefabId 必须报错
    local pendingUriManifest = migrated_manifest.get_manifest()
    pendingUriManifest.entries[1].status = "pending"
    pendingUriManifest.entries[1].prefabUri = "map://preset/illegal_pending"
    local okPendingUri, pendingUriErrors = migrated_manifest.validate_manifest(pendingUriManifest)
    assert.is_false(okPendingUri)
    assert.is_true(has_error_code(pendingUriErrors, "pending_must_not_have_prefab"))

    -- 5) migrated 状态缺少 prefabUri 或前缀非法必须报错
    local migratedMissingUri = migrated_manifest.get_manifest()
    migratedMissingUri.entries[1].status = "migrated"
    migratedMissingUri.entries[1].prefabUri = nil
    local okMissingUri, missingUriErrors = migrated_manifest.validate_manifest(migratedMissingUri)
    assert.is_false(okMissingUri)
    assert.is_true(has_error_code(missingUriErrors, "invalid_prefab_uri"))

    migratedMissingUri.entries[1].prefabUri = "http://not-allowed/uri"
    migratedMissingUri.entries[1].prefabId = -5
    local okBadUri, badUriErrors = migrated_manifest.validate_manifest(migratedMissingUri)
    assert.is_false(okBadUri)
    assert.is_true(has_error_code(badUriErrors, "invalid_prefab_uri"))
    assert.is_true(has_error_code(badUriErrors, "invalid_prefab_id"))

    -- 6) 标定边界：零缩放、负缩放、NaN、Inf、越界偏航与非法向量
    local badScales = { 0, -0.5, 0 / 0, math.huge, -math.huge }
    for _, scaleValue in ipairs(badScales) do
      local badScaleManifest = migrated_manifest.get_manifest()
      badScaleManifest.entries[1].calibration.uniformScale = scaleValue
      local okScale, scaleErrors = migrated_manifest.validate_manifest(badScaleManifest)
      assert.is_false(okScale)
      assert.is_true(has_error_code(scaleErrors, "invalid_uniform_scale"))
    end

    local badYaws = { 361, -360.1, 0 / 0, math.huge }
    for _, yawValue in ipairs(badYaws) do
      local badYawManifest = migrated_manifest.get_manifest()
      badYawManifest.entries[1].calibration.forwardYawDeg = yawValue
      local okYaw, yawErrors = migrated_manifest.validate_manifest(badYawManifest)
      assert.is_false(okYaw)
      assert.is_true(has_error_code(yawErrors, "invalid_forward_yaw"))
    end

    local badVecManifest = migrated_manifest.get_manifest()
    badVecManifest.entries[1].calibration.waterlineOffsetY = 0 / 0
    badVecManifest.entries[1].calibration.deckOffset.y = math.huge
    badVecManifest.entries[1].calibration.muzzleOffset.x = "not_a_number"
    local okVec, vecErrors = migrated_manifest.validate_manifest(badVecManifest)
    assert.is_false(okVec)
    assert.is_true(has_error_code(vecErrors, "invalid_waterline_offset"))
    assert.is_true(has_error_code(vecErrors, "invalid_deck_offset"))
    assert.is_true(has_error_code(vecErrors, "invalid_muzzle_offset"))

    -- 岛礁 groundOffsetY 非法
    local badIslandManifest = migrated_manifest.get_manifest()
    for _, entry in ipairs(badIslandManifest.entries) do
      if entry.key == "island_2" then
        entry.calibration.groundOffsetY = -math.huge
      end
    end
    local okIsland, islandErrors = migrated_manifest.validate_manifest(badIslandManifest)
    assert.is_false(okIsland)
    assert.is_true(has_error_code(islandErrors, "invalid_ground_offset"))

    -- 7) migrated_with_gaps 缺少缺口记录或含非法缺口字段时报错；合法缺口记录通过
    local gapsManifest = migrated_manifest.get_manifest()
    local dutchman
    for _, entry in ipairs(gapsManifest.entries) do
      if entry.key == "skin_07" then
        dutchman = entry
      end
    end
    dutchman.status = "migrated_with_gaps"
    dutchman.prefabId = 2007
    dutchman.prefabUri = "custom://preset/skin_07"
    local okNoGaps, noGapsErrors = migrated_manifest.validate_manifest(gapsManifest)
    assert.is_false(okNoGaps)
    assert.is_true(has_error_code(noGapsErrors, "migrated_with_gaps_missing_records"))

    dutchman.appearanceGaps = {
      {
        partName = "",
        meshId = -1,
        recordCount = 0,
        severity = "unknown",
        note = "",
        resolved = "yes",
      },
    }
    local okBadGap, badGapErrors = migrated_manifest.validate_manifest(gapsManifest)
    assert.is_false(okBadGap)
    assert.is_true(has_error_code(badGapErrors, "invalid_gap_record"))

    dutchman.appearanceGaps = {
      {
        partName = "幽灵船首雕像",
        meshId = 7000612,
        recordCount = 6,
        severity = "minor",
        note = "轮廓完整先入库，细件后续集中补修",
        resolved = false,
      },
    }
    local okGoodGap, goodGapErrors = migrated_manifest.validate_manifest(gapsManifest)
    assert.is_true(okGoodGap)
    assert.are.same({}, goodGapErrors)
  end)
end)
