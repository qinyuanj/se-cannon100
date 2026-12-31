-- M3-B2 240 种净击杀乱序重放离线矩阵：
-- 组 A（120 组）：空存档起步下 5 个净击杀修订乱序提交主档快照，只按修订号接收更新值，终态写回实际净击杀。
-- 组 B（120 组）：已有 +5 存档起步下 5 个修订乱序提交、旧服滞后高分快照拦截、瞬态写失败重试与终态复放。
local history_schema = require("common.domain.history_rank_schema")
local history_sync = require("server.rules.history_rank_sync")
local m3_helpers = require("tests.support.m3_test_helpers")

local NET_KILLS_ARCHIVE = history_schema.BOARD_SPECS[history_schema.BOARD_IDS.NET_KILLS].archiveName

local function count_strict_prefix_maxima(perm, initialRevision)
  local maxRev = initialRevision
  local accepted = 0
  for i = 1, #perm do
    if perm[i].revision > maxRev then
      maxRev = perm[i].revision
      accepted = accepted + 1
    end
  end
  return accepted
end

local function snapshot_for(step)
  return history_schema.new_history_stats({
    revision = step.revision,
    totalKills = 100,
    totalDeaths = 100 - step.value,
    dirtyBoards = { [history_schema.BOARD_IDS.NET_KILLS] = true },
    boardRevisions = { [history_schema.BOARD_IDS.NET_KILLS] = step.revision },
  })
end

local function build_cold_start_steps()
  local stats = history_schema.new_history_stats()
  local steps = {}
  history_schema.record_kill(stats, 2)
  steps[1] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 3)
  steps[2] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_kill(stats, 4)
  steps[3] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 5)
  steps[4] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_kill(stats, 1)
  steps[5] = { revision = stats.revision, value = stats.netKills }
  return steps
end

local function build_resume_steps()
  local stats = history_schema.new_history_stats({
    revision = 10,
    totalKills = 12,
    totalDeaths = 7,
  })
  local steps = {}
  history_schema.record_death(stats, 2)
  steps[1] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 3)
  steps[2] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 4)
  steps[3] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_kill(stats, 5)
  steps[4] = { revision = stats.revision, value = stats.netKills }
  history_schema.record_death(stats, 3)
  steps[5] = { revision = stats.revision, value = stats.netKills }
  return steps
end

local function new_syncer(accountKey, initialStats, initialNow, seededNetRaw)
  local port = m3_helpers.make_archive_port()
  if seededNetRaw ~= nil then
    port:set_raw(accountKey, NET_KILLS_ARCHIVE, seededNetRaw)
  end
  local syncer = history_sync.new({ port = port })
  syncer:enter(accountKey, initialStats, initialNow, {
    entryId = "entry-" .. accountKey,
    playerRef = accountKey,
    staggerOffsetSeconds = 5,
  })
  return syncer, port
end

describe("M3-B2 240 组净击杀乱序重放离线矩阵", function()
  it("冷启动 120 组与跨服续接 120 组共 240 种乱序重放全部按修订号收敛到最新编码值", function()
    local coldSteps = build_cold_start_steps()
    assert.are.same({
      { revision = 1, value = 2 },
      { revision = 2, value = -1 },
      { revision = 3, value = 3 },
      { revision = 4, value = -2 },
      { revision = 5, value = -1 },
    }, coldSteps)
    local resumeSteps = build_resume_steps()
    assert.are.same({
      { revision = 11, value = 3 },
      { revision = 12, value = 0 },
      { revision = 13, value = -4 },
      { revision = 14, value = 1 },
      { revision = 15, value = -2 },
    }, resumeSteps)

    local coldPerms = m3_helpers.generate_permutations(coldSteps)
    local resumePerms = m3_helpers.generate_permutations(resumeSteps)
    assert.are.equal(120, #coldPerms)
    assert.are.equal(120, #resumePerms)

    local totalCases = 0
    local passedCases = 0
    local coldAcceptedTotal = 0
    local coldStaleRejectedTotal = 0
    local coldPostReplayRejected = 0

    for idx, perm in ipairs(coldPerms) do
      totalCases = totalCases + 1
      local accountKey = string.format("cold_%03d", idx)
      local syncer, port = new_syncer(accountKey, history_schema.new_history_stats(), 0)
      local acceptedCount = 0
      local staleRejectedCount = 0
      for _, step in ipairs(perm) do
        if syncer:record_committed_profile(accountKey, snapshot_for(step), 0) then
          acceptedCount = acceptedCount + 1
        else
          staleRejectedCount = staleRejectedCount + 1
        end
      end
      local expectedAccepted = count_strict_prefix_maxima(perm, 0)
      assert.are.equal(expectedAccepted, acceptedCount)
      assert.are.equal(5 - expectedAccepted, staleRejectedCount)
      coldAcceptedTotal = coldAcceptedTotal + acceptedCount
      coldStaleRejectedTotal = coldStaleRejectedTotal + staleRejectedCount

      local tick = syncer:tick(5)
      assert.are.equal(1, tick.attempted)
      assert.are.equal(1, tick.succeeded)
      local expectedEncoded = history_schema.encode_board_value(history_schema.BOARD_IDS.NET_KILLS, -1)
      assert.are.equal(expectedEncoded, port:peek_raw(accountKey, NET_KILLS_ARCHIVE))
      assert.are.equal(0, syncer:get_account_state(accountKey).boards.net_kills.writeFailures)

      for i = 1, #coldSteps do
        assert.is_false(syncer:record_committed_profile(accountKey, snapshot_for(coldSteps[i]), 5))
        coldPostReplayRejected = coldPostReplayRejected + 1
      end
      local replayTick = syncer:tick(65)
      assert.are.equal(0, replayTick.attempted)
      assert.are.equal(expectedEncoded, port:peek_raw(accountKey, NET_KILLS_ARCHIVE))
      passedCases = passedCases + 1
    end

    assert.are.equal(274, coldAcceptedTotal)
    assert.are.equal(326, coldStaleRejectedTotal)
    assert.are.equal(600, coldPostReplayRejected)

    local resumeAcceptedTotal = 0
    local resumeStaleRejectedTotal = 0
    local legacyLateRejected = 0
    local faultRecoveredCount = 0

    for idx, perm in ipairs(resumePerms) do
      totalCases = totalCases + 1
      local accountKey = string.format("resume_%03d", idx)
      local initialStats = history_schema.new_history_stats({
        revision = 10,
        totalKills = 12,
        totalDeaths = 7,
        boardRevisions = { [history_schema.BOARD_IDS.NET_KILLS] = 10 },
        syncedRevisions = { [history_schema.BOARD_IDS.NET_KILLS] = 10 },
      })
      local seeded = history_schema.encode_board_value(
        history_schema.BOARD_IDS.NET_KILLS,
        5
      )
      local syncer, port = new_syncer(accountKey, initialStats, 0, seeded)

      local acceptedCount = 0
      local staleRejectedCount = 0
      for i, step in ipairs(perm) do
        if syncer:record_committed_profile(accountKey, snapshot_for(step), 0) then
          acceptedCount = acceptedCount + 1
        else
          staleRejectedCount = staleRejectedCount + 1
        end
        if i == 3 then
          local legacyLate = snapshot_for({ revision = 10, value = 99 })
          assert.is_false(syncer:record_committed_profile(accountKey, legacyLate, 0))
          legacyLateRejected = legacyLateRejected + 1
        end
      end
      local expectedAccepted = count_strict_prefix_maxima(perm, 10)
      assert.are.equal(expectedAccepted, acceptedCount)
      assert.are.equal(5 - expectedAccepted, staleRejectedCount)
      resumeAcceptedTotal = resumeAcceptedTotal + acceptedCount
      resumeStaleRejectedTotal = resumeStaleRejectedTotal + staleRejectedCount

      port:queue_write_fault(accountKey, NET_KILLS_ARCHIVE, "unavailable", "transient")
      local failed = syncer:tick(5)
      assert.are.equal(1, failed.attempted)
      assert.are.equal(1, failed.failed)
      assert.is_true(syncer:get_account_state(accountKey).dirtyBoards.net_kills)
      local retried = syncer:tick(10)
      assert.are.equal(1, retried.attempted)
      assert.are.equal(1, retried.succeeded)
      faultRecoveredCount = faultRecoveredCount + 1

      local expectedEncoded = history_schema.encode_board_value(history_schema.BOARD_IDS.NET_KILLS, -2)
      assert.are.equal(expectedEncoded, port:peek_raw(accountKey, NET_KILLS_ARCHIVE))
      assert.are.equal(0, syncer:get_account_state(accountKey).boards.net_kills.writeFailures)
      passedCases = passedCases + 1
    end

    assert.are.equal(240, totalCases)
    assert.are.equal(240, passedCases)
    assert.are.equal(274, resumeAcceptedTotal)
    assert.are.equal(326, resumeStaleRejectedTotal)
    assert.are.equal(120, legacyLateRejected)
    assert.are.equal(120, faultRecoveredCount)
  end)
end)
