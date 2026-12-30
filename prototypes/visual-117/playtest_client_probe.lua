-- 原型 #117 试玩态客户端运行时探针（纯内存临时包装 client/host/reward_presenter.lua，零修改 git 追踪源码）
-- 验证 #114 契约：在 models[key].beaconUnit 上 1:1 挂载/跟随/销毁宝箱光柱与漂流瓶贴水水圈，零孤儿回收 + 50 只在线性能采样。
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsClient(), "仅限 SE Studio 试玩客户端")
local main = require("client.main")
if main.proto117Client then
  return main.proto117Client.inspect()
end

local world = game:GetService("World")
local profileService = game:GetService("ProfileService")
local presenter = assert(main.rewardPresenter, "missing main.rewardPresenter")

local CHEST_PREFIX = "fx_宝箱光柱_"
local BOTTLE_PREFIX = "fx_漂流瓶水圈_"
local RING_Y_OFFSET = 0.20
local CYL_NATIVE_H = 3.0
local CYL_NATIVE_R = 1.5
local TORUS_NATIVE_D = 3.0
local HISTOGRAM_SLOTS = 1001

local state = {
  active = true,
  chestMode = "beam_a",   -- none | beam_a | beam_b | beam_c
  bottleMode = "ring_b",  -- none | ring_b | ring_c | fx_3556 | fx_2246
  crownTopY = 11.11,
  createdBeacons = 0,
  destroyedBeacons = 0,
  tempFx = {},
  perf = nil,
  heartbeatConn = nil,
  nextProfileAt = 0,
  savedCam = nil,
  overrideCFrame = nil,
}

local function safe_call(fn, ...)
  if type(fn) ~= "function" then return nil end
  local ok, res = pcall(fn, ...)
  return ok and res or nil
end

local function destroy_unit(unit)
  if not unit then return end
  safe_call(function() unit.Visible = false end)
  safe_call(function() unit.ModelVisible = false end)
  safe_call(function() unit:RemoveFromParent() end)
  safe_call(function() unit:Destroy() end)
end

local function disable_collision(unit)
  for _, field in ipairs({ "CanCollide", "CanQuery", "CanTouch", "PhysicsActive", "CastShadow" }) do
    safe_call(function() unit[field] = false end)
  end
end

local function make_translucent_render(parent, name, meshId, skinId, pos, scale, colRGB, alpha, emissive)
  local u = safe_call(function()
    return world:CreateUnit("RenderUnit", {
      Name = name,
      RenderMeshId = meshId,
      SkinId = skinId,
      Position = pos,
      Scale = scale,
      ModelColor1 = Color3.FromRGB(colRGB[1], colRGB[2], colRGB[3]),
      ModelAlpha = alpha,
      ModelVisible = true,
      CastShadow = false,
    })
  end)
  if not u then return nil end
  disable_collision(u)
  safe_call(function() u.Parent = parent end)
  -- 挂载子 SkinUnit 开启半透明混合与自发光（若客户端支持）
  local skin = safe_call(function()
    local mp = MaterialParam.New()
    mp.MaterialTransparentMode = 2
    mp.MaterialCullMode = 0
    mp.MaterialAlpha = alpha
    if emissive then
      mp.MaterialEmissiveIntensity1 = emissive
      mp.MaterialEmissiveColor = Color3.FromRGB(colRGB[1], colRGB[2], colRGB[3])
    end
    return world:CreateUnit("SkinUnit", {
      Name = "skin_" .. name,
      SkinId = skinId,
      ModelColor1 = Color3.FromRGB(colRGB[1], colRGB[2], colRGB[3]),
      MaterialParam = mp,
      Parent = u,
    })
  end)
  if skin then safe_call(function() skin.Parent = u end) end
  return u
end

local function compute_beacon_y(item, baseY)
  if item == "chest" then
    local topY = state.crownTopY + 5.89
    if state.chestMode == "beam_b" then
      topY = state.crownTopY + 11.0
    elseif state.chestMode == "beam_c" then
      topY = math.max(26.0, state.crownTopY + 14.9)
    end
    local h = math.max(2.0, topY - (baseY + 0.15))
    -- 54531 柔和羽化光柱局部枢轴在底端 Y=0，直接落于宝箱 baseY + 0.15
    return baseY + 0.15, h
  end
  return baseY + RING_Y_OFFSET, 0
end

local function create_beacon_for(model)
  if not model or not model.position then return nil end
  local pos = model.position
  if model.item == "chest" then
    if state.chestMode == "none" then return nil end
    local anchorY, h = compute_beacon_y("chest", pos.y)
    local wScale, alpha, col = 0.56, 0.58, { 255, 224, 132 }
    if state.chestMode == "beam_b" then
      wScale, alpha, col = 0.72, 0.55, { 255, 214, 96 }
    elseif state.chestMode == "beam_c" then
      wScale, alpha, col = 1.05, 0.85, { 255, 236, 152 }
    end
    local name = CHEST_PREFIX .. tostring(model.id)
    local BEAM_NATIVE_H = 10.38
    local unit = safe_call(function()
      return world:CreateUnit("RenderUnit", {
        Name = name,
        RenderMeshId = "official://mesh/54531",
        Position = Vector3.New(pos.x, anchorY, pos.z),
        Scale = Vector3.New(wScale, h / BEAM_NATIVE_H, wScale),
        ModelColor1 = Color3.FromRGB(col[1], col[2], col[3]),
        ModelAlpha = alpha,
        ModelVisible = true,
        CastShadow = false,
      })
    end)
    if unit then
      disable_collision(unit)
      safe_call(function() unit.Parent = world end)
      model.beaconUnit = unit
      model.beaconName = name
      model.beaconMode = state.chestMode
      state.createdBeacons = state.createdBeacons + 1
    end
    return unit
  elseif model.item == "bottle" then
    if state.bottleMode == "none" then return nil end
    local y = compute_beacon_y("bottle", pos.y)
    local name = BOTTLE_PREFIX .. tostring(model.id)
    local unit
    if state.bottleMode == "fx_3556" or state.bottleMode == "fx_2246" then
      local uri = (state.bottleMode == "fx_3556") and "official://effect/3556" or "official://effect/2246"
      local sc = (state.bottleMode == "fx_3556") and 0.55 or 0.45
      unit = safe_call(function()
        return world:CreateUnit("EffectUnit", {
          Name = name,
          EffectId = uri,
          Position = Vector3.New(pos.x, y, pos.z),
          Scale = Vector3.New(sc, sc, sc),
          Duration = 0,
          ForceLoop = true,
        })
      end)
      if unit then
        safe_call(function() unit.Parent = world end)
        safe_call(function() unit.Scale = Vector3.New(sc, sc, sc) end)
      end
    elseif state.bottleMode == "ring_c" then
      local sc = 3.5 / TORUS_NATIVE_D
      unit = make_translucent_render(
        world, name, "official://mesh/59269", "official://skin/59269_0",
        Vector3.New(pos.x, y, pos.z),
        Vector3.New(sc, 0.12, sc),
        { 255, 236, 152 }, 0.78, 2.2
      )
    else
      -- 默认 ring_b：直径 1.8m 柔和单环水波，贴水 Y=0.20
      local sc = 1.8 / TORUS_NATIVE_D
      unit = make_translucent_render(
        world, name, "official://mesh/59269", "official://skin/59269_0",
        Vector3.New(pos.x, y, pos.z),
        Vector3.New(sc, 0.08, sc),
        { 212, 246, 236 }, 0.46, 1.2
      )
    end
    if unit then
      model.beaconUnit = unit
      model.beaconName = name
      model.beaconMode = state.bottleMode
      state.createdBeacons = state.createdBeacons + 1
    end
    return unit
  end
  return nil
end

local function destroy_beacon_for(model)
  if model and model.beaconUnit then
    destroy_unit(model.beaconUnit)
    model.beaconUnit = nil
    model.beaconName = nil
    model.beaconMode = nil
    state.destroyedBeacons = state.destroyedBeacons + 1
  end
end

local function sync_beacon_pos(model)
  if not model or not model.beaconUnit or not model.position then return end
  local pos = model.position
  local y = compute_beacon_y(model.item, pos.y)
  safe_call(function()
    model.beaconUnit.Position = Vector3.New(pos.x, y, pos.z)
  end)
end

-- 保存原始 metatable 方法，在 presenter 实例上安装可逆包装
local protoMt = getmetatable(presenter).__index
local origCreate = protoMt._create_model
local origDestroy = protoMt._destroy_model
local origSync = protoMt._sync_models
local origGetModels = protoMt.get_models

presenter._create_model = function(self, object)
  local model = origCreate(self, object)
  if not model then return nil end
  if not state.active then return model end
  if self.stopped then
    destroy_unit(model.unit)
    return nil
  end
  create_beacon_for(model)
  return model
end

presenter._destroy_model = function(self, key)
  local model = self.models[key]
  if model then destroy_beacon_for(model) end
  return origDestroy(self, key)
end

presenter._sync_models = function(self, objects)
  origSync(self, objects)
  if not state.active then return end
  for _, model in pairs(self.models) do
    sync_beacon_pos(model)
  end
end

presenter.get_models = function(self)
  local list = origGetModels(self)
  if not state.active then return list end
  for _, item in ipairs(list) do
    local m = self.models[tostring(item.id)]
    item.beaconUnitName = m and m.beaconName or nil
    item.beaconAlive = (m ~= nil and m.beaconUnit ~= nil and m.beaconUnit.Parent ~= nil)
    item.beaconMode = m and m.beaconMode or nil
  end
  return list
end

-- 对安装前已存在的 models 立即补挂伴生光柱/水圈
for _, model in pairs(presenter.models) do
  create_beacon_for(model)
end

-- ==================== 性能采样器 ====================
local function new_perf(label)
  return {
    label = label or "default",
    started = safe_call(function() return world:GetServerTime() end) or 0,
    samples = 0, sumDt = 0, maxDt = 0, over50 = 0,
    counts = {}, sums = {},
    profSamples = 0, primSum = 0, primMax = 0, dpSum = 0, dpMax = 0,
    fxDpSum = 0, fxDpMax = 0, renderSum = 0, renderMin = nil,
    startHeapMiB = (safe_call(collectgarbage, "count") or 0) / 1024,
  }
end

local function sample_profile(p)
  if not p then return end
  local data = safe_call(function() return profileService:GetSceneProfileData() end)
  if type(data) ~= "table" then return end
  p.profSamples = p.profSamples + 1
  local prim = tonumber(data.prim_num) or 0
  local dp = tonumber(data.dp_num) or 0
  local fxdp = tonumber(data.fx_dp_num) or 0
  local rr = tonumber(data.render_rate) or 0
  p.primSum = p.primSum + prim
  if prim > p.primMax then p.primMax = prim end
  p.dpSum = p.dpSum + dp
  if dp > p.dpMax then p.dpMax = dp end
  p.fxDpSum = p.fxDpSum + fxdp
  if fxdp > p.fxDpMax then p.fxDpMax = fxdp end
  if rr > 0 then
    p.renderSum = p.renderSum + rr
    p.renderMin = math.min(p.renderMin or rr, rr)
  end
end

local function calc_low1_fps(p)
  if not p or p.samples == 0 then return 0 end
  local want = math.max(1, math.floor(p.samples * 0.01))
  local rem, totalDt = want, 0
  for i = HISTOGRAM_SLOTS, 1, -1 do
    local c = p.counts[i] or 0
    if c > 0 then
      if rem >= c then
        totalDt = totalDt + p.sums[i]
        rem = rem - c
      else
        totalDt = totalDt + p.sums[i] * (rem / c)
        rem = 0
      end
      if rem == 0 then break end
    end
  end
  return totalDt > 0 and (want / totalDt) or 0
end

state.heartbeatConn = run.Heartbeat:Connect(function(dt)
  if state.overrideCFrame then
    local camSvc = safe_call(function() return game:GetService("CameraService") end)
    local cam = (camSvc and (camSvc.LiveCamera or camSvc.MainCamera)) or world.CurrentCamera
    if cam then
      safe_call(function()
        if Enums and Enums.CameraMode and Enums.CameraMode.NONE ~= nil then
          cam.Mode = Enums.CameraMode.NONE
        end
        cam.TrackingUnit = nil
        cam.CFrame = state.overrideCFrame
      end)
    end
  end
  local p = state.perf
  if not p or not (dt > 0 and dt < math.huge) then return end
  p.samples = p.samples + 1
  p.sumDt = p.sumDt + dt
  if dt > p.maxDt then p.maxDt = dt end
  if dt > 0.05 then p.over50 = p.over50 + 1 end
  local slot = math.min(HISTOGRAM_SLOTS, math.floor(dt * 1000) + 1)
  p.counts[slot] = (p.counts[slot] or 0) + 1
  p.sums[slot] = (p.sums[slot] or 0) + dt
  if p.sumDt >= state.nextProfileAt then
    state.nextProfileAt = p.sumDt + 1.0
    sample_profile(p)
  end
end)

local probe = {}

function probe.set_modes(chestMode, bottleMode, crownTopY)
  if chestMode then state.chestMode = chestMode end
  if bottleMode then state.bottleMode = bottleMode end
  if tonumber(crownTopY) then state.crownTopY = tonumber(crownTopY) end
  for _, model in pairs(presenter.models) do
    destroy_beacon_for(model)
    create_beacon_for(model)
  end
  return probe.inspect()
end

function probe.inspect()
  local chests, bottles, activeBeacons = 0, 0, 0
  local chestIds = {}
  for _, m in pairs(presenter.models) do
    if m.item == "chest" then
      chests = chests + 1
      chestIds[#chestIds + 1] = tostring(m.id)
    elseif m.item == "bottle" then
      bottles = bottles + 1
    end
    if m.beaconUnit and m.beaconUnit.Parent ~= nil then
      activeBeacons = activeBeacons + 1
    end
  end
  table.sort(chestIds)

  local worldChestBeacons, worldBottleBeacons = 0, 0
  for _, u in ipairs(world:GetChildren()) do
    local n = u.Name or ""
    if n:sub(1, #CHEST_PREFIX) == CHEST_PREFIX then
      worldChestBeacons = worldChestBeacons + 1
    elseif n:sub(1, #BOTTLE_PREFIX) == BOTTLE_PREFIX then
      worldBottleBeacons = worldBottleBeacons + 1
    end
  end
  local worldBeacons = worldChestBeacons + worldBottleBeacons
  local orphan = worldBeacons - activeBeacons
  local line = string.format(
    "P117_CLIENT|chests=%d|bottles=%d|activeBeacons=%d|worldChestFx=%d|worldBottleFx=%d|orphan=%d|created=%d|destroyed=%d|chestMode=%s|bottleMode=%s|chestIds=%s",
    chests, bottles, activeBeacons, worldChestBeacons, worldBottleBeacons, orphan,
    state.createdBeacons, state.destroyedBeacons, state.chestMode, state.bottleMode,
    table.concat(chestIds, ",")
  )
  print(line)
  return line
end

function probe.spawn_splash_compare(x, y, z)
  local fx = safe_call(function()
    return world:CreateUnit("EffectUnit", {
      Name = "p117_cmp_water_splash",
      EffectId = "official://effect/2638",
      Position = Vector3.New(x, y or 0, z),
      Scale = Vector3.New(0.6, 0.6, 0.6),
      Duration = 0,
      ForceLoop = true,
    })
  end)
  if fx then
    safe_call(function() fx.Parent = world end)
    state.tempFx[#state.tempFx + 1] = fx
  end
  local line = "P117_SPLASH|created=" .. tostring(fx ~= nil) .. "|x=" .. tostring(x) .. "|z=" .. tostring(z)
  print(line)
  return line
end

function probe.clear_temp_fx()
  for i = #state.tempFx, 1, -1 do
    destroy_unit(state.tempFx[i])
    state.tempFx[i] = nil
  end
  print("P117_TEMP_CLEARED|count=0")
  return "cleared"
end

function probe.start_perf(label)
  state.perf = new_perf(label)
  state.nextProfileAt = 1.0
  sample_profile(state.perf)
  local line = "P117_PERF_START|label=" .. tostring(label)
  print(line)
  return line
end

function probe.read_perf()
  local p = state.perf
  if not p then return "P117_PERF|none" end
  sample_profile(p)
  local avgFps = p.sumDt > 0 and (p.samples / p.sumDt) or 0
  local low1 = calc_low1_fps(p)
  local primAvg = p.profSamples > 0 and (p.primSum / p.profSamples) or 0
  local dpAvg = p.profSamples > 0 and (p.dpSum / p.profSamples) or 0
  local fxDpAvg = p.profSamples > 0 and (p.fxDpSum / p.profSamples) or 0
  local renderAvg = p.profSamples > 0 and (p.renderSum / p.profSamples) or 0
  local heapMiB = (safe_call(collectgarbage, "count") or 0) / 1024
  local line = string.format(
    "P117_PERF|label=%s|dur=%.2f|samples=%d|avg_fps=%.2f|low1_fps=%.2f|max_ms=%.2f|over50=%d|prim_avg=%.0f|prim_max=%.0f|dp_avg=%.1f|dp_max=%.0f|fxdp_avg=%.1f|render_avg=%.2f|heap_mib=%.2f",
    p.label, p.sumDt, p.samples, avgFps, low1, p.maxDt * 1000, p.over50,
    primAvg, p.primMax, dpAvg, p.dpMax, fxDpAvg, renderAvg, heapMiB
  )
  print(line)
  return line
end

function probe.stop_perf()
  local line = probe.read_perf()
  state.perf = nil
  return line
end

function probe.set_camera_look(ex, ey, ez, tx, ty, tz)
  local camSvc = safe_call(function() return game:GetService("CameraService") end)
  local cam = (camSvc and (camSvc.LiveCamera or camSvc.MainCamera)) or world.CurrentCamera
  local cf = CFrame.LookAt(Vector3.New(ex, ey, ez), Vector3.New(tx, ty, tz))
  state.overrideCFrame = cf
  -- 同时把本地角色移到相机后下方海床下，既带动流式区块加载又不入镜抢画面
  safe_call(function()
    local pl = game:GetService("Players").LocalPlayer
    if pl and pl.Character and pl.Character.PivotTo then
      pl.Character:PivotTo(CFrame.New(ex, -8, ez))
    end
  end)
  if cam then
    if not state.savedCam then
      state.savedCam = {
        mode = safe_call(function() return cam.Mode end),
        tracking = safe_call(function() return cam.TrackingUnit end),
      }
    end
    safe_call(function()
      if Enums and Enums.CameraMode and Enums.CameraMode.NONE ~= nil then
        cam.Mode = Enums.CameraMode.NONE
      end
      cam.TrackingUnit = nil
      cam.CFrame = cf
    end)
  end
  local line = string.format("P117_CAM|ok=%s|mode=%s|eye=%.1f,%.1f,%.1f|target=%.1f,%.1f,%.1f",
    tostring(cam ~= nil), tostring(cam and cam.Mode), ex, ey, ez, tx, ty, tz)
  print(line)
  return line
end

function probe.push_objects(objects)
  -- 直接经正式 reward_presenter:on_area_changed 驱动完整模型与 beaconUnit 生命周期
  presenter.pausedForCharacter = false
  if presenter.view then presenter.view.dead = false end
  presenter:on_area_changed(main.runtime, objects or {})
  return probe.inspect()
end

function probe.push_ne_chest(batch)
  local id = "p117:chest:ne:" .. tostring(batch or 1)
  return probe.push_objects({
    [id] = {
      kind = "pickup",
      id = id,
      item = "chest",
      batch = batch or 1,
      position = { x = 150, y = 1.2, z = 150 },
    },
  })
end

function probe.push_single_bottle(x, z, batch)
  local id = "p117:bottle:" .. tostring(batch or 1)
  return probe.push_objects({
    [id] = {
      kind = "pickup",
      id = id,
      item = "bottle",
      batch = batch or 1,
      position = { x = x, y = 0, z = z },
    },
  })
end

function probe.push_stress50(cx, cz)
  local objs = {}
  local placed = 0
  local rows, cols = 5, 10
  for r = 1, rows do
    local dist = 18 + (r - 1) * 16 -- 18, 34, 50, 66, 82 m（全部严格 < 100m AOI 且在前方视锥内）
    for c = 1, cols do
      placed = placed + 1
      local frac = (c - 1) / (cols - 1) - 0.5
      local rad = math.rad(frac * 84)
      local id = "p117:stress50:" .. tostring(placed)
      objs[id] = {
        kind = "pickup",
        id = id,
        item = "bottle",
        batch = placed,
        position = {
          x = cx + math.sin(rad) * dist,
          y = 0,
          z = cz + math.cos(rad) * dist,
        },
      }
    end
  end
  return probe.push_objects(objs)
end

function probe.uninstall()
  state.active = false
  state.overrideCFrame = nil
  if state.heartbeatConn then
    safe_call(function() state.heartbeatConn:Disconnect() end)
    state.heartbeatConn = nil
  end
  state.perf = nil
  probe.clear_temp_fx()
  presenter:on_area_changed(main.runtime, {})
  for _, model in pairs(presenter.models) do
    destroy_beacon_for(model)
  end
  -- 恢复相机与原方法（不依赖 SE 1.0.43 裁剪的 rawset）
  if state.savedCam then
    local camSvc = safe_call(function() return game:GetService("CameraService") end)
    local cam = (camSvc and (camSvc.LiveCamera or camSvc.MainCamera)) or world.CurrentCamera
    if cam then
      if state.savedCam.tracking ~= nil then safe_call(function() cam.TrackingUnit = state.savedCam.tracking end) end
      if state.savedCam.mode ~= nil then safe_call(function() cam.Mode = state.savedCam.mode end) end
    end
    state.savedCam = nil
  end
  presenter._create_model = origCreate
  presenter._destroy_model = origDestroy
  presenter._sync_models = origSync
  presenter.get_models = origGetModels
  main.proto117Client = nil
  local status = probe.inspect()
  print("P117_CLIENT_UNINSTALLED|" .. status)
  return status
end

main.proto117Client = probe
return probe.inspect()

