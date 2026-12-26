local island_route_fixture = {}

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
