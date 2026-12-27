local replay = require("tests.support.m2_revive_replay")

describe("M2 三路复活 720 组离线重放", function()
  it("生产 store/ledger/revival 在 5 事件 120 排列 × 6 切换点下全部通过且逐组数值自洽", function()
    local summary = replay.run_all()
    assert.are.equal(120, summary.permutationsCount)
    assert.are.equal(6, summary.cutPointsPerPermutation)
    assert.are.equal(720, summary.total)
    assert.are.equal(720, summary.passed, replay.format_summary(summary))
    assert.are.same({ normal = 240, revive_now = 240, revive_safe = 240 }, summary.byRoute)
    assert.are.equal(0, summary.failed)
    for cut = 0, 5 do
      assert.are.equal(120, summary.byCutPoint[cut], "切换点 k=" .. cut .. " 应 120 组全过")
    end

    for index, row in ipairs(summary.rows) do
      assert.is_true(row.passed, "第 " .. index .. " 组失败: " .. table.concat(row.problems or {}, "; "))
      assert.are.equal(1, row.deathHistoryCount)
      assert.are.equal(1, row.settleMutations)
      if row.settlementMode == "revive_safe" then
        assert.are.equal(8, row.level)
        assert.are.equal(8, row.cannonCount)
      else
        assert.are.equal(7, row.level)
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
