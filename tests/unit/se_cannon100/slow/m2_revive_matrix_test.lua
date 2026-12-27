local replay = require("tests.support.m2_revive_replay")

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
end)
