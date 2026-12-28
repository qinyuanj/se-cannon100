local constants = require("common.m0.constants")
local protocol = require("common.m0.protocol")
local ship_control = require("server.rules.ship_control")

describe("服务端实船扫掠", function()
  local function vector(x, y, z)
    return { x = x, y = y, z = z }
  end

  local function plane(normalX, normalZ, centerLimit)
    return {
      normal = vector(normalX, 0, normalZ),
      centerLimit = centerLimit,
    }
  end

  local function spherecast_planes(from, radius, direction, planes)
    local length = math.sqrt(direction.x * direction.x + direction.z * direction.z)
    if length <= 1e-12 then
      return nil
    end
    local unitX = direction.x / length
    local unitZ = direction.z / length
    local bestTravel = nil
    local bestPlane = nil
    for _, item in ipairs(planes) do
      local approach = unitX * item.normal.x + unitZ * item.normal.z
      if approach > 1e-12 then
        local signedDistance = item.centerLimit
          - (from.x * item.normal.x + from.z * item.normal.z)
        local travel = signedDistance / approach
        if travel >= 0 and travel <= length and (bestTravel == nil or travel < bestTravel) then
          bestTravel = travel
          bestPlane = item
        end
      end
    end
    if not bestPlane then
      return nil
    end
    local centerX = from.x + unitX * bestTravel
    local centerZ = from.z + unitZ * bestTravel
    return {
      Position = vector(
        centerX + bestPlane.normal.x * radius,
        from.y,
        centerZ + bestPlane.normal.z * radius
      ),
      Normal = bestPlane.normal,
      Distance = bestTravel + radius,
    }
  end

  local function create_body(planes)
    local character = {}
    local player = { UserId = 1, Character = character }
    local hull = {}
    function hull:PivotTo(pivot) self.pivot = pivot end
    function hull:GetPivot() return self.pivot end
    local services = {
      World = { GetServerTime = function() return 1 end, CreateUnit = function() return hull end },
      Players = { GetPlayers = function() return { player } end },
      PhysicsService = {},
    }

    function services.PhysicsService:Spherecast(from, radius, direction, params)
      assert.are.same({ hull, character }, params.FilterDescendantsInstances)
      assert.is_near(constants.SHIP_COLLISION_RADIUS, radius, 1e-6)
      return spherecast_planes(from, radius, direction, planes)
    end

    local env = setmetatable({
      game = { GetService = function(_, name) return services[name] end },
      Vector3 = { New = vector },
      CFrame = { LookAlong = function(pos, look) return { Position = pos, LookVector = look } end },
      RaycastParams = { New = function() return {} end },
      Enums = { RaycastFilterType = { Exclude = 0 }, BodyType = { Kinematic = 1 } },
      type = function(value)
        if value == player then return "Player" end
        return type(value)
      end,
    }, { __index = _G })
    local utils = assert(loadfile("server/host/host_utils.lua", "t", env))()
    env.require = function(name)
      if name == "server.host.host_utils" then return utils end
      return require(name)
    end
    local body = assert(loadfile("server/host/ship_body.lua", "t", env))().create()
    local sender = { accountKey = "1", actorKind = "player", entryId = "e1", voyageId = "v1" }
    ship_control.register_ship(body.controller, sender, 1)
    body.unitsByAccount["1"] = hull
    return body, sender
  end

  local function submit_and_step(body, sender, dirX, dirZ)
    local input = protocol.build_control_input({
      entryId = "e1",
      voyageId = "v1",
      inputSeq = 1,
      dirX = dirX,
      dirZ = dirZ,
      throttle = 1,
      isStop = false,
    })
    assert.is_true(body:submit_input(sender, input, 1).accepted)
    body:step_simulation(1 / 60)
    return body:get_ship_pose("1")
  end

  local function check_turn_after_prediction(epoch, seq)
    local body, sender = create_body({})
    local headings = {}
    local runtime = {
      update_ship_pose = function(_, _, _, heading)
        headings[#headings + 1] = heading
      end,
    }
    submit_and_step(body, sender, 1, 0)
    local turn = protocol.build_control_input({
      entryId = "e1", voyageId = "v1", connectionEpoch = epoch, inputSeq = seq,
      dirX = 0, dirZ = -1, throttle = 1,
    })
    assert.is_true(body:submit_input(sender, turn, 1).accepted)
    body:finish_simulation(runtime)
    body:step_simulation(1 / 60)
    body:finish_simulation(runtime)
    assert.is_near(90, headings[1], 1e-6)
    assert.is_near(180, headings[2], 1e-6)
    assert.is_near(-1 / 6, body:get_ship_pose("1").position.z, 1e-6)
  end

  it("同一连接物理步间收到的转向保留到下一步", function()
    check_turn_after_prediction(1, 2)
  end)

  it("接回时两端序号相同，下一步仍应用新连接的转向", function()
    check_turn_after_prediction(2, 1)
  end)

  it("排除 SE 玩家和船体，按接触时的球心行程停在岸前", function()
    local body, sender = create_body({ plane(0, 1, 0.12) })
    local pose = submit_and_step(body, sender, 0, 1)
    assert.is_true(pose.collidedShore)
    assert.is_near(0.04, pose.position.z, 1e-6)
  end)

  it("按入场时生效的前桅航速操船，降阶后停用，再升阶恢复", function()
    local body, sender = create_body({})
    sender.combat = { equipment = { owned = { 6, 7, 14, 20 } } }
    for _, sample in ipairs({ { 3, 13 }, { 2, 10 }, { 3, 13 } }) do
      local level, speed = sample[1], sample[2]
      sender.combat.growth = { level = level, skills = level == 3 and { 10, 19, 27 } or { 10, 19 } }
      local ship = body:spawn_for_session(sender)
      assert.are.equal(speed, ship.baseSpeed)
      assert.is_near(speed / 60, submit_and_step(body, sender, 0, 1).position.z, 1e-6)
    end
  end)

  it("航行中前桅生效，原船沿上一次操舵方向立即提速", function()
    local body, sender = create_body({})
    local before = submit_and_step(body, sender, 0, 1)
    body.hooks.onShipSpeedChanged(nil, sender, 13)
    body:step_simulation(0.2)
    local after = body:get_ship_pose("1")
    assert.are.equal(before.voyageId, after.voyageId)
    assert.is_near(2.6, after.position.z - before.position.z, 1e-6)
  end)

  it("斜向撞岸后沿切线滑行", function()
    local body, sender = create_body({ plane(1, 0, 0.06) })
    local pose = submit_and_step(body, sender, 0.6, 0.8)
    assert.is_true(pose.collidedShore)
    assert.is_near(0.012, pose.position.x, 1e-6)
    assert.is_near(0.133333333333, pose.position.z, 1e-6)
  end)

  it("同一帧切线滑行遇第二块礁石时停在岸前", function()
    local body, sender = create_body({
      plane(1, 0, 0.06),
      plane(0, 1, 0.12),
    })
    local pose = submit_and_step(body, sender, 0.6, 0.8)
    assert.is_true(pose.collidedShore)
    assert.is_near(0.012, pose.position.x, 1e-6)
    assert.is_near(0.04, pose.position.z, 1e-6)
  end)
end)
