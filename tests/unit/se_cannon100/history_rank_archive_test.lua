local history_schema = require("common.domain.history_rank_schema")
local history_port = require("server.host.history_rank_port")
local history_sync = require("server.rules.history_rank_sync")
local helpers = require("tests.support.m3_test_helpers")
local history_bridge = require("server.host.history_rank_bridge")
local sea_protocol = require("common.protocol.sea_protocol")
local stats_view = require("client.rules.stats_panel_view")
local runtime_fixture = require("tests.support.combat_runtime_fixture")

describe("全服历史榜 Archive 口径与端口同构", function()
  it("三榜按约定存档名解析，net_kills 使用 +2^30 偏移编码并校验非负整数边界", function()
    assert.are.equal("se_cannon100_hist_max_bounty", history_schema.BOARD_SPECS.max_bounty.archiveName)
    assert.are.equal("se_cannon100_hist_net_kills", history_schema.BOARD_SPECS.net_kills.archiveName)
    assert.are.equal("se_cannon100_hist_total_bounty", history_schema.BOARD_SPECS.total_bounty.archiveName)

    assert.is_true(history_schema.validate_board_value("net_kills", -1073741824))
    assert.is_true(history_schema.validate_board_value("net_kills", 1073741823))
    assert.is_false(history_schema.validate_board_value("net_kills", -1073741825))
    assert.is_false(history_schema.validate_board_value("net_kills", 1073741824))

    assert.are.equal(0, history_schema.encode_board_value("net_kills", -1073741824))
    assert.are.equal(1073741823, history_schema.encode_board_value("net_kills", -1))
    assert.are.equal(1073741824, history_schema.encode_board_value("net_kills", 0))
    assert.are.equal(2147483647, history_schema.encode_board_value("net_kills", 1073741823))
    assert.are.equal(-1073741824, history_schema.decode_board_value("net_kills", 0))
    assert.are.equal(-1, history_schema.decode_board_value("net_kills", 1073741823))
    assert.are.equal(0, history_schema.decode_board_value("net_kills", 1073741824))
    assert.are.equal(1073741823, history_schema.decode_board_value("net_kills", 2147483647))

    assert.are.equal(2147483647, history_schema.encode_board_value("max_bounty", 2147483647))
    assert.are.equal(0, history_schema.encode_board_value("total_bounty", 0))
    assert.is_nil(history_schema.encode_board_value("max_bounty", -1))
    assert.is_nil(history_schema.encode_board_value("max_bounty", 2147483648))
    assert.is_nil(history_schema.encode_board_value("total_bounty", 1.5))
    assert.is_nil(history_schema.encode_board_value("max_bounty", "10"))
    assert.is_nil(history_schema.decode_board_value("net_kills", -1))
    assert.is_nil(history_schema.decode_board_value("net_kills", 2147483648))
    assert.is_nil(history_schema.decode_board_value("net_kills", 1.5))
    assert.is_nil(history_schema.decode_board_value("net_kills", nil))
    assert.is_nil(history_schema.decode_board_value("broken", 0))
  end)

  it("内嵌榜原始行按排名连续、rank_key 与整数分数严格校验后投影为榜值", function()
    local rows = history_schema.normalize_embed_rank_rows("net_kills", {
      { rank_key = "1002", score = 1073741823, ranking = 1 },
      { rank_key = "1001", score = 1073741824, ranking = 2 },
    }, 100)
    assert.are.same({
      { rank = 1, rankKey = "1002", value = -1 },
      { rank = 2, rankKey = "1001", value = 0 },
    }, rows)

    assert.is_nil(history_schema.normalize_embed_rank_rows("max_bounty", {
      { rank_key = "1002", score = 1.5, ranking = 1 },
    }, 100))
    assert.is_nil(history_schema.normalize_embed_rank_rows("max_bounty", {
      { rank_key = "", score = 10, ranking = 1 },
    }, 100))
    assert.is_nil(history_schema.normalize_embed_rank_rows("max_bounty", {
      { rank_key = "p1", score = 10, ranking = 2 },
    }, 100))
    assert.is_nil(history_schema.normalize_embed_rank_rows("max_bounty", {
      { rank_key = "p1", score = -1, ranking = 1 },
    }, 100))
    assert.is_nil(history_schema.normalize_embed_rank_rows("max_bounty", "bad", 100))
    assert.is_nil(history_schema.normalize_embed_rank_rows("max_bounty", { extra = true }, 100))
    assert.are.same({}, history_schema.normalize_embed_rank_rows("max_bounty", {}, 100))
  end)

  it("宿主端口按名称动态解析存档 ID，单榜未配置或服务不可用时逐项返回状态", function()
    local archive = {
      GetCustomArchiveIdByName = function(_, name)
        if name == "se_cannon100_hist_net_kills" then
          return nil
        elseif name == "se_cannon100_hist_total_bounty" then
          error("archive service unavailable")
        end
        return 501
      end,
      GetCustomArchive = function(_, player, id)
        assert.are.equal("player-1", player)
        assert.are.equal(501, id)
        return 321
      end,
      SetCustomArchive = function(_, player, id, value)
        assert.are.equal("player-1", player)
        assert.are.equal(501, id)
        assert.are.equal(321, value)
      end,
    }
    local rank = {
      GetEmbedRankListAsync = function(_, kind, key, reverse)
        assert.are.equal("archive", kind)
        assert.are.equal("501", key)
        assert.is_true(reverse)
        return { { rank_key = "p1", score = 10, ranking = 1 } }
      end,
    }
    local gameObject = {
      GetService = function(_, name)
        if name == "ArchiveService" then return archive end
        if name == "RankService" then return rank end
        if name == "Task" then
          return { Spawn = function(_, fn) fn() end }
        end
        return nil
      end,
    }
    local port = history_port.new({ game = gameObject })
    local id, err = port:resolve_archive_id("se_cannon100_hist_max_bounty")
    assert.are.equal(501, id)
    assert.is_nil(err)

    local status, missing = port:read_archive("player-1", "se_cannon100_hist_net_kills")
    assert.are.equal("not_configured", status)
    assert.are.equal("archive_not_configured", missing)

    status = port:read_archive("player-1", "se_cannon100_hist_total_bounty")
    assert.are.equal("unavailable", status)

    local readStatus, value = port:read_archive("player-1", "se_cannon100_hist_max_bounty")
    assert.are.equal("ok", readStatus)
    assert.are.equal(321, value)
    status = port:write_archive("player-1", "se_cannon100_hist_max_bounty", 321)
    assert.are.equal("ok", status)

    local fetchedStatus, rows = port:fetch_embed_rank("se_cannon100_hist_max_bounty", 100)
    assert.are.equal("ok", fetchedStatus)
    assert.are.equal(1, #rows)
    assert.are.equal("not_configured", port:fetch_embed_rank("se_cannon100_hist_net_kills", 100))
    assert.are.equal("unavailable", port:fetch_embed_rank("se_cannon100_hist_total_bounty", 100))
  end)

  it("宿主端口 Task 缺失时 spawn 返回 false 且不同步执行查询或写入", function()
    local executed = false
    local gameObject = {
      GetService = function() return nil end,
    }
    local port = history_port.new({ game = gameObject })
    local scheduled = port:spawn(function()
      executed = true
    end)
    assert.is_false(scheduled)
    assert.is_false(executed)
  end)

  it("宿主端口拒绝非数组榜结构并在 Task:Spawn 内先让出一帧再执行异步工作", function()
    local waited, executed = false, false
    local archive = {
      GetCustomArchiveIdByName = function() return 501 end,
    }
    local rank = {
      GetEmbedRankListAsync = function()
        return { extra = true }
      end,
    }
    local task = {
      Spawn = function(_, fn) fn() end,
      Wait = function() waited = true end,
    }
    local gameObject = {
      GetService = function(_, name)
        if name == "ArchiveService" then return archive end
        if name == "RankService" then return rank end
        if name == "Task" then return task end
        return nil
      end,
    }
    local port = history_port.new({ game = gameObject })
    assert.is_true(port:spawn(function()
      executed = waited == true
    end))
    assert.is_true(waited)
    assert.is_true(executed)
    local status, reason = port:fetch_embed_rank("se_cannon100_hist_max_bounty", 100)
    assert.are.equal("unavailable", status)
    assert.are.equal("invalid_rank_rows", reason)

    local spawnCalled, waitFailedExecuted = false, false
    task = {
      Spawn = function(_, fn)
        spawnCalled = true
        fn()
      end,
    }
    assert.is_false(port:spawn(function() waitFailedExecuted = true end))
    assert.is_false(spawnCalled)
    assert.is_false(waitFailedExecuted)

    task = {
      Spawn = function(_, fn) fn() end,
      Wait = function() error("wait_not_available") end,
    }
    assert.is_false(port:spawn(function() waitFailedExecuted = true end))
    assert.is_false(waitFailedExecuted)
  end)
end)

describe("全服历史榜 Archive 异步写回状态机", function()
  local function dirty_stats()
    local stats = history_schema.new_history_stats()
    history_schema.observe_bounty(stats, 55)
    history_schema.record_kill_bounty(stats, 60, history_schema.BOUNTY_SOURCE.KILL)
    history_schema.record_kill(stats, 1)
    return stats
  end

  it("进房异步读取合法存档，按错峰窗口异步提交编码后的非负整数最新值", function()
    local tasks = {}
    local port = helpers.make_archive_port({ tasks = tasks })
    local sync = history_sync.new({ port = port })
    local token = { entryId = "e1" }
    local stats = history_schema.new_history_stats()
    sync:enter("acc1", stats, 100, {
      entryId = "e1", token = token, playerRef = "p1", staggerOffsetSeconds = 0,
    })
    assert.are.equal(0, #port.readCalls, "进房读取必须先异步调度，不在当前帧同步读取")
    assert.are.equal(0, #port.writeCalls)
    port:run_tasks()
    assert.are.equal(3, #port.readCalls)
    assert.are.equal(0, #port.writeCalls)

    local latest = dirty_stats()
    sync:record_committed_profile("acc1", latest, 101)
    sync:tick(101)
    assert.are.equal(0, #port.writeCalls, "未到 60 秒错峰槽不得写")
    port:run_tasks()
    assert.are.equal(0, #port.writeCalls)

    sync:tick(120)
    port:run_tasks()
    assert.are.equal(3, #port.writeCalls)
    local byName = {}
    for _, call in ipairs(port.writeCalls) do
      byName[call.name] = call.value
    end
    assert.are.equal(55, byName.se_cannon100_hist_max_bounty)
    assert.are.equal(60, byName.se_cannon100_hist_total_bounty)
    assert.are.equal(history_schema.encode_board_value("net_kills", 1), byName.se_cannon100_hist_net_kills)
    assert.are.equal(1073741825, byName.se_cannon100_hist_net_kills)

    local state = sync:get_account_state("acc1")
    assert.are.equal(1, state.syncedRevisions.max_bounty)
    assert.are.equal(2, state.syncedRevisions.total_bounty)
    assert.are.equal(3, state.syncedRevisions.net_kills)
  end)

  it("读取失败、非整数或超界旧档严格禁止覆盖写，其他正常榜仍逐项工作", function()
    local tasks = {}
    local port = helpers.make_archive_port({ tasks = tasks })
    port:set_raw("p1", "se_cannon100_hist_net_kills", -7)
    port:set_raw("p1", "se_cannon100_hist_max_bounty", 10)
    port:queue_read_fault("p1", "se_cannon100_hist_total_bounty", "unavailable", "archive_read_failed")
    for _ = 2, 10 do
      port:queue_read_fault("p1", "se_cannon100_hist_total_bounty", "unavailable", "archive_read_failed")
    end
    local sync = history_sync.new({ port = port })
    local stats = dirty_stats()
    sync:enter("acc1", stats, 100, {
      entryId = "e1", token = { entryId = "e1" }, playerRef = "p1", staggerOffsetSeconds = 0,
    })
    port:run_tasks()
    local state = sync:get_account_state("acc1")
    assert.are.equal("blocked", state.boards.net_kills.status)
    assert.are.equal("unavailable", state.boards.total_bounty.status)
    assert.are.equal("ready", state.boards.max_bounty.status)

    sync:tick(120)
    port:run_tasks()
    local written = {}
    for _, call in ipairs(port.writeCalls) do
      written[call.name] = call.value
    end
    assert.are.equal(55, written.se_cannon100_hist_max_bounty)
    assert.is_nil(written.se_cannon100_hist_net_kills, "非法旧档禁止覆盖")
    assert.is_nil(written.se_cannon100_hist_total_bounty, "读取失败禁止覆盖")
    assert.are.equal(-7, port:peek_raw("p1", "se_cannon100_hist_net_kills"))
    assert.is_nil(port:peek_raw("p1", "se_cannon100_hist_total_bounty"))
  end)

  it("进房读取或写回任务在令牌失效、顶号后不得读入新会话或覆盖旧档", function()
    local tasks = {}
    local port = helpers.make_archive_port({ tasks = tasks })
    local current = {}
    local sync = history_sync.new({
      port = port,
      is_current = function(accountKey, token)
        return current[accountKey] == token
      end,
    })
    local firstToken = { entryId = "e1" }
    current.acc = firstToken
    sync:enter("acc", history_schema.new_history_stats(), 100, {
      entryId = "e1", token = firstToken, playerRef = "p1", staggerOffsetSeconds = 0,
    })
    -- 进房读取任务尚未执行时顶号，旧会话令牌立即失效
    local secondToken = { entryId = "e1", epoch = 2 }
    current.acc = secondToken
    port:run_tasks()
    assert.are.equal(0, #port.readCalls, "过期进房任务不得执行读取")

    sync:enter("acc", history_schema.new_history_stats(), 100, {
      entryId = "e1", token = secondToken, playerRef = "p1", staggerOffsetSeconds = 0,
    })
    port:run_tasks()
    assert.are.equal(3, #port.readCalls)

    local stats = dirty_stats()
    sync:record_committed_profile("acc", stats, 101)
    sync:tick(120)
    assert.are.equal(0, #port.writeCalls)
    current.acc = { entryId = "e1", epoch = 3 }
    port:run_tasks()
    assert.are.equal(0, #port.writeCalls, "令牌失效后排队写任务不得落盘")
    local state = sync:get_account_state("acc")
    assert.is_true(state.dirtyBoards.net_kills == true)
  end)

  it("离场与关服走同步排空补写最新值，失败保留脏标记且不重复写", function()
    local tasks = {}
    local port = helpers.make_archive_port({ tasks = tasks })
    local sync = history_sync.new({ port = port })
    local stats = history_schema.new_history_stats()
    sync:enter("acc", stats, 100, {
      entryId = "e1", token = { entryId = "e1" }, playerRef = "p1", staggerOffsetSeconds = 0,
    })
    port:run_tasks()

    local latest = dirty_stats()
    sync:record_committed_profile("acc", latest, 101)
    sync:tick(120)
    -- 排队中的异步任务尚未执行即离场：离场同步排空应直接写，随后旧异步任务不得重复写
    port:queue_write_fault("p1", "se_cannon100_hist_net_kills", "unavailable", "leave_timeout")
    sync:invalidate_account("acc", "e1")
    local leave = sync:on_player_leave("acc", latest, 125, {
      entryId = "e1", playerRef = "p1", allow_leave = true,
    })
    assert.are.equal(3, leave.attempted)
    assert.are.equal(2, leave.succeeded)
    assert.are.equal(1, leave.failed)
    assert.is_true(leave.hasPendingDirty)
    assert.is_true(leave.dirtyBoards.net_kills == true)
    assert.are.equal(55, port:peek_raw("p1", "se_cannon100_hist_max_bounty"))
    assert.is_nil(port:peek_raw("p1", "se_cannon100_hist_net_kills"))
    local writesAfterLeave = #port.writeCalls
    port:run_tasks()
    assert.are.equal(writesAfterLeave, #port.writeCalls, "旧异步任务不得重复写")

    -- 重进后在读取到真实旧档前不覆盖；读取成功后补写遗留脏榜
    local nextSync = history_sync.new({ port = port })
    local retry = nextSync:on_player_reenter("acc", latest, 130, { playerRef = "p1" })
    assert.are.equal(1, retry.attempted)
    assert.are.equal(1, retry.succeeded)
    assert.is_false(retry.hasPendingDirty)
    assert.are.equal(1073741825, port:peek_raw("p1", "se_cannon100_hist_net_kills"))

    -- 关服时对在线仍脏的账号排空
    local shutStats = dirty_stats()
    sync:on_player_reenter("shut", shutStats, 150, { playerRef = "p2" })
    local shutStats2 = history_schema.new_history_stats({
      revision = 4, totalKills = 2, totalDeaths = 0, maxBounty = 80, totalBounty = 70,
      dirtyBoards = { max_bounty = true },
      boardRevisions = { max_bounty = 4 },
    })
    sync:record_committed_profile("shut", shutStats2, 151)
    local summary = sync:on_shutdown(160)
    assert.are.equal(1, summary.accounts)
    assert.is_true(summary.succeeded >= 1)
    assert.are.equal(80, port:peek_raw("p2", "se_cannon100_hist_max_bounty"))
  end)

  it("旧主档已同步修订进房时仍按现有统计补齐空的新自定义存档", function()
    local tasks = {}
    local port = helpers.make_archive_port({ tasks = tasks })
    local sync = history_sync.new({ port = port })
    local oldStats = history_schema.new_history_stats({
      revision = 7,
      totalKills = 9,
      totalDeaths = 4,
      maxBounty = 120,
      totalBounty = 340,
      dirtyBoards = {},
      boardRevisions = { max_bounty = 7, net_kills = 7, total_bounty = 7 },
      syncedRevisions = { max_bounty = 7, net_kills = 7, total_bounty = 7 },
    })
    sync:enter("legacy", oldStats, 100, {
      entryId = "legacy-entry", token = { entryId = "legacy-entry" }, playerRef = "p-legacy", staggerOffsetSeconds = 0,
    })
    port:run_tasks()
    assert.are.equal(3, #port.readCalls)
    assert.are.equal(3, #port.writeCalls)
    assert.are.equal(120, port:peek_raw("p-legacy", "se_cannon100_hist_max_bounty"))
    assert.are.equal(340, port:peek_raw("p-legacy", "se_cannon100_hist_total_bounty"))
    assert.are.equal(1073741829, port:peek_raw("p-legacy", "se_cannon100_hist_net_kills"))
  end)

  it("旧主档净击杀为零的已同步玩家进房仍补建新榜记录", function()
    local tasks = {}
    local port = helpers.make_archive_port({ tasks = tasks })
    local sync = history_sync.new({ port = port })
    local oldStats = history_schema.new_history_stats({
      revision = 7,
      totalKills = 2,
      totalDeaths = 2,
      dirtyBoards = {},
      boardRevisions = { max_bounty = 7, net_kills = 7, total_bounty = 7 },
      syncedRevisions = { max_bounty = 7, net_kills = 7, total_bounty = 7 },
    })
    sync:enter("legacy-zero", oldStats, 100, {
      entryId = "legacy-zero-entry", token = { entryId = "legacy-zero-entry" },
      playerRef = "p-legacy-zero", staggerOffsetSeconds = 0,
    })
    port:run_tasks()
    assert.are.equal(1073741824, port:peek_raw("p-legacy-zero", "se_cannon100_hist_net_kills"))
  end)

  it("单榜写失败后的退避不被同账号其他榜就绪绕过", function()
    local tasks = {}
    local port = helpers.make_archive_port({ tasks = tasks })
    local sync = history_sync.new({ port = port })
    sync:enter("p_backoff", history_schema.new_history_stats(), 0, {
      entryId = "e1", token = { entryId = "e1" }, playerRef = "p_backoff", staggerOffsetSeconds = 5,
    })
    port:run_tasks()
    local stats = history_schema.new_history_stats({
      revision = 1, maxBounty = 55, totalBounty = 60, totalKills = 1,
      dirtyBoards = { max_bounty = true, net_kills = true, total_bounty = true },
    })
    sync:record_committed_profile("p_backoff", stats, 0)
    port:queue_write_fault("p_backoff", "se_cannon100_hist_net_kills", "unavailable", "transient")
    sync:tick(5)
    port:run_tasks()
    assert.is_true(sync:get_account_state("p_backoff").dirtyBoards.net_kills == true)

    local nextStats = history_schema.new_history_stats({
      revision = 2, maxBounty = 99, totalBounty = 60, totalKills = 1,
      dirtyBoards = { max_bounty = true },
    })
    sync:record_committed_profile("p_backoff", nextStats, 6)
    local early = sync:tick(6)
    port:run_tasks()
    assert.are.equal(1, early.attempted)
    assert.are.equal(1, early.succeeded)
    assert.is_true(sync:get_account_state("p_backoff").dirtyBoards.net_kills == true)

    local retried = sync:tick(10)
    port:run_tasks()
    assert.are.equal(1, retried.attempted)
    assert.are.equal(1, retried.succeeded)
  end)

  it("同 entryId 顶号后强制重读新玩家旧档，非法值仍禁止覆盖", function()
    local tasks = {}
    local port = helpers.make_archive_port({ tasks = tasks })
    local current = {}
    local sync = history_sync.new({
      port = port,
      is_current = function(_, token) return current.acc == token end,
    })
    local firstToken = { entryId = "e1", epoch = 1 }
    current.acc = firstToken
    sync:enter("acc", history_schema.new_history_stats(), 100, {
      entryId = "e1", token = firstToken, playerRef = "p1", staggerOffsetSeconds = 0,
    })
    port:run_tasks()
    assert.are.equal(3, #port.readCalls)

    port:set_raw("p2", "se_cannon100_hist_net_kills", -1)
    local secondToken = { entryId = "e1", epoch = 2 }
    current.acc = secondToken
    sync:enter("acc", history_schema.new_history_stats(), 100, {
      entryId = "e1", token = secondToken, playerRef = "p2", staggerOffsetSeconds = 0, force_reload = true,
    })
    port:run_tasks()
    assert.are.equal(6, #port.readCalls)
    local dirty = history_schema.new_history_stats({
      revision = 1, maxBounty = 66, totalBounty = 88, totalKills = 2,
      dirtyBoards = { max_bounty = true, net_kills = true, total_bounty = true },
    })
    sync:record_committed_profile("acc", dirty, 101)
    sync:tick(120)
    port:run_tasks()
    for _, call in ipairs(port.writeCalls) do
      assert.are_not.equal("se_cannon100_hist_net_kills", call.name, "顶号后新玩家非法旧档不得覆盖")
    end
    assert.are.equal(-1, port:peek_raw("p2", "se_cannon100_hist_net_kills"))
  end)
end)

local function make_bridge_fixture(opts)
  opts = opts or {}
  local tasks = opts.tasks or {}
  local port = opts.port or helpers.make_archive_port({
    tasks = tasks,
    fetchRows = opts.fetchRows,
    nameResults = opts.nameResults,
    taskAvailable = opts.taskAvailable,
    unconfigured = opts.unconfigured,
  })
  local now = opts.now or 100
  local runtime = {
    registry = { sessionsByAccount = {} },
    playersByAccount = {},
    sent = {},
  }
  function runtime:send_message(accountKey, message)
    self.sent[#self.sent + 1] = { accountKey = accountKey, message = message }
  end
  local committed = {}
  local store = {
    get_committed_history = function(_, accountKey, entryId, seenRevision)
      local rec = committed[accountKey]
      if not rec or rec.entryId ~= entryId then
        return nil
      end
      if seenRevision ~= nil and rec.stats.revision == seenRevision then
        return nil
      end
      return history_schema.new_history_stats(rec.stats)
    end,
    apply_account_mutation = function(_, params, _nowSeconds)
      local rec = committed[params.accountKey]
      if not rec or rec.entryId ~= params.entryId then
        return { ok = false, reason = "lease_lost" }
      end
      local draft = { historyRank = history_schema.new_history_stats(rec.stats) }
      params.mutator(draft)
      rec.stats = draft.historyRank
      return { ok = true }
    end,
  }
  local profiles = {
    store = store,
    isolation = { testScope = "test" },
  }
  function profiles:enqueue_write(_runtimeInstance, params, writeFn, onComplete)
    local result = writeFn(self.store, params, now)
    if onComplete then
      onComplete(result, true)
    end
    return result
  end
  function profiles:_spawn(fn)
    tasks[#tasks + 1] = fn
  end
  local bridge = history_bridge.new(profiles, {
    port = port,
    now = function() return now end,
  })
  local fixture = {
    tasks = tasks, port = port, runtime = runtime, profiles = profiles,
    store = store, committed = committed, bridge = bridge,
    set_now = function(value) now = value end,
    get_now = function() return now end,
  }
  function fixture:add_player(accountKey, entryId, displayName, actorKind)
    local player = {
      UserId = accountKey,
      GetName = function() return displayName or accountKey end,
    }
    local session = {
      accountKey = accountKey,
      playerId = accountKey,
      displayName = displayName or accountKey,
      actorKind = actorKind or "player",
      entryId = entryId or "entry-1",
      connectionEpoch = 1,
    }
    runtime.registry.sessionsByAccount[accountKey] = session
    runtime.playersByAccount[accountKey] = player
    committed[accountKey] = committed[accountKey] or {
      entryId = session.entryId,
      stats = history_schema.new_history_stats(),
    }
    self.bridge:enter(session, runtime, player)
    return player, session
  end
  function fixture:set_stats(accountKey, entryId, stats)
    committed[accountKey] = { entryId = entryId, stats = history_schema.new_history_stats(stats) }
  end
  function fixture:run_tasks()
    port:run_tasks()
  end
  return fixture
end

describe("全服历史榜 Bridge 共享内嵌榜与协议", function()
  it("启动与每 60 真实秒异步刷新内嵌榜并共享结果，Task 缺失时按空榜降级且不同步查询", function()
    local fixture = make_bridge_fixture({
      taskAvailable = false,
      fetchRows = {
        se_cannon100_hist_max_bounty = {
          { rank_key = "offline-1", score = 1234, ranking = 1 },
        },
      },
    })
    local _, session = fixture:add_player("alpha", "entry-1", "Alpha")
    fixture:run_tasks()
    fixture:set_now(100)
    fixture.bridge:step(fixture.runtime, 100)
    assert.are.equal(0, #fixture.port.fetchCalls, "Task 缺失时禁止同步查询")
    local request = sea_protocol.build_stats_request(session, "r1", "history", "max_bounty")
    fixture.bridge:request(fixture.runtime, session, request)
    local sent = fixture.runtime.sent[#fixture.runtime.sent]
    assert.are.same({}, sent.message.entriesByBoard.max_bounty)
    assert.is_nil(sent.message.reason)

    fixture.port.taskAvailable = true
    fixture.set_now(160)
    fixture.bridge:step(fixture.runtime, 160)
    fixture:run_tasks()
    assert.are.equal(3, #fixture.port.fetchCalls)
    local request2 = sea_protocol.build_stats_request(session, "r2", "history", "max_bounty")
    fixture.bridge:request(fixture.runtime, session, request2)
    local sent2 = fixture.runtime.sent[#fixture.runtime.sent]
    assert.is_true(sea_protocol.valid_message(sent2.message, session))
    assert.are.equal(1, #sent2.message.entriesByBoard.max_bounty)
    local row = sent2.message.entriesByBoard.max_bounty[1]
    assert.are.equal("offline-1", row.rank_key)
    assert.are.equal(1234, row.value)

    fixture.set_now(219)
    fixture.bridge:step(fixture.runtime, 219)
    fixture:run_tasks()
    assert.are.equal(3, #fixture.port.fetchCalls, "60 秒内不得重复查询")
    fixture.set_now(220)
    fixture.bridge:step(fixture.runtime, 220)
    fixture:run_tasks()
    assert.are.equal(6, #fixture.port.fetchCalls, "满 60 秒必须刷新")
  end)

  it("离线显示名异步解析失败写入缓存不重复查询，客户端按解析名→本房在线名→rank_key 回退并提示 10 分钟延迟", function()
    local fixture = make_bridge_fixture({
      fetchRows = {
        se_cannon100_hist_max_bounty = {
          { rank_key = "offline-1", score = 100, ranking = 1 },
          { rank_key = "online-2", score = 90, ranking = 2 },
          { rank_key = "offline-3", score = 80, ranking = 3 },
        },
      },
      nameResults = {
        ["offline-3"] = "解析显示名",
      },
    })
    local _, session = fixture:add_player("online-2", "entry-1", "本房在线名")
    fixture:run_tasks()
    fixture:set_now(100)
    fixture.bridge:step(fixture.runtime, 100)
    fixture:run_tasks()

    local nameCalls = #fixture.port.nameCalls
    assert.is_true(nameCalls >= 2)
    fixture.set_now(160)
    fixture.bridge:step(fixture.runtime, 160)
    fixture:run_tasks()
    assert.are.equal(nameCalls, #fixture.port.nameCalls, "失败结果缓存后不得重复查询")

    local request = sea_protocol.build_stats_request(session, "r1", "history", "max_bounty")
    fixture.bridge:request(fixture.runtime, session, request)
    local msg = fixture.runtime.sent[#fixture.runtime.sent].message
    local rows = msg.entriesByBoard.max_bounty
    assert.are.equal("offline-1", rows[1].rank_key)
    assert.is_nil(rows[1].displayName)
    assert.are.equal("解析显示名", rows[3].displayName)

    local model = stats_view.build_history({
      requestedTabId = "max_bounty",
      contributionVerified = false,
      entriesByBoard = msg.entriesByBoard,
      onlineNames = { ["offline-1"] = "本房在线名", ["offline-3"] = "在线覆盖名" },
    })
    assert.are.equal("本房在线名", model.scrollRows[1].displayName)
    assert.are.equal("解析显示名", model.scrollRows[3].displayName)
    local fallback = stats_view.build_history({
      requestedTabId = "max_bounty",
      contributionVerified = false,
      entriesByBoard = msg.entriesByBoard,
    })
    assert.are.equal("offline-1", fallback.scrollRows[1].playerId)
    assert.are.equal("解析显示名", fallback.scrollRows[3].displayName)
    assert.is_truthy((model.displayNotice or ""):find("10 分钟", 1, true))
  end)

  it("超长解析昵称按失败缓存并在下发前回退 rank_key，不拖垮整条榜单消息", function()
    local fixture = make_bridge_fixture({
      fetchRows = {
        se_cannon100_hist_max_bounty = {
          { rank_key = "offline-long", score = 100, ranking = 1 },
        },
      },
      nameResults = { ["offline-long"] = string.rep("长", 60) },
    })
    local _, session = fixture:add_player("alpha", "entry-1", "Alpha")
    fixture:run_tasks()
    fixture:set_now(100)
    fixture.bridge:step(fixture.runtime, 100)
    fixture:run_tasks()
    local calls = #fixture.port.nameCalls
    local request = sea_protocol.build_stats_request(session, "r-long", "history", "max_bounty")
    fixture.bridge:request(fixture.runtime, session, request)
    local msg = fixture.runtime.sent[#fixture.runtime.sent].message
    assert.is_true(sea_protocol.valid_message(msg, session))
    assert.is_nil(msg.entriesByBoard.max_bounty[1].displayName)
    fixture.set_now(160)
    fixture.bridge:step(fixture.runtime, 160)
    fixture:run_tasks()
    assert.are.equal(calls, #fixture.port.nameCalls)
  end)

  it("本地机器人与补房 AI 严格排除在历史榜读写之外", function()
    local fixture = make_bridge_fixture({
      fetchRows = { se_cannon100_hist_max_bounty = { { rank_key = "p1", score = 9, ranking = 1 } } },
    })
    local _, botSession = fixture:add_player("bot-1", "entry-bot", "Bot", "local_bot")
    fixture:run_tasks()
    fixture:set_now(100)
    fixture.bridge:step(fixture.runtime, 100)
    fixture:run_tasks()
    assert.are.equal(0, #fixture.port.readCalls)
    assert.are.equal(0, #fixture.port.writeCalls)
    local request = sea_protocol.build_stats_request(botSession, "r-bot", "history", "max_bounty")
    fixture.bridge:request(fixture.runtime, botSession, request)
    assert.are.equal(0, #fixture.runtime.sent)
    assert.is_nil(fixture.bridge:prepare_leave(botSession))

    local _, aiSession = fixture:add_player("ai-1", "entry-ai", "补给AI", "ai")
    fixture:run_tasks()
    assert.are.equal(0, #fixture.port.readCalls)
    assert.are.equal(0, #fixture.port.writeCalls)
    assert.is_nil(fixture.bridge:prepare_leave(aiSession))
  end)

  it("同 entryId 新 Player 入场会重读其旧档并隔离旧会话写入", function()
    local fixture = make_bridge_fixture({
      fetchRows = {
        se_cannon100_hist_max_bounty = { { rank_key = "p1", score = 9, ranking = 1 } },
      },
    })
    fixture:add_player("alpha", "entry-1", "Alpha")
    fixture:run_tasks()
    local calls = #fixture.port.readCalls
    local session = fixture.runtime.registry.sessionsByAccount.alpha
    session.connectionEpoch = 2
    local replacement = { UserId = "alpha", GetName = function() return "Alpha2" end }
    fixture.runtime.playersByAccount.alpha = replacement
    fixture.bridge:enter(session, fixture.runtime, replacement)
    fixture:run_tasks()
    assert.are.equal(calls + 3, #fixture.port.readCalls)
  end)

  it("全局修订高于单榜脏修订时迁移写回不改写该榜确认修订且不会重复写净击杀", function()
    local fixture = make_bridge_fixture({})
    local _, session = fixture:add_player("alpha", "entry-1", "Alpha")
    fixture:run_tasks()
    fixture:set_stats("alpha", session.entryId, history_schema.new_history_stats({
      revision = 8,
      totalKills = 5,
      totalDeaths = 2,
      maxBounty = 80,
      totalBounty = 120,
      dirtyBoards = { max_bounty = true },
      boardRevisions = { max_bounty = 5, net_kills = 8, total_bounty = 8 },
      syncedRevisions = { max_bounty = 0, net_kills = 8, total_bounty = 8 },
    }))
    fixture.set_now(200)
    fixture.bridge:step(fixture.runtime, 200)
    fixture:run_tasks()
    local stats = fixture.store:get_committed_history("alpha", session.entryId)
    assert.are.equal(5, stats.syncedRevisions.max_bounty)
    assert.are.equal(5, stats.boardRevisions.max_bounty)
    assert.is_nil(stats.dirtyBoards.max_bounty)
    assert.is_true(stats.syncedRevisions.max_bounty <= stats.boardRevisions.max_bounty)
    assert.is_true(stats.boardRevisions.max_bounty <= stats.revision)
    local writes = #fixture.port.writeCalls
    fixture.set_now(260)
    fixture.bridge:step(fixture.runtime, 260)
    fixture:run_tasks()
    assert.are.equal(writes, #fixture.port.writeCalls)
  end)

  it("顶号后已排队的旧主档确认在执行前重验令牌，不清除新玩家的脏榜", function()
    local fixture = make_bridge_fixture({})
    local _, session = fixture:add_player("alpha", "entry-1", "Alpha")
    fixture:run_tasks()
    local queued = {}
    fixture.profiles.enqueue_write = function(_, _runtime, params, writeFn, onComplete)
      queued[#queued + 1] = { params = params, writeFn = writeFn, onComplete = onComplete }
      return { ok = true }
    end
    fixture:set_stats("alpha", session.entryId, history_schema.new_history_stats({
      revision = 1, maxBounty = 55, dirtyBoards = { max_bounty = true }, boardRevisions = { max_bounty = 1 },
    }))
    fixture.set_now(200)
    fixture.bridge:step(fixture.runtime, 200)
    fixture:run_tasks()
    assert.are.equal(1, #queued)

    session.connectionEpoch = 2
    fixture:set_stats("alpha", session.entryId, history_schema.new_history_stats({
      revision = 1, maxBounty = 88, dirtyBoards = { max_bounty = true }, boardRevisions = { max_bounty = 1 },
    }))
    local replacement = { UserId = "alpha", GetName = function() return "Alpha2" end }
    fixture.runtime.playersByAccount.alpha = replacement
    fixture.bridge:enter(session, fixture.runtime, replacement)
    local result = queued[1].writeFn(fixture.store, queued[1].params, 201)
    assert.is_false(result.ok)
    local stats = fixture.store:get_committed_history("alpha", session.entryId)
    assert.is_true(stats.dirtyBoards.max_bounty == true)
    assert.are.equal(0, stats.syncedRevisions.max_bounty)
  end)

  it("首轮拉榜未完成时暂存客户端请求，榜单与昵称就绪后自动回推而不提前返回空榜", function()
    local fixture = make_bridge_fixture({
      fetchRows = {
        se_cannon100_hist_max_bounty = {
          { rank_key = "offline-1", score = 1234, ranking = 1 },
        },
      },
      nameResults = { ["offline-1"] = "解析昵称" },
    })
    local _, session = fixture:add_player("alpha", "entry-1", "Alpha")
    fixture:run_tasks()
    fixture.set_now(100)
    fixture.bridge:step(fixture.runtime, 100)
    local request = sea_protocol.build_stats_request(session, "r-pending", "history", "max_bounty")
    fixture.bridge:request(fixture.runtime, session, request)
    assert.are.equal(0, #fixture.runtime.sent)
    fixture:run_tasks()
    assert.are.equal(1, #fixture.runtime.sent)
    local message = fixture.runtime.sent[1].message
    assert.is_true(sea_protocol.valid_message(message, session))
    assert.is_nil(message.reason)
    assert.are.equal(1, #message.entriesByBoard.max_bounty)
    assert.are.equal("offline-1", message.entriesByBoard.max_bounty[1].rank_key)
    assert.are.equal("解析昵称", message.entriesByBoard.max_bounty[1].displayName)
  end)

  it("主档确认失败后保留脏状态并在后续刷新窗口重试结清", function()
    local fixture = make_bridge_fixture({})
    local _, session = fixture:add_player("alpha", "entry-1", "Alpha")
    fixture:run_tasks()
    fixture:set_stats("alpha", session.entryId, history_schema.new_history_stats({
      revision = 1, maxBounty = 55, dirtyBoards = { max_bounty = true }, boardRevisions = { max_bounty = 1 },
    }))
    local original = fixture.profiles.enqueue_write
    local attempts = 0
    fixture.profiles.enqueue_write = function(self, runtime, params, writeFn, onComplete)
      attempts = attempts + 1
      if attempts == 1 then
        onComplete({ ok = false, reason = "write_failed" }, true)
        return { ok = false, reason = "write_failed" }
      end
      return original(self, runtime, params, writeFn, onComplete)
    end
    fixture.set_now(200)
    fixture.bridge:step(fixture.runtime, 200)
    fixture:run_tasks()
    assert.are.equal(1, attempts)
    assert.is_true(fixture.bridge.sync:get_account_state("alpha").dirtyBoards.max_bounty == true)
    fixture.set_now(260)
    fixture.bridge:step(fixture.runtime, 260)
    fixture:run_tasks()
    assert.are.equal(2, attempts)
    assert.is_nil(fixture.bridge.sync:get_account_state("alpha").dirtyBoards.max_bounty)
    assert.is_nil(fixture.store:get_committed_history("alpha", session.entryId).dirtyBoards.max_bounty)
  end)

  it("关服排空直接结清主档确认，且排空后到达的离场最新战绩仍补写", function()
    local fixture = make_bridge_fixture({})
    local _, session = fixture:add_player("alpha", "entry-1", "Alpha")
    fixture:run_tasks()
    fixture:set_stats("alpha", session.entryId, history_schema.new_history_stats({
      revision = 1, maxBounty = 77, dirtyBoards = { max_bounty = true }, boardRevisions = { max_bounty = 1 },
    }))
    fixture.bridge.sync:record_committed_profile("alpha", fixture.store:get_committed_history("alpha", session.entryId), 200)
    fixture.bridge:stop(fixture.runtime)
    assert.are.equal(77, fixture.port:peek_raw("player:alpha", "se_cannon100_hist_max_bounty"))
    assert.is_nil(fixture.store:get_committed_history("alpha", session.entryId).dirtyBoards.max_bounty)

    fixture:set_stats("alpha", session.entryId, history_schema.new_history_stats({
      revision = 2, maxBounty = 88, dirtyBoards = { max_bounty = true },
      boardRevisions = { max_bounty = 2 }, syncedRevisions = { max_bounty = 1 },
    }))
    local finish = fixture.bridge:prepare_leave(session)
    assert.is_function(finish)
    finish(300)
    assert.are.equal(88, fixture.port:peek_raw("player:alpha", "se_cannon100_hist_max_bounty"))
  end)

  it("离场前置结算失败时仍执行历史榜补写并保留首个失败回执", function()
    local order = {}
    local bus = runtime_fixture.start({
      progression = {
        revival = {
          prepare_leave = function()
            return function()
              order[#order + 1] = "death"
              return { reason = "death_write_failed" }
            end
          end,
        },
      },
      history = {
        enter = function() end,
        prepare_leave = function()
          return function()
            order[#order + 1] = "history"
          end
        end,
      },
    })
    local finish = bus.server:prepare_leave({ accountKey = "alpha", entryId = "entry-1" })
    assert.is_function(finish)
    local result = finish(10)
    assert.are.same({ "death", "history" }, order)
    assert.are.equal("death_write_failed", result.reason)
  end)
end)
