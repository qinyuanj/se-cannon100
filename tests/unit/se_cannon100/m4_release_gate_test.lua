local constants = require("common.core.constants")
local migrated_manifest = require("common.assets.migrated_manifest")
local official_catalog = require("common.assets.official_catalog")
local schema_compat = require("common.domain.schema_compat")
local protocol = require("common.protocol.protocol")
local release_manifest = require("common.domain.release_manifest")
local profile_schema = require("server.rules.profile_schema")
local growth_rules = require("common.domain.growth")
local equipment_rules = require("common.domain.equipment")
local ship_stats_rules = require("common.domain.ship_stats")
local weapons_rules = require("common.domain.weapons")
local bounty_rules = require("common.domain.bounty_rules")
local commerce_catalog_rules = require("common.domain.commerce_catalog")
local commerce_bindings_rules = require("common.domain.commerce_bindings")
local rewards_rules = require("common.domain.rewards")
local ballistics_rules = require("common.domain.ballistics")
local scene_config_rules = require("common.domain.scene_config")
local sea_map_rules = require("common.domain.sea_map")
local json = require("dkjson")
local fs_fixture = require("tests.support.fs_fixture")

local function kinds_of(versions)
  local kinds = {}
  for kind in pairs(versions) do
    kinds[#kinds + 1] = kind
  end
  table.sort(kinds)
  return kinds
end

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[deep_copy(key)] = deep_copy(item)
  end
  return copy
end

describe("common.domain.release_manifest (M4-B1 发布版本唯一真源)", function()
  it("七类版本号完整登记并与既有单一真源一致，返回值是独立拷贝", function()
    assert.are.same({
      "build", "catalog", "design", "map", "preset", "profileSchema", "protocol",
    }, kinds_of(release_manifest.get_versions()))
    assert.are.same({
      "map", "preset", "build", "protocol", "design", "profileSchema", "catalog",
    }, release_manifest.ORDERED_KINDS)

    local versions = release_manifest.get_versions()
    assert.are.equal("6b2a3110ee61587710523611", versions.map)
    assert.are.equal(constants.BUILD_TAG, versions.build)
    assert.are.equal(constants.PROTOCOL_VERSION, versions.protocol)
    assert.are.equal(official_catalog.CATALOG_VERSION, versions.catalog)
    assert.are.equal(schema_compat.CURRENT_SCHEMA_VERSION, versions.profileSchema)
    assert.are.equal("content:" .. versions.design:match("^content:(%x%x%x%x%x%x%x%x)$"), versions.design)
    assert.are_not.equal("m3-design-baseline-v1", versions.design)
    assert.are.equal("string", type(versions.preset))
    assert.are.equal(
      tostring(migrated_manifest.SCHEMA_VERSION) .. ":",
      versions.preset:sub(1, #tostring(migrated_manifest.SCHEMA_VERSION) + 1)
    )

    versions.build = "tampered"
    versions.map = "tampered"
    local fresh = release_manifest.get_versions()
    assert.are.equal(constants.BUILD_TAG, fresh.build)
    assert.are.equal("6b2a3110ee61587710523611", fresh.map)
  end)

  it("preset 版本覆盖完整迁移条目内容，同键改 URI 或标定即变化", function()
    local original = migrated_manifest.get_manifest()
    local originalVersion = release_manifest.compute_preset_version(original)
    assert.are.equal(release_manifest.get_versions().preset, originalVersion)

    local changedUri = deep_copy(original)
    local target = changedUri.entries[1]
    assert(type(target) == "table", "迁移清单至少包含一个条目")
    target.prefabUri = tostring(target.prefabUri or target.prefabId or target.key) .. "-changed"
    local changedVersion = release_manifest.compute_preset_version(changedUri)
    assert.are_not.equal(originalVersion, changedVersion)

    local changedCalibration = deep_copy(original)
    local calibrated = nil
    for _, entry in ipairs(changedCalibration.entries) do
      if type(entry.calibration) == "table" then
        calibrated = entry
        break
      end
    end
    assert(type(calibrated) == "table", "迁移清单至少包含一个带标定的条目")
    calibrated.calibration.forwardYawDeg = (tonumber(calibrated.calibration.forwardYawDeg) or 0) + 7
    assert.are_not.equal(originalVersion, release_manifest.compute_preset_version(changedCalibration))

    local changedAnyField = deep_copy(original)
    local last = changedAnyField.entries[#changedAnyField.entries]
    assert(type(last) == "table")
    last.contentFingerprintProbe = "changed"
    assert.are_not.equal(originalVersion, release_manifest.compute_preset_version(changedAnyField))
  end)

  it("design 版本由真实规则与 24 项商品目录内容指纹计算，内容变化即变化", function()
    local snapshot = release_manifest.collect_design_snapshot()
    assert.are.equal(24, #snapshot.commerce_catalog.items)
    local baseVersion = release_manifest.compute_design_version(snapshot)
    assert.are.equal(release_manifest.get_versions().design, baseVersion)
    assert.are.equal(baseVersion, release_manifest.compute_design_version(release_manifest.collect_design_snapshot()))

    local changedCatalog = deep_copy(snapshot)
    changedCatalog.commerce_catalog.items[1].item.price = changedCatalog.commerce_catalog.items[1].item.price + 1
    assert.are_not.equal(baseVersion, release_manifest.compute_design_version(changedCatalog))

    local changedRules = deep_copy(snapshot)
    changedRules.growth[1].info.baseBounty = changedRules.growth[1].info.baseBounty + 1
    assert.are_not.equal(baseVersion, release_manifest.compute_design_version(changedRules))
  end)

  it("design 指纹完整覆盖规则源表：修改源副本的弹药伤害/范围、连杀、奖励等级与发放绑定即变化，且与官方资产目录版本口径分离", function()
    local function copy_module(module)
      local copy = {}
      for key, value in pairs(module) do
        copy[key] = value
      end
      return copy
    end
    local baseSnapshot = release_manifest.collect_design_snapshot()
    local baseVersion = release_manifest.compute_design_version(baseSnapshot)
    local versions = release_manifest.get_versions()
    assert.are.equal(baseVersion, versions.design)
    assert.are.equal(official_catalog.CATALOG_VERSION, versions.catalog)
    assert.are_not.equal(versions.catalog, versions.design)

    -- 旧实现只采样 cannon 19/ammo 5，弹药 4 的伤害变化曾漏采。
    local damageWeapons = copy_module(weapons_rules)
    damageWeapons.direct_damage = function(cannonId, ammoId, skinKey)
      local value = weapons_rules.direct_damage(cannonId, ammoId, skinKey)
      if ammoId == 4 and cannonId == 16 and skinKey == 5 and type(value) == "number" then
        return value + 1
      end
      return value
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(release_manifest.collect_design_snapshot({ weapons = damageWeapons }))
    )

    local radiusWeapons = copy_module(weapons_rules)
    radiusWeapons.snapshot = function(ship, weapon, firedAt)
      local shot, reason = weapons_rules.snapshot(ship, weapon, firedAt)
      if shot and weapon == "cannon" and ship and ship.ammoId == 3 and ship.cannonId == 15 then
        shot.radius = shot.radius + 0.5
      end
      return shot, reason
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(release_manifest.collect_design_snapshot({ weapons = radiusWeapons }))
    )
    local arcWeapons = copy_module(weapons_rules)
    arcWeapons.CANNON_ARC_HEIGHT = (weapons_rules.CANNON_ARC_HEIGHT or 0) + 1
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(release_manifest.collect_design_snapshot({ weapons = arcWeapons }))
    )

    -- 旧实现只采样 streak=0/10，阈值以上的连杀尺寸与倍率变化曾漏采。
    local streakShipStats = copy_module(ship_stats_rules)
    streakShipStats.hull = function(tier, streak)
      local value = ship_stats_rules.hull(tier, streak)
      if streak == 15 then
        local changed = deep_copy(value)
        changed.reach = (changed.reach or 0) + 0.25
        return changed
      end
      return value
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ ship_stats = streakShipStats })
      )
    )
    local streakBounty = copy_module(bounty_rules)
    streakBounty.bounty_multiplier = function(streak)
      local value = bounty_rules.bounty_multiplier(streak)
      if streak == 15 then
        return value + 1
      end
      return value
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ bounty_rules = streakBounty })
      )
    )

    -- 旧实现奖励只采样 1 级与满级，中间等级变化曾漏采。
    local levelRewards = copy_module(rewards_rules)
    levelRewards.resolve = function(pool, roll, level)
      local value, reason = rewards_rules.resolve(pool, roll, level)
      if type(value) == "table" and pool == "chest" and roll == 1 and level == 2 then
        local changed = deep_copy(value)
        changed.beri = (changed.beri or 0) + 1
        return changed, reason
      end
      return value, reason
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(release_manifest.collect_design_snapshot({ rewards = levelRewards }))
    )

    local skillGrowth = copy_module(growth_rules)
    skillGrowth.skill_info = function(id)
      local value = growth_rules.skill_info(id)
      if id == 20 then
        local changed = deep_copy(value)
        changed.name = tostring(changed.name or "skill") .. "-changed"
        return changed
      end
      return value
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(release_manifest.collect_design_snapshot({ growth = skillGrowth }))
    )

    local gearEquipment = copy_module(equipment_rules)
    gearEquipment.item_info = function(id)
      local value = equipment_rules.item_info(id)
      if id == 28 then
        local changed = deep_copy(value)
        changed.price = (changed.price or 0) + 1
        return changed
      end
      return value
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ equipment = gearEquipment })
      )
    )

    local catalogCopy = copy_module(commerce_catalog_rules)
    catalogCopy.get_default_item = function(businessId)
      local item = commerce_catalog_rules.get_default_item(businessId)
      if businessId == catalogCopy.ORDERED_BUSINESS_IDS[1] then
        local changed = deep_copy(item)
        changed.price = (changed.price or 0) + 1
        return changed
      end
      return item
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ commerce_catalog = catalogCopy })
      )
    )

    -- 发放绑定独立于官方美术目录版本；改一条绑定只改变 design 口径，不动 catalog 版本号。
    local changedBindings = deep_copy(commerce_bindings_rules)
    local firstBinding = changedBindings.studio_test.berry_50
    assert.is_table(firstBinding)
    firstBinding.commodityInfos[1].commodityNum = firstBinding.commodityInfos[1].commodityNum + 1
    local changedSnapshot = release_manifest.collect_design_snapshot({ commerce_bindings = changedBindings })
    assert.are_not.equal(baseVersion, release_manifest.compute_design_version(changedSnapshot))
    assert.are.equal(official_catalog.CATALOG_VERSION, release_manifest.get_versions().catalog)
  end)

  it("design 行为指纹覆盖 growth 惩罚/补发/发放与 ballistics/scene_config 等真实规则源，行为变化即变化", function()
    local function copy_module(module)
      local copy = {}
      for key, value in pairs(module) do
        copy[key] = value
      end
      return copy
    end
    local baseSnapshot = release_manifest.collect_design_snapshot()
    local baseVersion = release_manifest.compute_design_version(baseSnapshot)
    assert.are.equal(release_manifest.get_versions().design, baseVersion)
    assert.is_true(#baseSnapshot.growth_behavior >= 9)
    assert.is_true(#baseSnapshot.ballistics_behavior > 0)
    assert.are.same(scene_config_rules.get_scene(), baseSnapshot.scene[1])
    assert.is_true(baseSnapshot.route.valid)
    assert.is_true(#baseSnapshot.harbor_geometry > 0)
    assert.is_true(#baseSnapshot.repair_ledger_behavior > 0)
    assert.is_table(baseSnapshot.history_rank_behavior.boards)

    local penaltyGrowth = copy_module(growth_rules)
    penaltyGrowth.apply_death_penalty = function(value, rng)
      local result = growth_rules.apply_death_penalty(value, rng)
      if type(result) == "table" and type(result.growth) == "table" and result.growth.level > 1 then
        local changed = deep_copy(result)
        changed.growth.level = math.max(1, changed.growth.level - 1)
        return changed
      end
      return result
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ growth = penaltyGrowth })
      )
    )

    local replayGrowth = copy_module(growth_rules)
    replayGrowth.replay_penalty_xp = function(before, quarters, maxLevel)
      local state, delta = growth_rules.replay_penalty_xp(before, quarters, maxLevel)
      return state, (tonumber(delta) or 0) + 1
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ growth = replayGrowth })
      )
    )

    local grantGrowth = copy_module(growth_rules)
    grantGrowth.grant_xp = function(value, quarters, rng, maxLevel)
      local result = growth_rules.grant_xp(value, quarters, rng, maxLevel)
      if type(result) == "table" and type(result.growth) == "table" then
        local changed = deep_copy(result)
        changed.growth.xpQuarters = changed.growth.xpQuarters + 1
        return changed
      end
      return result
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ growth = grantGrowth })
      )
    )

    local changedBallistics = copy_module(ballistics_rules)
    changedBallistics.cannon_arc = function(fraction)
      return ballistics_rules.cannon_arc(fraction) + 0.25
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ ballistics = changedBallistics })
      )
    )

    local changedScene = copy_module(scene_config_rules)
    local sceneCopy = deep_copy(scene_config_rules.get_scene())
    sceneCopy.__fingerprintProbe = "changed"
    changedScene.get_scene = function()
      return deep_copy(sceneCopy)
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ scene_config = changedScene })
      )
    )
  end)

  it("design 行为指纹覆盖 growth 跨级发放/非零补发与正式 sea_map 场景及航线，行为变异即变化", function()
    local function copy_module(module)
      local copy = {}
      for key, value in pairs(module) do
        copy[key] = value
      end
      return copy
    end
    local baseSnapshot = release_manifest.collect_design_snapshot()
    local baseVersion = release_manifest.compute_design_version(baseSnapshot)
    assert.are.equal(release_manifest.get_versions().design, baseVersion)
    assert.are.same(sea_map_rules.get_scene(), baseSnapshot.sea_map.scene)
    assert.are.same(
      sea_map_rules.get_routes(baseSnapshot.sea_map.scene),
      baseSnapshot.sea_map.routes
    )

    local sawMultiLevelGrant = false
    local sawMultiLevelFraction = false
    local sawNonZeroReplay = false
    for _, probe in ipairs(baseSnapshot.growth_behavior) do
      if probe.kind == "multiLevel" then
        if probe.grantXp and probe.grantXp.ok
          and probe.grantXp.growth.level >= probe.input.level + 2 then
          sawMultiLevelGrant = true
        end
        if probe.grantXpFraction and probe.grantXpFraction.ok
          and probe.grantXpFraction.growth.level >= probe.input.level + 2 then
          sawMultiLevelFraction = true
        end
        if type(probe.replay) == "table" and type(probe.replay.delta) == "number"
          and probe.replay.delta ~= 0 then
          sawNonZeroReplay = true
        end
      end
    end
    assert.is_true(sawMultiLevelGrant)
    assert.is_true(sawMultiLevelFraction)
    assert.is_true(sawNonZeroReplay)

    local function bump_crossed_level(result, value, maxLevel)
      if type(result) == "table" and result.ok and type(result.growth) == "table"
        and result.growth.level > value.level then
        local changed = deep_copy(result)
        local cap = maxLevel or growth_rules.MAX_LEVEL
        changed.growth.level = math.min(cap, changed.growth.level + 1)
        changed.levelsGained = (changed.levelsGained or 0) + 1
        return changed
      end
      return result
    end
    local plusTwoGrowth = copy_module(growth_rules)
    plusTwoGrowth.grant_xp = function(value, quarters, rng, maxLevel)
      return bump_crossed_level(
        growth_rules.grant_xp(value, quarters, rng, maxLevel),
        value,
        maxLevel
      )
    end
    plusTwoGrowth.grant_xp_fraction = function(value, numerator, denominator, rng, maxLevel)
      return bump_crossed_level(
        growth_rules.grant_xp_fraction(value, numerator, denominator, rng, maxLevel),
        value,
        maxLevel
      )
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ growth = plusTwoGrowth })
      )
    )

    local nonZeroReplayGrowth = copy_module(growth_rules)
    nonZeroReplayGrowth.replay_penalty_xp = function(before, quarters, maxLevel)
      local state, delta = growth_rules.replay_penalty_xp(before, quarters, maxLevel)
      if type(delta) == "number" and delta ~= 0 then
        return state, delta + 1
      end
      return state, delta
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ growth = nonZeroReplayGrowth })
      )
    )

    local movedSeaMap = copy_module(sea_map_rules)
    local movedScene = deep_copy(sea_map_rules.get_scene())
    local northHarbor = nil
    for _, harbor in ipairs(movedScene.harbors or {}) do
      if harbor.id == "harbor_north" or harbor.dir == "north" then
        northHarbor = harbor
        break
      end
    end
    assert.is_table(northHarbor)
    assert.are.equal(187.5, northHarbor.center.z)
    northHarbor.center.z = 225
    movedSeaMap.get_scene = function()
      return deep_copy(movedScene)
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ sea_map = movedSeaMap })
      )
    )

    local changedRoutesSeaMap = copy_module(sea_map_rules)
    changedRoutesSeaMap.get_routes = function(scene, speed)
      local routes = sea_map_rules.get_routes(scene, speed)
      if type(routes) == "table" and type(routes[1]) == "table" then
        routes[1].travelSeconds = (routes[1].travelSeconds or 0) + 1
      end
      return routes
    end
    assert.are_not.equal(
      baseVersion,
      release_manifest.compute_design_version(
        release_manifest.collect_design_snapshot({ sea_map = changedRoutesSeaMap })
      )
    )
  end)

  it("design 行为指纹覆盖 500–700 quarters 经验档，600/650 定向跨级变异即变化且不依赖 20000 探针", function()
    local function copy_module(module)
      local copy = {}
      for key, value in pairs(module) do
        copy[key] = value
      end
      return copy
    end
    local baseSnapshot = release_manifest.collect_design_snapshot()
    local baseVersion = release_manifest.compute_design_version(baseSnapshot)
    assert.are.equal(release_manifest.get_versions().design, baseVersion)

    local quarterEdges = {}
    local fractionLevels = {}
    for _, probe in ipairs(baseSnapshot.growth_behavior) do
      if probe.kind == "quarterEdge" then
        quarterEdges[probe.level] = quarterEdges[probe.level] or {}
        quarterEdges[probe.level][probe.quarters] = probe
      elseif probe.kind == "quarterEdgeFraction" then
        fractionLevels[probe.quarters] = probe
      end
    end
    for _, level in ipairs({ 2, 5, 10, 20 }) do
      assert.is_table(quarterEdges[level])
      for _, quarters in ipairs({ 500, 600, 650, 700 }) do
        assert.is_table(quarterEdges[level][quarters])
      end
    end
    assert.is_true(quarterEdges[2][600].grantXp.ok)
    assert.are.equal(3, quarterEdges[2][600].grantXp.growth.level)
    assert.is_true(quarterEdges[2][650].grantXp.ok)
    assert.are.equal(3, quarterEdges[2][650].grantXp.growth.level)
    assert.is_true(fractionLevels[600].grantXpFraction.ok)
    assert.are.equal(3, fractionLevels[600].grantXpFraction.growth.level)
    assert.is_true(fractionLevels[650].grantXpFraction.ok)
    assert.are.equal(3, fractionLevels[650].grantXpFraction.growth.level)

    local customGrowth = copy_module(growth_rules)
    customGrowth.grant_xp = function(value, quarters, rng, maxLevel)
      local result = growth_rules.grant_xp(value, quarters, rng, maxLevel)
      if math.type(quarters) == "integer" and quarters >= 500 and quarters <= 700
        and type(result) == "table" and result.ok and type(result.growth) == "table"
        and result.growth.level > value.level then
        local changed = deep_copy(result)
        local cap = maxLevel or growth_rules.MAX_LEVEL
        local bumped = math.min(cap, changed.growth.level + 1)
        if bumped > changed.growth.level then
          changed.growth.level = bumped
          changed.levelsGained = (changed.levelsGained or 0) + 1
        end
        return changed
      end
      return result
    end
    local mutatedSnapshot = release_manifest.collect_design_snapshot({ growth = customGrowth })
    local mutatedVersion = release_manifest.compute_design_version(mutatedSnapshot)
    assert.are_not.equal(baseVersion, mutatedVersion)
    assert.are.equal(#baseSnapshot.growth_behavior, #mutatedSnapshot.growth_behavior)

    local changedProbeCount = 0
    local saw600, saw650 = false, false
    for index, baseProbe in ipairs(baseSnapshot.growth_behavior) do
      local mutatedProbe = mutatedSnapshot.growth_behavior[index]
      if baseProbe.kind == "quarterEdge" and baseProbe.level == 2
        and baseProbe.quarters >= 600 and baseProbe.quarters <= 700 then
        assert.are_not.same(baseProbe.grantXp, mutatedProbe.grantXp)
        assert.are.equal(baseProbe.grantXp.growth.level + 1, mutatedProbe.grantXp.growth.level)
        changedProbeCount = changedProbeCount + 1
        if baseProbe.quarters == 600 then saw600 = true end
        if baseProbe.quarters == 650 then saw650 = true end
      else
        assert.are.same(baseProbe, mutatedProbe)
      end
    end
    assert.is_true(saw600)
    assert.is_true(saw650)
    assert.are.equal(3, changedProbeCount)
  end)

  it("营销/玩法/资产文档与场景回执摘要冻结：离线重算一致，聚合基线与回执实际值一致且纳入 preset 与 design", function()
    local function offline_digest(text)
      local normalized = tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n")
      local hash = 2166136261
      for index = 1, #normalized do
        hash = (hash ~ string.byte(normalized, index)) & 0xFFFFFFFF
        hash = (hash * 16777619) & 0xFFFFFFFF
      end
      return string.format("%08x", hash)
    end
    local function read(rel)
      local body = fs_fixture.slurp(fs_fixture.repo_root() .. "/" .. rel)
      assert(body, "missing committed source: " .. rel)
      return body
    end
    local docs = release_manifest.SOURCE_DOCUMENT_VERSIONS
    local expectedDocs = {
      ["docs/game-spec.md"] = true,
      ["docs/monetization.md"] = true,
      ["docs/assets-and-map.md"] = true,
      ["docs/m3-scene-receipt.json"] = true,
    }
    local docCount = 0
    for rel, expected in pairs(docs) do
      docCount = docCount + 1
      assert.is_true(expectedDocs[rel] == true, rel)
      local body = read(rel)
      assert.are.equal(expected, offline_digest(body), rel)
      assert.are.equal(expected, release_manifest.digest_source_text(body), rel)
    end
    assert.are.equal(4, docCount)

    local receipt = assert(json.decode(read("docs/m3-scene-receipt.json")))
    -- 守卫 #75 历史段与同级重开回执完全自洽，禁止改写历史段。
    assert.are.equal(92, receipt.applied.prefabs)
    assert.are.equal(16, receipt.applied.roots)
    assert.are.equal(2126, receipt.applied.objects)
    assert.are.equal(receipt.applied.prefabs, receipt.reopen.prefabs)
    assert.are.equal(receipt.applied.roots, receipt.reopen.roots)
    assert.are.equal(receipt.applied.objects, receipt.reopen.objects)

    -- 当前发布聚合基线取自最新 #126 visualLayer.reopen 实测回执。
    local baseline = release_manifest.SCENE_RECEIPT_BASELINE
    local latestReopen = assert(receipt.visualLayer and receipt.visualLayer.reopen)
    assert.are.equal("docs/m3-scene-receipt.json", baseline.source)
    assert.are.equal(133, baseline.prefabs)
    assert.are.equal(17, baseline.roots)
    assert.are.equal(2730, baseline.objects)
    assert.are.equal(5, baseline.islands)
    assert.are.equal(4, baseline.harbors)
    assert.are.equal(baseline.prefabs, latestReopen.prefabs)
    assert.are.equal(baseline.roots, latestReopen.roots)
    assert.are.equal(baseline.objects, latestReopen.objects)
    assert.are.equal(baseline.islands, receipt.geometry.islands)
    assert.are.equal(baseline.harbors, receipt.geometry.harbors)

    local originalDocs = deep_copy(release_manifest.SOURCE_DOCUMENT_VERSIONS)
    local originalBaseline = deep_copy(release_manifest.SCENE_RECEIPT_BASELINE)
    local basePreset = release_manifest.compute_preset_version()
    local baseDesign = release_manifest.compute_design_version(release_manifest.collect_design_snapshot())
    local ok, err = pcall(function()
      release_manifest.SOURCE_DOCUMENT_VERSIONS["docs/game-spec.md"] = "00000000"
      assert.are_not.equal(basePreset, release_manifest.compute_preset_version())
      assert.are_not.equal(
        baseDesign,
        release_manifest.compute_design_version(release_manifest.collect_design_snapshot())
      )
      release_manifest.SOURCE_DOCUMENT_VERSIONS["docs/game-spec.md"] = originalDocs["docs/game-spec.md"]
      release_manifest.SCENE_RECEIPT_BASELINE.objects = baseline.objects + 1
      assert.are_not.equal(basePreset, release_manifest.compute_preset_version())
      assert.are_not.equal(
        baseDesign,
        release_manifest.compute_design_version(release_manifest.collect_design_snapshot())
      )
    end)
    for key in pairs(release_manifest.SOURCE_DOCUMENT_VERSIONS) do
      release_manifest.SOURCE_DOCUMENT_VERSIONS[key] = nil
    end
    for key, value in pairs(originalDocs) do
      release_manifest.SOURCE_DOCUMENT_VERSIONS[key] = value
    end
    for key in pairs(release_manifest.SCENE_RECEIPT_BASELINE) do
      release_manifest.SCENE_RECEIPT_BASELINE[key] = nil
    end
    for key, value in pairs(originalBaseline) do
      release_manifest.SCENE_RECEIPT_BASELINE[key] = value
    end
    assert.is_true(ok, tostring(err))
    assert.are.equal(basePreset, release_manifest.compute_preset_version())
    assert.are.equal(
      baseDesign,
      release_manifest.compute_design_version(release_manifest.collect_design_snapshot())
    )
  end)

  it("清单指纹确定可复现，任一版本类变化都会改变指纹", function()
    local base = release_manifest.get_versions()
    local baseFingerprint = release_manifest.fingerprint(base)
    assert.are.equal("string", type(baseFingerprint))
    assert.are.equal(#baseFingerprint > 0, true)
    assert.are.equal(baseFingerprint, release_manifest.fingerprint())
    assert.are.equal(baseFingerprint, release_manifest.fingerprint(release_manifest.get_versions()))

    local seen = { [baseFingerprint] = true }
    for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
      local mutated = release_manifest.get_versions()
      local value = mutated[kind]
      if type(value) == "number" then
        mutated[kind] = value + 1
      else
        mutated[kind] = tostring(value) .. "-next"
      end
      local nextFingerprint = release_manifest.fingerprint(mutated)
      assert.is_nil(seen[nextFingerprint], "版本类 " .. kind .. " 变化未反映到指纹")
      seen[nextFingerprint] = true
    end
  end)

  it("双端握手清单一致通过，缺失清单、缺失版本类、任意版本不一致或指纹被篡改均拒绝", function()
    local serverHandshake = release_manifest.build_handshake(constants.SIDES.SERVER)
    local clientHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
    assert.are.equal("server", serverHandshake.side)
    assert.are.equal("client", clientHandshake.side)
    assert.are.equal(serverHandshake.fingerprint, clientHandshake.fingerprint)
    assert.are.same(serverHandshake.versions, clientHandshake.versions)
    assert.are.equal(release_manifest.fingerprint(), serverHandshake.fingerprint)

    local ok = release_manifest.verify(serverHandshake, clientHandshake)
    assert.is_true(ok.ok)
    assert.is_nil(ok.reason)
    assert.are.same({}, ok.mismatches)
    assert.are.equal(serverHandshake.fingerprint, ok.fingerprint)

    local missing = release_manifest.verify(serverHandshake, nil)
    assert.is_false(missing.ok)
    assert.are.equal(release_manifest.REASONS.MISSING_RELEASE_HANDSHAKE, missing.reason)
    local legacyBanner = { side = "client", buildTag = constants.BUILD_TAG, protocolVersion = constants.PROTOCOL_VERSION }
    assert.are.equal(
      release_manifest.REASONS.MISSING_RELEASE_HANDSHAKE,
      release_manifest.verify(serverHandshake, legacyBanner).reason
    )

    for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
      local peer = release_manifest.build_handshake(constants.SIDES.CLIENT)
      local value = peer.versions[kind]
      if type(value) == "number" then
        peer.versions[kind] = value + 1
      else
        peer.versions[kind] = tostring(value) .. "-drift"
      end
      local verdict = release_manifest.verify(serverHandshake, peer)
      assert.is_false(verdict.ok, "版本类 " .. kind .. " 不一致应被拒绝")
      assert.are.equal(release_manifest.REASONS.RELEASE_MISMATCH, verdict.reason)
      assert.are.equal(1, #verdict.mismatches)
      assert.are.equal(kind, verdict.mismatches[1].kind)
    end

    local missingKind = release_manifest.build_handshake(constants.SIDES.CLIENT)
    missingKind.versions.catalog = nil
    local missingKindVerdict = release_manifest.verify(serverHandshake, missingKind)
    assert.is_false(missingKindVerdict.ok)
    assert.are.equal(release_manifest.REASONS.RELEASE_MISMATCH, missingKindVerdict.reason)
    assert.are.equal("catalog", missingKindVerdict.mismatches[1].kind)

    local tamperedFingerprint = release_manifest.build_handshake(constants.SIDES.CLIENT)
    tamperedFingerprint.fingerprint = "00000000"
    local fingerprintVerdict = release_manifest.verify(serverHandshake, tamperedFingerprint)
    assert.is_false(fingerprintVerdict.ok)
    assert.are.equal(release_manifest.REASONS.RELEASE_MISMATCH, fingerprintVerdict.reason)
    assert.are.equal("fingerprint", fingerprintVerdict.mismatches[1].kind)
  end)

  it("握手严格拒绝未知 schemaVersion、同端、非法方向、缺字段与类型错误", function()
    local serverHandshake = release_manifest.build_handshake(constants.SIDES.SERVER)
    local clientHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)

    local wrongSchema = deep_copy(clientHandshake)
    wrongSchema.schemaVersion = 999
    local wrongSchemaVerdict = release_manifest.verify(serverHandshake, wrongSchema)
    assert.is_false(wrongSchemaVerdict.ok)
    assert.are.equal(release_manifest.REASONS.INVALID_HANDSHAKE, wrongSchemaVerdict.reason)
    assert.are.equal("schemaVersion", wrongSchemaVerdict.mismatches[1].kind)

    local sameSide = release_manifest.build_handshake(constants.SIDES.SERVER)
    local sameSideVerdict = release_manifest.verify(serverHandshake, sameSide)
    assert.is_false(sameSideVerdict.ok)
    assert.are.equal(release_manifest.REASONS.INVALID_HANDSHAKE, sameSideVerdict.reason)
    assert.are.equal("side", sameSideVerdict.mismatches[1].kind)

    local badSide = deep_copy(clientHandshake)
    badSide.side = "observer"
    local badSideVerdict = release_manifest.verify(serverHandshake, badSide)
    assert.is_false(badSideVerdict.ok)
    assert.are.equal(release_manifest.REASONS.INVALID_HANDSHAKE, badSideVerdict.reason)
    assert.are.equal("side", badSideVerdict.mismatches[1].kind)

    local badType = deep_copy(clientHandshake)
    badType.versions.catalog = 123
    local badTypeVerdict = release_manifest.verify(serverHandshake, badType)
    assert.is_false(badTypeVerdict.ok)
    assert.are.equal(release_manifest.REASONS.INVALID_HANDSHAKE, badTypeVerdict.reason)
    assert.are.equal("catalog", badTypeVerdict.mismatches[1].kind)

    local badProtocolType = deep_copy(clientHandshake)
    badProtocolType.versions.protocol = "6"
    local badProtocolVerdict = release_manifest.verify(serverHandshake, badProtocolType)
    assert.is_false(badProtocolVerdict.ok)
    assert.are.equal(release_manifest.REASONS.INVALID_HANDSHAKE, badProtocolVerdict.reason)
    assert.are.equal("protocol", badProtocolVerdict.mismatches[1].kind)

    local missingVersions = deep_copy(clientHandshake)
    missingVersions.versions = nil
    local missingVersionsVerdict = release_manifest.verify(serverHandshake, missingVersions)
    assert.is_false(missingVersionsVerdict.ok)
    assert.are.equal(release_manifest.REASONS.INVALID_HANDSHAKE, missingVersionsVerdict.reason)
    assert.are.equal("versions", missingVersionsVerdict.mismatches[1].kind)

    local badLocal = deep_copy(serverHandshake)
    badLocal.fingerprint = "00000000"
    local badLocalVerdict = release_manifest.verify(badLocal, clientHandshake)
    assert.is_false(badLocalVerdict.ok)
    assert.are.equal(release_manifest.REASONS.INVALID_HANDSHAKE, badLocalVerdict.reason)
    assert.are.equal("fingerprint", badLocalVerdict.mismatches[1].kind)

    local badWrapper = { releaseHandshake = { schemaVersion = 1, side = "client", versions = {} } }
    local badWrapperVerdict = release_manifest.verify(serverHandshake, badWrapper)
    assert.is_false(badWrapperVerdict.ok)
    assert.are.equal(release_manifest.REASONS.INVALID_HANDSHAKE, badWrapperVerdict.reason)
  end)

  it("启动横幅携带七类清单与指纹且不覆盖既有字段，双端横幅字段与清单一致性可独立校验", function()
    local serverBanner = protocol.build_runtime_banner({
      side = constants.SIDES.SERVER,
      playSessionId = "play-001",
      runId = "srv-run-1",
    })
    local originalFormat = protocol.format_runtime_banner(serverBanner)
    local serverHandshake = release_manifest.attach_to_banner(serverBanner, constants.SIDES.SERVER)
    assert.are.equal("se-cannon100", serverBanner.repository)
    assert.are.equal(constants.BUILD_TAG, serverBanner.buildTag)
    assert.are.equal(constants.PROTOCOL_VERSION, serverBanner.protocolVersion)
    assert.are.equal("srv-run-1", serverBanner.runId)
    assert.is_truthy(originalFormat:find("build=" .. constants.BUILD_TAG, 1, true))
    local attachedFormat = protocol.format_runtime_banner(serverBanner)
    assert.is_truthy(attachedFormat:find("release=" .. serverBanner.releaseFingerprint, 1, true))
    assert.is_truthy(attachedFormat:find("design=" .. release_manifest.get_versions().design, 1, true))
    assert.are.equal(serverHandshake, serverBanner.releaseHandshake)
    assert.are.equal(release_manifest.fingerprint(), serverBanner.releaseFingerprint)
    assert.are.same(release_manifest.get_versions(), serverBanner.releaseManifest)

    local clientBanner = protocol.build_runtime_banner({
      side = constants.SIDES.CLIENT,
      playSessionId = "play-001",
      runId = "cli-run-1",
    })
    local clientHandshake = release_manifest.attach_to_banner(clientBanner, constants.SIDES.CLIENT)
    local ok = release_manifest.verify(serverBanner, clientBanner)
    assert.is_true(ok.ok, tostring(ok.reason))
    assert.are.equal(serverHandshake.fingerprint, clientHandshake.fingerprint)

    local bannerCheck = release_manifest.verify_banner_fields(serverBanner)
    assert.is_true(bannerCheck.ok)
    assert.are.same({}, bannerCheck.mismatches)

    local tamperedBanner = protocol.build_runtime_banner({
      side = constants.SIDES.CLIENT,
      playSessionId = "play-001",
      runId = "cli-run-2",
    })
    release_manifest.attach_to_banner(tamperedBanner, constants.SIDES.CLIENT)
    tamperedBanner.buildTag = "legacy-build"
    local tamperedCheck = release_manifest.verify_banner_fields(tamperedBanner)
    assert.is_false(tamperedCheck.ok)
    assert.are.equal("build", tamperedCheck.mismatches[1].kind)
    local verdict = release_manifest.verify(serverBanner, tamperedBanner)
    assert.is_true(verdict.ok)

    local badManifest = deep_copy(serverBanner)
    badManifest.releaseManifest.catalog = "tampered-catalog"
    local badManifestCheck = release_manifest.verify_banner_fields(badManifest)
    assert.is_false(badManifestCheck.ok)
    local sawManifest = false
    for _, mismatch in ipairs(badManifestCheck.mismatches) do
      if mismatch.kind == "releaseManifest" then sawManifest = true end
    end
    assert.is_true(sawManifest)

    local badHandshake = deep_copy(serverBanner)
    badHandshake.releaseHandshake.versions.build = "tampered-build"
    local badHandshakeCheck = release_manifest.verify_banner_fields(badHandshake)
    assert.is_false(badHandshakeCheck.ok)

    local badFingerprint = deep_copy(serverBanner)
    badFingerprint.releaseFingerprint = "00000000"
    local badFingerprintCheck = release_manifest.verify_banner_fields(badFingerprint)
    assert.is_false(badFingerprintCheck.ok)
    local sawFingerprint = false
    for _, mismatch in ipairs(badFingerprintCheck.mismatches) do
      if mismatch.kind == "releaseFingerprint" then sawFingerprint = true end
    end
    assert.is_true(sawFingerprint)

    local missingHandshake = deep_copy(serverBanner)
    missingHandshake.releaseHandshake = nil
    local missingCheck = release_manifest.verify_banner_fields(missingHandshake)
    assert.is_false(missingCheck.ok)

    local unknownFormat = deep_copy(serverBanner)
    unknownFormat.releaseHandshake.schemaVersion = 999
    local unknownCheck = release_manifest.verify_banner_fields(unknownFormat)
    assert.is_false(unknownCheck.ok)
  end)
end)

describe("server.rules.profile_schema (M4-B1 关测开关与正式存档作用域)", function()
  it("主档格式版本直接引用 schema_compat 单一真源，不再绕发布清单或维护第二份数值", function()
    assert.are.equal(schema_compat.CURRENT_SCHEMA_VERSION, profile_schema.SCHEMA_VERSION)
    assert.are.equal(3, profile_schema.SCHEMA_VERSION)
    assert.are.equal("production", profile_schema.DEFAULT_TEST_GATE_MODE)
  end)

  it("默认、正式发布与未知模式下测试入口全部强制关闭且无空循环矩阵", function()
    local studioScope = profile_schema.resolve_storage_scope({ mode = "test", isStudio = true })
    local cases = {
      { label = "缺省", mode = nil, reason = profile_schema.TEST_GATE_REASONS.TEST_MODE_DISABLED },
      { label = "production", mode = "production", reason = profile_schema.TEST_GATE_REASONS.TEST_MODE_DISABLED },
      { label = "release", mode = "release", reason = profile_schema.TEST_GATE_REASONS.TEST_MODE_DISABLED },
      { label = "未知模式", mode = "whatever", reason = profile_schema.TEST_GATE_REASONS.UNKNOWN_MODE },
    }
    assert.are.equal(4, #cases)
    for _, case in ipairs(cases) do
      for _, isStudio in ipairs({ false, true }) do
        local gates = profile_schema.resolve_test_gates({
          mode = case.mode,
          isStudio = isStudio,
          storageScope = studioScope,
        })
        assert.is_false(gates.testEntriesEnabled, case.label)
        assert.is_false(gates.localBotEnabled, case.label)
        assert.is_nil(gates.faultInjectionEnabled, case.label)
        assert.is_nil(gates.observerModeEnabled, case.label)
        assert.is_nil(gates.legacyTestGatesOptIn, case.label)
        assert.are.equal(case.reason, gates.reason, case.label)
      end
    end
  end)

  it("测试门控只由显式 test、确认 Studio 与实际隔离作用域派生", function()
    local studioScope = profile_schema.resolve_storage_scope({ mode = "test", isStudio = true })
    local open = profile_schema.resolve_test_gates({
      mode = "test",
      isStudio = true,
      storageScope = studioScope,
    })
    assert.is_true(open.testEntriesEnabled)
    assert.is_true(open.localBotEnabled)
    assert.is_nil(open.faultInjectionEnabled)
    assert.is_nil(open.observerModeEnabled)
    assert.is_nil(open.legacyTestGatesOptIn)
    assert.is_false(open.productionScope)
    assert.is_nil(open.reason)

    local blockedCases = {
      {
        label = "确认非 Studio",
        isStudio = false,
        storageScope = studioScope,
        reason = profile_schema.TEST_GATE_REASONS.NOT_STUDIO,
      },
      {
        label = "宿主身份未知",
        isStudio = nil,
        storageScope = profile_schema.resolve_storage_scope({ mode = "test", isStudio = nil }),
        reason = profile_schema.TEST_GATE_REASONS.HOST_IDENTITY_UNKNOWN,
      },
      {
        label = "缺失作用域",
        isStudio = true,
        storageScope = nil,
        reason = profile_schema.TEST_GATE_REASONS.SCOPE_MISSING,
      },
      {
        label = "非法作用域",
        isStudio = true,
        storageScope = { production = false, environment = "studio_test", testScope = "" },
        reason = profile_schema.TEST_GATE_REASONS.SCOPE_INVALID,
      },
      {
        label = "正式作用域",
        isStudio = true,
        storageScope = { production = true, environment = "production", testScope = "production" },
        reason = profile_schema.TEST_GATE_REASONS.PRODUCTION_SCOPE,
      },
      {
        label = "正式 token 作用域",
        isStudio = true,
        storageScope = { production = false, environment = "production", testScope = "m0_test" },
        reason = profile_schema.TEST_GATE_REASONS.PRODUCTION_SCOPE,
      },
      {
        label = "production 标记与测试域字符串冲突",
        isStudio = true,
        storageScope = {
          production = true,
          environment = "studio_test",
          testScope = "m0_test",
        },
        reason = profile_schema.TEST_GATE_REASONS.PRODUCTION_SCOPE,
      },
      {
        label = "全局 token 作用域",
        isStudio = true,
        storageScope = { production = false, environment = "studio_test", testScope = "global" },
        reason = profile_schema.TEST_GATE_REASONS.PRODUCTION_SCOPE,
      },
    }
    assert.are.equal(8, #blockedCases)
    for _, case in ipairs(blockedCases) do
      local blocked = profile_schema.resolve_test_gates({
        mode = "test",
        isStudio = case.isStudio,
        storageScope = case.storageScope,
      })
      assert.is_false(blocked.testEntriesEnabled, case.label)
      assert.is_false(blocked.localBotEnabled, case.label)
      assert.is_nil(blocked.faultInjectionEnabled, case.label)
      assert.is_nil(blocked.observerModeEnabled, case.label)
      assert.is_nil(blocked.legacyTestGatesOptIn, case.label)
      assert.are.equal(case.reason, blocked.reason, case.label)
    end
  end)

  it("仅确认非 Studio 的正式/发布模式使用 production 作用域，未知宿主绝不回退正式档", function()
    local formal = profile_schema.resolve_storage_scope({ mode = "production", isStudio = false })
    assert.is_true(formal.production)
    assert.are.equal("production", formal.environment)
    assert.are.equal("production", formal.testScope)
    assert.are.equal("se_cannon100_m0_profiles", profile_schema.DEFAULT_DATASTORE_NAME)
    assert.is_nil(formal.reason)
    local defaultScope = profile_schema.resolve_storage_scope({ isStudio = false })
    assert.is_true(defaultScope.production)
    assert.are.equal("production", defaultScope.environment)
    local releaseScope = profile_schema.resolve_storage_scope({ mode = "release", isStudio = false })
    assert.is_true(releaseScope.production)

    local studio = profile_schema.resolve_storage_scope({ mode = "production", isStudio = true })
    assert.is_false(studio.production)
    assert.are.equal(profile_schema.DEFAULT_ENVIRONMENT, studio.environment)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, studio.testScope)
    local releaseStudio = profile_schema.resolve_storage_scope({ mode = "release", isStudio = true })
    assert.is_false(releaseStudio.production)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, releaseStudio.testScope)

    local serverTest = profile_schema.resolve_storage_scope({ mode = "test", isStudio = false })
    assert.is_false(serverTest.production)
    assert.are.equal("server_test", serverTest.environment)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, serverTest.testScope)

    local studioTest = profile_schema.resolve_storage_scope({ mode = "test", isStudio = true })
    assert.is_false(studioTest.production)
    assert.are.equal(profile_schema.DEFAULT_ENVIRONMENT, studioTest.environment)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, studioTest.testScope)

    local unknown = profile_schema.resolve_storage_scope({ mode = "production", isStudio = nil })
    assert.is_false(unknown.production)
    assert.are.equal(profile_schema.TEST_GATE_REASONS.HOST_IDENTITY_UNKNOWN, unknown.reason)
    assert.are.equal(profile_schema.SERVER_TEST_ENVIRONMENT, unknown.environment)
    assert.are.equal(profile_schema.DEFAULT_TEST_SCOPE, unknown.testScope)

    local unknownHostIdentity = profile_schema.resolve_storage_scope({
      mode = "release",
      hostIdentity = "unknown",
    })
    assert.is_false(unknownHostIdentity.production)
    assert.are.equal(profile_schema.TEST_GATE_REASONS.HOST_IDENTITY_UNKNOWN, unknownHostIdentity.reason)

    local unknownMode = profile_schema.resolve_storage_scope({ mode = "mystery", isStudio = false })
    assert.is_false(unknownMode.production)
    assert.are.equal(profile_schema.TEST_GATE_REASONS.UNKNOWN_MODE, unknownMode.reason)
  end)
end)
