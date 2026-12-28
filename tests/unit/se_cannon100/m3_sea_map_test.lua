local m1_scene_config = require("common.domain.scene_config")
local sea_map = require("common.domain.sea_map")
local sea_obstacles = require("server.rules.sea_obstacles")

describe("M3 五岛四港坐标真源与场景适配", function()
  it("提供精确的 9 处中心、16 道命名门线、40 树位与 5 宝箱，并与 M1 东港和右上岛完全重合", function()
    local scene = sea_map.get_scene()
    local m1 = m1_scene_config.get_scene()

    assert.are.same(m1.sea, scene.sea)
    assert.are.equal(4, #scene.harbors)
    assert.are.equal(5, #scene.islands)
    assert.are.equal(9, #scene.centers)
    assert.are.equal(16, #scene.gates)
    assert.are.equal(40, #scene.trees)
    assert.are.equal(5, #scene.chests)

    local expectedHarbors = {
      { dir = "north", x = 0, z = 187.5 },
      { dir = "south", x = 0, z = -187.5 },
      { dir = "west", x = -187.5, z = 0 },
      { dir = "east", x = 187.5, z = 0 },
    }
    local gateNames = {}
    for index, expected in ipairs(expectedHarbors) do
      local harbor = scene.harbors[index]
      assert.are.equal(expected.dir, harbor.dir)
      assert.are.same({ x = expected.x, y = 0, z = expected.z }, harbor.center)
      assert.are.equal(8, #harbor.boundary)
      assert.are.equal(4, #harbor.gates)
      for gateIndex = 1, 4 do
        local gate = harbor.gates[gateIndex]
        local expectedName = "harbor_" .. expected.dir .. "_gate_" .. gateIndex
        assert.are.equal(expectedName, gate.name)
        assert.are.same(harbor.boundary[2 * gateIndex - 1], gate.a)
        assert.are.same(harbor.boundary[2 * gateIndex], gate.b)
        gateNames[gate.name] = true
      end
    end
    local uniqueGates = 0
    for _ in pairs(gateNames) do
      uniqueGates = uniqueGates + 1
    end
    assert.are.equal(16, uniqueGates)

    local expectedIslands = {
      { key = "center", x = 0, z = 0 },
      { key = "northwest", x = -150, z = 150 },
      { key = "northeast", x = 150, z = 150 },
      { key = "southwest", x = -150, z = -150 },
      { key = "southeast", x = 150, z = -150 },
    }
    for index, expected in ipairs(expectedIslands) do
      local island = scene.islands[index]
      assert.are.equal(expected.key, island.key)
      assert.are.same({ x = expected.x, y = 0, z = expected.z }, island.center)
      assert.are.same({ x = expected.x, y = 1.2, z = expected.z }, island.chest)
      assert.are.equal(8, #island.trees)
      assert.are.equal(3, #island.shots)
    end

    -- 东港与右上岛同 common/m1/scene_config.lua 完全重合
    local east = scene.harborByDir.east
    assert.are.same(m1.harbor.center, east.center)
    assert.are.same(m1.harbor.boundary, east.boundary)
    assert.are.same(m1.harbor.gates, east.gates)
    assert.are.same(m1.harbor.berthArea, east.berthArea)
    assert.are.same(m1.harbor.berths, east.berths)

    local northeast = scene.islandByKey.northeast
    assert.are.equal(m1.island.name, northeast.name)
    assert.are.same(m1.island.center, northeast.center)
    assert.are.same(m1.island.chest, northeast.chest)
    assert.are.same(m1.island.trees, northeast.trees)
    assert.are.same(m1.island.shots, northeast.shots)

    -- 每次读取返回独立副本
    east.center.x = 999
    assert.are.equal(187.5, sea_map.get_scene().harborByDir.east.center.x)
  end)

  it("提供共享点到线段平方距离计算并正确处理垂足在内、端点夹逼与退化线段", function()
    -- 垂足在线段内部：(5, 3) 到 (0,0)-(10,0) 的距离平方为 9
    assert.is_near(9, sea_map.point_segment_distance_squared(5, 3, 0, 0, 10, 0), 1e-9)
    -- 垂足超出端点：(-3, 4) 到 (0,0)-(10,0) 夹逼至 (0,0)，距离平方为 25
    assert.is_near(25, sea_map.point_segment_distance_squared(-3, 4, 0, 0, 10, 0), 1e-9)
    -- 退化零长线段：(3, 4) 到 (0,0)-(0,0) 距离平方为 25
    assert.is_near(25, sea_map.point_segment_distance_squared(3, 4, 0, 0, 0, 0), 1e-9)
  end)

  it("生成全部 20 段港岛航线并精确匹配近岛 8 条、中岛 4 条与远岛 8 条航时", function()
    local scene = sea_map.get_scene()
    assert.are.equal(20, #scene.routes)

    local expectedNearSeconds = math.sqrt(37.5 ^ 2 + 150 ^ 2) / 10
    local expectedCenterSeconds = 187.5 / 10
    local expectedFarSeconds = math.sqrt(337.5 ^ 2 + 150 ^ 2) / 10

    local counts = { near = 0, center = 0, far = 0 }
    local seen = {}
    for _, route in ipairs(scene.routes) do
      local key = route.harborDir .. "->" .. route.islandKey
      assert.is_nil(seen[key], "重复航线：" .. key)
      seen[key] = route
      counts[route.tier] = (counts[route.tier] or 0) + 1
      if route.tier == "near" then
        assert.is_near(expectedNearSeconds, route.travelSeconds, 1e-9)
        assert.is_near(15.4616, route.travelSeconds, 1e-4)
      elseif route.tier == "center" then
        assert.is_near(expectedCenterSeconds, route.travelSeconds, 1e-9)
        assert.are.equal(18.75, route.travelSeconds)
      elseif route.tier == "far" then
        assert.is_near(expectedFarSeconds, route.travelSeconds, 1e-9)
        assert.is_near(36.9332, route.travelSeconds, 1e-4)
      else
        error("未知航线层级：" .. tostring(route.tier))
      end
    end

    assert.are.same({ near = 8, center = 4, far = 8 }, counts)
    assert.are.equal("near", seen["east->northeast"].tier)
    assert.are.equal("center", seen["east->center"].tier)
    assert.are.equal("far", seen["east->northwest"].tier)
    assert.are.equal("near", seen["north->northwest"].tier)
    assert.are.equal("far", seen["north->southeast"].tier)

    local faster = sea_map.get_routes(scene, 20)
    assert.are.equal(20, #faster)
    assert.is_near(expectedCenterSeconds / 2, faster[1].travelSeconds, 1e-9)
    assert.has_error(function() sea_map.get_routes(scene, 0) end)
    assert.has_error(function() sea_map.get_routes(scene, -5) end)
    assert.has_error(function() sea_map.get_routes(scene, 0 / 0) end)
  end)

  it("normalize_scene 无缝兼容 M1 单港单岛与 M3 五岛四港，且隔离输入变更并拒绝非法场景", function()
    local m1Raw = m1_scene_config.get_scene()
    local m1Norm = sea_map.normalize_scene(m1Raw)

    assert.are.same(m1Raw.sea, m1Norm.sea)
    assert.are.equal(1, #m1Norm.harbors)
    assert.are.equal(1, #m1Norm.islands)
    assert.are.equal("east", m1Norm.harbors[1].dir)
    assert.are.equal("harbor_east", m1Norm.harbors[1].id)
    assert.are.same(m1Raw.harbor.center, m1Norm.harbor.center)
    assert.are.same(m1Raw.harbor.boundary, m1Norm.harbors[1].boundary)
    assert.are.same(m1Raw.island.center, m1Norm.island.center)
    assert.are.same(m1Raw.island.chest, m1Norm.islands[1].chest)
    assert.are.equal(4, #m1Norm.gates)
    assert.are.equal(8, #m1Norm.trees)
    assert.are.equal(1, #m1Norm.chests)
    assert.are.equal(1, #m1Norm.routes)
    assert.is_near(math.sqrt(37.5 ^ 2 + 150 ^ 2) / 10, m1Norm.routes[1].travelSeconds, 1e-9)

    -- 不与原输入共享可变引用
    m1Norm.harbors[1].center.x = -123
    assert.are.equal(187.5, m1Raw.harbor.center.x)

    local m3Raw = sea_map.get_scene()
    local m3Norm = sea_map.normalize_scene(m3Raw)
    assert.are.equal(4, #m3Norm.harbors)
    assert.are.equal(5, #m3Norm.islands)
    assert.are.equal(16, #m3Norm.gates)
    assert.are.equal(40, #m3Norm.trees)
    assert.are.equal(5, #m3Norm.chests)
    assert.are.equal(20, #m3Norm.routes)
    assert.are.same(m3Raw.harborByDir.north.center, m3Norm.harborByDir.north.center)
    assert.are.same(m3Raw.islandByKey.southwest.chest, m3Norm.islandByKey.southwest.chest)

    assert.has_error(function() sea_map.normalize_scene(nil) end)
    assert.has_error(function() sea_map.normalize_scene({}) end)
    assert.has_error(function() sea_map.normalize_scene({ sea = { minX = 10, maxX = -10, minZ = -10, maxZ = 10 } }) end)
  end)
end)

describe("M3 多港多岛障碍判定（sea_obstacles）", function()
  it("对全部 4 港中心、港内点、港界外缓冲与全部 5 岛拒绝漂流瓶与迷航落点", function()
    local m3Scene = sea_map.get_scene()
    local obstacles = sea_obstacles.build(m3Scene)

    assert.are.equal(4, #obstacles.harbors)
    assert.are.equal(5, #obstacles.islands)
    assert.are.equal(5, #obstacles.chests)

    -- 全部 4 港中心、港内偏移点、边界点与门外贴近缓冲点全部拒绝
    for _, harbor in ipairs(m3Scene.harbors) do
      local c = harbor.center
      local inside = { x = c.x + 10, z = c.z - 8 }
      local onEdge = harbor.boundary[1]
      local nearWallOutside = { x = c.x + 27.5, z = c.z }

      assert.is_true(sea_obstacles.in_any_harbor(obstacles, c, 0))
      assert.is_true(sea_obstacles.in_any_harbor(obstacles, inside, 0))
      assert.is_true(sea_obstacles.in_any_harbor(obstacles, onEdge, 0))
      assert.is_false(sea_obstacles.in_any_harbor(obstacles, nearWallOutside, 0))
      assert.is_true(sea_obstacles.in_any_harbor(obstacles, nearWallOutside, 1))

      for _, point in ipairs({ c, inside, onEdge, nearWallOutside }) do
        assert.is_false(sea_obstacles.valid_bottle_position(obstacles, point, 0.5))
        assert.is_false(sea_obstacles.valid_drift_position(obstacles, point, {}))
      end
    end

    -- 全部 5 岛中心与半径内点全部拒绝
    for _, island in ipairs(m3Scene.islands) do
      local c = island.center
      local insideIsland = { x = c.x + 15, z = c.z - 15 }
      assert.is_true(sea_obstacles.in_any_island(obstacles, c, 0))
      assert.is_true(sea_obstacles.in_any_island(obstacles, insideIsland, 0))
      assert.is_false(sea_obstacles.valid_bottle_position(obstacles, c, 0.5))
      assert.is_false(sea_obstacles.valid_bottle_position(obstacles, insideIsland, 0.5))
      assert.is_false(sea_obstacles.valid_drift_position(obstacles, c, {}))
      assert.is_false(sea_obstacles.valid_drift_position(obstacles, insideIsland, {}))
    end

    -- 开阔海面合法点通过，迷航额外排除近距其他舰船与海面边界
    local openSea = { x = 75, z = 75 }
    assert.is_true(sea_obstacles.valid_bottle_position(obstacles, openSea, 0.5))
    assert.is_true(sea_obstacles.valid_drift_position(obstacles, openSea, { { x = 85, z = 75 } }))
    assert.is_false(sea_obstacles.valid_drift_position(obstacles, openSea, { { x = 80, z = 75 } }))
    assert.is_false(sea_obstacles.valid_bottle_position(obstacles, { x = 299.5, z = 0 }, 0.5))
    assert.is_false(sea_obstacles.valid_bottle_position(obstacles, { x = 0 / 0, z = 0 }, 0.5))
    assert.is_false(sea_obstacles.valid_drift_position(obstacles, { x = -298, z = 0 }, {}))
  end)

  it("兼容 M1 单港单岛输入并通过确定性抽样找到有效落点", function()
    local m1Obstacles = sea_obstacles.build(m1_scene_config.get_scene())
    assert.are.equal(1, #m1Obstacles.harbors)
    assert.are.equal(1, #m1Obstacles.islands)
    assert.is_true(sea_obstacles.valid_bottle_position(m1Obstacles, { x = 0, z = 0 }, 0.5))
    assert.is_false(sea_obstacles.valid_bottle_position(m1Obstacles, { x = 187.5, z = 0 }, 0.5))
    assert.is_false(sea_obstacles.valid_bottle_position(m1Obstacles, { x = 150, z = 150 }, 0.5))

    local m3Obstacles = sea_obstacles.build(sea_map.get_scene())
    local calls = 0
    local function deterministic_random(low, high)
      calls = calls + 1
      return low + (calls * 53 % (high - low + 1))
    end
    local picked = assert(sea_obstacles.search(m3Obstacles, deterministic_random, 1.5, function(point)
      return sea_obstacles.valid_bottle_position(m3Obstacles, point, 0.5)
    end))
    assert.is_true(sea_obstacles.valid_bottle_position(m3Obstacles, picked, 0.5))

    assert.has_error(function()
      sea_obstacles.search(m3Obstacles, function(low) return low - 1 end, 1.5, function() return true end)
    end)
  end)
end)
