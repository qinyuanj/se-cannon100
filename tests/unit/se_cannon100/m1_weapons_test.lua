local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")

describe("M1 开火快照", function()
  it("新档 6 磅炮使用霰弹，满程弧高 4，从实际释放起装填 6 秒", function()
    local shot = weapons.snapshot(ship_stats.resolve({}), "cannon", 12.5)
    assert.are.equal("cannon", shot.weapon)
    assert.are.same({ 14, 6, 1, 3 }, { shot.weaponId, shot.pounds, shot.ammoId, shot.count })
    assert.are.same({ 25, 20, 4 }, { shot.range, shot.speed, shot.arcHeight })
    assert.are.same({ 40, 3 }, { shot.damage, shot.radius })
    assert.are.same({ 12.5, 6, 18.5 }, { shot.firedAt, shot.cooldown, shot.readyAt })
  end)

  it("切换实心弹、换肤和学习 19 只影响下一轮，原弹与共享装填截止仍按开火时算", function()
    local profile = { level = 2, skills = { 10 }, ammoId = 1, skinKey = "skin_10" }
    local first = weapons.snapshot(ship_stats.resolve(profile), "cannon", 10)
    profile.ammoId = 2
    profile.skills[2] = 19
    local solid = weapons.snapshot(ship_stats.resolve(profile), "cannon", 16)
    profile.skinKey = nil
    local plain = weapons.snapshot(ship_stats.resolve(profile), "cannon", 21)
    assert.are.same({ 80, 1, 5, 26 }, { plain.damage, plain.radius, plain.cooldown, plain.readyAt })
    assert.are.same({ 2, 100, 1, 21 }, { solid.ammoId, solid.damage, solid.radius, solid.readyAt })
    assert.are.same({ 1, 40, 3, 16 }, { first.ammoId, first.damage, first.radius, first.readyAt })
    assert.are.same({ "skin_10", 1 }, { first.skinKey, first.hullTier })
    profile.skinKey = "skin_05"
    assert.are.equal(90, weapons.snapshot(ship_stats.resolve(profile), "cannon", 26).damage)
  end)

  it("咸鱼鱼雷独立计时，三种弹体以字符串标明弹种", function()
    local ship = ship_stats.resolve({})
    local fish = weapons.snapshot(ship, "torpedo", 15)
    assert.are.same({ "torpedo", "salted_fish", 20, 1 }, { fish.weapon, fish.ammo, fish.weaponId, fish.count })
    assert.are.same({ 60, 20, 0 }, { fish.range, fish.speed, fish.arcHeight })
    assert.are.same({ 100, 2.5, 10, 25 }, { fish.damage, fish.radius, fish.cooldown, fish.readyAt })
    assert.are.equal("grape", weapons.snapshot(ship, "cannon", 15).ammo)
    local solid = ship_stats.resolve({ ammoId = 2 })
    assert.are.equal("solid", weapons.snapshot(solid, "cannon", 15).ammo)
  end)

  it("鱼雷加速、填装和皮肤加成分别计入新发射，换装后仍能读取旧一轮", function()
    local profile = { level = 2, skills = { 1 }, skinKey = "skin_03" }
    local first = weapons.snapshot(ship_stats.resolve(profile), "torpedo", 2)
    profile.skills[2] = 6
    profile.skinKey = "skin_07"
    local fasterReload = weapons.snapshot(ship_stats.resolve(profile), "torpedo", 12)
    local fasterFish = weapons.snapshot(ship_stats.resolve({ level = 2, skills = { 10, 2 } }), "torpedo", 3)
    assert.are.same({ 120, 20, 21 }, { fasterReload.damage, fasterReload.speed, fasterReload.readyAt })
    assert.are.same({ 100, 22, 13 }, { fasterFish.damage, fasterFish.speed, fasterFish.readyAt })
    assert.are.same({ 110, 20, 12 }, { first.damage, first.speed, first.readyAt })
  end)

  it("未知武器与非法弹种不产生发射快照", function()
    local shot, reason = weapons.snapshot(ship_stats.resolve({}), "unknown", 10)
    assert.is_nil(shot)
    assert.are.equal("invalid_weapon", reason)
    local locked, ammoReason = weapons.snapshot(ship_stats.resolve({ ammoId = 99 }), "cannon", 10)
    assert.is_nil(locked)
    assert.are.equal("invalid_ammo", ammoReason)
  end)
end)
