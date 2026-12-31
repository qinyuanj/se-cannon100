local ai_population = require("server.rules.ai_population")

local function step(population, nowSeconds, context)
  return population:step(nowSeconds, context or {})
end

local function kinds(result)
  local out = {}
  for index = 1, #result.actions do
    local action = result.actions[index]
    out[index] = action.kind .. ":" .. tostring(action.accountKey or action.count or "")
  end
  return out
end

describe("正式服 AI 人口状态机", function()
  it("默认目标为 32，每 2 秒巡检一次且每轮最多补 4 艘", function()
    local population = ai_population.new({ nextPatrolAt = 0 })
    assert.are.equal(32, population.targetPopulation)
    assert.are.equal(100, population.maxPopulation)
    assert.are.equal(99, population.maxBots)

    local first = step(population, 0, { realCount = 1 })
    assert.is_true(first.patrol)
    assert.are.equal(4, #first.actions)
    assert.are.equal("spawn", first.actions[1].kind)
    assert.are.equal(ai_population.ACCOUNT_PREFIX .. "0001", first.actions[1].accountKey)
    assert.are.equal(4, first.botCount)

    local throttled = step(population, 1.9, { realCount = 1 })
    assert.is_false(throttled.patrol)
    assert.are.equal(0, #throttled.actions)
    assert.are.equal(4, throttled.botCount)

    local second = step(population, 2.0, { realCount = 1 })
    assert.is_true(second.patrol)
    assert.are.equal(4, #second.actions)
    assert.are.equal(8, second.botCount)
    assert.are.equal(ai_population.ACCOUNT_PREFIX .. "0005", second.actions[1].accountKey)
  end)

  it("目标人数扣除真人与已有 AI，且不超过 99 艘补房 AI", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    local result = step(population, 0, { realCount = 2 })
    assert.are.equal(1, #result.actions)
    assert.are.equal(1, result.botCount)

    local full = ai_population.new({
      nextPatrolAt = 0, targetPopulation = 100, maxBots = 99,
    })
    local filled = step(full, 0, { realCount = 0 })
    assert.are.equal(4, #filled.actions)
    filled = step(full, 2, { realCount = 0 })
    assert.are.equal(4, #filled.actions)
  end)

  it("补房关闭或目标为 0 时下一轮巡检清空全部 AI 且不再补房", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 8 })
    step(population, 0, { realCount = 1 })
    step(population, 2, { realCount = 1 })
    assert.are.equal(7, step(population, 3, { realCount = 1 }).botCount)

    local disabled = step(population, 4, { realCount = 1, enabled = false })
    assert.is_true(disabled.patrol)
    assert.are.equal(7, #disabled.actions)
    for index = 1, #disabled.actions do
      assert.are.equal("retire", disabled.actions[index].kind)
      assert.are.equal("ai_fill_disabled", disabled.actions[index].reason)
    end
    assert.are.equal(0, disabled.botCount)
    assert.are.equal(0, #step(population, 6, { realCount = 1, enabled = false }).actions)

    local zero = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(zero, 0, { realCount = 0 })
    local cleared = step(zero, 2, { realCount = 0, targetPopulation = 0 })
    assert.are.equal(4, #cleared.actions)
    assert.are.equal("target_zero", cleared.actions[1].reason)
    assert.are.equal(0, cleared.botCount)
  end)

  it("超额时按全局阵亡序号升序清理已阵亡 AI，且单轮至多清理 4 艘", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 6 })
    step(population, 0, { realCount = 0, frameId = 0 })
    step(population, 2, { realCount = 0, frameId = 0 })
    assert.are.equal(6, population:snapshot().botCount)

    local keys = {
      ai_population.ACCOUNT_PREFIX .. "0001",
      ai_population.ACCOUNT_PREFIX .. "0002",
      ai_population.ACCOUNT_PREFIX .. "0003",
      ai_population.ACCOUNT_PREFIX .. "0004",
      ai_population.ACCOUNT_PREFIX .. "0005",
      ai_population.ACCOUNT_PREFIX .. "0006",
    }
    local orders = { 30, 10, 50, 20, 60, 40 }
    for index = 1, #keys do
      population:on_bot_sunk(keys[index], orders[index], 7)
    end
    local first = step(population, 4, { realCount = 4, frameId = 8 })
    assert.are.equal(4, #first.actions)
    assert.are.same({
      "retire:" .. ai_population.ACCOUNT_PREFIX .. "0002",
      "retire:" .. ai_population.ACCOUNT_PREFIX .. "0004",
      "retire:" .. ai_population.ACCOUNT_PREFIX .. "0001",
      "retire:" .. ai_population.ACCOUNT_PREFIX .. "0006",
    }, kinds(first))
    assert.are.equal("dead_fifo", first.actions[1].reason)
    assert.are.equal(2, first.botCount)
  end)

  it("同帧刚阵亡的 AI 当轮不销毁并顺延到下一安全帧", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(population, 0, { realCount = 0, frameId = 0 })
    local keys = {
      ai_population.ACCOUNT_PREFIX .. "0001",
      ai_population.ACCOUNT_PREFIX .. "0002",
      ai_population.ACCOUNT_PREFIX .. "0003",
    }
    population:on_bot_sunk(keys[1], 1, 9)
    population:on_bot_sunk(keys[2], 2, 9)
    population:on_bot_sunk(keys[3], 3, 9)
    local sameFrame = step(population, 2, { realCount = 2, frameId = 9 })
    assert.is_true(sameFrame.patrol)
    assert.are.equal(0, #sameFrame.actions)
    assert.are.equal(3, sameFrame.botCount)

    local nextFrame = step(population, 4, { realCount = 2, frameId = 10 })
    assert.are.equal(2, #nextFrame.actions)
    assert.are.same({
      "retire:" .. ai_population.ACCOUNT_PREFIX .. "0001",
      "retire:" .. ai_population.ACCOUNT_PREFIX .. "0002",
    }, kinds(nextFrame))
    assert.are.equal(1, nextFrame.botCount)
  end)

  it("超额满 10 秒后每轮按本局赏格榜升序强删 1 艘存活 AI，且保持原计时", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 2 })
    step(population, 0, { realCount = 0 })
    local ranked = {
      ai_population.ACCOUNT_PREFIX .. "0002",
      ai_population.ACCOUNT_PREFIX .. "0001",
    }
    local entered = step(population, 2, {
      realCount = 2, frameId = 1, rankedAliveAccountKeys = ranked,
    })
    assert.are.equal(0, #entered.actions)
    assert.are.equal(2, entered.excessBaseline)
    assert.are.equal(2, entered.excessStallSince)

    local beforeGrace = step(population, 10, {
      realCount = 2, frameId = 2, rankedAliveAccountKeys = ranked,
    })
    assert.are.equal(0, #beforeGrace.actions)

    local forced = step(population, 12, {
      realCount = 2, frameId = 3, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. ai_population.ACCOUNT_PREFIX .. "0002" }, kinds(forced))
    assert.are.equal("excess_kill_board", forced.actions[1].reason)
    assert.are.equal(1, forced.excessBaseline)
    assert.are.equal(2, forced.excessStallSince)

    local forcedAgain = step(population, 14, {
      realCount = 2, frameId = 4, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. ai_population.ACCOUNT_PREFIX .. "0001" }, kinds(forcedAgain))
    assert.is_nil(forcedAgain.excessBaseline)
    assert.is_nil(forcedAgain.excessStallSince)
  end)

  it("新真人继续加入不重置 10 秒计时，阵亡清理与真人离房下降会重置", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 2 })
    step(population, 0, { realCount = 0 })
    local ranked = {
      ai_population.ACCOUNT_PREFIX .. "0002",
      ai_population.ACCOUNT_PREFIX .. "0001",
    }
    step(population, 2, {
      realCount = 2, frameId = 1, rankedAliveAccountKeys = ranked,
    })
    local joined = step(population, 4, {
      realCount = 3, frameId = 2, rankedAliveAccountKeys = ranked,
    })
    assert.are.equal(0, #joined.actions)
    assert.are.equal(2, joined.excessStallSince)
    assert.are.equal(2, joined.excessBaseline)
    local forced = step(population, 12, {
      realCount = 3, frameId = 3, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. ai_population.ACCOUNT_PREFIX .. "0002" }, kinds(forced))
    assert.are.equal(2, forced.excessStallSince)

    local deadReset = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(deadReset, 0, { realCount = 0 })
    step(deadReset, 2, { realCount = 2, frameId = 1 })
    assert.are.equal(2, deadReset:snapshot().excessStallSince)
    deadReset:on_bot_sunk(ai_population.ACCOUNT_PREFIX .. "0002", 9, 2)
    local cleaned = step(deadReset, 4, { realCount = 2, frameId = 3 })
    assert.are.same({ "retire:" .. ai_population.ACCOUNT_PREFIX .. "0002" }, kinds(cleaned))
    assert.are.equal(1, cleaned.excessBaseline)
    assert.are.equal(4, cleaned.excessStallSince)

    local leftReset = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(leftReset, 0, { realCount = 0 })
    step(leftReset, 2, { realCount = 3, frameId = 1 })
    assert.are.equal(3, leftReset:snapshot().excessBaseline)
    local realLeft = step(leftReset, 6, { realCount = 1, frameId = 2 })
    assert.are.equal(1, realLeft.excessBaseline)
    assert.are.equal(6, realLeft.excessStallSince)
    assert.are.equal(0, #step(leftReset, 14, { realCount = 1, frameId = 3 }).actions)
    assert.are.equal(1, #step(leftReset, 16, { realCount = 1, frameId = 4 }).actions)

    local gap = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(gap, 0, { realCount = 0 })
    step(gap, 2, { realCount = 2, frameId = 1 })
    assert.are.equal(2, gap:snapshot().excessStallSince)
    local betweenPatrols = step(gap, 3, { realCount = 0, frameId = 2 })
    assert.is_false(betweenPatrols.patrol)
    assert.is_nil(gap:snapshot().excessBaseline)
    assert.is_nil(gap:snapshot().excessStallSince)
  end)

  it("阵亡清理使超额回落到原基线时不重置 10 秒停滞计时", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 2 })
    step(population, 0, { realCount = 0, frameId = 0 })
    step(population, 2, { realCount = 2, frameId = 1 })
    local joined = step(population, 4, { realCount = 3, frameId = 2 })
    assert.are.equal(2, joined.excessBaseline)
    assert.are.equal(2, joined.excessStallSince)
    population:on_bot_sunk(ai_population.ACCOUNT_PREFIX .. "0001", 9, 3)
    local cleaned = step(population, 6, { realCount = 3, frameId = 4 })
    assert.are.same({ "retire:" .. ai_population.ACCOUNT_PREFIX .. "0001" }, kinds(cleaned))
    assert.are.equal(2, cleaned.excessBaseline)
    assert.are.equal(2, cleaned.excessStallSince)
    assert.are.equal(1, #step(population, 14, {
      realCount = 3, frameId = 5, rankedAliveAccountKeys = { ai_population.ACCOUNT_PREFIX .. "0002" },
    }).actions)
  end)

  it("复活边界在超额、硬上限或关停时要求退场，正常水位允许复活", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(population, 0, { realCount = 1 })
    local key = ai_population.ACCOUNT_PREFIX .. "0001"
    assert.is_false(population:should_retire_on_respawn(key, { realCount = 1 }))
    assert.is_true(population:should_retire_on_respawn(key, { realCount = 4 }))
    assert.is_true(population:should_retire_on_respawn(key, { realCount = 1, enabled = false }))
    assert.is_true(population:should_retire_on_respawn(key, { realCount = 1, targetPopulation = 0 }))
    assert.is_true(population:should_retire_on_respawn(key, {
      realCount = 100, targetPopulation = 100,
    }))
  end)

  it("百人硬上限绕过 10 秒宽限与 4 艘限流，先清已阵亡 FIFO 再清主榜存活 AI", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 100 })
    local now = 0
    while population:snapshot().botCount < 99 do
      step(population, now, { realCount = 0, frameId = 0 })
      now = now + 2
    end
    assert.are.equal(99, population:snapshot().botCount)

    local deadKeys = {}
    for index = 1, 10 do
      local key = string.format("%s%04d", ai_population.ACCOUNT_PREFIX, index)
      deadKeys[index] = key
      population:on_bot_sunk(key, 20 - index, 3)
    end
    local ranked = {}
    for index = 99, 1, -1 do
      ranked[#ranked + 1] = string.format("%s%04d", ai_population.ACCOUNT_PREFIX, index)
    end
    population.nextPatrolAt = now + 2
    local capped = step(population, now + 1, {
      realCount = 10, frameId = 4, rankedAliveAccountKeys = ranked,
    })
    assert.is_false(capped.patrol)
    assert.are.equal(9, #capped.actions)
    for index = 1, 9 do
      assert.are.equal("retire", capped.actions[index].kind)
      assert.are.equal("hard_cap_dead", capped.actions[index].reason)
      assert.are.equal(deadKeys[11 - index], capped.actions[index].accountKey)
    end
    assert.are.equal(100, capped.total)
    assert.is_false(capped.hardCapDeferred)
  end)

  it("硬上限同帧新阵亡顺延且当轮跳过常规强删，下一安全帧立即补齐", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 100 })
    local now = 0
    while population:snapshot().botCount < 99 do
      step(population, now, { realCount = 0, frameId = 0 })
      now = now + 2
    end
    local first = ai_population.ACCOUNT_PREFIX .. "0001"
    local second = ai_population.ACCOUNT_PREFIX .. "0002"
    local ranked = { second, first }
    population:on_bot_sunk(first, 1, 8)
    local deferred = step(population, now + 1, {
      realCount = 2, frameId = 8, rankedAliveAccountKeys = ranked,
    })
    assert.are.equal(0, #deferred.actions)
    assert.is_true(deferred.hardCapDeferred)
    assert.are.equal(99, deferred.botCount)

    local nextFrame = step(population, now + 1.1, {
      realCount = 2, frameId = 9, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. first }, kinds(nextFrame))
    assert.are.equal("hard_cap_dead", nextFrame.actions[1].reason)
    assert.is_false(nextFrame.hardCapDeferred)
    assert.are.equal(98, nextFrame.botCount)
  end)

  it("硬上限无同帧阵亡时立即按主榜淘汰存活 AI，达到目标内的后续巡检恢复常规节律", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 100 })
    local now = 0
    while population:snapshot().botCount < 99 do
      step(population, now, { realCount = 0, frameId = 0 })
      now = now + 2
    end
    local ranked = {
      ai_population.ACCOUNT_PREFIX .. "0005",
      ai_population.ACCOUNT_PREFIX .. "0003",
    }
    local capped = step(population, now + 0.5, {
      realCount = 2, frameId = 1, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. ai_population.ACCOUNT_PREFIX .. "0005" }, kinds(capped))
    assert.are.equal("hard_cap_kill_board", capped.actions[1].reason)
    assert.are.equal(100, capped.total)
    assert.is_false(capped.hardCapDeferred)
    local regular = step(population, now, {
      realCount = 0, targetPopulation = 4, frameId = 2,
    })
    assert.is_true(regular.patrol)
    assert.are.equal(0, #regular.actions)
    local forced = step(population, now + 10, {
      realCount = 0, targetPopulation = 4, frameId = 3,
      rankedAliveAccountKeys = ranked,
    })
    assert.are.equal("excess_kill_board", forced.actions[1].reason)
    assert.are.equal(ai_population.ACCOUNT_PREFIX .. "0003", forced.actions[1].accountKey)
  end)
end)
