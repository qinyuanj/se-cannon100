-- 两个实机探针离线共用的偏航坐标、模型和装配替身。
local manifest = require("common.assets.migrated_manifest")

local SHIPS = {}
for _, entry in ipairs(manifest.list_entries("ship")) do SHIPS[entry.prefabUri] = entry end

local vector_mt = {}
local function vec(x, y, z)
  return setmetatable({ x = x or 0, y = y or 0, z = z or 0 }, vector_mt)
end
function vector_mt.__index(self, key)
  if key == "Magnitude" then return math.sqrt(self.x * self.x + self.y * self.y + self.z * self.z) end
end
function vector_mt.__sub(lhs, rhs) return vec(lhs.x - rhs.x, lhs.y - rhs.y, lhs.z - rhs.z) end
function vector_mt.__add(lhs, rhs) return vec(lhs.x + rhs.x, lhs.y + rhs.y, lhs.z + rhs.z) end
function vector_mt.__mul(value, scale) return vec(value.x * scale, value.y * scale, value.z * scale) end

local function rotate(x, y, z, yaw)
  local cosYaw, sinYaw = math.cos(yaw), math.sin(yaw)
  return x * cosYaw + z * sinYaw, y, -x * sinYaw + z * cosYaw
end
local cframe_mt = {}
local function cframe(x, y, z, yaw)
  x, y, z, yaw = x or 0, y or 0, z or 0, yaw or 0
  local sinYaw, cosYaw = math.sin(yaw), math.cos(yaw)
  return setmetatable({
    x = x, y = y, z = z, yaw = yaw,
    Position = vec(x, y, z), LookVector = vec(sinYaw, 0, cosYaw), RightVector = vec(cosYaw, 0, -sinYaw),
  }, cframe_mt)
end
local function multiply_cframe(lhs, rhs)
  local x, y, z = rotate(rhs.x, rhs.y, rhs.z, lhs.yaw)
  return cframe(lhs.x + x, lhs.y + y, lhs.z + z, lhs.yaw + rhs.yaw)
end
local function inverse_cframe(value)
  local x, y, z = rotate(-value.x, -value.y, -value.z, -value.yaw)
  return cframe(x, y, z, -value.yaw)
end
cframe_mt.__mul = multiply_cframe
cframe_mt.__index = cframe_mt
function cframe_mt:ToObjectSpace(other) return multiply_cframe(inverse_cframe(self), other) end

local unit_methods, unit_mt = {}, {}
unit_mt.__index = function(self, key)
  if key == "CanCollide" and rawget(self, "_sticky") ~= nil then return rawget(self, "_sticky") end
  return unit_methods[key]
end
unit_mt.__newindex = function(self, key, value)
  if not (key == "CanCollide" and rawget(self, "_sticky")) then rawset(self, key, value) end
end
local function unit(registry, props, className)
  local value = setmetatable({ _registry = registry, _className = className }, unit_mt)
  for key, item in pairs(props or {}) do rawset(value, key == "CFrame" and "_pivot" or key, item) end
  if rawget(value, "_pivot") == nil then rawset(value, "_pivot", cframe()) end
  registry[#registry + 1] = value
  return value
end
function unit_methods:GetPivot()
  local throwAt = rawget(self, "_throwAt")
  if throwAt then
    local calls = (rawget(self, "_pivotCalls") or 0) + 1
    rawset(self, "_pivotCalls", calls)
    if calls == throwAt then error("simulated pivot failure", 0) end
  end
  return rawget(self, "_pivot")
end
function unit_methods:PivotTo(pivot)
  local old = rawget(self, "_pivot")
  rawset(self, "_pivot", pivot)
  if rawget(self, "_moves") and old then
    local delta = multiply_cframe(pivot, inverse_cframe(old))
    for _, child in ipairs(self:GetChildren()) do
      if not rawget(child, "_freeze") then rawset(child, "_pivot", multiply_cframe(delta, rawget(child, "_pivot"))) end
    end
  end
end
function unit_methods:ScaleTo(scale)
  local ratio, base = scale / (rawget(self, "_rootScale") or 1), rawget(self, "_pivot")
  rawset(self, "_rootScale", scale)
  rawset(self, "Scale", scale)
  for _, child in ipairs(self:GetChildren()) do
    local pivot = rawget(child, "_pivot")
    local rx, ry, rz = rotate(pivot.x - base.x, pivot.y - base.y, pivot.z - base.z, -base.yaw)
    local x, y, z = rotate(rx * ratio, ry * ratio, rz * ratio, base.yaw)
    rawset(child, "_pivot", cframe(base.x + x, base.y + y, base.z + z, pivot.yaw))
    local current = rawget(child, "Scale")
    if type(current) == "table" and current.x ~= nil then
      local nextScale = vec(current.x * ratio, current.y * ratio, current.z * ratio)
      if rawget(child, "_clamp") then nextScale = vec(nextScale.x, nextScale.y, math.abs(nextScale.x)) end
      rawset(child, "Scale", nextScale)
    end
  end
end
function unit_methods:GetChildren()
  local result = {}
  for _, candidate in ipairs(rawget(self, "_registry")) do
    if rawget(candidate, "Parent") == self and not rawget(candidate, "_destroyed") then result[#result + 1] = candidate end
  end
  return result
end
function unit_methods:GetDescendants() return self:GetChildren() end
function unit_methods:IsA(className) return rawget(self, "_className") == className end
function unit_methods:Destroy()
  if rawget(self, "_destroyed") then return end
  if rawget(self, "_failDestroy") then error("simulated destroy failure", 0) end
  for _, child in ipairs(self:GetChildren()) do child:Destroy() end
  rawset(self, "_destroyed", true)
  rawset(self, "Parent", nil)
end

local NEGATIVE_SCALES = { vec(-1, 1, 1), vec(1, 1, -1), vec(-0.75, 1.25, -1.5) }
local NORMAL_SCALES = { vec(1, 1, 1), vec(1.5, 0.5, 0.75), vec(0.5, 1, 2) }
local function build_preset(registry, uri, options)
  local entry = assert(SHIPS[uri], "unexpected preset uri " .. tostring(uri))
  local spline = entry.sourceBaseline.splineRecordCount or 0
  local total = math.max(entry.sourceBaseline.childCount + spline * 2 + (options.modelDelta or 0), 1)
  local negative = math.min(entry.sourceBaseline.negativeScaleRecordCount or 0, total)
  local root = unit(registry, {
    Name = "MockRoot", Scale = 1, _rootScale = 1, _moves = true, ModelVisible = true,
    CanCollide = true, CanQuery = true, CanTouch = true, PhysicsActive = true,
  }, "ModelUnit")
  for index = 1, total do
    local scale = (index <= negative and NEGATIVE_SCALES or NORMAL_SCALES)[(index - 1) % 3 + 1]
    local props = {
      Parent = root, Name = string.format("part_%04d", index),
      RenderMeshId = "official://mesh/mock", SkinId = "official://skin/mock",
      ModelVisible = true, CanCollide = true, CanQuery = true, CanTouch = true, PhysicsActive = false,
      ModelColor1 = index % 5, ModelColor2 = (index * 2) % 7, ModelColor3 = 1, ModelColor4 = 1,
      ModelAlpha = 1, CastShadow = true, Scale = scale, _clamp = scale.x ~= scale.z or scale.z < 0,
      CFrame = cframe(((index % 7) - 3) * 0.25, 0.2 + (index % 5) * 0.1,
        -((index % 9) - 4) * 0.3, math.rad((index * 37) % 360)),
    }
    if options.faulty == index then
      if options.sticky then props.CanCollide, props._sticky = nil, true end
      if options.throwAt then props._throwAt = options.throwAt end
      if options.freeze then props._freeze = true end
    end
    unit(registry, props, "WorldUnit")
  end
  return root
end

local function make_game(options)
  local registry, roots, hulls, loadCount = {}, {}, {}, 0
  local world = unit(registry, { Name = "World" }, "World")
  local gameObject = {}
  local services = {
    World = world,
    RunService = { IsStudio = function() return options.isStudio ~= false end },
    AssetService = {
      LoadUnitAssetByData = function(_self, uri)
        loadCount = loadCount + 1
        local root = build_preset(registry, uri, options)
        roots[#roots + 1] = root
        return { root }
      end,
    },
  }
  function gameObject:GetService(name) return services[name] end
  function gameObject:CreateUnit(className, props)
    if className == "RenderUnit" and props.Parent == world then
      local created = unit(registry, props, className)
      rawset(created, "ModelVisible", true)
      if options.failDestroy then rawset(created, "_failDestroy", true) end
      hulls[#hulls + 1] = created
      return created
    end
    if className == "RenderUnit" and options.failReplacement == props.Name
      and (options.failReplacementOnLoad == nil or loadCount == options.failReplacementOnLoad) then
      return nil
    end
    local created = unit(registry, props, className)
    if className == "RenderUnit" and rawget(created, "ModelVisible") == nil then rawset(created, "ModelVisible", true) end
    return created
  end
  return { game = gameObject, world = world, roots = roots, hulls = hulls, load_count = function() return loadCount end }
end

return {
  make_game = make_game,
  vector = vec,
  cframe = cframe,
}
