-- 由 m1_scene.ps1 向当前地图编辑态注入配置。每批重新按父级和名称查找，重开后无需沿用 UnitID。
return function(editor, vector, quaternion, scene, assets, mode, restore, owned)
  local world = editor:GetService("World")
  local service = editor:GetService("PrefabService")
  local island, harbor = scene.island, scene.harbor
  local POSE_TOLERANCE = 0.005
  local ROTATION_DOT_MIN = 0.999999
  local MIN_GATE_SIDE_METERS = 4.5
  local TRUNK_BASE_HEIGHT_METERS = 0.28
  local rows = {}
  local function record(line)
    rows[#rows + 1] = line
  end

  local function unique(parent, name, kind)
    local found
    for _, unit in ipairs(parent:GetChildren()) do
      if unit.Name == name then
        assert(not found and unit:GetUnitType() == kind, "重复或类型不符 " .. name)
        found = unit
      end
    end
    return found
  end

  local root = assert(unique(world, island.name, "ModelUnit"), "缺少海岛2")
  local water = assert(unique(world, "绕岛试航水面", "RenderUnit"), "缺少试航水面")
  local port = unique(world, "harbor_east", "Folder")
  local spawns = {}
  for _, unit in ipairs(world:GetDescendants()) do
    if unit:GetUnitType() == "SpawnLocationUnit" then
      assert(unit:GetProperty("Capacity") == 1, "出生点容量变化")
      spawns[#spawns + 1] = unit
    end
  end
  assert(#spawns == 2, "出生点数量变化")
  table.sort(spawns, function(a, b) return a:GetPosition().x < b:GetPosition().x end)

  local function near(a, b)
    return math.abs(a.x - b.x) < POSE_TOLERANCE and math.abs(a.y - b.y) < POSE_TOLERANCE
      and math.abs(a.z - b.z) < POSE_TOLERANCE
  end

  local function originals(visit)
    visit("island", root)
    visit("water", water)
    for i, spawn in ipairs(spawns) do visit("spawn" .. i, spawn) end
    for _, parent in ipairs({ root, assert(root:FindFirstChild("树干碰撞")) }) do
      for _, child in ipairs(parent:GetChildren()) do
        if child:GetUnitType() == "WorldUnit" then visit(child.Name, child) end
      end
    end
  end

  local function pose(key, unit)
    local p, q, s = unit:GetPosition(), unit:GetRotation(), unit:GetProperty("Scale")
    if type(s) == "number" then s = vector(s, s, s) end
    record(string.format("%s|%.3f,%.3f,%.3f,%.7f,%.7f,%.7f,%.7f,%.6f,%.6f,%.6f",
      key, p.x, p.y, p.z, q.x, q.y, q.z, q.w, s.x, s.y, s.z))
  end

  local debugService = editor:GetService("DebugService")
  local function point(p)
    return vector(p.x, p.y, p.z)
  end

  local function move(unit, position)
    if not near(unit:GetPosition(), position) then unit:SetPosition(position) end
  end

  local function scale(unit, size)
    if not near(unit:GetScale(), size) then unit:SetScale(size) end
  end

  local function rotate(unit, rotation)
    local q = unit:GetRotation()
    local dot = q.x * rotation.x + q.y * rotation.y + q.z * rotation.z + q.w * rotation.w
    if math.abs(dot) < ROTATION_DOT_MIN then unit:SetRotation(rotation) end
  end

  local function yaw(angle)
    return quaternion(0, math.sin(angle / 2), 0, math.cos(angle / 2))
  end

  local function model(parent, name, uri, pos, factor)
    local unit = unique(parent, name, "ModelUnit")
    if not unit then
      unit = assert(world:CreateAsset(uri, pos)[1], name)
      assert(unit:GetUnitType() == "ModelUnit", name)
      unit:SetName(name)
      unit:SetParent(parent)
      unit:SetProperty("Scale", factor)
    end
    move(unit, pos)
    return unit
  end

  -- AG5 重开回读值。每株依次为树冠、树干 1 至 5 段，相对树底的米制偏移、世界旋转 xyzw、绝对缩放。
  -- AB36 椰树已朝遮挡射线转向。用绝对位姿修复中途只写入部分属性的子件。
  local trees = {
    { name = "01_棕榈树33",
      { -1.734, 0.044, 0.788, 0, 0.7071068, 0, 0.7071067, 0.384, 0.384, 0.384 },
      { 0, 0, 0, 0.3034047, 0, -0.0494339, 0.9515787, 0.22528, 0.430413, 0.22528 },
      { 0.133, 0.962, 0.685, 0.2952281, 0, 0.1640115, 0.9412442, 0.19712, 0.284583, 0.19712 },
      { -0.072, 1.547, 1.12, 0.0957918, 0, 0.4344446, 0.8955901, 0.18176, 0.565498, 0.18176 },
      { -1.321, 2.495, 1.407, -0.0493212, 0, 0.2843497, 0.9574512, 0.15616, 0.266215, 0.15616 },
      { -1.72, 3.063, 1.343, -0.0568646, 0, 0.0642774, 0.9963106, 0.13824, 0.555495, 0.13824 },
    },
    { name = "05_棕榈树34_1",
      { -1.734, 0.044, 0.788, 0, 0.7071068, 0, 0.7071067, 0.384, 0.384, 0.384 },
      { 0, 0, 0, 0.3034048, 0, -0.0494306, 0.9515787, 0.22528, 0.430413, 0.22528 },
      { 0.133, 0.962, 0.685, 0.2952287, 0, 0.1640067, 0.9412448, 0.19712, 0.284582, 0.19712 },
      { -0.072, 1.547, 1.12, 0.0957918, 0, 0.4344446, 0.8955901, 0.18176, 0.565498, 0.18176 },
      { -1.321, 2.495, 1.407, -0.0493212, 0, 0.2843499, 0.9574511, 0.15616, 0.266215, 0.15616 },
      { -1.72, 3.063, 1.343, -0.0568646, 0, 0.0642774, 0.9963106, 0.13824, 0.555495, 0.13824 },
    },
    { name = "10_棕榈树34",
      { 0.788, 0.044, 1.734, 0, 0.9999999, 0, -1e-7, 0.384, 0.384, 0.384 },
      { 0, 0, 0, -0.0494336, 0, -0.3034095, 0.9515771, 0.22528, 0.430416, 0.22528 },
      { 0.685, 0.962, -0.133, 0.1640122, 0, -0.295224, 0.9412453, 0.19712, 0.284581, 0.19712 },
      { 1.12, 1.547, 0.072, 0.4344445, 0, -0.0957918, 0.8955902, 0.18176, 0.565498, 0.18176 },
      { 1.407, 2.495, 1.321, 0.2843497, 0, 0.0493267, 0.9574509, 0.15616, 0.266215, 0.15616 },
      { 1.343, 3.063, 1.72, 0.0642774, 0, 0.0568622, 0.9963107, 0.13824, 0.555494, 0.13824 },
    },
    { name = "05_棕榈树3205",
      { 0.903, 0.05, 1.99, 0, 1, 0, 0, 0.4404, 0.44024, 0.44024 },
      { 0, 0, 0, -0.04943, 0, -0.30341, 0.95158, 0.25837, 0.49363, 0.25837 },
      { 0.785, 1.103, -0.152, 0.16401, 0, -0.29522, 0.94124, 0.22607, 0.32638, 0.22607 },
      { 1.285, 1.774, 0.083, 0.43444, 0, -0.09579, 0.89559, 0.20846, 0.64856, 0.20846 },
      { 1.613, 2.86, 1.516, 0.28435, 0, 0.04933, 0.95745, 0.1791, 0.30532, 0.1791 },
      { 1.539, 3.512, 1.973, 0.06428, 0, 0.05686, 0.99631, 0.15854, 0.63709, 0.15854 },
    },
    { name = "10_椰子树77",
      { 0.005, 0.05, -0.001, 0, 0.70711, 0, 0.70711, 0.35776, 0.35776, 0.35776 },
      { 0, 0, 0, -0.00216, 0, -0.05411, 0.99853, 0.20512, 0.30929, 0.20512 },
      { 0.09, 0.823, -0.003, -0.00434, 0, -0.04335, 0.99905, 0.15503, 0.30872, 0.15503 },
      { 0.166, 1.645, -0.011, -0.00217, 0, -0.00652, 0.99998, 0.12402, 0.3077, 0.12402 },
      { 0.181, 2.468, -0.015, -0.00325, 0, 0.0412, 0.99915, 0.08825, 0.30861, 0.08825 },
      { 0.115, 3.291, -0.02, -0.00324, 0, 0.06267, 0.99803, 0.06082, 0.30985, 0.06082 },
    },
    { name = "12_棕榈树3204",
      { -1.272, 0.05, 1.777, 0, 0.86603, 0, 0.5, 0.4404, 0.44024, 0.44024 },
      { 0, 0, 0, 0.23804, 0, -0.19451, 0.95158, 0.25837, 0.49363, 0.25837 },
      { 0.525, 1.103, 0.604, 0.33768, 0, -0.00557, 0.94124, 0.22607, 0.32638, 0.22607 },
      { 0.57, 1.774, 1.154, 0.30018, 0, 0.32834, 0.89559, 0.20846, 0.64856, 0.20846 },
      { -0.506, 2.861, 2.155, 0.09946, 0, 0.27092, 0.95745, 0.1791, 0.30532, 0.1791 },
      { -0.939, 3.512, 2.32, -0.0171, 0, 0.0841, 0.99631, 0.15854, 0.63709, 0.15854 },
    },
    { name = "06_椰子树76",
      { 0.006, 0.1, 0.01, 0, 0.22975, 0, 0.97325, 0.71552, 0.71552, 0.71552 },
      { 0, 0, 0, 0.02661, -0.52496, -0.04717, 0.8494, 0.41023, 0.61858, 0.41023 },
      { 0.087, 1.645, 0.158, 0.0191, -0.52523, -0.03916, 0.84984, 0.31006, 0.61744, 0.31006 },
      { 0.168, 3.291, 0.287, 0.00158, -0.52572, -0.00669, 0.85063, 0.24805, 0.6154, 0.24805 },
      { 0.187, 4.936, 0.311, -0.02443, -0.52528, 0.03334, 0.84992, 0.17649, 0.61723, 0.17649 },
      { 0.138, 6.582, 0.19, -0.03571, -0.52469, 0.05161, 0.84897, 0.12164, 0.6197, 0.12164 },
    },
    { name = "09_椰子树78",
      { 0, 0.075, -0.009, 0, 1, 0, 0, 0.53664, 0.53664, 0.53664 },
      { 0, 0, 0, -0.05411, 0, 0.00216, 0.99853, 0.30767, 0.46394, 0.30767 },
      { -0.004, 1.234, -0.136, -0.04335, 0, 0.00434, 0.99905, 0.23254, 0.46308, 0.23254 },
      { -0.015, 2.468, -0.249, -0.00652, 0, 0.00217, 0.99998, 0.18604, 0.46155, 0.18604 },
      { -0.021, 3.702, -0.272, 0.0412, 0, 0.00325, 0.99915, 0.13237, 0.46292, 0.13237 },
      { -0.029, 4.937, -0.173, 0.06267, 0, 0.00324, 0.99803, 0.09123, 0.46478, 0.09123 },
    },
  }

  local function tree_parts(parent, name, segment)
    if segment then
      parent = segment:GetParent()
      while parent and not parent:FindFirstChild(name) do parent = parent:GetParent() end
      assert(parent, "未找到树冠 " .. name)
    end
    local trunk = assert(unique(parent, "树干碰撞", "ModelUnit"), name)
    if segment then assert(segment:GetParent() == trunk, "树干与树冠不属于同一预设 " .. name) end
    local parts = {}
    parts[1] = assert(unique(parent, name, "WorldUnit"), name)
    for i = 1, 5 do
      parts[i + 1] = assert(unique(trunk, name .. "_树干_" .. i, "WorldUnit"), name)
    end
    return parts
  end

  local function tree_origin(index)
    return point(island.trees[index]) + vector(0, TRUNK_BASE_HEIGHT_METERS, 0)
  end

  local function plant(parent, tree, origin)
    local parts = tree_parts(parent, tree.name)
    for index, v in ipairs(tree) do
      local unit = parts[index]
      local length = math.sqrt(v[4]^2 + v[5]^2 + v[6]^2 + v[7]^2)
      move(unit, origin + vector(v[1], v[2], v[3]))
      scale(unit, vector(v[8], v[9], v[10]))
      rotate(unit, quaternion(v[4] / length, v[5] / length, v[6] / length, v[7] / length))
    end
  end

  local function build_island()
    local center = point(island.center)
    move(root, center)
    local base = model(root, "AG5", assets.reef, center + vector(0, 0.18, 0), 0.52)
    move(base:FindFirstChild("03_高草丛643"), center + vector(-4.9, 0.42, -1.8))
    move(base:FindFirstChild("01_尖草丛143"), center + vector(6.4, 0.34, -3.9))
    move(base:FindFirstChild("07_尖草丛139"), center + vector(4.8, 0.36, -5.6))
    move(base:FindFirstChild("11_尖草丛141"), center + vector(5.4, 0.35, -5.3))
    local function place(name, x, y, z, sx, sy, sz)
      local part = assert(root:FindFirstChild(name), name)
      move(part, center + vector(x, y, z))
      scale(part, vector(sx, sy or sx, sz or sx))
    end
    place("03_绿地岩石458", -6.5, -1.25, 0, 0.44, 0.22, 0.43)
    place("04_绿地岩石561", 0, -2.25, 7.5, 0.52, 0.13, 0.50)
    place("07_绿地岩石230", 0, -2.50, -6.5, 0.74, 0.21, 0.68)
    place("09_绿地岩石457", 6.4, -1.12, 0, 0.46, 0.20, 0.41)
    place("02_灌木0", 4.2, 0.35, 4.5, 0.43)
    place("06_灌木1", -5, 0.34, 4.7, 0.42)
    place("08_玫瑰花丛1", 4.6, 0.38, -4.4, 0.48)
    place("11_三叶草0", -4.2, 0.38, -4.5, 0.48)
    place("12_玫瑰花丛0", -2.2, 0.38, 4.7, 0.42)
    for i, tree in ipairs(trees) do
      plant(i <= 3 and root or base, tree, tree_origin(i))
    end
  end

  local function gate_pose(gate)
    local a, b = point(gate.a), point(gate.b)
    local delta = b - a
    local angle = math.atan(-delta.z, delta.x)
    local rot = yaw(angle) * quaternion(-math.sqrt(0.5), 0, 0, math.sqrt(0.5))
    -- 50258 原生横向跨度 10、纵向跨度 20，绕 X 轴立起后水幕高 6.4。
    return (a + b) * 0.5 + vector(0, 3.2, 0), rot, vector(delta.Magnitude / 10, 1, 0.32)
  end

  local function build_harbor()
    if not port then port = assert(world:CreateUnit("Folder", { Name = "harbor_east" })) end
    for i, gate in ipairs(harbor.gates) do
      local edge = point(harbor.gates[i % 4 + 1].a) + point(gate.b)
      local pos = edge * 0.5
      local reef = model(port, "AH9_" .. i, i % 2 == 1 and assets.reef or assets.rock, pos, 0.45)
      -- 两侧厚礁上的凸岩转向外海，避开港内转弯水域。
      rotate(reef, yaw(i <= 2 and 0 or math.pi))
      local wall = unique(port, gate.name, "RenderUnit")
      if not wall then
        wall = assert(world:CreateUnit("RenderUnit", { Name = gate.name }))
        wall:SetParent(port)
        wall:SetProperty("RenderMeshId", assets.gate)
        wall:SetProperty("SkinId", "official://skin/50258_0")
      end
      local p, q, s = gate_pose(gate)
      move(wall, p)
      rotate(wall, q)
      scale(wall, s)
    end
  end

  local function build_berths()
    local sea = scene.sea
    move(water, vector((sea.minX + sea.maxX) / 2, sea.y + 0.005, (sea.minZ + sea.maxZ) / 2))
    scale(water, vector((sea.maxX - sea.minX) / 4, 1, (sea.maxZ - sea.minZ) / 4))
    for i = #spawns, 1, -1 do move(spawns[i], point(harbor.berths[i])) end
  end

  local function check_terrain(modelRoot, expectedRocks, expectedTrees)
    local trunks, rocks = {}, {}
    for _, unit in ipairs(modelRoot:GetDescendants()) do
      if unit:GetUnitType() == "WorldUnit" then
        local stem = unit.Name:match("^(.*)_树干_%d+$")
        local active = unit:GetProperty("PhysicsActive")
        assert(active == unit:GetProperty("CanCollide") and active == unit:GetProperty("CanQuery"), unit.Name)
        if active then
          assert(unit:GetProperty("BodyType") == 1 and debugService:GetUnitCollisionVolume(unit) > 0, unit.Name)
          if stem then
            assert(not unit:GetProperty("ModelVisible"), unit.Name)
            local crown = tree_parts(modelRoot, stem, unit)[1]
            assert(not crown:GetProperty("CanQuery") and not crown:GetProperty("CanCollide"), stem)
            trunks[#trunks + 1] = unit
          else
            rocks[#rocks + 1] = unit
          end
        else
          assert(not stem, "树干未启用碰撞 " .. unit.Name)
        end
      end
    end
    assert(#rocks == expectedRocks and #trunks == expectedTrees * 5, "岩石或树干数量异常 " .. modelRoot.Name)
    record(string.format("%s|rocks=%d,trunks=%d", modelRoot.Name, #rocks, #trunks))
    return rocks, trunks
  end

  -- 编辑态按回读的圆柱轴线与半径测净距。游戏态用 PhysicsService 对实际地形复测。
  local function check_shots(trunks)
    for i, shot in ipairs(island.shots) do
      local start = point(shot) + vector(0, assets.muzzleY, 0)
      local delta = point(island.chest) - start
      local clearance, name = math.huge, ""
      for _, unit in ipairs(trunks) do
        local size = unit:GetProperty("Size")
        local base = unit:GetPosition()
        local up = unit:GetRotation() * vector(0, 1, 0)
        for index, height in ipairs(assets.arc) do
          local t = (index - 1) / (#assets.arc - 1)
          local p = delta * t + vector(0, height, 0) + start - base
          local along = p.x * up.x + p.y * up.y + p.z * up.z
          if along >= 0 and along <= size.y then
            local gap = (p - up * along).Magnitude - size.x / 2
            if gap < clearance then clearance, name = gap, unit.Name end
          end
        end
      end
      local result = string.format("shot%d|%.1f,%.1f gap=%.3f %s", i, shot.x, shot.z, clearance, name)
      if i == 3 then
        assert(clearance < 0 and name:find(trees[7].name, 1, true), result)
      else
        assert(clearance > 0, result)
      end
      record(result)
    end
  end

  local function check_gate(i, gate, rocks)
    local unit = assert(unique(port, gate.name, "RenderUnit"), gate.name)
    local p, q, s = gate_pose(gate)
    assert(unit:GetProperty("RenderMeshId") == assets.gate and unit:GetProperty("ModelVisible"), gate.name)
    assert(near(unit:GetPosition(), p) and near(unit:GetScale(), s), gate.name)
    local tangent = q * vector(1, 0, 0)
    assert(near(unit:GetRotation() * vector(1, 0, 0), tangent), gate.name)
    assert(near(unit:GetRotation() * vector(0, 0, 1), vector(0, 1, 0)), gate.name)
    -- 相邻环礁的碰撞包围盒沿门线投影，取两侧靠近通道的边缘。
    local function gap(list)
      local result = s.x * 5
      for _, rock in ipairs(list) do
        local extent = debugService:GetUnitCollisionExtent(rock)
        local offset = rock:GetPosition() - p
        if rock.Name:find("_树干_", 1, true) then
          local up = rock:GetRotation() * vector(0, 1, 0)
          offset = offset + up * (rock:GetProperty("Size").y / 2)
        end
        local half = (math.abs(tangent.x) * extent[1] + math.abs(tangent.z) * extent[3]) / 2
        result = math.min(result, math.abs(tangent.x * offset.x + tangent.z * offset.z) - half)
      end
      return result
    end
    local left, right = gap(rocks[(i + 2) % 4 + 1]), gap(rocks[i])
    local line = string.format("%s|span=%.3f left=%.3f right=%.3f width=%.3f", gate.name, s.x * 10, left, right, left + right)
    assert(math.min(left, right) >= MIN_GATE_SIDE_METERS, line)
    record(line)
  end

  local function rollback()
    local poses = {}
    for name, numbers in restore:gmatch("([^|~]+)|([^~]+)") do
      local vals = {}
      for num in numbers:gmatch("[^,]+") do vals[#vals + 1] = assert(tonumber(num)) end
      assert(#vals == 10 and not poses[name], name)
      poses[name] = vals
    end
    originals(function(key) assert(poses[key], "缺少回退坐标 " .. key) end)
    local base = unique(root, "AG5", "ModelUnit")
    assert(owned and owned ~= "", "缺少本批创建清单")
    if base then assert(#base:GetDescendants() == 84, "AG5 子树已变化") end
    if port then
      for _, child in ipairs(port:GetChildren()) do
        local i = tonumber(child.Name:match("^AH9_([1-4])$"))
        if i then
          assert(child:GetUnitType() == "ModelUnit" and #child:GetDescendants() == (i % 2 == 1 and 84 or 86), child.Name)
        else
          assert(child.Name:match("^harbor_east_gate_[1-4]$") and child:GetProperty("RenderMeshId") == assets.gate
            and #child:GetChildren() == 0, "港内有其他对象 " .. child.Name)
        end
      end
      port:Destroy()
    end
    if base then base:Destroy() end
    originals(function(key, unit)
      local v = poses[key]
      move(unit, vector(v[1], v[2], v[3]))
      rotate(unit, quaternion(v[4], v[5], v[6], v[7]))
      if unit ~= root then scale(unit, vector(v[8], v[9], v[10])) end
    end)
    record("回退完成")
  end

  -- 只读盘点按完整层级路径和属性排序。保留同名记录，分段返回以免 CLI 截断。
  local function inventory(parent, path, filter)
    for _, unit in ipairs(parent:GetChildren()) do
      if not filter or filter == unit then
        local kind = unit:GetUnitType()
        local fields = { path .. kind, unit.Name }
        local physical = kind == "WorldUnit" or kind == "SpawnLocationUnit"
        if physical or kind == "ModelUnit" or kind == "RenderUnit" then
          local p, q, s = unit:GetPosition(), unit:GetRotation(), unit:GetProperty("Scale")
          if type(s) == "number" then s = vector(s, s, s) end
          fields[#fields + 1] = string.format("%.3f,%.3f,%.3f", p.x, p.y, p.z)
          fields[#fields + 1] = string.format("%.5f,%.5f,%.5f,%.5f", q.x, q.y, q.z, q.w)
          fields[#fields + 1] = string.format("%.5f,%.5f,%.5f", s.x, s.y, s.z)
        end
        local function property(key)
          fields[#fields + 1] = tostring(unit:GetProperty(key))
        end
        if kind == "SpawnLocationUnit" then property("Capacity") end
        if physical or kind == "RenderUnit" then
          property("RenderMeshId")
          if physical then
            property("PhysicsActive")
            property("CanCollide")
            property("CanQuery")
          end
          property("ModelVisible")
          if physical then property("BodyType") end
          property("SkinId")
        end
        record(table.concat(fields, "|"))
        inventory(unit, path .. unit.Name .. "/")
      end
    end
  end

  local first = tonumber(mode:match("^objects(%d+)$"))
  if first then
    inventory(world, "")
    table.sort(rows)
    return #rows .. "~" .. table.concat(rows, "~", first, math.min(#rows, first + 63))
  elseif mode == "roots" then
    for _, unit in ipairs(world:GetChildren()) do record(unit:GetUnitType() .. "|" .. unit.Name) end
  elseif mode == "prefabs" then
    for _, id in ipairs(service:GetAllPrefabIds()) do
      if id:match("^map://") then record(id .. "|" .. service:GetPrefabValue(id, "Name")) end
    end
  elseif mode == "poses" then
    originals(pose)
  elseif mode == "prepare" or mode == "island" or mode == "berths" then
    assert(service:GetPrefabValue(assets.island, "Name") == "海岛2")
    assert(service:GetPrefabValue(assets.reef, "Name") == "组件组460")
    assert(service:GetPrefabValue(assets.rock, "Name") == "组件组431")
    editor:GetService("Selection"):Set({})
    if mode == "prepare" then
      assert(not port and not unique(root, "AG5", "ModelUnit"), "新增子树在布景前已存在")
      model(root, "AG5", assets.reef, point(island.center) + vector(0, 0.18, 0), 0.52)
      build_harbor()
    end
    if mode == "island" then build_island() end
    if mode == "berths" then build_berths() end
    editor:GetService("Selection"):Set({})
    record(mode)
  elseif mode == "check" then
    assert(near(root:GetPosition(), island.center), "海岛2尚未迁至 AG5")
    assert(port, "缺少东港")
    local sea = scene.sea
    assert(near(water:GetPosition(), vector((sea.minX + sea.maxX) / 2, sea.y + 0.005, (sea.minZ + sea.maxZ) / 2))
      and near(water:GetScale(), vector((sea.maxX - sea.minX) / 4, 1, (sea.maxZ - sea.minZ) / 4)), "海面范围异常")
    for i, spawn in ipairs(spawns) do
      assert(near(spawn:GetPosition(), harbor.berths[i]), "泊位错误")
      pose("spawn" .. i, spawn)
    end
    local base = assert(unique(root, "AG5", "ModelUnit"))
    assert(#port:GetChildren() == 8, "港口固定件数量异常")
    local _, trunks = check_terrain(root, 5, 8)
    for i, tree in ipairs(trees) do
      local parent = i <= 3 and root or base
      local trunk = tree_parts(parent, tree.name)[2]
      assert(near(trunk:GetPosition(), tree_origin(i)), tree.name)
      record("tree" .. i .. "|" .. tree.name .. " " .. tostring(trunk:GetPosition()))
    end
    record("chest|" .. tostring(point(island.chest)))
    check_shots(trunks)
    local rocks = {}
    for i = 1, 4 do
      local reef = assert(unique(port, "AH9_" .. i, "ModelUnit"))
      local shoreline, stems = check_terrain(reef, i % 2 == 1 and 1 or 2, 5)
      for _, stem in ipairs(stems) do shoreline[#shoreline + 1] = stem end
      rocks[i] = shoreline
    end
    for i, gate in ipairs(harbor.gates) do check_gate(i, gate, rocks) end
  elseif mode == "rollback" then
    local base = unique(root, "AG5", "ModelUnit")
    if base then inventory(root, island.name .. "/", base) end
    if port then inventory(world, "", port) end
    table.sort(rows)
    assert(table.concat(rows, "~") == owned, "本批创建清单与回退子树不符")
    rows = {}
    rollback()
  else
    error("未知场景操作 " .. mode)
  end
  table.sort(rows)
  return table.concat(rows, "~")
end
