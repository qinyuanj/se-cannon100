-- 百人图样板。坐标均为编辑器世界坐标，+X 向右，+Z 向北，+Y 向上。
local scene_config = {}

local function offset(origin, x, z, y)
  return { x = origin.x + x, y = origin.y + (y or 0), z = origin.z + z }
end

local function right_harbor()
  local center = { x = 187.5, y = 0, z = 0 }
  -- 港界自西北门顺时针依次连接门线和环礁。相邻门之间的直边为固定岩岸。
  local boundary = {
    offset(center, -27, 9), offset(center, -9, 27),
    offset(center, 9, 27), offset(center, 27, 9),
    offset(center, 27, -9), offset(center, 9, -27),
    offset(center, -9, -27), offset(center, -27, -9),
  }
  local gates = {}
  for index = 1, 4 do
    gates[index] = {
      name = "harbor_east_gate_" .. index,
      a = boundary[2 * index - 1],
      b = boundary[2 * index],
    }
  end
  return {
    center = center,
    boundary = boundary,
    gates = gates,
    berthArea = {
      minX = center.x - 12, maxX = center.x + 12,
      minZ = center.z - 6, maxZ = center.z + 6,
    },
    berths = { offset(center, -6, 0), offset(center, 6, 0) },
  }
end

function scene_config.get_scene()
  local center = { x = 150, y = 0, z = 150 }
  return {
    sea = { minX = -300, maxX = 300, minZ = -262.5, maxZ = 262.5, y = 0 },
    harbor = right_harbor(),
    island = {
      name = "海岛2",
      center = center,
      chest = offset(center, 0, 0, 1.2),
      trees = {
        offset(center, -3, 6), offset(center, 3, 6),
        offset(center, -6, 3), offset(center, 6, 3),
        offset(center, -6, -3), offset(center, 6, -3),
        offset(center, -3, -6), offset(center, 3, -6),
      },
      -- 甲、乙、遮挡点均为基准炮口的水面投影，弹道高度由武器规则给出。
      shots = { offset(center, -15, -15), offset(center, 15, -15), offset(center, -10, -20) },
    },
  }
end

return scene_config
