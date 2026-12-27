local growth = require("common.m2.growth")
local equipment = require("common.m2.equipment")
local ship_stats = require("common.m2.ship_stats")
local m1_ship_stats = require("common.m1.ship_stats")

local function first_index(minimum)
  return minimum
end

local function contains(values, target)
  for _, value in ipairs(values) do
    if value == target then
      return true
    end
  end
  return false
end

local function all_ids(maximum)
  local result = {}
  for id = 1, maximum do result[id] = id end
  return result
end

local function assert_dense_sorted(values)
  local count = 0
  for key in pairs(values) do
    assert.is_true(math.type(key) == "integer" and key >= 1)
    count = count + 1
  end
  assert.are.equal(count, #values)
  for index = 1, #values do
    local value = values[index]
    assert.is_true(math.type(value) == "integer" and value >= 1 and value <= 28)
    if index > 1 then
      assert.is_true(values[index - 1] < value)
    end
  end
end

describe("M2 28 件配件与整船属性", function()
  it("六类价格、买齐小计与默认持有精确匹配", function()
    assert.are.same({ owned = { 1, 6, 14, 20 }, ammoId = 1 }, equipment.new())
    local expected = {
      { 1, 5, 1500 }, { 6, 9, 4300 }, { 10, 13, 6600 },
      { 14, 19, 8070 }, { 20, 24, 5325 }, { 25, 28, 13300 },
    }
    local total = 0
    for _, row in ipairs(expected) do
      local subtotal = 0
      for id = row[1], row[2] do
        subtotal = subtotal + equipment.item_info(id).price
      end
      assert.are.equal(row[3], subtotal)
      total = total + subtotal
    end
    assert.are.equal(39095, total)
  end)

  it("全量购买六类合计扣 39095 万贝里，owned 始终为升序稠密编号序列", function()
    local value = { level = 18, skills = { 1, 27, 28, 29, 30, 31 } }
    local current = equipment.new()
    local balance, totalSpent = 39095, 0
    for id = 1, 28 do
      if not equipment.is_owned(current.owned, id) then
        local before = current
        local result = equipment.purchase(current, id, value, balance)
        assert.is_true(result.ok, result.reason)
        totalSpent = totalSpent + result.spent
        balance = result.balance
        assert.are_not.equal(before, result.equipment)
        assert_dense_sorted(result.equipment.owned)
        current = result.equipment
      end
    end
    assert.are.equal(39095, totalSpent)
    assert.are.equal(0, balance)
    assert.are.same(all_ids(28), current.owned)
    assert.are.equal(1, current.ammoId)
    assert.are.equal("already_owned", equipment.purchase(current, 19, value, 0).reason)
  end)

  it("跨档直购只补缺失档位：48 磅炮扣 8070，已持 18 磅炮补扣 7800", function()
    local initial = equipment.new()
    local direct = equipment.purchase(initial, 19, { level = 1, skills = {} }, 8070)
    assert.is_true(direct.ok)
    assert.are.equal(8070, direct.spent)
    assert.are.equal(0, direct.balance)
    assert.are.same({ 15, 16, 17, 18, 19 }, direct.added)
    assert.are.same({ 1, 6, 14, 15, 16, 17, 18, 19, 20 }, direct.equipment.owned)
    assert.are.same({ 1, 6, 14, 20 }, initial.owned)

    local with18 = equipment.purchase(initial, 16, { level = 1, skills = {} }, 8070)
    assert.is_true(with18.ok)
    assert.are.equal(270, with18.spent)
    local second = equipment.purchase(with18.equipment, 19, { level = 1, skills = {} }, 7800)
    assert.is_true(second.ok)
    assert.are.equal(7800, second.spent)
    assert.are.same({ 17, 18, 19 }, second.added)
    assert.are.equal(0, second.balance)
    assert.are.equal("insufficient_balance", equipment.purchase(initial, 19, { level = 1, skills = {} }, 8069).reason)
    assert.are.equal("hull_tier_required", equipment.purchase(initial, 7, { level = 1, skills = {} }, 300).reason)
    assert.are.equal("invalid_owned", equipment.quote({ owned = { [1] = 1, [3] = 6 }, ammoId = 1 }, 7, nil, 300).reason)

    local hullFour = { level = 9, skills = { 27, 28, 29 } }
    local sailPartial = equipment.purchase({ owned = { 1, 6, 14, 20 }, ammoId = 1 }, 8, hullFour, 1300)
    assert.is_true(sailPartial.ok)
    assert.are.equal(1300, sailPartial.spent)
    assert.are.same({ 7, 8 }, sailPartial.added)
  end)

  it("船帆与装甲按最高生效档和可用桅杆累计，四桅直购后航速从 10 到 20", function()
    local value = { level = 18, skills = { 27, 28, 29, 30, 31 } }
    local bought = equipment.purchase(equipment.new(), 9, value, 4300)
    assert.is_true(bought.ok)
    assert.are.equal(4300, bought.spent)
    assert.are.same({ 7, 8, 9 }, bought.added)
    local ship = ship_stats.resolve({ growth = value, equipment = bought.equipment })
    assert.are.equal(6, ship.hullTier)
    assert.are.equal(9, ship.sailId)
    assert.are.equal(20, ship.speed)
    local sunny = ship_stats.resolve({ growth = value, equipment = bought.equipment, skinKey = "skin_02" })
    assert.are.equal(2300, sunny.maxHp)
    assert.are.equal(20, sunny.speed)
  end)

  it("装甲、火炮、鱼雷取已购最高档，换弹种必须已拥有且手动切换", function()
    local value = { level = 18, skills = {} }
    local current = equipment.purchase(equipment.new(), 13, value, 6600).equipment
    current = equipment.purchase(current, 19, value, 8070).equipment
    current = equipment.purchase(current, 24, value, 5325).equipment
    local ship = ship_stats.resolve({ growth = value, equipment = current })
    assert.are.equal(13, ship.armorId)
    assert.are.equal(500, ship.armorHp)
    assert.are.equal(19, ship.cannonId)
    assert.are.equal(24, ship.torpedoId)

    assert.are.equal("ammo_not_owned", equipment.select_ammo(current, 2).reason)
    local bought = equipment.purchase(current, 2, value, 100)
    assert.are.equal(1, bought.equipment.ammoId)
    local selected = equipment.select_ammo(bought.equipment, 2)
    assert.is_true(selected.ok)
    assert.are.equal(2, selected.equipment.ammoId)
    assert.are.equal(2, ship_stats.resolve({ growth = value, equipment = selected.equipment }).ammoId)
  end)

  it("320 买前桅花 300 剩 20，降级停用、重选 27 自动恢复且不再扣款", function()
    local value = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} }
    local current = equipment.new()
    local balance = 320
    assert.are.equal(10, ship_stats.resolve({ growth = value, equipment = current }).speed)

    value = growth.grant_xp(value, 150 * 4, first_index).growth
    assert.is_true(contains(value.choices, 27))
    value = growth.choose(value, 27, first_index).growth
    local bought = equipment.purchase(current, 7, value, balance)
    assert.is_true(bought.ok)
    current = bought.equipment
    balance = bought.balance
    assert.are.equal(300, bought.spent)
    assert.are.equal(20, balance)
    assert.are.equal(13, ship_stats.resolve({ growth = value, equipment = current }).speed)

    value = growth.apply_death_penalty(value, first_index).growth
    assert.are.equal(2, value.level)
    assert.are.same({ 10, 19 }, value.skills)
    assert.is_true(contains(current.owned, 7))
    assert.are.equal(10, ship_stats.resolve({ growth = value, equipment = current }).speed)
    assert.are.same({ 7 }, equipment.effective(current, value.skills, value.level).disabled)

    value = growth.grant_xp(value, 150 * 4, first_index).growth
    assert.is_true(contains(value.choices, 27))
    value = growth.choose(value, 27, first_index).growth
    assert.are.equal(13, ship_stats.resolve({ growth = value, equipment = current }).speed)
    assert.are.equal(20, balance)
  end)

  it("撞角需技能 1 购买与使用，最高档覆盖对外和自损比例，失去技能即停用", function()
    assert.are.equal("skill_required", equipment.purchase(equipment.new(), 25, { level = 1, skills = {} }, 300).reason)
    local value = { level = 32, skills = { 1, 23, 24, 25, 26, 27, 28, 29, 30, 31, 32 } }
    local bought = equipment.purchase(equipment.new(), 28, value, 13300)
    assert.is_true(bought.ok)
    assert.are.equal(13300, bought.spent)
    local armored = equipment.purchase(bought.equipment, 13, value, 6600)
    assert.is_true(armored.ok)
    local ship = ship_stats.resolve({
      growth = value,
      equipment = armored.equipment,
      skinKey = "skin_09",
    })
    assert.are.equal(6450, ship.maxHp)
    assert.are.same({ damage = 5160, selfDamage = 645, cooldown = 2 }, ship.ram)

    local noSkill = { level = value.level, skills = {} }
    local disabledShip = ship_stats.resolve({
      growth = noSkill,
      equipment = armored.equipment,
      skinKey = "skin_09",
    })
    assert.is_nil(disabledShip.ram)
    assert.is_nil(disabledShip.ramId)
    assert.is_true(contains(bought.equipment.owned, 28))
    assert.are.same({ 25, 26, 27, 28 }, equipment.effective(bought.equipment, noSkill.skills, noSkill.level).disabled)

    local relearned = { level = value.level, skills = value.skills }
    assert.are.same({ damage = 5160, selfDamage = 645, cooldown = 2 }, ship_stats.resolve({
      growth = relearned,
      equipment = armored.equipment,
      skinKey = "skin_09",
    }).ram)
  end)

  it("生命公式先加装甲与皮肤再乘最高连续强化，皮肤生命切换沿用既有比例规则", function()
    local skills = { 23, 24, 25, 26 }
    local bare = ship_stats.resolve({ level = 32, skills = skills, skinKey = "skin_09" })
    assert.are.equal((3600 + 200) * 1.5, bare.maxHp)
    local withArmor = ship_stats.resolve({
      level = 32,
      skills = skills,
      armorId = 13,
      skinKey = "skin_09",
    })
    assert.are.equal(6450, withArmor.maxHp)
    assert.are.equal(3750, ship_stats.adjust_hp(3000, bare, withArmor))
  end)

  it("M1 ship_stats 直接导出共享函数引用且保留 M1_LEVEL_CAP", function()
    assert.are.equal(2, m1_ship_stats.M1_LEVEL_CAP)
    assert.are.equal(ship_stats.level_info, m1_ship_stats.level_info)
    assert.are.equal(ship_stats.gun_columns, m1_ship_stats.gun_columns)
    assert.are.equal(ship_stats.cannon_count, m1_ship_stats.cannon_count)
    assert.are.equal(ship_stats.torpedo_count, m1_ship_stats.torpedo_count)
    assert.are.equal(ship_stats.resolve, m1_ship_stats.resolve)
    assert.are.equal(ship_stats.adjust_hp, m1_ship_stats.adjust_hp)
  end)
end)
