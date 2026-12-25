-- 服务端简化船体引擎装配层：创建运动学权威船体、接入操控与碰撞规则并写入权威位姿。
local constants = require("common.m0.constants")
local host_utils = require("server.host.host_utils")
local session_registry = require("server.rules.session_registry")
local ship_control = require("server.rules.ship_control")

local ship_body = {}

local SHIP_HULL_WIDTH_METERS = 3.2
local SHIP_HULL_HEIGHT_METERS = 1.4
local SHIP_HULL_LENGTH_METERS = 5.6
local SHORE_CAST_SKIN_METERS = 0.08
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
    lastAppliedHeading = {},
    simClockSeconds = 0,
    onAfterStep = opts.onAfterStep,
  }

  local function read_server_time()
    return host_utils.server_now(world, manager.simClockSeconds)
  end

  local function create_hull_unit(session)
    if not world then
      return nil
    end
    -- BasePart.Size 为渲染层派生只读属性（无模型时为 nil），简化船体显式使用 Scale 与可选 RenderMeshId。
    local unitProps = {
      Name = constants.SHIP_UNIT_NAME_PREFIX .. tostring(session.voyageId),
      Scale = Vector3.New(SHIP_HULL_WIDTH_METERS, SHIP_HULL_HEIGHT_METERS, SHIP_HULL_LENGTH_METERS),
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
      if unit.SetNetworkOwner then
        unit:SetNetworkOwner(nil)
      end
      if unit.PivotTo and session.shipPosition then
        unit:PivotTo(build_ship_cframe(session.shipPosition, session.shipHeadingDeg))
      end
    end
    return unit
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

    local params = RaycastParams.New()
    params.FilterType = Enums.RaycastFilterType.Exclude
    params.FilterDescendantsInstances = collect_exclude_units(manager.unitsByAccount, playersService)

    local origin = Vector3.New(startPos.x, startPos.y, startPos.z)
    local direction = Vector3.New(dx, 0, dz)
    local radius = shipView.radius or constants.SHIP_COLLISION_RADIUS
    local hit = physicsService:Spherecast(origin, radius, direction, params)
    if not hit then
      return candidatePos, false
    end

    local hitDist = tonumber(hit.Distance) or 0
    local safeDist = math.max(0, hitDist - SHORE_CAST_SKIN_METERS)
    local invDist = 1 / dist
    local ux = dx * invDist
    local uz = dz * invDist
    local safeX = startPos.x + ux * safeDist
    local safeZ = startPos.z + uz * safeDist

    -- 命中岸边后沿水平切向尝试贴岸滑动，仍阻挡则停在安全接触点防穿岸
    local remain = dist - safeDist
    local normal = hit.Normal
    if remain > DIRECTION_EPSILON and normal then
      local nx = normal.x or 0
      local nz = normal.z or 0
      local nLen = math.sqrt(nx * nx + nz * nz)
      if nLen > DIRECTION_EPSILON then
        nx = nx / nLen
        nz = nz / nLen
        local remX = ux * remain
        local remZ = uz * remain
        local into = remX * nx + remZ * nz
        if into < 0 then
          local slideX = remX - into * nx
          local slideZ = remZ - into * nz
          local slideDist = math.sqrt(slideX * slideX + slideZ * slideZ)
          if slideDist > DIRECTION_EPSILON then
            local slideOrigin = Vector3.New(safeX, startPos.y, safeZ)
            local slideHit = physicsService:Spherecast(
              slideOrigin, radius, Vector3.New(slideX, 0, slideZ), params
            )
            if not slideHit then
              return { x = safeX + slideX, y = startPos.y, z = safeZ + slideZ }, true
            end
            local slideSafe = math.max(0, (tonumber(slideHit.Distance) or 0) - SHORE_CAST_SKIN_METERS)
            local slideScale = slideSafe / slideDist
            return {
              x = safeX + slideX * slideScale,
              y = startPos.y,
              z = safeZ + slideZ * slideScale,
            }, true
          end
        end
      end
    end

    return { x = safeX, y = startPos.y, z = safeZ }, true
  end

  local function apply_pose_to_unit(shipSnap)
    local unit = manager.unitsByAccount[shipSnap.accountKey]
    if unit and unit.PivotTo then
      unit:PivotTo(build_ship_cframe(shipSnap.position, shipSnap.headingDeg))
      manager.lastAppliedHeading[shipSnap.accountKey] = shipSnap.headingDeg
    end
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

    local reg = ship_control.register_ship(self.controller, {
      accountKey = session.accountKey,
      entryId = session.entryId,
      voyageId = session.voyageId,
      position = session.shipPosition,
      headingDeg = session.shipHeadingDeg,
    }, read_server_time())

    local unit = create_hull_unit(session)
    self.unitsByAccount[session.accountKey] = unit
    self.lastAppliedHeading[session.accountKey] = reg.ship.headingDeg
    return reg.ship, unit
  end

  function manager:cleanup_for_session(cleanup)
    if not cleanup or not cleanup.accountKey then
      return
    end
    ship_control.unregister_ship(self.controller, cleanup.accountKey, cleanup.entryId, cleanup.voyageId)
    local unit = self.unitsByAccount[cleanup.accountKey]
    if unit then
      destroy_unit_safely(unit)
      self.unitsByAccount[cleanup.accountKey] = nil
    end
    self.lastAppliedHeading[cleanup.accountKey] = nil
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
    local stepResult = ship_control.step(self.controller, dt, read_server_time(), resolve_world_shore)
    for index = 1, #stepResult.ships do
      local shipSnap = stepResult.ships[index]
      local prevHeading = self.lastAppliedHeading[shipSnap.accountKey]
      local headingChanged = prevHeading == nil
        or math.abs(shipSnap.headingDeg - prevHeading) > DIRECTION_EPSILON
      if shipSnap.moved or headingChanged then
        apply_pose_to_unit(shipSnap)
        if runtimeInstance and type(runtimeInstance.update_ship_pose) == "function" then
          runtimeInstance:update_ship_pose(shipSnap.accountKey, shipSnap.position, shipSnap.headingDeg)
        elseif runtimeInstance and runtimeInstance.registry then
          session_registry.update_ship_pose(
            runtimeInstance.registry,
            shipSnap.accountKey,
            shipSnap.position,
            shipSnap.headingDeg
          )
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
  end

  manager.hooks = {
    onSessionSpawned = function(_runtimeInstance, session, _player)
      manager:spawn_for_session(session)
    end,
    onSessionDisconnected = function(_runtimeInstance, disc, _player)
      manager:handle_disconnected(disc)
    end,
    onSessionCleanup = function(_runtimeInstance, cleanup, _player)
      manager:cleanup_for_session(cleanup)
    end,
    onControlInput = function(_runtimeInstance, sender, payload, _session)
      manager:submit_input(sender, payload)
    end,
    onSimulationStep = function(runtimeInstance, deltaTimeSim)
      manager:step_simulation(deltaTimeSim, runtimeInstance)
    end,
  }

  return manager
end

return ship_body
