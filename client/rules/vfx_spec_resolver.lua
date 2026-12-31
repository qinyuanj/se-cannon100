local migrated_manifest = require("common.assets.migrated_manifest")
local official_catalog = require("common.assets.official_catalog")
local ship_stats = require("common.domain.ship_stats")
local scene_config = require("common.domain.scene_config")

local vfx_spec_resolver = {}

vfx_spec_resolver.LIMITS = {
  muzzle_cannon = 12,
  hit_explosion = 18,
  shield_ripple = 6,
  surface_hit = 11,
  ship_sink = 5,
  shield_aura = 12,
  torpedo_trail = 14,
  ship_wake = 10,
  status_loop = 8,
  rain = 1,
}

vfx_spec_resolver.IDLE_LIMITS = {
  muzzle_cannon = 15,
  hit_explosion = 15,
  shield_ripple = 15,
  surface_hit = 15,
  ship_sink = 20,
  shield_aura = 30,
  torpedo_trail = 20,
  ship_wake = 25,
  status_loop = 25,
  rain = 20,
}

vfx_spec_resolver.MAX_ACTIVE = 96
vfx_spec_resolver.REF_SPAN = 7.42
vfx_spec_resolver.MERGE_WINDOW_SECONDS = 0.15

local function copy_table(source)
  local result = {}
  for key, value in pairs(source or {}) do
    result[key] = type(value) == "table" and copy_table(value) or value
  end
  return result
end

vfx_spec_resolver.EXPLOSION = {
  uri = "official://effect/1405",
  candidates = { "official://effect/1405", "official://effect/2270" },
  base = 0.58,
  gain = 0.14,
  min = 0.60,
  max = 0.95,
  multiplier = 1.0,
  grapeScale = 0.28,
  crowdedPlayRate = 1.25,
  crowdThreshold = 0.75,
  terrainScale = 0.22,
  gateScale = 0.95,
  calibration = { base = 0.58, gain = 0.14, min = 0.60, max = 0.95, multiplier = 1.0 },
}

local function explosion_config(patch)
  patch = patch or {}
  local config = copy_table(vfx_spec_resolver.EXPLOSION)
  local uri = patch.uri or patch.effectUri
  if uri ~= nil then config.uri = uri end
  local calibration = type(patch.calibration) == "table" and patch.calibration or {}
  local function take(field, ...)
    for _, key in ipairs({ ... }) do
      if patch[key] ~= nil then
        config[field] = patch[key]
        return
      end
      if calibration[key] ~= nil then
        config[field] = calibration[key]
        return
      end
    end
  end
  take("base", "base", "baseScale", "baseline", "baseCoefficient")
  take("gain", "gain", "radiusGain", "gainCoefficient")
  take("min", "min", "minScale")
  take("max", "max", "maxScale", "cap", "capScale")
  take("multiplier", "multiplier", "calibrationScale", "scaleMultiplier")
  take("grapeScale", "grapeScale", "grape")
  take("crowdedPlayRate", "crowdedPlayRate", "playRateCrowded")
  take("crowdThreshold", "crowdThreshold")
  take("terrainScale", "terrainScale")
  take("gateScale", "gateScale")
  local allowed = false
  for _, candidate in ipairs(config.candidates) do
    if candidate == config.uri then
      allowed = true
      break
    end
  end
  if not allowed then
    error("unsupported explosion effect: " .. tostring(config.uri))
  end
  config.calibration = {
    base = config.base, gain = config.gain, min = config.min, max = config.max,
    multiplier = config.multiplier,
  }
  return config
end

vfx_spec_resolver.explosion_config = explosion_config

function vfx_spec_resolver.configure_explosion(patch)
  local config = explosion_config(patch)
  for key, value in pairs(config) do
    vfx_spec_resolver.EXPLOSION[key] = value
  end
  return vfx_spec_resolver.EXPLOSION
end

local SURFACE_ROUTE = {
  ship = "hit_explosion",
  chest = "hit_explosion",
  terrain = "hit_explosion",
  shield = "shield_ripple",
  gate = "shield_ripple",
  water = "surface_hit",
}

local PRIORITY_RANK = { P0 = 4, P1 = 3, P2 = 2, P3 = 1 }
local DECAY = { P0 = 1.0, P1 = 1.0, P2 = 0.80, P3 = 0.65 }
local URI_KEYS = {
  muzzle_cannon = "vfx_muzzle_flash",
  hit_explosion = "vfx_hit_explosion",
  shield_ripple = "vfx_shield_ripple",
  surface_hit = "vfx_water_splash",
  ship_sink = "vfx_water_splash",
  shield_aura = "vfx_shield",
  torpedo_trail = "vfx_torpedo_trail",
  ship_wake = "vfx_ship_wake",
  status_loop = "vfx_burn_dot",
  rain = "vfx_rain",
}

local STATUS_URI_KEYS = {
  ignite = "vfx_burn_dot",
  repair = "vfx_damage_control_heal",
  chain = "vfx_chain_slow",
}

local function status_kind_of(event)
  local kind = event and (event.statusKind or event.status)
  if kind == "ignite" or kind == "repair" or kind == "chain" then
    return kind
  end
  return "ignite"
end

local function clamp(value, low, high)
  return math.max(low, math.min(high, value))
end

local function copy_vec3(x, y, z)
  return { x = x or 0, y = y or 0, z = z or 0 }
end

local function uri_for(group, statusKind)
  local key = group == "status_loop" and STATUS_URI_KEYS[statusKind or "ignite"] or URI_KEYS[group]
  local entry = key and official_catalog.get_entry(key)
  return entry and entry.assetUri or nil
end

local function distance_between(a, b)
  if not a or not b then return 0 end
  local dx, dy, dz = (a.x or 0) - (b.x or 0), (a.y or 0) - (b.y or 0), (a.z or 0) - (b.z or 0)
  return math.sqrt(dx * dx + dy * dy + dz * dz)
end

local function owner_of(event, ctx)
  return event.voyageId or event.ownerKey or event.ownerId or ctx.voyageId or "world"
end

local function position_of(event)
  return event.position or event.worldPosition or event.sinkPosition or event.origin
end

local function is_self(event, ctx, ownerKey)
  if event.isSelf == true then return true end
  if ctx.selfVoyageId == nil then return false end
  return tostring(ownerKey) == tostring(ctx.selfVoyageId)
end

local function classify_priority(group, distance, selfOwned, event)
  if selfOwned then return "P0" end
  if group == "torpedo_trail" then
    return distance <= 55 and "P2" or nil
  end
  if group == "ship_wake" then
    if event and type(event.speed) == "number" and event.speed <= 0.9 then return nil end
    return distance <= 50 and "P2" or nil
  end
  if group == "status_loop" then
    return distance <= 40 and "P1" or nil
  end
  if group == "surface_hit" then
    if distance <= 35 then return "P1" end
    if distance <= 60 then return "P3" end
    return nil
  end
  if group == "shield_aura" or group == "shield_ripple" then
    if distance <= 35 then return "P1" end
    if distance <= 75 then return "P2" end
    return nil
  end
  if group == "ship_sink" then
    if distance <= 35 then return "P1" end
    if distance <= 75 then return "P2" end
    if distance <= 100 then return "P3" end
    return nil
  end
  if group == "muzzle_cannon" and distance > 80 then return nil end
  if distance <= 35 then return "P1" end
  if distance <= 75 then return "P2" end
  if distance <= 100 then return "P3" end
  return nil
end

local function bounds_for(event, ctx)
  local appearance = event.appearance or ctx.appearance or {}
  local factor = event.scaleMultiplier or appearance.scaleMultiplier or ctx.scaleMultiplier or 1
  local key = event.hullKey or appearance.key or ctx.hullKey or "ship_lv1"
  local tier = event.hullTier or ctx.hullTier or 1
  local hull = ship_stats.hull(tier, 0)
  return migrated_manifest.resolve_vfx_bounds(key, {
    scaleMultiplier = factor,
    hullSize = hull and hull.size or nil,
  }), factor
end

local function uniform_spec(spec, scale)
  spec.scale = copy_vec3(scale, scale, scale)
  return spec
end

local function apply_geometry(spec, event, ctx, bounds, factor, anchor, explosion)
  explosion = explosion or vfx_spec_resolver.EXPLOSION
  local dy = event.pivotYOffset or ctx.pivotYOffset or ctx.dy or 0
  local world = position_of(event) or copy_vec3(0, 0, 0)
  local wlCenter, wlSize = bounds.waterlineCenter, bounds.waterlineSize
  local span = math.max(wlSize.x, wlSize.z)
  local group = spec.group
  spec.anchorMode = anchor or "world"
  spec.worldPosition = copy_vec3(world.x, world.y, world.z)
  spec.localOffset = copy_vec3(0, 0, 0)
  spec.localEulerDeg = copy_vec3(0, 0, 0)
  if group == "shield_aura" then
    spec.anchorMode = "hull_local"
    spec.localOffset = copy_vec3(wlCenter.x, 0.50 * factor + dy, wlCenter.z)
    local sx = wlSize.x / 3.2
    local sy = span / 3.4
    local sz = wlSize.z / 3.2
    local ratio = math.max(sx, sz) / math.max(0.0001, math.min(sx, sz))
    if ratio > 1.45 then
      local scale = 1.45
      if sx > sz then sx = sz * scale else sz = sx * scale end
    end
    spec.scale = copy_vec3(sx, sy, sz)
  elseif group == "muzzle_cannon" then
    spec.anchorMode = "hull_local"
    local muzzle = event.muzzleOffset or { x = 1.10, y = 0.32, z = 0 }
    local side = event.side == "left" and -1 or 1
    spec.localOffset = copy_vec3(side * math.abs(muzzle.x) * factor, muzzle.y * factor + dy, muzzle.z * factor)
    uniform_spec(spec, clamp(1.15 * (factor / 1.5), 0.95, 1.45) * spec.distanceFactor)
  elseif group == "ship_wake" then
    spec.anchorMode = "hull_local"
    spec.localOffset = copy_vec3(wlCenter.x, 0.05 + dy, (bounds.sternZ - 0.25) * factor)
    uniform_spec(spec, clamp(1.10 * (wlSize.x / 3.69), 0.90, 1.75))
  elseif group == "torpedo_trail" then
    spec.anchorMode = "projectile_local"
    spec.localOffset = copy_vec3(0, 0, -0.55)
    uniform_spec(spec, 0.90)
  elseif group == "rain" then
    spec.anchorMode = "hull_local"
    spec.localOffset = copy_vec3(0, 6.0 + dy, 0)
    uniform_spec(spec, 2.0)
  elseif group == "shield_ripple" then
    if spec.surface == "gate" then
      uniform_spec(spec, explosion.gateScale * spec.distanceFactor)
    else
      uniform_spec(spec,
        clamp(1.95 * (span / vfx_spec_resolver.REF_SPAN), 1.50, 3.10))
    end
  elseif group == "hit_explosion" then
    if type(event.scaleOverride) == "number" then
      uniform_spec(spec, event.scaleOverride * spec.distanceFactor)
      return spec
    end
    local radius = event.radius or 2.2
    local amount
    if spec.surface == "terrain" then
      amount = explosion.terrainScale
    elseif spec.ammo == "grape" then
      amount = explosion.grapeScale
    else
      local curve = clamp(
        explosion.base + explosion.gain * math.sqrt(math.max(0, radius)),
        explosion.min, explosion.max
      )
      amount = clamp(curve * (explosion.multiplier or 1), explosion.min, explosion.max)
    end
    uniform_spec(spec, amount * spec.distanceFactor)
  elseif group == "surface_hit" then
    if type(event.scaleOverride) == "number" then
      uniform_spec(spec, event.scaleOverride * spec.distanceFactor)
      return spec
    end
    local radius = event.radius or (event.launch and 0.45 or 1.0)
    local amount = event.launch and (0.45 * spec.distanceFactor)
      or clamp(0.48 + 0.08 * math.sqrt(math.max(0, radius)), 0.50, 0.72) * spec.distanceFactor
    uniform_spec(spec, amount)
  elseif group == "ship_sink" then
    local amount = clamp(1.80 * (span / vfx_spec_resolver.REF_SPAN), 1.40, 2.50) * spec.distanceFactor
    if spec.distance > 50 then amount = amount * 0.70 end
    uniform_spec(spec, amount)
  elseif group == "status_loop" then
    local kind = status_kind_of(event)
    local stacks = event.stacks
    if type(stacks) ~= "number" then
      stacks = kind == "ignite" and event.igniteStacks or (kind == "chain" and event.chainStacks or nil)
    end
    if type(stacks) ~= "number" or stacks < 1 then stacks = 1 end
    if kind == "ignite" then
      spec.localOffset = copy_vec3(wlCenter.x, 1.05 * factor + dy, wlCenter.z)
      uniform_spec(spec, clamp((1.05 + 0.06 * stacks) * (factor / 1.5), 0.95, 1.70))
    elseif kind == "repair" then
      spec.localOffset = copy_vec3(wlCenter.x, 0.65 * factor + dy, wlCenter.z)
      uniform_spec(spec, clamp(1.85 * (span / vfx_spec_resolver.REF_SPAN), 1.45, 2.70))
    else
      spec.localOffset = copy_vec3(wlCenter.x, 0.75 * factor + dy, wlCenter.z)
      uniform_spec(spec, clamp(1.60 * (span / vfx_spec_resolver.REF_SPAN), 1.25, 2.35))
    end
  else
    local amount = event.scale or 1
    uniform_spec(spec, amount * spec.distanceFactor)
  end
  return spec
end

local function point_segment_distance_squared(px, pz, ax, az, bx, bz)
  local dx, dz = bx - ax, bz - az
  local lengthSquared = dx * dx + dz * dz
  local ratio = 0
  if lengthSquared > 0 then
    ratio = clamp(((px - ax) * dx + (pz - az) * dz) / lengthSquared, 0, 1)
  end
  local qx, qz = ax + dx * ratio, az + dz * ratio
  local ox, oz = px - qx, pz - qz
  return ox * ox + oz * oz
end

local function gate_identity(event)
  if event.gateKey ~= nil then return tostring(event.gateKey) end
  local pos = position_of(event) or copy_vec3(0, 0, 0)
  local scene = scene_config.get_scene()
  local bestName, bestDistance
  for _, gate in ipairs(scene.harbor and scene.harbor.gates or {}) do
    local distance = point_segment_distance_squared(
      pos.x or 0, pos.z or 0, gate.a.x, gate.a.z, gate.b.x, gate.b.z
    )
    if not bestDistance or distance < bestDistance then
      bestName, bestDistance = gate.name, distance
    end
  end
  if bestName and bestDistance and bestDistance <= 16.0 then
    return bestName
  end
  return string.format("%d:%d", math.floor((pos.x or 0) / 4), math.floor((pos.z or 0) / 4))
end

local function explosion_options(options)
  local patch = options and options.explosion
  local hasTopLevel = options and (
    options.explosionUri ~= nil or options.explosion_uri ~= nil or options.impactEffectUri ~= nil
    or options.calibration ~= nil or options.explosionScale ~= nil
  )
  if not hasTopLevel then
    return explosion_config(patch)
  end
  local combined = {}
  for key, value in pairs(patch or {}) do combined[key] = value end
  combined.uri = combined.uri or options.explosionUri or options.explosion_uri or options.impactEffectUri
  if options.calibration ~= nil then combined.calibration = options.calibration end
  if options.explosionScale ~= nil then combined.multiplier = options.explosionScale end
  return explosion_config(combined)
end

function vfx_spec_resolver.new(settings)
  local instance = {
    explosion = explosion_options(settings),
    entries = {},
    groupCounts = {},
    deathIds = {},
    mergeAt = {},
    surfaceWindows = {},
    stats = {
      coldCreates = 0,
      emergencyColdCreates = 0,
      rejected = 0,
      merged = 0,
      preempted = 0,
      pendingDestroy = 0,
      peakActive = 0,
      p0HardDropped = 0,
    },
  }

  local function remove(id, now, preempted)
    local entry = instance.entries[id]
    if not entry then return false end
    instance.entries[id] = nil
    instance.groupCounts[entry.spec.group] = (instance.groupCounts[entry.spec.group] or 1) - 1
    if preempted then
      instance.stats.pendingDestroy = instance.stats.pendingDestroy + 1
    end
    local _ = now
    return true
  end

  local function active_count()
    local count = 0
    for _, groupCount in pairs(instance.groupCounts) do count = count + groupCount end
    return count
  end

  local function prune(now)
    if type(now) ~= "number" then return end
    local expired = {}
    for id, entry in pairs(instance.entries) do
      if entry.spec.isLooping then
        if entry.hostAttached == false and entry.expiresAt and now >= entry.expiresAt then
          expired[#expired + 1] = id
        end
      elseif entry.expiresAt and now >= entry.expiresAt then
        expired[#expired + 1] = id
      end
    end
    for _, id in ipairs(expired) do remove(id, now, false) end
  end

  local function choose_victim(spec, now)
    local victim, victimRank, victimTime, victimDistance
    for id, entry in pairs(instance.entries) do
      local old = entry.spec
      local rank = PRIORITY_RANK[old.priority] or 0
      local oldDistance = old.distance or 0
      local allowed = rank < spec.rank
      if not allowed and old.isLooping and spec.isLooping and (spec.priority == "P1" or spec.priority == "P2")
        and rank == spec.rank and spec.distance < (old.distance or math.huge) then
        allowed = true
      end
      if not allowed and spec.priority == "P1" and old.priority == "P1" and not old.isLooping then
        local age = now - (entry.startedAt or now)
        allowed = age >= (old.duration or 0) * 0.5 and spec.distance < (old.distance or math.huge)
      end
      local better = not victim or rank < victimRank
      if not better and rank == victimRank then
        if old.isLooping and spec.isLooping and oldDistance > (victimDistance or -1) then
          better = true
        elseif not old.isLooping and (entry.startedAt or 0) < (victimTime or math.huge) then
          better = true
        end
      end
      if allowed and better then
        victim, victimRank, victimTime, victimDistance = id, rank, entry.startedAt or 0, oldDistance
      end
    end
    return victim
  end

  local function check_merge(spec, event, ownerKey, ctx, now)
    local group = spec.group
    local mergeKey
    if group == "shield_ripple" then
      if spec.surface == "gate" then
        mergeKey = "shield_ripple|gate:" .. gate_identity(event)
      else
        mergeKey = "shield_ripple|" .. tostring(
          event.shieldedVoyageId or event.targetVoyageId or event.shipId or ownerKey
        )
      end
    elseif group == "hit_explosion" and spec.ammo == "grape"
      and (spec.surface == "ship" or spec.surface == nil) then
      mergeKey = group .. "|" .. tostring(
        event.targetVoyageId or event.shieldedVoyageId or event.shipId or ownerKey
      )
    elseif group == "surface_hit" then
      local pos = spec.worldPosition
      if event.isSelf == true or (ctx.selfVoyageId and tostring(ownerKey) == tostring(ctx.selfVoyageId)) then
        mergeKey = "surface:self"
        local window = instance.surfaceWindows[mergeKey]
        if not window or now - window.at >= vfx_spec_resolver.MERGE_WINDOW_SECONDS then
          instance.surfaceWindows[mergeKey] = { at = now, count = 1 }
        elseif window.count >= 3 then
          return true
        else
          window.count = window.count + 1
        end
        return false
      end
      local gx = math.floor((pos.x or 0) / 4)
      local gz = math.floor((pos.z or 0) / 4)
      mergeKey = string.format("surface:%d:%d", gx, gz)
    end
    if mergeKey then
      local last = instance.mergeAt[mergeKey]
      if last and now - last < vfx_spec_resolver.MERGE_WINDOW_SECONDS then
        return true
      end
      instance.mergeAt[mergeKey] = now
    end
    return false
  end

  local function existing_loop(group, key)
    for id, entry in pairs(instance.entries) do
      if entry.spec.group == group and entry.spec.ownerKey == key then
        return id
      end
    end
    return nil
  end

  function instance:resolve(event, ctx)
    if self ~= instance then error("resolver method receiver mismatch") end
    if type(event) ~= "table" then return nil, "invalid_event" end
    ctx = ctx or {}
    local now = event.now or ctx.now or 0
    prune(now)
    local surface = event.surface
    if surface == "boundary" then return nil, "silent_surface" end
    local group = event.group or event.type
    if surface ~= nil then
      group = SURFACE_ROUTE[surface]
      if not group then return nil, "invalid_surface" end
    elseif group == "impact" then
      return nil, "invalid_surface"
    end
    local limit = vfx_spec_resolver.LIMITS[group]
    if not limit then return nil, "unknown_group" end
    local attackerKey = tostring(owner_of(event, ctx))
    local shieldedId = surface == "shield" and (event.shieldedVoyageId or event.targetVoyageId) or nil
    local ownerKey = shieldedId ~= nil and tostring(shieldedId) or attackerKey
    local attackerSelf = is_self(event, ctx, attackerKey)
    local targetSelf = ctx.selfVoyageId ~= nil and shieldedId ~= nil
      and tostring(shieldedId) == tostring(ctx.selfVoyageId)
    local selfOwned = attackerSelf or targetSelf
    local pos = position_of(event) or copy_vec3(0, 0, 0)
    local anchor = event.anchorPosition or ctx.observerPosition or copy_vec3(0, 0, 0)
    local distance = event.distance or (not selfOwned and distance_between(pos, anchor) or 0)
    local statusKind = group == "status_loop" and status_kind_of(event) or nil
    local priority = event.priority
    if not priority then
      if attackerSelf and (surface == "water" or surface == "gate" or surface == "terrain") then
        priority = "P1"
      else
        priority = classify_priority(group, distance, selfOwned, event)
      end
    end
    if not priority then
      instance.stats.rejected = instance.stats.rejected + 1
      return nil, "out_of_range"
    end
    local spec = {
      group = group,
      surface = surface,
      isLooping = event.isLooping == true,
      priority = priority,
      rank = PRIORITY_RANK[priority],
      distance = distance,
      ownerKey = ownerKey,
      hostKey = event.hostKey or ownerKey,
      ammo = event.ammo,
      ammoId = event.ammoId,
      side = event.side,
      targetId = shieldedId or event.targetVoyageId or event.targetId,
      deathId = event.deathId,
      playRate = 1,
      mute = false,
      volume = event.volume or 100,
      enableColor = false,
      color = nil,
    }
    if statusKind then
      spec.statusKind = statusKind
      local stacks = event.stacks
      if type(stacks) ~= "number" then
        stacks = statusKind == "ignite" and event.igniteStacks
          or (statusKind == "chain" and event.chainStacks or nil)
      end
      spec.stacks = type(stacks) == "number" and stacks or 1
      spec.selfOwned = selfOwned == true
      if statusKind == "ignite" then
        spec.mute = true
        spec.volume = 0
      end
    end
    spec.effectUri = group == "hit_explosion" and instance.explosion.uri or uri_for(group, statusKind)
    if not spec.effectUri then return nil, "missing_asset" end
    spec.bucketKey = spec.effectUri .. "|" .. (spec.isLooping and "loop" or "once")
    spec.distanceFactor = DECAY[priority]
    local bounds, factor = bounds_for(event, ctx)
    local anchorMode = event.anchorMode or (group == "torpedo_trail" and "projectile_local"
      or (group == "rain" or group == "shield_aura" or group == "muzzle_cannon"
        or group == "ship_wake" or group == "status_loop") and "hull_local" or "world")
    apply_geometry(spec, event, ctx, bounds, factor, anchorMode, instance.explosion)

    if group == "hit_explosion" then
      local count = instance.groupCounts[group] or 0
      if count / limit > instance.explosion.crowdThreshold then
        spec.playRate = instance.explosion.crowdedPlayRate
      end
    end
    spec.duration = event.duration
    if not spec.duration then
      if group == "muzzle_cannon" then spec.duration = 0.35
      elseif group == "hit_explosion" then spec.duration = 0.75
      elseif group == "shield_ripple" then spec.duration = 0.50
      elseif group == "surface_hit" then spec.duration = spec.ammo == "grape" and 0.85 or 0.65
      elseif group == "ship_sink" then spec.duration = 1.35
      elseif group == "rain" then spec.duration = 2.0
      elseif spec.isLooping then spec.duration = nil
      else spec.duration = 0.5 end
    end

    instance.serial = (instance.serial or 0) + 1
    local id = event.id or (group .. "|" .. ownerKey .. "|"
      .. tostring(shieldedId or event.targetVoyageId or event.targetId or event.slot or "")
      .. "|" .. tostring(instance.serial))
    if event.deathId then
      if instance.deathIds[tostring(event.deathId)] then
        instance.stats.merged = instance.stats.merged + 1
        return nil, "merged"
      end
    end
    if spec.isLooping then
      if group == "status_loop" then
        local selfSlots = 0
        for _, entry in pairs(instance.entries) do
          if entry.spec.group == group then
            if entry.spec.selfOwned then selfSlots = selfSlots + 1 end
            if entry.spec.ownerKey == ownerKey and entry.spec.statusKind == statusKind then
              instance.stats.merged = instance.stats.merged + 1
              return nil, "merged"
            end
          end
        end
        if selfOwned and selfSlots >= 2 then
          instance.stats.rejected = instance.stats.rejected + 1
          return nil, "merged"
        end
      elseif existing_loop(group, ownerKey) then
        instance.stats.merged = instance.stats.merged + 1
        return nil, "merged"
      end
    end
    if check_merge(spec, event, ownerKey, ctx, now) then
      instance.stats.merged = instance.stats.merged + 1
      return nil, "merged"
    end
    if group == "hit_explosion" and spec.targetId ~= nil then
      local sameTarget = 0
      for _, entry in pairs(instance.entries) do
        if entry.spec.group == group and entry.spec.targetId == spec.targetId then
          sameTarget = sameTarget + 1
        end
      end
      if sameTarget >= 2 then
        instance.stats.rejected = instance.stats.rejected + 1
        return nil, "target_cap"
      end
    end

    local groupCount = instance.groupCounts[group] or 0
    local total = active_count()
    if groupCount >= limit or total >= vfx_spec_resolver.MAX_ACTIVE then
      if priority == "P0" then
        if total < vfx_spec_resolver.MAX_ACTIVE and groupCount < limit then
          instance.stats.emergencyColdCreates = instance.stats.emergencyColdCreates + 1
        else
          local victim = choose_victim(spec, now)
          if victim then
            remove(victim, now, true)
            instance.stats.preempted = instance.stats.preempted + 1
          elseif priority == "P0" then
            instance.stats.emergencyColdCreates = instance.stats.emergencyColdCreates + 1
            instance.stats.rejected = instance.stats.rejected + 1
            instance.stats.p0HardDropped = instance.stats.p0HardDropped + 1
            return nil, "p0_budget_full"
          else
            instance.stats.rejected = instance.stats.rejected + 1
            return nil, "budget_full"
          end
        end
      else
        local victim = choose_victim(spec, now)
        if not victim then
          instance.stats.rejected = instance.stats.rejected + 1
          return nil, "budget_full"
        end
        remove(victim, now, true)
        instance.stats.preempted = instance.stats.preempted + 1
      end
    end
    if event.deathId then instance.deathIds[tostring(event.deathId)] = true end
    instance.entries[id] = {
      spec = spec,
      startedAt = now,
      expiresAt = spec.duration and (now + spec.duration) or nil,
      hostAttached = false,
    }
    instance.groupCounts[group] = (instance.groupCounts[group] or 0) + 1
    total = active_count()
    if total > instance.stats.peakActive then instance.stats.peakActive = total end
    instance.stats.coldCreates = instance.stats.coldCreates + 1
    return spec, nil
  end

  function instance:mark_attached(id, hostKey)
    if self ~= instance then error("resolver method receiver mismatch") end
    local entry = id and instance.entries[id]
    if entry then
      entry.hostAttached = true
      if hostKey then entry.spec.hostKey = hostKey end
    end
  end

  function instance:refresh_owner(ownerKey, options)
    if self ~= instance then error("resolver method receiver mismatch") end
    local updated = {}
    for _, entry in pairs(instance.entries) do
      if entry.spec.ownerKey == tostring(ownerKey) then
        local spec = entry.spec
        local event = {
          group = spec.group,
          voyageId = ownerKey,
          isSelf = true,
          appearance = options and options.appearance,
          hullKey = options and options.hullKey,
          hullTier = options and options.hullTier,
          scaleMultiplier = options and options.scaleMultiplier,
          pivotYOffset = options and options.pivotYOffset,
          statusKind = spec.statusKind,
          stacks = spec.stacks,
        }
        local bounds, factor = bounds_for(event, options or {})
        apply_geometry(spec, event, options or {}, bounds, factor, spec.anchorMode, instance.explosion)
        updated[spec.group] = spec
      end
    end
    return updated
  end

  function instance:release_owner(ownerKey)
    if self ~= instance then error("resolver method receiver mismatch") end
    local owner = tostring(ownerKey)
    local ids = {}
    for id, entry in pairs(instance.entries) do
      if entry.spec.ownerKey == owner then ids[#ids + 1] = id end
    end
    table.sort(ids)
    for _, id in ipairs(ids) do
      instance.stats.pendingDestroy = instance.stats.pendingDestroy + 1
      remove(id, 0, false)
    end
    return #ids
  end

  function instance:release_owner_group(ownerKey, group)
    if self ~= instance then error("resolver method receiver mismatch") end
    local owner = tostring(ownerKey)
    local ids = {}
    for id, entry in pairs(instance.entries) do
      if entry.spec.ownerKey == owner and entry.spec.group == group then
        ids[#ids + 1] = id
      end
    end
    for _, id in ipairs(ids) do
      remove(id, 0, false)
    end
    return #ids
  end

  function instance:release_status(ownerKey, statusKind)
    if self ~= instance then error("resolver method receiver mismatch") end
    local owner = tostring(ownerKey)
    local ids = {}
    for id, entry in pairs(instance.entries) do
      if entry.spec.group == "status_loop" and entry.spec.ownerKey == owner
        and entry.spec.statusKind == statusKind then
        ids[#ids + 1] = id
      end
    end
    for _, id in ipairs(ids) do
      remove(id, 0, false)
    end
    return #ids
  end

  function instance:has_status(ownerKey, statusKind)
    if self ~= instance then error("resolver method receiver mismatch") end
    local owner = tostring(ownerKey)
    for _, entry in pairs(instance.entries) do
      if entry.spec.group == "status_loop" and entry.spec.ownerKey == owner
        and entry.spec.statusKind == statusKind then
        return true
      end
    end
    return false
  end

  function instance:expire(now)
    if self ~= instance then error("resolver method receiver mismatch") end
    prune(now)
  end

  function instance:reset()
    if self ~= instance then error("resolver method receiver mismatch") end
    instance.entries = {}
    instance.groupCounts = {}
    instance.deathIds = {}
    instance.mergeAt = {}
    instance.surfaceWindows = {}
  end

  function instance:count_active()
    if self ~= instance then error("resolver method receiver mismatch") end
    return active_count()
  end

  function instance:snapshot()
    if self ~= instance then error("resolver method receiver mismatch") end
    local out = {}
    for key, value in pairs(instance.stats) do out[key] = value end
    out.active = active_count()
    return out
  end

  return instance
end

return vfx_spec_resolver
