local datastore_fixture = require("tests.support.datastore_fixture")
local growth_ledger = require("server.rules.growth_ledger")
local revival = require("server.rules.revival")
local replay = require("tests.support.m2_revive_replay")

local function has_problem(row, label)
  for _, problem in ipairs(row.problems or {}) do
    if problem:find(label, 1, true) ~= nil then return true end
  end
  return false
end

local function with_patches(patches, fn)
  local originals = {}
  for index, patch in ipairs(patches) do
    originals[index] = patch.target[patch.key]
    patch.target[patch.key] = patch.value
  end
  local ok, result = pcall(fn)
  for index = #patches, 1, -1 do
    local patch = patches[index]
    patch.target[patch.key] = originals[index]
  end
  if not ok then error(result, 0) end
  return result
end

describe("M2 三路复活 720 组离线重放", function()
  it("生产 store/ledger/revival 在 5 事件 120 排列 × 6 切换点下全部通过且逐组数值自洽", function()
    local summary = replay.run_all()
    assert.are.equal(120, summary.permutationsCount)
    assert.are.equal(6, summary.cutPointsPerPermutation)
    assert.are.equal(720, summary.total)
    assert.are.equal(720, summary.passed, replay.format_summary(summary))
    assert.are.same({ normal = 240, revive_now = 240, revive_safe = 240 }, summary.byRoute)
    assert.are.same({ A = 540, B = 180 }, summary.byExpectedWriter)
    assert.are.same({ A = 540, B = 180 }, summary.bySettlementWriter)
    assert.are.equal(432, summary.pendingPauseChecks)
    assert.are.equal(1440, summary.staleWriterRejections)
    assert.are.equal(0, summary.failed)
    for cut = 0, 5 do
      assert.are.equal(120, summary.byCutPoint[cut], "切换点 k=" .. cut .. " 应 120 组全过")
    end

    for index, row in ipairs(summary.rows) do
      assert.is_true(row.passed, "第 " .. index .. " 组失败: " .. table.concat(row.problems or {}, "; "))
      assert.are.equal(row.expectedWriter, row.settlementWriter)
      assert.are.equal(1, row.deathHistoryCount)
      assert.are.equal(1, row.settleMutations)
      assert.are.equal(2, row.staleWriterRejections)
      assert.are.equal(row.settlementMode == "revive_now" and 0 or 1, row.reviveNowLeft)
      assert.are.equal(row.settlementMode == "revive_safe" and 0 or 1, row.reviveSafeLeft)
      assert.are.equal(110, row.beriBalance)
      assert.are.equal(195.456, row.shieldUntil)
      if row.settlementMode == "revive_safe" then
        assert.are.equal(8, row.level)
        assert.are.equal(500, row.xpQuarters)
        assert.are.equal(8, row.cannonCount)
      else
        assert.are.equal(7, row.level)
        assert.are.equal(200, row.xpQuarters)
        assert.are.equal(4, row.cannonCount)
      end
      assert.is_not_nil(row.newVoyageId)
    end

    local csvLines = 0
    for line in (replay.format_csv_rows(summary) .. "\n"):gmatch("([^\n]*)\n") do
      if line ~= "" then csvLines = csvLines + 1 end
    end
    assert.are.equal(721, csvLines)
  end)

  it("A 拒绝结算时不能由 B 顶替预期写入者", function()
    local original_settle = revival.settle
    local row = with_patches({
      {
        target = revival,
        key = "settle",
        value = function(ctx, params, nowSeconds)
          local lease = ctx.profileStore:get_active_lease(params.accountKey)
          if params.entryId == "entry-owner-A" and lease and lease.entryId == "entry-owner-A" then
            return {
              ok = false,
              settled = false,
              mutated = false,
              idempotentReplay = false,
              reason = "injected_refuse_writer_A",
            }
          end
          return original_settle(ctx, params, nowSeconds)
        end,
      },
    }, function()
      return replay.run_group({
        permIndex = 1,
        cutPoint = 1,
        order = { "use_now", "countdown", "wait_buy_ammo", "inflight_kill", "use_safe" },
      })
    end)
    assert.are.equal(false, row.passed)
    assert.are.equal("A", row.expectedWriter)
    assert.are.equal("B", row.settlementWriter)
    assert.is_true(has_problem(row, "expected_writer_A"), table.concat(row.problems, "; "))
  end)

  it("待结算购物无视暂停时记录真实暂停与恢复失败", function()
    local row = with_patches({
      {
        target = revival,
        key = "set_pause",
        value = function(_, _, nowSeconds)
          return {
            ok = true,
            settled = false,
            mutated = false,
            idempotentReplay = false,
            paused = false,
            remainingSeconds = 1,
            reviveAtSeconds = nowSeconds,
          }
        end,
      },
    }, function()
      return replay.run_group({
        permIndex = 1,
        cutPoint = 0,
        order = { "wait_buy_ammo", "countdown", "inflight_kill", "use_now", "use_safe" },
      })
    end)
    assert.are.equal(false, row.passed)
    assert.are.equal(2, row.pendingPauseChecks)
    assert.is_true(has_problem(row, "shop_pause_open_failed"), table.concat(row.problems, "; "))
  end)

  it("C 接管后实际旧 ledgerA/ledgerB 迟到写必须全部被拒绝", function()
    local original_settle = revival.settle
    local original_ledger_new = growth_ledger.new
    local row = with_patches({
      {
        target = revival,
        key = "settle",
        value = function(ctx, params, nowSeconds)
          if type(params.requestId) == "string"
            and params.requestId:match("^stale_old_[AB]_after_C%-settle$")
            and not ctx.profileStore:get_active_lease(params.accountKey) then
            return {
              ok = true,
              settled = true,
              won = true,
              mutated = true,
              idempotentReplay = false,
            }
          end
          return original_settle(ctx, params, nowSeconds)
        end,
      },
      {
        target = growth_ledger,
        key = "new",
        value = function(config)
          local ledger = original_ledger_new(config)
          local original_reward = ledger.credit_reward
          ledger.credit_reward = function(self, params, nowSeconds)
            if type(params.businessId) == "string"
              and params.businessId:match("^stale_old_[AB]_after_C%-reward$") then
              return { ok = true, mutated = true, idempotentReplay = false }
            end
            return original_reward(self, params, nowSeconds)
          end
          return ledger
        end,
      },
    }, function()
      return replay.run_group({
        permIndex = 1,
        cutPoint = 0,
        order = { "countdown", "inflight_kill", "wait_buy_ammo", "use_now", "use_safe" },
      })
    end)
    assert.are.equal(false, row.passed)
    assert.are.equal(0, row.staleWriterRejections)
    for _, writer in ipairs({ "A", "B" }) do
      for _, action in ipairs({ "settle", "reward" }) do
        local label = "stale_old_" .. writer .. "_after_C_" .. action .. "_rejected"
        assert.is_true(has_problem(row, label), table.concat(row.problems, "; "))
      end
    end
  end)

  it("C 接管落盘的成长、装备与次数损坏时单场立即失败且行数据来自 C", function()
    local original_fixture_new = datastore_fixture.new
    local corrupted = false
    local row = with_patches({
      {
        target = datastore_fixture,
        key = "new",
        value = function(config)
          local backend = original_fixture_new(config)
          local original_open = backend.open_handle
          backend.open_handle = function(self, name, scope, writerTag)
            local handle = original_open(self, name, scope, writerTag)
            if writerTag == "writer-C" then
              local original_update = handle.update
              handle.update = function(storageKey, transformFn)
                return original_update(storageKey, function(currentValue, currentKeyInfo)
                  local nextValue = transformFn(currentValue, currentKeyInfo)
                  if nextValue and not corrupted then
                    corrupted = true
                    nextValue.growth.xpQuarters = 0
                    nextValue.growth.choices = { 1, 2, 6 }
                    nextValue.equipment.owned = { 1, 6, 14, 20 }
                    nextValue.reviveCounts.revive_now = 0
                    nextValue.reviveCounts.revive_safe = 0
                  end
                  return nextValue
                end)
              end
            end
            return handle
          end
          return backend
        end,
      },
    }, function()
      return replay.run_group({
        permIndex = 1,
        cutPoint = 0,
        order = { "countdown", "inflight_kill", "wait_buy_ammo", "use_now", "use_safe" },
      })
    end)
    assert.is_true(corrupted)
    assert.are.equal(false, row.passed)
    assert.are.equal(110, row.beriBalance)
    assert.are.equal(0, row.xpQuarters)
    assert.are.equal(0, row.reviveNowLeft)
    assert.are.equal(0, row.reviveSafeLeft)
    for _, label in ipairs({
      "c_returned_growth_full",
      "c_persisted_growth_full",
      "c_returned_equipment_full",
      "c_persisted_equipment_full",
      "c_returned_revive_counts_full",
      "c_persisted_revive_counts_full",
    }) do
      assert.is_true(has_problem(row, label), table.concat(row.problems, "; "))
    end
  end)
end)
