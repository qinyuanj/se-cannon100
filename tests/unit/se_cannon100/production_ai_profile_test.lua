local constants = require("common.core.constants")
local profile_schema = require("server.rules.profile_schema")
local production_ai_profile = require("server.rules.production_ai_profile")

local function valid(memory)
  local ok, reason = profile_schema.validate_profile(memory.profile)
  assert.is_true(ok, tostring(reason))
end

describe("正式服 AI 内存档案", function()
  it("创建即符合档案 schema，并按同一种子确定性选择首选技能", function()
    local first = production_ai_profile.new("production_ai_0001", 5, 42)
    local second = production_ai_profile.new("production_ai_0001", 5, 42)
    assert.are.equal(constants.ACTOR_KINDS.PRODUCTION_AI, first.profile.actorKind)
    valid(first)

    local pending = production_ai_profile.next_pending_choice(first)
    assert.are.same({ skillId = 10, choiceNumber = 1 }, pending)
    assert.is_true(production_ai_profile.choose_pending(first).ok)
    assert.is_true(production_ai_profile.choose_pending(second).ok)
    assert.are.same({ 10 }, first.profile.growth.skills)
    assert.are.same({}, first.profile.growth.choices)
    assert.are.same({
      growth = first.profile.growth,
      rngState = first.rngState,
      wallet = first.profile.wallet,
      statistics = first.profile.statistics.entry,
    }, {
      growth = second.profile.growth,
      rngState = second.rngState,
      wallet = second.profile.wallet,
      statistics = second.profile.statistics.entry,
    })
    valid(first)
  end)

  it("存活击杀同步经验与赏金，阵亡后奖励先挂起并在复活惩罚后补入", function()
    local memory = production_ai_profile.new("production_ai_0002", 5, 7)
    assert.is_true(production_ai_profile.choose_pending(memory).ok)
    assert.is_true(production_ai_profile.grant_xp(memory, 400).levelsGained == 1)
    assert.is_true(production_ai_profile.choose_pending(memory).ok)
    assert.are.equal(2, memory.profile.growth.level)

    production_ai_profile.credit_kill(memory, { beri = 60, xpQuarters = 200 }, true)
    assert.are.equal(60, memory.profile.wallet.beriBalance)
    assert.are.equal(60, memory.profile.statistics.entry.bountyEarned)
    assert.are.equal(200, memory.profile.growth.xpQuarters)
    valid(memory)

    local before = profile_schema.clone_profile(memory.profile)
    local rngBefore = memory.rngState
    production_ai_profile.credit_kill(memory, { beri = 70, xpQuarters = 400 }, false)
    assert.are.same(before.growth, memory.profile.growth)
    assert.are.equal(130, memory.profile.wallet.beriBalance)
    assert.are.equal(130, memory.profile.statistics.entry.bountyEarned)
    local penalty = assert(production_ai_profile.prepare_death_penalty(memory))
    assert.are.equal(rngBefore, memory.rngState)
    assert.is_true(production_ai_profile.commit_respawn(memory, penalty))
    assert.are.equal(1, memory.profile.growth.level)
    assert.are.equal(130, memory.profile.statistics.entry.bountyEarned)
    assert.is_true(production_ai_profile.commit_posthumous(memory).xpQuarters == 400)
    assert.are.equal(2, memory.profile.growth.level)
    assert.are.equal(0, memory.profile.growth.xpQuarters)
    assert.are.same({ xpQuarters = 0 }, memory.pendingPosthumous)
    assert.are.same({ xpQuarters = 0 }, production_ai_profile.commit_posthumous(memory))
    assert.are.equal(130, memory.profile.wallet.beriBalance)
    assert.are.equal(130, memory.profile.statistics.entry.bountyEarned)
    valid(memory)
  end)

  it("相同种子重放相同技能选择、击杀与复活随机轨迹", function()
    local function replay()
      local memory = production_ai_profile.new("production_ai_0003", 5, 20261231)
      assert.is_true(production_ai_profile.choose_pending(memory).ok)
      assert.is_true(production_ai_profile.grant_xp(memory, 400).levelsGained == 1)
      assert.is_true(production_ai_profile.choose_pending(memory).ok)
      production_ai_profile.credit_kill(memory, { beri = 60, xpQuarters = 200 }, false)
      production_ai_profile.credit_pickup(memory, { beri = 50, xpQuarters = 75 })
      local penalty = assert(production_ai_profile.prepare_death_penalty(memory))
      assert.is_true(production_ai_profile.commit_respawn(memory, penalty))
      assert.are.equal(200, production_ai_profile.commit_posthumous(memory).xpQuarters)
      valid(memory)
      return {
        growth = memory.profile.growth,
        wallet = memory.profile.wallet,
        statistics = memory.profile.statistics.entry,
        rngState = memory.rngState,
        pending = memory.pendingPosthumous,
      }
    end
    assert.are.same(replay(), replay())
  end)
end)
