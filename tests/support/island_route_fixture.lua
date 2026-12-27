local island_route_fixture = {}

-- 北岸碰撞演练从检查区以北一个直径处开始，避免出生即触发检查点。
function island_route_fixture.north_approach(route)
  local north = route.checkpoints[1]
  return { x = north.x, y = route.islandCenter.y, z = north.z + 2 * north.radiusMeters }
end

function island_route_fixture.waypoints(route)
  local north, east, south, west = table.unpack(route.checkpoints)
  return {
    north,
    { x = east.x, z = north.z },
    east,
    { x = east.x, z = south.z },
    south,
    { x = west.x, z = south.z },
    west,
  }
end

return island_route_fixture
