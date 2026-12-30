-- 客户端 LightingService 大气雾启动幂等兜底离线单测（L1 UnitRules）。

local function make_unit(kind, props)
  local unit = {}
  for key, value in pairs(props or {}) do
    unit[key] = value
  end
  unit.Kind = kind
  unit._children = {}
  unit._destroyed = false

  local methods = {}
  function methods.IsA(target, className)
    if target.Kind == className or className == "Unit" then
      return true
    end
    if className == "BaseSky" and (target.Kind == "Sky" or target.Kind == "GradientSky") then
      return true
    end
    return false
  end
  function methods.GetChildren(target)
    local list = {}
    for _, child in ipairs(target._children) do
      if not child._destroyed then
        list[#list + 1] = child
      end
    end
    return list
  end
  function methods.FindFirstChildOfClass(target, className)
    for _, child in ipairs(target._children) do
      if not child._destroyed and child.Kind == className then
        return child
      end
    end
    return nil
  end
  function methods.FindFirstChildWhichIsA(target, className)
    for _, child in ipairs(target._children) do
      if not child._destroyed and child:IsA(className) then
        return child
      end
    end
    return nil
  end

  setmetatable(unit, {
    __index = methods,
    __newindex = function(target, key, value)
      if key == "Parent" then
        local old = rawget(target, "_parent")
        if old and old._children then
          for index, child in ipairs(old._children) do
            if child == target then
              table.remove(old._children, index)
              break
            end
          end
        end
        rawset(target, "_parent", value)
        rawset(target, "Parent", value)
        if value and value._children then
          value._children[#value._children + 1] = target
        end
      else
        rawset(target, key, value)
      end
    end,
  })
  if props and props.Parent then
    local parent = props.Parent
    unit.Parent = nil
    unit.Parent = parent
  end
  return unit
end

local function make_env(options)
  options = options or {}
  local state = {
    created = {},
    gameCreateCalls = 0,
    worldCreateCalls = 0,
  }
  local lighting = nil
  if not options.noLighting then
    lighting = make_unit("LightingService", { Name = "LightingService" })
  end
  local world = make_unit("World", { Name = "World" })
  local function create_unit(source, kind, props)
    if source == "game" then
      state.gameCreateCalls = state.gameCreateCalls + 1
    else
      state.worldCreateCalls = state.worldCreateCalls + 1
    end
    if options.onCreateUnit then
      local intercepted, replacement = options.onCreateUnit(source, kind, props)
      if intercepted then
        return replacement
      end
    end
    local unit = make_unit(kind, props)
    if source == "world" and unit.Parent == nil then
      unit.Parent = world
    end
    state.created[#state.created + 1] = unit
    return unit
  end
  function world:CreateUnit(kind, props)
    return create_unit("world", kind, props)
  end
  local services = {
    LightingService = lighting,
    World = world,
  }
  local gameObj = {
    GetService = function(_, name)
      return services[name]
    end,
  }
  if not options.noGameCreateUnit then
    function gameObj:CreateUnit(kind, props)
      return create_unit("game", kind, props)
    end
  end
  local env
  env = setmetatable({
    game = gameObj,
    Color = {
      New = function(r, g, b, a)
        return { r = r, g = g, b = b, a = a }
      end,
    },
  }, { __index = _G })
  env._G = env
  local module = assert(loadfile("client/host/sea_fog_fallback.lua", "t", env))()
  return {
    module = module,
    lighting = lighting,
    world = world,
    state = state,
    env = env,
  }
end

local function count_fogs(lighting)
  local count = 0
  for _, child in ipairs(lighting:GetChildren()) do
    if child:IsA("Fog") then
      count = count + 1
    end
  end
  return count
end

describe("client.host.sea_fog_fallback (客户端大气雾启动幂等兜底)", function()
  it("LightingService 缺失 Fog 时自动创建定案参数 Fog 并开启 BaseSky.AffectedByFog，二次调用幂等复用", function()
    local h = make_env()
    local sky = make_unit("Sky", { Name = "Sky", Parent = h.lighting, AffectedByFog = false })

    local first = h.module.ensure()
    assert.are.equal("created", first.status)
    assert.is_true(first.created)
    assert.is_true(first.skyUpdated)
    assert.are.equal(1, count_fogs(h.lighting))
    assert.are.equal(1, h.state.gameCreateCalls)

    local fog = first.fog
    assert.is_truthy(fog)
    assert.are.equal(h.lighting, fog.Parent)
    assert.is_true(fog.Enabled)
    assert.are.same({ r = 182, g = 212, b = 234, a = 255 }, fog.AtmosphericColor)
    assert.is_near(1.0, fog.AtmosphericBrightness, 1e-6)
    assert.is_near(6.0, fog.AtmosphericDensity, 1e-6)
    assert.is_near(150.0, fog.AtmosphericStartDistance, 1e-6)
    assert.is_near(480.0, fog.AtmosphericEndDistance, 1e-6)
    assert.is_near(0.0, fog.HeightFogDensity, 1e-6)
    assert.is_true(sky.AffectedByFog)

    -- 模拟后续调整，验证二次 ensure 直接复用不覆盖、不重复创建
    fog.AtmosphericDensity = 4.5
    local second = h.module.ensure()
    assert.are.equal("reused", second.status)
    assert.is_false(second.created)
    assert.is_false(second.skyUpdated)
    assert.are.equal(fog, second.fog)
    assert.are.equal(1, count_fogs(h.lighting))
    assert.are.equal(1, h.state.gameCreateCalls)
    assert.is_near(4.5, fog.AtmosphericDensity, 1e-6)
  end)

  it("已存在 Enabled == true 的 Fog 时原样复用，不覆盖属性、不重复创建也不改动 BaseSky", function()
    local h = make_env()
    local existing = make_unit("Fog", {
      Name = "EditorPersistedFog",
      Parent = h.lighting,
      Enabled = true,
      AtmosphericColor = { r = 190, g = 220, b = 240, a = 255 },
      AtmosphericBrightness = 1.2,
      AtmosphericDensity = 5.0,
      AtmosphericStartDistance = 170.0,
      AtmosphericEndDistance = 500.0,
      HeightFogDensity = 0.5,
    })
    local sky = make_unit("GradientSky", { Name = "GradientSky", Parent = h.lighting, AffectedByFog = false })

    local result = h.module.ensure()
    assert.are.equal("reused", result.status)
    assert.is_false(result.created)
    assert.is_false(result.skyUpdated)
    assert.are.equal(existing, result.fog)
    assert.are.equal(1, count_fogs(h.lighting))
    assert.are.equal(0, h.state.gameCreateCalls)
    assert.are.equal(0, h.state.worldCreateCalls)
    assert.are.same({ r = 190, g = 220, b = 240, a = 255 }, existing.AtmosphericColor)
    assert.is_near(1.2, existing.AtmosphericBrightness, 1e-6)
    assert.is_near(5.0, existing.AtmosphericDensity, 1e-6)
    assert.is_near(170.0, existing.AtmosphericStartDistance, 1e-6)
    assert.is_near(500.0, existing.AtmosphericEndDistance, 1e-6)
    assert.is_near(0.5, existing.HeightFogDensity, 1e-6)
    assert.is_false(sky.AffectedByFog)
  end)

  it("存在禁用态 Fog（Enabled == false）时原地启用并写入定案参数，避免双 Fog 冲突且二次调用幂等", function()
    local h = make_env()
    local disabled = make_unit("Fog", {
      Name = "DisabledFog",
      Parent = h.lighting,
      Enabled = false,
      AtmosphericColor = { r = 0, g = 0, b = 0, a = 255 },
      AtmosphericDensity = 0,
    })
    local sky = make_unit("BaseSky", { Name = "BaseSky", Parent = h.lighting, AffectedByFog = false })

    local first = h.module.ensure()
    assert.are.equal("configured", first.status)
    assert.is_false(first.created)
    assert.is_true(first.skyUpdated)
    assert.are.equal(disabled, first.fog)
    assert.are.equal(1, count_fogs(h.lighting))
    assert.are.equal(0, h.state.gameCreateCalls)
    assert.is_true(disabled.Enabled)
    assert.are.same({ r = 182, g = 212, b = 234, a = 255 }, disabled.AtmosphericColor)
    assert.is_near(1.0, disabled.AtmosphericBrightness, 1e-6)
    assert.is_near(6.0, disabled.AtmosphericDensity, 1e-6)
    assert.is_near(150.0, disabled.AtmosphericStartDistance, 1e-6)
    assert.is_near(480.0, disabled.AtmosphericEndDistance, 1e-6)
    assert.is_near(0.0, disabled.HeightFogDensity, 1e-6)
    assert.is_true(sky.AffectedByFog)

    local second = h.module.ensure()
    assert.are.equal("reused", second.status)
    assert.are.equal(disabled, second.fog)
    assert.are.equal(1, count_fogs(h.lighting))
  end)

  it("无 game.CreateUnit 时回退 world:CreateUnit；缺失 LightingService / BaseSky 或创建失败时安全降级", function()
    local fallbackWorld = make_env({ noGameCreateUnit = true })
    local created = fallbackWorld.module.ensure()
    assert.are.equal("created", created.status)
    assert.is_true(created.created)
    assert.is_false(created.skyUpdated)
    assert.are.equal(1, fallbackWorld.state.worldCreateCalls)
    assert.are.equal(fallbackWorld.lighting, created.fog.Parent)

    local missingLighting = make_env({ noLighting = true })
    local skipped = missingLighting.module.ensure()
    assert.are.equal("skipped", skipped.status)
    assert.are.equal("missing_lighting", skipped.reason)
    assert.is_false(skipped.created)

    local failedCreate = make_env({
      onCreateUnit = function()
        return true, nil
      end,
    })
    local failed = failedCreate.module.ensure()
    assert.are.equal("failed", failed.status)
    assert.are.equal("create_fog_failed", failed.reason)
    assert.is_false(failed.created)
  end)
end)
