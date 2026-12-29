-- 服务端 Studio 本地机器人薄装配层：读取 RunService:IsStudio() 与显式测试开关，
-- 仅在双条件满足时经真实 runtime/ship_body/datastore_bridge/route_tracker/commodity_bridge 接入机器人。
local constants = require("common.core.constants")
local combat = require("common.protocol.combat_protocol")
local scene_config = require("common.domain.scene_config")
local host_utils = require("server.host.host_utils")
local autonomous_bot = require("server.rules.autonomous_bot")
local duel_bot = require("server.rules.duel_bot")
local local_bot = require("server.rules.local_bot")
local session_registry = require("server.rules.session_registry")

local bot_runner = {}
local RunnerMethods = {}
RunnerMethods.__index = RunnerMethods

local DEFAULT_DRILL_BOT_ID = "drill_1"
local DEFAULT_AUTONOMOUS_BOT_ID = "auto_1"
local AUTONOMOUS_DISPLAY_NAME = "M1自主机器人"
local CONTROL_SEND_INTERVAL_SECONDS = 0.2
local AUTONOMOUS_CONTROL_REFRESH_SECONDS = 0.3
local AUTONOMOUS_FIRE_RETRY_SECONDS = 0.25
local AUTO_AUTONOMOUS_RETRY_SECONDS = 1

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

local function log_token(value)
  if value == nil then
    return "none"
  end
  return (tostring(value):gsub("%s+", "_"))
end

local function log_number(value, pattern)
  if type(value) ~= "number" or value ~= value
    or value == math.huge or value == -math.huge then
    return "none"
  end
  return string.format(pattern or "%.3f", value)
end

function bot_runner.new(deps, config)
  assert(type(deps) == "table", "deps table required")
  local cfg = type(config) == "table" and config or {}
  local context = deps.bootContext or cfg.bootContext or deps.runtime and deps.runtime.bootContext or nil
  local world = cfg.world or (context and context.world) or nil
  local playersService = cfg.playersService or (context and context:get_service("Players")) or nil
  local isStudio
  if cfg.isStudio ~= nil then
    isStudio = cfg.isStudio == true
  else
    isStudio = context ~= nil and context.isStudio == true
  end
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
    logRosterOnChange = cfg.logRosterOnChange ~= false,
    gateReason = state.gateReason,
    autoDrill = cfg.autoDrill == true,
    autoAutonomous = cfg.autoAutonomous == true and cfg.autoDrill ~= true,
    autoAutonomousRetryAt = 0,
    drillBotId = cfg.drillBotId or DEFAULT_DRILL_BOT_ID,
    autonomousBotId = cfg.autonomousBotId or DEFAULT_AUTONOMOUS_BOT_ID,
    autonomousDisplayName = cfg.autonomousDisplayName or AUTONOMOUS_DISPLAY_NAME,
    simClockSeconds = 0,
    lastControlSentByAccount = {},
    weaponSeq = 0,
    weaponResultsByOperation = {},
    duel = nil,
    autonomous = nil,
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
  if self.logRosterOnChange then self:log_roster() end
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
  self.autoAutonomous = false
  self:stop_autonomous("cancelled")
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

function RunnerMethods:_log_autonomous(event, record, extra)
  local plan = record.lastPlan or {}
  local target = log_token(plan.targetKind) .. ":" .. log_token(plan.targetId)
  print(string.format(
    "[se-cannon100] bot_autonomous event=%s session=%s run=%s acct=%s phase=%s target=%s x=%s z=%s hp=%s voyage=%s reason=%s%s",
    tostring(event),
    log_token(self.state.playSessionId),
    log_token(self.state.runId),
    log_token(record.accountKey),
    log_token(record.state.phase),
    target,
    log_number(record.lastX),
    log_number(record.lastZ),
    log_number(record.lastHp, "%.0f"),
    log_token(record.lastVoyage),
    log_token(plan.reason),
    type(extra) == "string" and (" " .. extra) or ""
  ))
end

function RunnerMethods:_observe_autonomous(record, plan, session, pose, nowSeconds)
  local combatState = session and session.combat or nil
  local hp = combatState and combatState.hp or nil
  record.lastPlan = plan
  record.lastX = pose and pose.position and pose.position.x or record.lastX
  record.lastZ = pose and pose.position and pose.position.z or record.lastZ

  if type(hp) == "number" and type(record.lastHp) == "number" and hp < record.lastHp - 1e-6 then
    record.hitsTaken = record.hitsTaken + 1
    self:_log_autonomous("damaged", record, string.format(
      "hpFrom=%s hpTo=%s",
      log_number(record.lastHp, "%.0f"),
      log_number(hp, "%.0f")
    ))
  end
  record.lastHp = type(hp) == "number" and hp or record.lastHp

  local voyageId = session and session.voyageId or nil
  local death = combatState and combatState.death or nil
  if death and record.lastDeathId ~= death.id then
    record.lastDeathId = death.id
    record.sinks = record.sinks + 1
    record.deathVoyage = voyageId
    self:_log_autonomous("sunk", record, string.format(
      "death=%s reviveAt=%s",
      log_token(death.id),
      log_number(death.reviveAt)
    ))
  end
  if voyageId and record.lastVoyage and voyageId ~= record.lastVoyage
    and record.deathVoyage == record.lastVoyage then
    record.respawns = record.respawns + 1
    record.deathVoyage = nil
    self:_log_autonomous("respawned", record, string.format(
      "from=%s to=%s at=%s",
      log_token(record.lastVoyage),
      log_token(voyageId),
      log_number(nowSeconds)
    ))
  elseif voyageId and record.lastVoyage == nil then
    self:_log_autonomous("entered", record)
  end
  if voyageId then
    record.lastVoyage = voyageId
  end

  local targetKey = log_token(plan.targetKind) .. ":" .. log_token(plan.targetId)
  if plan.phase ~= record.lastPhaseKey or targetKey ~= record.lastTargetKey then
    record.lastPhaseKey = plan.phase
    record.lastTargetKey = targetKey
    record.decisions = record.decisions + 1
    self:_log_autonomous("decision", record, string.format(
      "action=%s remaining=%s shot=%s",
      log_token(plan.action),
      log_number(plan.remaining),
      log_token(plan.shotIndex and (tostring(plan.shotIndex) .. "_" .. tostring(plan.shotSide)) or nil)
    ))
  end
end

function RunnerMethods:start_autonomous(botId, options)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local targetId = botId or self.drillBotId
  local accountKey = resolve_bot_account_key(self.state, targetId)
  local botView = accountKey and local_bot.get_bot(self.state, accountKey) or nil
  if not botView then
    return { ok = false, reason = "bot_not_found" }
  end
  if self.autonomous and not self.autonomous.stopped then
    if self.autonomous.accountKey == accountKey then
      return { ok = true, deduplicated = true, phase = self.autonomous.state.phase }
    end
    return { ok = false, reason = "autonomous_already_running" }
  end
  local state = autonomous_bot.new(options)
  local record = {
    accountKey = accountKey,
    botId = targetId,
    state = state,
    scene = self.runtime.registry.scene or scene_config.get_scene(),
    stopped = false,
    error = nil,
    lastPlan = nil,
    firstChoice = nil,
    firstSkill = nil,
    lastFire = nil,
    lastRejectReason = nil,
    retryAfter = 0,
    lastControl = nil,
    lastPhaseKey = nil,
    lastTargetKey = nil,
    lastHp = nil,
    lastVoyage = nil,
    lastX = nil,
    lastZ = nil,
    lastDeathId = nil,
    deathVoyage = nil,
    decisions = 0,
    turns = 0,
    stops = 0,
    fires = 0,
    acceptedFires = 0,
    hitsTaken = 0,
    sinks = 0,
    respawns = 0,
  }
  self.autonomous = record
  self:_log_autonomous("start", record, "bot=" .. log_token(targetId))
  return {
    ok = true,
    accountKey = accountKey,
    botId = targetId,
    phase = state.phase,
    options = state.options,
  }
end

function RunnerMethods:stop_autonomous(reason)
  local record = self.autonomous
  if not record then
    return { ok = true, stopped = false, phase = "none" }
  end
  if record.stopped then
    return { ok = true, stopped = true, phase = record.state.phase }
  end
  self.autoAutonomous = false
  local session = self.runtime and session_registry.get_session(self.runtime.registry, record.accountKey)
  local pose = self.shipBody and self.shipBody:get_ship_pose(record.accountKey)
  if session and pose then
    self:_stop_autonomous_control(record, session, pose, self:_now())
  end
  record.stopped = true
  autonomous_bot.cancel(record.state, reason or "stopped")
  self:_log_autonomous("stopped", record)
  return { ok = true, stopped = true, phase = record.state.phase }
end

function RunnerMethods:set_autonomous_options(botId, options)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local record = self.autonomous
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  if not record or record.stopped or accountKey ~= record.accountKey then
    return { ok = false, reason = "autonomous_not_running" }
  end
  local resolved = autonomous_bot.set_options(record.state, options)
  record.lastRejectReason = nil
  return {
    ok = true,
    accountKey = accountKey,
    options = {
      engageRadius = resolved.engageRadius,
      disengageRadius = resolved.disengageRadius,
      fireRange = resolved.fireRange,
    },
  }
end

function RunnerMethods:get_autonomous_status(botId)
  local record = self.autonomous
  if not record then
    return { ok = false, reason = "autonomous_not_running" }
  end
  if botId ~= nil then
    local accountKey = resolve_bot_account_key(self.state, botId)
    if accountKey ~= record.accountKey then
      return { ok = false, reason = "autonomous_not_running" }
    end
  end
  return {
    ok = true,
    accountKey = record.accountKey,
    botId = record.botId,
    stopped = record.stopped,
    phase = record.state.phase,
    state = record.state,
    lastPlan = record.lastPlan,
    error = record.error,
    firstChoice = record.firstChoice,
    firstSkill = record.firstSkill,
    lastFire = record.lastFire,
    lastRejectReason = record.lastRejectReason,
    hitsTaken = record.hitsTaken,
    sinks = record.sinks,
    respawns = record.respawns,
    fires = record.fires,
    acceptedFires = record.acceptedFires,
    turns = record.turns,
    stops = record.stops,
    decisions = record.decisions,
  }
end

-- 独立脚本的正式首选入口：只构造 choose_skill 动作并交给 runtime:submit_weapon_intent。
-- runtime 在机器人首次出船时已自动提交同一操作；本方法可等待其落账，也可在缺失时补交。
function RunnerMethods:choose_first_skill(botId, nowSeconds)
  if not self.enabled then
    return { ok = false, reason = self.gateReason }
  end
  local accountKey = resolve_bot_account_key(self.state, botId or self.drillBotId)
  if not accountKey then
    return { ok = false, reason = "bot_not_found" }
  end
  local now = type(nowSeconds) == "number" and nowSeconds or self:_now()
  self:_sync_bot_phase_from_runtime(accountKey, now)
  local botView = local_bot.get_bot(self.state, accountKey)
  if not botView or botView.phase ~= local_bot.PHASES.SAILING then
    return { ok = false, reason = "bot_not_active", skillId = 10 }
  end
  local session = session_registry.get_session(self.runtime.registry, accountKey)
  if not session or not session.combat then
    return { ok = false, reason = "bot_not_active", skillId = 10 }
  end
  local growth = session.combat.growth
  local skills = growth and growth.skills or {}
  if not combat.needs_first_choice(session.combat) then
    return {
      ok = true,
      alreadyChosen = true,
      accepted = true,
      skillId = skills[1],
      choiceNumber = 1,
    }
  end
  local payload, buildReason = session_registry.build_bot_first_choice(session)
  if not payload then
    return { ok = false, reason = buildReason or "invalid_payload", skillId = 10 }
  end
  local known = session_registry.check_weapon_intent(self.runtime.registry, session, payload)
  local waiting = known and (known.action == "pending" or (known.retryAtSeconds and now < known.retryAtSeconds))
  local result = waiting and known or self:_submit_weapon_payload(accountKey, payload, now)
  local receipt = type(result) == "table" and result.message or nil
  return {
    ok = result.action == "receipt" or result.action == "replay" or result.action == "pending",
    pending = result.action == "pending",
    action = result.action,
    accepted = receipt ~= nil and receipt.accepted == true,
    reason = receipt and receipt.reason or result.reason,
    retryAtSeconds = result.retryAtSeconds,
    operationId = payload.operationId,
    skillId = payload.skillId,
    choiceNumber = payload.choiceNumber,
    payload = payload,
    result = result,
  }
end

function RunnerMethods:_send_autonomous_turn(record, session, plan, nowSeconds)
  local last = record.lastControl
  local changed = not last
    or last.kind ~= "turn"
    or last.voyageId ~= session.voyageId
    or math.abs(last.dirX - plan.dirX) > 0.001
    or math.abs(last.dirZ - plan.dirZ) > 0.001
    or math.abs(last.throttle - plan.throttle) > 0.02
  local stale = not last or (nowSeconds - last.at) >= AUTONOMOUS_CONTROL_REFRESH_SECONDS
  if not changed and not stale then
    plan.controlSent = false
    return true
  end
  local res = self:submit_turn(record.botId, plan.dirX, plan.dirZ, plan.throttle)
  if res.accepted then
    record.turns = record.turns + 1
    record.lastControl = {
      kind = "turn",
      voyageId = session.voyageId,
      at = nowSeconds,
      dirX = plan.dirX,
      dirZ = plan.dirZ,
      throttle = plan.throttle,
    }
    record.error = nil
    plan.controlSent = true
    return true
  end
  record.error = res.reason or "control_rejected"
  plan.controlSent = false
  plan.controlReason = res.reason
  return false
end

function RunnerMethods:_stop_autonomous_control(record, session, pose, nowSeconds)
  local last = record.lastControl
  if not pose or pose.isMoving ~= true then
    record.lastControl = {
      kind = "stop",
      voyageId = session.voyageId,
      at = nowSeconds,
    }
    return true, false
  end
  if last and last.kind == "stop" and last.voyageId == session.voyageId then
    return true, false
  end
  local res = self:submit_stop(record.botId)
  if res.accepted then
    record.stops = record.stops + 1
    record.lastControl = {
      kind = "stop",
      voyageId = session.voyageId,
      at = nowSeconds,
    }
    record.error = nil
    return true, true
  end
  record.error = res.reason or "stop_rejected"
  return false, false
end

function RunnerMethods:_execute_autonomous(record, session, pose, plan, nowSeconds)
  if plan.action == "turn" then
    self:_send_autonomous_turn(record, session, plan, nowSeconds)
    return
  end
  if plan.action == "stop" or plan.action == "wait" then
    self:_stop_autonomous_control(record, session, pose, nowSeconds)
    return
  end
  if plan.action ~= "fire" then
    return
  end
  local stopped, stopSent = self:_stop_autonomous_control(record, session, pose, nowSeconds)
  if not stopped then
    plan.fireAccepted = false
    plan.fireReason = "stop_rejected"
    return
  end
  -- 停船指令在本帧仿真步之后到达；等下一帧位姿回写与战斗会话同步后再取弹道。
  if stopSent then
    plan.fireAccepted = false
    plan.fireReason = "stopping"
    return
  end
  if nowSeconds < record.retryAfter then
    plan.fireAccepted = false
    plan.fireReason = "retry_wait"
    return
  end
  local operationId = self:_next_weapon_operation_id(record.accountKey, plan.intent, "auto")
  local summary = self:submit_weapon(record.botId, plan.intent, {
    operationId = operationId,
    now = nowSeconds,
  })
  record.fires = record.fires + 1
  record.lastFire = summary
  plan.fireAccepted = summary.accepted == true
  plan.fireReason = summary.reason
  plan.operationId = operationId
  if summary.accepted then
    record.acceptedFires = record.acceptedFires + 1
    record.retryAfter = 0
    record.lastRejectReason = nil
    record.error = nil
    self:_log_autonomous("fire", record, string.format(
      "op=%s weapon=%s",
      log_token(operationId),
      log_token(summary.weapon)
    ))
    return
  end
  record.lastRejectReason = summary.reason or "fire_failed"
  local retryAt = nowSeconds + AUTONOMOUS_FIRE_RETRY_SECONDS
  local receipt = summary.message
  if receipt and type(receipt.cooldownUntil) == "number" then
    retryAt = math.max(retryAt, receipt.cooldownUntil)
  end
  record.retryAfter = retryAt
  self:_log_autonomous("fire_rejected", record, string.format(
    "op=%s reason=%s",
    log_token(operationId),
    log_token(record.lastRejectReason)
  ))
end

function RunnerMethods:_step_autonomous(nowSeconds)
  local record = self.autonomous
  if not record or record.stopped then
    return
  end
  local now = type(nowSeconds) == "number" and nowSeconds or self:_now()
  local accountKey = record.accountKey
  if self.runtime then
    self:_sync_bot_phase_from_runtime(accountKey, now)
  end
  local botView = local_bot.get_bot(self.state, accountKey)
  local session = self.runtime
    and session_registry.get_session(self.runtime.registry, accountKey) or nil
  local rawPose = self.shipBody and self.shipBody:get_ship_pose(accountKey) or nil
  local pose = rawPose
  local sunk = session and session.combat and combat.is_sunk(session.combat)
  if not pose and session and session.shipPosition then
    pose = {
      position = session.shipPosition,
      headingDeg = session.shipHeadingDeg or 0,
      isMoving = false,
    }
  end
  if not session or not botView or botView.phase ~= local_bot.PHASES.SAILING then
    local plan = {
      phase = "waiting",
      action = "wait",
      reason = botView and ("bot_" .. tostring(botView.phase)) or "bot_not_active",
      voyageId = session and session.voyageId or nil,
      now = now,
    }
    self:_observe_autonomous(record, plan, session, pose, now)
    return
  end
  if not rawPose and not sunk then
    record.error = "bot_pose_missing"
    local plan = {
      phase = "waiting",
      action = "wait",
      reason = "bot_pose_missing",
      voyageId = session.voyageId,
      now = now,
    }
    self:_observe_autonomous(record, plan, session, pose, now)
    return
  end

  local enemies = {}
  for otherAccount, otherSession in pairs(self.runtime.registry.sessionsByAccount) do
    if otherAccount ~= accountKey and otherSession.voyageId
      and otherSession.state == constants.SESSION_STATE.ACTIVE
      and otherSession.combat and not combat.is_sunk(otherSession.combat) then
      local otherPose = self.shipBody and self.shipBody:get_ship_pose(otherAccount) or nil
      local position = otherPose and otherPose.position or otherSession.shipPosition
      if position then
        enemies[#enemies + 1] = {
          accountKey = otherAccount,
          voyageId = otherSession.voyageId,
          position = { x = position.x, y = position.y, z = position.z },
          headingDeg = otherPose and otherPose.headingDeg or otherSession.shipHeadingDeg or 0,
          hp = otherSession.combat.hp,
          shieldUntil = otherSession.combat.shieldUntil,
          isMoving = otherPose and otherPose.isMoving == true or false,
          moveDirX = otherPose and otherPose.moveDirX or nil,
          moveDirZ = otherPose and otherPose.moveDirZ or nil,
          throttle = otherPose and otherPose.throttle or nil,
          baseSpeed = otherPose and otherPose.baseSpeed or nil,
        }
      end
    end
  end
  local snapshot = {
    scene = record.scene,
    pose = pose,
    combat = session.combat,
    voyageId = session.voyageId,
    objects = self.runtime.areaState and self.runtime.areaState.objects or {},
    enemies = enemies,
    now = now,
  }
  local plan = autonomous_bot.step(record.state, snapshot, now)
  local growth = session.combat.growth
  local skills = growth and growth.skills or {}
  if skills[1] ~= nil then
    record.firstSkill = skills[1]
    if not record.firstChoice or record.firstChoice.pending then
      record.firstChoice = {
        ok = true,
        alreadyChosen = true,
        accepted = true,
        skillId = skills[1],
        choiceNumber = 1,
      }
    end
  end
  if plan.phase == autonomous_bot.PHASES.AWAITING_SKILL then
    local first = self:choose_first_skill(record.botId, now)
    record.firstChoice = first
    if first.skillId then
      record.firstSkill = first.skillId
    end
  end
  self:_observe_autonomous(record, plan, session, pose, now)
  self:_execute_autonomous(record, session, pose, plan, now)
end

-- 主入口的自动模式只负责走正常入场与读档，再把已存在的机器人交给自主状态机。
-- 外部主动 destroy/stop 后不会重新拉起；读档失败留下 IDLE 时按固定间隔重试。
function RunnerMethods:_ensure_auto_autonomous(nowSeconds)
  if not self.autoAutonomous then
    return
  end
  if self.duel then
    return
  end
  local targetId = self.autonomousBotId
  local accountKey = resolve_bot_account_key(self.state, targetId)
  local botView = accountKey and local_bot.get_bot(self.state, accountKey) or nil
  if self.autonomous and not self.autonomous.stopped then
    local activePhase = botView
      and (botView.phase == local_bot.PHASES.ENTERING or botView.phase == local_bot.PHASES.SAILING)
    if self.autonomous.accountKey == accountKey and activePhase then
      return
    end
    -- 入场失败会把机器人退回 IDLE；丢弃旧脚本记录，保留主入口自动模式继续重试。
    self.autonomous = nil
  end
  if botView and (botView.phase == local_bot.PHASES.DESTROYING
    or botView.phase == local_bot.PHASES.DESTROYED) then
    return
  end
  if not botView or botView.phase == local_bot.PHASES.IDLE then
    if nowSeconds < self.autoAutonomousRetryAt then
      return
    end
    self.autoAutonomousRetryAt = nowSeconds + AUTO_AUTONOMOUS_RETRY_SECONDS
    local spawned = self:spawn_bot(targetId, { displayName = self.autonomousDisplayName })
    if not spawned.ok then
      return
    end
    botView = accountKey and local_bot.get_bot(self.state, accountKey) or nil
  end
  if botView and (botView.phase == local_bot.PHASES.ENTERING
    or botView.phase == local_bot.PHASES.SAILING) then
    local started = self:start_autonomous(targetId)
    if not started.ok and started.reason ~= "autonomous_already_running" then
      print(string.format(
        "[se-cannon100] bot_autonomous event=start_rejected reason=%s",
        log_token(started.reason)
      ))
    end
  end
end

function RunnerMethods:_next_weapon_operation_id(accountKey, intent, prefix)
  self.weaponSeq = self.weaponSeq + 1
  local weapon = type(intent) == "table" and tostring(intent.weapon or "weapon") or "weapon"
  weapon = weapon:gsub("[^%w_%-]", "_")
  return string.format("%s:%s:%s:%d", prefix or "duel", accountKey, weapon, self.weaponSeq)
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
  if self.autonomous and self.autonomous.accountKey == accountKey then
    self:stop_autonomous("bot_destroyed")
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
    if self.autonomous and self.autonomous.accountKey == accountKey then
      self:_log_autonomous("cleaned", self.autonomous, string.format(
        "residualClean=%s",
        tostring(done.residual ~= nil and done.residual.isClean == true)
      ))
    end
    if self.logRosterOnChange then self:log_roster() end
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
  if self.autoAutonomous then
    self:_ensure_auto_autonomous(now)
  end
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
  if self.autonomous and not self.autonomous.stopped then
    local ok, err = pcall(function()
      self:_step_autonomous(self:_now())
    end)
    if not ok then
      local record = self.autonomous
      record.error = tostring(err)
      autonomous_bot.cancel(record.state, "script_error")
      record.stopped = true
      self.autoAutonomous = false
      self:_log_autonomous("script_error", record, "error=" .. log_token(err))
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
  self.autonomous = nil
  if self.platformProviderOverridden
    and self.commodityBridge
    and type(self.commodityBridge.set_bot_platform_provider) == "function" then
    self.commodityBridge:set_bot_platform_provider(self.previousPlatformProvider)
    self.platformProviderOverridden = false
  end
end

return bot_runner
