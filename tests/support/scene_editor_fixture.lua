local run = require("tools.e2e.m1_scene")
local scene = require("common.domain.scene_config").get_scene()
local vector = require("tests.support.ship_probe_fixture").vector
local function quaternion(x, y, z, w)
  return setmetatable({ x = x, y = y, z = z, w = w }, { __mul = function(_, value) return value end })
end

local function unit(parent, name, kind)
  local obj = { Name = name, children = {}, position = vector(), scale = vector(1, 1, 1),
    rotation = quaternion(0, 0, 0, 1), props = {} }
  if parent then table.insert(parent.children, obj) end
  function obj:GetUnitType() return kind end
  function obj:GetChildren() return self.children end
  function obj:GetDescendants()
    local values = {}
    for _, child in ipairs(self.children) do
      table.insert(values, child)
      for _, item in ipairs(child:GetDescendants()) do table.insert(values, item) end
    end
    return values
  end
  function obj:FindFirstChild(key)
    for _, child in ipairs(self.children) do
      if child.Name == key then return child end
    end
  end
  function obj:GetProperty(key)
    if key == "Scale" then return self.scale end
    if key == "Capacity" then return 1 end
    return self.props[key]
  end
  function obj:SetProperty(key, val)
    if key == "Scale" then self.scale = val else self.props[key] = val end
  end
  function obj:SetParent(newParent)
    if parent then
      for i, child in ipairs(parent.children) do
        if child == self then table.remove(parent.children, i) break end
      end
    end
    parent = newParent
    if newParent then table.insert(newParent.children, self) end
  end
  function obj:GetPosition() return self.position end
  function obj:SetPosition(p)
    if self.interrupt then error("模拟中断") end
    self.position = p
  end
  function obj:GetRotation() return self.rotation end
  function obj:SetRotation(q) self.rotation = q end
  function obj:GetScale() return self.scale end
  function obj:SetScale(v) self.scale = v end
  function obj:Destroy()
    self.destroyed = true
    if parent then
      for i, child in ipairs(parent.children) do
        if self == child then table.remove(parent.children, i) break end
      end
    end
  end
  return obj
end

return function()
  local world = unit(nil, "World", "World")
  function world:CreateUnit(kind, opts)
    return unit(self, opts and opts.Name or kind, kind)
  end
  local root = unit(world, "海岛2", "ModelUnit")
  local water = unit(world, "绕岛试航水面", "RenderUnit")
  unit(world, "西", "SpawnLocationUnit")
  unit(world, "东", "SpawnLocationUnit").position = vector(1, 0, 0)
  local base = unit(root, "AG5", "ModelUnit")
  local stems = unit(root, "树干碰撞", "ModelUnit")
  local extra = unit(base, "树干碰撞", "ModelUnit")
  for i, name in ipairs({ "01_棕榈树33", "05_棕榈树34_1", "10_棕榈树34", "05_棕榈树3205",
    "10_椰子树77", "12_棕榈树3204", "06_椰子树76", "09_椰子树78" }) do
    unit(i <= 3 and root or base, name, "WorldUnit")
    for j = 1, 5 do unit(i <= 3 and stems or extra, name .. "_树干_" .. j, "WorldUnit") end
  end
  for _, name in ipairs({ "03_绿地岩石458", "04_绿地岩石561", "07_绿地岩石230", "09_绿地岩石457",
    "02_灌木0", "06_灌木1", "08_玫瑰花丛1", "11_三叶草0", "12_玫瑰花丛0" }) do unit(root, name, "WorldUnit") end
  for _, name in ipairs({ "03_高草丛643", "01_尖草丛143", "07_尖草丛139", "11_尖草丛141" }) do
    unit(base, name, "WorldUnit")
  end
  for i = #base:GetDescendants() + 1, 84 do unit(base, "装饰" .. i, "WorldUnit") end
  local lighting = { FilmicTonemapEnabled = false, Intensity = 2.8, AmbientIntensity = 0.85 }
  local services = { World = world, Lighting = lighting, Selection = { Set = function() end },
    PrefabService = { GetPrefabValue = function(_, key) return key end } }
  local editor = { GetService = function(_, name) return services[name] end }
  local assets = { island = "海岛2", reef = "组件组460", rock = "组件组431" }
  local function invoke(mode, restore, owned, m3)
    return run(editor, vector, quaternion, scene, assets, mode, restore or "", owned, nil, nil, m3)
  end
  return invoke, base, stems, extra, { world = world, water = water, lighting = lighting, root = root }
end
