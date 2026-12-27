local effects = require("server.rules.continuous_effects")

local function source(accountKey, shotIndex)
  return {
    accountKey = accountKey,
    entryId = "entry-" .. accountKey,
    voyageId = "voyage-" .. accountKey,
    salvoId = "salvo-" .. tostring(shotIndex),
    shotIndex = shotIndex,
  }
end

describe("M2 持续效果纯规则", function()
  it("链弹每源独立计时、共享三层上限且满层不刷新旧层", function()
    local value = effects.new()
    for index = 1, 3 do
      local layer = assert(effects.add_chain(value, source("s" .. index, index), 2))
      assert.are.equal(12, layer.expiresAt)
      assert.are.equal(index, layer.shotIndex)
    end
    assert.are.equal(3, effects.chain_stacks(value))
    assert.is_nil(effects.add_chain(value, source("s4", 4), 5))
    assert.are.equal(3, effects.chain_stacks(value))
    for _, layer in ipairs(value.chain) do
      assert.are.equal(12, layer.expiresAt)
    end
    local removed = effects.expire_chains(value, 12)
    assert.are.equal(3, #removed)
    assert.are.equal(0, effects.chain_stacks(value))
  end)

  it("点燃每层保留来源与单跳伤害，第 1 至 10 秒各跳一次且第十跳当场释放槽位", function()
    local value = effects.new()
    local layer = assert(effects.add_ignite(value, source("burner", 7), 3, 25))
    assert.are.same({ "burner", "entry-burner", "voyage-burner", "salvo-7", 7, 25 },
      { layer.accountKey, layer.entryId, layer.voyageId, layer.salvoId, layer.shotIndex, layer.damage })
    assert.are.equal(13, layer.expiresAt)
    for tickIndex = 1, 10 do
      local nextTime, nextLayer = effects.next_ignite_tick(value)
      assert.are.equal(3 + tickIndex, nextTime)
      assert.are.equal(layer, nextLayer)
      local tick = assert(effects.consume_ignite_tick(value, nextLayer))
      assert.are.equal(3 + tickIndex, tick.time)
      assert.are.equal(25, tick.damage)
      assert.are.equal("burner", tick.accountKey)
      assert.are.equal(10 - tickIndex, tick.remainingTicks)
      assert.are.equal(tickIndex < 10 and 1 or 0, effects.ignite_stacks(value))
      assert.are.equal(tickIndex < 10, not tick.expired)
    end
    assert.is_nil(effects.next_ignite_tick(value))
  end)

  it("十层点燃满层后拒绝第十一层，十次同刻跳伤后全部腾位", function()
    local value = effects.new()
    for index = 1, 10 do
      assert.is_not_nil(effects.add_ignite(value, source("s" .. index, index), 0, index))
    end
    assert.is_nil(effects.add_ignite(value, source("overflow", 11), 9.999, 99))
    assert.are.equal(10, effects.ignite_stacks(value))
    local order
    for round = 1, 10 do
      order = {}
      for _ = 1, 10 do
        local nextTime, layer = effects.next_ignite_tick(value)
        assert.are.equal(round, nextTime)
        local tick = assert(effects.consume_ignite_tick(value, layer))
        order[#order + 1] = tick.order
        assert.are.equal(round == 10, tick.expired)
      end
      assert.are.same({ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 }, order)
      assert.are.equal(round < 10 and 10 or 0, effects.ignite_stacks(value))
    end
    assert.are.equal(0, effects.ignite_stacks(value))
    assert.is_not_nil(effects.add_ignite(value, source("fresh", 12), 10, 5))
  end)

  it("损管计时立即外另有九次每秒回血，清除伤害效果时保留修复计时", function()
    local value = effects.new()
    effects.add_chain(value, source("a", 1), 0)
    effects.add_ignite(value, source("b", 2), 0, 10)
    effects.start_repair(value, 10, 15, 9)
    local cleared = effects.clear_damage(value)
    assert.are.same({ chain = 1, ignite = 1 }, cleared)
    assert.is_not_nil(value.repair)
    for index = 1, 9 do
      local nextTime = effects.next_repair_tick(value)
      assert.are.equal(10 + index, nextTime)
      local tick = assert(effects.consume_repair_tick(value))
      assert.are.equal(15, tick.heal)
      assert.are.equal(9 - index, tick.remainingTicks)
    end
    assert.is_nil(effects.next_repair_tick(value))
    effects.start_repair(value, 20, 10, 2)
    assert.is_true(effects.clear_all(value).repair)
    assert.is_nil(value.repair)
  end)

  it("链弹按每层 20% 叠加并参与冲刺，护盾截止当刻失效", function()
    local value = effects.new()
    for index = 1, 3 do
      effects.add_chain(value, source("s" .. index, index), 0)
    end
    local combat = { sprintUntil = 5 }
    assert.is_near(1.4, effects.speed_multiplier(value, combat, 0), 1e-12)
    assert.is_near(1.4, effects.speed_multiplier(value, combat, 4.999), 1e-12)
    assert.is_near(0.4, effects.speed_multiplier(value, combat, 5), 1e-12)
    effects.clear_damage(value)
    assert.is_near(2, effects.speed_multiplier(value, combat, 4.999), 1e-12)
    assert.is_false(effects.is_shielded({ shieldUntil = 5 }, 5))
    assert.is_true(effects.is_shielded({ shieldUntil = 5 }, 4.999))
  end)
end)
