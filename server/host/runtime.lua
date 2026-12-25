-- 服务端引擎薄装配层：严格按「建 RemoteEvent 并绑定接收 → 平台回调 → 玩家加入/离开 → GetPlayers 补齐」启动。
local constants = require("common.m0.constants")
local protocol = require("common.m0.protocol")
local host_utils = require("server.host.host_utils")
local session_registry = require("server.rules.session_registry")

local runtime = {}
local safe_call = host_utils.safe_call
local disconnect_list = host_utils.disconnect_list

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

function runtime.start(hooks)
  local activeHooks = type(hooks) == "table" and hooks or {}
  local world = game:GetService("World")
  local playersService = game:GetService("Players")
  local runService = game:GetService("RunService")
  local isStudio = runService ~= nil
    and type(runService.IsStudio) == "function"
    and runService:IsStudio() == true

  local jobId = game.JobId
  local playSessionId = (type(jobId) == "string" and #jobId > 0) and jobId or game:GenerateGUID()
  local runId = "srv-" .. game:GenerateGUID()
  local banner = protocol.build_runtime_banner({
    side = constants.SIDES.SERVER,
    playSessionId = playSessionId,
    runId = runId,
  })
  print(protocol.format_runtime_banner(banner))

  local spawnPoints = read_spawn_points(world)
  local registry = session_registry.new({
    runId = runId,
    spawnPoints = spawnPoints,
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
    registry = registry,
    hooks = activeHooks,
    playersByAccount = {},
    playerConnections = {},
    serviceConnections = {},
    remoteEvent = nil,
    connectionSeq = 0,
  }

  local function server_now()
    return host_utils.server_now(world)
  end

  local function fire_to_account(accountKey, message)
    local player = instance.playersByAccount[accountKey]
    if player and instance.remoteEvent and message then
      instance.remoteEvent:FireClient(player, message)
    end
  end

  local function bind_player_signals(accountKey, player)
    disconnect_list(instance.playerConnections[accountKey])
    local conns = {}
    instance.playerConnections[accountKey] = conns

    conns[#conns + 1] = player.CharacterAdded:Connect(function(character)
      local charId = tostring(character)
      local rebind = session_registry.handle_character_rebind(registry, accountKey, charId)
      if rebind.action == "rebind_visual" then
        safe_call(instance.hooks.onCharacterRebind, instance, rebind, player)
      end
    end)

    conns[#conns + 1] = player.LoseClient:Connect(function()
      local disc = session_registry.mark_disconnected(registry, accountKey, server_now())
      if disc.action == "disconnected" then
        safe_call(instance.hooks.onSessionDisconnected, instance, disc, player)
      end
    end)

    conns[#conns + 1] = player.OnRelay:Connect(function()
      instance.connectionSeq = instance.connectionSeq + 1
      local result = session_registry.register_player(registry, {
        accountKey = accountKey,
        displayName = player:GetName(),
        actorKind = constants.ACTOR_KINDS.PLAYER,
        connectionId = string.format("%s:conn:%d", runId, instance.connectionSeq),
        requiresRecovery = false,
      }, server_now())
      if result.message then
        fire_to_account(accountKey, result.message)
      end
    end)
  end

  local function handle_player_added(player)
    if not player then
      return
    end
    local accountKey = tostring(player.UserId)
    local alreadyBoundPlayer = instance.playersByAccount[accountKey]
    local isSameConnection = alreadyBoundPlayer == player
    local existingSession = session_registry.get_session(registry, accountKey)
    local connectionId
    if isSameConnection and existingSession then
      connectionId = existingSession.connectionId
    else
      instance.connectionSeq = instance.connectionSeq + 1
      connectionId = string.format("%s:conn:%d", runId, instance.connectionSeq)
    end

    instance.playersByAccount[accountKey] = player
    if not isSameConnection or not instance.playerConnections[accountKey] then
      bind_player_signals(accountKey, player)
    end

    local needsRecovery = safe_call(instance.hooks.requiresRecovery, accountKey, player) == true
    local result = session_registry.register_player(registry, {
      accountKey = accountKey,
      displayName = player:GetName(),
      actorKind = constants.ACTOR_KINDS.PLAYER,
      connectionId = connectionId,
      requiresRecovery = needsRecovery,
    }, server_now())

    if result.action == "spawned" then
      safe_call(instance.hooks.onSessionSpawned, instance, result.session, player)
      safe_call(instance.hooks.onPlayerJoined, instance, player, result.session)
    elseif result.action == "recovering" or result.action == "reconnected" then
      safe_call(instance.hooks.onPlayerJoined, instance, player, result.session)
    end

    if player.Character then
      local rebind = session_registry.handle_character_rebind(registry, accountKey, tostring(player.Character))
      if rebind.action == "rebind_visual" then
        safe_call(instance.hooks.onCharacterRebind, instance, rebind, player)
      end
    end
  end

  local function handle_player_removing(player)
    if not player then
      return
    end
    local accountKey = tostring(player.UserId)
    disconnect_list(instance.playerConnections[accountKey])
    instance.playerConnections[accountKey] = nil
    if instance.playersByAccount[accountKey] == player then
      instance.playersByAccount[accountKey] = nil
    end

    local cleanup = session_registry.leave_session(registry, accountKey, server_now())
    if cleanup.action == "cleanup_ship" then
      safe_call(instance.hooks.onSessionCleanup, instance, cleanup, player)
    end
  end

  -- 1) 先在 ReplicatedStorage 创建或复用同名 RemoteEvent 并绑定接收
  local remote = host_utils.resolve_server_remote_event(constants.REMOTE_EVENT_NAME)
  instance.remoteEvent = remote
  if remote then
    instance.serviceConnections[#instance.serviceConnections + 1] = remote.OnServerEvent:Connect(
      function(player, payload)
        if not player then
          return
        end
        local accountKey = tostring(player.UserId)
        local sender = {
          accountKey = accountKey,
          displayName = player:GetName(),
          actorKind = constants.ACTOR_KINDS.PLAYER,
          connectionId = "remote:" .. accountKey,
          requiresRecovery = safe_call(instance.hooks.requiresRecovery, accountKey, player) == true,
        }
        instance.playersByAccount[accountKey] = player

        if type(payload) == "table" and payload.type == constants.MESSAGE_TYPES.CONTROL_INPUT then
          local okMsg = protocol.validate_control_input(payload, accountKey, constants.ACTOR_KINDS.PLAYER)
          if not okMsg then
            return
          end
          local okAuth = session_registry.validate_action_authority(
            registry, sender, payload.entryId, payload.voyageId
          )
          if not okAuth then
            return
          end
          safe_call(instance.hooks.onControlInput, instance, sender, payload, session_registry.get_session(registry, accountKey))
          return
        end

        if type(payload) == "table" and payload.type ~= constants.MESSAGE_TYPES.SYNC_REQUEST then
          local handled = safe_call(instance.hooks.onCustomMessage, instance, sender, payload, player)
          if handled == true then
            return
          end
        end

        local hadSession = session_registry.get_session(registry, accountKey) ~= nil
        local result = session_registry.handle_sync_request(registry, sender, payload, server_now())
        if result.action == "snapshot" and result.session then
          if not hadSession then
            if result.session.voyageId then
              safe_call(instance.hooks.onSessionSpawned, instance, result.session, player)
            elseif result.session.recoveryStatus == constants.RECOVERY_STATUS.RECOVERING then
              safe_call(instance.hooks.onPlayerJoined, instance, player, result.session)
            end
          elseif result.retryRecovery == true then
            safe_call(instance.hooks.onPlayerJoined, instance, player, result.session)
          end
        end
        if result.message then
          remote:FireClient(player, result.message)
          if result.action == "snapshot" and result.session then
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
      end
    )
  end

  -- 2) 预留平台商品回调注册位置（在 RemoteEvent 之后、PlayerAdded 之前）
  safe_call(instance.hooks.onRegisterPlatformCallbacks, instance)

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
    if result.action == "spawned" then
      safe_call(self.hooks.onSessionSpawned, self, result.session, player)
    end
    if result.message then
      fire_to_account(accountKey, result.message)
    end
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
      self.remoteEvent:FireClient(player, message)
    end
    return message
  end

  function instance:update_ship_pose(accountKey, position, headingDeg)
    return session_registry.update_ship_pose(self.registry, accountKey, position, headingDeg)
  end

  function instance:register_bot(botParams)
    if not isStudio then
      return {
        action = "rejected",
        reason = "not_studio",
      }
    end
    local result = session_registry.register_player(self.registry, {
      accountKey = botParams.accountKey,
      displayName = botParams.displayName or botParams.accountKey,
      actorKind = constants.ACTOR_KINDS.LOCAL_BOT,
      connectionId = botParams.connectionId or ("bot:" .. tostring(botParams.accountKey)),
      requiresRecovery = botParams.requiresRecovery == true,
      entitlements = botParams.entitlements,
    }, server_now())
    if result.action == "spawned" then
      safe_call(self.hooks.onSessionSpawned, self, result.session, nil)
    end
    return result
  end

  function instance:remove_bot(accountKey)
    local cleanup = session_registry.leave_session(self.registry, accountKey, server_now())
    if cleanup.action == "cleanup_ship" then
      safe_call(self.hooks.onSessionCleanup, self, cleanup, nil)
    end
    return cleanup
  end

  function instance:stop()
    disconnect_list(self.serviceConnections)
    for accountKey, conns in pairs(self.playerConnections) do
      disconnect_list(conns)
      self.playerConnections[accountKey] = nil
    end
  end

  return instance
end

return runtime
