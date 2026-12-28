local growth = require("common.domain.growth")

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

local function needed_quarters(level)
  return growth.level_info(level).xpToNext * 4
end

describe("M2 成长与选卡规则", function()
  it("新档主档结构与首选候选精确匹配，32 项等级和前置来自规则表", function()
    assert.are.same({ level = 1, xpQuarters = 0, skills = {}, choices = { 1, 10, 23 } }, growth.new())
    local expected = {
      { 1, 1, nil }, { 2, 2, nil }, { 3, 3, 2 }, { 4, 4, 3 }, { 5, 5, 4 },
      { 6, 2, nil }, { 7, 3, 6 }, { 8, 4, 7 }, { 9, 5, 8 }, { 10, 1, nil },
      { 11, 2, 10 }, { 12, 3, 11 }, { 13, 4, 12 }, { 14, 5, 13 },
      { 15, 2, 10 }, { 16, 3, 15 }, { 17, 4, 16 }, { 18, 5, 17 },
      { 19, 2, nil }, { 20, 3, 19 }, { 21, 4, 20 }, { 22, 5, 21 },
      { 23, 1, nil }, { 24, 2, 23 }, { 25, 3, 24 }, { 26, 4, 25 },
      { 27, 3, nil }, { 28, 6, 27 }, { 29, 9, 28 }, { 30, 12, 29 },
      { 31, 15, 30 }, { 32, 18, 31 },
    }
    for id = 1, 32 do
      local info = growth.skill_info(id)
      assert.are.same(expected[id], { info.id, info.minLevel, info.prerequisite })
      assert.are.equal(id >= 27, info.mustOffer)
    end
    assert.is_nil(growth.skill_info(0))
    assert.is_nil(growth.skill_info(33))
  end)

  it("选卡拒绝未发出的隐藏项、非法前置和无待选提交，且不改动原表", function()
    local initial = growth.new()
    local snapshot = { level = initial.level, choices = { initial.choices[1], initial.choices[2], initial.choices[3] } }
    local hidden = growth.choose(initial, 2, first_index)
    assert.is_false(hidden.ok)
    assert.are.equal("hidden_choice", hidden.reason)
    assert.are.same(snapshot, { level = initial.level, choices = initial.choices })

    local picked = growth.choose(initial, 10, first_index)
    assert.is_true(picked.ok)
    assert.are.same({ 10 }, picked.growth.skills)
    assert.are.same({}, picked.growth.choices)
    assert.are.equal(0, growth.pending_count(picked.growth))
    assert.are.same({ level = 1, xpQuarters = 0, skills = {}, choices = { 1, 10, 23 } }, initial)

    local levelTwo = growth.grant_xp(picked.growth, 400, first_index).growth
    assert.are.same({ 1, 2, 6 }, levelTwo.choices)
    local done = growth.choose(levelTwo, levelTwo.choices[1], first_index)
    assert.is_true(done.ok)
    assert.are.equal(2, #done.growth.skills)
    assert.are.equal(0, growth.pending_count(done.growth))
    assert.are.same({}, done.growth.choices)
    assert.are.equal("no_pending_choice", growth.choose(done.growth, 1, first_index).reason)

    local forged = { level = 2, xpQuarters = 0, skills = {}, choices = { 11 } }
    assert.are.equal("ineligible_skill", growth.choose(forged, 11, first_index).reason)
    assert.are.equal("invalid_skill", growth.choose(initial, 99, first_index).reason)
  end)

  it("同链前置逐级生效，跨级补选按已学数加一逐次发牌", function()
    assert.is_false(growth.is_legal(3, { 3 }, 3))
    assert.is_false(growth.is_legal(2, {}, 1))
    assert.is_true(growth.is_legal(2, {}, 2))
    assert.is_false(growth.is_legal(2, { 2 }, 3))

    local value = { level = 6, xpQuarters = 0, skills = {}, choices = { 1, 10, 23 } }
    for count = 1, 6 do
      local beforeChoices = value.choices
      assert.is_true(#beforeChoices >= 1 and #beforeChoices <= 3)
      local chosen = beforeChoices[1]
      assert.is_true(growth.is_legal(chosen, value.skills, #value.skills + 1))
      local result = growth.choose(value, chosen, first_index)
      assert.is_true(result.ok)
      value = result.growth
      assert.are.equal(count, #value.skills)
      assert.are.equal(6 - count, growth.pending_count(value))
      assert.are.equal(count < 6 and 3 or 0, #value.choices)
    end
    assert.are.same({}, value.choices)
  end)

  it("升级必出占格且只沿连续舰体链出现，最低等级未到的升级项不提前必出", function()
    local hullChoices = growth.deal({ level = 18, skills = {} }, first_index)
    assert.are.same({ 1, 10, 23 }, hullChoices)

    local skills = { 1, 10, 23 }
    for _, id in ipairs({ 2, 6, 11, 15, 19 }) do
      skills[#skills + 1] = id
    end
    local choices = growth.deal({ level = 3, skills = skills }, first_index)
    assert.is_true(contains(choices, 27))
    assert.are.equal(3, #choices)

    local after27 = {}
    for index = 1, #skills do after27[#after27 + 1] = skills[index] end
    after27[#after27 + 1] = 27
    assert.is_false(contains(growth.legal_skills(after27, 4), 28))
    after27 = { 27, 28 }
    assert.is_false(contains(growth.legal_skills(after27, 8), 29))
    assert.is_true(contains(growth.legal_skills(after27, 9), 29))
  end)

  it("18 级两卡与选 10 后 19 级三卡的规格路径精确复现", function()
    local skills = {}
    for id = 1, 9 do skills[#skills + 1] = id end
    for id = 19, 26 do skills[#skills + 1] = id end
    local value = { level = 18, xpQuarters = 0, skills = skills, choices = growth.deal({ level = 18, skills = skills }, first_index) }
    assert.are.same({ 10, 27 }, value.choices)

    local picked = growth.choose(value, 10, first_index)
    assert.is_true(picked.ok)
    assert.are.same({}, picked.growth.choices)
    local leveled = growth.grant_xp(picked.growth, needed_quarters(18), first_index)
    assert.is_true(leveled.ok)
    assert.are.equal(19, leveled.growth.level)
    assert.are.same({ 11, 15, 27 }, leveled.growth.choices)
  end)

  it("自 18 级连选 27 至 32 后 24 级一卡、选 10 后 25 级两卡", function()
    local skills = {}
    for id = 1, 9 do skills[#skills + 1] = id end
    for id = 19, 26 do skills[#skills + 1] = id end
    local value = { level = 18, xpQuarters = 0, skills = skills, choices = { 10, 27 } }
    value = growth.choose(value, 27, first_index).growth

    for nextLevel = 19, 23 do
      local expectedHull = nextLevel + 9
      value = growth.grant_xp(value, needed_quarters(value.level), first_index).growth
      assert.are.equal(nextLevel, value.level)
      assert.is_true(contains(value.choices, expectedHull))
      assert.are.equal(2, #value.choices)
      assert.is_true(contains(value.choices, 10))
      value = growth.choose(value, expectedHull, first_index).growth
    end

    value = growth.grant_xp(value, needed_quarters(23), first_index).growth
    assert.are.equal(24, value.level)
    assert.are.same({ 10 }, value.choices)
    value = growth.choose(value, 10, first_index).growth
    assert.are.same({}, value.choices)
    value = growth.grant_xp(value, needed_quarters(24), first_index).growth
    assert.are.equal(25, value.level)
    assert.are.same({ 11, 15 }, value.choices)
  end)

  it("经验以四分之一为本级整数单位，跨级保留余数，32 级封顶不做除法且待选可完成", function()
    local value = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} }
    value = growth.grant_xp_fraction(value, 1, 4).growth
    assert.are.equal(150, value.xpQuarters)
    value = growth.grant_xp_fraction(value, 1, 4).growth
    assert.are.equal(300, value.xpQuarters)
    assert.are.equal(700, growth.cumulative_xp_quarters(value))
    assert.is_false(growth.grant_xp(value, 0.5).ok)

    value = { level = 1, xpQuarters = 100, skills = {}, choices = { 1, 10, 23 } }
    value = growth.grant_xp(value, 400).growth
    assert.are.equal(2, value.level)
    assert.are.equal(100, value.xpQuarters)

    value = { level = 31, xpQuarters = 0, skills = {}, choices = {} }
    value = growth.grant_xp(value, needed_quarters(31) + 9999).growth
    assert.are.equal(32, value.level)
    assert.are.equal(0, value.xpQuarters)
    assert.are.equal(30250 * 4, growth.cumulative_xp_quarters(value))
    value = growth.grant_xp_fraction(value, 1, 2).growth
    value = growth.grant_xp(value, 999999).growth
    assert.are.equal(32, value.level)
    assert.are.equal(0, value.xpQuarters)
    assert.are.equal(1150, growth.level_info(32).killXp)
    assert.are.equal(1100, growth.level_info(32).baseBounty)
    assert.are.equal(3600, growth.level_info(32).baseHp)

    local nearMax = { level = 32, xpQuarters = 0, skills = {}, choices = {} }
    for id = 1, 30 do nearMax.skills[id] = id end
    nearMax = growth.ensure_choices(nearMax, first_index)
    assert.is_true(growth.pending_count(nearMax) > 0)
    while growth.pending_count(nearMax) > 0 do
      local before = #nearMax.skills
      nearMax = growth.choose(nearMax, nearMax.choices[1], first_index).growth
      assert.are.equal(before + 1, #nearMax.skills)
    end
    assert.are.equal(32, #nearMax.skills)
    assert.are.same({}, nearMax.choices)
  end)

  it("grant_xp 末尾 maxLevel=2 停在 2 级 150/150 且选卡可继续，缺省仍升过 2 级", function()
    local base = { level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }
    local cappedResult = growth.grant_xp(base, 400 + 600 + 9999, first_index, 2)
    assert.is_true(cappedResult.ok)
    assert.are.equal(1, cappedResult.levelsGained)
    local capped = cappedResult.growth
    assert.are.equal(2, capped.level)
    assert.are.equal(600, capped.xpQuarters)
    assert.are.equal(1000, growth.cumulative_xp_quarters(capped))
    assert.are.equal(1, growth.pending_count(capped))
    assert.are.equal(3, #capped.choices)

    capped = growth.grant_xp_fraction(capped, 1, 2, first_index, 2).growth
    assert.are.equal(600, capped.xpQuarters)
    local chosen = growth.choose(capped, capped.choices[1], first_index)
    assert.is_true(chosen.ok)
    assert.are.equal(2, #chosen.growth.skills)
    assert.are.same({}, chosen.growth.choices)
    local stillCapped = growth.grant_xp(chosen.growth, 9999, first_index, 2).growth
    assert.are.equal(2, stillCapped.level)
    assert.are.equal(600, stillCapped.xpQuarters)
    assert.are.same({}, stillCapped.choices)

    local defaultResult = growth.grant_xp(base, 1000, first_index)
    assert.is_true(defaultResult.ok)
    assert.are.equal(3, defaultResult.growth.level)
    assert.are.equal(0, defaultResult.growth.xpQuarters)
    assert.are.equal("invalid_level_cap", growth.grant_xp(base, 100, nil, 0).reason)
    assert.are.equal("invalid_level_cap", growth.grant_xp(base, 100, nil, 33).reason)
  end)

  it("大额奖励在累加前封顶，低级联调配置拒绝接管已超限档", function()
    local value = { level = 3, xpQuarters = 4, skills = { 10, 19, 27 }, choices = {} }
    local full = growth.grant_xp(value, math.maxinteger).growth
    assert.are.same({ 32, 0 }, { full.level, full.xpQuarters })
    assert.are.equal("invalid_level_cap", growth.grant_xp(value, 100, nil, 2).reason)
    assert.are.equal("invalid_xp", growth.grant_xp_fraction(value, math.maxinteger, 1).reason)
  end)

  it("普通复活一级只清本级经验，多级降一级移除最后学会项并重发含必出的候选", function()
    local levelOne = { level = 1, xpQuarters = 300, skills = { 10 }, choices = {} }
    local revivedOne = growth.apply_death_penalty(levelOne, first_index).growth
    assert.are.same({ level = 1, xpQuarters = 0, skills = { 10 }, choices = {} }, revivedOne)

    local eight = {
      level = 8, xpQuarters = 300,
      skills = { 10, 19, 27, 20, 21, 22, 28 },
      choices = { 1, 2, 6 },
    }
    local result = growth.apply_death_penalty(eight, first_index)
    assert.is_true(result.ok)
    assert.are.equal(28, result.removedSkill)
    assert.are.same({ 10, 19, 27, 20, 21, 22 }, result.growth.skills)
    assert.are.equal(7, result.growth.level)
    assert.are.equal(0, result.growth.xpQuarters)
    assert.are.same({ 1, 2, 28 }, result.growth.choices)
    assert.are.equal("hidden_choice", growth.choose(result.growth, 6, first_index).reason)
    assert.are.equal(8, eight.level)
    assert.are.equal(28, eight.skills[#eight.skills])
  end)
end)
