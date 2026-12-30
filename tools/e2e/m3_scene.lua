-- 仅 plan 在本地加载仓库模块。编辑态由 m3_scene.ps1 注入同一份布局和已校准的 AG5、AH9 样板。
local scene = {}
local EXIT_RUN = 12 -- 与 m1_scene_probe 的门外扫掠终点一致。

local function distance(a, b)
  return math.sqrt((b.x - a.x)^2 + (b.z - a.z)^2)
end

local function along(a, b, length)
  local ratio = length / distance(a, b)
  return { x = a.x + (b.x - a.x) * ratio, z = a.z + (b.z - a.z) * ratio }
end

local function midpoint(a, b)
  return { x = (a.x + b.x) / 2, z = (a.z + b.z) / 2 }
end

-- 海图的航时连两中心，近岛和中央岛的直线会穿本港岩岸。实际净空检查从门心驶到岛外。
local function approach(route, harbor, orbit)
  local best, middle, gate = math.huge
  for _, candidate in ipairs(harbor.gates) do
    local center = midpoint(candidate.a, candidate.b)
    local length = distance(center, route.to)
    if length < best then
      best, middle, gate = length, center, candidate.name
    end
  end
  local outside = along(middle, harbor.center, -EXIT_RUN)
  return {
    id = route.id, from = route.from, gate = gate, middle = middle, outside = outside,
    stop = along(route.to, outside, orbit),
  }
end

function scene.plan()
  local map = require("common.domain.sea_map").get_scene()
  local orbit = require("common.domain.route_config").ORBIT_OFFSET_METERS
  local hull = require("common.domain.ship_stats").hull(7, 10)
  local router = require("server.rules.harbor_router")
  local margin = 2 * router.SHORE_BUFFER_METERS + router.SHIP_BUFFER
  local manifest = require("common.assets.migrated_manifest")
  local ballistics = require("common.domain.ballistics")
  local arc = {}
  for i = 0, 200 do arc[i + 1] = ballistics.cannon_arc(i / 200) end
  local sites, routes = {}, {}
  for _, island in ipairs(map.islands) do
    island.root = island.name
    island.source = map.island.name
    island.origin = map.island.center
    island.sample = island == map.island
    sites[#sites + 1] = island
  end
  for _, harbor in ipairs(map.harbors) do
    harbor.root = harbor.id
    harbor.source = map.harbor.id
    harbor.origin = map.harbor.center
    harbor.sample = harbor == map.harbor
    sites[#sites + 1] = harbor
  end
  for i, route in ipairs(map.routes) do
    routes[i] = approach(route, map.harborByDir[route.harborDir], orbit)
  end
  return {
    arc = arc, muzzleY = manifest.get_entry(manifest.DEFAULT_SHIP_KEY).calibration.muzzleOffset.y,
    gateMesh = require("common.assets.official_catalog").get_entry("scene_harbor_forcefield_gate").assetUri,
    sites = sites, routes = routes, widthRequired = 2 * hull.size.x + margin,
    sweepWidth = 4 * hull.radius + margin, reach = hull.reach,
  }
end

local SITE_MARK = "M3SceneSite"

local function unique(parent, name, kind)
  local result
  for _, child in ipairs(parent:GetChildren()) do
    if child.Name == name then
      assert(not result and child:GetUnitType() == kind, "重复或类型不符 " .. name)
      result = child
    end
  end
  return result
end

function scene.inspect(world, site)
  local root = unique(world, site.root, site.gates and "Folder" or "ModelUnit")
  if site.sample then
    assert(root, "缺少样板 " .. site.root)
    return "sample", root
  end
  if not root then return "missing" end
  assert(root.GetAttribute and root:GetAttribute(SITE_MARK) == site.id, "同名根没有本单归属 " .. site.root)
  return "owned", root
end

local function clone_named(source, name, position, vector)
  -- ModelUnit 的 Scale 属性是标量，Clone 参数是向量，省略时 SDK 的 GetScale 类型检查会失败。
  local scale = source:GetProperty("Scale")
  if type(scale) == "number" then scale = vector(scale, scale, scale) end
  local copy = assert(source:Clone(position, source:GetRotation(), scale), "无法克隆 " .. source.Name)
  copy:SetName(name)
  return copy
end

local function copy_at(source, parent, name, position, vector)
  local copy = clone_named(source, name, position, vector)
  copy:SetParent(parent)
  return copy
end

local function mark(root, id)
  root:AddAttribute(SITE_MARK, id)
  assert(root:GetAttribute(SITE_MARK) == id, "归属写入失败 " .. root.Name)
end

local function reef_name(site, i)
  if site.sample then return "AH9_" .. i end
  return site.id .. "_reef_" .. i
end

function scene.place(world, vector, site)
  assert(not site.sample, "禁止写入样板 " .. site.root)
  local _, root = scene.inspect(world, site)
  local center = site.center
  if not site.gates then
    if root then return 0 end
    local source = assert(unique(world, site.source, "ModelUnit"))
    root = copy_at(source, world, site.root, vector(center.x, center.y, center.z), vector)
    mark(root, site.id)
    return 1
  end

  local source = assert(unique(world, site.source, "Folder"))
  local added = 0
  if not root then
    root = assert(world:CreateUnit("Folder", { Name = site.root }))
    mark(root, site.id)
    added = 1
  end
  local delta = vector(center.x - site.origin.x, center.y - site.origin.y, center.z - site.origin.z)
  local function complete(kind, oldName, name)
    local unit = assert(unique(source, oldName, kind), oldName)
    local copy = unique(root, name, kind)
    if not copy then
      copy = copy_at(unit, root, name, unit:GetPosition() + delta, vector)
      added = added + 1
    end
    -- 竖立的电墙经 Clone 会丢失偏航角，按样板四元数原位复校。
    if kind == "RenderUnit" then
      assert(copy:GetProperty("RenderMeshId") == unit:GetProperty("RenderMeshId"), name)
      local a, b = copy:GetRotation(), unit:GetRotation()
      local dot = a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
      if math.abs(dot) < 0.999999 then copy:SetRotation(b) end
    end
  end
  for i, gate in ipairs(site.gates) do
    complete("ModelUnit", "AH9_" .. i, reef_name(site, i))
    complete("RenderUnit", site.source .. "_gate_" .. i, gate.name)
  end
  return added
end

local function projected_half(box, x, z)
  return math.abs(x) * box.halfX + math.abs(z) * box.halfZ
end

-- 在离线段最近的方向上做分离轴检查，返回整段与障碍包围盒之间的保守净距下界。
local function leg_clearance(a, b, box)
  local dx, dz = b.x - a.x, b.z - a.z
  local x, z = box.x - a.x, box.z - a.z
  local fraction = math.max(0, math.min(1, (x * dx + z * dz) / (dx * dx + dz * dz)))
  x, z = x - dx * fraction, z - dz * fraction
  local length = math.sqrt(x * x + z * z)
  if length == 0 then return 0 end
  return length - projected_half(box, x, z) / length
end

function scene.route_clearance(route, boxes, reach)
  local nearest, blocker = math.huge, nil
  for _, box in ipairs(boxes) do
    local gap = math.min(
      leg_clearance(route.from, route.middle, box),
      leg_clearance(route.middle, route.outside, box),
      leg_clearance(route.outside, route.stop, box)
    ) - reach
    if gap < nearest then nearest, blocker = gap, box.name end
  end
  return nearest, blocker
end

function scene.gate_clearance(gate, left, right)
  local center = midpoint(gate.a, gate.b)
  local span = distance(gate.a, gate.b)
  local x, z = (gate.b.x - gate.a.x) / span, (gate.b.z - gate.a.z) / span
  local function limit(boxes, sign)
    assert(#boxes > 0, "缺少门侧碰撞 " .. gate.name)
    local gap = span / 2
    for _, box in ipairs(boxes) do
      local alongGate = (box.x - center.x) * x + (box.z - center.z) * z
      gap = math.min(gap, sign * alongGate - projected_half(box, x, z))
    end
    return gap
  end
  local a, b = limit(left, -1), limit(right, 1)
  return a, b, a + b
end

-- 以下为已执行的 sweep16 运行态实测基线，球半径 2.861786；本探针只读复用结果，并非本轮重算。
-- 偶数门 g2/g4 左侧水下斜坡更紧，physical 记录 sweep16 实测范围。
local WIDE = { physical = "22.800", sweep = 19.944, centers = 14.220 }
local SLOPE = { physical = "20.123..20.410", sweep = 17.803, centers = 12.079, left = 4.655, right = 7.424 }

function scene.gate_report(gate, left, right, plan)
  local a, b, total = scene.gate_clearance(gate, left, right)
  local measured = gate.name:match("_[24]$") and SLOPE or WIDE
  local row = string.format("%s|obb=%.5f obb_left=%.5f obb_right=%.5f physical=%s sweep=%.3f centers=%.3f",
    gate.name, total, a, b, measured.physical, measured.sweep, measured.centers)
  if measured.left then
    row = row .. string.format(" left=%.3f right=%.3f", measured.left, measured.right)
  end
  row = row .. string.format(" required=%.3f", plan.sweepWidth)
  assert(measured.sweep >= plan.sweepWidth, "双船扫球净宽不足 " .. row)
  return row
end

function scene.collision(unit, service, vector)
  local name = unit.Name
  local stem, segment = name:match("^(.+)_树干_([1-5])$")
  local rock = name:find("_绿地岩石", 1, true) or name:find("_海岛石头", 1, true)
  local active = stem ~= nil or rock ~= nil
  for _, key in ipairs({ "PhysicsActive", "CanCollide", "CanQuery" }) do
    assert(unit:GetProperty(key) == active, name .. " " .. key)
  end
  if not active then return nil end
  local mesh = unit:GetProperty("PhysicsMeshId")
  assert(mesh and mesh ~= "" and unit:GetProperty("BodyType") == 1, name)
  local extent = service:GetUnitCollisionExtent(unit)
  assert(service:GetUnitCollisionVolume(unit) > 0 and extent[1] > 0 and extent[2] > 0 and extent[3] > 0, name)
  local rotation = unit:GetRotation()
  -- 调试服务给出模型局部轴尺寸。倾斜树干、旋转岩石须先投影到世界 XZ。
  local right = rotation * vector(1, 0, 0)
  local up = rotation * vector(0, 1, 0)
  local forward = rotation * vector(0, 0, 1)
  local function half(axis)
    return (math.abs(right[axis]) * extent[1] + math.abs(up[axis]) * extent[2]
      + math.abs(forward[axis]) * extent[3]) / 2
  end
  local origin = unit:GetPosition()
  local box = {
    name = name, stem = stem, segment = tonumber(segment), x = origin.x, y = origin.y, z = origin.z,
    halfX = half("x"), halfZ = half("z"),
  }
  if stem then
    assert(unit:GetProperty("ModelVisible") == false, name)
    local size = unit:GetProperty("Size")
    local center = origin + up * (size.y / 2)
    box.x, box.y, box.z = center.x, center.y, center.z
    box.base, box.axis, box.length, box.radius = origin, up, size.y, size.x / 2
  end
  return box
end

-- 与 projectile.lua 炮弹半径、M1 的 201 个弧线采样点对齐，树干端部按胶囊保守覆盖。
local SHOT_RADIUS = 0.1

function scene.shot_clearance(shot, chest, stems, plan)
  local y = shot.y + plan.muzzleY
  local nearest, blocker = math.huge, nil
  for i, height in ipairs(plan.arc) do
    local t = (i - 1) / (#plan.arc - 1)
    local x = shot.x + t * (chest.x - shot.x)
    local h = y + t * (chest.y - y) + height
    local z = shot.z + t * (chest.z - shot.z)
    for _, stem in ipairs(stems) do
      local a, b = stem.base, stem.axis
      local dx, dy, dz = x - a.x, h - a.y, z - a.z
      local k = math.max(0, math.min(stem.length, dx * b.x + dy * b.y + dz * b.z))
      local gap = math.sqrt((dx - k * b.x)^2 + (dy - k * b.y)^2 + (dz - k * b.z)^2)
        - stem.radius - SHOT_RADIUS
      if gap < nearest then nearest, blocker = gap, stem.name end
    end
  end
  return nearest, blocker
end

local function matches(actual, expected)
  return math.abs(actual.x - expected.x) < 0.003 and math.abs(actual.y - expected.y) < 0.003
    and math.abs(actual.z - expected.z) < 0.003
end

local function near(actual, expected, name)
  assert(matches(actual, expected), name .. " 位姿偏离海图")
end

-- #106 现图原地板中心 Y=-2，海床中心 Y=-4.3。按绝对标高下沉，重试不累加。
local FLOOR_MARK = "M3SceneRevision"
local FLOOR_Y, SUNK_Y = -2, -10
local FLOOR_SWITCHES = { "PhysicsActive", "CanCollide", "CanTouch", "CastShadow" }
local SHOAL_MARK = "M3SceneShoal"
local SHOALS_PER_BATCH = 8

local function shoal_at(source, parent, name, position, vector, batch)
  local copy = clone_named(source, name, position, vector)
  copy:AddAttribute(SHOAL_MARK, batch)
  assert(copy:GetAttribute(SHOAL_MARK) == batch, "浅滩归属写入失败 " .. name)
  copy:SetParent(parent)
  return copy
end

-- 50258 立起后局部 X 沿 a→b，局部 Z 向上。单岩 AH9_1/3 在奇数门 b 端、偶数门 a 端。
local EXTENSION, WALL_HEIGHT = 2, 6.4
local MESH_WIDTH, MESH_HEIGHT = 10, 20

local function wall_pose(gate, i, vector, anchored)
  local width = distance(gate.a, gate.b)
  local axis = vector((gate.b.x - gate.a.x) / width, 0, (gate.b.z - gate.a.z) / width)
  local extension = anchored and EXTENSION or 0
  local offset = (i % 2 == 1 and 1 or -1) * extension / 2
  local center = midpoint(gate.a, gate.b)
  local position = vector(center.x, gate.a.y + WALL_HEIGHT / 2, center.z) + axis * offset
  return position, vector((width + extension) / MESH_WIDTH, 1, WALL_HEIGHT / MESH_HEIGHT), axis
end

-- M1 样板检查也用于全图分页盘点，复用同一份修订标记和锚固几何。
function scene.sample_layout(world)
  if world:FindFirstChild("大地板"):GetAttribute(FLOOR_MARK) then
    return { shoals = 21, wall_pose = wall_pose }
  end
end

local function render(parent, name)
  local u = assert(unique(parent, name, "RenderUnit"), name)
  assert(u:GetProperty("ModelVisible"), name)
  -- 纯渲染件没有刚体字段，调试服务的几何体积不能推断是否挡船。
  for _, key in ipairs({ "BodyType", "PhysicsMeshId", "PhysicsActive", "CanCollide", "CanTouch", "CanQuery" }) do
    assert(u:GetProperty(key) == nil, name .. " " .. key)
  end
  return u
end

local function inspect_port(port, site, vector, mesh, anchored, partial, changes)
  assert(#port:GetChildren() == 8, site.id .. " 固定件数量异常")
  for i, gate in ipairs(site.gates) do
    local reef = assert(unique(port, reef_name(site, i), "ModelUnit"))
    local center = midpoint(gate.b, site.gates[i % 4 + 1].a)
    near(reef:GetPosition(), vector(center.x, site.center.y, center.z), reef.Name)
    near(reef:GetRotation() * vector(0, 0, 1), vector(0, 0, i <= 2 and 1 or -1), reef.Name)
    assert(math.abs(reef:GetProperty("Scale") - 0.45) < 0.001, reef.Name)

    local wall = render(port, gate.name)
    assert(wall:GetProperty("RenderMeshId") == mesh, gate.name)
    local p, s, axis = wall_pose(gate, i, vector, anchored)
    near(wall:GetRotation() * vector(1, 0, 0), axis, gate.name)
    near(wall:GetRotation() * vector(0, 0, 1), vector(0, 1, 0), gate.name)
    local position, scale = wall:GetPosition(), wall:GetScale()
    if not matches(position, p) or not matches(scale, s) then
      assert(partial, gate.name .. " 位姿偏离海图")
      -- 中断时可能只写完长度；只接受两套已知几何值，禁止覆盖外来移动。
      local otherP, otherS = wall_pose(gate, i, vector, not anchored)
      if not matches(position, p) then near(position, otherP, gate.name) end
      if not matches(scale, s) then near(scale, otherS, gate.name) end
      changes[#changes + 1] = { wall = wall, position = p, scale = s }
    end
  end
end

local function move_walls(changes)
  for _, change in ipairs(changes) do
    change.wall:SetScale(change.scale)
    change.wall:SetPosition(change.position)
  end
end

local function check_copy(copy, source, position, batch)
  local name = copy.Name
  assert(batch and copy:GetAttribute(SHOAL_MARK) == batch and #copy:GetChildren() == 0,
    "浅滩归属或子树不符 " .. name)
  near(copy:GetPosition(), position, name)
  near(copy:GetScale(), source:GetScale(), name)
  local a, b = copy:GetRotation(), source:GetRotation()
  assert(math.abs(a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w) > 0.999999, name)
  for _, key in ipairs({ "RenderMeshId", "SkinId", "ModelAlpha", "CastShadow" }) do
    assert(copy:GetProperty(key) == source:GetProperty(key), name .. " " .. key)
  end
  local color, sample = copy:GetProperty("ModelColor1"), source:GetProperty("ModelColor1")
  for _, channel in ipairs({ "r", "g", "b" }) do
    assert(math.abs(color[channel] - sample[channel]) < 0.001, name .. " ModelColor1")
  end
end

local function shoals(world, vector, plan, batch)
  local sea = assert(unique(world, "sea_environment", "Folder"))
  render(sea, "seabed_deep")
  local entries = {}
  local copies = 0
  for _, site in ipairs(plan.sites) do
    if not site.sample then
      local center, origin = site.center, site.origin
      local delta = vector(center.x - origin.x, center.y - origin.y, center.z - origin.z)
      for i = 1, site.gates and #site.gates or 1 do
        local suffix = site.gates and "_" .. i or ""
        local name = "shoal_" .. site.id .. suffix
        local sourceName = site.gates and "shoal_harbor" .. suffix or "shoal_island_ag5"
        local source = render(sea, sourceName)
        local position = source:GetPosition() + delta
        local copy = sea:FindFirstChild(name)
        if copy then
          check_copy(render(sea, name), source, position, batch)
          copies = copies + 1
        end
        entries[#entries + 1] = { source = source, copy = copy, name = name, position = position }
      end
    end
  end
  assert(#sea:GetChildren() == 6 + copies, "海底浅滩件数量异常")
  return entries, sea, copies
end

local function set_floor(floor, vector, restore)
  local position = floor:GetPosition()
  local y = restore and FLOOR_Y or SUNK_Y
  for _, key in ipairs(FLOOR_SWITCHES) do
    if floor:GetProperty(key) ~= restore then floor:SetProperty(key, restore) end
    assert(floor:GetProperty(key) == restore, "大地板 " .. key)
  end
  if position.y ~= y then floor:SetPosition(vector(position.x, y, position.z)) end
end

local function inspect_floor(world, strict)
  local floor = assert(unique(world, "大地板", "WorldUnit"), "缺少大地板")
  local owner = floor:GetAttribute(FLOOR_MARK)
  local position = floor:GetPosition()
  assert(floor:GetProperty("ModelVisible") == false and floor:GetProperty("CanQuery") == false, "地板可见或可查")
  if not owner or strict then
    assert(position.y == (owner and SUNK_Y or FLOOR_Y), "大地板标高异常")
    for _, key in ipairs(FLOOR_SWITCHES) do
      assert(floor:GetProperty(key) == (not owner), "大地板 " .. key)
    end
  else
    assert(position.y == FLOOR_Y or position.y == SUNK_Y, "地板标高偏离原图")
  end
  return floor, owner, position.y
end

function scene.repair(world, vector, plan, mode, batch, group)
  local checking = mode == "Check"
  local undo = mode == "Rollback" or mode == "UndoPlan"
  local floor, owner, y = inspect_floor(world, checking)
  assert(not batch or not owner or owner == batch, "修订批次不符")
  local entries, sea, copies = shoals(world, vector, plan, owner)
  local anchored = not undo and (not checking or owner ~= nil)
  local changes = {}
  for _, site in ipairs(plan.sites) do
    if site.gates then
      local _, port = scene.inspect(world, site)
      inspect_port(port, site, vector, plan.gateMesh, anchored, not checking, changes)
    end
  end
  if checking then
    assert(not batch or owner, "缺少修订批次")
    assert(copies == (owner and #entries or 0), "浅滩不齐")
    if not owner then return {} end
    return { string.format("revision=%s floorY=%g shoals=%d walls=16", owner, y, 5 + copies) }
  end
  if mode == "Plan" or mode == "UndoPlan" then
    return { string.format("大地板|Y=%.3f -> %g shoals=%+d walls=%d", y, undo and FLOOR_Y or SUNK_Y,
      undo and -copies or #entries - copies, #changes) }
  end
  assert(batch, "缺少修订批次")
  if mode == "Rollback" then
    if owner then
      move_walls(changes)
      for _, entry in ipairs(entries) do
        if entry.copy then entry.copy:Destroy() end
      end
      set_floor(floor, vector, true)
      floor:RemoveAttribute(FLOOR_MARK)
    end
    return
  end
  if mode == "Walls" then
    assert(copies == #entries, "须先补齐浅滩")
    return move_walls(changes)
  end
  if mode == "Shoals" then
    assert(owner and y == SUNK_Y, "须先完成地板消雷")
    for i, entry in ipairs(entries) do
      if not entry.copy and math.ceil(i / SHOALS_PER_BATCH) == group then
        shoal_at(entry.source, sea, entry.name, entry.position, vector, batch)
      end
    end
    return
  end
  assert(mode == "Floor", "未知修订操作")
  if not owner then
    floor:AddAttribute(FLOOR_MARK, batch)
    assert(floor:GetAttribute(FLOOR_MARK) == batch, "地板归属写入失败")
  end
  set_floor(floor, vector, false)
end

local STATIC_COUNTS = { visual = 394, obstacles = 649, spawns = 2 }
local VISUAL_LAYER_ROOT = "sea_visual_layer"
local VISUAL_LAYER_OWNER_ATTR = "VisualLayerOwner"
local VISUAL_LAYER_FORBIDDEN_NAMES = { "_树干_", "_绿地岩石", "_海岛石头", "出生点" }
local RENDER_FORBIDDEN_FIELDS = { "BodyType", "PhysicsMeshId", "PhysicsActive", "CanCollide", "CanTouch", "CanQuery" }

local function static_value(unit)
  local value = unit:GetProperty("IsStaticOptimization")
  assert(type(value) == "boolean", unit.Name .. " 缺少 IsStaticOptimization")
  return value
end

local function assert_visual_layer_name(name, path)
  for _, token in ipairs(VISUAL_LAYER_FORBIDDEN_NAMES) do
    assert(not name:find(token, 1, true), "视觉层命中禁用命名 " .. path)
  end
end

local function static_targets(world, plan)
  local sites = {}
  for _, site in ipairs(plan.sites) do
    assert(scene.inspect(world, site), "缺少岛港 " .. site.id)
    sites[site.root] = true
  end
  local targets = { visual = {}, visual_layer = {}, obstacles = {}, spawns = {} }
  local floor
  local function add(group, unit, path)
    targets[group][#targets[group] + 1] = { unit = unit, path = path }
  end
  local function visit_visual_layer(unit, path)
    assert_visual_layer_name(unit.Name, path)
    local kind = unit:GetUnitType()
    assert(kind ~= "SpawnLocationUnit", "视觉层禁止包含出生点 " .. path)
    if kind == "RenderUnit" then
      for _, key in ipairs(RENDER_FORBIDDEN_FIELDS) do
        assert(unit:GetProperty(key) == nil, path .. " 非纯渲染 " .. key)
      end
      assert(unit:GetProperty("CastShadow") == false, path .. " CastShadow 未关闭")
      add("visual_layer", unit, path)
    elseif kind == "WorldUnit" then
      assert(unit.Name ~= "大地板", "视觉层禁止包含大地板 " .. path)
      for _, key in ipairs({ "PhysicsActive", "CanCollide", "CanQuery", "CanTouch", "CastShadow" }) do
        assert(unit:GetProperty(key) == false, path .. " 视觉件开关未关闭 " .. key)
      end
      add("visual_layer", unit, path)
    end
    for _, child in ipairs(unit:GetChildren()) do
      visit_visual_layer(child, path .. "/" .. child.Name)
    end
  end
  local function visit(unit, path, inSite)
    local kind = unit:GetUnitType()
    if kind == "RenderUnit" then
      for _, key in ipairs(RENDER_FORBIDDEN_FIELDS) do
        assert(unit:GetProperty(key) == nil, path .. " 非纯渲染 " .. key)
      end
      add("visual", unit, path)
    elseif kind == "SpawnLocationUnit" then
      add("spawns", unit, path)
    elseif kind == "WorldUnit" then
      local active = unit:GetProperty("PhysicsActive")
      assert(type(active) == "boolean", path .. " 缺少 PhysicsActive")
      if unit.Name == "大地板" then
        assert(not floor, "重复大地板")
        floor = unit
      elseif active then
        assert(inSite, path .. " 位于岛港外")
        assert(unit:GetProperty("CanCollide") == true and unit:GetProperty("CanQuery") == true,
          path .. " 障碍物理开关不齐")
        add("obstacles", unit, path)
      else
        assert(inSite, path .. " 非岛港装饰")
        assert(unit:GetProperty("CanCollide") == false and unit:GetProperty("CanQuery") == false,
          path .. " 装饰碰撞未关闭")
        add("visual", unit, path)
      end
    end
    for _, child in ipairs(unit:GetChildren()) do
      visit(child, path .. "/" .. child.Name, inSite)
    end
  end
  for _, root in ipairs(world:GetChildren()) do
    if root.Name == VISUAL_LAYER_ROOT then
      assert(root:GetUnitType() == "Folder", "视觉层容器类型异常 " .. root.Name)
      assert(root.GetAttribute and root:GetAttribute(VISUAL_LAYER_OWNER_ATTR) == VISUAL_LAYER_ROOT,
        "视觉层容器缺少归属 " .. root.Name)
      for _, child in ipairs(root:GetChildren()) do
        visit_visual_layer(child, root.Name .. "/" .. child.Name)
      end
    else
      visit(root, root.Name, sites[root.Name] == true)
    end
  end
  assert(floor, "缺少大地板")
  assert(#targets.visual == STATIC_COUNTS.visual, "纯视觉节点数量异常 " .. #targets.visual)
  assert(#targets.obstacles == STATIC_COUNTS.obstacles, "静态障碍体数量异常 " .. #targets.obstacles)
  assert(#targets.spawns == STATIC_COUNTS.spawns, "出生点数量异常 " .. #targets.spawns)
  for _, group in pairs(targets) do
    table.sort(group, function(a, b) return a.path < b.path end)
  end
  for _, bucket in ipairs({ targets.visual, targets.visual_layer }) do
    for _, entry in ipairs(bucket) do
      for _, child in ipairs(entry.unit:GetDescendants()) do
        local kind = child:GetUnitType()
        if kind == "SpawnLocationUnit" or kind == "WorldUnit" and child.Name == "大地板"
          or kind == "WorldUnit" and child:GetProperty("PhysicsActive") == true then
          error("视觉件子树包含障碍或受保护对象 " .. entry.path)
        end
      end
    end
  end
  for _, entry in ipairs(targets.obstacles) do
    for _, child in ipairs(entry.unit:GetDescendants()) do
      local kind = child:GetUnitType()
      if kind == "RenderUnit" or kind == "SpawnLocationUnit"
        or kind == "WorldUnit" and child:GetProperty("PhysicsActive") == false then
        error("障碍体子树包含视觉或受保护对象 " .. entry.path)
      end
    end
  end
  return targets, floor
end

local function static_count(entries)
  local count = 0
  for _, entry in ipairs(entries) do
    if static_value(entry.unit) then count = count + 1 end
  end
  return count
end

local function spawn_query_count(spawns)
  local count = 0
  for _, entry in ipairs(spawns) do
    if entry.unit:GetProperty("CanQuery") == true then count = count + 1 end
  end
  return count
end

local function guard_spawns(spawns, apply)
  for _, entry in ipairs(spawns) do
    local unit = entry.unit
    assert(unit.Name == "出生点" and unit:GetProperty("Capacity") == 1, "出生点契约异常 " .. entry.path)
  end
  for _, entry in ipairs(spawns) do
    if apply then
      local unit = entry.unit
      if static_value(unit) then
        unit:SetProperty("IsStaticOptimization", false)
      end
      if unit:GetProperty("CanQuery") ~= false then
        unit:SetProperty("CanQuery", false)
      end
    end
  end
  for _, entry in ipairs(spawns) do
    local unit = entry.unit
    assert(static_value(unit) == false, "出生点不得静态优化 " .. entry.path)
    assert(unit:GetProperty("CanQuery") == false, "出生点必须关闭查询 " .. entry.path)
  end
end

local function guard_floor(floor)
  assert(static_value(floor) == false, "大地板不在静态优化白名单")
end

local function write_static(entries, value)
  local changed = 0
  for _, entry in ipairs(entries) do
    if static_value(entry.unit) ~= value then
      entry.unit:SetProperty("IsStaticOptimization", value)
      changed = changed + 1
    end
    assert(static_value(entry.unit) == value, entry.path .. " IsStaticOptimization 回读失败")
  end
  return changed
end

local function write_visual_skins(entries)
  -- 含 SkinUnit 的静态视觉必须连皮肤一起标记，否则运行态外观异常；水面 SkinUnit 是必要伴随项。
  local changed = 0
  local function visit(unit)
    for _, child in ipairs(unit:GetChildren()) do
      if child:GetUnitType() == "SkinUnit" then
        if static_value(child) ~= true then
          child:SetProperty("IsStaticOptimization", true)
          changed = changed + 1
        end
        assert(static_value(child) == true, child.Name .. " 皮肤静态优化回读失败")
      end
      visit(child)
    end
  end
  for _, entry in ipairs(entries) do visit(entry.unit) end
  return changed
end

local function guard_visual_skins(entries)
  local function visit(unit)
    for _, child in ipairs(unit:GetChildren()) do
      if child:GetUnitType() == "SkinUnit" then
        assert(static_value(child) == true, child.Name .. " 皮肤未随视觉件静态优化")
      end
      visit(child)
    end
  end
  for _, entry in ipairs(entries) do visit(entry.unit) end
end

local function clear_visual_tree(unit)
  local cleared = 0
  for _, child in ipairs(unit:GetChildren()) do
    cleared = cleared + clear_visual_tree(child)
  end
  local kind = unit:GetUnitType()
  if (kind == "WorldUnit" or kind == "RenderUnit" or kind == "SkinUnit") and static_value(unit) then
    unit:SetProperty("IsStaticOptimization", false)
    assert(static_value(unit) == false, unit.Name .. " 回退回读失败")
    cleared = cleared + 1
  end
  return cleared
end

function scene.static_optimize(world, plan, mode)
  local action = mode:match("^(%u%l+)")
  local stage = action and mode:sub(#action + 1)
  assert(action == "Plan" or action == "Apply" or action == "Check" or action == "Rollback", "未知静态优化操作 " .. mode)
  assert(stage == "Visual" or stage == "Obstacles" or stage == "All", "未知静态优化阶段 " .. mode)
  assert(stage ~= "All" or action == "Check", "仅 Check 支持全阶段 " .. mode)

  local targets, floor = static_targets(world, plan)
  local visual = static_count(targets.visual)
  local visualLayerTotal = #targets.visual_layer
  local visualLayer = static_count(targets.visual_layer)
  local obstacles = static_count(targets.obstacles)
  local queries = spawn_query_count(targets.spawns)
  local floor_static = tostring(static_value(floor))

  local function vl_ratio_suffix(current)
    if visualLayerTotal == 0 then return "" end
    return string.format("|visual_layer=%d/%d", current, visualLayerTotal)
  end

  local function assert_visual_ready(currentVisual, currentLayer)
    assert(currentVisual == #targets.visual, "第一阶段未完成 " .. currentVisual .. "/" .. #targets.visual)
    guard_visual_skins(targets.visual)
    if visualLayerTotal > 0 then
      assert(currentLayer == visualLayerTotal, "视觉层未完成 " .. currentLayer .. "/" .. visualLayerTotal)
      guard_visual_skins(targets.visual_layer)
    end
  end

  if stage == "All" then
    guard_spawns(targets.spawns, false)
    guard_floor(floor)
    assert_visual_ready(visual, visualLayer)
    assert(obstacles == #targets.obstacles, "第二阶段未完成 " .. obstacles .. "/" .. #targets.obstacles)
    return { string.format("All|visual=%d|obstacles=%d|spawns=%d|spawn_query=%d|floor_static=%s%s",
      visual, obstacles, #targets.spawns, queries, floor_static, vl_ratio_suffix(visualLayer)) }
  end

  if action == "Plan" then
    if stage == "Visual" then
      local suffix = visualLayerTotal > 0
        and string.format("|visual_layer_targets=%d|visual_layer_pending=%d",
          visualLayerTotal, visualLayerTotal - visualLayer)
        or ""
      return { string.format("Visual|targets=%d|pending=%d|obstacles=%d|spawn_query=%d|floor_static=%s%s",
        #targets.visual, #targets.visual - visual, obstacles, queries, floor_static, suffix) }
    end
    return { string.format("Obstacles|targets=%d|pending=%d|visual=%d|spawn_query=%d|floor_static=%s%s",
      #targets.obstacles, #targets.obstacles - obstacles, visual, queries, floor_static, vl_ratio_suffix(visualLayer)) }
  end

  if action == "Apply" then
    guard_floor(floor)
    if stage == "Visual" then
      guard_spawns(targets.spawns, true)
      local before = {}
      for i, entry in ipairs(targets.obstacles) do before[i] = static_value(entry.unit) end
      local written = write_static(targets.visual, true)
      local vlWritten = write_static(targets.visual_layer, true)
      local skins = write_visual_skins(targets.visual) + write_visual_skins(targets.visual_layer)
      for i, entry in ipairs(targets.obstacles) do
        assert(static_value(entry.unit) == before[i], "第一阶段级联误改障碍 " .. entry.path)
      end
      guard_spawns(targets.spawns, false)
      guard_floor(floor)
      visual = static_count(targets.visual)
      visualLayer = static_count(targets.visual_layer)
      obstacles = static_count(targets.obstacles)
      queries = spawn_query_count(targets.spawns)
      assert(visual == #targets.visual, "第一阶段回读不齐 " .. visual .. "/" .. #targets.visual)
      assert(visualLayer == visualLayerTotal, "视觉层回读不齐 " .. visualLayer .. "/" .. visualLayerTotal)
      local suffix = visualLayerTotal > 0
        and string.format("|visual_layer_targets=%d|visual_layer_written=%d|visual_layer=%d",
          visualLayerTotal, vlWritten, visualLayer)
        or ""
      return { string.format("Visual|targets=%d|written=%d|skins=%d|static=%d|obstacles=%d|spawn_query=%d|floor_static=%s%s",
        #targets.visual, written, skins, visual, obstacles, queries, floor_static, suffix) }
    end
    assert(visual == #targets.visual, "须先完成第一阶段 " .. visual .. "/" .. #targets.visual)
    guard_visual_skins(targets.visual)
    if visualLayerTotal > 0 then
      assert(visualLayer == visualLayerTotal, "视觉层未完成 " .. visualLayer .. "/" .. visualLayerTotal)
      guard_visual_skins(targets.visual_layer)
    end
    guard_spawns(targets.spawns, true)
    local written = write_static(targets.obstacles, true)
    guard_spawns(targets.spawns, false)
    guard_floor(floor)
    visual = static_count(targets.visual)
    visualLayer = static_count(targets.visual_layer)
    obstacles = static_count(targets.obstacles)
    queries = spawn_query_count(targets.spawns)
    assert(visual == #targets.visual and visualLayer == visualLayerTotal and obstacles == #targets.obstacles,
      "第二阶段回读不齐")
    return { string.format("Obstacles|targets=%d|written=%d|static=%d|visual=%d|spawn_query=%d|floor_static=%s%s",
      #targets.obstacles, written, obstacles, visual, queries, floor_static, vl_ratio_suffix(visualLayer)) }
  end

  guard_spawns(targets.spawns, false)
  guard_floor(floor)
  if stage == "Visual" then
    if action == "Check" then
      assert_visual_ready(visual, visualLayer)
      return { string.format("Visual|targets=%d|static=%d|obstacles=%d|spawn_query=%d|floor_static=%s%s",
        #targets.visual, visual, obstacles, queries, floor_static, vl_ratio_suffix(visualLayer)) }
    end
    assert(obstacles == 0, "须先回退第二阶段")
    local cleared = 0
    for _, entry in ipairs(targets.visual) do
      if static_value(entry.unit) then cleared = cleared + 1 end
    end
    local vlCleared = 0
    for _, entry in ipairs(targets.visual_layer) do
      if static_value(entry.unit) then vlCleared = vlCleared + 1 end
    end
    for _, entry in ipairs(targets.visual) do clear_visual_tree(entry.unit) end
    for _, entry in ipairs(targets.visual_layer) do clear_visual_tree(entry.unit) end
    visual = static_count(targets.visual)
    visualLayer = static_count(targets.visual_layer)
    assert(visual == 0 and visualLayer == 0, "第一阶段回退不齐 " .. visual .. "/" .. visualLayer)
    local suffix = visualLayerTotal > 0
      and string.format("|visual_layer_cleared=%d|visual_layer=%d", vlCleared, visualLayer)
      or ""
    return { string.format("Visual|targets=%d|cleared=%d|static=%d|obstacles=%d|spawn_query=%d|floor_static=%s%s",
      #targets.visual, cleared, visual, obstacles, queries, floor_static, suffix) }
  end
  if action == "Check" then
    assert(visual == #targets.visual and visualLayer == visualLayerTotal and obstacles == #targets.obstacles,
      "全阶段状态不符")
    guard_visual_skins(targets.visual)
    guard_visual_skins(targets.visual_layer)
    return { string.format("Obstacles|targets=%d|static=%d|visual=%d|spawn_query=%d|floor_static=%s%s",
      #targets.obstacles, obstacles, visual, queries, floor_static, vl_ratio_suffix(visualLayer)) }
  end
  assert(visual == #targets.visual, "须先完成第一阶段 " .. visual .. "/" .. #targets.visual)
  if visualLayerTotal > 0 then
    assert(visualLayer == visualLayerTotal, "视觉层未完成 " .. visualLayer .. "/" .. visualLayerTotal)
  end
  local cleared = write_static(targets.obstacles, false)
  visual = static_count(targets.visual)
  visualLayer = static_count(targets.visual_layer)
  obstacles = static_count(targets.obstacles)
  queries = spawn_query_count(targets.spawns)
  assert(visual == #targets.visual and visualLayer == visualLayerTotal and obstacles == 0, "第二阶段回退不齐")
  guard_visual_skins(targets.visual)
  guard_visual_skins(targets.visual_layer)
  guard_spawns(targets.spawns, false)
  guard_floor(floor)
  return { string.format("Obstacles|targets=%d|cleared=%d|static=%d|visual=%d|spawn_query=%d|floor_static=%s%s",
    #targets.obstacles, cleared, obstacles, visual, queries, floor_static, vl_ratio_suffix(visualLayer)) }
end

local function terrain(root, service, vector, rocks, trees, boxes)
  local stems, crowns = {}, {}
  local rockCount, decor = 0, 0
  for _, unit in ipairs(root:GetDescendants()) do
    if unit:GetUnitType() == "WorldUnit" then
      local box = scene.collision(unit, service, vector)
      if box then
        boxes[#boxes + 1] = box
        if box.stem then
          stems[#stems + 1] = box
        else
          rockCount = rockCount + 1
        end
      else
        crowns[unit.Name] = true
        decor = decor + 1
      end
    end
  end
  local found, count = {}, 0
  for _, stem in ipairs(stems) do
    local name = stem.stem
    assert(crowns[name], "缺少对应树冠 " .. name)
    if not found[name] then
      found[name] = {}
      count = count + 1
    end
    assert(not found[name][stem.segment], "重复树干 " .. stem.name)
    found[name][stem.segment] = stem
  end
  assert(rockCount == rocks and count == trees and #stems == trees * 5, root.Name .. " 岩石或树干数量异常")
  return stems, found, decor
end

function scene.point_clearance(point, boxes, reach)
  local nearest = math.huge
  for _, box in ipairs(boxes) do
    local dx = math.max(0, math.abs(point.x - box.x) - box.halfX)
    local dz = math.max(0, math.abs(point.z - box.z) - box.halfZ)
    nearest = math.min(nearest, math.sqrt(dx * dx + dz * dz) - reach)
  end
  return nearest
end

local function check_island(root, site, service, vector, plan, boxes, rows)
  near(root:GetPosition(), site.center, site.root)
  local base = assert(unique(root, "AG5", "ModelUnit"))
  near(base:GetPosition(), vector(site.center.x, 0.18, site.center.z), site.root)
  local stems, trees, decor = terrain(root, service, vector, 5, 8, boxes)
  local positions = {}
  for name, tree in pairs(trees) do
    local origin = tree[1].base
    for index, target in ipairs(site.trees) do
      if distance(origin, target) < 0.003 then
        assert(not positions[index] and math.abs(origin.y - 0.28) < 0.003, name)
        positions[index] = name
      end
    end
  end
  for i = 1, 8 do
    local p = site.trees[i]
    rows[#rows + 1] = string.format("%s|tree%d|%s|%.3f,0.280,%.3f", site.id, i, assert(positions[i]), p.x, p.z)
  end
  local chest = site.chest
  near(chest, vector(site.center.x, 1.2, site.center.z), site.id)
  rows[#rows + 1] = string.format("%s|chest=%.3f,%.3f,%.3f|rocks=5 trunks=40 decor=%d",
    site.id, chest.x, chest.y, chest.z, decor)
  for i, shot in ipairs(site.shots) do
    local gap, name = scene.shot_clearance(shot, chest, stems, plan)
    local free = scene.point_clearance(shot, boxes, plan.reach)
    local row = string.format("%s|shot%d|free=%.3f gap=%.3f %s", site.id, i, free, gap, name)
    assert(free > 0, row)
    -- 第三炮是树干遮挡对照，不能为了三炮都畅通而挪树。
    if i == 3 then
      assert(gap < 0 and name:find(positions[7], 1, true), row)
    else
      assert(gap > 0, row)
    end
    rows[#rows + 1] = row
  end
end

local function check_port(root, site, service, vector, plan, boxes, rows)
  local sides = {}
  for i = 1, #site.gates do
    local reef = assert(unique(root, reef_name(site, i), "ModelUnit"))
    sides[i] = {}
    local rocks = i % 2 == 1 and 1 or 2
    local _, _, decor = terrain(reef, service, vector, rocks, 5, sides[i])
    for _, box in ipairs(sides[i]) do boxes[#boxes + 1] = box end
    rows[#rows + 1] = string.format("%s|rocks=%d trunks=25 decor=%d", reef.Name, rocks, decor)
  end
  for i, gate in ipairs(site.gates) do
    rows[#rows + 1] = scene.gate_report(gate, sides[(i + 2) % 4 + 1], sides[i], plan)
  end
end

function scene.check(world, service, vector, plan, selected, batch, require_static)
  local rows = selected and {} or scene.repair(world, vector, plan, "Check", batch)
  local boxes = {}
  for _, site in ipairs(plan.sites) do
    if not selected or site.id == selected then
      local _, root = scene.inspect(world, site)
      assert(root, "缺少岛港 " .. site.id)
      if selected and site.gates then
        local floor = world:FindFirstChild("大地板")
        inspect_port(root, site, vector, plan.gateMesh, floor:GetAttribute(FLOOR_MARK))
      end
      local check = site.gates and check_port or check_island
      check(root, site, service, vector, plan, boxes, rows)
    end
  end
  assert(#rows > 0, "海图中没有该岛港")
  if not selected then
    assert(#boxes == 5 * 45 + 4 * 106, "碰撞体总数异常")
    for _, route in ipairs(plan.routes) do
      local gap, name = scene.route_clearance(route, boxes, plan.reach)
      local row = string.format("%s|%s gap=%.5f %s", route.id, route.gate, gap, name)
      assert(gap > 0, row)
      rows[#rows + 1] = row
    end
  end
  if require_static then
    local static_rows = scene.static_optimize(world, plan, "CheckAll")
    for _, row in ipairs(static_rows) do rows[#rows + 1] = row end
  end
  return rows
end

return scene
