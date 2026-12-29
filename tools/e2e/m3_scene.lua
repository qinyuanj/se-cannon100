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

local function copy_at(source, parent, name, position, vector)
  -- ModelUnit 的 Scale 属性是标量，Clone 参数是向量，省略时 SDK 的 GetScale 类型检查会失败。
  local scale = source:GetProperty("Scale")
  if type(scale) == "number" then scale = vector(scale, scale, scale) end
  local copy = assert(source:Clone(position, source:GetRotation(), scale), "无法克隆 " .. source.Name)
  copy:SetName(name)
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

local MIN_GATE_SIDE = 4.5 -- AH9 复跑对两侧分别设下限。

function scene.gate_clearance(gate, left, right, required)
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
  assert(math.min(a, b) >= MIN_GATE_SIDE and a + b >= required, "门洞净宽不足 " .. gate.name)
  return a, b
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

local function near(actual, expected, name)
  assert(math.abs(actual.x - expected.x) < 0.003 and math.abs(actual.y - expected.y) < 0.003
    and math.abs(actual.z - expected.z) < 0.003, name .. " 位姿偏离海图")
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

local function check_wall(root, gate, vector, mesh)
  local wall = assert(unique(root, gate.name, "RenderUnit"), gate.name)
  assert(wall:GetProperty("RenderMeshId") == mesh and wall:GetProperty("ModelVisible"), gate.name)
  -- 纯渲染节点没有刚体属性；调试服务返回的几何体积不能用来推断是否挡船。
  for _, key in ipairs({ "BodyType", "PhysicsMeshId", "PhysicsActive", "CanCollide", "CanQuery" }) do
    assert(not wall:GetProperty(key), gate.name .. " " .. key)
  end
  local center = midpoint(gate.a, gate.b)
  local width = distance(gate.a, gate.b)
  local dx, dz = gate.b.x - gate.a.x, gate.b.z - gate.a.z
  near(wall:GetPosition(), vector(center.x, 3.2, center.z), gate.name)
  near(wall:GetScale(), vector(width / 10, 1, 0.32), gate.name)
  near(wall:GetRotation() * vector(1, 0, 0), vector(dx / width, 0, dz / width), gate.name)
  near(wall:GetRotation() * vector(0, 0, 1), vector(0, 1, 0), gate.name)
end

local function check_port(root, site, service, vector, plan, boxes, rows)
  assert(#root:GetChildren() == 8, site.id .. " 固定件数量异常")
  local sides = {}
  for i, gate in ipairs(site.gates) do
    local reef = assert(unique(root, reef_name(site, i), "ModelUnit"))
    local center = midpoint(gate.b, site.gates[i % 4 + 1].a)
    near(reef:GetPosition(), vector(center.x, 0, center.z), reef.Name)
    near(reef:GetRotation() * vector(0, 0, 1), vector(0, 0, i <= 2 and 1 or -1), reef.Name)
    assert(math.abs(reef:GetProperty("Scale") - 0.45) < 0.001, reef.Name)
    sides[i] = {}
    local rocks = i % 2 == 1 and 1 or 2
    local _, _, decor = terrain(reef, service, vector, rocks, 5, sides[i])
    for _, box in ipairs(sides[i]) do boxes[#boxes + 1] = box end
    rows[#rows + 1] = string.format("%s|rocks=%d trunks=25 decor=%d", reef.Name, rocks, decor)
    check_wall(root, gate, vector, plan.gateMesh)
  end
  for i, gate in ipairs(site.gates) do
    local a, b = scene.gate_clearance(gate, sides[(i + 2) % 4 + 1], sides[i], plan.widthRequired)
    rows[#rows + 1] = string.format("%s|left=%.5f right=%.5f width=%.5f", gate.name, a, b, a + b)
  end
end

function scene.check(world, service, vector, plan, selected)
  local rows, boxes = {}, {}
  for _, site in ipairs(plan.sites) do
    if not selected or site.id == selected then
      local _, root = scene.inspect(world, site)
      assert(root, "缺少岛港 " .. site.id)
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
  return rows
end

return scene
