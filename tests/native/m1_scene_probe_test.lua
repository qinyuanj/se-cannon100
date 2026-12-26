local vector = require("tests.support.ship_probe_fixture").vector

-- 只替代引擎的查询结果，炮弹高度和飞行时间使用当前武器配置。
local function fixture()
  local island, harbor, physics = {}, {}, {}
  local services = {
    RunService = { IsStudio = function() return true end, IsServer = function() return true end },
    World = { FindFirstChild = function(_, name) return ({ ["海岛2"] = island, harbor_east = harbor })[name] end },
    PhysicsService = physics,
  }
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end },
    require = function(name)
      if name == "server.main" then return { runtime = { banner = { playSessionId = "studio", runId = "probe" } } } end
      return require(name)
    end,
    Vector3 = { New = vector },
    RaycastParams = { New = function() return {} end },
    Enums = { RaycastFilterType = { Include = 1 } },
  }, { __index = _G })
  local run = assert(loadfile("tools/e2e/m1_scene_probe.lua", "t", env))
  local tops = {}
  for i = 1, 8 do
    tops[i] = {
      Name = "树" .. i .. "_树干_5",
      GetPivot = function() return { Position = vector(i, 5, 0), UpVector = vector(0, 1, 0) } end,
    }
  end
  function island:GetDescendants() return tops end
  function island:FindFirstChild(name) return { Name = name } end
  local shots = {}
  function physics:Raycast(start, delta, params)
    assert.are.equal(1, params.FilterType)
    local crown, top = table.unpack(params.FilterDescendantsInstances)
    if top then
      assert.is_true(delta.y < 0)
      return { Instance = self.solidCrown and crown or top }
    end
    assert.are.equal(island, params.FilterDescendantsInstances[1])
    if start.y < 0.33 then shots[#shots + 1] = { start.x, start.z } end
    if start.z < 144 and start.z + delta.z >= 144 and math.abs(start.x - 147) < 1 then
      assert.is_near(4.3, start.y, 0.25)
      return { Instance = { Name = "06_椰子树76_树干_3" } }
    end
  end
  local sweeps = {}
  function harbor:FindFirstChild(name) return self[name] end
  for i = 1, 4 do harbor["harbor_east_gate_" .. i] = {} end
  function physics:Spherecast(start, radius, delta, params)
    assert.are.equal(2.5, radius)
    if params.FilterDescendantsInstances[1] == island then return { Instance = { Name = "岛岸" } } end
    assert.are.equal(harbor, params.FilterDescendantsInstances[1])
    if start.x == 187.5 and start.z == 0 then return { Instance = { Name = "环礁" } } end
    local x, z = start.x + delta.x / 2, start.z + delta.z / 2
    local quadrant = (x < 187.5 and "W" or "E") .. (z > 0 and "N" or "S")
    sweeps[quadrant] = (sweeps[quadrant] or 0) + 1
    if quadrant == self.blocked then return { Instance = { Name = "凸岩" } } end
  end
  return run, physics, shots, sweeps
end

describe("一岛一港服务端探针", function()
  it("从三处固定基准炮口按抛物线查询，甲乙到箱，第三条先遇 AB36", function()
    local run, _, shots = fixture()
    local result = run()
    assert.are.same({ { 135, 135 }, { 165, 135 }, { 140, 130 } }, shots)
    assert.matches("shot1=clear", result, 1, true)
    assert.matches("shot2=clear", result, 1, true)
    assert.matches("shot3=06_椰子树76_树干_3", result, 1, true)
  end)

  it("四门逐个核查中线和两条交会船道，遇到封门的岩石报出门名", function()
    local run, physics, _, sweeps = fixture()
    assert.matches("gates=4", run(), 1, true)
    assert.are.same({ WN = 3, EN = 3, ES = 3, WS = 3 }, sweeps)
    physics.blocked = "ES"
    local ok, reason = pcall(run)
    assert.is_false(ok)
    assert.matches("harbor_east_gate_3", reason, 1, true)
  end)

  it("八处穿冠射线必须先碰到对应树干", function()
    local run, physics = fixture()
    assert.matches("crowns=8", run(), 1, true)
    physics.solidCrown = true
    local ok, reason = pcall(run)
    assert.is_false(ok)
    assert.matches("穿冠", reason, 1, true)
  end)
end)
