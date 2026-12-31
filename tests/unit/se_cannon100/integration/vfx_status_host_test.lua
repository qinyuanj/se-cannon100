local hud_fixture = require("tests.support.combat_hud_fixture")
local ship_fixture = require("tests.support.ship_probe_fixture")
local constants = require("common.core.constants")
local catalog = require("common.assets.official_catalog")
local manifest = require("common.assets.migrated_manifest")
local ship_stats = require("common.domain.ship_stats")
local protocol = require("common.protocol.protocol")

local make_scene = hud_fixture.make_scene
local vec = ship_fixture.vector

local function visible_effects(s)
  local list = {}
  for _, node in ipairs(s.world:GetDescendants()) do
    if not node._destroyed and node.Visible and node.Kind == "EffectUnit" then
      list[#list + 1] = node
    end
  end
  return list
end

local function effects_by_uri(s, uri)
  local list = {}
  for _, node in ipairs(visible_effects(s)) do
    if node.EffectId == uri then list[#list + 1] = node end
  end
  return list
end

local function sound_count(s, uri)
  local count = 0
  for _, sound in ipairs(s.state.sounds) do
    if sound.uri == uri then count = count + 1 end
  end
  return count
end

local function last_sound(s, uri)
  for index = #s.state.sounds, 1, -1 do
    local sound = s.state.sounds[index]
    if sound.uri == uri then return sound end
  end
end

local function add_remote(s, objects, id, x, z, extra)
  if not objects[id] then
    local hull = s.world:CreateUnit("WorldUnit", {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. id,
      Position = vec(x, 0, z),
      ModelVisible = true,
    })
    hull.WorldPivot = ship_fixture.cframe(x, 0.7, z, 0)
  end
  local object = objects[id] or {
    kind = "ship", id = id, position = { x = x, y = 0, z = z },
    hp = 500, maxHp = 500, hullTier = 1,
  }
  for key, value in pairs(extra or {}) do object[key] = value end
  objects[id] = object
  return object
end

local function push_area(s, objects)
  s.hooks.onAreaChanged(s.runtime, objects, nil, true, true)
  s.tick(0.05)
end

describe("公域持续状态 3D 宿主表现与本地音效", function()
  it("本船点燃/损管/链弹挂物理船壳并叠加 dy，损管清除当帧熄灭、repairUntil 到期准时归池且 HUD 文字不变", function()
    local s = make_scene()
    s.hull.WorldPivot = ship_fixture.cframe(50, 0.7, 50, 0)
    local skew = catalog.get_entry("vfx_chain_slow").assetUri
    local igniteUri = catalog.get_entry("vfx_burn_dot").assetUri
    local repairUri = catalog.get_entry("vfx_damage_control_heal").assetUri
    local bounds = manifest.resolve_vfx_bounds("ship_lv1", {
      scaleMultiplier = 1,
      hullSize = ship_stats.hull(1, 0).size,
    })
    local span = math.max(bounds.waterlineSize.x, bounds.waterlineSize.z)
    local now = s.state.serverNow
    s.apply_combat({
      igniteStacks = 10, chainStacks = 2, repairUntil = now + 2,
      growth = { level = 1 },
    })
    s.tick(0.05)
    local ignite = assert(s.combatHud.vfx.shipVisuals.v1.statusFx.ignite)
    assert.are.equal(igniteUri, ignite.node.EffectId)
    assert.are.equal(s.hull, ignite.node.Parent)
    assert.is_near(1.05 + 0.7, ignite.node.PivotLocalOffset.y, 1e-6)
    assert.is_near(math.max(0.95, math.min(1.70, (1.05 + 0.06 * 10) / 1.5)), ignite.node.Scale.x, 1e-6)
    assert.is_true(ignite.node.IsMute)
    assert.are.equal(0, ignite.node.Volume)

    local chain = assert(s.combatHud.vfx.shipVisuals.v1.statusFx.chain)
    assert.are.equal(skew, chain.node.EffectId)
    assert.are.equal(s.hull, chain.node.Parent)
    assert.is_near(0.75 + 0.7, chain.node.PivotLocalOffset.y, 1e-6)
    assert.is_near(math.max(1.25, math.min(2.35, 1.60 * span / 7.42)), chain.node.Scale.x, 1e-6)
    assert.is_false(chain.node.IsMute)

    assert.is_nil(s.combatHud.vfx.shipVisuals.v1.statusFx.repair)
    assert.are.equal(2, s.combatHud.vfx:get_debug().statusEffectCount)
    local effects = s.combatHud.effectsLabel.Text
    assert.matches("点燃 10 层", effects, 1, true)
    assert.matches("减速 2 层", effects, 1, true)
    assert.matches("损管恢复中", effects, 1, true)

    s.apply_combat({ igniteStacks = 0, chainStacks = 0 })
    s.tick(0)
    assert.is_nil(s.combatHud.vfx.shipVisuals.v1.statusFx.ignite)
    assert.is_nil(s.combatHud.vfx.shipVisuals.v1.statusFx.chain)
    assert.are.equal(0, #effects_by_uri(s, igniteUri))
    assert.are.equal(0, #effects_by_uri(s, skew))
    assert.is_false(ignite.node.Visible)
    assert.are.equal(s.world, ignite.node.Parent)

    local untilNow = s.state.serverNow + 1
    s.apply_combat({ repairUntil = untilNow })
    s.tick(0.05)
    local repair = assert(s.combatHud.vfx.shipVisuals.v1.statusFx.repair)
    assert.are.equal(repairUri, repair.node.EffectId)
    assert.are.equal(s.hull, repair.node.Parent)
    assert.is_near(0.65 + 0.7, repair.node.PivotLocalOffset.y, 1e-6)
    assert.is_near(math.max(1.45, math.min(2.70, 1.85 * span / 7.42)), repair.node.Scale.x, 1e-6)
    s.tick(0.5)
    assert.are.equal(1, s.combatHud.vfx:get_debug().statusEffectCount)
    s.tick(0.6)
    assert.is_nil(s.combatHud.vfx.shipVisuals.v1.statusFx.repair)
    assert.are.equal(0, #effects_by_uri(s, repairUri))
    assert.are.equal(0, s.combatHud.vfx:get_debug().statusEffectCount)
  end)

  it("他船仅 40m 内挂载三类状态，离视/沉没/停局归池且总预算不超过 8", function()
    local s = make_scene()
    local objects = {}
    local igniteUri = catalog.get_entry("vfx_burn_dot").assetUri
    local repairUri = catalog.get_entry("vfx_damage_control_heal").assetUri
    local chainUri = catalog.get_entry("vfx_chain_slow").assetUri
    local now = s.state.serverNow
    add_remote(s, objects, "near", 80, 50, {
      igniteStacks = 2, repairUntil = now + 30,
    })
    add_remote(s, objects, "near2", 20, 50, { chainStacks = 1 })
    add_remote(s, objects, "far", 95, 50, { igniteStacks = 2, chainStacks = 1 })
    push_area(s, objects)
    local near = assert(s.combatHud.vfx.shipVisuals.near)
    local nearHull = assert(s.world:FindFirstChild(constants.SHIP_UNIT_NAME_PREFIX .. "near", true))
    local nearScale = near.scaleMultiplier or 1
    for _, kind in ipairs({ "ignite", "repair" }) do
      local item = assert(near.statusFx[kind])
      assert.are.equal(nearHull, item.node.Parent)
      assert.is_near(0.7, item.node.PivotLocalOffset.y - (kind == "ignite" and 1.05 or 0.65) * nearScale, 1e-6)
    end
    assert.are.equal(igniteUri, near.statusFx.ignite.node.EffectId)
    assert.are.equal(repairUri, near.statusFx.repair.node.EffectId)
    assert.are.equal(chainUri, s.combatHud.vfx.shipVisuals.near2.statusFx.chain.node.EffectId)
    local farVisual = assert(s.combatHud.vfx.shipVisuals.far)
    assert.is_nil(next(farVisual.statusFx or {}))

    objects.near2.skin, objects.near2.tenKillScaled = "skin_07", true
    push_area(s, objects)
    local near2 = assert(s.combatHud.vfx.shipVisuals.near2)
    local near2Chain = assert(near2.statusFx.chain)
    local near2Hull = assert(s.world:FindFirstChild(constants.SHIP_UNIT_NAME_PREFIX .. "near2", true))
    assert.are.equal(near2Hull, near2Chain.node.Parent)
    local near2Bounds = manifest.resolve_vfx_bounds(near2.vfxHullKey, {
      scaleMultiplier = near2.scaleMultiplier or 1,
      hullSize = ship_stats.hull(1, 0).size,
    })
    local near2Span = math.max(near2Bounds.waterlineSize.x, near2Bounds.waterlineSize.z)
    assert.is_near(math.max(1.25, math.min(2.35, 1.60 * near2Span / 7.42)),
      near2Chain.node.Scale.x, 1e-6)

    add_remote(s, objects, "near2", 20, 50, { chainStacks = 0 })
    push_area(s, objects)
    assert.are.equal(0, #effects_by_uri(s, chainUri))
    objects.near = nil
    push_area(s, objects)
    assert.are.equal(0, #effects_by_uri(s, igniteUri))
    assert.are.equal(0, #effects_by_uri(s, repairUri))

    add_remote(s, objects, "sinkme", 60, 50, { igniteStacks = 2 })
    push_area(s, objects)
    assert.is_true(#effects_by_uri(s, igniteUri) > 0)
    objects.sinkme.hp = 0
    push_area(s, objects)
    assert.are.equal(0, #effects_by_uri(s, igniteUri))
    assert.is_nil(s.combatHud.vfx.shipVisuals.sinkme)

    local stress = {}
    for index = 1, 10 do
      add_remote(s, stress, "s" .. index, 50 + index * 2, 50, { igniteStacks = 1 })
    end
    push_area(s, stress)
    assert.is_true(#effects_by_uri(s, igniteUri) <= 8)
    assert.is_true(s.combatHud.vfx:get_debug().statusEffectCount <= 8)
    s.hooks.onStop(s.runtime)
    assert.are.equal(0, #visible_effects(s))
  end)

  it("无畏撞击仅在船首接触点对本船或 35m 内近战船播微火花、浪涌与命中音效，不改结算数据", function()
    local s = make_scene()
    s.tick(0.05)
    local explosionUri = catalog.get_entry("vfx_hit_explosion").assetUri
    local splashUri = catalog.get_entry("vfx_water_splash").assetUri
    local hitSound = catalog.get_entry("sfx_cannon_hit").assetUri
    local contact = { x = 55, y = 0, z = 50 }
    s.hooks.onAreaRam(s.runtime, {
      { voyageId = "enemy", targetVoyageId = "v1", position = contact },
    })
    local sparks = effects_by_uri(s, explosionUri)
    local splashes = effects_by_uri(s, splashUri)
    assert.are.equal(1, #sparks)
    assert.are.equal(1, #splashes)
    local expectedSparks = {}
    for _, node in ipairs(sparks) do
      if (node.Position - vec(contact.x, contact.y, contact.z)).Magnitude < 1e-6 then
        expectedSparks[#expectedSparks + 1] = node
      end
    end
    assert.are.equal(1, #expectedSparks)
    assert.is_near(0.34, expectedSparks[1].Scale.x, 1e-6)
    assert.is_near(0.85, splashes[1].Scale.x, 1e-6)
    assert.are.equal(1, sound_count(s, hitSound))

    local before = #visible_effects(s)
    local soundsBefore = #s.state.sounds
    s.hooks.onAreaRam(s.runtime, {
      { voyageId = "farA", targetVoyageId = "farB", position = { x = 90, y = 0, z = 50 } },
    })
    assert.are.equal(before, #visible_effects(s))
    assert.are.equal(soundsBefore, #s.state.sounds)
    s.tick(1)
    s.hooks.onAreaRam(s.runtime, {
      { voyageId = "v1", targetVoyageId = "farC", position = { x = 100, y = 0, z = 100 } },
    })
    local selfSpark
    for _, node in ipairs(effects_by_uri(s, explosionUri)) do
      if (node.Position - vec(100, 0, 100)).Magnitude < 1e-6 then selfSpark = node end
    end
    assert.is_not_nil(selfSpark)
    assert.are.equal(2, sound_count(s, hitSound))
  end)

  it("升级/升阶与配件/商城确认到账播放本地音效 55，0.15s 内连续触发有效去抖", function()
    local s = make_scene()
    local levelUri = catalog.get_entry("sfx_level_up").assetUri
    local buyUri = catalog.get_entry("sfx_shop_purchase").assetUri
    s.apply_combat({ growth = { level = 1 } })
    assert.are.equal(0, sound_count(s, levelUri))
    s.apply_combat({ growth = { level = 2 } })
    assert.are.equal(1, sound_count(s, levelUri))
    assert.are.equal(55, last_sound(s, levelUri).volume)
    s.apply_combat({ growth = { level = 3 } })
    assert.are.equal(1, sound_count(s, levelUri))
    s.tick(0.1)
    s.apply_combat({ growth = { level = 4 } })
    assert.are.equal(1, sound_count(s, levelUri))
    s.tick(0.05)
    s.apply_combat({ growth = { level = 5 } })
    assert.are.equal(2, sound_count(s, levelUri))
    s.tick(0.2)
    s.apply_combat({ hullTier = 2 })
    assert.are.equal(3, sound_count(s, levelUri))
    assert.are.equal(55, last_sound(s, levelUri).volume)

    s.shopPanel:handle_weapon_receipt(s.runtime, {
      action = "purchase_ammo", accepted = true, ammoId = 2, operationId = "buy-1", snapshotVersion = 1,
    })
    assert.are.equal(1, sound_count(s, buyUri))
    assert.are.equal(55, last_sound(s, buyUri).volume)
    s.shopPanel:handle_weapon_receipt(s.runtime, {
      action = "purchase_ammo", accepted = true, ammoId = 3, operationId = "buy-2", snapshotVersion = 2,
    })
    assert.are.equal(1, sound_count(s, buyUri))
    s.tick(0.15)
    local function sync(version, items)
      s.hooks.onCustomMessage(s.runtime, protocol.build_shop_state_sync({
        entryId = "entry", connectionEpoch = 1, snapshotVersion = version,
        recoveryStatus = constants.RECOVERY_STATUS.READY, diamondBalance = 100,
        items = items,
      }))
    end
    sync(1, {
      { businessId = "auto_aim", rawId = "auto", catalogValid = true, owned = false, permanentLimit = 1 },
      { businessId = "diamond_100", rawId = "dia", catalogValid = true, creditedCount = 0, permanentLimit = 5 },
    })
    assert.are.equal(1, sound_count(s, buyUri))
    sync(2, {
      { businessId = "auto_aim", rawId = "auto", catalogValid = true, owned = true, permanentLimit = 1 },
      { businessId = "diamond_100", rawId = "dia", catalogValid = true, creditedCount = 0, permanentLimit = 5 },
    })
    assert.are.equal(2, sound_count(s, buyUri))
    s.tick(0.1)
    sync(3, {
      { businessId = "auto_aim", rawId = "auto", catalogValid = true, owned = true, permanentLimit = 1 },
      { businessId = "diamond_100", rawId = "dia", catalogValid = true, creditedCount = 1, permanentLimit = 5 },
    })
    assert.are.equal(2, sound_count(s, buyUri))
    s.tick(0.05)
    sync(4, {
      { businessId = "auto_aim", rawId = "auto", catalogValid = true, owned = true, permanentLimit = 1 },
      { businessId = "diamond_100", rawId = "dia", catalogValid = true, creditedCount = 2, permanentLimit = 5 },
    })
    assert.are.equal(3, sound_count(s, buyUri))
    assert.are.equal(55, last_sound(s, buyUri).volume)
  end)
end)
