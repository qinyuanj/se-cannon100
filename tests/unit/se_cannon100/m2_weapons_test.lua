local m1_ship_stats = require("common.m1.ship_stats")
local m1_weapons = require("common.m1.weapons")
local ship_stats = require("common.m2.ship_stats")
local weapons = require("common.m2.weapons")

local function resolve_with(overrides)
  local profile = {
    level = overrides.level or 1,
    skills = overrides.skills or {},
    owned = overrides.owned,
    ammoId = overrides.ammoId or 1,
    cannonId = overrides.cannonId,
    torpedoId = overrides.torpedoId,
    skinKey = overrides.skinKey,
  }
  return ship_stats.resolve(profile)
end

describe("M2 武器数值与皮肤修正", function()
  it("五弹六炮 30 组单发直伤、半径、射程与弹速逐格精确匹配", function()
    local expectedDamage = {
      { 40, 80, 30, 70, 80 },
      { 48, 96, 36, 84, 96 },
      { 56, 112, 42, 98, 112 },
      { 64, 128, 48, 112, 128 },
      { 72, 144, 54, 126, 144 },
      { 80, 160, 60, 140, 160 },
    }
    local radii = { 3, 1, 1.5, 2, 1.5 }
    local ammoKeys = { "grape", "solid", "chain", "explosive", "incendiary" }
    local cannonIds = { 14, 15, 16, 17, 18, 19 }
    local pounds = { 6, 12, 18, 24, 32, 48 }
    local ranges = { 25, 30, 35, 40, 45, 50 }
    local speeds = { 20, 24, 28, 32, 36, 40 }
    for tier = 1, 6 do
      for ammoId = 1, 5 do
        local cannonId = cannonIds[tier]
        local ship = resolve_with({ cannonId = cannonId, ammoId = ammoId })
        local shot, reason = weapons.snapshot(ship, "cannon", 7)
        assert.is_nil(reason)
        assert.are.equal(expectedDamage[tier][ammoId], shot.damage)
        assert.are.equal(expectedDamage[tier][ammoId], weapons.direct_damage(cannonId, ammoId))
        assert.are.equal(cannonId, shot.weaponId)
        assert.are.equal(pounds[tier], shot.pounds)
        assert.are.equal(ammoKeys[ammoId], shot.ammo)
        assert.are.equal(ammoId, shot.ammoId)
        assert.are.equal(radii[ammoId], shot.radius)
        assert.are.equal(ranges[tier], shot.range)
        assert.are.equal(speeds[tier], shot.speed)
        assert.is_near(1.25, shot.range / shot.speed, 1e-9)
        assert.are.equal(6, shot.cooldown)
        assert.are.equal(13, shot.readyAt)
        assert.are.equal(3, shot.count)
      end
    end
    assert.is_nil(weapons.direct_damage(20, 1))
    assert.is_nil(weapons.direct_damage(14, 6))
  end)

  it("M1 入口保留二级标识和弹种 1、2 限制，M2 快照放行五弹且低阶共享同一结果", function()
    assert.are.equal(2, m1_ship_stats.M1_LEVEL_CAP)
    for _, ammoId in ipairs({ 3, 4, 5 }) do
      local shot, reason = m1_weapons.snapshot(resolve_with({ ammoId = ammoId }), "cannon", 1)
      assert.is_nil(shot)
      assert.are.equal("invalid_ammo", reason)
      assert.is_not_nil(weapons.snapshot(resolve_with({ ammoId = ammoId }), "cannon", 1))
    end
    for _, ammoId in ipairs({ 1, 2 }) do
      assert.are.same(
        m1_weapons.snapshot(resolve_with({ ammoId = ammoId }), "cannon", 5),
        weapons.snapshot(resolve_with({ ammoId = ammoId }), "cannon", 5)
      )
    end
  end)

  it("实心弹皮肤先加基础再乘倍率，鱼雷、点燃与航速皮肤各自独立生效", function()
    assert.are.equal(180, weapons.direct_damage(19, 2, "skin_05"))
    assert.are.equal(200, weapons.direct_damage(19, 2, "skin_10"))
    assert.are.equal(80, weapons.direct_damage(19, 1, "skin_10"))
    assert.are.equal(160, weapons.direct_damage(19, 5, "skin_08"))
    assert.are.equal(15, weapons.ignite_tick_damage("skin_04"))
    assert.are.equal(25, weapons.ignite_tick_damage("skin_08"))
    assert.are.equal(5, weapons.ignite_tick_damage("skin_05"))
    local burningShot = weapons.snapshot(resolve_with({
      cannonId = 19, ammoId = 5, skinKey = "skin_08",
    }), "cannon", 0)
    assert.are.equal(410, burningShot.damage + weapons.ignite_tick_damage("skin_08") * 10)

    assert.are.equal(11, ship_stats.resolve({ skinKey = "skin_01" }).speed)
    assert.are.equal(12, ship_stats.resolve({ skinKey = "skin_06" }).speed)
    assert.are.equal(600, ship_stats.resolve({ skinKey = "skin_02" }).maxHp)
    assert.are.equal(700, ship_stats.resolve({ skinKey = "skin_09" }).maxHp)
    assert.are.equal(110, weapons.snapshot(resolve_with({ skinKey = "skin_03" }), "torpedo", 0).damage)
    assert.are.equal(120, weapons.snapshot(resolve_with({ skinKey = "skin_07" }), "torpedo", 0).damage)
    assert.are.equal(100, weapons.snapshot(resolve_with({ skinKey = "skin_05" }), "torpedo", 0).damage)
  end)

  it("鱼雷加速与填装只取连续最高档且受最低等级约束，跳级学习不越档", function()
    local speedSkills = { { 2 }, { 2, 3 }, { 2, 3, 4 }, { 2, 3, 4, 5 } }
    local expectedSpeeds = { 22, 24, 26, 28 }
    for rank = 1, 4 do
      local shot = weapons.snapshot(resolve_with({ level = 5, skills = speedSkills[rank] }), "torpedo", 0)
      assert.are.equal(expectedSpeeds[rank], shot.speed)
    end
    assert.are.equal(22, weapons.snapshot(resolve_with({ level = 5, skills = { 2, 4 } }), "torpedo", 0).speed)
    assert.are.equal(22, weapons.snapshot(resolve_with({ level = 2, skills = { 2, 3 } }), "torpedo", 0).speed)

    local reloadSkills = { { 6 }, { 6, 7 }, { 6, 7, 8 }, { 6, 7, 8, 9 } }
    local expectedCooldowns = { 9, 8, 7, 6 }
    for rank = 1, 4 do
      local shot = weapons.snapshot(resolve_with({ level = 5, skills = reloadSkills[rank] }), "torpedo", 3)
      assert.are.equal(expectedCooldowns[rank], shot.cooldown)
      assert.are.equal(3 + expectedCooldowns[rank], shot.readyAt)
    end
    assert.are.equal(9, weapons.snapshot(resolve_with({ level = 2, skills = { 6, 7 } }), "torpedo", 0).cooldown)
  end)

  it("五至七阶双发鱼雷，虎鲸配四档加速填装与皮肤达到速度 36、冷却 6、双中 640", function()
    for tier = 1, 7 do
      local shot = weapons.snapshot({
        hullTier = tier, torpedoCount = ship_stats.torpedo_count(tier), level = 1, learned = {},
        torpedoId = 20, ammoId = 1,
      }, "torpedo", 0)
      assert.are.equal(tier >= 5 and 2 or 1, shot.count)
    end

    local ship = resolve_with({
      level = 12,
      skills = { 2, 3, 4, 5, 6, 7, 8, 9, 27, 28, 29, 30 },
      torpedoId = 24,
      skinKey = "skin_07",
    })
    assert.are.equal(5, ship.hullTier)
    local shot = weapons.snapshot(ship, "torpedo", 10)
    assert.are.same({ "torpedo", 24, "tiger_whale", 2 }, { shot.weapon, shot.weaponId, shot.ammo, shot.count })
    assert.are.same({ 36, 6, 16, 320, 640 }, { shot.speed, shot.cooldown, shot.readyAt, shot.damage, shot.damage * shot.count })
  end)

  it("炮弹五档装填由 6 降到 2 秒，五种弹共用装填且不受弹种切换重置", function()
    local chains = { { 19 }, { 19, 20 }, { 19, 20, 21 }, { 19, 20, 21, 22 } }
    local cooldowns = { 5, 4, 3, 2 }
    for rank = 1, 4 do
      for ammoId = 1, 5 do
        local shot = weapons.snapshot(resolve_with({
          level = 5, skills = chains[rank], cannonId = 19, ammoId = ammoId,
        }), "cannon", 20)
        assert.are.equal(cooldowns[rank], shot.cooldown)
        assert.are.equal(20 + cooldowns[rank], shot.readyAt)
      end
    end
    assert.are.equal(5, weapons.snapshot(resolve_with({ level = 5, skills = { 19, 21 } }), "cannon", 0).cooldown)
  end)

  it("损管强化与特训分支独立取最高连续档，缺前置 10 时损管不生效", function()
    assert.is_nil(ship_stats.resolve({ level = 5, skills = { 11, 15 } }).repair)
    local cases = {
      { { 10 }, 10, 60 },
      { { 10, 11, 12, 13, 14 }, 30, 60 },
      { { 10, 15, 16, 17, 18 }, 10, 30 },
      { { 10, 11, 12, 15, 16, 17 }, 20, 38 },
      { { 10, 11, 13, 15 }, 15, 53 },
    }
    for _, row in ipairs(cases) do
      assert.are.same({ heal = row[2], ticks = 10, cooldown = row[3] }, ship_stats.resolve({
        level = 5, skills = row[1],
      }).repair)
    end
  end)

  it("结构化主档 growth 与 equipment 和 M1 扁平输入共用同一计算且锁定发射快照", function()
    local structured = ship_stats.resolve({
      growth = { level = 12, xpQuarters = 0, skills = { 2, 3, 19, 20, 27, 28, 29 }, choices = {} },
      equipment = { owned = { 1, 6, 14, 20, 15, 16 }, ammoId = 2 },
      skinKey = "skin_05",
    })
    local legacy = ship_stats.resolve({
      level = 12, skills = { 2, 3, 19, 20, 27, 28, 29 }, ammoId = 2, cannonId = 16,
      torpedoId = 20, skinKey = "skin_05",
    })
    assert.are.same(legacy, structured)
    local fired = weapons.snapshot(structured, "cannon", 1)
    local beforeDamage = fired.damage
    structured.ammoId = 1
    assert.are.equal(beforeDamage, fired.damage)
    assert.are.equal(2, fired.ammoId)
  end)
end)
