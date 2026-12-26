local protocol = require("common.m0.protocol")
local ship_control = require("server.rules.ship_control")

describe("服务端实船扫掠", function()
  it("排除 SE 玩家和船体，按接触时的球心行程停在岸前", function()
    local character = {}
    local player = { UserId = 1, Character = character }
    local hull = {}
    local services = {
      World = { GetServerTime = function() return 1 end },
      Players = { GetPlayers = function() return { player } end },
      PhysicsService = {},
    }
    local function vector(x, y, z)
      return { x = x, y = y, z = z }
    end

    function services.PhysicsService:Spherecast(_, radius, _, params)
      assert.are.same({ hull, character }, params.FilterDescendantsInstances)
      return {
        Position = vector(0, 0, 0.12 + radius),
        Normal = vector(0, 0, 1),
        Distance = 0.12 + radius,
      }
    end

    local env = setmetatable({
      game = { GetService = function(_, name) return services[name] end },
      Vector3 = { New = vector },
      RaycastParams = { New = function() return {} end },
      Enums = { RaycastFilterType = { Exclude = 0 } },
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
    local input = protocol.build_control_input({
      entryId = "e1", voyageId = "v1", inputSeq = 1, dirX = 0, dirZ = 1, throttle = 1, isStop = false,
    })
    assert.is_true(body:submit_input(sender, input, 1).accepted)
    body:step_simulation(1 / 60)
    local pose = body:get_ship_pose("1")
    assert.is_true(pose.collidedShore)
    assert.is_near(0.04, pose.position.z, 1e-6)
  end)
end)
