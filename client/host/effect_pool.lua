local effect_pool = {}
local worlds = setmetatable({}, { __mode = "k" })

effect_pool.MAX_IDLE_TOTAL = 99
effect_pool.MAX_ACTIVE_TOTAL = 96
effect_pool.MAX_IDLE_PER_BUCKET = 4
effect_pool.MAX_COLD_PER_FRAME = 4
effect_pool.MAX_EMERGENCY_PER_FRAME = 8
effect_pool.TTL_SECONDS = 15
local DEFAULT_IDLE_CAPS = {
  muzzle_cannon = 12, hit_explosion = 18, shield_ripple = 6, surface_hit = 11,
  ship_sink = 5, shield_aura = 12, torpedo_trail = 14, ship_wake = 10,
  status_loop = 8, rain = 1,
}

local function safe(fn, ...)
  if type(fn) ~= "function" then return nil end
  local ok, value = pcall(fn, ...)
  if ok then return value end
  return nil
end

local function vec3(v)
  return Vector3.New(v and v.x or 0, v and v.y or 0, v and v.z or 0)
end

local function quaternion(x, y, z)
  local api = rawget(_G, "Quaternion") or Quaternion
  if api and api.FromEulerAngles then return api.FromEulerAngles(x, y, z) end
  return { x = x, y = y, z = z }
end

local function color(value)
  if type(value) ~= "table" then return value end
  local api = rawget(_G, "Color") or Color
  if api and api.New then return api.New(value.r or 0, value.g or 0, value.b or 0, value.a or 1) end
  return value
end

local function bucket_key(uri, isLooping)
  return tostring(uri) .. "|" .. (isLooping and "loop" or "once")
end

function effect_pool.new(options)
  options = options or {}
  local instance = {
    world = assert(options.world, "world required"),
    create = assert(options.create, "create required"),
    idleLimits = options.idleLimits or {},
    entries = {},
    hostIndex = setmetatable({}, { __mode = "k" }),
    idle = {},
    idleCount = 0,
    now = 0,
    frameCold = 0,
    frameEmergency = 0,
    frameWarm = 0,
    inCombat = false,
    serial = 0,
    destroyed = false,
    stats = {
      created = 0,
      reused = 0,
      released = 0,
      destroyed = 0,
      coldCreates = 0,
      emergencyColdCreates = 0,
      rejected = 0,
      merged = 0,
      preempted = 0,
      pendingDestroy = 0,
      warmCreated = 0,
      active = 0,
      idle = 0,
      peakActive = 0,
      loopReused = 0,
      loopCreated = 0,
      p0HardDropped = 0,
    },
  }
  local stats = instance.stats

  local function unindex(node, host)
    if not host then return end
    local bucket = instance.hostIndex[host]
    if not bucket then return end
    for position = #bucket, 1, -1 do
      if bucket[position] == node then table.remove(bucket, position) end
    end
    if #bucket == 0 then instance.hostIndex[host] = nil end
  end

  local function index(node, host)
    if not host then return end
    local bucket = instance.hostIndex[host]
    if not bucket then
      bucket = {}
      instance.hostIndex[host] = bucket
    end
    bucket[#bucket + 1] = node
  end

  local function update_active_stats()
    local count = 0
    for _ in pairs(instance.entries) do count = count + 1 end
    stats.active = count
    stats.idle = instance.idleCount
    if count > stats.peakActive then stats.peakActive = count end
  end

  local function apply_spec(node, spec, host, parent)
    safe(function() node:ClearBindData() end)
    node.EffectId = spec.effectUri
    node.Duration = 0
    node.ForceLoop = spec.isLooping == true
    node.Parent = parent
    unindex(node, host)
    index(node, host)
    local localOffset = spec.localOffset or { x = 0, y = 0, z = 0 }
    node.PivotLocalOffset = vec3(localOffset)
    node.PivotLocalRotation = quaternion(
      math.rad((spec.localEulerDeg and spec.localEulerDeg.x) or 0),
      math.rad((spec.localEulerDeg and spec.localEulerDeg.y) or 0),
      math.rad((spec.localEulerDeg and spec.localEulerDeg.z) or 0)
    )
    if spec.anchorMode == "world" or spec.anchorMode == nil then
      node.Position = vec3(spec.worldPosition)
      node.Rotation = quaternion(0, 0, 0)
    end
    node.Scale = vec3(spec.scale or { x = 1, y = 1, z = 1 })
    node.PlayRate = spec.playRate or 1
    node.EnableColor = spec.enableColor == true
    if spec.enableColor and spec.color then
      node.DiffuseColor = color(spec.color)
    end
    if node.SetMute then
      safe(function() node:SetMute(spec.mute == true) end)
    end
    node.IsMute = spec.mute == true
    node.Volume = spec.volume or 100
    node.Visible = true
    safe(function() node:Restart() end)
    return node
  end

  local function build_props(spec)
    return {
      EffectId = spec.effectUri,
      Duration = 0,
      ForceLoop = spec.isLooping == true,
      Scale = vec3(spec.scale or { x = 1, y = 1, z = 1 }),
      Position = vec3(spec.worldPosition),
      Visible = true,
      IsMute = spec.mute == true,
      Volume = spec.volume or 100,
      PlayRate = spec.playRate or 1,
      EnableColor = spec.enableColor == true,
      DiffuseColor = spec.enableColor and spec.color and color(spec.color) or nil,
      Name = spec.group == "rain" and "fx_奖励暴雨" or ("fx_" .. spec.group .. "_" .. tostring(instance.serial + 1)),
    }
  end

  local function prune_idle(now)
    for key, list in pairs(instance.idle) do
      for position = #list, 1, -1 do
        local item = list[position]
        if now >= item.expiresAt or now < item.releasedAt then
          table.remove(list, position)
          instance.idleCount = instance.idleCount - 1
          safe(function() item.node:Destroy() end)
          stats.destroyed = stats.destroyed + 1
          stats.pendingDestroy = stats.pendingDestroy + 1
        end
      end
      if #list == 0 then instance.idle[key] = nil end
    end
  end

  local function take_idle(key)
    local list = instance.idle[key]
    if not list or #list == 0 then return nil end
    local item = table.remove(list)
    instance.idleCount = instance.idleCount - 1
    if #list == 0 then instance.idle[key] = nil end
    return item
  end

  local function idle_limit(group)
    return instance.idleLimits[group] or DEFAULT_IDLE_CAPS[group] or effect_pool.TTL_SECONDS
  end

  function instance:begin_frame(now, inCombat)
    self.now = now
    self.inCombat = inCombat == true
    self.frameCold = 0
    self.frameEmergency = 0
    self.frameWarm = 0
    prune_idle(now)
  end

  function instance:acquire(spec, host, opts)
    if self.destroyed or not spec or not spec.bucketKey then return nil, "invalid_spec" end
    opts = opts or {}
    local activeCount = 0
    for _ in pairs(instance.entries) do activeCount = activeCount + 1 end
    if activeCount >= effect_pool.MAX_ACTIVE_TOTAL then
      local ranks = { P0 = 4, P1 = 3, P2 = 2, P3 = 1 }
      local victim, victimRank, victimAt
      for node, entry in pairs(instance.entries) do
        local rank = ranks[entry.priority] or 0
        local at = entry.acquiredAt or 0
        if not victim or rank < victimRank or (rank == victimRank and at < victimAt) then
          victim, victimRank, victimAt = node, rank, at
        end
      end
      if victim then
        self:release(victim, self.now)
        stats.preempted = stats.preempted + 1
      end
    end
    local key = spec.bucketKey
    assert(key == bucket_key(spec.effectUri, spec.isLooping), "invalid_bucket_key")
    local parent = (spec.anchorMode == "world" and nil) or host or self.world
    local group = spec.group
    local item = take_idle(key)
    if item then
      local node = item.node
      local resetOk = pcall(function()
        apply_spec(node, spec, host, parent)
      end)
      if resetOk then
        stats.reused = stats.reused + 1
        if spec.isLooping then stats.loopReused = stats.loopReused + 1 end
        instance.entries[node] = {
          bucketKey = key,
          effectUri = spec.effectUri,
          isLooping = spec.isLooping == true,
          group = group,
          ownerKey = spec.ownerKey,
          hostKey = spec.hostKey,
          host = host,
          priority = spec.priority,
          acquiredAt = self.now,
          expiresAt = spec.duration and (self.now + spec.duration) or nil,
          spec = spec,
        }
        update_active_stats()
        return node, "reused"
      end
      safe(function() node:Destroy() end)
      stats.destroyed = stats.destroyed + 1
    end
    local emergency = spec.priority == "P0" and (opts.emergency == true or self.frameCold >= effect_pool.MAX_COLD_PER_FRAME)
    local limit = emergency and effect_pool.MAX_EMERGENCY_PER_FRAME or effect_pool.MAX_COLD_PER_FRAME
    local used = emergency and self.frameEmergency or self.frameCold
    if used >= limit then
      stats.rejected = stats.rejected + 1
      if spec.priority == "P0" then stats.p0HardDropped = stats.p0HardDropped + 1 end
      return nil, "cold_throttled"
    end
    local props = build_props(spec)
    if parent and spec.anchorMode ~= "world" then
      props.Parent = parent
      props.PivotLocalOffset = vec3(spec.localOffset)
      props.PivotLocalRotation = quaternion(0, 0, 0)
    end
    local node = safe(self.create, spec.effectUri, props, parent)
    if not node then
      stats.rejected = stats.rejected + 1
      if spec.priority == "P0" then stats.p0HardDropped = stats.p0HardDropped + 1 end
      return nil, "create_failed"
    end
    if parent and node.Parent ~= parent then node.Parent = parent end
    if parent and spec.anchorMode ~= "world" then
      node.PivotLocalOffset = vec3(spec.localOffset)
      node.PivotLocalRotation = quaternion(
        math.rad((spec.localEulerDeg and spec.localEulerDeg.x) or 0),
        math.rad((spec.localEulerDeg and spec.localEulerDeg.y) or 0),
        math.rad((spec.localEulerDeg and spec.localEulerDeg.z) or 0)
      )
    else
      node.Position = vec3(spec.worldPosition)
      node.Rotation = quaternion(0, 0, 0)
    end
    node.EnableColor = spec.enableColor == true
    if spec.enableColor and spec.color then node.DiffuseColor = color(spec.color) end
    index(node, host)
    self.serial = self.serial + 1
    if emergency then
      self.frameEmergency = self.frameEmergency + 1
      stats.emergencyColdCreates = stats.emergencyColdCreates + 1
    else
      self.frameCold = self.frameCold + 1
    end
    stats.coldCreates = stats.coldCreates + 1
    stats.created = stats.created + 1
    if spec.isLooping then stats.loopCreated = stats.loopCreated + 1 end
    instance.entries[node] = {
      bucketKey = key,
      effectUri = spec.effectUri,
      isLooping = spec.isLooping == true,
      group = group,
      ownerKey = spec.ownerKey,
      hostKey = spec.hostKey,
      host = host,
      priority = spec.priority,
      acquiredAt = self.now,
      expiresAt = spec.duration and (self.now + spec.duration) or nil,
      spec = spec,
    }
    update_active_stats()
    return node, "created"
  end

  function instance:release(node, now)
    local entry = self.entries[node]
    if not entry then return false end
    now = now or self.now
    self.entries[node] = nil
    unindex(node, entry.host)
    safe(function() node.Visible = false end)
    if entry.isLooping then
      safe(function() node:SetMute(true) end)
      node.IsMute = true
      node.Volume = 0
    end
    safe(function() node.Parent = self.world end)
    local list = self.idle[entry.bucketKey]
    if not list then list = {}; self.idle[entry.bucketKey] = list end
    local cap = idle_limit(entry.group)
    if instance.idleCount >= effect_pool.MAX_IDLE_TOTAL or #list >= cap then
      safe(function() node:Destroy() end)
      stats.destroyed = stats.destroyed + 1
      stats.pendingDestroy = stats.pendingDestroy + 1
    else
      list[#list + 1] = {
        node = node,
        releasedAt = now,
        expiresAt = now + effect_pool.TTL_SECONDS,
      }
      instance.idleCount = instance.idleCount + 1
      stats.released = stats.released + 1
    end
    update_active_stats()
    return true
  end

  function instance:release_by_host(host)
    local bucket = self.hostIndex[host]
    if not bucket then return 0 end
    local nodes = {}
    for position = 1, #bucket do nodes[position] = bucket[position] end
    local count = 0
    for _, node in ipairs(nodes) do
      if self.entries[node] then
        self:release(node, self.now)
        count = count + 1
      else
        unindex(node, host)
      end
    end
    return count
  end

  function instance:refresh(node, spec)
    if not node or not self.entries[node] then return false end
    local entry = self.entries[node]
    entry.spec = spec
    local host = entry.host
    local parent = (spec.anchorMode == "world" and nil) or host or self.world
    local unchangedKind = node.Parent and node.Duration == 0
    local _ = unchangedKind
    if spec.anchorMode ~= "world" then node.Parent = parent end
    node.PivotLocalOffset = vec3(spec.localOffset)
    node.Scale = vec3(spec.scale)
    entry.expiresAt = spec.duration and (self.now + spec.duration) or nil
    return true
  end

  function instance:expire(now)
    local expired = {}
    for node, entry in pairs(self.entries) do
      if not entry.isLooping and entry.expiresAt and now >= entry.expiresAt then
        expired[#expired + 1] = node
      end
    end
    for _, node in ipairs(expired) do self:release(node, now) end
    prune_idle(now)
    return #expired
  end

  function instance:warm_one(spec, now)
    now = now or self.now
    if self.destroyed or self.frameWarm >= 1 then return false end
    self.frameWarm = self.frameWarm + 1
    local key = spec.bucketKey
    assert(key == bucket_key(spec.effectUri, spec.isLooping), "invalid_bucket_key")
    local list = self.idle[key]
    if self.idleCount >= effect_pool.MAX_IDLE_TOTAL
      or (list and #list >= math.min(idle_limit(spec.group), effect_pool.MAX_IDLE_PER_BUCKET)) then
      return false
    end
    local props = build_props(spec)
    props.Visible = false
    props.IsMute = true
    props.Volume = 0
    local node = safe(self.create, spec.effectUri, props, self.world)
    if not node then return false end
    safe(function() node.Parent = self.world end)
    if not list then list = {}; self.idle[key] = list end
    list[#list + 1] = { node = node, releasedAt = now, expiresAt = now + effect_pool.TTL_SECONDS }
    self.idleCount = self.idleCount + 1
    stats.created = stats.created + 1
    stats.warmCreated = stats.warmCreated + 1
    if spec.isLooping then stats.loopCreated = stats.loopCreated + 1 end
    stats.idle = self.idleCount
    return true
  end

  function instance:clear()
    for node in pairs(self.entries) do
      unindex(node, self.entries[node].host)
      safe(function() node:Destroy() end)
      stats.destroyed = stats.destroyed + 1
      stats.pendingDestroy = stats.pendingDestroy + 1
    end
    self.entries = {}
    for _, list in pairs(self.idle) do
      for _, item in ipairs(list) do
        safe(function() item.node:Destroy() end)
        stats.destroyed = stats.destroyed + 1
        stats.pendingDestroy = stats.pendingDestroy + 1
      end
    end
    self.idle = {}
    self.idleCount = 0
    self.hostIndex = setmetatable({}, { __mode = "k" })
    self.destroyed = true
    update_active_stats()
  end

  function instance:snapshot()
    local out = {}
    for key, value in pairs(stats) do out[key] = value end
    out.active = 0
    for _ in pairs(self.entries) do out.active = out.active + 1 end
    out.idle = self.idleCount
    out.pendingDestroy = stats.pendingDestroy
    local loopAttempts = stats.loopReused + stats.loopCreated
    out.loopReuseRate = loopAttempts > 0 and stats.loopReused / loopAttempts or 0
    return out
  end

  return instance
end

function effect_pool.for_world(world)
  if not world then return nil end
  local pooled = worlds[world]
  if pooled and not pooled.destroyed then return pooled end
  pooled = effect_pool.new({
    world = world,
    create = function(_uri, props)
      return world:CreateUnit("EffectUnit", props)
    end,
  })
  worlds[world] = pooled
  return pooled
end

return effect_pool
