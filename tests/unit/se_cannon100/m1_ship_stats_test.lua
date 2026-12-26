local ship_stats = require("common.m1.ship_stats")

describe("M1 战舰属性", function()
  it("新档以一级单桅帆船出港，满血 500、航速 10、单舷三炮一管鱼雷", function()
    local ship = ship_stats.resolve({})
    assert.are.equal(1, ship.level)
    assert.are.equal(1, ship.hullTier)
    assert.are.equal(500, ship.maxHp)
    assert.are.equal(10, ship.speed)
    assert.are.equal(3, ship.cannonCount)
    assert.are.equal(1, ship.torpedoCount)
  end)

  it("联调停在二级，仍可查询升级表各段和满级的击沉收益", function()
    assert.are.equal(2, ship_stats.M1_LEVEL_CAP)
    -- 《升级表》各拐点：进入本级的累计经验、本级所需、击沉经验、基础赏格和基础生命。
    for _, row in ipairs({
      { 1, 0, 100, 50, 60, 500 },
      { 2, 100, 150, 75, 70, 600 },
      { 11, 3250, 600, 300, 180, 1500 },
      { 16, 6750, 850, 425, 340, 2000 },
      { 18, 8500, 950, 475, 420, 2200 },
      { 20, 10450, 1100, 550, 500, 2400 },
      { 21, 11550, 1200, 600, 550, 2500 },
      { 31, 28050, 2200, 1100, 1050, 3500 },
      { 32, 30250, 0, 1150, 1100, 3600 },
    }) do
      local info = ship_stats.level_info(row[1])
      assert.are.same(row, { info.level, info.totalXp, info.xpToNext, info.killXp, info.baseBounty, info.baseHp })
    end
  end)

  it("受损时升到二级立即补 100 生命，保留单桅帆船的火力", function()
    local before = ship_stats.resolve({ skills = { 10 } })
    local after = ship_stats.resolve({ level = 2, skills = { 10 } })
    assert.are.equal(600, after.baseHp)
    assert.are.equal(600, after.maxHp)
    assert.are.equal(520, ship_stats.adjust_hp(420, before, after))
    assert.are.same({ 1, 3, 1 }, { after.hullTier, after.cannonCount, after.torpedoCount })
  end)

  it("只沿已学的连续升阶链开放七阶炮列和鱼雷管，跳过前置不升阶", function()
    local skills = {}
    for tier, row in ipairs({
      { 3, 1, 3, 1 }, { 4, 1, 4, 1 }, { 8, 1, 4, 2 }, { 10, 1, 5, 2 },
      { 10, 2, 5, 2 }, { 12, 2, 6, 2 }, { 18, 2, 6, 3 },
    }) do
      local ship = ship_stats.resolve({ level = 18, skills = skills })
      assert.are.equal(tier, ship.hullTier)
      assert.are.same(row, { ship.cannonCount, ship.torpedoCount, ship.columns, ship.decks })
      skills[tier] = 26 + tier
    end
    assert.are.equal(2, ship_stats.resolve({ level = 9, skills = { 27, 29 } }).hullTier)
    assert.are.equal(1, ship_stats.resolve({ level = 2, skills = { 27 } }).hullTier)
  end)

  it("舰体强化只取连续最高档，升级加基础生命，学强化补上限差额", function()
    local first = ship_stats.resolve({ skills = { 23 } })
    local second = ship_stats.resolve({ level = 2, skills = { 23 } })
    local enhanced = ship_stats.resolve({ level = 2, skills = { 23, 24 } })
    assert.are.equal(550, first.maxHp)
    assert.are.equal(660, second.maxHp)
    assert.are.equal(720, enhanced.maxHp)
    assert.are.equal(570, ship_stats.adjust_hp(470, first, second))
    assert.are.equal(630, ship_stats.adjust_hp(570, second, enhanced))
    assert.are.equal(600, ship_stats.resolve({ level = 2, skills = { 24 } }).maxHp)
  end)

  it("同阶换肤按比例保留受损血量，多次切换不刷血，航速随当前皮肤变化", function()
    local bare = ship_stats.resolve({})
    local sun = ship_stats.resolve({ skinKey = "skin_02" })
    local pearl = ship_stats.resolve({ skinKey = "skin_06" })
    assert.are.equal(600, sun.maxHp)
    assert.are.equal(12, pearl.speed)
    assert.are.equal(11, ship_stats.resolve({ skinKey = "skin_01" }).speed)
    local hp = 421
    for _ = 1, 10 do
      local changed = ship_stats.adjust_hp(hp, bare, sun)
      assert.is_near(505.2, changed, 1e-8)
      hp = ship_stats.adjust_hp(changed, sun, pearl)
    end
    assert.is_near(421, hp, 1e-8)
  end)

  it("按当前阶数启用已购船帆，装甲和皮肤生命先相加再强化", function()
    local equipment = { level = 3, sailId = 7, armorId = 10 }
    local single = ship_stats.resolve(equipment)
    assert.are.equal(10, single.speed)
    assert.are.equal(800, single.maxHp)
    equipment.skills = { 10, 19, 27 }
    assert.are.equal(13, ship_stats.resolve(equipment).speed)
    local full = ship_stats.resolve({
      level = 32, skills = { 23, 24, 25, 26, 27, 28, 29, 30, 31, 32 },
      sailId = 9, armorId = 13, skinKey = "skin_09",
    })
    assert.are.equal(20, full.speed)
    assert.are.equal(6450, full.maxHp)
  end)

  it("冲刺默认可用，撞击和损管按实际学习的技能及前置生效", function()
    local initial = ship_stats.resolve({})
    assert.are.same({ speedMultiplier = 2, duration = 5, cooldown = 30 }, initial.sprint)
    assert.is_nil(initial.ram)
    assert.is_nil(initial.repair)
    local ram = ship_stats.resolve({ skills = { 1 } }).ram
    assert.are.same({ damage = 200, selfDamage = 150, cooldown = 2 }, ram)
    assert.is_nil(ship_stats.resolve({ level = 2, skills = { 11, 15 } }).repair)
    local basic = ship_stats.resolve({ skills = { 10 } }).repair
    local stronger = ship_stats.resolve({ level = 2, skills = { 10, 11 } }).repair
    local faster = ship_stats.resolve({ level = 2, skills = { 10, 15 } }).repair
    assert.are.same({ heal = 10, ticks = 10, cooldown = 60 }, basic)
    assert.are.same({ heal = 15, ticks = 10, cooldown = 60 }, stronger)
    assert.are.same({ heal = 10, ticks = 10, cooldown = 53 }, faster)
  end)
end)
