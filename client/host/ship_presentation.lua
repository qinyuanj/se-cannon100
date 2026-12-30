-- 客户端船体外观挂接、角色/相机绑定与操控输入采集薄装配层。
-- 不变式：客户端仅观察服务端权威船体位姿，不修改权威船体；外观与权威碰撞完全解耦；
-- 角色晚到或重建时只重挂角色与相机，不重建船也不重置输入序号。
local constants = require("common.core.constants")
local manifest = require("common.assets.migrated_manifest")
local combat_protocol = require("common.protocol.combat_protocol")
local input_mapper = require("client.rules.input_mapper")
-- 上游镜像由仓库清单校验，EmmyLua 工作区忽略了整个 common/packages。
---@diagnostic disable-next-line: unresolved-require
local spoke = require("common.packages.spoke.api")
local weapon_controls = require("client.host.weapon_controls")
local ship_appearance_resolver = require("client.rules.ship_appearance_resolver")

local ship_presentation = {}

local CAMERA_FOLLOW_DISTANCE_METERS = 24
local CAMERA_FOLLOW_OFFSET_Y_METERS = 6
local VISUAL_SCALE_EPSILON = 1e-5

local function disable_visual_collision(unit)
  if unit.CanCollide ~= nil then
    unit.CanCollide = false
  end
  if unit.CanQuery ~= nil then
    unit.CanQuery = false
  end
  if unit.CanTouch ~= nil then
    unit.CanTouch = false
  end
  if unit.PhysicsActive ~= nil then
    unit.PhysicsActive = false
  end
end

local function restore_visual_scale(part, scale)
  local actual = part.Scale
  local errorMax = math.max(math.abs(actual.x - scale.x), math.abs(actual.y - scale.y), math.abs(actual.z - scale.z))
  if errorMax < VISUAL_SCALE_EPSILON then
    return
  end
  for _, child in ipairs(part:GetChildren()) do
    if not child:IsA("PresetLink") then
      return
    end
  end

  -- ScaleTo 会把部分 WorldUnit 的 Z 轴钳成 X 轴，连镜像符号也会丢失。
  local visual = game:CreateUnit("RenderUnit", {
    Name = part.Name,
    Parent = part.Parent,
    CFrame = part:GetPivot(),
    Scale = scale,
    RenderMeshId = part.RenderMeshId,
    SkinId = part.SkinId,
    ModelColor1 = part.ModelColor1,
    ModelColor2 = part.ModelColor2,
    ModelColor3 = part.ModelColor3,
    ModelColor4 = part.ModelColor4,
    ModelAlpha = part.ModelAlpha,
    ModelVisible = part.ModelVisible,
    CastShadow = part.CastShadow,
  })
  if visual then
    part:Destroy()
  end
end

local function prepare_visual(root, scale)
  disable_visual_collision(root)
  local descendants = root.GetDescendants and root:GetDescendants() or {}
  for _, part in ipairs(descendants) do
    disable_visual_collision(part)
  end
  if not scale or scale <= 0 then
    return
  end
  if root.ScaleTo then
    local ratio = scale / (root.Scale or 1)
    if ratio == 1 then
      return
    end
    local targetScales = {}
    for index, part in ipairs(descendants) do
      if part.PhysicsActive ~= nil and part.RenderMeshId and part.SkinId then
        local v = part.Scale
        targetScales[index] = Vector3.New(v.x * ratio, v.y * ratio, v.z * ratio)
      end
    end
    root:ScaleTo(scale)
    for index, part in ipairs(descendants) do
      if targetScales[index] then
        restore_visual_scale(part, targetScales[index])
      end
    end
  elseif root.SetScale then
    root:SetScale(Vector3.New(scale, scale, scale))
  end
end

local function destroy_unit_safely(unit)
  if unit and unit.Destroy then
    unit:Destroy()
  end
end

-- 已绑定船体仍在同一世界层级内时直接复用，避免每个心跳递归查找全部后代。
local function still_in_world(unit, world, targetName)
  if not unit or unit.Name ~= targetName then
    return false
  end
  if type(unit.IsDescendantOf) == "function" then
    local ok, inside = pcall(unit.IsDescendantOf, unit, world)
    return ok and inside == true
  end
  local parent = unit.Parent
  while parent do
    if parent == world then return true end
    parent = parent.Parent
  end
  return false
end

function ship_presentation.find_authoritative_ship(world, voyageId, boundUnit)
  if not world or type(voyageId) ~= "string" or #voyageId == 0 then
    return nil
  end
  local targetName = constants.SHIP_UNIT_NAME_PREFIX .. voyageId
  if still_in_world(boundUnit, world, targetName) then
    return boundUnit
  end
  if world.FindFirstChild then
    return world:FindFirstChild(targetName, true)
  end
  if world.GetDescendants then
    local descendants = world:GetDescendants() or {}
    for index = 1, #descendants do
      local unit = descendants[index]
      if unit and unit.Name == targetName then
        return unit
      end
    end
  end
  return nil
end

local function read_active_camera(cameraService, world)
  if cameraService then
    if cameraService.LiveCamera then
      return cameraService.LiveCamera
    end
    if cameraService.MainCamera then
      return cameraService.MainCamera
    end
  end
  if world and world.CurrentCamera then
    return world.CurrentCamera
  end
  return nil
end

function ship_presentation.create_simplified_hull_adapter(options)
  local opts = type(options) == "table" and options or {}
  local deckOffset = ship_appearance_resolver.resolve_deck_offset(opts)
  return {
    id = opts.id or ship_appearance_resolver.DEFAULT_ADAPTER_ID,
    adapterKind = ship_appearance_resolver.ADAPTER_KINDS.SIMPLIFIED_HULL,
    scaleMultiplier = tonumber(opts.scaleMultiplier) or 1,
    deckOffset = deckOffset,
    muzzleOffset = opts.muzzleOffset,
    attach = function(shipRootUnit, context)
      return {
        adapterId = opts.id or ship_appearance_resolver.DEFAULT_ADAPTER_ID,
        shipRootUnit = shipRootUnit,
        voyageId = context and context.voyageId or nil,
      }
    end,
    detach = function(_handle, _shipRootUnit)
      -- 简化船体直接复用了服务端权威船体网格，解绑时不得销毁 shipRootUnit
    end,
  }
end

function ship_presentation.create_preset_appearance_adapter(presetUri, options)
  local opts = type(options) == "table" and options or {}
  local offset = opts.localOffset or { x = 0, y = 0, z = 0 }
  local localYawDeg = tonumber(opts.localYawDeg) or 0
  local uniformScale = tonumber(opts.scale)
  local deckOffset = ship_appearance_resolver.resolve_deck_offset(opts)

  return {
    id = opts.id or ("preset:" .. tostring(presetUri)),
    adapterKind = ship_appearance_resolver.ADAPTER_KINDS.PRESET,
    scaleMultiplier = tonumber(opts.scaleMultiplier) or 1,
    presetUri = presetUri,
    deckOffset = deckOffset,
    muzzleOffset = opts.muzzleOffset,
    attach = function(shipRootUnit, context)
      if not shipRootUnit or not shipRootUnit.GetPivot or type(presetUri) ~= "string" or #presetUri == 0 then
        return nil
      end
      local root = context and context.preparedRoot
      if not root then
        local assetService = game:GetService("AssetService")
        if not assetService or not assetService.LoadUnitAssetByData then return nil end
        -- 普通加载保留制作场景的子件世界坐标，而 ModelUnit 的初始枢轴在原点。
        local units = assetService:LoadUnitAssetByData(presetUri, { Position = Vector3.New(0, 0, 0) })
        root = type(units) == "table" and units[1] or nil
        if not root or not root.PivotTo then
          destroy_unit_safely(root)
          return nil
        end
        prepare_visual(root, uniformScale)
      end

      root.Parent = shipRootUnit
      local localPivot = CFrame.New(offset.x or 0, offset.y or 0, offset.z or 0)
        * CFrame.FromEulerAnglesYXZ(0, math.rad(localYawDeg), 0)
      local shipPivot = shipRootUnit:GetPivot()
      root:PivotTo(shipPivot * localPivot)
      local hullVisible = shipRootUnit.ModelVisible
      shipRootUnit.ModelVisible = false

      return {
        adapterId = opts.id or ("preset:" .. tostring(presetUri)),
        presetUri = presetUri,
        rootUnit = root,
        localPivot = localPivot,
        shipPivot = shipPivot,
        hullVisible = hullVisible,
        voyageId = context and context.voyageId or nil,
      }
    end,
    -- ModelUnit 无 ModelBindParent。父子层级管理销毁，移动时单独更新模型枢轴。
    follow = function(handle, shipPivot)
      local previous = handle.shipPivot
      if previous == shipPivot then
        return
      end
      if previous and type(shipPivot.FuzzyEq) == "function" and shipPivot:FuzzyEq(previous, 0) then
        handle.shipPivot = shipPivot
        return
      end
      handle.rootUnit:PivotTo(shipPivot * handle.localPivot)
      handle.shipPivot = shipPivot
    end,
    detach = function(handle, shipRootUnit, staging)
      if not handle then
        return
      end
      local root = handle.rootUnit
      if shipRootUnit then
        shipRootUnit.ModelVisible = handle.hullVisible
      end
      if staging and root.Parent == shipRootUnit then
        -- #93 七阶 242 个后代脱离世界再挂入耗时约 50 ms，同一世界内换父与挪位约 1 ms。
        root.Parent = staging.parent
        root:PivotTo(staging.pivot)
      else
        destroy_unit_safely(root)
        root = nil
      end
      return root
    end,
  }
end

function ship_presentation.create_adapter_from_plan(plan)
  if type(plan) == "table"
    and plan.adapterKind == ship_appearance_resolver.ADAPTER_KINDS.PRESET
    and type(plan.presetUri) == "string"
    and #plan.presetUri > 0 then
    return ship_presentation.create_preset_appearance_adapter(plan.presetUri, {
      id = plan.adapterId,
      localOffset = plan.localOffset,
      localYawDeg = plan.localYawDeg,
      scale = plan.scale,
      scaleMultiplier = plan.scaleMultiplier,
      deckOffset = plan.deckOffset,
      muzzleOffset = plan.muzzleOffset,
    })
  end

  return ship_presentation.create_simplified_hull_adapter({
    id = type(plan) == "table" and plan.adapterId or nil,
    scaleMultiplier = type(plan) == "table" and plan.scaleMultiplier or nil,
    deckOffset = type(plan) == "table" and plan.deckOffset or nil,
    muzzleOffset = type(plan) == "table" and plan.muzzleOffset or nil,
  })
end

function ship_presentation.create_manifest_appearance_adapter(options)
  local opts = type(options) == "table" and options or {}
  local plan = ship_appearance_resolver.resolve({
    shipKey = opts.shipKey,
    fallbackShipKey = opts.fallbackShipKey,
    tenKillScaled = opts.tenKillScaled,
    manifest = opts.manifest,
    forceSimplified = opts.forceSimplified == true,
    simplifiedReason = opts.simplifiedReason,
  })
  return ship_presentation.create_adapter_from_plan(plan), plan
end

local function resolve_snapshot_ship_keys(snapshot)
  local combat = type(snapshot) == "table" and type(snapshot.combat) == "table" and snapshot.combat or nil
  if not combat then
    return nil
  end
  local tier = combat.hullTier
  local hasTier = type(tier) == "number" and tier % 1 == 0 and tier >= 1
  local skin = combat.skin
  local hasSkin = type(skin) == "string" and #skin > 0
  if not hasTier and not hasSkin then
    return nil
  end
  local baseKey = "ship_lv" .. tostring(hasTier and tier or 1)
  return hasSkin and skin or baseKey, baseKey
end

function ship_presentation.create(options)
  local opts = type(options) == "table" and options or {}
  local world = game:GetService("World")
  local cameraService = game:GetService("CameraService")
  local userInputService = game:GetService("UserInputService")

  local mapper = input_mapper.new({
    deadzone = opts.deadzone,
    keepAliveSeconds = opts.keepAliveSeconds,
  })

  local initialAdapter = opts.appearanceAdapter
  local initialPlan
  if not initialAdapter then
    if type(opts.appearancePlan) == "table" then
      initialAdapter = ship_presentation.create_adapter_from_plan(opts.appearancePlan)
      initialPlan = opts.appearancePlan
    else
      initialAdapter, initialPlan = ship_presentation.create_manifest_appearance_adapter({
        shipKey = opts.shipKey,
        fallbackShipKey = opts.fallbackShipKey,
        tenKillScaled = opts.tenKillScaled,
        manifest = opts.manifest,
      })
    end
  end

  local state = {
    mapper = mapper,
    appearanceAdapter = initialAdapter,
    requestedAppearanceAdapter = initialAdapter,
    requestedShipKey = initialPlan and initialPlan.requestedKey or opts.shipKey,
    fallbackShipKey = opts.fallbackShipKey
      or (initialPlan and initialPlan.resolvedKey)
      or opts.shipKey,
    manifest = opts.manifest,
    tenKillScaled = opts.tenKillScaled,
    manualAppearance = opts.appearanceAdapter ~= nil or opts.appearancePlan ~= nil,
    appearanceHandle = nil,
    appearanceFallback = false,
    boundEntryId = nil,
    boundVoyageId = nil,
    targetEntryId = nil,
    targetVoyageId = nil,
    shipUnit = nil,
    character = nil,
    controllable = false,
    pendingShipLookup = false,
  }

  local weapons
  local function destroy_weapons()
    if weapons then
      weapons:Destroy()
      weapons = nil
    end
  end

  local function detach_current_appearance()
    if state.appearanceHandle and state.appearanceAdapter and state.appearanceAdapter.detach then
      state.appearanceAdapter.detach(state.appearanceHandle, state.shipUnit)
    end
    state.appearanceHandle = nil
  end

  local function detach_ship()
    if state.ancestryConnection then
      state.ancestryConnection:Disconnect()
      state.ancestryConnection = nil
    end
    destroy_weapons()
    detach_current_appearance()
    local camera = read_active_camera(cameraService, world)
    if state.shipUnit and camera and camera.TrackingUnit == state.shipUnit then
      camera.TrackingUnit = state.character
    end
    state.shipUnit = nil
    state.boundEntryId = nil
    state.boundVoyageId = nil
  end

  local function release_ship()
    detach_ship()
    input_mapper.unbind_ship(state.mapper)
    state.targetEntryId = nil
    state.targetVoyageId = nil
    state.pendingShipLookup = false
    state.controllable = false
  end

  local function target_ship(entryId, voyageId)
    if state.targetVoyageId == voyageId and state.targetEntryId == entryId then return end
    detach_ship()
    state.targetEntryId = entryId
    state.targetVoyageId = voyageId
    state.pendingShipLookup = true
    state.controllable = false
    input_mapper.bind_ship(state.mapper, entryId, voyageId)
  end

  local function attach_current_appearance()
    if not state.shipUnit or not state.appearanceAdapter or not state.appearanceAdapter.attach then
      return
    end
    local context = {
      entryId = state.boundEntryId,
      voyageId = state.boundVoyageId,
      appearanceId = state.appearanceAdapter.id,
    }
    local handle = state.appearanceAdapter.attach(state.shipUnit, context)
    if not handle
      and state.appearanceAdapter.adapterKind == ship_appearance_resolver.ADAPTER_KINDS.PRESET then
      local fallbackAdapter = ship_presentation.create_manifest_appearance_adapter({
        shipKey = state.fallbackShipKey or state.requestedShipKey,
        fallbackShipKey = state.fallbackShipKey,
        tenKillScaled = state.tenKillScaled,
        manifest = state.manifest,
        forceSimplified = true,
        simplifiedReason = "preset_attach_failed",
      })
      state.appearanceAdapter = fallbackAdapter
      state.appearanceFallback = true
      context.appearanceId = fallbackAdapter.id
      handle = fallbackAdapter.attach(state.shipUnit, context)
    end
    state.appearanceHandle = handle
  end

  local function attach_camera_to_ship(shipUnit)
    local camera = read_active_camera(cameraService, world)
    if not camera or not shipUnit then
      return
    end
    if Enums and Enums.CameraMode and Enums.CameraMode.FOLLOW then
      camera.Mode = Enums.CameraMode.FOLLOW
    end
    camera.TrackingUnit = shipUnit
    camera.Distance = CAMERA_FOLLOW_DISTANCE_METERS
    if camera.FollowBehaviour then
      camera.FollowBehaviour.WorldOffset = Vector3.New(0, CAMERA_FOLLOW_OFFSET_Y_METERS, 0)
    end
  end

  local function sync_ship_pose(shipUnit)
    local shipPivot = shipUnit:GetPivot()
    local adapter = state.appearanceAdapter
    if state.appearanceHandle and adapter.follow then
      adapter.follow(state.appearanceHandle, shipPivot)
    end
    local character = state.character
    if not character then
      return
    end
    local deckOffset = ship_appearance_resolver.resolve_deck_offset(adapter)
    local deckPivot = shipPivot * CFrame.New(deckOffset.x, deckOffset.y, deckOffset.z)
    if character.PivotTo then
      character:PivotTo(deckPivot)
    else
      character.Position = deckPivot.Position
    end
  end

  local function create_snapshot_adapter(shipKey, baseKey)
    local adapter, plan = ship_presentation.create_manifest_appearance_adapter({
      shipKey = shipKey,
      fallbackShipKey = baseKey,
      manifest = state.manifest,
      tenKillScaled = state.tenKillScaled,
    })
    if plan.adapterKind ~= ship_appearance_resolver.ADAPTER_KINDS.PRESET and shipKey ~= baseKey then
      adapter, plan = ship_presentation.create_manifest_appearance_adapter({
        shipKey = baseKey,
        manifest = state.manifest,
        tenKillScaled = state.tenKillScaled,
      })
    end
    return adapter, plan
  end

  local function sync_snapshot_appearance(snapshot)
    if state.manualAppearance then
      return
    end
    local shipKey, baseKey = resolve_snapshot_ship_keys(snapshot)
    if not shipKey then
      return
    end
    local scaled = manifest.ten_kill_scaled(snapshot.combat.streak)
    local scaleChanged = scaled ~= (state.tenKillScaled == true)
    state.tenKillScaled = scaled
    local adapter, plan = create_snapshot_adapter(shipKey, baseKey)
    local requested = state.requestedAppearanceAdapter
    if not scaleChanged and requested and requested.id == adapter.id then
      return
    end

    local boundToTarget = state.shipUnit ~= nil
      and state.boundVoyageId == state.targetVoyageId
      and state.boundEntryId == state.targetEntryId
    detach_current_appearance()
    state.appearanceAdapter = adapter
    state.appearanceFallback = false
    state.requestedAppearanceAdapter = adapter
    state.requestedShipKey = plan.requestedKey or shipKey
    state.fallbackShipKey = baseKey
    if boundToTarget then
      attach_current_appearance()
      sync_ship_pose(state.shipUnit)
    end
  end

  local function try_resolve_and_attach_ship()
    if not state.targetVoyageId then
      return false
    end
    local shipUnit = ship_presentation.find_authoritative_ship(world, state.targetVoyageId)
    if not shipUnit then
      state.pendingShipLookup = true
      return false
    end

    local isNewShip = state.boundEntryId ~= state.targetEntryId
      or state.boundVoyageId ~= state.targetVoyageId or state.shipUnit ~= shipUnit
    if isNewShip then
      detach_ship()
      state.shipUnit = shipUnit
      -- SE 的 Destroying 可能晚于船体离开场景后的第一次心跳。
      if shipUnit.AncestryChanged then
        state.ancestryConnection = shipUnit.AncestryChanged:Connect(function(child, parent)
          if child == state.shipUnit and not parent then release_ship() end
        end)
      end
      state.boundEntryId = state.targetEntryId
      state.boundVoyageId = state.targetVoyageId
      attach_current_appearance()
    end

    state.pendingShipLookup = false
    attach_camera_to_ship(state.shipUnit)
    sync_ship_pose(shipUnit)
    return true
  end

  local function sample_camera()
    local raw = {}
    local camera = read_active_camera(cameraService, world)
    if camera and camera.CFrame then
      local look = camera.CFrame.LookVector
      local right = camera.CFrame.RightVector
      if look then
        raw.cameraForward = { x = look.x, z = look.z }
      end
      if right then
        raw.cameraRight = { x = right.x, z = right.z }
      end
    elseif camera and type(camera.Yaw) == "number" then
      raw.cameraYawDeg = camera.Yaw
    end
    return raw
  end

  local function aim_view()
    local view = sample_camera()
    local ship = state.shipUnit --[[@as SpaceUnit]]
    view.shipForward = ship:GetPivot().LookVector
    return view
  end

  local function sample_raw_input()
    local raw = sample_camera()
    if userInputService then
      if userInputService.GetJoystickMoveVector and userInputService.GetJoystickMoveLength then
        local joyVec = userInputService:GetJoystickMoveVector()
        local joyLen = userInputService:GetJoystickMoveLength()
        if joyVec then
          raw.joystick = {
            x = joyVec.x or 0,
            y = joyVec.y or 0,
            length = joyLen or 0,
          }
        end
      end
      if userInputService.IsKeyDown and Enums and Enums.KeyCode then
        local kc = Enums.KeyCode
        raw.keys = {
          forward = userInputService:IsKeyDown(kc.W) or userInputService:IsKeyDown(kc.Up),
          backward = userInputService:IsKeyDown(kc.S) or userInputService:IsKeyDown(kc.Down),
          left = userInputService:IsKeyDown(kc.A) or userInputService:IsKeyDown(kc.Left),
          right = userInputService:IsKeyDown(kc.D) or userInputService:IsKeyDown(kc.Right),
        }
      end
    end

    return raw
  end

  local instance = {
    state = state,
    weaponPreview = spoke.State.new(),
    weaponReleased = spoke.Trigger.new(),
  }

  function instance:set_appearance_adapter(adapter)
    assert(type(adapter) == "table" and type(adapter.attach) == "function", "appearance adapter must define attach")
    self.state.manualAppearance = true
    detach_current_appearance()
    self.state.appearanceAdapter = adapter
    self.state.appearanceFallback = false
    self.state.requestedAppearanceAdapter = adapter
    self.state.requestedShipKey = adapter.id
    self.state.fallbackShipKey = nil
    if self.state.shipUnit then
      attach_current_appearance()
    end
  end

  function instance:get_bound_ship_unit()
    return self.state.shipUnit
  end

  function instance:get_appearance_adapter()
    return self.state.appearanceAdapter
  end

  function instance:get_visible_appearance()
    local adapter = self.state.appearanceAdapter
    return {
      adapterKind = adapter and adapter.adapterKind or nil,
      scaleMultiplier = adapter and adapter.scaleMultiplier or 1,
      fallback = self.state.appearanceFallback == true,
    }
  end

  function instance.get_steering()
    if not state.controllable or not mapper.lastSentMoving then return 0, 0 end
    return mapper.stickX, mapper.stickY
  end

  function instance.get_weapon_buttons()
    return weapons and weapons.buttons or nil
  end

  function instance:stop()
    release_ship()
    self.state.character = nil
    self.state.connectionEpoch = nil
  end

  instance.hooks = {
    onStop = function()
      instance:stop()
    end,

    onSnapshotApplied = function(runtimeInstance, snapshot)
      if not snapshot then
        return
      end
      if not snapshot.entryId or not snapshot.voyageId or combat_protocol.is_sunk(snapshot.combat) then
        release_ship()
        return
      end
      target_ship(snapshot.entryId, snapshot.voyageId)
      input_mapper.set_connection_epoch(state.mapper, snapshot.connectionEpoch)
      local wasControllable = state.controllable
      state.controllable = snapshot.controllable == true
      if state.connectionEpoch ~= snapshot.connectionEpoch or not state.controllable then
        destroy_weapons()
      end
      state.connectionEpoch = snapshot.connectionEpoch
      if wasControllable and not state.controllable then
        local stopRes = input_mapper.submit_stop(state.mapper, runtimeInstance.elapsedSeconds)
        if stopRes.action == "send_control_input" and runtimeInstance.send_control_input then
          runtimeInstance:send_control_input(stopRes.message)
        end
      end
      sync_snapshot_appearance(snapshot)
    end,

    onInputInterrupted = function()
      if weapons then weapons:cancel() end
    end,

    onCharacterRemoving = function()
      state.character = nil
      destroy_weapons()
    end,

    onBindPresentation = function(_runtimeInstance, bindInfo, character)
      if not bindInfo or combat_protocol.is_sunk(bindInfo.combat) then
        return
      end
      target_ship(bindInfo.entryId, bindInfo.voyageId)
      if state.character ~= character then destroy_weapons() end
      state.character = character
      try_resolve_and_attach_ship()
    end,

    onHeartbeat = function(runtimeInstance, deltaTime, elapsedSeconds)
      if state.pendingShipLookup or (state.targetVoyageId and state.boundVoyageId ~= state.targetVoyageId) then
        try_resolve_and_attach_ship()
      end
      if state.shipUnit then
        sync_ship_pose(state.shipUnit)
      end
      if not state.controllable then
        return
      end
      if weapons and weapons.disconnected then destroy_weapons() end
      if not weapons and state.shipUnit and state.character and not state.pendingShipLookup then
        weapons = weapon_controls.Init(instance.weaponPreview, aim_view, function(intent)
          local message, reason
          if runtimeInstance.send_weapon_intent then
            message, reason = runtimeInstance:send_weapon_intent(intent)
          end
          instance.weaponReleased:invoke({
            intent = intent, operationId = message and message.operationId, reason = reason,
          })
        end, runtimeInstance.hooks and runtimeInstance.hooks.isWeaponInputBlocked, {
          mount = runtimeInstance.hooks and runtimeInstance.hooks.getWeaponMount
            and runtimeInstance.hooks.getWeaponMount(),
          canUseWeapon = function(weapon)
            local guard = runtimeInstance.hooks and runtimeInstance.hooks.canUseWeapon
            if type(guard) ~= "function" then return true end
            return guard(weapon)
          end,
          onDenied = function(weapon, reason)
            local notify = runtimeInstance.hooks and runtimeInstance.hooks.onWeaponDenied
            if type(notify) == "function" then notify(weapon, reason) end
          end,
        })
      end
      if weapons then weapons:update(userInputService, deltaTime) end
      local rawInput = sample_raw_input()
      local res = input_mapper.sample(state.mapper, rawInput, elapsedSeconds)
      if res.action == "send_control_input" and runtimeInstance and runtimeInstance.send_control_input then
        runtimeInstance:send_control_input(res.message)
      end
    end,
  }

  return instance
end

return ship_presentation
