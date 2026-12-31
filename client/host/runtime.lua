-- 客户端引擎薄装配层：先注册 RemoteEvent 监听再请求本人快照，场景/角色/网络独立就绪。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local release_manifest = require("common.domain.release_manifest")
local sync_client = require("client.rules.sync_client")

local runtime = {}

local REMOTE_WAIT_TIMEOUT_SECONDS = 2

local function safe_call(fn, ...)
  if type(fn) == "function" then
    return fn(...)
  end
  return nil
end

local function resolve_client_remote_event(eventName)
  local okSvc, replicatedStorage = pcall(function()
    return game:GetService("ReplicatedStorage")
  end)
  if okSvc and replicatedStorage then
    if type(replicatedStorage.FindFirstChild) == "function" then
      local existing = replicatedStorage:FindFirstChild(eventName)
      if existing then
        return existing
      end
    end
    if type(replicatedStorage.WaitForChild) == "function" then
      local okWait, waited = pcall(replicatedStorage.WaitForChild, replicatedStorage, eventName, REMOTE_WAIT_TIMEOUT_SECONDS)
      if okWait and waited then
        return waited
      end
    end
    local created = game:CreateUnit("RemoteEvent", {
      Name = eventName,
      Parent = replicatedStorage,
    })
    if created then
      return created
    end
  end
  if type(RemoteEvent) == "table" and type(RemoteEvent.New) == "function" then
    return RemoteEvent.New(eventName)
  end
  return nil
end

local function disconnect_list(connections)
  if not connections then
    return
  end
  for i = #connections, 1, -1 do
    local conn = connections[i]
    if conn and conn.Disconnect then
      conn:Disconnect()
    end
    connections[i] = nil
  end
end

function runtime.start(hooks)
  local activeHooks = type(hooks) == "table" and hooks or {}
  local playersService = game:GetService("Players")
  local runService = game:GetService("RunService")

  local playSessionId = game:GenerateGUID()
  local runId = "cli-" .. game:GenerateGUID()
  local banner = protocol.build_runtime_banner({
    side = constants.SIDES.CLIENT,
    playSessionId = playSessionId,
    runId = runId,
  })
  local releaseHandshake = type(activeHooks.releaseHandshake) == "table" and activeHooks.releaseHandshake or nil
  local strictRelease = releaseHandshake ~= nil or activeHooks.requireReleaseHandshake == true
  if strictRelease and releaseHandshake == nil then
    releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
  end
  local releaseGate
  if releaseHandshake ~= nil then
    banner.releaseManifest = release_manifest.get_versions()
    for key, value in pairs(releaseHandshake.versions or {}) do
      banner.releaseManifest[key] = value
    end
    banner.releaseFingerprint = releaseHandshake.fingerprint
    banner.releaseHandshake = releaseHandshake
    releaseGate = {
      ok = not strictRelease,
      verified = false,
      reason = strictRelease and "awaiting_server_handshake" or nil,
      mismatches = {},
      mode = strictRelease and "strict" or "compat",
    }
  else
    releaseGate = {
      ok = true,
      verified = false,
      reason = nil,
      mismatches = {},
      mode = "compat",
    }
  end
  print(protocol.format_runtime_banner(banner))

  local syncState = sync_client.new({ runId = runId })
  local instance = {
    side = constants.SIDES.CLIENT,
    banner = banner,
    releaseHandshake = releaseHandshake,
    releaseGate = releaseGate,
    syncState = syncState,
    syncStats = { listeners = 0, weapons = 0, areas = 0 },
    hooks = activeHooks,
    remoteEvent = nil,
    currentCharacter = nil,
    elapsedSeconds = 0,
    connections = {},
    stopped = false,
  }

  function instance:stop()
    if self.stopped then return end
    self.stopped = true
    disconnect_list(self.connections)
    safe_call(self.hooks.onStop, self)
  end

  -- 首个快照可在 FireServer 内同步回送，订阅入口必须先于首包就绪。
  function instance:send_message(message)
    if self.releaseHandshake ~= nil and type(message) == "table"
      and message.type == constants.MESSAGE_TYPES.SYNC_REQUEST then
      message.releaseHandshake = self.releaseHandshake
    end
    if self.remoteEvent and message then
      self.remoteEvent:FireServer(message)
    end
    return message
  end

  function instance:verify_peer_release(peer, payload, options)
    if self.releaseHandshake == nil then
      return { ok = true, reason = nil, mismatches = {} }
    end
    local verdict = release_manifest.verify(self.releaseHandshake, peer)
    local mismatches = {}
    for index = 1, #(verdict.mismatches or {}) do
      mismatches[index] = verdict.mismatches[index]
    end
    if type(payload) == "table" then
      if payload.protocolVersion ~= constants.PROTOCOL_VERSION then
        mismatches[#mismatches + 1] = {
          kind = "protocol",
          localValue = constants.PROTOCOL_VERSION,
          peerValue = payload.protocolVersion,
        }
      end
      if payload.buildTag ~= constants.BUILD_TAG then
        mismatches[#mismatches + 1] = {
          kind = "build",
          localValue = constants.BUILD_TAG,
          peerValue = payload.buildTag,
        }
      end
    end
    if #mismatches > 0 then
      verdict.ok = false
      verdict.reason = verdict.reason or release_manifest.REASONS.RELEASE_MISMATCH
      verdict.mismatches = mismatches
    end
    self.releaseGate.ok = verdict.ok == true
    self.releaseGate.verified = verdict.ok == true
    self.releaseGate.reason = verdict.reason
    self.releaseGate.mismatches = verdict.mismatches or {}
    self.releaseGate.peerFingerprint = verdict.peerFingerprint
    local stopOnFailure = not (type(options) == "table" and options.stopOnFailure == false)
    if not verdict.ok and stopOnFailure then
      self:stop()
    end
    return verdict
  end

  function instance:_fail_release(verdict)
    local gate = self.releaseGate
    if type(verdict) == "table" then
      gate.ok = verdict.ok == true
      gate.verified = verdict.ok == true
      gate.reason = verdict.reason
      gate.mismatches = verdict.mismatches or {}
      gate.peerFingerprint = verdict.peerFingerprint
    end
    print(string.format(
      "[%s] client release_rejected reason=%s",
      banner.repository,
      tostring(gate.reason)
    ))
    self:stop()
  end

  local function dispatch_presentation_if_needed(bindInfo)
    if bindInfo and bindInfo.action == "bind_presentation" then
      safe_call(instance.hooks.onBindPresentation, instance, bindInfo, instance.currentCharacter)
    end
  end

  -- 1) 先从 ReplicatedStorage 获取或挂载同名 RemoteEvent 并注册接收监听
  local remote = resolve_client_remote_event(constants.REMOTE_EVENT_NAME)
  instance.remoteEvent = remote
  if remote then
    local stats = instance.syncStats
    instance.connections[#instance.connections + 1] = remote.OnClientEvent:Connect(function(payload)
      -- 在去重之前记录实际抵达次数，探针可以识别同名通道的重复回调。
      if type(payload) == "table" and payload.type == constants.MESSAGE_TYPES.WEAPON_RECEIPT then
        stats.weapons = stats.weapons + 1
        stats.operationId = payload.operationId
      elseif type(payload) == "table" and payload.type == constants.MESSAGE_TYPES.AREA_SNAPSHOT then
        stats.areas = stats.areas + 1
        stats.requestId = payload.requestId
      end
      local messageOptions = nil
      if instance.releaseHandshake ~= nil then
        messageOptions = {
          verify_snapshot = function(snapshotPayload)
            return instance:verify_peer_release(
              snapshotPayload.releaseHandshake,
              snapshotPayload,
              { stopOnFailure = false }
            )
          end,
        }
      end
      local res = sync_client.handle_server_message(syncState, payload, instance.elapsedSeconds, messageOptions)
      if res.action == "release_rejected" then
        instance:_fail_release(res.verdict)
        return
      end
      if res.action == "unhandled" then
        safe_call(instance.hooks.onCustomMessage, instance, payload)
        return
      end
      if res.receipt then
        stats.reason = res.receipt.reason
        safe_call(instance.hooks.onWeaponReceipt, instance, res.receipt)
      end
      if res.action == "applied" then
        if res.shouldRequestArea then
          instance:send_message(sync_client.request_area(syncState, instance.elapsedSeconds).message)
        end
        safe_call(instance.hooks.onSnapshotApplied, instance, res.snapshot)
        safe_call(instance.hooks.onSyncStatusChanged, instance, syncState.recoveryStatus, res.snapshot)
        if res.shouldBindPresentation then
          dispatch_presentation_if_needed({
            action = "bind_presentation",
            entryId = res.snapshot.entryId,
            voyageId = res.snapshot.voyageId,
            characterId = syncState.characterId,
            shipPosition = res.snapshot.shipPosition,
            shipHeadingDeg = res.snapshot.shipHeadingDeg,
          })
        end
      elseif res.action == "area_applied" then
        if res.hits and #res.hits > 0 then
          for index, hit in ipairs(res.hits) do
            safe_call(instance.hooks.onAreaChanged, instance, res.area.objects, hit, index == 1, index == #res.hits)
          end
        else
          safe_call(instance.hooks.onAreaChanged, instance, res.area.objects, nil, true, true)
        end
        if res.rams and #res.rams > 0 then
          safe_call(instance.hooks.onAreaRam, instance, res.rams)
        end
        for _, claim in ipairs(res.claims or {}) do
          safe_call(instance.hooks.onPickupClaim, instance, claim)
        end
      elseif res.message then
        instance:send_message(res.message)
      elseif res.action == "rejected" then
        if res.reason == release_manifest.REASONS.RELEASE_MISMATCH
          or res.reason == release_manifest.REASONS.INVALID_HANDSHAKE
          or res.reason == release_manifest.REASONS.MISSING_RELEASE_HANDSHAKE then
          instance.releaseGate.ok = false
          instance.releaseGate.verified = false
          instance.releaseGate.reason = res.reason
          instance.releaseGate.mismatches = {}
          instance:_fail_release(nil)
          return
        end
        print(string.format(
          "[%s] client sync_rejected reason=%s",
          banner.repository,
          tostring(res.reason)
        ))
        safe_call(instance.hooks.onSyncStatusChanged, instance, syncState.recoveryStatus, res)
      end
    end)

    stats.listeners = stats.listeners + 1
    -- 2) 监听就绪后再发送本人快照请求（不阻塞于场景或角色）
    sync_client.set_network_ready(syncState, true)
    local started = sync_client.start_sync(syncState, instance.elapsedSeconds)
    if started.action == "send_sync_request" then
      instance:send_message(started.message)
      if instance.stopped then return instance end
      safe_call(instance.hooks.onSyncStatusChanged, instance, syncState.recoveryStatus, started)
    end
  end

  -- 3) 独立判定场景就绪
  if game.IsLoaded and game:IsLoaded() then
    dispatch_presentation_if_needed(sync_client.set_scene_ready(syncState, true))
  elseif game.Loaded then
    instance.connections[#instance.connections + 1] = game.Loaded:Connect(function()
      dispatch_presentation_if_needed(sync_client.set_scene_ready(syncState, true))
    end)
  end

  -- 4) 独立判定角色就绪与重建（仅重挂角色、外观与相机，不重建船）
  local localPlayer = playersService and playersService.LocalPlayer or nil
  if localPlayer then
    if localPlayer.Character then
      instance.currentCharacter = localPlayer.Character
      dispatch_presentation_if_needed(
        sync_client.set_character_ready(syncState, true, tostring(localPlayer.Character))
      )
    end
    instance.connections[#instance.connections + 1] = localPlayer.CharacterAdded:Connect(function(character)
      if instance.stopped or (localPlayer.Character and localPlayer.Character ~= character) then return end
      instance.currentCharacter = character
      dispatch_presentation_if_needed(
        sync_client.set_character_ready(syncState, true, tostring(character))
      )
    end)
    instance.connections[#instance.connections + 1] = localPlayer.CharacterRemoving:Connect(function(character)
      if character ~= instance.currentCharacter then return end
      instance.currentCharacter = nil
      sync_client.set_character_ready(syncState, false, nil)
      safe_call(instance.hooks.onCharacterRemoving, instance)
    end)
  end

  -- 5) 心跳驱动首包补发与超时判定
  if runService and runService.Heartbeat then
    instance.connections[#instance.connections + 1] = runService.Heartbeat:Connect(function(deltaTime)
      if instance.stopped then return end
      instance.elapsedSeconds = instance.elapsedSeconds + (tonumber(deltaTime) or 0)
      local step = sync_client.tick(syncState, instance.elapsedSeconds)
      if step.message then
        instance:send_message(step.message)
      elseif step.action == "weapon_timed_out" then
        safe_call(instance.hooks.onWeaponTimeout, instance, step.operationId)
      elseif step.action == "area_timed_out" then
        safe_call(instance.hooks.onAreaTimeout, instance)
      elseif step.action == "sync_timed_out" then
        print(string.format(
          "[%s] client sync_timed_out request=%s retries=%d",
          banner.repository,
          tostring(step.requestId),
          tonumber(step.retriesUsed) or 0
        ))
        safe_call(instance.hooks.onSyncStatusChanged, instance, syncState.recoveryStatus, step)
      end
      safe_call(instance.hooks.onHeartbeat, instance, deltaTime, instance.elapsedSeconds)
    end)
  end

  function instance:retry_sync()
    local res = sync_client.retry_sync(self.syncState, self.elapsedSeconds)
    if res.action == "send_sync_request" then
      instance:send_message(res.message)
      safe_call(self.hooks.onSyncStatusChanged, self, self.syncState.recoveryStatus, res)
    end
    return res
  end

  function instance:send_weapon_intent(intent)
    local result = sync_client.weapon_intent(self.syncState, intent, self.elapsedSeconds)
    if result.message then safe_call(self.hooks.onPlayInput, self) end
    instance:send_message(result.message)
    return result.message, result.reason
  end

  function instance:send_ship_action(intent)
    local result = sync_client.ship_action(self.syncState, intent, self.elapsedSeconds)
    instance:send_message(result.message)
    return result.message, result.reason
  end

  function instance:send_control_input(inputFields)
    local msg = protocol.build_control_input(inputFields)
    if not msg.isStop and msg.throttle > 0 then safe_call(self.hooks.onPlayInput, self) end
    return self:send_message(msg)
  end

  return instance
end

return runtime
