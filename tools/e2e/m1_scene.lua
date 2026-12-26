-- 由 m1_scene.ps1 向当前地图编辑态注入配置。每批重新按父级和名称查找，重开后无需沿用 UnitID。
return function(editor, vector, quaternion, scene, assets, mode, restore)
  local world = editor:GetService("World")
  local service = editor:GetService("PrefabService")
  local island, harbor = scene.island, scene.harbor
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
    return math.abs(a.x - b.x) < 0.005 and math.abs(a.y - b.y) < 0.005 and math.abs(a.z - b.z) < 0.005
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
    if math.abs(dot) < 0.999999 then unit:SetRotation(rotation) end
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

  -- 以最低段树干的底点落位，树冠和五段隐藏碰撞体共用同一次刚体变换。
  local trees = {
    "01_棕榈树33", "05_棕榈树34_1", "10_棕榈树34", "05_棕榈树3205",
    "10_椰子树77", "12_棕榈树3204", "06_椰子树76", "09_椰子树78",
  }
  local function plant(parent, name, target, factor, turn)
    local trunk = assert(parent:FindFirstChild("树干碰撞"))
    local base = assert(trunk:FindFirstChild(name .. "_树干_1"), name)
    if near(base:GetPosition(), target) then return end
    local origin, rotation = base:GetPosition(), yaw(turn)
    local function transform(unit)
      move(unit, target + rotation * ((unit:GetPosition() - origin) * factor))
      scale(unit, unit:GetScale() * factor)
      rotate(unit, rotation * unit:GetRotation())
    end
    transform(assert(parent:FindFirstChild(name)))
    -- 最低段最后移动，重跑时用它检查落点。
    for i = 5, 1, -1 do transform(assert(trunk:FindFirstChild(name .. "_树干_" .. i))) end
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
    for i, name in ipairs(trees) do
      -- AB36 椰树的弯曲方向与遮挡射线对齐，甲乙两条射界均从树间穿过。
      local turn = i == 7 and -math.atan(2) or 0
      plant(i <= 3 and root or base, name, point(island.trees[i]) + vector(0, 0.28, 0),
        i <= 3 and 0.48 or 0.86, turn)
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
            local crown = assert(unit:GetParent():GetParent():FindFirstChild(stem), stem)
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
        for n = 0, 200 do
          local t = n / 200
          local p = delta * t + vector(0, 4 * assets.arcHeight * t * (1 - t), 0) + start - base
          local along = p.x * up.x + p.y * up.y + p.z * up.z
          if along >= 0 and along <= size.y then
            local gap = (p - up * along).Magnitude - size.x / 2
            if gap < clearance then clearance, name = gap, unit.Name end
          end
        end
      end
      local result = string.format("shot%d|%.1f,%.1f gap=%.3f %s", i, shot.x, shot.z, clearance, name)
      if i == 3 then
        assert(clearance < 0 and name:find(trees[7], 1, true), result)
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
    assert(math.min(left, right) >= 4.5, line)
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
  local function inventory(parent, path)
    for _, unit in ipairs(parent:GetChildren()) do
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
  elseif mode == "island" or mode == "harbor" or mode == "berths" then
    assert(service:GetPrefabValue(assets.island, "Name") == "海岛2")
    assert(service:GetPrefabValue(assets.reef, "Name") == "组件组460")
    assert(service:GetPrefabValue(assets.rock, "Name") == "组件组431")
    editor:GetService("Selection"):Set({})
    if mode == "island" then build_island() end
    if mode == "harbor" then build_harbor() end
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
    for i, name in ipairs(trees) do
      local parent = i <= 3 and root or base
      local trunk = parent:FindFirstChild("树干碰撞"):FindFirstChild(name .. "_树干_1")
      assert(near(trunk:GetPosition(), point(island.trees[i]) + vector(0, 0.28, 0)), name)
      record("tree" .. i .. "|" .. name .. " " .. tostring(trunk:GetPosition()))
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
    rollback()
  else
    error("未知场景操作 " .. mode)
  end
  table.sort(rows)
  return table.concat(rows, "~")
end
