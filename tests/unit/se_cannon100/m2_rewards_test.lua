local growth = require("common.m2.growth")
local rewards = require("common.m2.rewards")

local expectedPools = {
  chest = {
    { row = 2, first = 1, last = 20, reward = { beri = 300 } },
    { row = 3, first = 21, last = 35, reward = { beri = 500 } },
    { row = 4, first = 36, last = 50, reward = { beri = 700 } },
    { row = 5, first = 51, last = 60, reward = { beri = 1000 } },
    { row = 6, first = 61, last = 75, reward = { diamonds = 50 } },
    { row = 7, first = 76, last = 85, reward = { diamonds = 100 } },
    { row = 8, first = 86, last = 90, reward = { diamonds = 200 } },
    { row = 9, first = 91, last = 97, reward = { xpQuarters = 150 } },
    { row = 10, first = 98, last = 100, reward = { xpQuarters = 300 } },
  },
  bottle = {
    { row = 11, first = 1, last = 25, reward = { beri = 50 } },
    { row = 12, first = 26, last = 40, reward = { beri = 100 } },
    { row = 13, first = 41, last = 50, reward = { effect = "shield", duration = 10 } },
    { row = 14, first = 51, last = 60, reward = { effect = "speed_boost", duration = 10 } },
    { row = 15, first = 61, last = 70, reward = { effect = "heal", healPercent = 20 } },
    {
      row = 16, first = 71, last = 80,
      reward = { effect = "storm", radius = 50, slowPercent = 50, duration = 10 },
    },
    { row = 17, first = 81, last = 90, reward = { effect = "drift" } },
    { row = 18, first = 91, last = 100, reward = { effect = "seal", duration = 10 } },
  },
}

local function copy(value)
  local result = {}
  for key, item in pairs(value) do
    result[key] = item
  end
  return result
end

local function expected_result(row)
  local result = copy(row.reward)
  result.row = row.row
  return result
end

describe("M2 海面奖励表", function()
  it("两池外部枚举 1..100 的每行边界、收益数值与状态效果精确匹配", function()
    for _, pool in ipairs({ "chest", "bottle" }) do
      local rows = expectedPools[pool]
      assert.are.equal(pool == "chest" and 9 or 8, #rows)
      local seen = {}
      for _, row in ipairs(rows) do
        for roll = row.first, row.last do
          assert.is_nil(seen[roll])
          seen[roll] = true
          local actual, reason = rewards.resolve(pool, roll, 2)
          assert.is_nil(reason)
          assert.are.same(expected_result(row), actual, pool .. " roll " .. roll)
        end
      end
      for roll = 1, 100 do
        assert.is_true(seen[roll], pool .. " roll " .. roll .. " 未覆盖")
      end
    end
  end)

  it("每次解析都返回独立结果表，修改旧结果不影响后续调用", function()
    for _, pool in ipairs({ "chest", "bottle" }) do
      for _, row in ipairs(expectedPools[pool]) do
        local first, firstReason = rewards.resolve(pool, row.first, 2)
        local second, secondReason = rewards.resolve(pool, row.first, 2)
        assert.is_nil(firstReason)
        assert.is_nil(secondReason)
        assert.is_table(first)
        assert.are_not.equal(first, second)
        local snapshot = copy(second)
        for key in pairs(first) do
          first[key] = nil
        end
        first.row = -1
        assert.are.same(snapshot, second)
      end
    end
  end)

  it("宝箱经验按本级所需经验的四分之一单位计算，两次 25% 达 75/150 且累计 175", function()
    for level = 1, growth.MAX_LEVEL do
      local xpToNext = growth.level_info(level).xpToNext
      local quarter, quarterReason = rewards.resolve("chest", 91, level)
      local half, halfReason = rewards.resolve("chest", 98, level)
      assert.is_nil(quarterReason)
      assert.is_nil(halfReason)
      assert.are.same({ row = 9, xpQuarters = xpToNext }, quarter)
      assert.are.same({ row = 10, xpQuarters = xpToNext * 2 }, half)
    end

    local start = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} }
    local first = rewards.resolve("chest", 91, start.level)
    local second = rewards.resolve("chest", 97, start.level)
    assert.are.same({ row = 9, xpQuarters = 150 }, first)
    assert.are.same({ row = 9, xpQuarters = 150 }, second)
    local afterFirst = growth.grant_xp(start, first.xpQuarters).growth
    local afterSecond = growth.grant_xp(afterFirst, second.xpQuarters).growth
    assert.are.equal(150, afterFirst.xpQuarters)
    assert.are.equal(300, afterSecond.xpQuarters)
    assert.are.equal(75, afterSecond.xpQuarters / 4)
    assert.are.equal(150, growth.level_info(2).xpToNext)
    assert.are.equal(175, growth.cumulative_xp_quarters(afterSecond) / 4)
    assert.are.equal(0, start.xpQuarters)
  end)

  it("32 级经验奖励新增为零，累计经验封顶在 30250", function()
    assert.are.equal(0, growth.level_info(32).xpToNext)
    local skills = {}
    for id = 1, growth.SKILL_COUNT do
      skills[id] = id
    end
    local capped = { level = 32, xpQuarters = 0, skills = skills, choices = {} }
    for _, roll in ipairs({ 91, 98 }) do
      local reward, reason = rewards.resolve("chest", roll, capped.level)
      assert.is_nil(reason)
      assert.are.equal(0, reward.xpQuarters)
      local applied = growth.grant_xp(capped, reward.xpQuarters).growth
      assert.are.equal(32, applied.level)
      assert.are.equal(0, applied.xpQuarters)
      assert.are.equal(30250 * 4, growth.cumulative_xp_quarters(applied))
    end
  end)

  it("池名、随机整数与等级不合法时返回 nil 和明确原因", function()
    for _, pool in ipairs({ "", "CHEST", "bottle ", "unknown", 1, true, false, {} }) do
      local result, reason = rewards.resolve(pool, 1, 1)
      assert.is_nil(result)
      assert.are.equal("invalid_pool", reason)
    end
    local badPool, poolReason = rewards.resolve(nil, 1, 1)
    assert.is_nil(badPool)
    assert.are.equal("invalid_pool", poolReason)

    for _, roll in ipairs({ 0, -1, 101, 1.0, 20.5, "20" }) do
      local result, reason = rewards.resolve("chest", roll, 1)
      assert.is_nil(result)
      assert.are.equal("invalid_roll", reason)
    end
    for _, roll in ipairs({ math.huge, -math.huge, 0 / 0 }) do
      local result, reason = rewards.resolve("bottle", roll, 1)
      assert.is_nil(result)
      assert.are.equal("invalid_roll", reason)
    end
    local badRoll, rollReason = rewards.resolve("chest", nil, 1)
    assert.is_nil(badRoll)
    assert.are.equal("invalid_roll", rollReason)
    local boolRoll, boolRollReason = rewards.resolve("chest", true, 1)
    assert.is_nil(boolRoll)
    assert.are.equal("invalid_roll", boolRollReason)

    for _, level in ipairs({ 0, -1, 33, 1.0, 2.5, "2" }) do
      local result, reason = rewards.resolve("chest", 1, level)
      assert.is_nil(result)
      assert.are.equal("invalid_level", reason)
    end
    for _, level in ipairs({ math.huge, -math.huge, 0 / 0 }) do
      local result, reason = rewards.resolve("bottle", 100, level)
      assert.is_nil(result)
      assert.are.equal("invalid_level", reason)
    end
    local badLevel, levelReason = rewards.resolve("bottle", 1, nil)
    assert.is_nil(badLevel)
    assert.are.equal("invalid_level", levelReason)
    local boolLevel, boolLevelReason = rewards.resolve("bottle", 1, false)
    assert.is_nil(boolLevel)
    assert.are.equal("invalid_level", boolLevelReason)
  end)
end)
