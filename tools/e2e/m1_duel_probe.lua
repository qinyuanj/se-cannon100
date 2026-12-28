-- 临时注入 Studio 服务端的 M1 双船实机探针（任务 #30/#31 的机器人侧）：
--   server --file tools/e2e/m1_duel_probe.lua   注入后经真实注册/异步读档/出船流程登记第二角色，并返回单行状态
--   main.duelProbe.read()                      单行可解析状态，含 duelReady / lastOp / lastAccepted / lastSalvo / cleaned
--   main.duelProbe.sail()                      玩家在 route_config.get_approach()[6] 朝北停稳后请求自动航行
--   main.duelProbe.fire('cannon')              经 combat.build_weapon_intent + runtime:submit_weapon_intent 开火
--   main.duelProbe.replay()                    按同一操作编号与载荷重放最近一次武器意图，取回原回执
--   main.duelProbe.stop()                      走正常离场与异步租约释放路径回收机器人，可回读 cleaned
--
-- 约定：
--   1. 复用 bot_runner.new + spawn_bot + profileBridge:start_recovery 的既有异步路径，不另建同步读档，不改船位。
--   2. 构造探针 runner 时不传 commodityBridge，不覆盖宿主的 bot 平台 provider。
--   3. 只按本探针保留的 BOT_ID / accountKey 清理自己登记的 bot_duel_1，不按 displayName 匹配或遍历真人角色。
--   4. 操控在 PreSimulation 提交给船体规则；武器只在主线程调用时进入正式 runtime:submit_weapon_intent，不排队直发双跑。
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsServer(), "仅限 Studio 服务端显式注入")

local main = require("server.main")
local existing = main.duelProbe
if existing then
  if type(existing.isStopped) == "function" and type(existing.isCleaned) == "function"
    and existing.isStopped() and existing.isCleaned() then
    main.duelProbe = nil
  elseif type(existing.read) == "function" then
    return existing.read()
  end
end

local constants = require("common.core.constants")
local scene_config = require("common.domain.scene_config")
local bot_runner = require("server.host.bot_runner")
local duel_bot = require("server.rules.duel_bot")
local local_bot = require("server.rules.local_bot")
local session_registry = require("server.rules.session_registry")

local runtime = assert(main.runtime, "缺少 server.main.runtime")
local shipBody = assert(main.shipBody, "缺少 server.main.shipBody")
local profileBridge = assert(main.profileBridge, "缺少 server.main.profileBridge")
local routeTracker = assert(main.routeTracker, "缺少 server.main.routeTracker")
local scene = scene_config.get_scene()
local BOT_ID = "duel_1"
local BOT_ACCOUNT_KEY = local_bot.BOT_ACCOUNT_PREFIX .. BOT_ID
local BOT_DISPLAY_NAME = "M1剧本机器人"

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
  return string.format(pattern, value)
end

local function banner_value(key)
  local banner = runtime.banner
  return banner and banner[key] or nil
end

local function error_line(reason)
  return table.concat({
    "M1_DUEL",
    "side=server",
    "run=" .. token(banner_value("runId")),
    "session=" .. token(banner_value("playSessionId")),
    "build=" .. token(banner_value("buildTag")),
    "probe=error",
    "phase=error",
    "ok=false",
    "stopped=false",
    "cleaned=false",
    "duelReady=false",
    "lastOp=none",
    "lastAccepted=none",
    "lastSalvo=none",
    "error=" .. token(reason),
  }, " ")
end

local function find_player()
  local foundKey, foundSession, duplicate = nil, nil, false
  for accountKey, session in pairs(runtime.registry.sessionsByAccount) do
    if accountKey ~= BOT_ACCOUNT_KEY and session.actorKind == constants.ACTOR_KINDS.PLAYER then
      if foundKey then
        duplicate = true
      else
        foundKey, foundSession = accountKey, session
      end
    end
  end
  if duplicate then
    return nil, nil, nil, "multiple_players"
  end
  if not foundKey then
    return nil, nil, nil, "player_not_found"
  end
  local session = session_registry.get_session(runtime.registry, foundKey) or foundSession
  local pose = shipBody:get_ship_pose(foundKey)
  if not session.voyageId or session.state ~= constants.SESSION_STATE.ACTIVE then
    return foundKey, session, pose, "player_not_ready"
  end
  return foundKey, session, pose, nil
end

local _, _, _, playerError = find_player()
if playerError then
  return error_line(playerError)
end

-- 只复用现有薄装配与异步读档；不传 commodityBridge，避免覆盖宿主 bot 平台 provider。
if runtime.registry.sessionsByAccount[BOT_ACCOUNT_KEY] ~= nil then
  return error_line("bot_account_in_use")
end
local runner = bot_runner.new({
  runtime = runtime,
  shipBody = shipBody,
  profileBridge = profileBridge,
  routeTracker = routeTracker,
}, {
  testEnabled = true,
})
if not runner.enabled then
  return error_line(runner.gateReason or "bot_disabled")
end

local spawned = runner:spawn_bot(BOT_ID, { displayName = BOT_DISPLAY_NAME })
if not spawned.ok then
  return error_line(spawned.reason or "spawn_failed")
end

local state = {
  error = nil,
  sailRequested = false,
  sailWait = "idle",
  stopped = false,
  cleaned = false,
  pendingRelease = false,
  stopResult = nil,
  fires = 0,
  replays = 0,
  lastFire = nil,
  lastPayload = nil,
}

local function set_last_fire(result)
  state.lastFire = result
  if type(result) == "table" then
    if result.payload then
      state.lastPayload = result.payload
    end
    if result.action == "replay" then
      state.replays = state.replays + 1
    end
  end
end

local function read()
  local status = runner:get_bot_status(BOT_ID)
  local now = type(status.now) == "number" and status.now or 0
  local botView = status.bot
  local session = status.session
  local pose = status.pose
  local residual = status.residual
  local currentPlayerKey, playerSession, playerPose, currentPlayerError = find_player()

  if not state.stopped and session and session.recoveryStatus == constants.RECOVERY_STATUS.FAILED then
    state.error = state.error or "bot_recovery_failed"
  end
  if state.stopped and residual and residual.isClean and botView and botView.phase == "destroyed" then
    state.cleaned = true
    state.pendingRelease = false
  end

  local playerCheck = duel_bot.validate_player(playerPose)
  local duelState = runner.duel and runner.duel.state or nil
  local metrics = duel_bot.measure(duelState or duel_bot.new(), pose, playerPose)

  local stopError = nil
  if state.stopped and not state.cleaned and not state.pendingRelease then
    stopError = state.stopResult and (state.stopResult.reason or "not_clean") or nil
  end
  local activeError = state.error
    or ((not state.stopped) and (currentPlayerError or (runner.duel and runner.duel.error)))
    or stopError
    or nil

  local phase
  if state.stopped then
    phase = state.cleaned and "stopped" or (state.pendingRelease and "stopping" or "stop_failed")
  elseif activeError then
    phase = "error"
  elseif duelState and duelState.phase ~= "cancelled" then
    phase = duelState.phase
  elseif state.sailRequested then
    phase = "waiting"
  else
    phase = botView and botView.phase or "missing"
  end

  local sailing = "idle"
  if state.stopped then
    sailing = "stopped"
  elseif duelState and duelState.phase == "sailing" then
    sailing = "running"
  elseif duelState and duelState.phase == "arrived" then
    sailing = "arrived"
  elseif state.sailRequested then
    sailing = "requested"
  end

  local legKind = "none"
  if duelState then
    local waypoint = duelState.waypoints[duelState.legIndex]
    if waypoint then
      legKind = waypoint.kind or "none"
    end
  end

  local playerHp = playerSession and playerSession.combat and playerSession.combat.hp or nil
  local botHp = session and session.combat and session.combat.hp or nil
  local cooldown = session and session.combat and session.combat.cooldowns
    and session.combat.cooldowns.cannon or nil
  local cannonRemaining = 0
  if type(cooldown) == "number" then
    cannonRemaining = math.max(0, cooldown - now)
  end

  local last = state.lastFire
  local receipt = type(last) == "table" and last.message or nil
  local salvo = type(receipt) == "table" and receipt.salvo or nil
  local lastAccepted = "none"
  if type(last) == "table" then
    lastAccepted = bool(last.accepted == true)
  end
  local lastShots = 0
  if type(salvo) == "table" and type(salvo.inFlight) == "table" then
    lastShots = #salvo.inFlight
  end
  local duelReady = metrics.duelReady == true and not state.stopped
  local ok = activeError == nil and (not state.stopped or state.cleaned)

  return table.concat({
    "M1_DUEL",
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
    "sailing=" .. token(sailing),
    "sailWait=" .. token(state.sailWait),
    "script=" .. token(duelState and duelState.phase or "idle"),
    "player=" .. token(currentPlayerKey or "none"),
    "playerError=" .. token(currentPlayerError),
    "playerReady=" .. bool(playerCheck.ok),
    "playerMarkDist=" .. num(playerCheck.markDistance, "%.4f"),
    "playerNorthCos=" .. num(playerCheck.northCos, "%.4f"),
    "playerHp=" .. num(playerHp, "%.0f"),
    "bot=" .. token(status.accountKey or BOT_ACCOUNT_KEY),
    "botPhase=" .. token(botView and botView.phase or "none"),
    "botHp=" .. num(botHp, "%.0f"),
    "entry=" .. token(session and session.entryId or "none"),
    "voyage=" .. token((session and session.voyageId) or (botView and botView.voyageId) or "none"),
    "berth=" .. token((botView and botView.spawnPointId) or "none"),
    "x=" .. num(pose and pose.position and pose.position.x, "%.4f"),
    "z=" .. num(pose and pose.position and pose.position.z, "%.4f"),
    "heading=" .. num(pose and pose.headingDeg, "%.4f"),
    "moving=" .. bool(pose and pose.isMoving),
    "leg=" .. tostring(metrics.waypointIndex) .. "/" .. tostring(metrics.waypointCount),
    "legKind=" .. token(legKind),
    "gap=" .. num(metrics.gapMeters, "%.4f"),
    "lateral=" .. num(metrics.lateralMeters, "%.4f"),
    "dist=" .. num(metrics.distanceMeters, "%.4f"),
    "headingErr=" .. num(metrics.headingErrorDeg, "%.4f"),
    "anchorGap=" .. num(metrics.anchorGapMeters, "%.4f"),
    "anchorLateral=" .. num(metrics.anchorLateralMeters, "%.4f"),
    "duelReady=" .. bool(duelReady),
    "fires=" .. tostring(state.fires),
    "replays=" .. tostring(state.replays),
    "lastAction=" .. token(type(last) == "table" and last.action or "none"),
    "lastOp=" .. token(type(last) == "table" and last.operationId or "none"),
    "lastWeapon=" .. token(type(last) == "table"
      and (last.weapon or (type(last.payload) == "table" and last.payload.weapon)) or "none"),
    "lastAccepted=" .. lastAccepted,
    "lastReason=" .. token(type(last) == "table" and last.reason or "none"),
    "lastCooldown=" .. token(type(receipt) == "table" and receipt.cooldownUntil or "none"),
    "lastSalvo=" .. token(type(salvo) == "table" and salvo.id or "none"),
    "lastShots=" .. tostring(lastShots),
    "cannonRemaining=" .. num(cannonRemaining, "%.3f"),
  }, " ")
end

local function attempt_sail()
  if state.stopped or not state.sailRequested then
    return false
  end
  if runner.duel
    and (runner.duel.state.phase == "sailing" or runner.duel.state.phase == "arrived") then
    state.sailWait = "none"
    return true
  end
  local _, playerSession, playerPose = find_player()
  if not playerSession or not playerSession.voyageId then
    state.sailWait = "player_not_ready"
    return false
  end
  local playerCheck = duel_bot.validate_player(playerPose)
  if not playerCheck.ok then
    state.sailWait = playerCheck.reason or "player_not_ready"
    return false
  end
  local status = runner:get_bot_status(BOT_ID)
  if not status.bot or status.bot.phase ~= local_bot.PHASES.SAILING then
    state.sailWait = status.bot and ("bot_" .. tostring(status.bot.phase)) or "bot_missing"
    return false
  end
  local started = runner:sail_duel(BOT_ID, playerPose, { harbor = scene.harbor })
  if not started.ok then
    state.sailWait = started.reason or "sail_failed"
    return false
  end
  state.sailWait = "none"
  state.error = nil
  return true
end

local previousSimulationStep = runtime.hooks.onSimulationStep
local function hookedSimulationStep(runtimeInstance, deltaTimeSim)
  if state.sailRequested and not state.stopped then
    attempt_sail()
  end
  -- 先于船体步进提交本轮操控，使操控与紧随其后的 ship_control.step 使用同一服务端时刻。
  if not state.stopped then
    runner:step(deltaTimeSim)
  end
  if type(previousSimulationStep) == "function" then
    previousSimulationStep(runtimeInstance, deltaTimeSim)
  end
end
runtime.hooks.onSimulationStep = hookedSimulationStep

local function sail()
  if state.stopped then
    state.error = "probe_stopped"
    return read()
  end
  state.error = nil
  local _, playerSession, playerPose, currentPlayerError = find_player()
  if currentPlayerError then
    state.error = currentPlayerError
    return read()
  end
  if not playerSession.voyageId then
    state.error = "player_not_ready"
    return read()
  end
  local playerCheck = duel_bot.validate_player(playerPose)
  if not playerCheck.ok then
    state.error = playerCheck.reason or "player_not_ready"
    return read()
  end
  state.sailRequested = true
  attempt_sail()
  return read()
end

local function fire(weaponOrIntent, options)
  if state.stopped then
    state.error = "probe_stopped"
    return read()
  end
  state.fires = state.fires + 1
  local result = runner:submit_weapon(BOT_ID, weaponOrIntent, options)
  set_last_fire(result)
  if result.ok then
    state.error = nil
  else
    state.error = result.reason or "fire_failed"
  end
  return read()
end

local function replay()
  if state.stopped then
    state.error = "probe_stopped"
    return read()
  end
  if not state.lastPayload then
    state.error = "no_weapon_to_replay"
    return read()
  end
  local result = runner:replay_weapon(BOT_ID, state.lastPayload)
  set_last_fire(result)
  if result.ok then
    state.error = nil
  else
    state.error = result.reason or "replay_failed"
  end
  return read()
end

local function stop()
  if state.stopped and (state.cleaned or state.pendingRelease) then
    return read()
  end
  if not state.stopped then
    state.stopped = true
    state.sailRequested = false
    runner:cancel_script()
    if runtime.hooks.onSimulationStep == hookedSimulationStep then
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

main.duelProbe = {
  read = read,
  sail = sail,
  fire = fire,
  replay = replay,
  stop = stop,
  isStopped = function()
    return state.stopped
  end,
  isCleaned = function()
    return state.stopped and state.cleaned
  end,
}
return read()
