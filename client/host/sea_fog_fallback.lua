-- 客户端 LightingService 大气雾启动幂等兜底（L4 宿主壳层）。
-- 若编辑态已持久化启用 Fog 则原样复用；仅在缺失有效 Fog 时兜底创建或原地启用定案参数。
local sea_fog_fallback = {}

local DEFAULT_FOG_NAME = "sea_atmospheric_fog"
local ATMOSPHERIC_COLOR_RGBA = { 182, 212, 234, 255 }
local ATMOSPHERIC_BRIGHTNESS = 1.0
local ATMOSPHERIC_DENSITY = 6.0
local ATMOSPHERIC_START_DISTANCE = 150.0
local ATMOSPHERIC_END_DISTANCE = 480.0
local HEIGHT_FOG_DENSITY = 0.0

local function safe_call(fn, ...)
  if type(fn) ~= "function" then
    return nil
  end
  local ok, result = pcall(fn, ...)
  return ok and result or nil
end

local function is_unit_class(unit, className)
  if unit == nil then
    return false
  end
  local matched = safe_call(function()
    if type(unit.IsA) == "function" then
      return unit:IsA(className) == true
    end
    return unit.Kind == className
  end)
  return matched == true
end

local function list_children(parent)
  local children = safe_call(function()
    if type(parent.GetChildren) == "function" then
      return parent:GetChildren()
    end
    return nil
  end)
  if type(children) == "table" then
    return children
  end
  return nil
end

local function find_fog_nodes(lighting)
  local enabledFog, disabledFog = nil, nil
  local children = list_children(lighting)
  if children then
    for _, child in ipairs(children) do
      if is_unit_class(child, "Fog") then
        local isEnabled = safe_call(function() return child.Enabled == true end) == true
        if isEnabled then
          enabledFog = enabledFog or child
        else
          disabledFog = disabledFog or child
        end
      end
    end
    return enabledFog, disabledFog
  end

  local single = safe_call(function()
    if type(lighting.FindFirstChildOfClass) == "function" then
      return lighting:FindFirstChildOfClass("Fog")
    end
    if type(lighting.FindFirstChildWhichIsA) == "function" then
      return lighting:FindFirstChildWhichIsA("Fog")
    end
    return nil
  end)
  if single then
    local isEnabled = safe_call(function() return single.Enabled == true end) == true
    if isEnabled then
      return single, nil
    end
    return nil, single
  end
  return nil, nil
end

local function apply_fog_params(fog, lighting)
  safe_call(function() fog.Parent = lighting end)
  safe_call(function()
    fog.AtmosphericColor = Color.New(
      ATMOSPHERIC_COLOR_RGBA[1],
      ATMOSPHERIC_COLOR_RGBA[2],
      ATMOSPHERIC_COLOR_RGBA[3],
      ATMOSPHERIC_COLOR_RGBA[4]
    )
  end)
  safe_call(function() fog.AtmosphericBrightness = ATMOSPHERIC_BRIGHTNESS end)
  safe_call(function() fog.AtmosphericDensity = ATMOSPHERIC_DENSITY end)
  safe_call(function() fog.AtmosphericStartDistance = ATMOSPHERIC_START_DISTANCE end)
  safe_call(function() fog.AtmosphericEndDistance = ATMOSPHERIC_END_DISTANCE end)
  safe_call(function() fog.HeightFogDensity = HEIGHT_FOG_DENSITY end)
  safe_call(function() fog.Enabled = true end)
end

local function enable_sky_fog(lighting)
  local updated = false
  local children = list_children(lighting)
  if children then
    for _, child in ipairs(children) do
      if is_unit_class(child, "BaseSky") then
        local ok = pcall(function() child.AffectedByFog = true end)
        if ok then
          updated = true
        end
      end
    end
    return updated
  end

  local sky = safe_call(function()
    if type(lighting.FindFirstChildWhichIsA) == "function" then
      return lighting:FindFirstChildWhichIsA("BaseSky")
    end
    return nil
  end)
  if sky then
    local ok = pcall(function() sky.AffectedByFog = true end)
    if ok then
      updated = true
    end
  end
  return updated
end

local function create_fog(lighting, world)
  local props = { Name = DEFAULT_FOG_NAME, Parent = lighting }
  local fog = safe_call(function()
    if game and type(game.CreateUnit) == "function" then
      return game:CreateUnit("Fog", props)
    end
    return nil
  end)
  if fog then
    return fog
  end
  if world then
    return safe_call(function()
      if type(world.CreateUnit) == "function" then
        return world:CreateUnit("Fog", props)
      end
      return nil
    end)
  end
  return nil
end

function sea_fog_fallback.ensure(options)
  options = options or {}
  local lighting = options.lighting or safe_call(function()
    return game and game:GetService("LightingService") or nil
  end)
  if not lighting then
    return {
      status = "skipped",
      reason = "missing_lighting",
      created = false,
      fog = nil,
      skyUpdated = false,
    }
  end

  local enabledFog, disabledFog = find_fog_nodes(lighting)
  if enabledFog then
    return {
      status = "reused",
      created = false,
      fog = enabledFog,
      skyUpdated = false,
    }
  end

  if disabledFog then
    apply_fog_params(disabledFog, lighting)
    local skyUpdated = enable_sky_fog(lighting)
    return {
      status = "configured",
      created = false,
      fog = disabledFog,
      skyUpdated = skyUpdated,
    }
  end

  local world = options.world or safe_call(function()
    return game and game:GetService("World") or nil
  end)
  local fog = create_fog(lighting, world)
  if not fog then
    return {
      status = "failed",
      reason = "create_fog_failed",
      created = false,
      fog = nil,
      skyUpdated = false,
    }
  end

  apply_fog_params(fog, lighting)
  local skyUpdated = enable_sky_fog(lighting)
  return {
    status = "created",
    created = true,
    fog = fog,
    skyUpdated = skyUpdated,
  }
end

return sea_fog_fallback
