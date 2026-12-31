local ai_population = require("server.rules.ai_population")
local ai_names = require("server.rules.ai_names")

local PREFIX = "production_ai_"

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

local function fill_max_bots(population)
  local batches = 0
  for stepIndex = 0, 24 do
    local result = step(population, stepIndex * 2, { realCount = 1, frameId = 0 })
    batches = batches + 1
    assert.is_true(#result.actions <= 4)
  end
  assert.are.equal(25, batches)
  assert.are.equal(99, population:snapshot().botCount)
  return 50
end

describe("正式服 AI 人口状态机", function()
  it("默认目标为 80，每 2 秒巡检一次且每轮最多补 4 艘", function()
    local population = ai_population.new({ nextPatrolAt = 0 })
    assert.are.equal(80, population.targetPopulation)
    assert.are.equal(100, population.maxPopulation)
    assert.are.equal(99, population.maxBots)

    local first = step(population, 0, { realCount = 1 })
    assert.is_true(first.patrol)
    assert.are.equal(4, #first.actions)
    assert.are.equal("spawn", first.actions[1].kind)
    assert.are.equal(PREFIX .. "0001", first.actions[1].accountKey)
    assert.are.equal(4, first.botCount)

    local throttled = step(population, 1.9, { realCount = 1 })
    assert.is_false(throttled.patrol)
    assert.are.equal(0, #throttled.actions)
    assert.are.equal(4, throttled.botCount)

    local second = step(population, 2.0, { realCount = 1 })
    assert.is_true(second.patrol)
    assert.are.equal(4, #second.actions)
    assert.are.equal(8, second.botCount)
    assert.are.equal(PREFIX .. "0005", second.actions[1].accountKey)
    for now = 4, 40, 2 do
      step(population, now, { realCount = 1 })
    end
    assert.are.equal(79, population:snapshot().botCount)
    assert.are.equal(0, step(ai_population.new(), 0, { realCount = 80 }).botCount)
  end)

  it("中文昵称至少 300 个且互异，避开在线真人和待复活对手，退场可复用", function()
    local function name_set(sessions)
      local set = {}
      for _, name in ipairs(ai_names.available(sessions)) do
        assert.is_nil(set[name], name)
        assert.is_true(#name > 0 and #name <= 128)
        for _, code in utf8.codes(name) do
          assert.is_true(code >= 0x4E00 and code <= 0x9FFF, name)
        end
        set[name] = true
      end
      return set
    end
    assert.is_true(#ai_names.available({}) >= 300)
    local sessions = {
      alpha = { displayName = "咸鱼船长" },
      production_ai_0001 = { displayName = "困困海獭", combat = { death = {} } },
    }
    local taken = name_set(sessions)
    assert.is_nil(taken["咸鱼船长"])
    assert.is_nil(taken["困困海獭"])
    sessions.production_ai_0001 = nil
    local released = name_set(sessions)
    assert.is_true(released["困困海獭"])
    assert.is_nil(released["咸鱼船长"])
    assert.is_true(name_set({})["咸鱼船长"])
  end)

  it("目标人数扣除真人与已有 AI，且最多补到 99 艘", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    local result = step(population, 0, { realCount = 2 })
    assert.are.equal(1, #result.actions)
    assert.are.equal(1, result.botCount)

    local full = ai_population.new({ nextPatrolAt = 0, targetPopulation = 100 })
    local now = fill_max_bots(full)
    assert.are.equal(99, full:snapshot().botCount)
    assert.are.equal(0, #step(full, now, { realCount = 1 }).actions)
  end)

  it("空房不补房，最后一名真人离房立即清空存量 AI", function()
    local fresh = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    assert.are.equal(0, #step(fresh, 0, { realCount = 0 }).actions)
    assert.are.equal(0, fresh:snapshot().botCount)

    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    assert.are.equal(3, step(population, 0, { realCount = 1 }).botCount)
    local left = population:on_real_left(1, { realCount = 0, frameId = 2 })
    assert.are.equal(3, #left.actions)
    assert.are.equal("no_players", left.actions[1].reason)
    assert.are.equal(0, left.botCount)
    assert.are.equal(0, #step(population, 2, { realCount = 0 }).actions)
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
    step(zero, 0, { realCount = 1 })
    local cleared = step(zero, 2, { realCount = 1, targetPopulation = 0 })
    assert.are.equal(3, #cleared.actions)
    assert.are.equal("target_zero", cleared.actions[1].reason)
    assert.are.equal(0, cleared.botCount)
  end)

  it("关停或目标归零时同帧新阵亡的 AI 也顺延到下一安全帧", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(population, 0, { realCount = 1, frameId = 0 })
    population:on_bot_sunk(PREFIX .. "0001", 1, 5)
    local sameFrame = step(population, 2, {
      realCount = 1, targetPopulation = 0, frameId = 5,
    })
    assert.are.same({ "retire:" .. PREFIX .. "0002", "retire:" .. PREFIX .. "0003" }, kinds(sameFrame))
    assert.are.equal(1, sameFrame.botCount)
    assert.are.equal("target_zero", population.deferredClearReason)

    local nextFrame = step(population, 2.1, {
      realCount = 1, targetPopulation = 0, frameId = 6,
    })
    assert.are.same({ "retire:" .. PREFIX .. "0001" }, kinds(nextFrame))
    assert.are.equal(0, nextFrame.botCount)
    assert.is_nil(population.deferredClearReason)
  end)

  it("巡检间隙观测到关停或目标归零立即清场，随后恢复不接回旧 AI", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(population, 0, { realCount = 1, frameId = 0 })
    assert.are.equal(3, population:snapshot().botCount)
    local zeroed = step(population, 0.5, {
      realCount = 1, targetPopulation = 0, frameId = 1,
    })
    assert.is_false(zeroed.patrol)
    assert.are.same({
      "retire:" .. PREFIX .. "0001",
      "retire:" .. PREFIX .. "0002",
      "retire:" .. PREFIX .. "0003",
    }, kinds(zeroed))
    assert.are.equal("target_zero", zeroed.actions[1].reason)
    assert.are.equal(0, zeroed.botCount)
    assert.is_nil(zeroed.excessBaseline)
    assert.is_nil(zeroed.excessStallSince)

    local restored = step(population, 1, {
      realCount = 1, targetPopulation = 4, frameId = 2,
    })
    assert.are.equal(0, restored.botCount)
    assert.are.equal(0, #restored.actions)
    local refilled = step(population, 2, {
      realCount = 1, targetPopulation = 4, frameId = 3,
    })
    assert.are.equal(PREFIX .. "0004", refilled.actions[1].accountKey)
    assert.are.equal(3, refilled.botCount)

    local disabled = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(disabled, 0, { realCount = 1, frameId = 0 })
    local stopped = step(disabled, 0.5, {
      realCount = 1, enabled = false, frameId = 1,
    })
    assert.are.equal(3, #stopped.actions)
    assert.are.equal("ai_fill_disabled", stopped.actions[1].reason)
    assert.are.equal(0, stopped.botCount)
  end)

  it("延迟清场在新真人入场或补房重新开启前仍完成，不遗留旧 AI", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(population, 0, { realCount = 1, frameId = 0 })
    population:on_bot_sunk(PREFIX .. "0001", 1, 5)
    local left = population:on_real_left(1, { realCount = 0, frameId = 5 })
    assert.are.same({ "retire:" .. PREFIX .. "0002", "retire:" .. PREFIX .. "0003" }, kinds(left))
    assert.are.equal(1, left.botCount)
    assert.are.equal("no_players", population.deferredClearReason)

    local rejoined = step(population, 1.1, { realCount = 1, frameId = 6 })
    assert.are.same({ "retire:" .. PREFIX .. "0001" }, kinds(rejoined))
    assert.are.equal(0, rejoined.botCount)
    assert.is_nil(population.deferredClearReason)

    local zero = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(zero, 0, { realCount = 1, frameId = 0 })
    zero:on_bot_sunk(PREFIX .. "0001", 1, 5)
    local cleared = step(zero, 2, {
      realCount = 1, targetPopulation = 0, frameId = 5,
    })
    assert.are.equal("target_zero", zero.deferredClearReason)
    assert.are.equal(1, cleared.botCount)

    local reopened = step(zero, 2.1, {
      realCount = 1, targetPopulation = 4, enabled = true, frameId = 6,
    })
    assert.are.same({ "retire:" .. PREFIX .. "0001" }, kinds(reopened))
    assert.are.equal(0, reopened.botCount)
    assert.is_nil(zero.deferredClearReason)
  end)

  it("超额时按全局阵亡序号升序清理已阵亡 AI，且单轮至多清理 4 艘", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 7 })
    step(population, 0, { realCount = 1, frameId = 0 })
    step(population, 2, { realCount = 1, frameId = 0 })
    assert.are.equal(6, population:snapshot().botCount)

    local keys = {}
    for index = 1, 6 do
      keys[index] = string.format("%s%04d", PREFIX, index)
    end
    local orders = { 30, 10, 50, 20, 60, 40 }
    for index = 1, #keys do
      population:on_bot_sunk(keys[index], orders[index], 7)
    end
    local first = step(population, 4, {
      realCount = 4, targetPopulation = 6, frameId = 8,
    })
    assert.are.equal(4, #first.actions)
    assert.are.same({
      "retire:" .. PREFIX .. "0002",
      "retire:" .. PREFIX .. "0004",
      "retire:" .. PREFIX .. "0001",
      "retire:" .. PREFIX .. "0006",
    }, kinds(first))
    assert.are.equal("dead_fifo", first.actions[1].reason)
    assert.are.equal(2, first.botCount)
  end)

  it("同帧刚阵亡的 AI 当轮不销毁并在下一安全帧补清理", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(population, 0, { realCount = 1, frameId = 0 })
    local keys = { PREFIX .. "0001", PREFIX .. "0002", PREFIX .. "0003" }
    population:on_bot_sunk(keys[1], 1, 9)
    population:on_bot_sunk(keys[2], 2, 9)
    population:on_bot_sunk(keys[3], 3, 9)
    local sameFrame = step(population, 2, {
      realCount = 3, targetPopulation = 4, frameId = 9,
    })
    assert.is_true(sameFrame.patrol)
    assert.are.equal(0, #sameFrame.actions)
    assert.are.equal(3, sameFrame.botCount)
    assert.is_true(population.deferredDeadCleanup)

    local nextFrame = step(population, 2.1, {
      realCount = 3, targetPopulation = 4, frameId = 10,
    })
    assert.is_false(nextFrame.patrol)
    assert.are.same({ "retire:" .. keys[1], "retire:" .. keys[2] }, kinds(nextFrame))
    assert.are.equal(1, nextFrame.botCount)
  end)

  it("超额满 10 秒后每轮按本局赏格榜强删 1 艘存活 AI，且保持原计时", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(population, 0, { realCount = 1 })
    local ranked = { PREFIX .. "0002", PREFIX .. "0001" }
    local entered = step(population, 2, {
      realCount = 3, frameId = 1, rankedAliveAccountKeys = ranked,
    })
    assert.are.equal(0, #entered.actions)
    assert.are.equal(2, entered.excessBaseline)
    assert.are.equal(2, entered.excessStallSince)

    local beforeGrace = step(population, 10, {
      realCount = 3, frameId = 2, rankedAliveAccountKeys = ranked,
    })
    assert.are.equal(0, #beforeGrace.actions)

    local forced = step(population, 12, {
      realCount = 3, frameId = 3, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. PREFIX .. "0002" }, kinds(forced))
    assert.are.equal("excess_bounty_board", forced.actions[1].reason)
    assert.are.equal(1, forced.excessBaseline)
    assert.are.equal(2, forced.excessStallSince)

    local forcedAgain = step(population, 14, {
      realCount = 3, frameId = 4, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. PREFIX .. "0001" }, kinds(forcedAgain))
    assert.is_nil(forcedAgain.excessBaseline)
    assert.is_nil(forcedAgain.excessStallSince)
  end)

  it("新真人继续加入不重置 10 秒计时，阵亡清理与真人离房会重置", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(population, 0, { realCount = 1 })
    local ranked = { PREFIX .. "0002", PREFIX .. "0001" }
    step(population, 2, { realCount = 3, frameId = 1, rankedAliveAccountKeys = ranked })
    local joined = step(population, 4, {
      realCount = 4, frameId = 2, rankedAliveAccountKeys = ranked,
    })
    assert.are.equal(0, #joined.actions)
    assert.are.equal(2, joined.excessStallSince)
    assert.are.equal(2, joined.excessBaseline)
    local forced = step(population, 12, {
      realCount = 4, frameId = 3, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. PREFIX .. "0002" }, kinds(forced))
    assert.are.equal(2, forced.excessStallSince)

    local deadReset = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(deadReset, 0, { realCount = 1, frameId = 0 })
    step(deadReset, 2, { realCount = 3, frameId = 1 })
    assert.are.equal(2, deadReset:snapshot().excessStallSince)
    deadReset:on_bot_sunk(PREFIX .. "0002", 9, 2)
    local cleaned = step(deadReset, 4, { realCount = 3, frameId = 3 })
    assert.are.same({ "retire:" .. PREFIX .. "0002" }, kinds(cleaned))
    assert.are.equal(1, cleaned.excessBaseline)
    assert.are.equal(4, cleaned.excessStallSince)

    local leftReset = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(leftReset, 0, { realCount = 1, frameId = 0 })
    step(leftReset, 2, { realCount = 4, frameId = 1 })
    assert.are.equal(3, leftReset:snapshot().excessBaseline)
    local realLeft = step(leftReset, 6, { realCount = 2, frameId = 2 })
    assert.are.equal(1, realLeft.excessBaseline)
    assert.are.equal(6, realLeft.excessStallSince)
    assert.are.equal(0, #step(leftReset, 14, { realCount = 2, frameId = 3 }).actions)
    assert.are.equal(1, #step(leftReset, 16, { realCount = 2, frameId = 4 }).actions)
  end)

  it("热更调高目标但仍有超额时不重置计时，回落到目标内才清空", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(population, 0, { realCount = 1 })
    step(population, 2, { realCount = 3, frameId = 1 })
    assert.are.equal(2, population:snapshot().excessStallSince)
    local raised = step(population, 4, {
      realCount = 3, targetPopulation = 4, frameId = 2,
      rankedAliveAccountKeys = { PREFIX .. "0002", PREFIX .. "0001" },
    })
    assert.are.equal(1, raised.excessBaseline)
    assert.are.equal(2, raised.excessStallSince)
    local forced = step(population, 12, {
      realCount = 3, targetPopulation = 4, frameId = 3,
      rankedAliveAccountKeys = { PREFIX .. "0002", PREFIX .. "0001" },
    })
    assert.are.same({ "retire:" .. PREFIX .. "0002" }, kinds(forced))

    local fallback = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(fallback, 0, { realCount = 1 })
    step(fallback, 2, { realCount = 2, frameId = 1 })
    assert.are.equal(2, fallback:snapshot().excessStallSince)
    local inside = step(fallback, 3, { realCount = 1, frameId = 2 })
    assert.is_false(inside.patrol)
    assert.is_nil(fallback:snapshot().excessBaseline)
    assert.is_nil(fallback:snapshot().excessStallSince)

    local lowered = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(lowered, 0, { realCount = 1 })
    step(lowered, 2, { realCount = 2, frameId = 1 })
    assert.are.equal(1, lowered:snapshot().excessBaseline)
    assert.are.equal(2, lowered:snapshot().excessStallSince)
    local lowerTarget = step(lowered, 4, {
      realCount = 2, targetPopulation = 3, frameId = 2,
      rankedAliveAccountKeys = { PREFIX .. "0003", PREFIX .. "0002", PREFIX .. "0001" },
    })
    assert.are.equal(1, lowerTarget.excessBaseline)
    assert.are.equal(2, lowerTarget.excessStallSince)
    assert.are.equal(0, #lowerTarget.actions)
  end)

  it("巡检间隙真人离房立即重置计时，同间隙再进人也不沿用旧计时", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(population, 0, { realCount = 1 })
    step(population, 2, { realCount = 3, frameId = 1 })
    assert.are.equal(2, population:snapshot().excessStallSince)
    local left = population:on_real_left(3, { realCount = 2, frameId = 2 })
    assert.are.equal(1, left.excessBaseline)
    assert.are.equal(3, left.excessStallSince)
    local rejoined = step(population, 3, { realCount = 3, frameId = 2 })
    assert.are.equal(3, rejoined.excessStallSince)
    assert.are.equal(0, #step(population, 4, { realCount = 3, frameId = 3 }).actions)
    assert.are.equal(0, #step(population, 12, { realCount = 3, frameId = 4 }).actions)
    assert.are.equal(1, #step(population, 14, { realCount = 3, frameId = 5 }).actions)
  end)

  it("阵亡清理使超额下降即视为自然减员并重置计时", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(population, 0, { realCount = 1, frameId = 0 })
    step(population, 2, { realCount = 3, frameId = 1 })
    local joined = step(population, 4, { realCount = 4, frameId = 2 })
    assert.are.equal(2, joined.excessBaseline)
    assert.are.equal(2, joined.excessStallSince)
    population:on_bot_sunk(PREFIX .. "0001", 9, 2)
    local cleaned = step(population, 6, { realCount = 4, frameId = 3 })
    assert.are.same({ "retire:" .. PREFIX .. "0001" }, kinds(cleaned))
    assert.are.equal(2, cleaned.excessBaseline)
    assert.are.equal(6, cleaned.excessStallSince)
    assert.are.equal(0, #step(population, 14, {
      realCount = 4, frameId = 4, rankedAliveAccountKeys = { PREFIX .. "0002" },
    }).actions)
    assert.are.equal(1, #step(population, 16, {
      realCount = 4, frameId = 5, rankedAliveAccountKeys = { PREFIX .. "0002" },
    }).actions)
  end)

  it("复活边界退场清理已阵亡 AI 使剩余超额下降时重置停滞计时", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(population, 0, { realCount = 1, frameId = 0 })
    step(population, 2, { realCount = 3, frameId = 1 })
    assert.are.equal(2, population:snapshot().excessBaseline)
    assert.are.equal(2, population:snapshot().excessStallSince)
    population:on_bot_sunk(PREFIX .. "0001", 1, 2)

    assert.is_true(population:on_bot_retired(PREFIX .. "0001", 3, {
      realCount = 3, targetPopulation = 3,
    }))
    assert.are.equal(1, population:snapshot().excessBaseline)
    assert.are.equal(3, population:snapshot().excessStallSince)
    assert.is_false(population:on_bot_retired(PREFIX .. "0001", 4, {
      realCount = 3, targetPopulation = 3,
    }))
  end)

  it("新真人加入与阵亡清理使超额持平时不重置停滞计时", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 3 })
    step(population, 0, { realCount = 1, frameId = 0 })
    step(population, 2, { realCount = 3, frameId = 1 })
    assert.are.equal(2, population:snapshot().excessBaseline)
    assert.are.equal(2, population:snapshot().excessStallSince)

    population:on_bot_sunk(PREFIX .. "0001", 1, 2)
    local offset = step(population, 4, {
      realCount = 4, frameId = 3, rankedAliveAccountKeys = { PREFIX .. "0002" },
    })
    assert.are.same({ "retire:" .. PREFIX .. "0001" }, kinds(offset))
    assert.are.equal(2, offset.excessBaseline)
    assert.are.equal(2, offset.excessStallSince)

    local forced = step(population, 12, {
      realCount = 4, frameId = 4, rankedAliveAccountKeys = { PREFIX .. "0002" },
    })
    assert.are.same({ "retire:" .. PREFIX .. "0002" }, kinds(forced))
  end)

  it("真人离房被同间隔新加入抵消时应按剩余超额持平处理", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 2 })
    step(population, 0, { realCount = 3, frameId = 0 })
    assert.are.equal(1, population:snapshot().excessBaseline)
    assert.are.equal(0, population:snapshot().excessStallSince)

    local offset = population:on_real_left(1, { realCount = 3, frameId = 1 })
    assert.are.equal(1, offset.excessBaseline)
    assert.are.equal(0, offset.excessStallSince)
    assert.are.equal(0, #offset.actions)
  end)

  it("复活边界在超额、硬上限或关停时要求退场，正常水位允许复活", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
    step(population, 0, { realCount = 1 })
    local key = PREFIX .. "0001"
    assert.is_false(population:should_retire_on_respawn(key, { realCount = 1 }))
    assert.is_true(population:should_retire_on_respawn(key, { realCount = 4 }))
    assert.is_true(population:should_retire_on_respawn(key, { realCount = 1, enabled = false }))
    assert.is_true(population:should_retire_on_respawn(key, { realCount = 1, targetPopulation = 0 }))
    assert.is_true(population:should_retire_on_respawn(key, { realCount = 0 }))
    assert.is_true(population:should_retire_on_respawn(key, {
      realCount = 100, targetPopulation = 100,
    }))
  end)

  it("入场让位与硬上限一致避开同帧新阵亡，下一安全帧才允许删存活 AI", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 100 })
    fill_max_bots(population)
    local first, second = PREFIX .. "0001", PREFIX .. "0002"
    local ranked = { second, first }
    population:on_bot_sunk(first, 1, 7)
    assert.is_nil(population:select_admission_retire(ranked, 7))
    local nextFrame = population:select_admission_retire(ranked, 8)
    assert.are.same({ accountKey = first, reason = "hard_cap_dead" }, nextFrame)
  end)

  it("百人硬上限绕过 10 秒宽限与 4 艘限流，先清已阵亡 FIFO", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 100 })
    local now = fill_max_bots(population)
    local deadKeys = {}
    for index = 1, 10 do
      local key = string.format("%s%04d", PREFIX, index)
      deadKeys[index] = key
      population:on_bot_sunk(key, 20 - index, 3)
    end
    local capped = step(population, now + 1, { realCount = 10, frameId = 4 })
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
    local now = fill_max_bots(population)
    local first = PREFIX .. "0001"
    local second = PREFIX .. "0002"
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

  it("百人硬上限顺延后的阵亡清理使超额净下降时重置停滞计时", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 100 })
    local now = fill_max_bots(population)
    local stalled = step(population, now, {
      realCount = 1, targetPopulation = 4, frameId = 1,
    })
    assert.are.equal(96, stalled.excessBaseline)
    assert.are.equal(now, stalled.excessStallSince)

    population:on_bot_sunk(PREFIX .. "0001", 1, 2)
    local deferred = step(population, now + 0.1, {
      realCount = 2, targetPopulation = 4, frameId = 2,
    })
    assert.is_true(deferred.hardCapDeferred)
    assert.are.equal(101, deferred.total)

    local capped = step(population, now + 0.2, {
      realCount = 2, targetPopulation = 4, frameId = 3,
    })
    assert.are.same({ "retire:" .. PREFIX .. "0001" }, kinds(capped))
    assert.are.equal("hard_cap_dead", capped.actions[1].reason)
    assert.is_false(capped.hardCapDeferred)
    assert.are.equal(100, capped.total)
    assert.are.equal(96, capped.excessBaseline)
    assert.are.equal(now + 0.2, capped.excessStallSince)
  end)

  it("硬上限无同帧阵亡时立即按赏格榜淘汰存活 AI，达到目标内后恢复常规节律", function()
    local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 100 })
    local now = fill_max_bots(population)
    local ranked = { PREFIX .. "0005", PREFIX .. "0003" }
    local capped = step(population, now + 0.5, {
      realCount = 2, frameId = 1, rankedAliveAccountKeys = ranked,
    })
    assert.are.same({ "retire:" .. PREFIX .. "0005" }, kinds(capped))
    assert.are.equal("hard_cap_bounty_board", capped.actions[1].reason)
    assert.are.equal(100, capped.total)
    assert.is_false(capped.hardCapDeferred)
    local regular = step(population, now, {
      realCount = 1, targetPopulation = 4, frameId = 2,
    })
    assert.is_true(regular.patrol)
    assert.are.equal(0, #regular.actions)
    local forced = step(population, now + 10, {
      realCount = 1, targetPopulation = 4, frameId = 3,
      rankedAliveAccountKeys = ranked,
    })
    assert.are.equal("excess_bounty_board", forced.actions[1].reason)
    assert.are.equal(PREFIX .. "0003", forced.actions[1].accountKey)
  end)

  it("同种子与同一输入序列产生完全一致的补房、退场轨迹", function()
    local function replay()
      local population = ai_population.new({ nextPatrolAt = 0, targetPopulation = 4 })
      local snapshots, actions = {}, {}
      local function apply(now, context)
        local result = step(population, now, context)
        snapshots[#snapshots + 1] = population:snapshot()
        for index = 1, #result.actions do
          local action = result.actions[index]
          actions[#actions + 1] = table.concat({
            action.kind, action.accountKey, action.reason or "",
          }, ":")
        end
        return result
      end
      apply(0, { realCount = 1, frameId = 0 })
      apply(2, {
        realCount = 3, frameId = 1,
        rankedAliveAccountKeys = { PREFIX .. "0003", PREFIX .. "0002", PREFIX .. "0001" },
      })
      population:on_bot_sunk(PREFIX .. "0002", 5, 2)
      apply(4, { realCount = 3, frameId = 3 })
      apply(12, {
        realCount = 4, frameId = 4,
        rankedAliveAccountKeys = { PREFIX .. "0003", PREFIX .. "0001" },
      })
      apply(14, { realCount = 1, frameId = 5 })
      return { snapshots = snapshots, actions = actions, final = population:snapshot() }
    end
    assert.are.same(replay(), replay())
  end)
end)
