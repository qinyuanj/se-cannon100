-- 在 Studio 的独立副本上核对弹体和岛礁，退出时回收本次加载的根。
local assetKey = "projectile_normal"
local probeName = ""
local action = "move"
assert(game:GetService("RunService"):IsStudio(), "仅允许 Studio 试玩")
local manifest = require("common.assets.migrated_manifest")
local entry = assert(manifest.get_entry(assetKey), assetKey)
local world = game:GetService("World")
local origin = Vector3.New(0, 0, 0)
local islandCounts = {
  island_2 = { rocks = 4, trees = 3 },
  island_460 = { rocks = 1, trees = 5 },
  island_431 = { rocks = 2, trees = 5 },
}
local projectileMeshes = {
  projectile_normal = "90001",
  projectile_rocket = "40601",
  projectile_torpedo = "400799",
}

local function check_blockers(root)
  local expected = assert(islandCounts[assetKey])
  local rocks, trunks, crowns = 0, 0, 0
  local physics = game:GetService("PhysicsService")
  local params = RaycastParams.New()
  params.FilterType = Enums.RaycastFilterType.Include
  for _, unit in ipairs(root:GetDescendants()) do
    if not unit:IsA("WorldUnit") then goto continue end
    local stem, segment = unit.Name:match("^(.*)_树干_(%d+)$")
    if unit.PhysicsActive then
      assert(unit.CanCollide and unit.CanQuery, unit.Name)
      params.FilterDescendantsInstances = { unit }
      if stem then
        assert(not unit.ModelVisible, unit.Name)
        local pivot = unit:GetPivot()
        local center = pivot.Position + pivot.UpVector * (1.5 * unit:GetScale().y)
        local side = pivot.RightVector * 4
        local hit = physics:Raycast(center - side, side * 2, params)
        assert(hit and hit.Instance == unit, "射线未命中 " .. unit.Name)
        trunks = trunks + 1
        if tonumber(segment) == 5 then
          local crown = assert(root:FindFirstChild(stem), stem)
          params.FilterDescendantsInstances = { crown, unit }
          local up = Vector3.New(0, 12, 0)
          local top = physics:Raycast(center + up, up * -2, params)
          assert(top and top.Instance == unit, "穿冠射线失败 " .. stem)
          crowns = crowns + 1
        end
      else
        assert(unit.ModelVisible, unit.Name)
        rocks = rocks + 1
      end
    else
      assert(not stem and not unit.CanQuery and not unit.CanCollide, unit.Name)
    end
    ::continue::
  end
  assert(rocks == expected.rocks and trunks == expected.trees * 5 and crowns == expected.trees,
    "岩石或树干碰撞体数量不符")
  return string.format("rocks=%d trunks=%d crowns=%d", rocks, trunks, crowns)
end

local function check(root)
  root.Parent = world
  local isIsland = entry.category == manifest.CATEGORIES.ISLAND
  local parts, count = {}, 0
  for _, unit in ipairs(root:GetDescendants()) do
    if unit:IsA("WorldUnit") then
      local relative = root:GetPivot():ToObjectSpace(unit:GetPivot())
      assert(relative.Position.Magnitude < 60, "子件残留制作坐标 " .. unit.Name)
      parts[unit] = relative
      count = count + 1
      if not isIsland then
        assert(unit.RenderMeshId == "official://mesh/" .. projectileMeshes[assetKey], unit.Name)
        assert(not unit.CanCollide and not unit.CanQuery and not unit.PhysicsActive and not unit.CanTouch, unit.Name)
      end
    end
  end
  local expected = isIsland and entry.sourceBaseline.childCount + islandCounts[assetKey].trees * 5 or 1
  assert(count == expected, "子件数不符 " .. count)
  for index, yaw in ipairs({ 0, 180, 270, 90 }) do
    local target = CFrame.New(210 + index * 10, 8 - index * 2, 250 + index * 10)
      * CFrame.FromEulerAnglesYXZ(0, math.rad(yaw), 0)
    root:PivotTo(target)
    for unit, reference in pairs(parts) do
      local actual = target:ToObjectSpace(unit:GetPivot())
      assert((actual.Position - reference.Position).Magnitude < 0.002
        and (actual.LookVector - reference.LookVector).Magnitude < 0.001
        and (actual.RightVector - reference.RightVector).Magnitude < 0.001, "转向偏差 " .. unit.Name)
    end
  end
  if isIsland then
    root.Name = probeName
    return "M0_STAGE ready=true key=" .. assetKey
  end
  return string.format("M0_ASSET ok=true key=%s directions=4 parts=%d mesh=%s",
    assetKey, count, projectileMeshes[assetKey])
end

-- 物理查询在枢轴变换后的下一帧才能命中新的碰撞位置。
local isIsland = entry.category == manifest.CATEGORIES.ISLAND
if isIsland then
  assert(probeName:match("^M0_island_%x+$"), "岛礁需要独立探针实例名")
  local staged = world:FindFirstChild(probeName)
  if action == "cleanup" then
    if staged then staged:Destroy() end
    return "M0_CLEAN ok=true"
  end
  if action == "rays" then
    assert(staged and staged.AssetId == entry.prefabUri, "缺少本次临时岛礁")
    local details = check_blockers(staged)
    return string.format("M0_ASSET ok=true key=%s directions=4 parts=%d %s",
      assetKey, entry.sourceBaseline.childCount + islandCounts[assetKey].trees * 5, details)
  end
  assert(not staged, "临时岛礁重名")
end
local assets = game:GetService("AssetService")
local roots = assert(assets:LoadUnitAssetByData(entry.prefabUri, { Position = origin }), assetKey)
local ok, result = pcall(check, roots[1])
-- LoadUnitAssetByData 同时返回根与子件。跨帧验证时保持整棵树，回收根会连同子件销毁。
if (not ok or not isIsland) and roots[1] then
  roots[1]:Destroy()
end
assert(ok, assetKey .. " " .. tostring(result))
return result
