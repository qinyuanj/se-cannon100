local migrated_manifest = require("common.assets.migrated_manifest")

local make_pending = require("tests.support.pending_ship")

describe("common.assets.migrated_manifest", function()
  it("逐项核对三类资产、宿主预设、缩放基准和迁入状态", function()
    local all = migrated_manifest.list_entries()
    local ships = migrated_manifest.list_entries("ship")
    local projectiles = migrated_manifest.list_entries("projectile")
    local islands = migrated_manifest.list_entries("island")

    assert.are.equal(23, #all)
    assert.are.equal(17, #ships)
    assert.are.equal(3, #projectiles)
    assert.are.equal(3, #islands)

    assert.is_true(math.abs(migrated_manifest.TEN_KILL_LINEAR_SCALE ^ 3 - 1.5) < 1e-9)

    local hostModels = require("data.ModelPrefab")
    local seenKeys = {}
    local seenUris = {}
    local totalShipChildren = 0
    local totalUnmatched = 0
    local totalSpline = 0
    local gapEntryCount = 0
    for _, entry in ipairs(all) do
      assert.is_nil(seenKeys[entry.key], "重复业务键: " .. tostring(entry.key))
      seenKeys[entry.key] = true
      local name = entry.key == "island_2" and "海岛2" or entry.sourceName
      local uri = hostModels[name]
      assert.matches("^map://preset/[%w_]+$", uri, name)
      assert.are.equal(uri, entry.prefabUri, name)
      assert.is_nil(seenUris[uri], name)
      seenUris[uri] = name
      assert.is_nil(entry.prefabId)
      assert.is_true(entry.collisionCleaned)
      assert.are.equal(1, entry.calibration.uniformScale)
      assert.are.equal(0, entry.calibration.forwardYawDeg)
      assert.are.same({ x = 0, y = 0, z = 0 }, entry.calibration.localOffset)
      if entry.category == "ship" and entry.sourceBaseline.splineRecordCount > 0 then
        gapEntryCount = gapEntryCount + 1
        assert.are.equal("migrated_with_gaps", entry.status)
        local unresolved = 0
        for _, gap in ipairs(entry.appearanceGaps) do
          if not gap.resolved then
            unresolved = unresolved + 1
            assert.are.equal(entry.sourceBaseline.splineRecordCount, gap.recordCount)
          end
        end
        assert.are.equal(1, unresolved, name)
      else
        assert.are.equal("fallback_rebuilt", entry.status)
        assert.are.same({}, entry.appearanceGaps)
      end
      if entry.category == "ship" then
        totalShipChildren = totalShipChildren + entry.sourceBaseline.childCount
        totalUnmatched = totalUnmatched + entry.sourceBaseline.unmatchedMeshRecordCount
        totalSpline = totalSpline + entry.sourceBaseline.splineRecordCount
      end
    end

    for name, uri in pairs(hostModels) do
      assert.are.equal(name, seenUris[uri], "宿主模型映射未登记或重名 " .. name)
    end
    assert.are.equal(5048, totalShipChildren)
    assert.are.equal(23, totalUnmatched)
    assert.are.equal(638, totalSpline)
    assert.are.equal(8, gapEntryCount)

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
    assert.are.equal(102, dutchman.sourceBaseline.splineRecordCount)
    assert.are.same({ 7000611, 7000612, 6000025 }, dutchman.sourceBaseline.unmatchedMeshIds)

    local moby = migrated_manifest.get_entry("skin_04")
    assert.are.equal("莫比迪克号", moby.sourceName)
    assert.are.equal("batch3", moby.batch)
    assert.are.equal(9, moby.sourceBaseline.unmatchedMeshRecordCount)
    assert.are.equal(110, moby.sourceBaseline.splineRecordCount)
    assert.are.same({ 7000611 }, moby.sourceBaseline.unmatchedMeshIds)

    local silentMary = migrated_manifest.get_entry("skin_09")
    assert.are.equal("沉默玛丽号", silentMary.sourceName)
    assert.are.equal(4, silentMary.sourceBaseline.unmatchedMeshRecordCount)
    assert.are.equal(17, silentMary.sourceBaseline.splineRecordCount)
    assert.are.same({ 7000609 }, silentMary.sourceBaseline.unmatchedMeshIds)

    local island2 = migrated_manifest.get_entry("island_2")
    assert.are.equal("island", island2.category)
    assert.are.equal("pilot", island2.batch)
    assert.are.equal(0, island2.calibration.groundOffsetY)
    assert.are.equal(0.5909, migrated_manifest.get_entry("island_460").calibration.groundOffsetY)
    assert.are.equal(3.9409, migrated_manifest.get_entry("island_431").calibration.groundOffsetY)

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
    local pendingManifest = make_pending(migrated_manifest.get_manifest(), "ship_lv2")
    local pendingRes = migrated_manifest.resolve_ship_appearance("ship_lv2", { manifest = pendingManifest })
    assert.are.equal("fallback_simplified", pendingRes.mode)
    assert.are.equal("ship_lv2", pendingRes.key)
    assert.are.equal("not_migrated", pendingRes.reason)
    assert.is_nil(pendingRes.presetUri)
    assert.is_near(1, pendingRes.scaleMultiplier, 1e-12)
    assert.is_near(1.6, pendingRes.calibration.deckOffset.y, 1e-12)

    local unknownRes = migrated_manifest.resolve_ship_appearance("island_2")
    assert.are.equal("fallback_simplified", unknownRes.mode)
    assert.are.equal("unknown_ship_key", unknownRes.reason)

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
    local visual = migrated_manifest.SHIP_VISUAL_SCALE
    assert.are.equal("preset", migratedRes.mode)
    assert.are.equal("ship_lv1", migratedRes.key)
    assert.are.equal("map://preset/ship_lv1", migratedRes.presetUri)
    assert.are.equal(1001, migratedRes.prefabId)
    assert.is_near(-0.35 * visual, migratedRes.calibration.waterlineOffsetY, 1e-12)
    assert.are.equal(-90, migratedRes.calibration.forwardYawDeg)
    assert.is_near(0.25 * visual, migratedRes.calibration.uniformScale, 1e-12)
    assert.is_near(1.0 * visual, migratedRes.calibration.deckOffset.x, 1e-12)
    assert.is_near(0.7 * visual, migratedRes.calibration.deckOffset.y, 1e-12)
    assert.is_near(0, migratedRes.calibration.deckOffset.z, 1e-12)
    assert.is_near(0.8 * visual, migratedRes.calibration.muzzleOffset.x, 1e-12)
    assert.is_near(0.4 * visual, migratedRes.calibration.muzzleOffset.y, 1e-12)
    assert.is_near(1.2 * visual, migratedRes.calibration.muzzleOffset.z, 1e-12)
    assert.is_near(visual, migratedRes.scaleMultiplier, 1e-12)

    make_pending(custom, "skin_07")
    local skinFallbackToBase = migrated_manifest.resolve_ship_appearance("skin_07", {
      manifest = custom,
      fallbackShipKey = "ship_lv3",
    })
    assert.are.equal("preset", skinFallbackToBase.mode)
    assert.are.equal("ship_lv3", skinFallbackToBase.key)
    assert.are.equal("skin_07", skinFallbackToBase.fallbackFrom)
    assert.are.equal("skin_not_migrated", skinFallbackToBase.fallbackReason)
    assert.are.equal("map://preset/ship_lv3", skinFallbackToBase.presetUri)

    make_pending(custom, "ship_lv2")
    local skinFallbackToSimplified = migrated_manifest.resolve_ship_appearance("skin_07", {
      manifest = custom,
      fallbackShipKey = "ship_lv2",
    })
    assert.are.equal("fallback_simplified", skinFallbackToSimplified.mode)
    assert.are.equal("skin_07", skinFallbackToSimplified.key)
    assert.are.equal("not_migrated", skinFallbackToSimplified.reason)
    local pendingK = migrated_manifest.TEN_KILL_LINEAR_SCALE
    local fallbackScaled = migrated_manifest.resolve_ship_appearance("ship_lv2", {
      manifest = pendingManifest,
      tenKillScaled = true,
    })
    assert.is_near(pendingK, fallbackScaled.scaleMultiplier, 1e-12)
    assert.is_near(1.6 * pendingK, fallbackScaled.calibration.deckOffset.y, 1e-12)

    local scaledRes = migrated_manifest.resolve_ship_appearance("ship_lv1", {
      manifest = custom,
      tenKillScaled = true,
    })
    local k = migrated_manifest.TEN_KILL_LINEAR_SCALE
    local scaledFactor = visual * k
    assert.is_true(scaledRes.tenKillScaled)
    assert.is_true(math.abs(scaledRes.scaleMultiplier - scaledFactor) < 1e-12)
    assert.is_true(math.abs(scaledRes.calibration.uniformScale - 0.25 * scaledFactor) < 1e-12)
    assert.is_true(math.abs(scaledRes.calibration.waterlineOffsetY - (-0.35 * scaledFactor)) < 1e-12)
    assert.is_true(math.abs(scaledRes.calibration.deckOffset.x - (1.0 * scaledFactor)) < 1e-12)
    assert.is_true(math.abs(scaledRes.calibration.muzzleOffset.z - (1.2 * scaledFactor)) < 1e-12)
    assert.are.equal(0.25, lv1Entry.calibration.uniformScale)
  end)

  it("纯表现层船体倍率只作用于外观解析，原始标定真源不变且十杀继续叠乘", function()
    local visualScale = migrated_manifest.SHIP_VISUAL_SCALE
    assert.are.equal(1.5, visualScale)
    local raw = migrated_manifest.get_entry("ship_lv1")
    assert.are.equal(1, raw.calibration.uniformScale)
    assert.are.same({ x = 0, y = 0.60, z = -1.57 }, raw.calibration.deckOffset)
    assert.are.same({ x = 1.10, y = 0.32, z = 0 }, raw.calibration.muzzleOffset)

    local normal = migrated_manifest.resolve_ship_appearance("ship_lv1")
    assert.is_near(visualScale, normal.scaleMultiplier, 1e-12)
    assert.is_near(visualScale, normal.calibration.uniformScale, 1e-12)
    assert.is_near(0, normal.calibration.deckOffset.x, 1e-12)
    assert.is_near(raw.calibration.deckOffset.y * visualScale, normal.calibration.deckOffset.y, 1e-12)
    assert.is_near(raw.calibration.deckOffset.z * visualScale, normal.calibration.deckOffset.z, 1e-12)
    assert.is_near(raw.calibration.muzzleOffset.x * visualScale, normal.calibration.muzzleOffset.x, 1e-12)
    assert.is_near(raw.calibration.muzzleOffset.y * visualScale, normal.calibration.muzzleOffset.y, 1e-12)
    assert.is_near(raw.calibration.muzzleOffset.z * visualScale, normal.calibration.muzzleOffset.z, 1e-12)

    local k = migrated_manifest.TEN_KILL_LINEAR_SCALE
    local scaled = migrated_manifest.resolve_ship_appearance("ship_lv1", { tenKillScaled = true })
    assert.is_near(visualScale * k, scaled.scaleMultiplier, 1e-12)
    assert.is_near(visualScale * k, scaled.calibration.uniformScale, 1e-12)
    assert.is_near(raw.calibration.deckOffset.y * visualScale * k, scaled.calibration.deckOffset.y, 1e-12)
    assert.is_near(raw.calibration.muzzleOffset.z * visualScale * k, scaled.calibration.muzzleOffset.z, 1e-12)
  end)

  it("list_appearance_gaps 区分已恢复的 23 件装饰与仍有接缝的帆面", function()
    local gaps = migrated_manifest.list_appearance_gaps()
    local recovered = {
      skin_04 = { [7000611] = 9 },
      skin_07 = { [7000611] = 2, [7000612] = 6, [6000025] = 2 },
      skin_09 = { [7000609] = 4 },
    }
    local expected = {
      { key = "skin_03", sourceName = "奥罗·杰克逊号", recordCount = 56 },
      { key = "skin_04", sourceName = "莫比迪克号", recordCount = 110 },
      { key = "skin_05", sourceName = "红色势力号", recordCount = 87 },
      { key = "skin_06", sourceName = "黑珍珠号", recordCount = 82 },
      { key = "skin_07", sourceName = "飞翔的荷兰人号", recordCount = 102 },
      { key = "skin_08", sourceName = "安妮女王复仇号", recordCount = 92 },
      { key = "skin_09", sourceName = "沉默玛丽号", recordCount = 17 },
      { key = "skin_10", sourceName = "努力号", recordCount = 92 },
    }
    assert.are.equal(#expected, #gaps)
    for index, expectedEntry in ipairs(expected) do
      local record = gaps[index]
      assert.are.equal(expectedEntry.key, record.key)
      assert.are.equal(expectedEntry.sourceName, record.sourceName)
      assert.are.equal("migrated_with_gaps", record.status)
      assert.are.equal(#record.gaps, record.gapCount)
      local matched = {}
      for _, gap in ipairs(record.gaps) do
        assert.are.equal("minor", gap.severity)
        if gap.resolved then
          assert.is_nil(matched[gap.meshId])
          matched[gap.meshId] = gap.recordCount
        else
          assert.is_false(gap.resolved)
          assert.are.equal(19000044, gap.meshId)
          assert.are.equal(expectedEntry.recordCount, gap.recordCount)
        end
      end
      assert.are.same(recovered[record.key] or {}, matched, record.key)
    end

    local originalPartName = gaps[1].gaps[1].partName
    gaps[1].gaps[1].partName = "tampered"
    gaps[1].gaps[1].severity = "major"
    local freshGaps = migrated_manifest.list_appearance_gaps()
    assert.are.equal(originalPartName, freshGaps[1].gaps[1].partName)
    assert.are.equal("minor", freshGaps[1].gaps[1].severity)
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

    local okDefault, defaultErrors = migrated_manifest.validate_manifest(migrated_manifest.get_manifest())
    assert.is_true(okDefault)
    assert.are.same({}, defaultErrors)

    local pendingManifest = make_pending(migrated_manifest.get_manifest(), "ship_lv2")
    local okPending, pendingErrors = migrated_manifest.validate_manifest(pendingManifest)
    assert.is_true(okPending)
    assert.are.same({}, pendingErrors)

    local okNil, nilErrors = migrated_manifest.validate_manifest(nil)
    assert.is_false(okNil)
    assert.is_true(has_error_code(nilErrors, "invalid_manifest"))

    local okEmpty, emptyErrors = migrated_manifest.validate_manifest({ entries = {} })
    assert.is_false(okEmpty)
    assert.is_true(has_error_code(emptyErrors, "empty_manifest"))

    local dupManifest = migrated_manifest.get_manifest()
    dupManifest.entries[#dupManifest.entries + 1] = migrated_manifest.get_entry("ship_lv1")
    local okDup, dupErrors = migrated_manifest.validate_manifest(dupManifest)
    assert.is_false(okDup)
    assert.is_true(has_error_code(dupErrors, "duplicate_key"))

    local pendingUriManifest = migrated_manifest.get_manifest()
    pendingUriManifest.entries[1].status = "pending"
    pendingUriManifest.entries[1].prefabUri = "map://preset/illegal_pending"
    local okPendingUri, pendingUriErrors = migrated_manifest.validate_manifest(pendingUriManifest)
    assert.is_false(okPendingUri)
    assert.is_true(has_error_code(pendingUriErrors, "pending_must_not_have_prefab"))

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

    local badIslandManifest = migrated_manifest.get_manifest()
    for _, entry in ipairs(badIslandManifest.entries) do
      if entry.key == "island_2" then
        entry.calibration.groundOffsetY = -math.huge
      end
    end
    local okIsland, islandErrors = migrated_manifest.validate_manifest(badIslandManifest)
    assert.is_false(okIsland)
    assert.is_true(has_error_code(islandErrors, "invalid_ground_offset"))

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
    dutchman.appearanceGaps = {}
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
