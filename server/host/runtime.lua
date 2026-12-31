-- 服务端引擎薄装配层：严格按「建 RemoteEvent 并绑定接收 → 平台回调 → 玩家加入/离开 → GetPlayers 补齐」启动。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local release_manifest = require("common.domain.release_manifest")
local boot_context = require("server.host.boot_context")
local host_utils = require("server.host.host_utils")
local session_registry = require("server.rules.session_registry")
local area = require("server.rules.area_sync")
local combat = require("common.protocol.combat_protocol")
local battle = require("server.rules.battle")
local auto_aim_rule = require("server.rules.auto_aim")
local pickup_flow = require("server.host.pickup_flow")
local schema = require("server.rules.profile_schema")
local sea = require("common.protocol.sea_protocol")
local sea_rankings = require("server.host.sea_rankings")
local ai_population = require("server.rules.ai_population")
local production_ai_driver = require("server.host.production_ai")

local runtime = {}

runtime.DEFAULT_TEST_GATE_MODE = schema.DEFAULT_TEST_GATE_MODE
runtime.TEST_GATE_MODES = schema.TEST_GATE_MODES

function runtime.resolve_storage_scope(params)
  return schema.resolve_storage_scope(params)
end

function runtime.resolve_test_gates(params)
  return schema.resolve_test_gates(params)
end

local safe_call = host_utils.safe_call
local disconnect_list = host_utils.disconnect_list

-- 按 SE 每秒 30 个逻辑帧给每类新消息独立的突发额度。溢出的包由客户端按原编号补发。
local COMBAT_REQUESTS_PER_SECOND = 30
local BUDGET_WINDOW_SECONDS = 1
local AUTO_AIM_LOG_LIMIT = 256

local function read_spawn_points(world)
  local list = {}
  if not world then
    return list
  end
  local descendants = world:GetDescendants() or {}
  for index = 1, #descendants do
    local unit = descendants[index]
    if unit and unit:IsA("SpawnLocationUnit") then
      local pos = unit.Position
      local cf = unit.CFrame
      local headingDeg = 0
      if cf and cf.LookVector then
        local look = cf.LookVector
        headingDeg = math.deg(math.atan(look.x, look.z))
      end
      local rawCap = tonumber(unit.Capacity)
      local capacity = rawCap and math.max(0, math.floor(rawCap)) or 1
      list[#list + 1] = {
        id = string.format("%s#%d", tostring(unit.Name or "Spawn"), index),
        position = {
          x = pos and pos.x or 0,
          y = pos and pos.y or 0,
          z = pos and pos.z or 0,
        },
        headingDeg = headingDeg,
        capacity = capacity,
      }
    end
  end
  return list
end

function runtime.start(hooks, bootContextInput)
  local activeHooks = type(hooks) == "table" and hooks or {}
  local context = boot_context.resolve(bootContextInput or activeHooks.bootContext, activeHooks.game)
  local trustedIdentity = boot_context.trusted_identity(context)
  local world = context.world
  local playersService = context:get_service("Players")
  local runService = context.runService
  local isStudio = trustedIdentity ~= nil and trustedIdentity.isStudio == true
  local hostIdentity = trustedIdentity ~= nil and trustedIdentity.hostIdentity or "unknown"

  local jobId = context:job_id()
  local playSessionId = (type(jobId) == "string" and #jobId > 0) and jobId or context:generate_guid()
  local runId = "srv-" .. context:generate_guid()
  local banner = protocol.build_runtime_banner({
    side = constants.SIDES.SERVER,
    playSessionId = playSessionId,
    runId = runId,
  })
  local releaseHandshake = release_manifest.attach_to_banner(banner, constants.SIDES.SERVER)
  local requireReleaseHandshake = activeHooks.requireReleaseHandshake == true
  local configuredGates = type(activeHooks.testGates) == "table" and activeHooks.testGates or nil
  local storageScope = type(activeHooks.storageScope) == "table" and activeHooks.storageScope or nil
  local testGates
  if configuredGates ~= nil then
    local expectedGates = schema.resolve_test_gates({
      mode = configuredGates.mode,
      isStudio = isStudio,
      hostIdentity = hostIdentity,
      storageScope = storageScope,
    })
    local gateFields = {
      "mode", "productionScope", "testEntriesEnabled", "localBotEnabled",
      "reason",
    }
    for _, field in ipairs(gateFields) do
      if configuredGates[field] ~= expectedGates[field] then
        error("inconsistent test gates field: " .. field)
      end
    end
    testGates = expectedGates
  elseif storageScope ~= nil then
    testGates = schema.resolve_test_gates({
      mode = activeHooks.testGateMode,
      isStudio = isStudio,
      hostIdentity = hostIdentity,
      storageScope = storageScope,
    })
  else
    testGates = schema.resolve_test_gates({
      mode = activeHooks.testGateMode,
      isStudio = isStudio,
      hostIdentity = hostIdentity,
      storageScope = nil,
    })
  end
  print(protocol.format_runtime_banner(banner))

  local spawnPoints = read_spawn_points(world)
  local field = area.new(activeHooks.viewDistance or constants.AREA_VIEW_DISTANCE)
  local rankings = sea_rankings.new()
  local budgets = {}
  local retiredPlayers = setmetatable({}, { __mode = "k" })
  local weaponQueue, personalMessages = {}, {}
  local progression = activeHooks.progression
  local revival = progression and progression.revival
  local fighting = activeHooks.combat and battle.new(activeHooks.combat)
  local loot = progression and fighting and fighting.pickups and pickup_flow.new(progression)
  local function pending_death_persistence(record, deathId)
    local bridge = progression and progression.bridge
    local store = bridge and bridge.store
    local persistentStore = store ~= nil and store.persistent == true
    if persistentStore and bridge ~= nil and type(bridge.was_death_persisted) == "function"
      and record.accountKey and bridge:was_death_persisted(record.accountKey, deathId) then
      return true, "leave_receipt", "persistent"
    end
    if persistentStore and record.accountKey then
      local leavePending = type(store.has_pending_leave_task) == "function"
        and store:has_pending_leave_task(record.accountKey, record.entryId)
      if not leavePending and type(store.get_active_lease) == "function" then
        local lease = store:get_active_lease(record.accountKey)
        local profile = lease and lease.profile
        if type(profile) == "table" then
          if type(profile.pendingDeath) == "table" and profile.pendingDeath.deathId == deathId then
            return true, "active_lease", "persistent"
          end
          for _, death in ipairs(profile.deathHistory or {}) do
            if type(death) == "table" and death.deathId == deathId then
              return true, "active_lease", "persistent"
            end
          end
        end
      end
    end
    if store ~= nil and store.persistent ~= true then
      return false, "local_snapshot_not_persistent", "local_snapshot"
    end
    return false, "death_persistence_unconfirmed", persistentStore and "persistent" or "unknown"
  end
  if fighting then
    activeHooks.onWeaponIntent = function(_, session, intent, now)
      if intent.action then return battle.ship_action(session, intent, now) end
      return battle.fire(fighting, session, intent, now)
    end
  end
  local registry = session_registry.new({
    runId = runId,
    spawnPoints = spawnPoints,
    harbor = fighting and fighting.scene.harbor,
    scene = fighting and fighting.scene,
  })
  print(string.format(
    "[%s] server spawn_points=%d total_capacity=%d",
    banner.repository,
    #spawnPoints,
    session_registry.get_total_capacity(registry)
  ))

  local instance = {
    side = constants.SIDES.SERVER,
    banner = banner,
    releaseHandshake = releaseHandshake,
    requireReleaseHandshake = requireReleaseHandshake,
    releaseGate = {
      ok = true,
      verified = false,
      reason = nil,
      mismatches = {},
      mode = requireReleaseHandshake and "strict" or "compat",
    },
    testGates = testGates,
    bootContext = context,
    storageScope = storageScope,
    registry = registry,
    rankings = rankings,
    productionAI = nil,
    areaState = field,
    effectsByAccount = fighting and fighting.effects.byAccount,
    pickups = fighting and fighting.pickups,
    syncStats = { listeners = 0, weapons = 0, areas = 0 },
    autoAimLog = {},
    autoAimLogEnabled = false,
    hooks = activeHooks,
    playersByAccount = {},
    pendingConnections = {},
    verifiedConnections = setmetatable({}, { __mode = "k" }),
    playerConnections = {},
    serviceConnections = {},
    remoteEvent = nil,
    connectionSeq = 0,
    salvoConfigLocks = {},
    deathConfigLocks = {},
    pendingDeathTasks = {},
    shutdownLedger = nil,
  }
  instance.productionAI = production_ai_driver.new({
    runtime = instance,
    scene = (activeHooks.combat and activeHooks.combat.scene) or registry.scene,
  })
  local pendingDeathTasks = instance.pendingDeathTasks

  local function track_pending_death(accountKey, entryId, voyageId, deathId, now)
    if type(deathId) ~= "string" or pendingDeathTasks[deathId] then
      return
    end
    pendingDeathTasks[deathId] = {
      taskId = "pending_death:" .. deathId,
      kind = "pending_death",
      deathId = deathId,
      accountKey = accountKey,
      entryId = entryId,
      voyageId = voyageId,
      acceptedAtSeconds = now,
    }
  end

  function instance:verify_peer_release(peer)
    local verdict = release_manifest.verify(self.releaseHandshake, peer)
    self.releaseGate.ok = verdict.ok
    self.releaseGate.verified = verdict.ok == true
    self.releaseGate.reason = verdict.reason
    self.releaseGate.mismatches = verdict.mismatches or {}
    self.releaseGate.peerFingerprint = verdict.peerFingerprint
    return verdict
  end

  local function server_now()
    return host_utils.server_now(world)
  end

  local function resolve_sync_retry_interval(hooksTable)
    local configured = safe_call(
      hooksTable and hooksTable.getConfigValue,
      "syncRetryIntervalSeconds",
      constants.SYNC_RETRY_INTERVAL_SECONDS
    )
    if type(configured) == "number" and configured == configured
      and configured > 0 and configured ~= math.huge then
      return configured
    end
    return constants.SYNC_RETRY_INTERVAL_SECONDS
  end

  local function sync_retry_interval()
    return resolve_sync_retry_interval(activeHooks)
  end

  function instance:sync_retry_interval()
    return resolve_sync_retry_interval(self.hooks)
  end

  local function config_guard()
    local guard = activeHooks.configGuard
    if guard == nil then
      return nil
    end
    return guard
  end

  local function lock_salvo_config(salvoId, lockContext, now)
    if type(salvoId) ~= "string" or instance.salvoConfigLocks[salvoId] then
      return false
    end
    local guard = config_guard()
    if guard == nil or type(guard.lock_salvo) ~= "function" then
      return false
    end
    local ok, result = pcall(guard.lock_salvo, guard, salvoId, lockContext, now)
    if ok and type(result) == "table" and result.ok == true then
      instance.salvoConfigLocks[salvoId] = true
      return true
    end
    return false
  end

  local function release_salvo_config(salvoId)
    if not instance.salvoConfigLocks[salvoId] then
      return false
    end
    local guard = config_guard()
    if guard ~= nil and type(guard.release_salvo) == "function" then
      pcall(guard.release_salvo, guard, salvoId)
    end
    instance.salvoConfigLocks[salvoId] = nil
    return true
  end

  local function lock_death_config(deathId, lockContext, now)
    if type(deathId) ~= "string" or instance.deathConfigLocks[deathId] then
      return false
    end
    local guard = config_guard()
    if guard == nil or type(guard.lock_death) ~= "function" then
      return false
    end
    local ok, result = pcall(guard.lock_death, guard, deathId, lockContext, now)
    if ok and type(result) == "table" and result.ok == true then
      instance.deathConfigLocks[deathId] = {
        accountKey = lockContext and lockContext.accountKey or nil,
      }
      return true
    end
    return false
  end

  local function release_death_config(deathId)
    if not instance.deathConfigLocks[deathId] then
      return false
    end
    local guard = config_guard()
    if guard ~= nil and type(guard.release_death) == "function" then
      pcall(guard.release_death, guard, deathId)
    end
    instance.deathConfigLocks[deathId] = nil
    return true
  end

  local function sweep_config_locks()
    for salvoId in pairs(instance.salvoConfigLocks) do
      if field.objects[salvoId] == nil then
        release_salvo_config(salvoId)
      end
    end
    for deathId, lockInfo in pairs(instance.deathConfigLocks) do
      local session = lockInfo.accountKey and registry.sessionsByAccount[lockInfo.accountKey] or nil
      local currentDeath = session and session.combat and session.combat.death or nil
      if currentDeath == nil or currentDeath.id ~= deathId then
        release_death_config(deathId)
      end
    end
  end

  function instance:config_value_for_salvo(salvoId, key, fallback)
    local guard = self ~= nil and self.hooks ~= nil and self.hooks.configGuard or nil
    if guard ~= nil and type(guard.get_salvo_value) == "function" then
      local ok, value = pcall(guard.get_salvo_value, guard, salvoId, key)
      if ok and value ~= nil then
        return value
      end
    end
    local configured = safe_call(activeHooks.getConfigValue, key, fallback)
    if configured ~= nil then
      return configured
    end
    return fallback
  end

  function instance:config_value_for_death(deathId, key, fallback)
    local guard = self ~= nil and self.hooks ~= nil and self.hooks.configGuard or nil
    if guard ~= nil and type(guard.get_death_value) == "function" then
      local ok, value = pcall(guard.get_death_value, guard, deathId, key)
      if ok and value ~= nil then
        return value
      end
    end
    local configured = safe_call(activeHooks.getConfigValue, key, fallback)
    if configured ~= nil then
      return configured
    end
    return fallback
  end

  function instance:allows_session_actions(accountKey, entryId, now)
    local guard = self.hooks.allowsSessionActions
    local session = registry.sessionsByAccount[accountKey]
    if session and session.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI then
      return true
    end
    return not guard or (session and not session.requiresRecovery)
      or safe_call(guard, accountKey, entryId, now) == true
  end

  function instance.production_ai_config()
    local enabled = safe_call(activeHooks.getConfigValue, "ai_fill_enabled", true)
    if type(enabled) ~= "boolean" then
      enabled = true
    end
    local target = safe_call(
      activeHooks.getConfigValue,
      "ai_target_population",
      ai_population.DEFAULT_TARGET_POPULATION
    )
    if type(target) ~= "number" or target ~= target or target == math.huge or target == -math.huge then
      target = ai_population.DEFAULT_TARGET_POPULATION
    end
    target = math.min(ai_population.MAX_POPULATION, math.max(0, math.floor(target)))
    return { enabled = enabled, targetPopulation = target }
  end

  local function admit_request(accountKey, payload)
    local kind = payload.type
    local now = server_now()
    local budget = budgets[accountKey]
    if not budget or now >= budget.resetAt or budget.epoch ~= payload.connectionEpoch then
      budget = { resetAt = now + BUDGET_WINDOW_SECONDS, epoch = payload.connectionEpoch, queued = {} }
      budgets[accountKey] = budget
    end
    local id = payload.operationId
    if id and budget.queued[id] then return false end
    budget[kind] = (budget[kind] or 0) + 1
    if budget[kind] > COMBAT_REQUESTS_PER_SECOND then return false end
    if id then budget.queued[id] = true end
    return true
  end

  -- 所有服务端快照统一在这一出口附加同一份发布清单，避免读档/复活/个人状态推送绕过握手校验。
  local function decorate_snapshot_message(message)
    if type(message) == "table" and message.type == constants.MESSAGE_TYPES.SYNC_SNAPSHOT
      and message.releaseHandshake == nil then
      message.releaseHandshake = instance.releaseHandshake
    end
    return message
  end

  local function send_to_player(player, message)
    if player and instance.remoteEvent and message then
      instance.remoteEvent:FireClient(player, decorate_snapshot_message(message))
    end
    return message
  end

  local function fire_to_account(accountKey, message)
    local player = instance.playersByAccount[accountKey]
    if player and instance.remoteEvent and message then
      instance.remoteEvent:FireClient(player, decorate_snapshot_message(message))
    end
  end

  local pendingHits, pendingClaims, pendingRams = {}, {}, {}
  local simulatedThrough
  local aiFrameSeq = 0
  local activeAiFrameId = nil
  local function next_ai_frame_id()
    aiFrameSeq = aiFrameSeq + 1
    return aiFrameSeq
  end
  local function flush_area(now, checkVersions)
    local changed = area.take_changes(field, simulatedThrough)
    if not changed and not checkVersions then return end
    local hits, claims, rams = pendingHits, pendingClaims, pendingRams
    pendingHits, pendingClaims, pendingRams = {}, {}, {}
    for accountKey in pairs(instance.playersByAccount) do
      local session = session_registry.get_session(registry, accountKey)
      if session and session.state == constants.SESSION_STATE.ACTIVE and session.lastRequestId then
        if changed then
          fire_to_account(accountKey, area.refresh(field, session, now, nil, hits, claims, rams))
        end
        if checkVersions then
          -- 最后一条增量也可能漏收，定期告知接收者自己的两个版本。
          local view = field.views[session.entryId]
          local current = view and view.connectionEpoch == session.connectionEpoch and view.voyageId == session.voyageId
          fire_to_account(accountKey, combat.build_versions(session, current and view.version or 0))
        end
      end
    end
  end

  local function spawned(result, player)
    local session = result.session
    if safe_call(instance.hooks.onSessionSpawned, instance, session, player) == false then
      return session_registry.fail_spawn(registry, session.accountKey, session.voyageId, server_now())
    end
    rankings:enter(session, server_now())
    area.publish_ship(field, session.voyageId, session.shipPosition, session.combat, server_now())
    return result
  end

  function instance:publish_area_object(object)
    return area.publish(self.areaState, object)
  end

  function instance:remove_area_object(id)
    area.remove(self.areaState, id)
  end

  function instance:finish_shot(id, index, impact)
    local finished, hit = area.finish_shot(self.areaState, id, index, impact)
    if finished and self.areaState.objects[id] == nil then
      release_salvo_config(id)
    end
    if hit then
      pendingHits[#pendingHits + 1] = hit
      for i = 2, #(impact.victims or {}) do
        local extra = combat.copy(hit)
        local victim = impact.victims[i]
        extra.targetVoyageId, extra.hp, extra.deathId = victim.targetVoyageId, victim.hp, victim.deathId
        extra.surface, extra.shieldedVoyageId = "ship", nil
        pendingHits[#pendingHits + 1] = extra
      end
    end
    return finished
  end

  local function queue_personal(accountKey, message)
    personalMessages[#personalMessages + 1] = { accountKey = accountKey, message = message }
  end

  function instance:update_combat_state(session, value, defer, now)
    local message = session_registry.update_combat_state(self.registry, session, session.entryId, session.voyageId, value)
    if message then
      area.publish_ship(field, message.voyageId, message.shipPosition, message.combat, now or server_now())
      if defer then
        queue_personal(session.accountKey, message)
      else
        fire_to_account(session.accountKey, message)
      end
    end
    return message
  end

  function instance:respawn(session, spawn, now)
    local previousDeath = session and session.combat and session.combat.death or nil
    local result = session_registry.respawn(registry, session.accountKey, session.entryId, spawn, now, function(nextSession)
      return safe_call(activeHooks.onSessionSpawned, self, nextSession, self.playersByAccount[session.accountKey])
    end)
    if result.action == "spawned" then
      if previousDeath and previousDeath.id then
        pendingDeathTasks[previousDeath.id] = nil
        release_death_config(previousDeath.id)
      end
      if result.previousVoyageId then area.remove(field, result.previousVoyageId) end
      local ship = result.session
      rankings:revive(ship, now)
      area.publish_ship(field, ship.voyageId, ship.shipPosition, ship.combat, now)
      queue_personal(ship.accountKey, result.message)
    end
    return result
  end

  local function publish_ship_update(accountKey, message, now)
    local id = message.voyageId
    if not id then return end
    local previous = field.objects[id]
    if area.publish_ship(field, id, message.shipPosition, message.combat, now or server_now()) then
      local current = field.objects[id]
      if not previous or previous.hullTier ~= current.hullTier or previous.skin ~= current.skin
        or previous.tenKillScaled ~= current.tenKillScaled then
        safe_call(activeHooks.onShipAppearanceChanged, instance, accountKey, id, message.combat)
      end
    end
  end

  function instance:update_kill_state(accountKey, entryId, fields)
    local message = session_registry.update_kill_state(self.registry, accountKey, entryId, fields)
    if not message then return end
    if fields.bountyEarned then rankings.board:confirm_earned_bounty(accountKey, fields.bountyEarned, server_now()) end
    if fields.streak and not combat.is_sunk(message.combat) then
      publish_ship_update(accountKey, message, server_now())
    end
    self:send_message(accountKey, message)
  end

  function instance:apply_production_ai_profile(accountKey, profile)
    local session = registry.sessionsByAccount[accountKey]
    if not session or session.actorKind ~= constants.ACTOR_KINDS.PRODUCTION_AI then
      return false
    end
    if type(profile) ~= "table" or type(profile.growth) ~= "table" then
      return false
    end
    local message, _, newSpeed = session_registry.apply_profile(
      registry,
      accountKey,
      session.entryId,
      profile
    )
    if not message then
      return false
    end
    rankings.board:set_player_level(accountKey, profile.growth.level, server_now())
    if newSpeed then
      safe_call(activeHooks.onShipSpeedChanged, self, session, newSpeed)
    end
    publish_ship_update(accountKey, message)
    return true
  end

  function instance:refresh_production_ai_rankings()
    rankings:flush(self)
    rankings:refresh_overheads(self)
  end

  function instance:submit_production_ai_control(accountKey, fields, now)
    if self.closing then
      return false
    end
    local session = registry.sessionsByAccount[accountKey]
    if not session or session.actorKind ~= constants.ACTOR_KINDS.PRODUCTION_AI then
      return false
    end
    local payload = protocol.build_control_input(fields)
    local valid = protocol.validate_control_input(
      payload,
      accountKey,
      constants.ACTOR_KINDS.PRODUCTION_AI
    )
    if not valid then
      return false
    end
    local sender = {
      accountKey = accountKey,
      playerId = session.playerId,
      displayName = session.displayName,
      actorKind = constants.ACTOR_KINDS.PRODUCTION_AI,
      connectionId = session.connectionId,
    }
    local authorized = session_registry.validate_action_authority(
      registry,
      sender,
      payload.entryId,
      payload.voyageId,
      payload.connectionEpoch
    )
    if not authorized then
      return false
    end
    local view = session_registry.get_session(registry, accountKey)
    if not view or combat.is_sunk(view.combat) or combat.needs_first_choice(view.combat) then
      return false
    end
    if not self:allows_session_actions(accountKey, view.entryId, now or server_now()) then
      return false
    end
    local result = safe_call(activeHooks.onControlInput, self, sender, payload, view)
    if type(result) == "table" and result.accepted == false then
      return false
    end
    return true
  end

  function instance:apply_profile(session, profile)
    local message, diamondsChanged, newSpeed = session_registry.apply_profile(
      self.registry, session.accountKey, session.entryId, profile
    )
    if not message then return end
    if profile.growth then rankings.board:set_player_level(session.accountKey, profile.growth.level, server_now()) end
    if newSpeed then safe_call(activeHooks.onShipSpeedChanged, self, session, newSpeed) end
    publish_ship_update(session.accountKey, message, server_now())
    queue_personal(session.accountKey, message)
    if profile.growth and self.playersByAccount[session.accountKey] then
      safe_call(activeHooks.onGrowthApplied, self, session, profile.growth)
    end
    if diamondsChanged and self.playersByAccount[session.accountKey] then
      safe_call(activeHooks.onDiamondBalanceChanged, self, session)
    end
  end

  local function complete_intent(sender, payload, decision, options)
    local result = session_registry.finish_intent(registry, sender, payload, decision, options)
    if result.message then queue_personal(sender.accountKey, result.message) end
    return result
  end

  local function flush_personal()
    local batch = personalMessages
    personalMessages = {}
    for _, item in ipairs(batch) do
      local session = session_registry.get_session(registry, item.accountKey)
      local msg = item.message
      if session and session.state == constants.SESSION_STATE.ACTIVE and session.entryId == msg.entryId
        and session.voyageId == msg.voyageId and session.connectionEpoch == msg.connectionEpoch then
        fire_to_account(item.accountKey, msg)
      end
    end
  end

  local function begin_repair(requests, sender, payload, now)
    if not instance:allows_session_actions(sender.accountKey, payload.entryId, now) then
      return { action = "rejected", reason = "lease_unavailable" }
    end
    local known, session = session_registry.begin_intent(registry, sender, payload)
    if known then return known end
    if combat.needs_first_choice(session.combat) then
      return complete_intent(sender, payload, { accepted = false, reason = "first_choice_required" })
    end
    requests[#requests + 1] = {
      accountKey = sender.accountKey, operationId = payload.operationId, sender = sender, payload = payload,
    }
  end

  local function claim_pickup(event)
    local session, object = event.session, event.object
    if event.destination then
      safe_call(activeHooks.onShipRelocated, instance, session, event.destination)
      instance:update_ship_pose(session.accountKey, event.destination, session.shipHeadingDeg)
    end
    pendingClaims[#pendingClaims + 1] = {
      id = object.id, item = object.item, batch = object.batch, position = object.position,
      at = event.time, voyageId = session.voyageId,
    }
    if session.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI then
      instance.productionAI:credit_pickup(event)
    elseif loot then
      loot:claim(instance, event)
    end
  end

  local function resolve_battle(now, repairs, frameId)
    local currentFrameId = frameId or activeAiFrameId or next_ai_frame_id()
    local frame = battle.advance(fighting, session_registry.list_active_sessions(registry), field, now, repairs)
    for _, event in ipairs(frame.impacts) do
      local first = event.victims[1]
      if first then
        event.targetVoyageId, event.hp, event.deathId = first.targetVoyageId, first.hp, first.deathId
      end
      instance:finish_shot(event.shot.salvo.id, event.index, event)
      if event.kind == "chest" and field.objects[event.target.id] == event.target then
        area.remove(field, event.target.id)
        safe_call(activeHooks.onChestHit, instance, event.target, event)
      end
    end
    for _, session in ipairs(frame.changes) do
      instance:update_combat_state(session, session.combat, true, now)
    end
    for _, ram in ipairs(frame.rams) do
      if ram.position and ram.firstVoyageId and ram.secondVoyageId then
        pendingRams[#pendingRams + 1] = {
          voyageId = ram.firstVoyageId,
          targetVoyageId = ram.secondVoyageId,
          position = combat.copy(ram.position),
        }
        field.dirty = true
      end
    end
    for _, request in ipairs(repairs) do
      local decision = frame.repairs[request.accountKey][request.operationId]
      request.result = complete_intent(request.sender, request.payload, decision)
    end
    local index = 1
    local claims = frame.pickups or {}
    for _, death in ipairs(frame.sunk) do
      while claims[index] and claims[index].eventOrder < death.eventOrder do
        claim_pickup(claims[index])
        index = index + 1
      end
      local killResult = rankings:sunk(instance, death)
      local victimSession = death.victim
      local victimIsAi = victimSession and victimSession.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI
      if instance.productionAI ~= nil then
        instance.productionAI:on_ship_sunk(victimSession, currentFrameId)
        local attacker = death.attacker and registry.sessionsByAccount[death.attacker] or nil
        if attacker and attacker.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI
          and attacker.entryId == death.attackerEntryId
          and victimSession and attacker.accountKey ~= victimSession.accountKey
          and not death.selfInflicted and death.cause ~= "ram_self" then
          instance.productionAI:credit_kill(attacker.accountKey, killResult, now)
        end
      end
      safe_call(activeHooks.onShipSunk, instance, death)
      local victim = death.victim
      local deathId = victim and victim.combat and victim.combat.death and victim.combat.death.id or nil
      if victimIsAi and instance.effectsByAccount ~= nil then
        instance.effectsByAccount[victim.accountKey] = nil
      end
      if deathId and victim and not victimIsAi then
        track_pending_death(victim.accountKey, victim.entryId, victim.voyageId, deathId, now)
        lock_death_config(deathId, {
          accountKey = victim.accountKey,
          entryId = victim.entryId,
          voyageId = victim.voyageId,
        }, now)
      end
      if victimIsAi then
        if revival then revival:settle_unpersisted_kill(instance, death) end
      elseif revival then
        revival:sunk(instance, death)
      end
    end
    for i = index, #claims do claim_pickup(claims[i]) end
  end

  local AUTO_AIM_REJECT_RETRY_SECONDS = 0.25
  local autoOperationSeq = 0
  local retryBySession = setmetatable({}, { __mode = "k" })

  local function record_auto_shot(session, payload, receipt, now)
    if not instance.autoAimLogEnabled or not receipt then return end
    local log = instance.autoAimLog
    log[#log + 1] = {
      accountKey = session.accountKey, voyageId = session.voyageId,
      operationId = receipt.operationId, weapon = receipt.weapon, target = payload.target,
      accepted = receipt.accepted, reason = receipt.reason, cooldownUntil = receipt.cooldownUntil,
      salvoId = receipt.salvo and receipt.salvo.id, firedAt = receipt.accepted and now or nil,
    }
    if #log > AUTO_AIM_LOG_LIMIT then table.remove(log, 1) end
  end

  local function try_auto_fire(session, weapon, now, candidateIndex, damageable)
    local retries = retryBySession[session]
    if retries and retries[weapon] and now < retries[weapon] then return false end
    local target = auto_aim_rule.select_target(
      fighting, session, weapon, now, candidateIndex, damageable
    )
    if not target then return false end

    autoOperationSeq = autoOperationSeq + 1
    local opId = string.format("%s:auto_aim:%s:%d", session.voyageId, weapon, autoOperationSeq)
    local pos = target.shipPosition
    local payload = combat.build_weapon_intent(session.entryId, session.voyageId, opId, {
      weapon = weapon, aimMode = "drag",
      target = { x = pos.x, y = fighting.scene.sea.y, z = pos.z },
    }, session.connectionEpoch)
    if not payload then return false end
    local result = instance:submit_weapon_intent(session, payload, now, {
      deferSnapshot = true, skipReceiptMessage = true,
    })
    local receipt = result.action == "receipt" and result.message
    record_auto_shot(session, payload, receipt, now)
    if receipt and receipt.accepted then
      if retries then retries[weapon] = nil end
      return true
    end
    retries = retries or {}
    retries[weapon] = now + AUTO_AIM_REJECT_RETRY_SECONDS
    retryBySession[session] = retries
    return false
  end

  local function run_auto_aim(now, manualWeapons)
    if not fighting then return end
    local shooters = {}
    for _, session in pairs(registry.sessionsByAccount) do
      local entitlements = session.entitlements
      if entitlements and entitlements.autoAimOwned and entitlements.autoAimEnabled
        and session.state == constants.SESSION_STATE.ACTIVE and session.shipPosition
        and instance:allows_session_actions(session.accountKey, session.entryId, now) then
        -- 同帧推杆与点炮可能分两步到达。仅在跨出门线时给手动首发留一步。
        local movement = fighting.previous[session.voyageId]
        if manualWeapons[session.accountKey] or not (movement and movement.leftHarbor) then
          shooters[#shooters + 1] = session
        end
      end
    end
    if #shooters == 0 then return end
    table.sort(shooters, function(a, b) return a.accountKey < b.accountKey end)
    local candidates = {}
    for _, session in pairs(registry.sessionsByAccount) do
      candidates[#candidates + 1] = session
    end
    local candidateIndex = auto_aim_rule.build_index(candidates)
    local queued = false
    local damageable = {}
    for _, session in ipairs(shooters) do
      local manual = manualWeapons[session.accountKey]
      local fired = false
      for _, weapon in ipairs(auto_aim_rule.WEAPONS) do
        if not (manual and manual[weapon])
          and try_auto_fire(session, weapon, now, candidateIndex, damageable) then
          fired = true
        end
      end
      if fired then
        local message = session_registry.bump_snapshot(registry, session.accountKey, session.entryId, session.voyageId)
        if message then
          queue_personal(session.accountKey, message)
          queued = true
        end
      end
    end
    -- 同一步的手动回执必须先于含两件武器冷却的快照到达。
    if queued then flush_personal() end
  end

  local function submit_intent(self, sender, payload, now, options)
    now = now or server_now()
    if type(payload) == "table" and not self:allows_session_actions(sender.accountKey, payload.entryId, now) then
      return { action = "rejected", reason = "lease_unavailable" }
    end
    if fighting and type(payload) == "table" and payload.action == "repair" then
      local repairs = {}
      local known = begin_repair(repairs, sender, payload, now)
      if known then return known end
      resolve_battle(now, repairs)
      return repairs[1].result
    end
    local senderSession = registry.sessionsByAccount[sender.accountKey]
    if senderSession and senderSession.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI
      and type(payload) == "table" and payload.action ~= nil then
      local known, aiSession = session_registry.begin_intent(registry, sender, payload, now)
      if known then return known end
      local decision = { accepted = false, reason = "invalid_action" }
      local applied = false
      if payload.action == "choose_skill" and not combat.is_sunk(aiSession.combat) then
        local chosen = self.productionAI:choose_skill(
          sender.accountKey,
          payload.skillId,
          payload.choiceNumber
        )
        if chosen.ok then
          decision = { accepted = true }
          applied = true
        else
          decision = { accepted = false, reason = chosen.reason or "choice_rejected" }
        end
      end
      local result = session_registry.finish_intent(registry, sender, payload, decision)
      if applied and result.action == "receipt" then
        self.productionAI:apply_memory_profile(sender.accountKey)
      end
      return result
    end
    if progression and type(payload) == "table" and progression.handles(payload.action) then
      local known, session = session_registry.begin_intent(registry, sender, payload, now)
      if known then return known end
      local result
      progression:submit(self, session, payload, function(decision)
        local retry
        if not decision.accepted and session.actorKind == constants.ACTOR_KINDS.LOCAL_BOT
          and payload.action == "choose_skill" and payload.operationId == session_registry.bot_first_choice_id(session)
          and (decision.retryable or decision.reason == schema.CANCEL_REASON.LEASE_RENEW_FAILED) then
          local retryBase = sync_retry_interval()
          local currentDeath = session.combat and session.combat.death or nil
          if currentDeath and currentDeath.id then
            retryBase = instance:config_value_for_death(
              currentDeath.id,
              "syncRetryIntervalSeconds",
              retryBase
            )
          end
          retry = { retryAtSeconds = server_now()
            + math.max(retryBase, decision.retryAfterSeconds or 0) }
        end
        result = complete_intent(sender, payload, decision, retry)
      end)
      return result or { action = "pending" }
    end
    local rule = self.hooks.onWeaponIntent
    local result = session_registry.handle_weapon_intent(
      registry, sender, payload, now, rule and function(session, intent, nowSeconds)
        return rule(self, session, intent, nowSeconds)
      end, options
    )
    if result.action == "receipt" and result.message.salvo then
      area.publish(field, result.message.salvo, result.shot)
      lock_salvo_config(result.message.salvo.id, {
        accountKey = sender.accountKey,
        entryId = sender.entryId,
        voyageId = result.message.salvo.voyageId,
        weapon = result.message.salvo.weapon,
      }, now)
    end
    if result.action == "receipt" and payload.type == constants.MESSAGE_TYPES.WEAPON_INTENT
      and result.message and result.message.accepted == true then
      local session = session_registry.get_session(registry, sender.accountKey) or sender
      safe_call(self.hooks.onWeaponAccepted, self, session, sender, result.message, now)
    end
    if result.action == "receipt" and self.playersByAccount[sender.accountKey]
      and not (options and options.skipReceiptMessage == true) then
      queue_personal(sender.accountKey, result.message)
    end
    return result
  end

  function instance:submit_weapon_intent(sender, payload, now, options)
    if self.closing then return { action = "rejected", reason = "server_closing" } end
    return submit_intent(self, sender, payload, now, options)
  end

  local function bind_player_signals(accountKey, player)
    budgets[accountKey] = nil
    disconnect_list(instance.playerConnections[accountKey])
    local conns = {}
    instance.playerConnections[accountKey] = conns

    conns[#conns + 1] = player.CharacterAdded:Connect(function(character)
      if instance.playerConnections[accountKey] ~= conns or (player.Character and player.Character ~= character) then
        return
      end
      local charId = tostring(character)
      local rebind = session_registry.handle_character_rebind(registry, accountKey, charId)
      if rebind.action == "rebind_visual" then
        safe_call(instance.hooks.onCharacterRebind, instance, rebind, player)
      end
    end)

    conns[#conns + 1] = player.LoseClient:Connect(function()
      if instance.playerConnections[accountKey] ~= conns or instance.playersByAccount[accountKey] ~= player then return end
      return instance:lose_client(player)
    end)

    conns[#conns + 1] = player.OnRelay:Connect(function()
      if instance.playerConnections[accountKey] ~= conns or instance.playersByAccount[accountKey] ~= player then return end
      return instance:relay_client(player)
    end)
  end

  function instance:lose_client(player)
    if not player then return { action = "ignored", reason = "missing_player" } end
    local accountKey = tostring(player.UserId)
    if self.playersByAccount[accountKey] ~= player then
      return { action = "ignored", reason = "stale_player" }
    end
    local disc = session_registry.mark_disconnected(registry, accountKey, server_now())
    if disc.action == "disconnected" then
      if revival then revival:connection(instance, disc.session, false) end
      safe_call(self.hooks.onSessionDisconnected, self, disc, player)
    end
    return disc
  end

  local function connect_player_admitted(player, relay, generation)
    if instance.closing then return { action = "rejected", reason = "server_closing" } end
    if retiredPlayers[player] then return { action = "ignored", reason = "stale_player" } end
    if not player then return { action = "ignored", reason = "missing_player" } end
    local accountKey = tostring(player.UserId)
    local previous = instance.playersByAccount[accountKey]
    if relay and previous ~= nil and previous ~= player then return { action = "ignored", reason = "stale_player" } end
    if requireReleaseHandshake and previous ~= nil and previous ~= player then
      retiredPlayers[previous] = true
      instance.verifiedConnections[previous] = nil
    end
    local existing = session_registry.get_session(registry, accountKey)
    local same = not relay and previous == player and existing and existing.state ~= constants.SESSION_STATE.DISCONNECTED
    local connectionId = same and existing.connectionId
      or string.format("%s:conn:%d", runId, generation or instance.connectionSeq)
    instance.playersByAccount[accountKey] = player
    if not same or not instance.playerConnections[accountKey] then
      bind_player_signals(accountKey, player)
    end
    if existing == nil and instance.productionAI ~= nil then
      instance.productionAI:make_room_for_player(server_now(), activeAiFrameId)
    end

    local result = session_registry.register_player(registry, {
      accountKey = accountKey,
      playerId = tostring(player.UserId),
      displayName = player:GetName(),
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = connectionId,
      requiresRecovery = safe_call(instance.hooks.requiresRecovery, accountKey, player) == true,
    }, server_now())
    if result.action == "spawned" then
      result = spawned(result, player)
    elseif result.action == "reconnected" or result.action == "rebound" then
      if result.action == "rebound" then
        safe_call(instance.hooks.onSessionDisconnected, instance, existing, previous)
      elseif revival then
        revival:connection(instance, result.session, true)
      end
      fire_to_account(accountKey, result.message)
    end
    if result.session and result.action ~= "deduplicated" and result.action ~= "spawn_failed" then
      safe_call(instance.hooks.onPlayerJoined, instance, player, result.session)
      if activeHooks.social then activeHooks.social:enter(instance, player, result.session) end
      if activeHooks.history and result.session.recoveryStatus == constants.RECOVERY_STATUS.READY
        and (result.action == "spawned" or result.action == "reconnected" or result.action == "rebound") then
        activeHooks.history:enter(result.session, instance, player)
      end
    end
    if player.Character and not relay then
      local rebind = session_registry.handle_character_rebind(registry, accountKey, tostring(player.Character))
      if rebind.action == "rebind_visual" then
        safe_call(instance.hooks.onCharacterRebind, instance, rebind, player)
      end
    end
    return result
  end

  local function connect_player(player, relay)
    if instance.closing then return { action = "rejected", reason = "server_closing" } end
    if retiredPlayers[player] then return { action = "ignored", reason = "stale_player" } end
    if not player then return { action = "ignored", reason = "missing_player" } end
    local accountKey = tostring(player.UserId)
    local previous = instance.playersByAccount[accountKey]
    if relay and previous ~= nil and previous ~= player then return { action = "ignored", reason = "stale_player" } end
    if requireReleaseHandshake and previous ~= nil and previous ~= player then
      return { action = "ignored", reason = "bound_to_other_player" }
    end
    if not requireReleaseHandshake then
      instance.connectionSeq = instance.connectionSeq + 1
      return connect_player_admitted(player, relay, instance.connectionSeq)
    end
    local existingPending = instance.pendingConnections[accountKey]
    if not relay and existingPending and existingPending.player == player and existingPending.verified == true
      and instance.verifiedConnections[player] == existingPending.generation then
      return { action = "already_verified", accountKey = accountKey, generation = existingPending.generation }
    end
    if existingPending and existingPending.player == player and existingPending.verified ~= true and not relay then
      return { action = "pending_release_verification", accountKey = accountKey }
    end
    instance.connectionSeq = instance.connectionSeq + 1
    local generation = instance.connectionSeq
    instance.verifiedConnections[player] = nil
    instance.pendingConnections[accountKey] = {
      accountKey = accountKey,
      player = player,
      relay = relay,
      generation = generation,
      verified = false,
    }
    return { action = "pending_release_verification", accountKey = accountKey }
  end

  local function admit_verified_player(player, owner)
    local target = owner or instance
    local accountKey = tostring(player.UserId)
    local pending = target.pendingConnections[accountKey]
    if not pending or pending.player ~= player or pending.verified == true then
      return nil
    end
    local result = connect_player_admitted(player, pending.relay == true, pending.generation)
    pending.verified = true
    target.verifiedConnections[player] = pending.generation
    return result
  end

  local function is_verified_connection(player)
    if not requireReleaseHandshake then return true end
    local accountKey = tostring(player.UserId)
    local pending = instance.pendingConnections[accountKey]
    local generation = instance.verifiedConnections[player]
    return pending ~= nil and pending.player == player and pending.verified == true
      and generation == pending.generation and instance.playersByAccount[accountKey] == player
  end

  function instance.relay_client(_, player)
    return connect_player(player, true)
  end

  local function handle_player_added(player)
    return connect_player(player, false)
  end

  function instance.prepare_leave(_, session)
    local finishDeath, prerequisite
    if revival then finishDeath, prerequisite = revival:prepare_leave(session) end
    local finishLoot = loot and loot:prepare_leave(session)
    local finishActivity = activeHooks.social and activeHooks.social:prepare_leave(session)
    local finishHistory = activeHooks.history and activeHooks.history:prepare_leave(session)
    local finishers = {}
    if finishDeath then finishers[#finishers + 1] = finishDeath end
    if finishLoot then finishers[#finishers + 1] = finishLoot end
    if finishActivity then finishers[#finishers + 1] = finishActivity end
    if finishHistory then finishers[#finishers + 1] = finishHistory end
    if #finishers == 0 then return nil, prerequisite end
    return function(now)
      local firstResult = nil
      for _, finish in ipairs(finishers) do
        local result = finish(now)
        if firstResult == nil and result ~= nil then
          firstResult = result
        end
      end
      return firstResult
    end, prerequisite
  end

  local function cleanup_session(accountKey, player)
    local session = session_registry.get_session(registry, accountKey)
    local productionAi = session and session.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI
    local realPlayer = session and session.actorKind == constants.ACTOR_KINDS.PLAYER
    local beforeRelease, prerequisite
    if session and not productionAi then beforeRelease, prerequisite = instance:prepare_leave(session) end
    local cleanup = session_registry.leave_session(registry, accountKey, server_now())
    if cleanup.action == "cleanup_ship" then
      rankings:leave(accountKey, productionAi)
      if activeHooks.social and not productionAi then activeHooks.social:leave(accountKey) end
      area.leave(field, cleanup.entryId, cleanup.voyageId)
      if instance.effectsByAccount ~= nil then
        instance.effectsByAccount[accountKey] = nil
      end
      cleanup.beforeRelease, cleanup.prerequisite = beforeRelease, prerequisite
      safe_call(instance.hooks.onSessionCleanup, instance, cleanup, player)
      cleanup.beforeRelease, cleanup.prerequisite = nil, nil
    end
    sweep_config_locks()
    if realPlayer and instance.productionAI ~= nil and not instance.closing then
      instance.productionAI:on_real_player_left(server_now(), activeAiFrameId)
    end
    return cleanup
  end

  local function unbind_player(player)
    if not player then
      return
    end
    local accountKey = tostring(player.UserId)
    local boundSession = session_registry.get_session(registry, accountKey)
    local boundEntryId = boundSession and boundSession.entryId or nil
    local pending = instance.pendingConnections[accountKey]
    if pending and pending.player == player then
      instance.pendingConnections[accountKey] = nil
    end
    instance.verifiedConnections[player] = nil
    if instance.playersByAccount[accountKey] ~= player then return end
    disconnect_list(instance.playerConnections[accountKey])
    instance.playerConnections[accountKey] = nil
    instance.playersByAccount[accountKey] = nil
    budgets[accountKey] = nil
    cleanup_session(accountKey, player)
    safe_call(activeHooks.onPlayerUnbound, instance, accountKey, boundEntryId, player)
  end

  local function handle_player_removing(player)
    if player then
      -- 平台移除事件按玩家归属通知清理；即使已离场解绑或仍处挂起状态也要释放配额与宿主资源。
      safe_call(instance.hooks.onPlayerRemoving, instance, player)
    end
    unbind_player(player)
  end

  function instance:retire_entry(accountKey, entryId)
    local session = session_registry.get_session(registry, accountKey)
    if not session or session.entryId ~= entryId or session.recoveryStatus ~= constants.RECOVERY_STATUS.READY then
      return
    end
    local player = self.playersByAccount[accountKey]
    if player then
      retiredPlayers[player] = true
      unbind_player(player)
    else
      cleanup_session(accountKey)
    end
  end

  local function reject_sync_request(player, payload, reason, detail)
    local requestId = type(payload) == "table" and type(payload.requestId) == "string"
      and payload.requestId or ""
    if player and instance.remoteEvent then
      instance.remoteEvent:FireClient(player, protocol.build_sync_rejected(requestId, reason, detail))
    end
  end

  local function dispatch_client_message(player, payload)
    local stats = instance.syncStats
    if not player or retiredPlayers[player] then return end
    local payloadType = type(payload) == "table" and payload.type or nil
    local peerHandshake = type(payload) == "table" and payload.releaseHandshake or nil
    local isSyncRequest = payloadType == constants.MESSAGE_TYPES.SYNC_REQUEST
    local accountKey = tostring(player.UserId)

    -- 严格模式先做完整外层协议校验，坏头/缺请求号/身份不符不得产生入场或恢复副作用。
    if isSyncRequest then
      local validRequest, protocolReason = protocol.validate_sync_request(
        payload, accountKey, constants.ACTOR_KINDS.PLAYER
      )
      if not validRequest then
        reject_sync_request(player, payload, protocolReason)
        return
      end
    end

    if requireReleaseHandshake and not isSyncRequest and not is_verified_connection(player) then
      return
    end

    local bound = instance.playersByAccount[accountKey]
    if bound ~= player then
      -- 首包可以比 PlayerAdded 早；同账号新 Player 只有携带合法握手且平台当前归属它时才能原子顶替旧绑定。
      if not isSyncRequest or not playersService
        or playersService:GetPlayerByUserId(accountKey) ~= player then return end
    end

    if peerHandshake ~= nil or (requireReleaseHandshake and isSyncRequest) then
      local verdict = instance:verify_peer_release(peerHandshake)
      if not verdict.ok then
        if isSyncRequest then
          local rejectedPending = instance.pendingConnections[accountKey]
          if rejectedPending and rejectedPending.player == player then
            rejectedPending.verified = false
          end
          instance.verifiedConnections[player] = nil
        end
        safe_call(instance.hooks.onReleaseRejected, instance, player, verdict, payload)
        if isSyncRequest and type(payload.requestId) == "string"
          and #payload.requestId > 0 then
          send_to_player(
            player,
            protocol.build_sync_rejected(payload.requestId, "release_mismatch", verdict.reason)
          )
        end
        return
      end
    end

    if requireReleaseHandshake and isSyncRequest then
      local pending = instance.pendingConnections[accountKey]
      if not pending or pending.player ~= player then
        instance.connectionSeq = instance.connectionSeq + 1
        pending = {
          accountKey = accountKey,
          player = player,
          relay = false,
          generation = instance.connectionSeq,
          verified = false,
        }
        instance.pendingConnections[accountKey] = pending
      end
      if not is_verified_connection(player) then
        admit_verified_player(player)
      end
    end
    if requireReleaseHandshake and not is_verified_connection(player) then
      return
    end

        payload = protocol.normalize_request(payload)
        local sender = {
          accountKey = accountKey,
          playerId = tostring(player.UserId),
          displayName = player:GetName(),
          actorKind = constants.ACTOR_KINDS.PLAYER,
          connectionId = "remote:" .. accountKey,
          requiresRecovery = safe_call(instance.hooks.requiresRecovery, accountKey, player) == true,
        }
        if type(payload) == "table" and payload.type == constants.MESSAGE_TYPES.AREA_REQUEST then
          stats.areas = stats.areas + 1
          local session = session_registry.get_session(registry, accountKey)
          if session and session.state == constants.SESSION_STATE.ACTIVE and combat.valid_area_request(payload)
            and session.entryId == payload.entryId and session.voyageId == payload.voyageId
            and session.connectionEpoch == payload.connectionEpoch and admit_request(accountKey, payload) then
            stats.requestId = payload.requestId
            rankings:refresh_overheads(instance)
            fire_to_account(accountKey, area.refresh(field, session, server_now(), payload))
          end
          return
        end
        if type(payload) == "table" and (payload.type == constants.MESSAGE_TYPES.WEAPON_INTENT
          or payload.type == constants.MESSAGE_TYPES.SHIP_ACTION) then
          if payload.type == constants.MESSAGE_TYPES.WEAPON_INTENT then stats.weapons = stats.weapons + 1 end
          local known = session_registry.check_weapon_intent(registry, sender, payload)
          if known then
            fire_to_account(accountKey, known.message)
            return
          end
          if not admit_request(accountKey, payload) then return end
          stats.operationId = payload.operationId
          weaponQueue[#weaponQueue + 1] = { sender = sender, payload = combat.copy(payload) }
          return
        end

        if type(payload) == "table" and payload.type == constants.MESSAGE_TYPES.CONTROL_INPUT then
          local okMsg = protocol.validate_control_input(payload, accountKey, constants.ACTOR_KINDS.PLAYER)
          if not okMsg then
            return
          end
          local okAuth = session_registry.validate_action_authority(
            registry, sender, payload.entryId, payload.voyageId, payload.connectionEpoch
          )
          if not okAuth then
            return
          end
          local session = session_registry.get_session(registry, accountKey)
          if not combat.is_sunk(session.combat) and not combat.needs_first_choice(session.combat)
            and instance:allows_session_actions(accountKey, session.entryId, server_now()) then
            safe_call(instance.hooks.onControlInput, instance, sender, payload, session)
          end
          return
        end

        if type(payload) == "table" and (payload.type == constants.MESSAGE_TYPES.STATS_REQUEST
          or payload.type == constants.MESSAGE_TYPES.ACTIVITY_REQUEST) then
          local session = registry.sessionsByAccount[accountKey]
          if not sea.valid_request(payload, session) or session.state ~= constants.SESSION_STATE.ACTIVE
            or not admit_request(accountKey, payload) then return end
          if payload.type == constants.MESSAGE_TYPES.ACTIVITY_REQUEST then
            if activeHooks.social then activeHooks.social:request(instance, session, payload) end
            return
          end
          rankings:request(instance, session, payload)
          if payload.mode == "history" and activeHooks.history then
            activeHooks.history:request(instance, session, payload)
          end
          return
        end

        if type(payload) == "table" and payload.type ~= constants.MESSAGE_TYPES.SYNC_REQUEST then
          local handled = safe_call(instance.hooks.onCustomMessage, instance, sender, payload, player)
          if handled == true then
            return
          end
        end

        local previous = session_registry.get_session(registry, accountKey)
        local result = session_registry.handle_sync_request(registry, sender, payload, server_now())
        if result.action == "snapshot" and result.session then
          if not bound or bound ~= player
            or (previous and previous.state == constants.SESSION_STATE.DISCONNECTED) then
            instance.playersByAccount[accountKey] = player
            bind_player_signals(accountKey, player)
          end
          if not previous then
            if result.session.voyageId then
              result = spawned(result, player)
            elseif result.session.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING then
              safe_call(instance.hooks.onPlayerJoined, instance, player, result.session)
            end
          else
            if revival and previous.state == constants.SESSION_STATE.DISCONNECTED then
              revival:connection(instance, result.session, true)
            end
            if result.retryRecovery == true then
              safe_call(instance.hooks.onPlayerJoined, instance, player, result.session)
            end
          end
        end
        if result.message then
          send_to_player(player, result.message)
          if result.action == "snapshot" and result.session then
            if activeHooks.social then activeHooks.social:enter(instance, player, result.session) end
            safe_call(
              instance.hooks.onSyncSnapshotSent,
              instance,
              accountKey,
              result.session,
              result.message,
              player
            )
          end
        end
    safe_call(activeHooks.onSafePoint, instance, server_now())
  end

  function instance:handle_client_message(player, payload)
    if self ~= instance then return nil end
    return dispatch_client_message(player, payload)
  end

  -- 1) 先在 ReplicatedStorage 创建或复用同名 RemoteEvent 并绑定接收
  local remote = host_utils.resolve_server_remote_event(constants.REMOTE_EVENT_NAME)
  instance.remoteEvent = remote
  if remote then
    instance.serviceConnections[#instance.serviceConnections + 1] = remote.OnServerEvent:Connect(
      function(player, payload)
        dispatch_client_message(player, payload)
      end
    )
    instance.syncStats.listeners = instance.syncStats.listeners + 1
  end

  -- 2) 预留平台商品回调注册位置（在 RemoteEvent 之后、PlayerAdded 之前）
  safe_call(instance.hooks.onRegisterPlatformCallbacks, instance)
  if activeHooks.social then activeHooks.social:listen(instance) end

  -- 3) 注册玩家加入与离开事件
  if playersService then
    instance.serviceConnections[#instance.serviceConnections + 1] = playersService.PlayerAdded:Connect(handle_player_added)
    instance.serviceConnections[#instance.serviceConnections + 1] = playersService.PlayerRemoving:Connect(handle_player_removing)

    -- 4) 用 GetPlayers() 按 UserId 确定性顺序补齐已在线玩家并由 session_registry 去重
    local existingPlayers = host_utils.iter_players_sorted(playersService)
    for index = 1, #existingPlayers do
      handle_player_added(existingPlayers[index])
    end
  end

  local function process_batch()
    simulatedThrough = server_now()
    activeAiFrameId = next_ai_frame_id()
    local batch = weaponQueue
    weaponQueue = {}
    safe_call(activeHooks.onPostSimulation, instance, simulatedThrough)
    if fighting then
      local repairs = {}
      for _, item in ipairs(batch) do
        if item.payload.action == "repair" then begin_repair(repairs, item.sender, item.payload, simulatedThrough) end
      end
      if loot then loot:retry(instance, simulatedThrough) end
      resolve_battle(simulatedThrough, repairs, activeAiFrameId)
    end
    local manualWeapons = {}
    local submit = instance.closing and submit_intent or instance.submit_weapon_intent
    for _, item in ipairs(batch) do
      if not fighting or item.payload.action ~= "repair" then
        local result = submit(instance, item.sender, item.payload, simulatedThrough)
        if item.payload.weapon and result and result.action == "receipt"
          and result.message and result.message.accepted == true then
          manualWeapons[item.sender.accountKey] = manualWeapons[item.sender.accountKey] or {}
          manualWeapons[item.sender.accountKey][item.payload.weapon] = true
        end
      end
    end
    if not instance.closing then run_auto_aim(simulatedThrough, manualWeapons) end
    if revival then revival:step(instance, simulatedThrough) end
    if instance.productionAI and not instance.closing then
      instance.productionAI:step(simulatedThrough, { frameId = activeAiFrameId })
    end
    activeAiFrameId = nil
    sweep_config_locks()
    safe_call(activeHooks.onSafePoint, instance, simulatedThrough)
  end

  function instance:begin_shutdown()
    if self.closing then return self.shutdownLedger end
    self.closing = true
    safe_call(self.hooks.onShutdown, self)
    self:stop()
    if #weaponQueue > 0 then process_batch() end
    local now = server_now()
    local tasks, seen = {}, {}
    local function add_task(task)
      if task.taskId and not seen[task.taskId] then
        seen[task.taskId] = true
        tasks[#tasks + 1] = task
      end
    end
    local function session_for_voyage(voyageId)
      for _, session in pairs(registry.sessionsByAccount) do
        if session.voyageId == voyageId then
          return session.accountKey, session.entryId
        end
      end
      return nil, nil
    end
    local salvoIds = {}
    for id, object in pairs(field.objects) do
      if type(object) == "table" and object.kind == "salvo" then
        salvoIds[#salvoIds + 1] = id
      end
    end
    table.sort(salvoIds)
    for _, salvoId in ipairs(salvoIds) do
      local object = field.objects[salvoId]
      local accountKey, entryId = session_for_voyage(object.voyageId)
      area.remove(field, salvoId)
      release_salvo_config(salvoId)
      add_task({
        taskId = "salvo:" .. salvoId,
        kind = "salvo",
        salvoId = salvoId,
        voyageId = object.voyageId,
        accountKey = accountKey,
        entryId = entryId,
        status = "cancelled",
        reason = "shutdown_cancelled",
        acceptedAtSeconds = object.firedAt,
        finishedAtSeconds = now,
      })
    end
    local deathIds = {}
    for deathId in pairs(pendingDeathTasks) do
      deathIds[#deathIds + 1] = deathId
    end
    table.sort(deathIds)
    for _, deathId in ipairs(deathIds) do
      local record = pendingDeathTasks[deathId]
      local persisted, evidence, persistence = pending_death_persistence(record, deathId)
      local task = {
        taskId = record.taskId,
        kind = "pending_death",
        deathId = deathId,
        accountKey = record.accountKey,
        entryId = record.entryId,
        voyageId = record.voyageId,
        acceptedAtSeconds = record.acceptedAtSeconds,
        persistence = persistence,
        evidence = evidence,
      }
      if persisted then
        task.status = "succeeded"
        task.reason = "persisted"
        task.finishedAtSeconds = now
      elseif persistence == "local_snapshot" then
        task.status = "pending_review"
        task.reason = "local_snapshot_not_persistent"
        task.finishedAtSeconds = now
      else
        task.status = "in_flight"
        task.reason = "persistence_pending"
      end
      add_task(task)
    end
    local cancelled = 0
    for _, task in ipairs(tasks) do
      if task.status == "cancelled" then cancelled = cancelled + 1 end
    end
    self.shutdownLedger = {
      tasks = tasks,
      totalTasks = #tasks,
      cancelled = cancelled,
      reason = "shutdown_cancelled",
    }
    return self.shutdownLedger
  end

  function instance:finalize_shutdown_ledger(outcomes, nowSeconds)
    local ledger = self.shutdownLedger
    if not ledger then return nil end
    local now = type(nowSeconds) == "number" and nowSeconds or server_now()
    for _, task in ipairs(ledger.tasks) do
      if task.kind == "pending_death" and task.persistence == "local_snapshot" then
        task.status = "pending_review"
        task.reason = "local_snapshot_not_persistent"
        task.evidence = "local_snapshot_not_persistent"
        if task.finishedAtSeconds == nil then
          task.finishedAtSeconds = now
        end
      elseif task.kind == "pending_death" and task.status == "in_flight" then
        local persisted, evidence, persistence = pending_death_persistence(task, task.deathId)
        task.persistence = persistence
        task.evidence = evidence
        if persistence == "local_snapshot" then
          task.status = "pending_review"
          task.reason = "local_snapshot_not_persistent"
          task.evidence = "local_snapshot_not_persistent"
        elseif persisted then
          task.status = "succeeded"
          task.reason = "persisted"
        else
          local key = tostring(task.accountKey or "") .. ":" .. tostring(task.entryId or "")
          local outcome = type(outcomes) == "table" and outcomes[key] or nil
          local status = outcome and outcome.status or "timed_out"
          local reason = outcome and outcome.reason or nil
          if status == "cancelled" then
            task.status = "cancelled"
            task.reason = reason or "shutdown_cancelled"
          elseif status == "pending_review" or status == "pendingReview" then
            task.status = "pending_review"
            task.reason = reason or "pending_review"
          elseif status == "timed_out" or status == "timedOut" then
            task.status = "timed_out"
            task.reason = reason or "shutdown_timeout"
          else
            task.status = "pending_review"
            task.reason = "death_persistence_unconfirmed"
          end
        end
        task.finishedAtSeconds = now
      end
    end
    return ledger
  end

  if runService and runService.PostSimulation then
    instance.serviceConnections[#instance.serviceConnections + 1] = runService.PostSimulation:Connect(process_batch)
  end

  if runService and runService.Heartbeat then
    local nextCheck = server_now() + sync_retry_interval()
    instance.serviceConnections[#instance.serviceConnections + 1] = runService.Heartbeat:Connect(function()
      local now = server_now()
      local due = now >= nextCheck
      if due then
        nextCheck = now + sync_retry_interval()
        local waiting = session_registry.waiting_recovery(registry)
        if waiting then instance:complete_recovery(waiting) end
      end
      flush_personal()
      rankings:flush(instance)
      if activeHooks.history then activeHooks.history:step(instance, now) end
      if due and activeHooks.social then activeHooks.social:step(instance, now) end
      flush_area(now, due)
      safe_call(activeHooks.onSafePoint, instance, now)
    end)
  end

  if runService and runService.PreSimulation then
    instance.serviceConnections[#instance.serviceConnections + 1] = runService.PreSimulation:Connect(
      function(deltaTimeSim)
        safe_call(instance.hooks.onSimulationStep, instance, deltaTimeSim)
      end
    )
  end

  function instance:complete_recovery(accountKey, profileData)
    local result = session_registry.complete_recovery(self.registry, accountKey, profileData, server_now())
    local player = self.playersByAccount[accountKey]
    if result.action == "pending_death" then rankings:enter(result.session, server_now()) end
    if revival and result.action == "pending_death" then
      local pendingDeath = result.session and result.session.combat and result.session.combat.death or nil
      if pendingDeath and pendingDeath.id then
        track_pending_death(
          result.session.accountKey,
          result.session.entryId,
          result.session.voyageId,
          pendingDeath.id,
          server_now()
        )
        lock_death_config(pendingDeath.id, {
          accountKey = result.session.accountKey,
          entryId = result.session.entryId,
          voyageId = result.session.voyageId,
        }, server_now())
      end
      revival:recover(self, result.session, profileData)
    end
    if result.action == "spawned" then
      result = spawned(result, player)
      local session = result.session
      if progression and result.action == "spawned" then progression:reconcile_kills(self, session) end
      if progression and session.actorKind == constants.ACTOR_KINDS.LOCAL_BOT
        and result.action == "spawned" and combat.needs_first_choice(session.combat) then
        local first = session_registry.build_bot_first_choice(session)
        self:submit_weapon_intent(session, first)
      end
    end
    if result.message then
      fire_to_account(accountKey, result.message)
    end
    if result.action == "spawned" or result.action == "pending_death" or result.action == "updated" then
      if activeHooks.history then
        activeHooks.history:enter(result.session, self, self.playersByAccount[accountKey])
      end
    end
    if result.action == "spawned" or result.action == "pending_death" then
      if activeHooks.social then activeHooks.social:enter(self, player, result.session) end
    end
    sweep_config_locks()
    safe_call(activeHooks.onSafePoint, self, server_now())
    return result
  end

  function instance:fail_recovery(accountKey)
    local result = session_registry.fail_recovery(self.registry, accountKey, server_now())
    if result.message then
      fire_to_account(accountKey, result.message)
    end
    return result
  end

  function instance:send_snapshot(accountKey, requestId)
    local msg = session_registry.build_snapshot_for(self.registry, accountKey, requestId)
    if msg then
      fire_to_account(accountKey, msg)
    end
    return msg
  end

  function instance:send_message(accountKey, message)
    local player = self.playersByAccount[accountKey]
    if player and self.remoteEvent and message then
      self.remoteEvent:FireClient(player, decorate_snapshot_message(message))
    end
    return message
  end

  function instance:update_ship_pose(accountKey, position, headingDeg)
    local message = session_registry.update_ship_pose(self.registry, accountKey, position, headingDeg)
    if message then area.move_ship(field, message.voyageId, position) end
    return message
  end

  function instance:register_bot(botParams)
    if self.closing then return { action = "rejected", reason = "server_closing" } end
    if self.testGates.localBotEnabled ~= true then
      local reason = self.testGates.reason or "test_disabled"
      if hostIdentity == "unknown" then
        reason = "host_identity_unknown"
      elseif hostIdentity ~= "studio" then
        reason = "not_studio"
      end
      return {
        action = "rejected",
        reason = reason,
      }
    end
    local result = session_registry.register_player(self.registry, {
      accountKey = botParams.accountKey,
      playerId = botParams.playerId or botParams.accountKey,
      displayName = botParams.displayName or botParams.playerId or botParams.accountKey,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      connectionId = botParams.connectionId or ("bot:" .. tostring(botParams.accountKey)),
      requiresRecovery = botParams.requiresRecovery == true,
      entitlements = botParams.entitlements,
    }, server_now())
    if result.action == "spawned" then
      result = spawned(result, nil)
    end
    return result
  end

  function instance.remove_bot(_, accountKey)
    return cleanup_session(accountKey, nil)
  end

  function instance:register_production_ai(params)
    if self.closing then
      return { action = "rejected", reason = "server_closing" }
    end
    if type(params) ~= "table" or type(params.accountKey) ~= "string" then
      return { action = "rejected", reason = "invalid_payload" }
    end
    local accountKey = params.accountKey
    local result = session_registry.register_player(self.registry, {
      accountKey = accountKey,
      playerId = params.playerId or accountKey,
      displayName = params.displayName or params.playerId or accountKey,
      actorKind = constants.ACTOR_KINDS.PRODUCTION_AI,
      connectionId = "production_ai:" .. accountKey,
      requiresRecovery = false,
      entitlements = {
        autoAimOwned = false,
        autoAimEnabled = false,
        diamondBalance = 0,
      },
    }, server_now())
    if result.action ~= "spawned" then
      return result
    end
    if type(params.profile) == "table" then
      local message = session_registry.apply_profile(
        self.registry,
        accountKey,
        result.session.entryId,
        params.profile
      )
      result.session = session_registry.get_session(self.registry, accountKey)
      result.message = message or result.message
    end
    result = spawned(result, nil)
    if result.action ~= "spawned" then
      cleanup_session(accountKey, nil)
    end
    return result
  end

  function instance:retire_production_ai(accountKey, reason, _now)
    local session = session_registry.get_session(self.registry, accountKey)
    if not session or session.actorKind ~= constants.ACTOR_KINDS.PRODUCTION_AI then
      return { action = "ignored", accountKey = accountKey, reason = reason }
    end
    local previousDeath = session.combat and session.combat.death or nil
    if previousDeath and previousDeath.id then
      pendingDeathTasks[previousDeath.id] = nil
      release_death_config(previousDeath.id)
    end
    if self.effectsByAccount ~= nil then
      self.effectsByAccount[accountKey] = nil
    end
    local cleanup = cleanup_session(accountKey, nil)
    cleanup.reason = reason
    return cleanup
  end

  function instance:stop()
    if self.stopped then return end
    self.stopped = true
    if self.productionAI ~= nil then
      self.productionAI:retire_all("runtime_stop", server_now())
    end
    if activeHooks.social then activeHooks.social:stop() end
    if activeHooks.history then activeHooks.history:stop(self) end
    for salvoId in pairs(self.salvoConfigLocks) do
      release_salvo_config(salvoId)
    end
    for deathId in pairs(self.deathConfigLocks) do
      release_death_config(deathId)
    end
    disconnect_list(self.serviceConnections)
    for accountKey, conns in pairs(self.playerConnections) do
      disconnect_list(conns)
      self.playerConnections[accountKey] = nil
    end
    safe_call(activeHooks.onStop, self)
  end

  return instance
end

return runtime
