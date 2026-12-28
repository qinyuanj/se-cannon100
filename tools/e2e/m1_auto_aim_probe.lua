-- M1 #39 永久自瞄与两件样品实机探针。仅限 Studio 且 profileBridge 位于 m1_contest_%w+ 隔离测试域。
-- 前置：先注入 tools/e2e/m1_contest_probe.lua（同端），再注入本文件。
-- 首次注入：exec --platform server|client --file tools/e2e/m1_auto_aim_probe.lua
-- 查询：poll() 返回 M1_AUTO_AIM_POLL tag=<tag> done=<bool> [execOk=<bool> k=v ...]，结果字段以空格分隔。
-- C3 专项接口：lease_view / ledger_route_info / catalog_status（服务端）与
-- fire_on_departure / hold_shop_sync / release_shop_sync（客户端）。
-- 隔离平台查询的领取、累计与扣款仅作商品目录重放和样品结算证据，不冒充普通玩家真实购买。
-- DataStore 写入与无缓存回读均在 Task:Spawn 内执行；poll() 轮询结果，完成后日志也打印 M1_AUTO_AIM_ASYNC。
local run = game:GetService("RunService")
local sideServer = run and run:IsServer()
local sideClient = run and run:IsClient()
if not run or not run:IsStudio() or (not sideServer and not sideClient) then
  return "M1_AUTO_AIM unavailable: 仅限 Studio SE 试玩"
end

local TAG = "M1_AUTO_AIM"

local function num(value)
  if type(value) ~= "number" then return value == nil and "none" or tostring(value) end
  if value % 1 == 0 then return string.format("%d", value) end
  return string.format("%.3f", value)
end

local function clean(value)
  if value == nil then return "none" end
  return tostring(value):gsub("%s+", "_")
end

local function push_bounded(list, item, limit)
  list[#list + 1] = item
  while #list > limit do table.remove(list, 1) end
end

if sideServer then
  local main = require("server.main")
  local scope = main.profileBridge and main.profileBridge.isolation
    and main.profileBridge.isolation.testScope
  assert(type(scope) == "string" and scope:match("^m1_contest_%w+$"),
    "自瞄探针只允许 m1_contest_%w+ 隔离测试域，当前=" .. tostring(scope))
  if main.autoAimProbe then return main.autoAimProbe.read() end

  local contest = main.contestProbe
  assert(contest, "请先注入 tools/e2e/m1_contest_probe.lua")

  local constants = require("common.core.constants")
  local catalog = require("common.core.catalog")
  local scene_config = require("common.domain.scene_config")
  local ship_stats = require("common.domain.ship_stats")
  local weapons = require("common.domain.weapons")
  local profile_schema = require("server.rules.profile_schema")
  local session_registry = require("server.rules.session_registry")
  local continuous_effects = require("server.rules.continuous_effects")
  local auto_aim_rule = require("server.rules.auto_aim")
  local host_utils = require("server.host.host_utils")
  local diamond_rule = require("server.rules.diamond_ledger")

  local world = game:GetService("World")
  local task_service = game:GetService("Task")
  local runtime = main.runtime
  local bridge = main.commodityBridge
  local ledger = main.entitlementLedger
  local diamond_ledger = main.diamondLedger
  local store = main.profileStore
  local SCENE = scene_config.get_scene()
  local DIAMOND_VERSION = "m1_contest_diamond_v1"
  local DIAMOND_SOURCE = "m1_contest_isolated:diamond_100"

  local probe = {
    side = "server",
    submissions = {},
    submissionsTotal = 0,
    autoAcceptedTotal = 0,
    manualAcceptedTotal = 0,
    spendSeq = 0,
    stage = "init",
    asyncTag = "none",
    asyncResult = "idle",
    lastDbText = "none",
    asyncExecOk = true,
    originalSubmit = runtime.submit_weapon_intent,
    toggleOp = "none", toggleStatus = "none",
    previousLogEnabled = runtime.autoAimLogEnabled,
  }

  local function now_seconds()
    return host_utils.server_now(world)
  end

  local function human_session()
    local found
    for _, session in pairs(runtime.registry.sessionsByAccount or {}) do
      if session.actorKind == constants.ACTOR_KINDS.PLAYER or session.actorKind == "player" then
        if found then return nil end
        found = session
      end
    end
    return found
  end

  local function assert_isolated_session()
    local current_scope = main.profileBridge.isolation.testScope
    assert(current_scope:match("^m1_contest_%w+$"), "隔离域已变化，拒绝写入: " .. tostring(current_scope))
    local session = human_session()
    assert(session, "找不到唯一人类玩家会话")
    local lease = store:get_active_lease(session.accountKey)
    assert(lease and lease.entryId == session.entryId, "主档租约 entryId 与当前会话不一致，请重进后再试")
    return session
  end

  local function diamond_summary(profile)
    local ent = type(profile) == "table" and profile.entitlements or {}
    local wallet = type(profile) == "table" and profile.wallet or {}
    local counts = ent.creditedCounts or {}
    return string.format("diamond=%s credited=%s owned=%s enabled=%s",
      num(wallet.diamondBalance), num(tonumber(counts[catalog.BUSINESS_IDS.DIAMOND_100]) or 0),
      tostring(ent.autoAimOwned == true), tostring(ent.autoAimEnabled == true))
  end

  local function sync_session(session, profile_data, fallback_profile)
    local data = profile_data
    if not data and fallback_profile then
      data = profile_schema.to_session_profile_data(fallback_profile)
    end
    if data then
      session_registry.update_progress_and_entitlements(
        runtime.registry, session.accountKey, data.confirmedProgress, data.entitlements
      )
      runtime:send_snapshot(session.accountKey)
    end
    if bridge and bridge.push_shop_state then
      bridge:push_shop_state(
        runtime, session.accountKey, session.entryId, session.recoveryStatus, false
      )
    end
  end

  local function run_async(tag_name, fn)
    probe.asyncTag = tag_name
    probe.asyncResult = "pending"
    probe.asyncExecOk = false
    task_service:Spawn(function()
      local ok, result = pcall(fn)
      probe.asyncExecOk = ok
      local text = ok and tostring(result) or ("error=" .. clean(result))
      probe.asyncResult = text
      print(string.format("%s_ASYNC %s %s", TAG, tag_name, text))
    end)
    return string.format("%s_ASYNC status=pending tag=%s", TAG, tag_name)
  end

  local function reconcile_diamond(session, count)
    return ledger:reconcile_business_item({
      accountKey = session.accountKey,
      entryId = session.entryId,
      businessId = catalog.BUSINESS_IDS.DIAMOND_100,
      trigger = "M1AutoAimProbeIsolatedBasis",
      platformQuery = {
        ok = true,
        count = count,
        deliveryBasis = diamond_rule.DELIVERY_BASIS.MONOTONIC_CUMULATIVE_COUNT,
        commodityVersion = DIAMOND_VERSION,
        sourceKey = DIAMOND_SOURCE,
        isSimulated = true,
        isolatedBasis = "m1_contest_isolated_diamond_sample",
      },
      nowSeconds = now_seconds(),
    })
  end

  local function step_diamond(session, count)
    local res = reconcile_diamond(session, count)
    local lease = store:get_active_lease(session.accountKey)
    sync_session(session, res.sessionProfileData, lease and lease.profile)
    local ent = lease and lease.profile.entitlements or {}
    local wallet = lease and lease.profile.wallet or {}
    local counts = ent.creditedCounts or {}
    return {
      delta = res.deltaDiamonds or 0,
      outcome = res.grantOutcome or res.reason,
      balance = wallet.diamondBalance or 0,
      credited = tonumber(counts[catalog.BUSINESS_IDS.DIAMOND_100]) or 0,
      autoCredited = tonumber(counts[catalog.BUSINESS_IDS.AUTO_AIM]) or 0,
    }
  end

  local function spend_diamond(session, amount, op_id)
    probe.spendSeq = probe.spendSeq + 1
    op_id = op_id or string.format("m1_auto_aim_spend:%s:%d", session.accountKey, probe.spendSeq)
    local res = diamond_ledger:spend_diamonds({
      accountKey = session.accountKey,
      entryId = session.entryId,
      opId = op_id,
      amount = amount,
      reason = "m1_auto_aim_probe_spend",
      nowSeconds = now_seconds(),
    })
    local lease = store:get_active_lease(session.accountKey)
    sync_session(session, res.sessionProfileData, lease and lease.profile)
    return res, lease and lease.profile
  end

  function probe.confirm_scope()
    local session = assert_isolated_session()
    local iso = main.profileBridge.isolation
    return string.format("%s_SCOPE ok=true scope=%s store=%s account=%s entry=%s alias=%s",
      TAG, clean(iso.testScope), clean(iso.dataStoreName), clean(session.accountKey),
      clean(session.entryId), clean(session.displayName))
  end

  function probe.poll()
    if probe.asyncResult == "pending" then
      return string.format("%s_POLL tag=%s done=false", TAG, clean(probe.asyncTag))
    end
    return string.format("%s_POLL tag=%s done=true execOk=%s %s",
      TAG, clean(probe.asyncTag), tostring(probe.asyncExecOk), probe.asyncResult)
  end

  function probe.inject_auto_aim()
    return run_async("inject_auto_aim", function()
      local session = assert_isolated_session()
      local res = ledger:reconcile_business_item({
        accountKey = session.accountKey,
        entryId = session.entryId,
        businessId = catalog.BUSINESS_IDS.AUTO_AIM,
        trigger = "M1AutoAimProbeIsolatedBasis",
        platformQuery = {
          ok = true, hasCommodity = true, count = 1, isSimulated = true,
          isolatedBasis = "m1_contest_isolated_auto_aim_sample",
        },
        nowSeconds = now_seconds(),
      })
      local lease = store:get_active_lease(session.accountKey)
      sync_session(session, res.sessionProfileData, lease and lease.profile)
      contest.verify()
      local rb = store:read_account_profile(session)
      probe.lastDbText = rb.ok and diamond_summary(rb.record) or ("db_failed=" .. clean(rb.reason))
      local leaseProfile = lease and lease.profile or {}
      local leaseEnt = leaseProfile.entitlements or {}
      local leaseCounts = leaseEnt.creditedCounts or {}
      local autoCredited = tonumber(leaseCounts[catalog.BUSINESS_IDS.AUTO_AIM]) or 0
      local diamondBal = leaseProfile.wallet and leaseProfile.wallet.diamondBalance or 0
      return string.format("ok=%s outcome=%s basis=%s sessionOwned=%s sessionEnabled=%s autoCredited=%d diamondBal=%d db=%s evidence=isolated_simulated_reconcile",
        tostring(res.ok), clean(res.grantOutcome), clean(res.deliveryBasis),
        tostring(session.entitlements.autoAimOwned == true),
        tostring(session.entitlements.autoAimEnabled == true), autoCredited, diamondBal, clean(probe.lastDbText))
    end)
  end

  function probe.diamond_step(count)
    return run_async("diamond_step_" .. tostring(count), function()
      local session = assert_isolated_session()
      local s = step_diamond(session, count)
      local rb = store:read_account_profile(session)
      probe.lastDbText = rb.ok and diamond_summary(rb.record) or ("db_failed=" .. clean(rb.reason))
      return string.format("obs=%d delta=%s outcome=%s bal=%d credited=%d autoCredited=%d db=%s evidence=isolated_simulated_reconcile",
        count, num(s.delta), clean(s.outcome), s.balance, s.credited, s.autoCredited, clean(probe.lastDbText))
    end)
  end

  function probe.diamond_sequence()
    return run_async("diamond_sequence", function()
      local session = assert_isolated_session()
      local lease = store:get_active_lease(session.accountKey)
      local ent0 = lease.profile.entitlements or {}
      local start_credited = tonumber(ent0.creditedCounts and ent0.creditedCounts.diamond_100) or 0
      local start_balance = lease.profile.wallet.diamondBalance or 0
      assert(start_credited == 0 and start_balance == 0,
        "钻石序列要求全新隔离档余额与累计均为 0，当前 balance=" .. tostring(start_balance)
          .. " credited=" .. tostring(start_credited))

      local deltas = {}
      local last
      for _, count in ipairs({ 0, 1, 1, 2, 1, 2 }) do
        last = step_diamond(session, count)
        deltas[#deltas + 1] = tostring(last.delta)
      end
      local seq = table.concat(deltas, ",")
      local seq_ok = seq == "0,100,0,100,0,0"

      local ladder_deltas = {}
      for _, count in ipairs({ 3, 4, 5 }) do
        local s = step_diamond(session, count)
        ladder_deltas[#ladder_deltas + 1] = tostring(s.delta)
      end
      local sixth = step_diamond(session, 6)
      local limit6_ok = table.concat(ladder_deltas, ",") == "100,100,100"
        and sixth.delta == 0 and sixth.outcome == "limit_reached_blocked" and sixth.credited == 5

      local before_spend = sixth.balance
      local spend_res, spend_profile = spend_diamond(session, before_spend, nil)
      local spend_balance = spend_profile.wallet.diamondBalance or 0
      local replay_deltas = {}
      for _, count in ipairs({ 6, 5, 2, 1 }) do
        local s = step_diamond(session, count)
        replay_deltas[#replay_deltas + 1] = tostring(s.delta)
      end
      local replay = table.concat(replay_deltas, ",")
      local replay_ok = replay == "0,0,0,0" and spend_res.ok == true and spend_balance == 0

      local final_rb = store:read_account_profile(session)
      probe.lastDbText = final_rb.ok and diamond_summary(final_rb.record) or "db_failed"
      local final_wallet = final_rb.record and final_rb.record.wallet or {}
      local final_balance = final_wallet.diamondBalance or 0
      local db_ok = final_rb.ok and final_balance == 0 and probe.lastDbText:find("credited=5", 1, true) ~= nil
      contest.verify()
      local pass = seq_ok and limit6_ok and replay_ok and db_ok and spend_balance == 0
      return string.format(
        "pass=%s seq=%s seqOk=%s sixth=%s delta=%d limit6Ok=%s spend=%d->%d replay=%s finalBal=%d db=%s evidence=isolated_simulated_reconcile",
        tostring(pass), seq, tostring(seq_ok), clean(sixth.outcome), sixth.delta, tostring(limit6_ok),
        before_spend, spend_balance, replay, final_balance, clean(probe.lastDbText)
      )
    end)
  end

  function probe.spend_diamonds(amount, op_id)
    return run_async("spend_diamonds", function()
      local session = assert_isolated_session()
      local res, profile = spend_diamond(session, amount, op_id)
      contest.verify()
      local effective_op = res.opId or op_id
      return string.format("ok=%s replay=%s mutated=%s op=%s spent=%s %s reason=%s evidence=isolated_ledger_spend",
        tostring(res.ok), tostring(res.idempotentReplay == true), tostring(res.mutated == true),
        clean(effective_op), num(res.spentAmount), diamond_summary(profile), clean(res.reason))
    end)
  end

  function probe.read_back()
    return run_async("read_back", function()
      local session = assert_isolated_session()
      local rb = store:read_account_profile(session)
      assert(rb.ok and rb.record, "无缓存回读失败: " .. tostring(rb.reason))
      probe.lastDbText = diamond_summary(rb.record) .. " rev=" .. num(rb.record.revision)
      contest.verify()
      return probe.lastDbText
    end)
  end

  function probe.lease_view()
    local session = assert_isolated_session()
    local lease = store:get_active_lease(session.accountKey)
    local profile = lease and lease.profile or {}
    local ent = profile.entitlements or {}
    local counts = ent.creditedCounts or {}
    local wallet = profile.wallet or {}
    return table.concat({
      TAG .. "_LEASE",
      "scope=" .. clean(main.profileBridge.isolation.testScope),
      "entry=" .. clean(session.entryId),
      "owned=" .. tostring(ent.autoAimOwned == true),
      "enabled=" .. tostring(ent.autoAimEnabled == true),
      "autoCredited=" .. num(counts[catalog.BUSINESS_IDS.AUTO_AIM] or 0),
      "diamond=" .. num(wallet.diamondBalance or 0),
      "credited=" .. num(counts[catalog.BUSINESS_IDS.DIAMOND_100] or 0),
      "rev=" .. num(profile.revision or 0),
    }, " ")
  end

  function probe.ledger_route_info()
    local auto_handler = ledger.handlers and ledger.handlers[catalog.BUSINESS_IDS.AUTO_AIM]
    local diamond_handler = ledger.handlers and ledger.handlers[catalog.BUSINESS_IDS.DIAMOND_100]
    local same_store = ledger.profileStore == store and diamond_ledger.profileStore == store
    return string.format("%s_ROUTE autoHandler=%s diamondHandler=%s sameStore=%s",
      TAG, tostring(type(auto_handler) == "function"), tostring(type(diamond_handler) == "function"),
      tostring(same_store))
  end

  function probe.catalog_status()
    local commodity_bridge = main.commodityBridge
    local env_catalog = commodity_bridge and commodity_bridge.envCatalog
    local function describe_item(business_id)
      local item = env_catalog and catalog.find_by_business_id(env_catalog, business_id) or nil
      if not item then return "none" end
      return string.format("%s|%s|%s|%d",
        clean(item.rawId), clean(item.productId), clean(item.commodityId), #(item.commodityInfos or {}))
    end
    local env_name = (env_catalog and env_catalog.environment) or (commodity_bridge and commodity_bridge.environment)
    return string.format("%s_CATALOG env=%s auto=%s diamond=%s",
      TAG, clean(env_name), describe_item(catalog.BUSINESS_IDS.AUTO_AIM),
      describe_item(catalog.BUSINESS_IDS.DIAMOND_100))
  end

  -- 兼容既有离线探针用例的旧适配；C3 验收脚本不调用这两个摆位接口。
  function probe.duel()
    contest.duel()
    return probe.read()
  end

  function probe.place(side, x, z, heading)
    local voyage = contest.place(side, x, z, heading)
    return string.format("%s_PLACE side=%s voyage=%s x=%s z=%s heading=%s",
      TAG, tostring(side), clean(voyage), num(x), num(z), num(heading or 0))
  end

  function probe.set_stage(name)
    probe.stage = tostring(name or "stage")
    return TAG .. " stage=" .. clean(probe.stage)
  end

  function probe.trace(limit)
    local lines = {}
    local first = math.max(1, #probe.submissions - (tonumber(limit) or 30) + 1)
    for i = first, #probe.submissions do
      local e = probe.submissions[i]
      lines[#lines + 1] = string.format(
        "%s_FIRE %s now=%.3f stage=%s weapon=%s action=%s acc=%s reason=%s op=%s salvo=%s",
        TAG, e.kind, e.now, clean(e.stage), clean(e.weapon), clean(e.action),
        tostring(e.accepted), clean(e.reason), clean(e.operationId), clean(e.salvoId)
      )
    end
    return #lines > 0 and table.concat(lines, "\n") or TAG .. "_FIRE empty"
  end

  function probe.read()
    local session = human_session()
    if not session then return TAG .. "_SERVER ok=false reason=no_unique_human_session" end
    local combat = session.combat or {}
    local cd = combat.cooldowns or {}
    local now = now_seconds()
    local candidates = {}
    for _, s in pairs(runtime.registry.sessionsByAccount or {}) do
      candidates[#candidates + 1] = s
    end
    local state = { scene = SCENE }
    local cannon_target, cannon_why = auto_aim_rule.select_target(state, session, "cannon", now, candidates)
    local torp_target, torp_why = auto_aim_rule.select_target(state, session, "torpedo", now, candidates)
    if cannon_target then cannon_why = "ok" end
    if torp_target then torp_why = "ok" end
    local ent = session.entitlements or {}
    local ship = ship_stats.resolve(combat)
    local cannon_info = weapons.snapshot(ship, "cannon", now) or {}
    local torp_info = weapons.snapshot(ship, "torpedo", now) or {}
    local pos = session.shipPosition
    return table.concat({
      TAG .. "_SERVER ok=true",
      "stage=" .. clean(probe.stage),
      "toggleOp=" .. probe.toggleOp, "toggleStatus=" .. probe.toggleStatus,
      "run=" .. clean(runtime.banner and runtime.banner.runId),
      "account=" .. clean(session.accountKey),
      "entry=" .. clean(session.entryId),
      "voyage=" .. clean(session.voyageId),
      "diamond=" .. num(ent.diamondBalance or 0),
      "state=" .. clean(session.state),
      "recovery=" .. clean(session.recoveryStatus),
      "owned=" .. tostring(ent.autoAimOwned == true),
      "enabled=" .. tostring(ent.autoAimEnabled == true),
      "hp=" .. num(combat.hp),
      "pos=" .. (pos and string.format("%s,%s,%s", num(pos.x), num(pos.y), num(pos.z)) or "none"),
      "cannonCd=" .. num(math.max(0, (cd.cannon or 0) - now)),
      "torpedoCd=" .. num(math.max(0, (cd.torpedo or 0) - now)),
      "cannonRange=" .. num(cannon_info.range),
      "torpedoRange=" .. num(torp_info.range),
      "cannonTarget=" .. clean(cannon_target and cannon_target.accountKey),
      "cannonWhy=" .. clean(cannon_why),
      "torpedoTarget=" .. clean(torp_target and torp_target.accountKey),
      "torpedoWhy=" .. clean(torp_why),
      "shield=" .. tostring(continuous_effects.is_shielded(combat, now)),
      "autoLogSize=" .. #(runtime.autoAimLog or {}),
      "subTotal=" .. probe.submissionsTotal,
      "subAutoAcc=" .. probe.autoAcceptedTotal,
      "subManualAcc=" .. probe.manualAcceptedTotal,
      "db=" .. clean(probe.lastDbText),
      "async=" .. clean(probe.asyncTag .. ":" .. probe.asyncResult),
    }, " ")
  end

  local function wrapped_submit(self, sender, payload, now, options)
    local result = probe.originalSubmit(self, sender, payload, now, options)
    if type(payload) == "table" and payload.weapon then
      local is_auto = type(options) == "table" and options.skipReceiptMessage == true
      local msg = type(result) == "table" and result.message or nil
      local accepted = type(msg) == "table" and msg.accepted == true
      local step_now = type(now) == "number" and now or now_seconds()
      probe.submissionsTotal = probe.submissionsTotal + 1
      if accepted and is_auto then probe.autoAcceptedTotal = probe.autoAcceptedTotal + 1 end
      if accepted and not is_auto then probe.manualAcceptedTotal = probe.manualAcceptedTotal + 1 end
      push_bounded(probe.submissions, {
        now = step_now,
        kind = is_auto and "auto" or "manual",
        weapon = payload.weapon,
        action = type(result) == "table" and result.action or type(result),
        accepted = accepted,
        reason = type(msg) == "table" and msg.reason or (type(result) == "table" and result.reason or nil),
        operationId = payload.operationId,
        salvoId = type(msg) == "table" and msg.salvo and msg.salvo.id or nil,
        stage = probe.stage,
      }, 512)
    end
    return result
  end

  local handle, set_toggle = bridge.handle_client_message, ledger.set_auto_aim_enabled
  local function observe_request(self, instance, sender, payload, ...)
    if type(payload) == "table" and payload.type == constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST then
      probe.toggleOp, probe.toggleStatus = payload.operationId, "received"
      print(TAG .. "_TOGGLE received op=" .. probe.toggleOp .. " epoch=" .. tostring(payload.connectionEpoch))
    end
    return handle(self, instance, sender, payload, ...)
  end

  local function observe_toggle(self, params)
    probe.toggleOp, probe.toggleStatus = params.opId, "writing"
    local result = set_toggle(self, params)
    probe.toggleStatus = result.ok and "committed" or clean(result.reason)
    print(TAG .. "_TOGGLE " .. probe.toggleStatus .. " op=" .. params.opId .. " enabled=" .. tostring(result.autoAimEnabled))
    return result
  end
  bridge.handle_client_message, ledger.set_auto_aim_enabled = observe_request, observe_toggle

  function probe.stop()
    if ledger.set_auto_aim_enabled == observe_toggle then ledger.set_auto_aim_enabled = set_toggle end
    if bridge.handle_client_message == observe_request then bridge.handle_client_message = handle end
    if runtime.submit_weapon_intent == wrapped_submit then
      runtime.submit_weapon_intent = probe.originalSubmit
    end
    runtime.autoAimLogEnabled = probe.previousLogEnabled
    main.autoAimProbe = nil
    return TAG .. "_SERVER stopped"
  end

  runtime.autoAimLogEnabled = true
  runtime.submit_weapon_intent = wrapped_submit
  main.autoAimProbe = probe
  local initial = probe.read()
  print("BEGIN " .. initial)
  return initial
end

local constants = require("common.core.constants")
local catalog = require("common.core.catalog")
local shop_view = require("client.rules.shop_view")
local main = require("client.main")
if main.autoAimProbe then return main.autoAimProbe.read() end

local panel = main.shopPanel
local runtime = main.runtime
local input = game:GetService("UserInputService")
assert(panel and runtime, "client.main 缺少 shopPanel 或 runtime")

local probe = {
  side = "client",
  events = {},
  toggleCalls = {},
  connections = {},
  heldShopSync = {},
  holdShopSync = false,
  lastToggleAction = "none",
  lastToggleReason = "none",
  lastToggleOp = "none",
  unownedBlocked = 0,
  stage = "init",
  pairState = "none",
  originalRequestToggle = panel.request_toggle_auto_aim,
  originalCustomMessage = runtime.hooks and runtime.hooks.onCustomMessage or nil,
  stopped = false,
}

local function log(kind, text)
  local at = runtime.elapsedSeconds or 0
  push_bounded(probe.events, string.format("%.3f %s %s", at, kind, text), 120)
  print(string.format("%s_CEVT %.3f %s %s", TAG, at, kind, text))
end

local function coordinates(name, node)
  if not node then return name .. "_px=none,none" end
  local anchor = node:GetWorldPosition()
  local ui = Vector2.New(
    anchor.x + (0.5 - node.Anchor.x) * node.Size.x,
    anchor.y + (0.5 - node.Anchor.y) * node.Size.y
  )
  local screen = input:ConvertUIToScreenPosition(ui)
  return string.format("%s_ui=%.1f,%.1f %s_px=%.0f,%.0f", name, ui.x, ui.y, name, screen.x, screen.y)
end

function probe.positions()
  local widgets = (panel.itemWidgets or {})[catalog.BUSINESS_IDS.AUTO_AIM] or {}
  local diamond_widgets = (panel.itemWidgets or {})[catalog.BUSINESS_IDS.DIAMOND_100] or {}
  local fields = {
    TAG .. "_POS",
    coordinates("label", widgets.label),
    coordinates("toggle", widgets.toggleButton),
    coordinates("buy", widgets.buyButton),
    coordinates("reconcile", panel.reconcileButton),
    coordinates("dlabel", diamond_widgets.label),
    coordinates("dbuy", diamond_widgets.buyButton),
  }
  return table.concat(fields, " ")
end

function probe.read()
  local view = shop_view.get_item_view(panel.viewState, catalog.BUSINESS_IDS.AUTO_AIM)
  local dview = shop_view.get_item_view(panel.viewState, catalog.BUSINESS_IDS.DIAMOND_100)
  local snapshot = runtime.syncState and runtime.syncState.currentSnapshot or panel.lastSnapshot
  local combat = snapshot and snapshot.combat or {}
  local ent = snapshot and snapshot.entitlements or {}
  local cd = combat.cooldowns or {}
  local widgets = (panel.itemWidgets or {})[catalog.BUSINESS_IDS.AUTO_AIM] or {}
  local diamond_widgets = (panel.itemWidgets or {})[catalog.BUSINESS_IDS.DIAMOND_100] or {}
  return table.concat({
    TAG .. "_CLIENT",
    "stage=" .. clean(probe.stage),
    "entry=" .. clean(panel.viewState.entryId),
    "recovery=" .. clean(panel.viewState.recoveryStatus),
    "reconciling=" .. tostring(panel.viewState.reconciling == true),
    "owned=" .. tostring(view.owned),
    "enabled=" .. tostring(view.autoAimEnabled),
    "canToggle=" .. tostring(view.canToggleAutoAim),
    "statusLabel=" .. clean(view.statusLabel),
    "labelText=" .. clean(widgets.label and widgets.label.Text),
    "buttonText=" .. clean(widgets.toggleButton and widgets.toggleButton.ButtonText),
    "buttonDisabled=" .. tostring(widgets.toggleButton and widgets.toggleButton.Disabled == true),
    "buttonTouchEnabled=" .. tostring(widgets.toggleButton and widgets.toggleButton.TouchEnabled),
    "panelVisible=" .. tostring(panel.rootNode and panel.rootNode.Visible),
    "uiDiamond=" .. num(panel.viewState.diamondBalance),
    "snapDiamond=" .. num(ent.diamondBalance),
    "diamondCredited=" .. num(dview.creditedCount),
    "diamondLimit=" .. num(dview.permanentLimit),
    "diamondStatus=" .. clean(dview.statusLabel),
    "diamondLabelText=" .. clean(diamond_widgets.label and diamond_widgets.label.Text),
    "buyDisabled=" .. tostring(widgets.buyButton and widgets.buyButton.Disabled == true),
    "dbuyDisabled=" .. tostring(diamond_widgets.buyButton and diamond_widgets.buyButton.Disabled == true),
    "reconcileDisabled=" .. tostring(panel.reconcileButton and panel.reconcileButton.Disabled == true),
    "snapCannonCd=" .. num(cd.cannon or 0),
    "snapTorpedoCd=" .. num(cd.torpedo or 0),
    "ver=" .. num(snapshot and snapshot.snapshotVersion),
    "toggleCalls=" .. #probe.toggleCalls,
    "lastToggleAction=" .. clean(probe.lastToggleAction),
    "lastToggleReason=" .. clean(probe.lastToggleReason),
    "lastToggleOp=" .. clean(probe.lastToggleOp),
    "lastPair=" .. clean(probe.pairState),
    "unownedBlocked=" .. tostring(probe.unownedBlocked),
    "holdShop=" .. tostring(probe.holdShopSync),
    "heldCount=" .. tostring(#probe.heldShopSync),
    (probe.positions():gsub("^" .. TAG .. "_POS ", "")),
  }, " ")
end

function probe.set_stage(name)
  probe.stage = tostring(name or "stage")
  return TAG .. "_CLIENT stage=" .. clean(probe.stage)
end

function probe.fire_on_departure(x, y)
  local helm = assert(main.m1Helm, "请先加载航行探针")
  local ship = main.shipPresentation:get_bound_ship_unit()
  local pivot = ship:GetPivot().Position
  local position = { x = pivot.x, z = pivot.z }
  local harbor = require("common.domain.scene_config").get_scene().harbor
  assert(require("common.domain.harbor_geometry").in_harbor(harbor, position), "请先驶入西北门")
  local gui = game:GetService("Players").LocalPlayer.PlayerGui.ScreenGui
  local origin = runtime.send_control_input
  local function on_course(instance, inputFields)
    local message = origin(instance, inputFields)
    if not message.isStop then
      runtime.send_control_input = origin
      probe.endDeparture = nil
      gui:SimulateTap(Vector2.New(x, y))
      probe.pairState = "fired:cannon"
      log("DEPART_FIRE", "inputSeq=" .. message.inputSeq)
    end
    return message
  end
  probe.endDeparture = function()
    if runtime.send_control_input == on_course then runtime.send_control_input = origin end
  end
  -- 靠门停稳后按住摇杆向西北驶出，在首个前进输入上点炮。
  helm.follow({ { x = position.x - 3, z = position.z + 3 } })
  runtime.send_control_input = on_course
  return "departing"
end

function probe.toggle(enabled)
  local res = panel:request_toggle_auto_aim(enabled == true)
  return string.format("%s_TOGGLE action=%s enabled=%s reason=%s op=%s",
    TAG, clean(res.action), tostring(enabled == true), clean(res.reason),
    clean(res.message and res.message.operationId))
end

function probe.trace()
  return #probe.events > 0 and table.concat(probe.events, "\n") or TAG .. "_CLIENT_TRACE empty"
end

function probe.hold_shop_sync()
  probe.heldShopSync = {}
  probe.holdShopSync = true
  return TAG .. "_HOLD holding=true held=0"
end

function probe.release_shop_sync()
  local held = probe.heldShopSync
  probe.heldShopSync = {}
  probe.holdShopSync = false
  for _, msg in ipairs(held) do
    if probe.originalCustomMessage then
      probe.originalCustomMessage(runtime, msg)
    end
  end
  return string.format("%s_RELEASE replayed=%d", TAG, #held)
end

function probe.stop()
  if probe.stopped then return TAG .. "_CLIENT stopped" end
  probe.stopped = true
  if probe.endDeparture then probe.endDeparture() end
  probe.release_shop_sync()
  for _, conn in ipairs(probe.connections) do
    pcall(function() conn:Disconnect() end)
  end
  if panel.request_toggle_auto_aim ~= probe.originalRequestToggle then
    panel.request_toggle_auto_aim = probe.originalRequestToggle
  end
  if runtime.hooks and runtime.hooks.onCustomMessage ~= probe.originalCustomMessage then
    runtime.hooks.onCustomMessage = probe.originalCustomMessage
  end
  main.autoAimProbe = nil
  return TAG .. "_CLIENT stopped"
end

local function wrapped_request_toggle(self, enabled, ...)
  local res = probe.originalRequestToggle(self, enabled, ...)
  probe.lastToggleAction = res.action or "none"
  probe.lastToggleReason = clean(res.reason)
  probe.lastToggleOp = clean(res.message and res.message.operationId)
  if res.action == "blocked" and res.reason == constants.REJECT_REASON.ENTITLEMENT_NOT_OWNED then
    probe.unownedBlocked = probe.unownedBlocked + 1
  end
  push_bounded(probe.toggleCalls, {
    enabled = enabled == true, action = res.action, operationId = res.message and res.message.operationId,
  }, 64)
  log("TOGGLE_CALL", string.format("enabled=%s action=%s reason=%s op=%s",
    tostring(enabled == true), clean(res.action), clean(res.reason), clean(res.message and res.message.operationId)))
  return res
end

panel.request_toggle_auto_aim = wrapped_request_toggle
if runtime.hooks then
  runtime.hooks.onCustomMessage = function(instance, payload)
    if type(payload) == "table" and payload.type == constants.MESSAGE_TYPES.SHOP_STATE_SYNC then
      if probe.holdShopSync then
        probe.heldShopSync[#probe.heldShopSync + 1] = payload
        return true
      end
      local auto_item
      for _, item in ipairs(payload.items or {}) do
        if item.businessId == catalog.BUSINESS_IDS.AUTO_AIM then auto_item = item end
      end
      log("SHOP_SYNC", string.format("ver=%s rec=%s owned=%s enabled=%s diamond=%s",
        num(payload.snapshotVersion), clean(payload.recoveryStatus),
        tostring(auto_item and auto_item.owned), tostring(auto_item and auto_item.autoAimEnabled),
        num(payload.diamondBalance)))
    end
    if probe.originalCustomMessage then return probe.originalCustomMessage(instance, payload) end
    return false
  end
end

if run.Heartbeat then
  probe.connections[#probe.connections + 1] = run.Heartbeat:Connect(function()
    local snapshot = runtime.syncState and runtime.syncState.currentSnapshot
    local cd = snapshot and snapshot.combat and snapshot.combat.cooldowns or {}
    local sig = table.concat({
      tostring(panel.viewState.diamondBalance), tostring(cd.cannon or 0), tostring(cd.torpedo or 0),
      tostring(snapshot and snapshot.snapshotVersion),
    }, "|")
    if sig ~= probe.lastSnapSig then
      probe.lastSnapSig = sig
      log("SNAP_CD", string.format("diamond=%s cdC=%s cdT=%s ver=%s",
        num(panel.viewState.diamondBalance), num(cd.cannon or 0), num(cd.torpedo or 0),
        num(snapshot and snapshot.snapshotVersion)))
    end
  end)
end

main.autoAimProbe = probe
local initial = probe.read()
print("BEGIN " .. initial)
return initial
