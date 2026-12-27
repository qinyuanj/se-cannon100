local scene_config = require("common.m1.scene_config")
local geometry = require("server.rules.combat_geometry")

local SIZE = { x = 3.2, y = 1.4, z = 5.6 }

local function point(x, y, z)
  return { x = x, y = y, z = z }
end

local function pose(x, y, z, headingDeg)
  return { position = point(x, y, z), headingDeg = headingDeg or 0 }
end

local function near(expected, actual, tolerance)
  assert.is_near(expected, actual, tolerance or 1e-7)
end

describe("M1 港界与门线几何", function()
  local scene = scene_config.get_scene()
  local harbor = scene.harbor

  it("凸多边形港内、压边、压顶点算内，忽略高度", function()
    assert.is_true(geometry.in_harbor(harbor, point(harbor.center.x, 0, harbor.center.z)))
    assert.is_true(geometry.in_harbor(harbor, point(harbor.center.x, 50, harbor.center.z)))
    local a, b = harbor.boundary[1], harbor.boundary[2]
    assert.is_true(geometry.in_harbor(harbor, point(a.x, -10, a.z)))
    assert.is_true(geometry.in_harbor(harbor, point((a.x + b.x) / 2, 30, (a.z + b.z) / 2)))
    assert.is_false(geometry.in_harbor(harbor, point(harbor.center.x - 27.001, 0, 0)))
    assert.is_false(geometry.in_harbor(harbor, point(a.x - 0.01, 0, a.z + 0.01)))
  end)

  it("线段港内区间覆盖穿越、起点在内、终点在内与单点擦顶点", function()
    local t0, t1 = geometry.harbor_interval(harbor, point(150, 8, 0), point(230, -4, 0))
    near(10.5 / 80, t0)
    near(64.5 / 80, t1)

    t0, t1 = geometry.harbor_interval(harbor, point(harbor.center.x, 0, 0), point(150, 0, 0))
    near(0, t0)
    near(27 / 37.5, t1)

    t0, t1 = geometry.harbor_interval(harbor, point(150, 0, 0), point(harbor.center.x, 0, 0))
    near(10.5 / 37.5, t0)
    near(1, t1)

    -- 沿顶点 (178.5, 27) 的外法向锥内支撑线（22.5°）擦过顶点，区间退化成一个接触点。
    local dx, dz = math.cos(math.rad(22.5)), math.sin(math.rad(22.5))
    t0, t1 = geometry.harbor_interval(harbor, point(178.5 - 20 * dx, 0, 27 - 20 * dz), point(178.5 + 20 * dx, 0, 27 + 20 * dz))
    assert.is_not_nil(t0)
    near(0.5, t0, 1e-6)
    near(t0, t1, 1e-6)
  end)

  it("线段完全在港外或与港界平行在外时返回 nil", function()
    assert.is_nil(geometry.harbor_interval(harbor, point(100, 0, 0), point(140, 0, 0)))
    assert.is_nil(geometry.harbor_interval(harbor, point(150, 0, 100), point(230, 0, 100)))
    -- 东北门外侧平行于门线（x + z = 223.5）的切线，穿过八边形包围盒但不进入八边形。
    assert.is_nil(geometry.harbor_interval(harbor, point(140, 0, 90), point(230, 0, 0)))
    assert.is_nil(geometry.harbor_interval(harbor, point(140, 0, 90.001), point(230, 0, 0.001)))
  end)

  it("门线全高度挡弹并返回最早门名，支持起点重叠与端点擦角", function()
    local gate = harbor.gates[1]
    local midX, midZ = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    local t, name = geometry.gate_contact(harbor, point(midX - 5, 100, midZ + 5), point(midX + 5, -20, midZ - 5))
    near(0.5, t)
    assert.are.equal(gate.name, name)

    t, name = geometry.gate_contact(harbor, point(midX, 5, midZ), point(midX, -5, midZ))
    near(0, t)
    assert.are.equal(gate.name, name)

    t, name = geometry.gate_contact(harbor, point(gate.a.x - 2, 0, gate.a.z - 2), point(gate.a.x, 3, gate.a.z))
    near(1, t)
    assert.are.equal(gate.name, name)

    -- 从西北门外斜穿港心直奔东南门，先碰到的西北门胜出。
    local westGate = harbor.gates[1]
    local from = point(midX - 10, 1, midZ + 10)
    local to = point(midX + 46, 2, midZ - 46)
    t, name = geometry.gate_contact(harbor, from, to)
    near(10 / 56, t, 1e-6)
    assert.are.equal(westGate.name, name)

    -- 与西北门平行在外侧（x - z = 155.5 > 151.5），以及沿延长线停在端点外，均不接触。
    assert.is_nil(geometry.gate_contact(harbor, point(142, 0, -13.5), point(172, 0, 16.5)))
    assert.is_nil(geometry.gate_contact(harbor, point(gate.a.x - 3, 0, gate.a.z - 3), point(gate.a.x - 0.01, 0, gate.a.z - 0.01)))
  end)

  it("共线重叠门线时取最早重叠比例，零长或完全未触门不误判", function()
    local gate = harbor.gates[1]
    local dx, dz = gate.b.x - gate.a.x, gate.b.z - gate.a.z
    local from = point(gate.a.x - dx * 0.25, 0, gate.a.z - dz * 0.25)
    local to = point(gate.a.x + dx * 0.25, 0, gate.a.z + dz * 0.25)
    local t, name = geometry.gate_contact(harbor, from, to)
    near(0.5, t)
    assert.are.equal(gate.name, name)

    t, name = geometry.gate_contact(harbor, point(gate.a.x, 3, gate.a.z), point(gate.a.x, 4, gate.a.z))
    near(0, t)
    assert.are.equal(gate.name, name)

    assert.is_nil(geometry.gate_contact(harbor, point(gate.a.x - dx, 0, gate.a.z - dz), point(gate.a.x - dx * 0.5, 0, gate.a.z - dz * 0.5)))
  end)

  it("零长门线检测按点到线段距离判断，港心和延长线投影内点不误判", function()
    local gate = harbor.gates[1]
    local midX, midZ = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    -- 港心投影落在西北门上（参数 u = 0.5），但不在门线上，零长段必须返回 nil。
    local centerX, centerZ = harbor.center.x, harbor.center.z
    assert.is_true(geometry.gate_contact(harbor, point(centerX, 0, centerZ), point(centerX, 10, centerZ)) == nil)
    assert.is_nil(geometry.gate_contact(harbor, point(centerX, 0, centerZ), point(centerX, 0, centerZ)))

    local t, name = geometry.gate_contact(harbor, point(midX, 0, midZ), point(midX, 3, midZ))
    near(0, t)
    assert.are.equal(gate.name, name)

    -- 距门线仅 1mm、投影 u 在 [0,1] 内的零长点，不能被门线粗细容差吞掉。
    local dx, dz = gate.b.x - gate.a.x, gate.b.z - gate.a.z
    local offX, offZ = -dz / math.sqrt(dx * dx + dz * dz) * 0.001, dx / math.sqrt(dx * dx + dz * dz) * 0.001
    assert.is_nil(geometry.gate_contact(harbor, point(midX + offX, 0, midZ + offZ), point(midX + offX, 0, midZ + offZ)))
  end)
end)

describe("M1 海界首次触界", function()
  local sea = scene_config.get_scene().sea

  it("港外海线返回首次触界比例，端点触界与角点擦界都计入", function()
    local t = geometry.sea_exit(sea, point(0, 30, 0), point(350, -10, 0))
    near((300 - 0) / 350, t)
    near(1, geometry.sea_exit(sea, point(0, 0, 0), point(300, 0, 0)))
    near(1, geometry.sea_exit(sea, point(0, 0, 0), point(-300, 0, -262.5)))
    assert.is_nil(geometry.sea_exit(sea, point(-10, 0, -10), point(10, 0, 10)))
  end)

  it("起点越界或起点压海界都返回 0", function()
    near(0, geometry.sea_exit(sea, point(301, 0, 0), point(0, 0, 0)))
    near(0, geometry.sea_exit(sea, point(0, 0, -300), point(0, 0, 0)))
    near(0, geometry.sea_exit(sea, point(300, 50, 0), point(0, 0, 0)))
  end)
end)

describe("M1 长方体船身扫掠与溅射距离", function()
  it("位姿插值沿最短水平旋转路径且不修改输入", function()
    local startPose = pose(0, 0, 0, 350)
    local endPose = pose(10, 4, -6, 10)
    local mid = geometry.interpolate_pose(startPose, endPose, 0.5)
    assert.are.same(point(5, 2, -3), mid.position)
    near(0, mid.headingDeg % 360)
    near(355, geometry.interpolate_pose(startPose, endPose, 0.25).headingDeg)
    near(90, geometry.interpolate_pose(pose(0, 0, 0, 0), pose(0, 0, 0, 180), 0.5).headingDeg)
    near(90, geometry.interpolate_pose(pose(0, 0, 0, 0), pose(0, 0, 0, -180), 0.5).headingDeg)
    assert.are.equal(350, startPose.headingDeg)
    assert.are.equal(10, endPose.headingDeg)
  end)

  it("溅射平方距离以盒中心为船心水线，内部与表面为 0，外部按最近点计算", function()
    near(0, geometry.hull_distance_squared(point(0, 0, 0), pose(0, 0, 0, 0), SIZE))
    near(0, geometry.hull_distance_squared(point(1.6, 0.7, -2.8), pose(0, 0, 0, 0), SIZE))
    near(4, geometry.hull_distance_squared(point(3.6, 0, 0), pose(0, 0, 0, 0), SIZE), 1e-9)
    near(0.25, geometry.hull_distance_squared(point(1.6 + 0.3, 0.7 + 0.4, 0), pose(0, 0, 0, 0), SIZE), 1e-9)

    -- heading 90 时船头 +Z 转到世界 +X，长半轴 2.8 沿世界 X 方向。
    local turned = pose(10, 0, 20, 90)
    near(0, geometry.hull_distance_squared(point(12.8, 0, 20), turned, SIZE))
    near(1, geometry.hull_distance_squared(point(13.8, 0, 20), turned, SIZE), 1e-9)
    near(4, geometry.hull_distance_squared(point(10, 0, 20 + 1.6 + 2), turned, SIZE), 1e-9)
  end)

  it("静态船体按航向取长宽半轴，支持半径外扩与贴面接触", function()
    local staticPose = pose(0, 0, 0, 0)
    near(8.4 / 20, geometry.hull_contact(point(-10, 0, 0), point(10, 0, 0), staticPose, staticPose, SIZE, 0))
    local turnedPose = pose(0, 0, 0, 90)
    near(7.2 / 20, geometry.hull_contact(point(-10, 0, 0), point(10, 0, 0), turnedPose, turnedPose, SIZE, 0))
    near(7.9 / 20, geometry.hull_contact(point(-10, 0, 0), point(10, 0, 0), staticPose, staticPose, SIZE, 0.5))
    near(4.3 / 10, geometry.hull_contact(point(0, 5, 0), point(0, -5, 0), staticPose, staticPose, SIZE, 0))
  end)

  it("垂直线、端点触达、起点重叠和零长段均按真实盒体处理", function()
    local staticPose = pose(0, 0, 0, 0)
    near(4.3 / 10, geometry.hull_contact(point(0, 5, 0), point(0, -5, 0), staticPose, staticPose, SIZE, 0))
    assert.is_nil(geometry.hull_contact(point(0, 5, 0), point(0, 0.71, 0), staticPose, staticPose, SIZE, 0))
    near(1, geometry.hull_contact(point(-5, 0, 0), point(-1.6, 0, 0), staticPose, staticPose, SIZE, 0))
    near(0, geometry.hull_contact(point(0, 0, 0), point(20, 0, 0), staticPose, staticPose, SIZE, 0))
    near(0, geometry.hull_contact(point(1.6 + 0.4, 0, 0), point(5, 0, 0), staticPose, staticPose, SIZE, 0.5))
    assert.is_nil(geometry.hull_contact(point(1.6 + 0.51, 0, 0), point(1.6 + 0.51, 0, 0), staticPose, staticPose, SIZE, 0.5))
  end)

  it("弹体半径按圆角盒膨胀，外扩盒角处的擦过不误判命中", function()
    local staticPose = pose(0, 0, 0, 0)
    local radius = 0.5
    -- 角心 (-1.6, -2.8)，z = -3.1 时与半径 0.5 圆交于 dx = ±0.4，圆角入点为 x = -2.0 而非外扩直角 -2.1。
    local t = geometry.hull_contact(point(-4, 0, -3.1), point(0, 0, -3.1), staticPose, staticPose, SIZE, radius)
    near(0.5, t, 1e-5)

    -- (-2.05, -3.25) 落在外扩 AABB 内，但距真实角点 sqrt(0.45^2 + 0.45^2) > 0.5。
    assert.is_nil(geometry.hull_contact(point(-2.05, 0, -3.25), point(-2.06, 0, -3.26), staticPose, staticPose, SIZE, radius))
    assert.is_nil(geometry.hull_contact(point(-4, 0, -3.3001), point(0, 0, -3.3001), staticPose, staticPose, SIZE, radius))
    near(0, geometry.hull_contact(point(-1.6 - 0.5, 0, -2.8), point(-1.6 - 0.5, 0, -2.8), staticPose, staticPose, SIZE, radius))
    near(1, geometry.hull_contact(point(-1.8, 0, 2.88), point(-1.66, 0, 2.88), staticPose, staticPose, SIZE, 0.1))
  end)

  it("移动船体使用弹与船的相对位移，同向同速不产生接触", function()
    local startPose, endPose = pose(4, 0, 0, 0), pose(0, 0, 0, 0)
    local t = geometry.hull_contact(point(-10, 0, 0), point(0, 0, 0), startPose, endPose, SIZE, 0)
    near(12.4 / 14, t, 1e-5)

    local fleeingStart, fleeingEnd = pose(-4, 0, 0, 0), pose(0, 0, 0, 0)
    assert.is_nil(geometry.hull_contact(point(-10, 0, 0), point(-2, 0, 0), fleeingStart, fleeingEnd, SIZE, 0))

    -- 弹与船以相同速度平移：相对位置不变，始终平行掠过。
    local moveStart, moveEnd = pose(0, 0, 0, 0), pose(30, 0, 0, 0)
    assert.is_nil(geometry.hull_contact(point(0, 0, 10), point(30, 0, 10), moveStart, moveEnd, SIZE, 0.5))
  end)

  it("转向船体沿最短路径旋转，急转扫过端点不相交的目标", function()
    local startPose, endPose = pose(0, 0, 0, 0), pose(0, 0, 0, 170)
    -- 该点距盒心约 2.35，在 0° 与 170° 朝向均在盒外，但转向过程中被船舷扫过。
    local target = point(2.3, 0, 0.5)
    assert.is_true(geometry.hull_distance_squared(target, startPose, SIZE) > 0)
    assert.is_true(geometry.hull_distance_squared(target, endPose, SIZE) > 0)
    local t = geometry.hull_contact(target, target, startPose, endPose, SIZE, 0)
    assert.is_not_nil(t)
    assert.is_true(t > 0 and t < 1)
    near(0, geometry.hull_distance_squared(target, geometry.interpolate_pose(startPose, endPose, t), SIZE), 1e-5)

    -- 静止点位于外扩盒角外、转向扫掠圆内，不能被固定外扩盒或端点检测误判。
    local cornerTarget = point(-2.9, 0, 0.6)
    local turn90Start, turn90End = pose(0, 0, 0, 0), pose(0, 0, 0, 180)
    local cornerT = geometry.hull_contact(cornerTarget, cornerTarget, turn90Start, turn90End, SIZE, 0)
    assert.is_not_nil(cornerT)
    near(0, geometry.hull_distance_squared(cornerTarget, geometry.interpolate_pose(turn90Start, turn90End, cornerT), SIZE), 1e-5)
  end)
end)
