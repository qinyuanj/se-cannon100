-- Studio 服务端自主机器人实机探针（任务 #38）：
--   server --file tools/e2e/m1_autonomous_probe.lua   经真实注册/异步读档/出船流程入场，并立即启动自主决策
--   main.autonomousProbe.read()                      读取单行 M1_AUTO 状态与累计事件
--   main.autonomousProbe.passive()                   仅把交战半径调为 0，便于玩家安全击沉观察普通复活
--   main.autonomousProbe.engage(radius)              恢复或调整交战半径
--   main.autonomousProbe.stop()                      走正常离场/异步租约释放/残留核对，恢复 onSimulationStep
--
-- 约定：
--   1. 只创建自己的 bot_auto_1；不传 commodityBridge，不改宿主平台 provider。
--   2. 首项技能 10 由 runtime 在机器人首次出船时自动走 choose_skill；runner:choose_first_skill 可等待或补交。
--   3. 探针只读真实位姿并提交正式操控/武器意图，不改血、瞬移、发奖或写账。
--   4. 包装 onSimulationStep 时先执行主线原有步进，再推进自主 runner，与 server/main.lua 的接入顺序一致。
--   5. 隔离档已由主入口自动模式拉起 auto_1 时直接接管该 runner；未拉起时探针自建 runner 并包装步进。
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsServer(), "仅限 Studio 服务端显式注入")

local main = require("server.main")
local existing = main.autonomousProbe
if existing then
  if type(existing.isStopped) == "function" and type(existing.isCleaned) == "function"
    and existing.isStopped() and existing.isCleaned() then
    main.autonomousProbe = nil
  elseif type(existing.read) == "function" then
    return existing.read()
  end
end

local constants = require("common.core.constants")
local combat = require("common.protocol.combat_protocol")
local harbor_geometry = require("common.domain.harbor_geometry")
local scene_config = require("common.domain.scene_config")
local bot_runner = require("server.host.bot_runner")
local local_bot = require("server.rules.local_bot")

local runtime = assert(main.runtime, "缺少 server.main.runtime")
local shipBody = assert(main.shipBody, "缺少 server.main.shipBody")
local profileBridge = assert(main.profileBridge, "缺少 server.main.profileBridge")
local routeTracker = assert(main.routeTracker, "缺少 server.main.routeTracker")
local scene = scene_config.get_scene()
local BOT_ID = "auto_1"
local BOT_ACCOUNT_KEY = local_bot.BOT_ACCOUNT_PREFIX .. BOT_ID
local BOT_DISPLAY_NAME = "M1自主机器人"

local function token(value)
  if value == nil then
    return "none"
  end
  return (tostring(value):gsub("%s+", "_"))
end

local function bool(value)
  return value == true and "true" or "false"
end

local function num(value, pattern)
  if type(value) ~= "number" or value ~= value or value == math.huge or value == -math.huge then
    return "none"
  end
  return string.format(pattern or "%.3f", value)
end

local function banner_value(key)
  local banner = runtime.banner
  return banner and banner[key] or nil
end

local function error_line(reason)
  return table.concat({
    "M1_AUTO",
    "side=server",
    "run=" .. token(banner_value("runId")),
    "session=" .. token(banner_value("playSessionId")),
    "build=" .. token(banner_value("buildTag")),
    "probe=error",
    "phase=error",
    "ok=false",
    "stopped=false",
    "cleaned=false",
    "pending=false",
    "error=" .. token(reason),
  }, " ")
end

-- 只复用现有薄装配与异步读档；不传 commodityBridge，避免覆盖宿主 bot 平台 provider。
local attached = type(main.botRunner) == "table"
  and main.botRunner.enabled == true
  and main.botRunner.autoAutonomous == true
  and main.botRunner.autonomousBotId == BOT_ID
local runner
if attached then
  -- 隔离档默认由主入口自动模式拉起同一个 auto_1；探针直接接管该 runner，避免重复注册。
  runner = main.botRunner
else
  runner = bot_runner.new({
    runtime = runtime,
    shipBody = shipBody,
    profileBridge = profileBridge,
    routeTracker = routeTracker,
  }, {
    testEnabled = true,
  })
  if runtime.registry.sessionsByAccount[BOT_ACCOUNT_KEY] ~= nil then
    return error_line("bot_account_in_use")
  end
  if not runner.enabled then
    return error_line(runner.gateReason or "bot_disabled")
  end
  local spawned = runner:spawn_bot(BOT_ID, { displayName = BOT_DISPLAY_NAME })
  if not spawned.ok then
    return error_line(spawned.reason or "spawn_failed")
  end
  local started = runner:start_autonomous(BOT_ID)
  if not started.ok then
    local cancelled = runner:destroy_bot(BOT_ID)
    return error_line(started.reason or cancelled.reason or "autonomous_start_failed")
  end
end

local state = {
  error = nil,
  stopped = false,
  cleaned = false,
  pendingRelease = false,
  stopResult = nil,
}

local function count_sea_objects()
  local chests, bottles, enemies = 0, 0, 0
  local objects = runtime.areaState and runtime.areaState.objects or {}
  for _, object in pairs(objects) do
    if type(object) == "table" and object.kind == "pickup" and object.item == "chest" then
      chests = chests + 1
    elseif type(object) == "table" and object.kind == "pickup" and object.item == "bottle" then
      bottles = bottles + 1
    end
  end
  for accountKey, session in pairs(runtime.registry.sessionsByAccount) do
    if accountKey ~= BOT_ACCOUNT_KEY and session.voyageId
      and session.state == constants.SESSION_STATE.ACTIVE
      and session.combat and not combat.is_sunk(session.combat)
      and session.shipPosition
      and not harbor_geometry.in_harbor(scene.harbor, session.shipPosition) then
      enemies = enemies + 1
    end
  end
  return chests, bottles, enemies
end

local function read()
  local status = runner:get_bot_status(BOT_ID)
  local now = type(status.now) == "number" and status.now or 0
  local botView = status.bot
  local session = status.session
  local pose = status.pose
  local residual = status.residual
  local autonomous = runner:get_autonomous_status(BOT_ID)
  local record = runner.autonomous
  local autoState = record and record.state or nil
  local plan = record and record.lastPlan or {}

  if not state.stopped and session and session.recoveryStatus == constants.RECOVERY_STATUS.FAILED then
    state.error = state.error or "bot_recovery_failed"
  end
  if state.stopped and residual and residual.isClean and botView and botView.phase == "destroyed" then
    state.cleaned = true
    state.pendingRelease = false
  end

  local activeError = state.error
    or ((not state.stopped) and (record and record.error or nil))
    or (state.stopped and not state.cleaned and not state.pendingRelease
      and state.stopResult and (state.stopResult.reason or "not_clean") or nil)
  local phase
  if state.stopped then
    phase = state.cleaned and "stopped" or (state.pendingRelease and "stopping" or "stop_failed")
  elseif activeError then
    phase = "error"
  elseif plan.phase then
    phase = plan.phase
  else
    phase = botView and botView.phase or "missing"
  end
  local ok = runner.enabled and activeError == nil and (not state.stopped or state.cleaned)

  local combatState = session and session.combat or nil
  local death = combatState and combatState.death or nil
  local skills = combatState and combatState.growth and combatState.growth.skills or {}
  local firstChoice = record and record.firstChoice or nil
  local firstChoiceState = "none"
  if skills[1] ~= nil then
    firstChoiceState = "chosen"
  elseif firstChoice then
    if firstChoice.pending then
      firstChoiceState = "pending"
    elseif firstChoice.accepted then
      firstChoiceState = "accepted"
    elseif firstChoice.alreadyChosen then
      firstChoiceState = "already_chosen"
    else
      firstChoiceState = firstChoice.reason or firstChoice.action or "unknown"
    end
  end
  local cooldown = combatState and combatState.cooldowns and combatState.cooldowns.cannon or nil
  local growth = combatState and combatState.growth or nil
  local cooldownRemaining = 0
  if type(cooldown) == "number" then
    cooldownRemaining = math.max(0, cooldown - now)
  end
  local reviveLeft = 0
  if death and type(death.reviveAt) == "number" then
    reviveLeft = math.max(0, death.reviveAt - now)
  end
  local lastFire = record and record.lastFire or nil
  local lastReceipt = type(lastFire) == "table" and lastFire.message or nil
  local chests, bottles, enemies = count_sea_objects()
  local target = "none"
  if plan.targetKind or plan.targetId then
    target = token(plan.targetKind) .. ":" .. token(plan.targetId)
  end
  local lastFireState = "none"
  if type(lastFire) == "table" then
    lastFireState = lastFire.accepted == true and "accepted" or token(lastFire.reason or lastFire.action)
  end

  return table.concat({
    "M1_AUTO",
    "side=server",
    "run=" .. token(banner_value("runId")),
    "session=" .. token(banner_value("playSessionId")),
    "build=" .. token(banner_value("buildTag")),
    "probe=" .. token(state.stopped and "stopped" or "active"),
    "phase=" .. token(phase),
    "ok=" .. bool(ok),
    "stopped=" .. bool(state.stopped),
    "cleaned=" .. bool(state.cleaned),
    "pending=" .. bool(state.pendingRelease),
    "error=" .. token(activeError),
    "bot=" .. token(status.accountKey or BOT_ACCOUNT_KEY),
    "botPhase=" .. token(botView and botView.phase or "none"),
    "entry=" .. token(session and session.entryId or "none"),
    "voyage=" .. token((session and session.voyageId) or (botView and botView.voyageId) or "none"),
    "berth=" .. token((botView and botView.spawnPointId) or "none"),
    "hp=" .. num(combatState and combatState.hp, "%.0f"),
    "maxHp=" .. num(combatState and combatState.maxHp, "%.0f"),
    "level=" .. token(growth and growth.level),
    "balance=" .. token(growth and growth.balance),
    "x=" .. num(pose and pose.position and pose.position.x, "%.4f"),
    "z=" .. num(pose and pose.position and pose.position.z, "%.4f"),
    "heading=" .. num(pose and pose.headingDeg, "%.4f"),
    "moving=" .. bool(pose and pose.isMoving),
    "firstSkill=" .. token(skills[1]),
    "firstChoice=" .. token(firstChoiceState),
    "decision=" .. token(plan.phase or (autoState and autoState.phase) or "none"),
    "action=" .. token(plan.action or "none"),
    "reason=" .. token(plan.reason or (autoState and autoState.reason) or "none"),
    "target=" .. target,
    "harborLeg=" .. token(plan.harborLeg or (autoState and autoState.harborLeg) or "none"),
    "shotIndex=" .. token(plan.shotIndex),
    "shotSide=" .. token(plan.shotSide),
    "shotClearance=" .. num(plan.shotClearance),
    "shotX=" .. num(plan.shotX),
    "shotZ=" .. num(plan.shotZ),
    "waypointX=" .. num(plan.waypointX),
    "waypointZ=" .. num(plan.waypointZ),
    "remaining=" .. num(plan.remaining),
    "chestSeen=" .. tostring(chests),
    "bottleSeen=" .. tostring(bottles),
    "enemySeen=" .. tostring(enemies),
    "decisions=" .. tostring(autonomous.decisions or 0),
    "turns=" .. tostring(autonomous.turns or 0),
    "stops=" .. tostring(autonomous.stops or 0),
    "fires=" .. tostring(autonomous.fires or 0),
    "acceptedFires=" .. tostring(autonomous.acceptedFires or 0),
    "lastFire=" .. token(lastFireState),
    "lastReason=" .. token(autonomous.lastRejectReason or (type(lastFire) == "table" and lastFire.reason) or "none"),
    "lastOp=" .. token(type(lastFire) == "table" and lastFire.operationId or "none"),
    "lastShots=" .. tostring(type(lastReceipt) == "table" and type(lastReceipt.salvo) == "table"
      and #lastReceipt.salvo.inFlight or 0),
    "cooldown=" .. num(cooldownRemaining),
    "dead=" .. bool(death ~= nil or (combatState and combat.is_sunk(combatState))),
    "death=" .. token(death and death.id or "none"),
    "reviveAt=" .. num(death and death.reviveAt),
    "reviveLeft=" .. num(reviveLeft),
    "hitsTaken=" .. tostring(autonomous.hitsTaken or 0),
    "sinks=" .. tostring(autonomous.sinks or 0),
    "respawns=" .. tostring(autonomous.respawns or 0),
    "stateRespawns=" .. tostring(autoState and autoState.respawnCount or 0),
    "spawns=" .. tostring(autoState and autoState.spawnCount or 0),
    "residualClean=" .. bool(residual and residual.isClean),
    "residualSession=" .. bool(residual and residual.hasActiveSession),
    "residualShip=" .. bool(residual and residual.hasActiveShip),
    "residualLease=" .. bool(residual and residual.hasActiveLease),
    "residualRoute=" .. bool(residual and residual.hasRouteProgress),
    "residualMessages=" .. tostring(residual and residual.pendingMessageCount or 0),
    "residualBerth=" .. bool(residual and residual.berthStillOccupied),
  }, " ")
end

-- 先执行主线原有仿真，再推进自主 runner；与 server/main.lua 在 onSimulationStep 尾部接入一致。
-- 接管主入口自动模式时主线已推进同一个 runner，不再重复包装或二次步进。
local previousSimulationStep = nil
local hookedSimulationStep = nil
if not attached then
  previousSimulationStep = runtime.hooks.onSimulationStep
  hookedSimulationStep = function(runtimeInstance, deltaTimeSim)
    if type(previousSimulationStep) == "function" then
      previousSimulationStep(runtimeInstance, deltaTimeSim)
    end
    if not state.stopped then
      runner:step(deltaTimeSim)
    end
  end
  runtime.hooks.onSimulationStep = hookedSimulationStep
end

local function stop()
  if state.stopped and (state.cleaned or state.pendingRelease) then
    return read()
  end
  if not state.stopped then
    state.stopped = true
    -- cancel_script 同时关闭主入口的 autoAutonomous，避免接管模式下停用后又自动拉起。
    runner:cancel_script()
    if hookedSimulationStep ~= nil and runtime.hooks.onSimulationStep == hookedSimulationStep then
      runtime.hooks.onSimulationStep = previousSimulationStep
    end
  end
  local status = runner:get_bot_status(BOT_ID)
  if not status.bot then
    state.cleaned = status.residual == nil or status.residual.isClean == true
    if not state.cleaned then
      state.error = "cleanup_bot_missing"
    end
    return read()
  end
  if status.bot.phase == local_bot.PHASES.DESTROYED then
    state.cleaned = status.residual ~= nil and status.residual.isClean == true
    return read()
  end

  local callbackCalled = false
  local returned = runner:destroy_bot(BOT_ID, function(done)
    callbackCalled = true
    state.stopResult = done
    state.pendingRelease = false
    state.cleaned = done ~= nil and done.ok == true
      and done.residual ~= nil and done.residual.isClean == true
  end)
  if callbackCalled then
    state.pendingRelease = false
  else
    state.pendingRelease = returned ~= nil and returned.pendingRelease == true
    if not state.pendingRelease then
      state.stopResult = returned
      state.cleaned = returned ~= nil and returned.ok == true
        and returned.residual ~= nil and returned.residual.isClean == true
    end
  end
  return read()
end

local function passive()
  if state.stopped then
    state.error = "probe_stopped"
    return read()
  end
  local result = runner:set_autonomous_options(BOT_ID, { engageRadius = 0 })
  if not result.ok then
    state.error = result.reason or "set_options_failed"
  else
    state.error = nil
  end
  return read()
end

local function engage(radius)
  if state.stopped then
    state.error = "probe_stopped"
    return read()
  end
  local result = runner:set_autonomous_options(BOT_ID, {
    engageRadius = tonumber(radius) or 70,
  })
  if not result.ok then
    state.error = result.reason or "set_options_failed"
  else
    state.error = nil
  end
  return read()
end

main.autonomousProbe = {
  read = read,
  passive = passive,
  engage = engage,
  stop = stop,
  isStopped = function()
    return state.stopped
  end,
  isCleaned = function()
    return state.stopped and state.cleaned
  end,
}
return read()
