local json = require("dkjson")
local seam = require("tools.seam")
local probe = require("tools.e2e.m4_fault_and_audit_probe")

local SCRIPT = "tools/e2e/m4_fault_and_audit.ps1"
local ALL_DRILLS = {
  "capacity_rotation", "disconnect_takeover", "lease_late_write",
  "shutdown_abrupt", "normal_entry", "compat_config_commerce_telemetry",
}

local function run_script(...)
  return seam.capture({ argv = { "pwsh", "-NoProfile", "-File", SCRIPT, ... } })
end

local function decode_last_json(text)
  local decoded = json.decode(text)
  assert.is_table(decoded, "未输出 JSON 回执: " .. tostring(text))
  return decoded
end

local function by_id(results, id)
  for _, item in ipairs(results or {}) do
    if item.id == id then return item end
  end
  error("missing drill: " .. tostring(id))
end

describe("M4-C2 故障恢复与发布审计定向探针（#87）", function()
  it("离线执行六个独立定向 drill 并返回统一回执与关键指标", function()
    local report = probe.run({ offline = true, testScope = "m4_fault_audit_native" })
    assert.is_true(report.ok, json.encode(report.failures or report))
    assert.are.equal("test", report.mode)
    assert.are.equal("m4_fault_audit_native", report.testScope)
    assert.is_false(report.productionScope)
    assert.are.equal(100, report.profiles)
    assert.are.equal(10, report.reserves)
    assert.are.same(ALL_DRILLS, probe.DRILLS)
    assert.are.equal(6, #report.results)
    for index, id in ipairs(ALL_DRILLS) do
      local entry = report.results[index]
      assert.are.equal(id, entry.id)
      assert.is_true(entry.ok, id .. ": " .. tostring(entry.error))
      assert.is_number(entry.durationSeconds)
      assert.is_true(entry.durationSeconds >= 0)
      assert.is_table(entry.metrics)
      assert.is_nil(entry.error)
    end

    local capacity = by_id(report.results, "capacity_rotation").metrics
    assert.are.same({ "100", "90", "100", "90", "100" }, capacity.occupancy)
    assert.are.equal(101, capacity.rejectedEntry)
    assert.are.equal(0, capacity.leaks)
    assert.are.equal(0, capacity.rotationLeaks)
    assert.are.equal(100, capacity.berthCount)
    assert.are.equal(100, capacity.listeners)
    assert.are.equal(100, capacity.rankingRows)
    assert.are.equal(100, capacity.areaObjects)
    assert.are.equal(0, capacity.streakAfterReentry)

    local disconnect = by_id(report.results, "disconnect_takeover").metrics
    assert.are.equal(2, disconnect.ships)
    assert.is_true(disconnect.disconnectStopped)
    assert.is_true(disconnect.hittableWhileDisconnected)
    assert.is_true(disconnect.reconnected)
    assert.is_true(disconnect.deathRestored)
    assert.is_true(disconnect.staleInputRejected)
    assert.is_true(disconnect.staleLeaveIgnored)
    assert.is_true(disconnect.runtimeLeaveGuard)
    assert.are.equal("lost:next", disconnect.resumedVoyageId)
    assert.are.equal(105, disconnect.resumedShieldUntil)
    assert.is_true(disconnect.takeoverEpoch >= 3)

    local lease = by_id(report.results, "lease_late_write").metrics
    assert.are.equal(2, lease.ships)
    assert.are.equal(2, lease.takeoverEpoch)
    assert.is_true(lease.staleSaveRejected)
    assert.is_true(lease.staleRenewRejected)
    assert.is_true(lease.staleReleaseRejected)
    assert.are.equal(150, lease.lateShortfallBalance)
    assert.is_true(lease.lateShortfallOnly)
    assert.is_true(lease.inFlightContinued)
    assert.is_true(lease.clearedOnLeave)
    assert.is_true(lease.liveRuntimeShot)

    local abrupt = by_id(report.results, "shutdown_abrupt").metrics
    assert.are.equal(30, abrupt.shutdown.maxWaitSeconds)
    assert.are.equal(2, abrupt.shutdown.succeeded)
    assert.are.equal(1, abrupt.shutdown.cancelled)
    assert.are.equal(1, abrupt.shutdown.timedOut)
    assert.are.equal(1, abrupt.shutdown.pendingReview)
    assert.are.equal(0, abrupt.shutdown.pending)
    assert.are.equal(5, abrupt.shutdown.totalTasks)
    assert.is_true(abrupt.shutdown.timedOutReached)
    assert.is_true(abrupt.shutdown.newOperationsStopped)
    assert.is_true(abrupt.shutdown.elapsedSeconds <= 30)
    assert.are.equal(100, abrupt.abrupt.seeded)
    assert.is_true(abrupt.abrupt.droppedAcks >= 10)
    assert.are.equal(100, abrupt.abrupt.reentered)
    assert.are.equal(0, abrupt.abrupt.discrepancies)

    local normal = by_id(report.results, "normal_entry").metrics
    assert.are.equal(100, normal.freshProfiles)
    assert.is_true(normal.returningReentry)
    assert.is_true(normal.loadout)
    assert.is_true(normal.activity)
    assert.is_true(normal.leaderboards)
    assert.is_true(normal.threeShops)
    assert.are.equal(10, normal.shopCounts.skin)
    assert.are.equal(22, normal.shopCounts.gold)
    assert.are.equal(2, normal.shopCounts.gallery)
    assert.is_false(normal.realIsolatedStore)

    local compat = by_id(report.results, "compat_config_commerce_telemetry").metrics
    assert.are.equal(4, compat.compatStates)
    assert.is_true(compat.legacyMigrated)
    assert.is_true(compat.missingFieldsRepaired)
    assert.is_true(compat.currentIdempotent)
    assert.is_true(compat.unknownProtected)
    assert.is_true(compat.configHotRefresh)
    assert.is_true(compat.testingOverride)
    assert.are.equal(24, compat.catalogItems)
    assert.are.equal(24, compat.delivered)
    assert.are.equal(2961, compat.catalogTotals.paidGold)
    assert.are.equal(22, compat.catalogTotals.paidGoldItemCount)
    assert.are.equal(200, compat.catalogTotals.paidGallery)
    assert.are.equal(3000, compat.catalogTotals.berries)
    assert.are.equal(12100, compat.catalogTotals.diamonds)
    assert.is_true(compat.repairStateMachine)
    assert.is_true(compat.repairClosed)
    assert.are.equal(5, compat.replayActions)
    assert.are.equal(300, compat.replayBalance)
    assert.are.equal(3, compat.creditedCount)
    assert.are.equal(3, compat.logCaptured)
    assert.are.equal(2, compat.uniqueSignatures)
    assert.are.equal(1, compat.ignoredCount)
    assert.are.equal(3, compat.flushed)
    assert.is_true(compat.realAnalyticsReceipt)
    assert.is_true(compat.botBlocked)
    assert.are.equal(1, compat.analyticsSinkCalls)
  end)

  it("每个定向 drill 可单独运行且互不影响", function()
    for _, id in ipairs(ALL_DRILLS) do
      local report = probe.run({ offline = true, drill = id, testScope = "m4_fault_audit_single" })
      assert.is_true(report.ok, id .. ": " .. json.encode(report.failures or {}))
      assert.are.equal(id, report.drill)
      assert.are.equal(1, #report.results)
      assert.are.equal(id, report.results[1].id)
      assert.is_true(report.results[1].ok)
    end
    local single = probe.run_drill("capacity_rotation", { offline = true })
    assert.is_true(single.ok)
    assert.are.equal("capacity_rotation", single.id)
  end)

  it("默认 dry-run 零写入并输出含 -Drill 选择的计划", function()
    local code, output = run_script()
    assert.are.equal(0, code, output)
    local plan = decode_last_json(output)
    assert.are.equal("plan", plan.phase)
    assert.is_false(plan.applied)
    assert.are.equal(0, plan.writes)
    assert.is_true(plan.testGateIsolation)
    assert.is_true(plan.noBootContextShim)
    assert.is_true(plan.checklistFromVerifiedSummary)
    assert.are.equal("all", plan.drill)
    assert.are.same(ALL_DRILLS, plan.drills)
    assert.are.same(ALL_DRILLS, plan.selectedDrills)

    local singleCode, singleOutput = run_script("-Drill", "disconnect_takeover")
    assert.are.equal(0, singleCode, singleOutput)
    local singlePlan = decode_last_json(singleOutput)
    assert.are.equal("disconnect_takeover", singlePlan.drill)
    assert.are.same({ "disconnect_takeover" }, singlePlan.selectedDrills)
  end)

  it("-SelfTest 离线校验 -Drill、临时 Stage 契约与清单渲染且不写入仓库", function()
    local code, output = run_script("-SelfTest")
    assert.are.equal(0, code, output)
    local report = decode_last_json(output)
    assert.is_true(report.all_passed)
    assert.are.equal("selftest", report.phase)
    assert.are.equal(0, report.writes)
    local ids = {}
    for _, check in ipairs(report.checks) do
      assert.is_true(check.ok, check.id)
      ids[check.id] = true
    end
    for _, id in ipairs({ "drill_parameter", "probe_has_six_drills", "stage_isolation_without_boot_context_shim",
      "checklist_render", "rejects_unverified_summary" }) do
      assert.is_true(ids[id] == true, id)
    end
    local markdown = report.checklistMarkdown
    for _, token in ipairs({ "D:/path/to/LuaSource_<你的地图名>", "platform-pending", "release_manifest",
      "summary.json", "closed-trace.json", "code-diff-after.json" }) do
      assert.is_truthy(markdown:find(token, 1, true) ~= nil, token)
    end
    assert.is_nil(markdown:find("se-cannon100-wt", 1, true))
  end)

  it("-WriteChecklist 从已验证 live summary 生成检查表并拒绝失败或离线回执", function()
    local drills = {}
    for _, id in ipairs(ALL_DRILLS) do
      drills[#drills + 1] = { id = id, ok = true, durationSeconds = 0.1, metrics = { ok = true } }
    end
    local summary = {
      issue = 87, phase = "complete", mode = "live", offline = false, all_passed = true,
      complete_suite = true, scope = "m4_fault_audit_native", play_session = "selftest-session",
      runtime = { runId = "srv-native", build = "m1-c3-r2", protocol = 6 },
      code_diff_after = { differs = 0, ["only-on-map"] = 0, ["only-local"] = 0, unchanged = 1 },
      log_trace = { freshness = "FRESH_COMPLETE", errorCount = 0, warningCount = 0 },
      drills = drills,
    }
    local temp = os.tmpname()
    local goodSummary = temp .. ".good.json"
    local goodOut = temp .. ".good.md"
    local handle = assert(io.open(goodSummary, "w"))
    handle:write(json.encode(summary))
    handle:close()
    local code, output = run_script("-WriteChecklist", "-SummaryPath", goodSummary, "-ChecklistPath", goodOut)
    assert.are.equal(0, code, output)
    local generated = assert(io.open(goodOut, "r"))
    local markdown = generated:read("*a")
    generated:close()
    os.remove(goodSummary)
    os.remove(goodOut)
    assert.is_truthy(markdown:find("D:/path/to/LuaSource_<你的地图名>", 1, true))
    assert.is_truthy(markdown:find("platform-pending", 1, true))
    assert.is_truthy(markdown:find("summary.json", 1, true))
    assert.is_nil(markdown:find("se-cannon100-wt", 1, true))

    local badSummary = temp .. ".bad.json"
    local badOut = temp .. ".bad.md"
    local bad = assert(io.open(badSummary, "w"))
    bad:write(json.encode({ all_passed = false, offline = false, drills = {} }))
    bad:close()
    local badCode = run_script("-WriteChecklist", "-SummaryPath", badSummary, "-ChecklistPath", badOut)
    os.remove(badSummary)
    local exists = io.open(badOut, "r")
    if exists then
      exists:close()
      os.remove(badOut)
    end
    assert.are_not.equal(0, badCode)
    assert.is_nil(exists)

    local offSummary = temp .. ".offline.json"
    local offOut = temp .. ".offline.md"
    local off = assert(io.open(offSummary, "w"))
    off:write(json.encode({ all_passed = true, offline = true, mode = "test", drills = drills }))
    off:close()
    local offCode = run_script("-WriteChecklist", "-SummaryPath", offSummary, "-ChecklistPath", offOut)
    os.remove(offSummary)
    local offExists = io.open(offOut, "r")
    if offExists then
      offExists:close()
      os.remove(offOut)
    end
    assert.are_not.equal(0, offCode)
    assert.is_nil(offExists)
  end)
end)
