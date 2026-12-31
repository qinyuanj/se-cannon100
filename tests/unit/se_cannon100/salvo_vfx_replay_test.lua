local salvo_replay = require("client.rules.salvo_replay")

local function salvo(overrides)
  local base = {
    kind = "salvo", id = "s1", voyageId = "v1", firedAt = 100, duration = 2,
    weapon = "cannon", ammo = "solid", ammoId = 1, side = "right", hullTier = 3,
    scale = 1, shipHeadingDeg = 0,
    origin = { x = 4, y = 0, z = 8 }, target = { x = 20, y = 0, z = 8 },
    inFlight = { 1 }, radius = 2.5,
  }
  for key, value in pairs(overrides or {}) do base[key] = value end
  return base
end

describe("齐射回放 VFX 动作", function()
  it("火炮产出炮口动作，鱼雷只产出鱼雷入水动作且不产出炮口", function()
    local replay = salvo_replay.new()
    local cannonActions = replay:observe_salvo(salvo({ id = "c1", weapon = "cannon" }), 100.05, false)
    local hasMuzzle = false
    for _, action in ipairs(cannonActions) do
      if action.type == "muzzle" then hasMuzzle = true end
    end
    assert.is_true(hasMuzzle)

    local torpedoActions = replay:observe_salvo(salvo({
      id = "t1", weapon = "torpedo", ammo = "salted_fish", radius = 3.2,
      origin = { x = 9, y = -0.8, z = 12 },
    }), 100.05, false)
    local launch
    for _, action in ipairs(torpedoActions) do
      assert.are_not.equal("muzzle", action.type)
      if action.type == "torpedo_launch" then launch = action end
    end
    assert.is_truthy(launch)
    assert.are.equal(9, launch.position.x)
    assert.are.equal(0.12, launch.position.y)
    assert.are.equal(12, launch.position.z)
  end)

  it("impact 附加武器、弹药与半径，供爆炸和水花规则使用", function()
    local replay = salvo_replay.new()
    replay:observe_salvo(salvo({ id = "g1", ammo = "grape", ammoId = 7, radius = 4.2 }), 100.05, false)
    local actions = replay:impact({
      salvoId = "g1", shotIndex = 1, position = { x = 1, y = 1, z = 2 },
      targetVoyageId = "enemy", hp = 400,
    }, 100.2)
    local impact
    for _, action in ipairs(actions) do
      if action.type == "impact" then impact = action end
    end
    assert.is_truthy(impact)
    assert.are.equal("cannon", impact.weapon)
    assert.are.equal("grape", impact.ammo)
    assert.are.equal(7, impact.ammoId)
    assert.are.equal(4.2, impact.radius)
    assert.are.equal("v1", impact.voyageId)
  end)
end)
