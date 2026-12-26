local vector = require("tests.support.ship_probe_fixture").vector

-- 只替代引擎的查询结果，炮弹高度和飞行时间使用当前武器配置。
return function()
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
    assert(params.FilterType == 1, "射线须使用包含过滤")
    local crown, top = table.unpack(params.FilterDescendantsInstances)
    if top then
      assert(delta.y == -24, "穿冠射线应向下 24 米")
      return { Instance = self.solidCrown and crown or top }
    end
    assert(params.FilterDescendantsInstances[1] == island, "射线未选中宝箱岛")
    assert(math.sqrt(delta.x ^ 2 + delta.z ^ 2) <= 0.25 + 1e-9, "弹道水平步长超过 0.25 米")
    if start.y < 0.33 then shots[#shots + 1] = { start.x, start.z } end
    if start.z < 144 and start.z + delta.z >= 144 and math.abs(start.x - 147) < 1 then
      assert(math.abs(start.y - 4.3) <= 0.25, "遮挡点射线高度偏离预期")
      return { Instance = { Name = "06_椰子树76_树干_3" } }
    end
  end
  -- 独立取东港四个门心和从 a 到 b 的切向，按船心轨迹的中点计算有符号偏移。
  local gates = {
    WN = { x = 169.5, z = 18, dx = 1, dz = 1 },
    EN = { x = 205.5, z = 18, dx = 1, dz = -1 },
    ES = { x = 205.5, z = -18, dx = -1, dz = -1 },
    WS = { x = 169.5, z = -18, dx = -1, dz = 1 },
  }
  local sweeps = { WN = {}, EN = {}, ES = {}, WS = {} }
  function harbor:FindFirstChild(name) return self[name] end
  for i = 1, 4 do harbor["harbor_east_gate_" .. i] = {} end
  function physics:Spherecast(start, radius, delta, params)
    assert(radius == 2.5, "扫球半径应为 2.5 米")
    if params.FilterDescendantsInstances[1] == island then return { Instance = { Name = "岛岸" } } end
    assert(params.FilterDescendantsInstances[1] == harbor, "扫球未选中东港")
    if start.x == 187.5 and start.z == 0 then return { Instance = { Name = "环礁" } } end
    local x, z = start.x + delta.x / 2, start.z + delta.z / 2
    local quadrant = (x < 187.5 and "W" or "E") .. (z > 0 and "N" or "S")
    local gate = gates[quadrant]
    local offset = ((x - gate.x) * gate.dx + (z - gate.z) * gate.dz) / math.sqrt(2)
    assert(math.abs((x - gate.x) * gate.dz - (z - gate.z) * gate.dx) < 1e-8, "扫球中点偏离门线")
    assert(math.abs(delta.Magnitude - 24) < 1e-8, "扫球距离应为 24 米")
    assert(math.abs(delta.x * gate.dx + delta.z * gate.dz) < 1e-8, "扫球方向应垂直于门线")
    table.insert(sweeps[quadrant], offset)
    if quadrant == self.blocked and (not self.blockedOffset or math.abs(offset - self.blockedOffset) < 1e-8) then
      return { Instance = { Name = "凸岩" } }
    end
  end
  return run, physics, shots, sweeps
end
