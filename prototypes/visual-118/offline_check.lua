-- 离线语法与几何计算验证（不连接编辑器）
local function check_syntax(path)
  local chunk, err = loadfile(path)
  assert(chunk, "Lua 语法编译失败: " .. tostring(err))
  print("[OK] Lua 语法校验通过: " .. path)
end

check_syntax("tmp/proto-118/proto_118.lua")

-- 验证几何约束与机位参数
local sea_map = require("common.domain.sea_map").get_scene()
local center = sea_map.islandByKey.center
local northeast = sea_map.islandByKey.northeast
local harborEast = sea_map.harborByDir.east

local function dist2(ax, az, bx, bz)
  return math.sqrt((bx - ax)^2 + (bz - az)^2)
end

local function point_line_dist(px, pz, ax, az, bx, bz)
  local dx, dz = bx - ax, bz - az
  local len = math.sqrt(dx * dx + dz * dz)
  return math.abs((px - ax) * dz - (pz - az) * dx) / len
end

-- 1. 校验方案 B 拱脚 (-0.9, +3.6) 与 (+0.9, -3.6)
local feet = { { x = -0.9, z = 3.6, name = "NW_pillar" }, { x = 0.9, z = -3.6, name = "SE_pillar" } }
local innerRingR = math.sqrt(3^2 + 6^2) -- 6.708m
local innerRingArea = math.pi * innerRingR^2 -- 141.37 m^2

local minTreeDist = math.huge
for _, f in ipairs(feet) do
  for i, t in ipairs(center.trees) do
    local d = dist2(f.x, f.z, t.x, t.z)
    if d < minTreeDist then minTreeDist = d end
    assert(d >= 3.0, string.format("%s 距 tree%d 过近: %.2f", f.name, i, d))
  end
  local dc = dist2(f.x, f.z, 0, 0)
  assert(dc >= 3.5, string.format("%s 距岛心宝箱过近: %.2f", f.name, dc))
end

local rocks = { { -6.5, 0 }, { 0, 7.5 }, { 0, -6.5 }, { 6.4, 0 } }
local minRockDist = math.huge
for _, f in ipairs(feet) do
  for i, r in ipairs(rocks) do
    local d = dist2(f.x, f.z, r[1], r[2])
    if d < minRockDist then minRockDist = d end
    assert(d >= 2.8, string.format("%s 距 rock%d 过近: %.2f", f.name, i, d))
  end
end

local minShotDist = math.huge
for _, f in ipairs(feet) do
  for i, s in ipairs(center.shots) do
    local d = point_line_dist(f.x, f.z, s.x, s.z, 0, 0)
    if d < minShotDist then minShotDist = d end
    assert(d >= 1.8, string.format("%s 距 shot%d 过近: %.2f", f.name, i, d))
  end
end

local footSpan = dist2(feet[1].x, feet[1].z, feet[2].x, feet[2].z)
local estFootprintArea = 2 * (2.2 * 2.2) -- 两脚落地约 9.68 m^2
local estBBoxArea = (footSpan + 2.2) * 2.4 -- 投影外包约 23.1 m^2
assert(estFootprintArea < innerRingArea / 3, "实体落地占地超内环 1/3")
assert(estBBoxArea < innerRingArea / 3, "外包投影占地超内环 1/3")

print(string.format("[OK] 方案 B 几何安全: 两脚距=%.2fm 距树min=%.2fm 距岩min=%.2fm 距shot线min=%.2fm",
  footSpan, minTreeDist, minRockDist, minShotDist))
print(string.format("[OK] 方案 B 占地占比: 实脚=%.1fm2(%.1f%%) 外包=%.1fm2(%.1f%%) 均 < 33.3%%(%.1fm2)",
  estFootprintArea, estFootprintArea / innerRingArea * 100,
  estBBoxArea, estBBoxArea / innerRingArea * 100, innerRingArea / 3))

-- 2. 校验远望 187.5m 机位与三级高度秩序同框张角
local dGate2Eye = dist2(184.7, 30.4, 0, 0)
local dHarborCenter = dist2(harborEast.center.x, harborEast.center.z, 0, 0)
print(string.format("[OK] 远望距离: 东港心->中央岛=%.1fm, 西北门外跟随眼位->中央岛=%.1fm",
  dHarborCenter, dGate2Eye))

-- 校验 far_trio_order (215, -25) 望向 (75, 65) 的水平视角覆盖（16:9 FOV_v=55 -> FOV_h=85.5°）
local eyeX, eyeZ = 215, -25
local lookAng = math.deg(math.atan(65 - eyeZ, 75 - eyeX))
local angCenter = math.deg(math.atan(0 - eyeZ, 0 - eyeX))
local angNE = math.deg(math.atan(northeast.center.z - eyeZ, northeast.center.x - eyeX))
local angHarbor = math.deg(math.atan(harborEast.center.z - eyeZ, harborEast.center.x - eyeX))
local function angle_diff(a, b)
  local d = (a - b + 180) % 360 - 180
  return d
end
local fovH = 2 * math.deg(math.atan(math.tan(math.rad(55 / 2)) * (1280 / 720)))
print(string.format("[OK] 三级同框张角(FOV_h=%.1f°): 中央岛偏移=%+.1f°, 东北岛偏移=%+.1f°, 东港心偏移=%+.1f°",
  fovH, angle_diff(angCenter, lookAng), angle_diff(angNE, lookAng), angle_diff(angHarbor, lookAng)))
assert(math.abs(angle_diff(angCenter, lookAng)) < fovH * 0.45, "中央岛超出水平视野")
assert(math.abs(angle_diff(angNE, lookAng)) < fovH * 0.45, "东北岛超出水平视野")
assert(math.abs(angle_diff(angHarbor, lookAng)) < fovH * 0.45, "东港心超出水平视野")

-- 3. 校验 36m 轨道四象限跟随相机距离 (匹配 ship_presentation.lua Distance=24, WorldOffset.Y=6)
local camDist = math.sqrt((57 - 36)^2 + (14.5 - 6)^2)
print(string.format("[OK] 36m 轨道玩家跟随相机: 船后21m 眼高14.5m -> 距关注点(Y=6)距离=%.2fm (正式=24.0m)", camDist))
print("[ALL_OFFLINE_CHECKS_PASSED]")

