local constants = require("common.core.constants")
local grid = {}

local CELL_METERS = 2 * constants.SHIP_HULL_SIZE.z

local function cell(value)
  return math.floor(value / CELL_METERS)
end

-- 步内船心扫掠范围外扩受击盒半对角线，覆盖任意航向及十杀缩放。
function grid.new(ships)
  local columns = {}
  for _, ship in ipairs(ships) do
    local reach = ship.hull.reach
    for x = cell(ship.minX - reach), cell(ship.maxX + reach) do
      local column = columns[x] or {}
      columns[x] = column
      for z = cell(ship.minZ - reach), cell(ship.maxZ + reach) do
        local bucket = column[z] or {}
        column[z] = bucket
        bucket[#bucket + 1] = ship
      end
    end
  end
  return columns
end

local function ship_order(first, second)
  return first.index < second.index
end

-- 同刻接触沿用步进输入顺序，不能由跨格遍历顺序决定。
function grid.query(columns, minX, maxX, minZ, maxZ, padding)
  minX, maxX = minX - padding, maxX + padding
  minZ, maxZ = minZ - padding, maxZ + padding
  local result, seen = {}, {}
  for x = cell(minX), cell(maxX) do
    local column = columns[x]
    if column then
      for z = cell(minZ), cell(maxZ) do
        local bucket = column[z]
        if bucket then
          for _, ship in ipairs(bucket) do
            local reach = ship.hull.reach
            if not seen[ship] and ship.minX <= maxX + reach and ship.maxX >= minX - reach
              and ship.minZ <= maxZ + reach and ship.maxZ >= minZ - reach then
              seen[ship] = true
              result[#result + 1] = ship
            end
          end
        end
      end
    end
  end
  table.sort(result, ship_order)
  return result
end

return grid
