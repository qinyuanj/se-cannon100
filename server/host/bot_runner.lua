-- 服务端 Studio 本地机器人薄装配层：读取 RunService:IsStudio() 与显式测试开关，
-- 仅在双条件满足时经真实 runtime/ship_body/datastore_bridge/route_tracker/commodity_bridge 接入机器人。
local constants = require("common.m0.constants")
local host_utils = require("server.host.host_utils")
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
  }
  setmetatable(runner, RunnerMethods)

  if runner.enabled then
    if runner.commodityBridge and type(runner.commodityBridge.set_bot_platform_provider) == "function" then
      runner.commodityBridge:set_bot_platform_provider(
        local_bot.create_platform_provider(state, cfg.botPlatformMock)
      )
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
  if not self.enabled or not self.autoDrill then
    return
  end
  local dt = tonumber(deltaTimeSim) or 0
  if dt > 0 then
    self.simClockSeconds = self.simClockSeconds + dt
  end
  local now = self:_now()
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

function RunnerMethods:stop()
  if not self.enabled then
    return
  end
  local bots = local_bot.list_bots(self.state)
  for index = 1, #bots do
    self:destroy_bot(bots[index].accountKey)
  end
  if self.commodityBridge and type(self.commodityBridge.set_bot_platform_provider) == "function" then
    self.commodityBridge:set_bot_platform_provider(nil)
  end
end

return bot_runner
