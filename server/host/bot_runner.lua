-- 服务端 Studio 本地机器人薄装配层：读取 RunService:IsStudio() 与显式测试开关，
-- 仅在双条件满足时经真实 runtime/ship_body/datastore_bridge/route_tracker/commodity_bridge 接入机器人。
local constants = require("common.m0.constants")
local combat = require("common.m1.combat_protocol")
local scene_config = require("common.m1.scene_config")
local host_utils = require("server.host.host_utils")
local duel_bot = require("server.rules.duel_bot")
local local_bot = require("server.rules.local_bot")
local session_registry = require("server.rules.session_registry")

local bot_runner = {}
local RunnerMethods = {}
RunnerMethods.__index = RunnerMethods

local DEFAULT_DRILL_BOT_ID = "drill_1"
local CONTROL_SEND_INTERVAL_SECONDS = 0.2

local safe_call = host_utils.safe_call

local function read_engine_players(playersService)
  local list = {}
  local players = host_utils.iter_players_sorted(playersService)
  for index = 1, #players do
    local player = players[index]
    local userId = player.UserId
    local name = (type(player.GetName) == "function") and player:GetName() or tostring(userId)
    list[#list + 1] = {
      accountKey = tostring(userId),
      displayName = tostring(name),
    }
  end
  return list
end

local function resolve_bot_account_key(state, botIdOrAccountKey)
  if type(botIdOrAccountKey) ~= "string" or #botIdOrAccountKey == 0 then
    return nil
  end
  if state.botsByAccount[botIdOrAccountKey] ~= nil then
    return botIdOrAccountKey
  end
  local prefix = state.botAccountPrefix
  if botIdOrAccountKey:sub(1, #prefix) == prefix then
    return botIdOrAccountKey
  end
  return prefix .. botIdOrAccountKey
end

local function normalize_weapon_intent(weaponOrIntent)
  if type(weaponOrIntent) == "string" then
    return {
      weapon = weaponOrIntent,
      aimMode = "tap",
      direction = { x = 0, z = 1 },
      rangeFraction = 1,
    }
  end
  if type(weaponOrIntent) ~= "table" then
    return nil
  end
  local intent = { weapon = weaponOrIntent.weapon }
  if weaponOrIntent.target ~= nil then
    intent.aimMode = weaponOrIntent.aimMode or "drag"
    intent.target = combat.copy(weaponOrIntent.target)
  else
    intent.aimMode = weaponOrIntent.aimMode or "tap"
    intent.direction = weaponOrIntent.direction and combat.copy(weaponOrIntent.direction) or { x = 0, z = 1 }
    intent.rangeFraction = weaponOrIntent.rangeFraction ~= nil and weaponOrIntent.rangeFraction or 1
  end
  return intent
end

local function parse_weapon_options(options)
  if type(options) == "string" or type(options) == "number" then
    return { operationId = tostring(options) }
  end
  return type(options) == "table" and options or {}
end

function bot_runner.new(deps, config)
  assert(type(deps) == "table", "deps table required")
  local cfg = type(config) == "table" and config or {}
  local world = game:GetService("World")
  local playersService = game:GetService("Players")
  local runService = game:GetService("RunService")

  local isStudio = runService ~= nil
    and type(runService.IsStudio) == "function"
    and runService:IsStudio() == true
  local testEnabled = cfg.testEnabled == true
  local banner = deps.runtime and deps.runtime.banner or nil
  local playSessionId = banner and banner.playSessionId or "unknown"
  local runId = banner and banner.runId or "unknown"
  local canOverridePlatformProvider = deps.commodityBridge ~= nil
    and type(deps.commodityBridge.set_bot_platform_provider) == "function"
  local previousPlatformProvider = canOverridePlatformProvider
    and deps.commodityBridge.botPlatformProvider or nil

  local state = local_bot.new({
    isStudio = isStudio,
    testEnabled = testEnabled,
    playSessionId = playSessionId,
    runId = runId,
    botAccountPrefix = cfg.botAccountPrefix,
    aliasPrefix = cfg.aliasPrefix,
  })

  local runner = {
    world = world,
    playersService = playersService,
    runtime = deps.runtime,
    shipBody = deps.shipBody,
    profileBridge = deps.profileBridge,
    routeTracker = deps.routeTracker,
    commodityBridge = deps.commodityBridge,
    state = state,
    enabled = local_bot.can_spawn(state),
    gateReason = state.gateReason,
    autoDrill = cfg.autoDrill == true,
    drillBotId = cfg.drillBotId or DEFAULT_DRILL_BOT_ID,
    simClockSeconds = 0,
    lastControlSentByAccount = {},
    weaponSeq = 0,
    weaponResultsByOperation = {},
    duel = nil,
    platformProviderOverridden = false,
    previousPlatformProvider = previousPlatformProvider,
  }
  setmetatable(runner, RunnerMethods)

  if runner.enabled then
    if canOverridePlatformProvider then
      runner.commodityBridge:set_bot_platform_provider(
        local_bot.create_platform_provider(state, cfg.botPlatformMock)
      )
      runner.platformProviderOverridden = true
    end
    print(string.format(
      "[se-cannon100] local_bot enabled=true isStudio=true session=%s run=%s autoDrill=%s",
      tostring(playSessionId),
      tostring(runId),
      tostring(runner.autoDrill)
    ))
  end

  return runner
end

function RunnerMethods:_now()
  return host_utils.server_now(self.world, self.simClockSeconds)
end

function RunnerMethods:_rule_deps()
  return {
    registry = self.runtime and self.runtime.registry or nil,
    shipControl = self.shipBody and self.shipBody.controller or nil,
    profileStore = self.profileBridge and self.profileBridge.store or nil,
    routeState = self.routeTracker and self.routeTracker.state or nil,
  }
end

function RunnerMethods:_sync_bot_phase_from_runtime(accountKey, nowSeconds)
  if not self.runtime then
    return local_bot.get_bot(self.state, accountKey)
  end
  local session = session_registry.get_session(self.runtime.registry, accountKey)
  local synced = local_bot.sync_host_session(self.state, accountKey, session, nowSeconds)
  if synced.logEntry then
    print(local_bot.format_event_log(synced.logEntry))
  end
  if synced.transition == "recovery_failed" then
    self.runtime:remove_bot(accountKey)
  end
  return synced.bot
end

function RunnerMethods:log_roster()
  if not self.enabled then
    return nil
  end
  local enginePlayers = read_engine_players(self.playersService)
  local registry = self.runtime and self.runtime.registry or nil
  local roster = local_bot.build_roster_snapshot(self.state, enginePlayers, registry)
  print(local_bot.format_roster_log(roster))
  return roster
end

function RunnerMethods:spawn_bot(botId, options)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local opts = type(options) == "table" and options or {}
  local now = self:_now()
  local began = local_bot.begin_host_entry(self.state, {
    botId = botId or self.drillBotId,
    displayName = opts.displayName,
    testAccountAlias = opts.testAccountAlias,
  }, now)
  if not began.ok then
    return began
  end

  local identity = began.identity
  local accountKey = identity.accountKey
  if began.bot and began.bot.phase == local_bot.PHASES.DESTROYING then
    return { ok = false, reason = "destroy_in_progress", identity = identity }
  end

  local reg = self.runtime:register_bot({
    accountKey = accountKey,
    displayName = identity.displayName,
    connectionId = identity.connectionId,
    requiresRecovery = true,
  })
  local recorded = local_bot.record_host_register_result(self.state, accountKey, reg, now)
  if recorded.logEntry then
    print(local_bot.format_event_log(recorded.logEntry))
  end
  if not recorded.ok then
    return { ok = false, reason = recorded.reason, identity = identity }
  end
  if recorded.deduplicated then
    self:_sync_bot_phase_from_runtime(accountKey, now)
    return {
      ok = true,
      deduplicated = true,
      identity = identity,
      session = reg.session,
    }
  end

  if reg.session.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING
    and self.profileBridge
    and type(self.profileBridge.start_recovery) == "function" then
    self.profileBridge:start_recovery(self.runtime, nil, reg.session)
  end

  self:_sync_bot_phase_from_runtime(accountKey, now)
  self:log_roster()
  return {
    ok = true,
    identity = identity,
    session = session_registry.get_session(self.runtime.registry, accountKey),
  }
end

function RunnerMethods:get_bot_status(botId)
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  if not accountKey then
    return { ok = false, reason = "bot_not_found" }
  end
  local now = self:_now()
  if self.runtime then
    self:_sync_bot_phase_from_runtime(accountKey, now)
  end
  local botView = local_bot.get_bot(self.state, accountKey)
  local residual = local_bot.inspect_residual(self.state, self:_rule_deps(), accountKey)
  return {
    ok = botView ~= nil,
    now = now,
    accountKey = accountKey,
    bot = botView,
    session = self.runtime and session_registry.get_session(self.runtime.registry, accountKey) or nil,
    pose = self.shipBody and self.shipBody:get_ship_pose(accountKey) or nil,
    residual = residual,
  }
end

function RunnerMethods:cancel_script()
  if self.duel then
    duel_bot.cancel(self.duel.state, "cancelled", self:_now())
  end
end

function RunnerMethods:sail_duel(botId, playerPose, options)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local opts = type(options) == "table" and options or {}
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  if accountKey and self.runtime then
    self:_sync_bot_phase_from_runtime(accountKey, self:_now())
  end
  local botView = accountKey and local_bot.get_bot(self.state, accountKey) or nil
  if not botView or botView.phase ~= local_bot.PHASES.SAILING then
    return { ok = false, reason = "bot_not_active" }
  end
  if self.duel and self.duel.accountKey == accountKey
    and (self.duel.state.phase == "sailing" or self.duel.state.phase == "arrived") then
    return { ok = true, deduplicated = true, state = self.duel.state }
  end
  local botPose = self.shipBody and self.shipBody:get_ship_pose(accountKey) or nil
  if not botPose then
    return { ok = false, reason = "bot_pose_missing" }
  end
  local harbor = opts.harbor or scene_config.get_scene().harbor
  local state = duel_bot.new({ botId = botId or self.drillBotId })
  local started = duel_bot.begin_sail(state, {
    playerPose = playerPose,
    botPose = botPose,
    harbor = harbor,
    nowSeconds = self:_now(),
  })
  if not started.ok then
    return started
  end
  self.duel = {
    accountKey = accountKey,
    botId = botId or self.drillBotId,
    state = state,
    lastPlan = nil,
    error = nil,
  }
  self:_step_duel(self:_now())
  started.state = state
  return started
end

function RunnerMethods:_step_duel(nowSeconds)
  if not self.duel then
    return
  end
  local state = self.duel.state
  if state.phase ~= "sailing" then
    return
  end
  local pose = self.shipBody and self.shipBody:get_ship_pose(self.duel.accountKey) or nil
  if not pose then
    self.duel.error = "bot_pose_missing"
    duel_bot.cancel(state, "bot_pose_missing", nowSeconds)
    return
  end
  local plan = duel_bot.step(state, pose, nowSeconds)
  self.duel.lastPlan = plan
  if plan.action == "turn" then
    local res = self:submit_turn(self.duel.botId, plan.dirX, plan.dirZ, plan.throttle)
    if res.accepted then
      self.duel.error = nil
    else
      self.duel.error = res.reason or "control_rejected"
    end
  elseif plan.action == "stop" then
    local res = self:submit_stop(self.duel.botId)
    if res.accepted then
      self.duel.error = nil
    else
      state.phase = "sailing"
      self.duel.error = res.reason or "stop_rejected"
    end
  end
end

function RunnerMethods:_next_weapon_operation_id(accountKey, intent)
  self.weaponSeq = self.weaponSeq + 1
  local weapon = type(intent) == "table" and tostring(intent.weapon or "weapon") or "weapon"
  weapon = weapon:gsub("[^%w_%-]", "_")
  return string.format("duel:%s:%s:%d", accountKey, weapon, self.weaponSeq)
end

function RunnerMethods:_submit_weapon_payload(accountKey, payload, nowSeconds)
  local session = self.runtime and session_registry.get_session(self.runtime.registry, accountKey) or nil
  if not session then
    return { action = "reject", reason = "bot_not_active" }
  end
  local sender = {
    accountKey = session.accountKey,
    displayName = session.displayName,
    actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
    connectionId = session.connectionId,
  }
  local now = nowSeconds ~= nil and nowSeconds or self:_now()
  local result = self.runtime:submit_weapon_intent(sender, payload, now)
  local logEntry = local_bot.record_host_weapon_result(self.state, accountKey, payload, result, now)
  if logEntry then
    print(local_bot.format_event_log(logEntry))
  end
  return result
end

function RunnerMethods:submit_weapon(botId, weaponOrIntent, options)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  if accountKey and self.runtime then
    self:_sync_bot_phase_from_runtime(accountKey, self:_now())
  end
  local botView = accountKey and local_bot.get_bot(self.state, accountKey) or nil
  if not botView or botView.phase ~= local_bot.PHASES.SAILING then
    return { ok = false, reason = "bot_not_active" }
  end
  local opts = parse_weapon_options(options)
  local payload
  if type(opts.payload) == "table" then
    payload = combat.copy(opts.payload)
  else
    local intent = normalize_weapon_intent(weaponOrIntent)
    if not intent then
      return { ok = false, reason = "invalid_payload" }
    end
    local session = session_registry.get_session(self.runtime.registry, accountKey)
    if not session or not session.voyageId then
      return { ok = false, reason = "bot_not_active" }
    end
    local operationId = opts.operationId or self:_next_weapon_operation_id(accountKey, intent)
    local buildReason
    payload, buildReason = combat.build_weapon_intent(
      session.entryId,
      session.voyageId,
      tostring(operationId),
      intent,
      session.connectionEpoch
    )
    if not payload then
      return { ok = false, reason = buildReason or "invalid_payload", operationId = operationId }
    end
  end

  local result = self:_submit_weapon_payload(accountKey, payload, opts.now)
  local receipt = type(result) == "table" and result.message or nil
  local summary = {
    ok = result.action == "receipt" or result.action == "replay",
    action = result.action,
    accepted = receipt and receipt.accepted == true or false,
    reason = receipt and receipt.reason or result.reason,
    operationId = payload.operationId,
    weapon = payload.weapon,
    payload = payload,
    message = receipt,
    result = result,
  }
  if self.weaponResultsByOperation[payload.operationId] == nil then
    self.weaponResultsByOperation[payload.operationId] = summary
  end
  return summary
end

function RunnerMethods:replay_weapon(botId, payload, nowSeconds)
  return self:submit_weapon(botId, nil, {
    payload = payload,
    now = nowSeconds,
  })
end

function RunnerMethods:submit_turn(botId, dirX, dirZ, throttle)
  if not self.enabled then
    return { accepted = false, reason = self.gateReason }
  end
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  if not accountKey then
    return { accepted = false, reason = "bot_not_found" }
  end
  local now = self:_now()
  self:_sync_bot_phase_from_runtime(accountKey, now)
  return local_bot.submit_turn(self.state, self:_rule_deps(), accountKey, dirX, dirZ, throttle, now)
end

function RunnerMethods:submit_stop(botId)
  if not self.enabled then
    return { accepted = false, reason = self.gateReason }
  end
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  if not accountKey then
    return { accepted = false, reason = "bot_not_found" }
  end
  local now = self:_now()
  self:_sync_bot_phase_from_runtime(accountKey, now)
  return local_bot.submit_stop(self.state, self:_rule_deps(), accountKey, now)
end

function RunnerMethods:destroy_bot(botId, onComplete)
  if not self.enabled then
    local denied = { ok = false, reason = self.gateReason }
    safe_call(onComplete, denied)
    return denied
  end
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  local botView = accountKey and local_bot.get_bot(self.state, accountKey) or nil
  if not botView then
    local missing = { ok = false, reason = "bot_not_found" }
    safe_call(onComplete, missing)
    return missing
  end
  if botView.phase == local_bot.PHASES.DESTROYING then
    local pending = { ok = true, pendingRelease = true, accountKey = accountKey }
    if self.profileBridge and type(self.profileBridge.on_leave_save_settled) == "function" then
      self.profileBridge:on_leave_save_settled(accountKey, botView.entryId, function()
        safe_call(onComplete, {
          ok = true,
          accountKey = accountKey,
          residual = local_bot.inspect_residual(self.state, self:_rule_deps(), accountKey),
        })
      end)
    else
      safe_call(onComplete, pending)
    end
    return pending
  end

  local now = self:_now()
  local beganDestroy = local_bot.begin_host_destroy(self.state, accountKey, now)
  if not beganDestroy.ok then
    safe_call(onComplete, beganDestroy)
    return beganDestroy
  end

  self.lastControlSentByAccount[accountKey] = nil
  local cleanup = self.runtime:remove_bot(accountKey)
  local targetEntryId = cleanup.entryId or beganDestroy.entryId
  local clearedMessages = beganDestroy.clearedMessages

  local function finalize_destroy()
    local done = local_bot.complete_host_destroy(self.state, self:_rule_deps(), accountKey, cleanup, self:_now())
    done.cleanup = cleanup
    done.clearedMessages = clearedMessages + (done.clearedMessages or 0)
    if done.logEntry then
      print(local_bot.format_event_log(done.logEntry))
    end
    self:log_roster()
    safe_call(onComplete, done)
    return done
  end

  -- 等异步离场释放租约完成后再执行残留核对，避免与 in-flight 释放产生竞态误报。
  if self.profileBridge
    and type(self.profileBridge.on_leave_save_settled) == "function"
    and targetEntryId ~= nil then
    local settledSync = false
    local syncResult = nil
    self.profileBridge:on_leave_save_settled(accountKey, targetEntryId, function()
      settledSync = true
      syncResult = finalize_destroy()
    end)
    if settledSync then
      return syncResult
    end
    return {
      ok = true,
      pendingRelease = true,
      accountKey = accountKey,
      cleanup = cleanup,
      clearedMessages = clearedMessages,
    }
  end

  return finalize_destroy()
end

function RunnerMethods:reenter_bot(botId, options)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local targetId = botId or self.drillBotId
  local accountKey = resolve_bot_account_key(self.state, targetId)
  local currentBot = accountKey and local_bot.get_bot(self.state, accountKey) or nil
  if currentBot and currentBot.phase == local_bot.PHASES.DESTROYING then
    return { ok = false, reason = "destroy_in_progress" }
  end
  local deps = self:_rule_deps()
  local residual = accountKey and local_bot.inspect_residual(self.state, deps, accountKey) or nil
  if residual and not residual.isClean then
    local spawnedResult = nil
    local destroyed = self:destroy_bot(targetId, function(done)
      if done and done.ok then
        spawnedResult = self:spawn_bot(targetId, options)
      end
    end)
    if destroyed.pendingRelease then
      return { ok = true, pendingReentry = true, accountKey = accountKey }
    end
    return spawnedResult or { ok = false, reason = "destroy_failed", destroyResult = destroyed }
  end
  return self:spawn_bot(targetId, options)
end

function RunnerMethods:step(deltaTimeSim)
  if not self.enabled then
    return
  end
  local dt = tonumber(deltaTimeSim) or 0
  if dt > 0 then
    self.simClockSeconds = self.simClockSeconds + dt
  end
  local now = self:_now()
  if self.autoDrill then
    local accountKey = resolve_bot_account_key(self.state, self.drillBotId)
    local bot = accountKey and self:_sync_bot_phase_from_runtime(accountKey, now) or nil
    local botView = accountKey and local_bot.get_bot(self.state, accountKey) or nil
    local plan = local_bot.plan_drill_action(botView, now)

    if plan.action == "enter_and_spawn" then
      self:spawn_bot(self.drillBotId)
    elseif plan.action == "reenter" then
      self:reenter_bot(self.drillBotId)
    elseif plan.action == "destroy_and_cleanup" then
      self:destroy_bot(self.drillBotId)
    elseif plan.action == "turn" or plan.action == "stop" then
      if bot then
        local lastSent = self.lastControlSentByAccount[accountKey] or -1
        if (now - lastSent) >= CONTROL_SEND_INTERVAL_SECONDS then
          self.lastControlSentByAccount[accountKey] = now
          if plan.action == "turn" then
            self:submit_turn(self.drillBotId, plan.dirX, plan.dirZ, plan.throttle)
          else
            self:submit_stop(self.drillBotId)
          end
        end
      end
    end
  end

  if self.duel then
    local accountKey = self.duel.accountKey
    local botView = local_bot.get_bot(self.state, accountKey)
    if botView and botView.phase ~= local_bot.PHASES.SAILING then
      self:_sync_bot_phase_from_runtime(accountKey, now)
    end
    local ok, err = pcall(function()
      self:_step_duel(self:_now())
    end)
    if not ok then
      self.duel.error = tostring(err)
      duel_bot.cancel(self.duel.state, "script_error", self:_now())
    end
  end
end

function RunnerMethods:stop()
  if not self.enabled then
    return
  end
  self:cancel_script()
  local bots = local_bot.list_bots(self.state)
  for index = 1, #bots do
    self:destroy_bot(bots[index].accountKey)
  end
  if self.platformProviderOverridden
    and self.commodityBridge
    and type(self.commodityBridge.set_bot_platform_provider) == "function" then
    self.commodityBridge:set_bot_platform_provider(self.previousPlatformProvider)
    self.platformProviderOverridden = false
  end
end

return bot_runner
