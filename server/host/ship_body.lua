-- 服务端简化船体引擎装配层：创建运动学权威船体、接入操控与碰撞规则并写入权威位姿。
local constants = require("common.core.constants")
local geometry = require("server.rules.combat_geometry")
local migrated_manifest = require("common.assets.migrated_manifest")
local ship_stats = require("common.domain.ship_stats")
local host_utils = require("server.host.host_utils")
local ship_control = require("server.rules.ship_control")

local ship_body = {}

local SHORE_CAST_SKIN_METERS = 0.08
local EXPANSION_SWEEPS = 8
local HULL_BOX_MESH = "official://mesh/59268"
local DIRECTION_EPSILON = constants.SHIP_DIRECTION_EPSILON

local function build_ship_cframe(position, headingDeg)
  local rad = math.rad(headingDeg or 0)
  local pos = Vector3.New(position.x, position.y, position.z)
  local lookDir = Vector3.New(math.sin(rad), 0, math.cos(rad))
  return CFrame.LookAlong(pos, lookDir, Vector3.New(0, 1, 0))
end

local function destroy_unit_safely(unit)
  if unit and unit.Destroy then
    unit:Destroy()
  end
end

local function place_on_deck(player, shipPivot, deckOffset)
  if player and player.Character then
    player.Character:PivotTo(shipPivot * CFrame.New(deckOffset.x, deckOffset.y, deckOffset.z))
  end
end

local function collect_exclude_units(unitsByAccount, playersService)
  local exclude = {}
  for _, unit in pairs(unitsByAccount) do
    if unit then
      exclude[#exclude + 1] = unit
    end
  end
  local players = host_utils.iter_players_sorted(playersService)
  for index = 1, #players do
    local player = players[index]
    if player and player.Character then
      exclude[#exclude + 1] = player.Character
    end
  end
  return exclude
end

function ship_body.create(options)
  local opts = type(options) == "table" and options or {}
  local world = game:GetService("World")
  local physicsService = game:GetService("PhysicsService")
  local playersService = game:GetService("Players")

  local controller = ship_control.new({
    baseSpeed = opts.baseSpeed,
    shipRadius = opts.shipRadius,
    inputTimeoutSeconds = opts.inputTimeoutSeconds,
    shoreObstacles = opts.shoreObstacles,
    seaBounds = opts.seaBounds,
  })

  local manager = {
    controller = controller,
    unitsByAccount = {},
    deckOffsets = {},
    lastAppliedHeading = {},
    simClockSeconds = 0,
    onAfterStep = opts.onAfterStep,
  }

  local function read_server_time()
    return host_utils.server_now(world, manager.simClockSeconds)
  end

  local function deck_offset(tier, skin, streak)
    local baseKey = "ship_lv" .. tier
    local appearance = migrated_manifest.resolve_ship_appearance(skin or baseKey, {
      fallbackShipKey = baseKey, tenKillScaled = migrated_manifest.ten_kill_scaled(streak),
    })
    return appearance.calibration.deckOffset
  end

  local function create_hull_unit(session, size)
    if not world then
      return nil
    end
    -- BasePart.Size 为渲染层派生只读属性（无模型时为 nil），简化船体显式使用 Scale 与可选 RenderMeshId。
    local unitProps = {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. tostring(session.voyageId),
      -- SE 默认碰撞是按 x 缩放的球。显式指定方块才按三轴缩放，底面枢轴上移半高对齐船心。
      PhysicsMeshId = HULL_BOX_MESH,
      Scale = Vector3.New(size.x, size.y, size.z),
      BodyType = Enums.BodyType.Kinematic,
      CanCollide = true,
      CanQuery = true,
      CanTouch = true,
      PhysicsActive = true,
    }
    if type(opts.renderMeshId) == "string" and #opts.renderMeshId > 0 then
      unitProps.RenderMeshId = opts.renderMeshId
    end
    local unit = world:CreateUnit("WorldUnit", unitProps)
    if unit then
      manager.unitsByAccount[session.accountKey] = unit
      unit.PivotOffset = CFrame.New(0, size.y / 2, 0)
      if unit.SetNetworkOwner then
        unit:SetNetworkOwner(nil)
      end
      if unit.PivotTo and session.shipPosition then
        unit:PivotTo(build_ship_cframe(session.shipPosition, session.shipHeadingDeg))
      end
    end
    return unit
  end

  local function shore_params()
    local params = RaycastParams.New()
    params.FilterType = Enums.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = collect_exclude_units(manager.unitsByAccount, playersService)
    return params
  end

  local function resolve_world_shore(shipView, startPos, candidatePos)
    if not physicsService or not physicsService.Spherecast then
      return candidatePos, false
    end
    local dx = candidatePos.x - startPos.x
    local dz = candidatePos.z - startPos.z
    local dist = math.sqrt(dx * dx + dz * dz)
    if dist <= DIRECTION_EPSILON then
      return candidatePos, false
    end

    local params = shore_params()

    local origin = Vector3.New(startPos.x, startPos.y, startPos.z)
    local radius = shipView.radius or constants.SHIP_COLLISION_RADIUS
    local function sweep(from, x, z, length)
      local hit = physicsService:Spherecast(from, radius, Vector3.New(x, 0, z), params)
      if not hit then
        return length
      end

      -- SE 返回球面接触点和从球心指向接触点的法向。Distance 包含半径，不能直接当行程。
      local normal = hit.Normal
      local approach = x * normal.x + z * normal.z
      if approach <= DIRECTION_EPSILON then
        return length
      end
      local centerX = hit.Position.x - from.x - normal.x * radius
      local centerZ = hit.Position.z - from.z - normal.z * radius
      local travel = (centerX * x + centerZ * z) / length
      return math.max(0, math.min(length, travel - SHORE_CAST_SKIN_METERS)), normal
    end

    local safeDist, normal = sweep(origin, dx, dz, dist)
    if not normal then
      return candidatePos, false
    end
    local safeX = startPos.x + dx * safeDist / dist
    local safeZ = startPos.z + dz * safeDist / dist

    local nx, nz = normal.x, normal.z
    local projection = (dx * nx + dz * nz) / (nx * nx + nz * nz)
    local remaining = 1 - safeDist / dist
    local slideX = (dx - projection * nx) * remaining
    local slideZ = (dz - projection * nz) * remaining
    local slideDist = math.sqrt(slideX * slideX + slideZ * slideZ)
    if slideDist > DIRECTION_EPSILON then
      local slideOrigin = Vector3.New(safeX, startPos.y, safeZ)
      local slideSafe = sweep(slideOrigin, slideX, slideZ, slideDist)
      safeX = safeX + slideX * slideSafe / slideDist
      safeZ = safeZ + slideZ * slideSafe / slideDist
    end
    return { x = safeX, y = startPos.y, z = safeZ }, true
  end

  local function apply_pose_to_unit(shipSnap, runtimeInstance)
    local unit = manager.unitsByAccount[shipSnap.accountKey]
    if unit and unit.PivotTo then
      local pivot = build_ship_cframe(shipSnap.position, shipSnap.headingDeg)
      unit:PivotTo(pivot)
      local players = runtimeInstance and runtimeInstance.playersByAccount
      place_on_deck(players and players[shipSnap.accountKey], pivot, manager.deckOffsets[shipSnap.accountKey])
      manager.lastAppliedHeading[shipSnap.accountKey] = shipSnap.headingDeg
    end
  end

  local function clear_shore_for_expansion(ship, radius, runtimeInstance)
    if radius <= ship.radius or not physicsService or not physicsService.Spherecast then return end
    -- 已重叠的球扫可能漏报，先用旧半径求岸面，再沿法向补足新半径。
    local params = shore_params()
    local start = ship.position
    local origin = Vector3.New(start.x, start.y, start.z)
    local distance = (radius - ship.radius + SHORE_CAST_SKIN_METERS) / math.cos(math.pi / EXPANSION_SWEEPS)
    local x, z = start.x, start.z
    for index = 1, EXPANSION_SWEEPS do
      local angle = index * 2 * math.pi / EXPANSION_SWEEPS
      local direction = Vector3.New(math.sin(angle) * distance, 0, math.cos(angle) * distance)
      local hit = physicsService:Spherecast(origin, ship.radius, direction, params)
      if hit then
        local n, point = hit.Normal, hit.Position
        local horizontal = n.x * n.x + n.z * n.z
        local gap = (point.x - x) * n.x + (point.y - start.y) * n.y + (point.z - z) * n.z
        if horizontal > DIRECTION_EPSILON and gap < radius + SHORE_CAST_SKIN_METERS then
          local retreat = (radius + SHORE_CAST_SKIN_METERS - gap) / horizontal
          x, z = x - retreat * n.x, z - retreat * n.z
        end
      end
    end
    if x == start.x and z == start.z then return end
    local destination = resolve_world_shore(ship, start, { x = x, y = start.y, z = z })
    local registry = runtimeInstance and runtimeInstance.registry
    local scene = registry and (registry.scene or registry.harbor)
    if scene and geometry.in_harbor(scene, start) ~= geometry.in_harbor(scene, destination) then
      return
    end
    ship.position = destination
    apply_pose_to_unit(ship, runtimeInstance)
    if runtimeInstance then runtimeInstance:update_ship_pose(ship.accountKey, destination, ship.headingDeg) end
  end

  function manager:spawn_for_session(session)
    if not session or not session.voyageId then
      return nil
    end
    local oldUnit = self.unitsByAccount[session.accountKey]
    if oldUnit then
      destroy_unit_safely(oldUnit)
      self.unitsByAccount[session.accountKey] = nil
    end

    local stats = ship_stats.resolve(session.combat)
    local streak = session.combat and session.combat.streak
    local hull = ship_stats.hull(stats.hullTier, streak)
    local ok, unit = pcall(create_hull_unit, session, hull.size)
    if not ok or not unit then
      destroy_unit_safely(self.unitsByAccount[session.accountKey])
      self.unitsByAccount[session.accountKey] = nil
      print(string.format("[se-cannon100] 建船失败 voyage=%s reason=%s", session.voyageId, tostring(unit)))
      return nil
    end
    self.deckOffsets[session.accountKey] = deck_offset(stats.hullTier, stats.skinKey, streak)
    local reg = ship_control.register_ship(self.controller, {
      accountKey = session.accountKey,
      entryId = session.entryId,
      voyageId = session.voyageId,
      position = session.shipPosition,
      headingDeg = session.shipHeadingDeg,
      baseSpeed = opts.baseSpeed or stats.speed,
      radius = self.controller.shipRadius * hull.scale,
    }, read_server_time())

    self.lastAppliedHeading[session.accountKey] = reg.ship.headingDeg
    return reg.ship, unit
  end

  function manager:cleanup_for_session(cleanup, keepEntry)
    if not cleanup or not cleanup.accountKey then return end
    local removed = ship_control.unregister_ship(
      self.controller, cleanup.accountKey, cleanup.entryId, cleanup.voyageId, keepEntry
    )
    if removed.action ~= "unregistered" then return end
    local unit = self.unitsByAccount[cleanup.accountKey]
    if unit then
      destroy_unit_safely(unit)
      self.unitsByAccount[cleanup.accountKey] = nil
    end
    self.lastAppliedHeading[cleanup.accountKey] = nil
    self.deckOffsets[cleanup.accountKey] = nil
  end

  function manager:handle_disconnected(disc)
    if not disc or not disc.accountKey then
      return
    end
    ship_control.stop_ship(self.controller, disc.accountKey, "disconnected")
  end

  function manager:submit_input(sender, payload, nowSeconds)
    local t = type(nowSeconds) == "number" and nowSeconds or read_server_time()
    return ship_control.submit_input(self.controller, sender, payload, t)
  end

  function manager:step_simulation(deltaTimeSim, runtimeInstance)
    local dt = tonumber(deltaTimeSim) or 0
    if dt > 0 then
      self.simClockSeconds = self.simClockSeconds + dt
    end
    local sessions = runtimeInstance and runtimeInstance.registry.sessionsByAccount
    local effects = runtimeInstance and runtimeInstance.effectsByAccount
    local now = read_server_time()
    if sessions and runtimeInstance.allows_session_actions then
      for accountKey, ship in pairs(self.controller.shipsByAccount) do
        if not runtimeInstance:allows_session_actions(accountKey, ship.entryId, now) then
          ship_control.stop_ship(self.controller, accountKey, "lease_unavailable")
        end
      end
    end
    local stepResult = ship_control.step(self.controller, dt, now, resolve_world_shore, sessions, effects)
    for index = 1, #stepResult.ships do
      local shipSnap = stepResult.ships[index]
      local prevHeading = self.lastAppliedHeading[shipSnap.accountKey]
      local headingChanged = prevHeading == nil
        or math.abs(shipSnap.headingDeg - prevHeading) > DIRECTION_EPSILON
      if shipSnap.moved or headingChanged then
        apply_pose_to_unit(shipSnap, runtimeInstance)
        shipSnap.poseChanged = true
      end
    end
    self.pendingStep = stepResult
    return stepResult
  end

  function manager:finish_simulation(runtimeInstance)
    local stepResult = self.pendingStep
    if not stepResult then return end
    self.pendingStep = nil
    for _, snap in ipairs(stepResult.ships) do
      local ship = self.controller.shipsByAccount[snap.accountKey]
      local unit = self.unitsByAccount[snap.accountKey]
      if unit and ship and ship.voyageId == snap.voyageId then
        local pivot = unit:GetPivot()
        local pos, look = pivot.Position, pivot.LookVector
        local heading = math.deg(math.atan(look.x, look.z)) % 360
        if snap.poseChanged or math.abs(pos.x - snap.position.x) > DIRECTION_EPSILON
          or math.abs(pos.z - snap.position.z) > DIRECTION_EPSILON
          or math.abs(pos.y - snap.position.y) > DIRECTION_EPSILON
          or math.abs(heading - snap.headingDeg) > DIRECTION_EPSILON then
          snap.position = { x = pos.x, y = pos.y, z = pos.z }
          snap.headingDeg = heading
          ship.position = { x = pos.x, y = pos.y, z = pos.z }
          -- 预测后才收到的转向属于下一物理步，本步仍按实船朝向裁定。
          local sameInput = ship.lastInputEpoch == snap.lastInputEpoch and ship.lastInputSeq == snap.lastInputSeq
          if sameInput or not ship.isMoving then
            ship.headingDeg = heading
          end
          self.lastAppliedHeading[snap.accountKey] = heading
          runtimeInstance:update_ship_pose(snap.accountKey, snap.position, heading)
        end
      end
    end
    if type(self.onAfterStep) == "function" then
      self.onAfterStep(stepResult, runtimeInstance)
    end
    return stepResult
  end

  function manager:set_on_after_step(callback)
    self.onAfterStep = callback
  end

  function manager:get_ship_unit(accountKey)
    return self.unitsByAccount[accountKey]
  end

  function manager:get_ship_pose(accountKey)
    return ship_control.get_ship(self.controller, accountKey)
  end

  function manager:list_ship_poses()
    return ship_control.list_ships(self.controller)
  end

  function manager:destroy_all()
    for accountKey, unit in pairs(self.unitsByAccount) do
      destroy_unit_safely(unit)
      self.unitsByAccount[accountKey] = nil
    end
    self.deckOffsets = {}
  end

  manager.hooks = {
    onCharacterRebind = function(_runtimeInstance, rebind, player)
      local character = player.Character
      local driver = character and character.Controller
      if driver then
        driver:SetPhysicsActive(false)
        driver.GravityEnabled = false
        driver.AutoRotate = false
        driver.WalkSpeed = 0
        driver.JumpPower = 0
      end
      local unit = manager:get_ship_unit(rebind.accountKey)
      if unit then
        place_on_deck(player, unit:GetPivot(), manager.deckOffsets[rebind.accountKey])
      end
    end,
    onSessionSpawned = function(_runtimeInstance, session, player)
      local _, unit = manager:spawn_for_session(session)
      if not unit then return false end
      if player then
        place_on_deck(player, unit:GetPivot(), manager.deckOffsets[session.accountKey])
      end
      return true
    end,
    onShipAppearanceChanged = function(runtimeInstance, accountKey, voyageId, combat)
      local ship = manager.controller.shipsByAccount[accountKey]
      if not ship or ship.voyageId ~= voyageId then return end
      local unit = manager.unitsByAccount[accountKey]
      local tier = combat.hullTier or 1
      local hull = ship_stats.hull(tier, combat.streak)
      local radius = manager.controller.shipRadius * hull.scale
      clear_shore_for_expansion(ship, radius, runtimeInstance)
      local size, current = hull.size, unit.Scale
      if math.abs(current.x - size.x) > DIRECTION_EPSILON or math.abs(current.y - size.y) > DIRECTION_EPSILON
        or math.abs(current.z - size.z) > DIRECTION_EPSILON then
        local pivot = unit:GetPivot()
        unit.Scale = Vector3.New(size.x, size.y, size.z)
        unit.PivotOffset = CFrame.New(0, size.y / 2, 0)
        unit:PivotTo(pivot)
      end
      ship.radius = radius
      local deck = deck_offset(tier, combat.skin, combat.streak)
      manager.deckOffsets[accountKey] = deck
      local players = runtimeInstance and runtimeInstance.playersByAccount
      place_on_deck(players and players[accountKey], unit:GetPivot(), deck)
    end,
    onShipSpeedChanged = function(_, session, speed)
      local ship = manager.controller.shipsByAccount[session.accountKey]
      if ship and ship.voyageId == session.voyageId then
        ship.baseSpeed = opts.baseSpeed or speed
      end
    end,
    onShipRelocated = function(runtimeInstance, session, destination)
      local ship = manager.controller.shipsByAccount[session.accountKey]
      if not ship or ship.voyageId ~= session.voyageId then return end
      ship.position = { x = destination.x, y = destination.y, z = destination.z }
      apply_pose_to_unit(ship, runtimeInstance)
    end,
    onShipSunk = function(_runtimeInstance, death)
      manager:cleanup_for_session(death.victim, true)
    end,
    onSessionDisconnected = function(_runtimeInstance, disc, _player)
      manager:handle_disconnected(disc)
    end,
    onSessionCleanup = function(_runtimeInstance, cleanup, _player)
      manager:cleanup_for_session(cleanup)
    end,
    onControlInput = function(_runtimeInstance, sender, payload, session)
      if session and payload.connectionEpoch ~= session.connectionEpoch then return end
      return manager:submit_input(sender, payload)
    end,
    onSimulationStep = function(runtimeInstance, deltaTimeSim)
      manager:step_simulation(deltaTimeSim, runtimeInstance)
    end,
    onPostSimulation = function(runtimeInstance)
      manager:finish_simulation(runtimeInstance)
    end,
  }

  return manager
end

return ship_body
