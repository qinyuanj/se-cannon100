local hud_fixture = require("tests.support.combat_hud_fixture")
local ship_fixture = require("tests.support.ship_probe_fixture")
local ship_stats = require("common.domain.ship_stats")
local migrated_manifest = require("common.assets.migrated_manifest")

local vec = ship_fixture.vector
local make_scene = hud_fixture.make_scene

local function add_ship(s, id, x, z, extra)
  local object = {
    kind = "ship", id = id, position = { x = x, y = 0, z = z },
    hp = 500, maxHp = 500, hullTier = 1,
  }
  for key, value in pairs(extra or {}) do object[key] = value end
  s.hooks.onAreaChanged(s.runtime, { [id] = object }, nil)
  s.tick(0.05)
  return object
end

local function visible_effects(s)
  local list = {}
  for _, node in ipairs(s.world:GetDescendants()) do
    if not node._destroyed and node.Visible and node.Kind == "EffectUnit" then
      list[#list + 1] = node
    end
  end
  return list
end

local function effects_at(s, position, pattern)
  local list = {}
  for _, node in ipairs(visible_effects(s)) do
    if node.Name:match(pattern)
      and (node.Position - vec(position.x, position.y, position.z)).Magnitude < 1e-6 then
      list[#list + 1] = node
    end
  end
  return list
end

local function fire_hit(s, fields)
  s.serial = (s.serial or 0) + 1
  local hit = {
    salvoId = fields.salvoId or ("surface-" .. tostring(s.serial)),
    shotIndex = 1,
    position = fields.position,
    radius = fields.radius or 3,
  }
  for key, value in pairs(fields) do
    if key ~= "salvoId" and key ~= "shotIndex" then hit[key] = value end
  end
  s.combatHud.vfx:impact(hit, s.state.serverNow)
  return hit
end

local function stats(s)
  local source = s.combatHud:get_debug_snapshot().vfx.stats
  local result = {}
  for key, value in pairs(source) do result[key] = value end
  return result
end

describe("战斗特效宿主表面分流", function()
  it("ship/chest/terrain 均走纯火球 1405，淘汰 1288 且岛礁与宝箱不落水", function()
    local s = make_scene()
    add_ship(s, "ally", 10, 10)
    local before = stats(s)
    fire_hit(s, {
      surface = "ship", targetVoyageId = "ally", hp = 460, voyageId = "v1",
      position = { x = 10, y = 1, z = 10 }, radius = 9, ammo = "solid",
    })
    local shipFx = effects_at(s, { x = 10, y = 1, z = 10 }, "^fx_hit_explosion")
    assert.are.equal(1, #shipFx)
    assert.are.equal("official://effect/1405", shipFx[1].EffectId)
    assert.is_near(0.95, shipFx[1].Scale.x, 1e-6)
    assert.is_true(stats(s).impacts > before.impacts)
    for _, node in ipairs(visible_effects(s)) do
      assert.are_not.equal("official://effect/1288", node.EffectId)
    end

    s.tick(0.2)
    before = stats(s)
    fire_hit(s, {
      surface = "chest", voyageId = "v1", position = { x = 150, y = 1.2, z = 150 }, radius = 3,
    })
    local chestFx = effects_at(s, { x = 150, y = 1.2, z = 150 }, "^fx_hit_explosion")
    assert.are.equal(1, #chestFx)
    assert.are.equal("official://effect/1405", chestFx[1].EffectId)
    assert.is_near(0.58 + 0.14 * math.sqrt(3), chestFx[1].Scale.x, 1e-6)
    assert.are.equal(before.waterSplashes, stats(s).waterSplashes)
    assert.are.equal(0, #effects_at(s, { x = 150, y = 1.2, z = 150 }, "^fx_surface_hit"))

    s.tick(0.2)
    before = stats(s)
    fire_hit(s, {
      surface = "terrain", voyageId = "v1", position = { x = 9, y = 0.5, z = 8 }, radius = 3,
    })
    local terrainFx = effects_at(s, { x = 9, y = 0.5, z = 8 }, "^fx_hit_explosion")
    assert.are.equal(1, #terrainFx)
    assert.are.equal("official://effect/1405", terrainFx[1].EffectId)
    assert.is_near(0.22, terrainFx[1].Scale.x, 1e-6)
    assert.are.equal(before.waterSplashes, stats(s).waterSplashes)
    assert.are.equal(0, #effects_at(s, { x = 9, y = 0.5, z = 8 }, "^fx_surface_hit"))
  end)

  it("shield 在受击舰水线跨度上播 3290 波纹并同船 150ms 合并，75m 外剔除且禁播水花", function()
    local s = make_scene()
    add_ship(s, "ally", 10, 10)
    local visual = assert(s.combatHud.vfx.shipVisuals.ally)
    local bounds = migrated_manifest.resolve_vfx_bounds(visual.vfxHullKey, {
      scaleMultiplier = visual.scaleMultiplier or 1,
      hullSize = ship_stats.hull(visual.hullTier or 1, 0).size,
    })
    local span = math.max(bounds.waterlineSize.x, bounds.waterlineSize.z)
    local expected = math.max(1.50, math.min(3.10, 1.95 * span / 7.42))
    local before = stats(s)
    local floatsBefore = s.combatHud:get_debug_snapshot().vfx.activeFloatCount
    fire_hit(s, {
      surface = "shield", shieldedVoyageId = "ally", voyageId = "v1",
      position = { x = 10, y = 1, z = 10 }, radius = 1,
    })
    local ripples = effects_at(s, { x = 10, y = 1, z = 10 }, "^fx_shield_ripple")
    assert.are.equal(1, #ripples)
    assert.are.equal("official://effect/3290", ripples[1].EffectId)
    assert.is_near(expected, ripples[1].Scale.x, 1e-6)
    assert.are.equal(before.shieldRipples + 1, stats(s).shieldRipples)
    assert.are.equal(before.waterSplashes, stats(s).waterSplashes)
    assert.are.equal(floatsBefore, s.combatHud:get_debug_snapshot().vfx.activeFloatCount)

    s.tick(0.05)
    fire_hit(s, {
      surface = "shield", shieldedVoyageId = "ally", voyageId = "v1",
      position = { x = 10, y = 1, z = 10 }, radius = 1,
    })
    assert.are.equal(1, #effects_at(s, { x = 10, y = 1, z = 10 }, "^fx_shield_ripple"))
    assert.are.equal(before.shieldRipples + 1, stats(s).shieldRipples)

    s.tick(0.2)
    fire_hit(s, {
      surface = "shield", shieldedVoyageId = "ally", voyageId = "v1",
      position = { x = 10, y = 1, z = 10 }, radius = 1,
    })
    assert.are.equal(before.shieldRipples + 2, stats(s).shieldRipples)

    local beforeFar = stats(s).shieldRipples
    fire_hit(s, {
      surface = "shield", shieldedVoyageId = "farAlly", voyageId = "enemy",
      position = { x = 200, y = 1, z = 50 }, radius = 1,
    })
    assert.are.equal(beforeFar, stats(s).shieldRipples)
    assert.are.equal(before.waterSplashes, stats(s).waterSplashes)
  end)

  it("gate 港门拦截复用小波纹 3290、相对尺度 0.95 且同港门 150ms 合并并禁播水花", function()
    local s = make_scene()
    local before = stats(s)
    fire_hit(s, {
      surface = "gate", voyageId = "v1", position = { x = 170, y = 0.5, z = 18.5 }, radius = 3,
    })
    local gateFx = effects_at(s, { x = 170, y = 0.5, z = 18.5 }, "^fx_shield_ripple")
    assert.are.equal(1, #gateFx)
    assert.are.equal("official://effect/3290", gateFx[1].EffectId)
    assert.is_near(0.95, gateFx[1].Scale.x, 1e-6)
    assert.are.equal(before.waterSplashes, stats(s).waterSplashes)
    assert.are.equal(before.shieldRipples, stats(s).shieldRipples)
    assert.are.equal(0, #effects_at(s, { x = 170, y = 0.5, z = 18.5 }, "^fx_surface_hit"))

    s.tick(0.05)
    local beforeMerge = #visible_effects(s)
    fire_hit(s, {
      surface = "gate", voyageId = "v1", position = { x = 169, y = 0.5, z = 17.5 }, radius = 3,
    })
    assert.are.equal(beforeMerge, #visible_effects(s))
    s.tick(0.2)
    fire_hit(s, {
      surface = "gate", voyageId = "v1", position = { x = 169, y = 0.5, z = 17.5 }, radius = 3,
    })
    assert.are.equal(1, #effects_at(s, { x = 169, y = 0.5, z = 17.5 }, "^fx_shield_ripple"))
    assert.are.equal(before.waterSplashes, stats(s).waterSplashes)
  end)

  it("water 走 2638 水花：本船 18 发同窗 <=3 簇，他船 4m 网格去重且 60m 外剔除，boundary 零特效", function()
    local s = make_scene()
    local before = stats(s)
    for index = 1, 18 do
      fire_hit(s, {
        surface = "water", voyageId = "v1", radius = 1,
        position = { x = 20 + index * 0.1, y = 0, z = 20 },
      })
    end
    local splashes = visible_effects(s)
    local water = {}
    for _, node in ipairs(splashes) do
      if node.Name:match("^fx_surface_hit") then water[#water + 1] = node end
    end
    assert.is_true(#water <= 3)
    assert.is_true(#water >= 1)
    for _, node in ipairs(water) do
      assert.are.equal("official://effect/2638", node.EffectId)
    end
    assert.are.equal(before.waterSplashes + #water, stats(s).waterSplashes)

    local other = make_scene()
    local otherBefore = stats(other)
    fire_hit(other, {
      surface = "water", voyageId = "enemy", radius = 1, position = { x = 80, y = 0, z = 50 },
    })
    assert.are.equal(otherBefore.waterSplashes + 1, stats(other).waterSplashes)
    other.tick(0.05)
    fire_hit(other, {
      surface = "water", voyageId = "enemy", radius = 1, position = { x = 81, y = 0, z = 51 },
    })
    assert.are.equal(otherBefore.waterSplashes + 1, stats(other).waterSplashes)
    fire_hit(other, {
      surface = "water", voyageId = "enemy", radius = 1, position = { x = 120, y = 0, z = 50 },
    })
    assert.are.equal(otherBefore.waterSplashes + 1, stats(other).waterSplashes)
    for _, node in ipairs(visible_effects(other)) do
      if node.Name:match("^fx_surface_hit") then
        assert.are.equal("official://effect/2638", node.EffectId)
        assert.is_near(50, node.Position.z, 1e-6)
      end
    end

    local boundary = make_scene()
    local boundaryBefore = stats(boundary)
    local effectsBefore = #visible_effects(boundary)
    fire_hit(boundary, {
      surface = "boundary", voyageId = "v1", radius = 3, position = { x = 10, y = 0, z = 10 },
    })
    assert.are.equal(effectsBefore, #visible_effects(boundary))
    assert.are.equal(boundaryBefore.waterSplashes, stats(boundary).waterSplashes)
    assert.are.equal(boundaryBefore.impacts, stats(boundary).impacts)
  end)

  it("旧报文省略 surface 安全降级：有目标播 1405、无目标播 2638、持盾目标仍播 3290 且飘字零回归", function()
    local s = make_scene()
    add_ship(s, "ally", 10, 10)
    local before = stats(s)
    fire_hit(s, {
      targetVoyageId = "ally", hp = 460, voyageId = "v1",
      position = { x = 10, y = 1, z = 10 }, radius = 3,
    })
    s.tick(0.01)
    local legacyHit = effects_at(s, { x = 10, y = 1, z = 10 }, "^fx_hit_explosion")
    assert.are.equal(1, #legacyHit)
    assert.are.equal("official://effect/1405", legacyHit[1].EffectId)
    assert.is_true(stats(s).impacts > before.impacts)
    local labels = hud_fixture.damage_labels(s.state)
    assert.are.equal(1, #labels)
    assert.are.equal("-40", labels[1].Text)

    s.tick(0.2)
    fire_hit(s, {
      voyageId = "v1", position = { x = 2, y = 0, z = 3 }, radius = 3,
    })
    local legacySplash = effects_at(s, { x = 2, y = 0, z = 3 }, "^fx_surface_hit")
    assert.are.equal(1, #legacySplash)
    assert.are.equal("official://effect/2638", legacySplash[1].EffectId)

    s.tick(0.2)
    local shieldShip = add_ship(s, "shielded", 12, 10, { shieldUntil = s.state.serverNow + 5 })
    local rippleBefore = stats(s).shieldRipples
    local floatBefore = #hud_fixture.damage_labels(s.state)
    fire_hit(s, {
      targetVoyageId = "shielded", hp = 500, voyageId = "v1",
      position = { x = shieldShip.position.x, y = 1, z = shieldShip.position.z }, radius = 3,
    })
    assert.is_true(stats(s).shieldRipples > rippleBefore)
    assert.are.equal(floatBefore, #hud_fixture.damage_labels(s.state))
  end)

  it("经区域命中钩子投递 shield 表面时只播 3290 波纹，不落水且不生成伤害飘字", function()
    local s = make_scene()
    local ally = add_ship(s, "ally", 10, 10)
    local before = stats(s)
    local hit = {
      salvoId = "hookShield", shotIndex = 1, surface = "shield",
      shieldedVoyageId = "ally", voyageId = "v1",
      position = { x = 10, y = 1, z = 10 }, radius = 1,
    }
    s.hooks.onAreaChanged(s.runtime, { ally = ally }, hit)
    s.tick(0.01)
    local ripple = effects_at(s, { x = 10, y = 1, z = 10 }, "^fx_shield_ripple")
    assert.are.equal(1, #ripple)
    assert.are.equal("official://effect/3290", ripple[1].EffectId)
    assert.are.equal(before.shieldRipples + 1, stats(s).shieldRipples)
    assert.are.equal(before.waterSplashes, stats(s).waterSplashes)
    assert.are.equal(0, #hud_fixture.damage_labels(s.state))
    assert.are.equal(500, ally.hp)
  end)
end)
