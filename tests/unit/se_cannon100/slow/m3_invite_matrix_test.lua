local activity_catalog = require("common.m3.activity_catalog")
local activity_ledger = require("server.rules.m3.activity_ledger")

-- 生成 1..n 的全部 n! 种确定性排列（不依赖 pairs 或随机数）。
local function generate_permutations(items)
  local result = {}
  local current = {}
  local n = #items
  for i = 1, n do
    current[i] = items[i]
  end

  local function backtrack(pos)
    if pos > n then
      local copy = {}
      for i = 1, n do
        copy[i] = current[i]
      end
      result[#result + 1] = copy
      return
    end
    for i = pos, n do
      current[pos], current[i] = current[i], current[pos]
      backtrack(pos + 1)
      current[pos], current[i] = current[i], current[pos]
    end
  end

  backtrack(1)
  return result
end

local EXPECTED_THRESHOLDS = { 1, 3, 5, 10, 20 }
local EXPECTED_TOTAL_DIAMONDS = 12820
local EXPECTED_PERMUTATIONS = 720

describe("M3 邀新 6 返回值 720 组排列重放两遍矩阵", function()
  it("6 种已就绪返回值 {0,1,3,5,10,20} 的 720 种排列各重放两遍，累计 20 人恒发 12,820 钻", function()
    local samples = { 0, 1, 3, 5, 10, 20 }
    local perms = generate_permutations(samples)
    assert.are.equal(EXPECTED_PERMUTATIONS, #perms)

    local verifiedCount = 0
    for permIdx = 1, #perms do
      local perm = perms[permIdx]
      local state = activity_ledger.new_state()
      local prevDiamonds = 0
      local prevHighest = 0

      -- 第一遍：按当前排列依次输入 6 种返回值
      for step = 1, #perm do
        local count = perm[step]
        local res
        state, res = activity_ledger.reconcile_invite_rewards(state, {
          isShareStatsReady = true,
          metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
          mapShareEnterCount = count,
        })
        assert.is_true(res.ok, "排列 #" .. permIdx .. " 第一遍第 " .. step .. " 步失败")
        assert.is_true(res.grantedDiamonds >= 0)
        assert.is_true(state.wallet.diamonds >= prevDiamonds)
        assert.is_true(state.invite.highestObservedCount >= prevHighest)
        prevDiamonds = state.wallet.diamonds
        prevHighest = state.invite.highestObservedCount
      end

      assert.are.equal(EXPECTED_TOTAL_DIAMONDS, state.wallet.diamonds)
      assert.are.equal(EXPECTED_TOTAL_DIAMONDS, state.invite.totalGrantedDiamonds)
      assert.are.equal(20, state.invite.highestObservedCount)
      for _, threshold in ipairs(EXPECTED_THRESHOLDS) do
        assert.is_true(state.invite.claimedThresholds[threshold])
      end

      -- 第二遍：按同一排列再次重放全部 6 种返回值，恒定零增量、零回退
      for step = 1, #perm do
        local count = perm[step]
        local res
        state, res = activity_ledger.reconcile_invite_rewards(state, {
          isShareStatsReady = true,
          metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
          mapShareEnterCount = count,
        })
        assert.is_true(res.ok, "排列 #" .. permIdx .. " 第二遍第 " .. step .. " 步失败")
        assert.is_false(res.mutated)
        assert.are.equal(0, res.grantedDiamonds)
        assert.are.same({}, res.unlockedThresholds)
        assert.are.equal(EXPECTED_TOTAL_DIAMONDS, state.wallet.diamonds)
        assert.are.equal(20, state.invite.highestObservedCount)
      end

      verifiedCount = verifiedCount + 1
    end

    assert.are.equal(EXPECTED_PERMUTATIONS, verifiedCount)
  end)

  it("含 IsShareStatsReady==false 返回 0 的 6 种输入按 720 种排列重放两遍，不清空进度且恒发 12,820 钻", function()
    local samples = {
      { ready = false, count = 0 },
      { ready = true, count = 1 },
      { ready = true, count = 3 },
      { ready = true, count = 5 },
      { ready = true, count = 10 },
      { ready = true, count = 20 },
    }
    local perms = generate_permutations(samples)
    assert.are.equal(EXPECTED_PERMUTATIONS, #perms)

    for permIdx = 1, #perms do
      local perm = perms[permIdx]
      local state = activity_ledger.new_state()

      for pass = 1, 2 do
        for step = 1, #perm do
          local sample = perm[step]
          local prevHighest = state.invite.highestObservedCount
          local prevDiamonds = state.wallet.diamonds
          local res
          state, res = activity_ledger.reconcile_invite_rewards(state, {
            isShareStatsReady = sample.ready,
            metricSource = activity_catalog.INVITE_METRIC_SOURCES.MAP_SHARE_ENTER_COUNT,
            mapShareEnterCount = sample.count,
          })
          assert.is_true(res.ok, "未就绪排列 #" .. permIdx .. " 第 " .. pass .. " 遍第 " .. step .. " 步失败")
          if not sample.ready then
            assert.are.equal("share_stats_not_ready", res.reason)
            assert.is_false(res.mutated)
            assert.are.equal(0, res.grantedDiamonds)
            assert.are.equal(prevHighest, state.invite.highestObservedCount)
            assert.are.equal(prevDiamonds, state.wallet.diamonds)
          end
          if pass == 2 then
            assert.is_false(res.mutated)
            assert.are.equal(0, res.grantedDiamonds)
          end
        end
        assert.are.equal(EXPECTED_TOTAL_DIAMONDS, state.wallet.diamonds)
        assert.are.equal(EXPECTED_TOTAL_DIAMONDS, state.invite.totalGrantedDiamonds)
        assert.are.equal(20, state.invite.highestObservedCount)
      end

      -- 穿插总人次 GetEnterSharedMapTimes 必须被显式拒绝且不污染结果
      local afterBad, badRes = activity_ledger.reconcile_invite_rewards(state, {
        isShareStatsReady = true,
        metricSource = activity_catalog.INVITE_METRIC_SOURCES.ENTER_SHARED_MAP_TIMES,
        mapShareEnterCount = 99,
      })
      assert.is_false(badRes.ok)
      assert.are.equal("forbidden_total_enter_times_metric", badRes.reason)
      assert.are.equal(EXPECTED_TOTAL_DIAMONDS, afterBad.wallet.diamonds)
    end
  end)
end)
