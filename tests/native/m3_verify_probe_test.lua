local seam = require("tools.seam")
local json = require("dkjson")

local function verify(...)
  return seam.capture({ argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_verify.ps1", ... } })
end

describe("M3 集中验收预检", function()
  it("默认离线列出 16 道门和 20 条经最近门心、门外折点至近岛水面的航线", function()
    local code, output = verify()
    assert.equal(0, code, output)
    local plan = assert(json.decode(output))
    assert.equal("plan", plan.phase)
    assert.is_false(plan.all_passed)
    assert.equal(16, #plan.gates)
    assert.equal(20, #plan.routes)
    local exits = { 3, 4, 3, 4, 3, 1, 1, 2, 1, 2, 2, 2, 2, 3, 3, 1, 1, 1, 4, 4 }
    for index, route in ipairs(plan.routes) do
      local direction = route.id:match("^(%a+)_to_")
      assert.equal("harbor_" .. direction .. "_gate_" .. exits[index], route.gate, route.id)
    end
    local points = plan.routes[1].points
    assert.same({ x = 0, z = 187.5 }, points[1])
    assert.same({ x = 18, z = 169.5 }, points[2])
    assert.near(26.485281, points[3].x, 1e-5)
    assert.near(161.014719, points[3].z, 1e-5)
    assert.near(36, math.sqrt(points[4].x ^ 2 + points[4].z ^ 2), 1e-5)
  end)
end)
