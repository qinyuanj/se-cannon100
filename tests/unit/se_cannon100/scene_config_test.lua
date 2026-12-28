local scene_config = require("common.domain.scene_config")

describe("右上岛与右侧港", function()
  it("AH9 处两个独立泊位可容纳两艘初始舰，港界四角都有宽于双船的门线", function()
    local scene = scene_config.get_scene()
    local harbor = scene.harbor
    assert.are.same({ x = 187.5, y = 0, z = 0 }, harbor.center)
    assert.are.equal(2, #harbor.berths)
    local diameter = 2 * require("common.core.constants").SHIP_COLLISION_RADIUS
    local left, right = table.unpack(harbor.berths)
    assert.is_true(right.x - left.x >= diameter)
    for _, berth in ipairs(harbor.berths) do
      assert.is_true(berth.x - diameter / 2 >= harbor.berthArea.minX and berth.x + diameter / 2 <= harbor.berthArea.maxX)
      assert.is_true(berth.z - diameter / 2 >= harbor.berthArea.minZ and berth.z + diameter / 2 <= harbor.berthArea.maxZ)
    end
    assert.are.equal(4, #harbor.gates)
    assert.are.equal(8, #harbor.boundary)
    local corners = {}
    for _, gate in ipairs(harbor.gates) do
      local dx, dz = gate.b.x - gate.a.x, gate.b.z - gate.a.z
      assert.is_true(math.sqrt(dx * dx + dz * dz) > 2 * diameter)
      local x, z = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
      assert.is_true(x > scene.sea.minX and x < scene.sea.maxX and z > scene.sea.minZ and z < scene.sea.maxZ)
      local corner = (x < harbor.center.x and "W" or "E") .. (z < harbor.center.z and "S" or "N")
      corners[corner] = true
    end
    assert.are.same({ WN = true, EN = true, WS = true, ES = true }, corners)
  end)

  it("宝箱正下方为 AG5，甲乙炮口到箱心投影等距，第三条射线穿 AB36 树心", function()
    local island = scene_config.get_scene().island
    assert.are.equal(150, island.chest.x)
    assert.are.equal(150, island.chest.z)
    assert.are.equal(3, #island.shots)
    assert.are.equal(8, #island.trees)
    local expected = { { 135, 135 }, { 165, 135 }, { 140, 130 } }
    for i, shot in ipairs(island.shots) do
      assert.are.same(expected[i], { shot.x, shot.z })
      local dx, dz = shot.x - island.chest.x, shot.z - island.chest.z
      local nearest = math.huge
      for _, tree in ipairs(island.trees) do
        local x, z = tree.x - island.chest.x, tree.z - island.chest.z
        if x * dx + z * dz > 0 then
          local distance = math.abs(x * dz - z * dx) / math.sqrt(dx * dx + dz * dz)
          nearest = math.min(nearest, distance)
          if distance == 0 then
            assert.are.same({ 147, 144 }, { tree.x, tree.z })
          end
        end
      end
      if i == 3 then
        assert.are.equal(0, nearest)
      else
        assert.is_near(2.1213, nearest, 0.0001)
      end
    end
  end)
end)
