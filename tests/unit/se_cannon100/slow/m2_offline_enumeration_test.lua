local growth = require("common.domain.growth")

local function first_index(minimum)
  return minimum
end

local function combinations(pool, chooseCount, startIndex, prefix, result)
  if #prefix == chooseCount then
    local hand = {}
    for index = 1, #prefix do hand[index] = prefix[index] end
    result[#result + 1] = hand
    return
  end
  for index = startIndex, #pool - (chooseCount - #prefix) + 1 do
    prefix[#prefix + 1] = pool[index]
    combinations(pool, chooseCount, index + 1, prefix, result)
    prefix[#prefix] = nil
  end
end

local function all_hands(skills, dealLevel)
  local legal = growth.legal_skills(skills, dealLevel)
  local must, pool = {}, {}
  for _, id in ipairs(legal) do
    if growth.skill_info(id).mustOffer then
      must[#must + 1] = id
    else
      pool[#pool + 1] = id
    end
  end
  local tails = {}
  combinations(pool, math.min(3, #legal) - #must, 1, {}, tails)
  local result = {}
  for _, tail in ipairs(tails) do
    local hand = {}
    for index = 1, #must do hand[index] = must[index] end
    for index = 1, #tail do hand[#hand + 1] = tail[index] end
    table.sort(hand)
    result[#result + 1] = hand
  end
  return result
end

-- 预先排出局部洗牌的交换位置，使生产 deal 精确发出指定合法组合，验证每个组合确实可发出。
local function scripted_rng(skills, dealLevel, targetHand)
  local pool = {}
  for _, id in ipairs(growth.legal_skills(skills, dealLevel)) do
    if not growth.skill_info(id).mustOffer then
      pool[#pool + 1] = id
    end
  end
  local desired = {}
  for _, id in ipairs(targetHand) do
    if not growth.skill_info(id).mustOffer then
      desired[#desired + 1] = id
    end
  end
  local swaps = {}
  for index = 1, #desired do
    local found
    for position = index, #pool do
      if pool[position] == desired[index] then
        found = position
        break
      end
    end
    assert(found, "目标牌不在洗牌池中")
    pool[index], pool[found] = pool[found], pool[index]
    swaps[index] = found
  end
  local cursor = 0
  return function(minimum, maximum)
    cursor = cursor + 1
    assert(cursor <= #swaps, "deal 调用了超出预期的随机次数")
    local value = swaps[cursor]
    assert(value >= minimum and value <= maximum)
    return value
  end
end

local function state_from_mask(mask, bits)
  local skills = {}
  for id = 1, growth.SKILL_COUNT do
    if mask & bits[id] ~= 0 then
      skills[#skills + 1] = id
    end
  end
  return skills
end

describe("M2 全量离线状态枚举", function()
  it("前两级三条首选分支枚举 65 组真实三选一与 18 种学习顺序", function()
    local initial = growth.new()
    local branchCounts, branchOrderCounts = {}, {}
    local expectedCombinations = { [1] = 10, [10] = 35, [23] = 20 }
    local expectedOrders = { [1] = 5, [10] = 7, [23] = 6 }
    local totalCombinations, allOrders = 0, {}

    for _, first in ipairs(initial.choices) do
      local picked = growth.choose(initial, first, first_index)
      assert.is_true(picked.ok)
      local levelTwoResult = growth.grant_xp(picked.growth, 400, first_index)
      assert.is_true(levelTwoResult.ok)
      local levelTwo = levelTwoResult.growth
      assert.are.equal(2, levelTwo.level)
      local hands = all_hands(levelTwo.skills, #levelTwo.skills + 1)
      assert.are.equal(expectedCombinations[first], #hands)
      branchCounts[first] = #hands

      local branchOrders = {}
      for _, targetHand in ipairs(hands) do
        local actualHand = growth.deal(levelTwo, scripted_rng(levelTwo.skills, 2, targetHand))
        assert.are.same(targetHand, actualHand)
        local offered = {
          level = levelTwo.level, xpQuarters = levelTwo.xpQuarters,
          skills = levelTwo.skills, choices = actualHand,
        }
        for _, second in ipairs(actualHand) do
          local chosen = growth.choose(offered, second, first_index)
          assert.is_true(chosen.ok)
          assert.are.equal(2, #chosen.growth.skills)
          assert.are.equal(0, growth.pending_count(chosen.growth))
          local orderKey = first .. ":" .. second
          branchOrders[orderKey] = true
          allOrders[orderKey] = true
        end
      end
      local orderCount = 0
      for _ in pairs(branchOrders) do orderCount = orderCount + 1 end
      assert.are.equal(expectedOrders[first], orderCount)
      branchOrderCounts[first] = orderCount
      totalCombinations = totalCombinations + #hands
    end

    local orderCount = 0
    for _ in pairs(allOrders) do orderCount = orderCount + 1 end
    assert.are.same({ [1] = 10, [10] = 35, [23] = 20 }, branchCounts)
    assert.are.same({ [1] = 5, [10] = 7, [23] = 6 }, branchOrderCounts)
    assert.are.equal(65, totalCombinations)
    assert.are.equal(18, orderCount)
  end)

  it("合并选前等价状态共 209764 个、1270570 条转移、3/2/1 分布 209295/437/32", function()
    local bits = {}
    for id = 1, growth.SKILL_COUNT do bits[id] = 1 << (id - 1) end
    local current = { 0 }
    local totalStates, totalTransitions = 0, 0
    local distribution = { [1] = 0, [2] = 0, [3] = 0 }
    local checkedSamples = 0

    for rank = 1, growth.MAX_LEVEL do
      local nextSet, nextList = {}, {}
      totalStates = totalStates + #current
      for stateIndex, mask in ipairs(current) do
        local skills = state_from_mask(mask, bits)
        assert.are.equal(rank - 1, #skills)
        local legal = growth.legal_skills(skills, rank)
        assert.is_true(#legal >= 1 and #legal <= 32)
        local handSize = math.min(3, #legal)
        distribution[handSize] = distribution[handSize] + 1
        -- 合并不同随机手牌后，任一当前合法技能都能出现在某次合法手牌中，故转移数就是合法可选数。
        totalTransitions = totalTransitions + #legal

        for _, id in ipairs(legal) do
          local nextMask = mask | bits[id]
          if not nextSet[nextMask] then
            nextSet[nextMask] = true
            nextList[#nextList + 1] = nextMask
          end
        end

        if stateIndex % 997 == 1 then
          local offeredValue = { level = rank, xpQuarters = 0, skills = skills }
          local hand = growth.deal(offeredValue, first_index)
          assert.are.equal(handSize, #hand)
          local handSet = {}
          for _, id in ipairs(hand) do
            assert.is_true(growth.is_legal(id, skills, rank))
            handSet[id] = true
          end
          offeredValue.choices = hand
          local chosen = growth.choose(offeredValue, hand[1], first_index)
          assert.is_true(chosen.ok)
          assert.are.equal(rank, #chosen.growth.skills)
          local hiddenId = handSet[1] and 2 or 1
          while handSet[hiddenId] do hiddenId = hiddenId + 1 end
          assert.are.equal("hidden_choice", growth.choose(offeredValue, hiddenId, first_index).reason)
          checkedSamples = checkedSamples + 1
        end
      end
      current = nextList
    end

    assert.is_true(checkedSamples > 100)
    assert.are.equal(209764, totalStates)
    assert.are.equal(1270570, totalTransitions)
    assert.are.same({ [1] = 32, [2] = 437, [3] = 209295 }, distribution)
  end)
end)
