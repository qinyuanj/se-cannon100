-- 服务端 Studio 本地机器人薄装配层：读取 RunService:IsStudio() 与显式测试开关，
-- 仅在双条件满足时经真实 runtime/ship_body/datastore_bridge/route_tracker/commodity_bridge 接入机器人。
local constants = require("common.m0.constants")
local local_bot = require("server.rules.local_bot")
local session_registry = require("server.rules.session_registry")

local bot_runner = {}
local RunnerMethods = {}
RunnerMethods.__index = RunnerMethods

local DEFAULT_DRILL_BOT_ID = "drill_1"
local CONTROL_SEND_INTERVAL_SECONDS = 0.2

local function read_server_now(world, fallbackSeconds)
  if world and world.GetServerTime then
    local ok, now = pcall(world.GetServerTime, world)
    if ok and type(now) == "number" and now > 0 then
      return now
    end
  end
  return fallbackSeconds or 0
end

local function read_engine_players(playersService)
  local list = {}
  if not playersService or type(playersService.GetPlayers) ~= "function" then
    return list
  end
  local ok, rawPlayers = pcall(playersService.GetPlayers, playersService)
  if not ok or type(rawPlayers) ~= "table" then
    return list
  end
  for _, player in pairs(rawPlayers) do
    if type(player) == "table" or type(player) == "userdata" then
      local userId = player.UserId
      if userId ~= nil then
        local name = (type(player.GetName) == "function") and player:GetName() or tostring(userId)
        list[#list + 1] = {
          accountKey = tostring(userId),
          displayName = tostring(name),
        }
      end
    end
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
  return read_server_now(self.world, self.simClockSeconds)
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
  local bot = self.state.botsByAccount[accountKey]
  if not bot or not self.runtime then
    return bot
  end
  local session = session_registry.get_session(self.runtime.registry, accountKey)
  if session and session.voyageId ~= nil and session.state == constants.SESSION_STATE.ACTIVE then
    if bot.phase ~= local_bot.PHASES.SAILING or bot.voyageId ~= session.voyageId then
      bot.phase = local_bot.PHASES.SAILING
      bot.entryId = session.entryId
      bot.voyageId = session.voyageId
      bot.spawnPointId = session.spawnPointId
      bot.slotIndex = session.slotIndex
      bot.inputSeq = 0
      bot.enteredAtSeconds = nowSeconds
      bot.cycleCount = bot.cycleCount + 1
      print(string.format(
        "[se-cannon100] bot_spawned session=%s run=%s acct=%s key=%s entry=%s voyage=%s berth=%s#%s cycle=%d",
        tostring(self.state.playSessionId),
        tostring(self.state.runId),
        tostring(bot.accountKey),
        tostring(bot.storageKey),
        tostring(bot.entryId),
        tostring(bot.voyageId),
        tostring(bot.spawnPointId),
        tostring(bot.slotIndex),
        bot.cycleCount
      ))
    end
  end
  return bot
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
  local identity = local_bot.build_bot_identity({
    botId = botId or self.drillBotId,
    displayName = opts.displayName,
    testAccountAlias = opts.testAccountAlias,
    botAccountPrefix = self.state.botAccountPrefix,
    aliasPrefix = self.state.aliasPrefix,
  })
  local accountKey = identity.accountKey
  local now = self:_now()

  local bot = self.state.botsByAccount[accountKey]
  if not bot then
    self.state.botOrderSeq = self.state.botOrderSeq + 1
    bot = {
      botId = identity.botId,
      accountKey = accountKey,
      storageKey = identity.storageKey,
      displayName = identity.displayName,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      testAccountAlias = identity.testAccountAlias,
      connectionId = identity.connectionId,
      createdOrder = self.state.botOrderSeq,
      phase = local_bot.PHASES.IDLE,
      cycleCount = 0,
      entryId = nil,
      voyageId = nil,
      spawnPointId = nil,
      slotIndex = nil,
      inputSeq = 0,
      pendingMessages = {},
      lastCleanedEntryId = nil,
      lastCleanedVoyageId = nil,
      lastCleanedSpawnPointId = nil,
      lastCleanedSlotIndex = nil,
      enteredAtSeconds = now,
      destroyedAtSeconds = nil,
    }
    self.state.botsByAccount[accountKey] = bot
  end

  local reg = self.runtime:register_bot({
    accountKey = accountKey,
    displayName = identity.displayName,
    connectionId = identity.connectionId,
    requiresRecovery = true,
  })
  if reg.action == "capacity_full" or not reg.session then
    return { ok = false, reason = reg.reason or "register_failed", identity = identity }
  end
  if reg.action == "deduplicated" and reg.session.voyageId ~= nil then
    self:_sync_bot_phase_from_runtime(accountKey, now)
    return {
      ok = true,
      deduplicated = true,
      identity = identity,
      session = reg.session,
    }
  end

  bot.phase = local_bot.PHASES.ENTERING
  bot.entryId = reg.session.entryId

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

function RunnerMethods:destroy_bot(botId)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  local bot = accountKey and self.state.botsByAccount[accountKey] or nil
  if not bot then
    return { ok = false, reason = "bot_not_found" }
  end
  local now = self:_now()
  local clearedMessages = #bot.pendingMessages
  bot.pendingMessages = {}

  local cleanup = self.runtime:remove_bot(accountKey)
  bot.phase = local_bot.PHASES.DESTROYED
  bot.lastCleanedEntryId = cleanup.entryId or bot.entryId
  bot.lastCleanedVoyageId = cleanup.voyageId or bot.voyageId
  bot.lastCleanedSpawnPointId = cleanup.spawnPointId or bot.spawnPointId
  bot.lastCleanedSlotIndex = cleanup.slotIndex or bot.slotIndex
  bot.entryId = nil
  bot.voyageId = nil
  bot.spawnPointId = nil
  bot.slotIndex = nil
  bot.destroyedAtSeconds = now
  self.lastControlSentByAccount[accountKey] = nil

  local residual = local_bot.inspect_residual(self.state, self:_rule_deps(), accountKey)
  print(string.format(
    "[se-cannon100] bot_destroyed session=%s run=%s acct=%s key=%s entry=%s voyage=%s berth=%s#%s clearedMsgs=%d clean=%s",
    tostring(self.state.playSessionId),
    tostring(self.state.runId),
    tostring(accountKey),
    tostring(bot.storageKey),
    tostring(bot.lastCleanedEntryId),
    tostring(bot.lastCleanedVoyageId),
    tostring(bot.lastCleanedSpawnPointId),
    tostring(bot.lastCleanedSlotIndex),
    clearedMessages,
    tostring(residual.isClean)
  ))
  self:log_roster()
  return {
    ok = true,
    cleanup = cleanup,
    clearedMessages = clearedMessages,
    residual = residual,
  }
end

function RunnerMethods:reenter_bot(botId, options)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local targetId = botId or self.drillBotId
  local accountKey = resolve_bot_account_key(self.state, targetId)
  local deps = self:_rule_deps()
  local residual = accountKey and local_bot.inspect_residual(self.state, deps, accountKey) or nil
  if residual and not residual.isClean then
    self:destroy_bot(targetId)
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
