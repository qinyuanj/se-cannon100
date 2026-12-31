local effect_pool = require("client.host.effect_pool")

local previousVector3, previousCFrame, previousQuaternion, previousColor

local function install_math_globals()
  previousVector3, previousCFrame, previousQuaternion, previousColor =
    rawget(_G, "Vector3"), rawget(_G, "CFrame"), rawget(_G, "Quaternion"), rawget(_G, "Color")
  rawset(_G, "Vector3", {
    New = function(x, y, z) return { x = x or 0, y = y or 0, z = z or 0 } end,
  })
  rawset(_G, "CFrame", {
    Angles = function(x, y, z) return { x = x, y = y, z = z } end,
  })
  rawset(_G, "Quaternion", {
    FromEulerAngles = function(x, y, z) return { quaternion = true, x = x, y = y, z = z } end,
  })
  rawset(_G, "Color", {
    New = function(r, g, b, a) return { color = true, r = r, g = g, b = b, a = a } end,
  })
end

local function restore_math_globals()
  rawset(_G, "Vector3", previousVector3)
  rawset(_G, "CFrame", previousCFrame)
  rawset(_G, "Quaternion", previousQuaternion)
  rawset(_G, "Color", previousColor)
end

local function make_fake_world()
  local world = { children = {} }
  return world
end

local function make_fake_node(uri, props, log)
  local node = {
    EffectId = uri,
    Duration = props.Duration,
    ForceLoop = props.ForceLoop,
    Scale = props.Scale,
    Position = props.Position,
    Visible = props.Visible,
    IsMute = props.IsMute,
    Volume = props.Volume,
    PlayRate = props.PlayRate,
    EnableColor = props.EnableColor,
    restarts = 0,
    clears = 0,
    destroyed = 0,
  }
  function node:ClearBindData() self.clears = self.clears + 1; log[#log + 1] = "clear" end
  function node:Restart() self.restarts = self.restarts + 1; log[#log + 1] = "restart" end
  function node:SetMute(value) self.IsMute = value; log[#log + 1] = value and "mute" or "unmute" end
  function node:Destroy() self.destroyed = self.destroyed + 1; log[#log + 1] = "destroy" end
  setmetatable(node, {
    __newindex = function(target, key, value)
      if key == "Rotation" or key == "PivotLocalRotation" then
        if type(value) ~= "table" or value.quaternion ~= true then
          error("EffectUnit." .. key .. " expects Quaternion, got table")
        end
      elseif key == "Color" then
        error("EffectUnit has no Color property; use DiffuseColor")
      elseif key == "DiffuseColor" then
        if type(value) ~= "table" or value.color ~= true then
          error("EffectUnit.DiffuseColor expects Color")
        end
      end
      rawset(target, key, value)
    end,
  })
  return node
end

local function spec(overrides)
  local base = {
    group = "muzzle_cannon", effectUri = "official://effect/2273", isLooping = false,
    priority = "P1", ownerKey = "owner", hostKey = "host",
    anchorMode = "world", worldPosition = { x = 1, y = 2, z = 3 },
    localOffset = { x = 0.4, y = 0.5, z = 0.6 },
    localEulerDeg = { x = 0, y = 30, z = 0 },
    scale = { x = 1.1, y = 1.2, z = 1.3 }, playRate = 1.25,
    duration = 0.35, mute = false, volume = 55, enableColor = false,
  }
  for key, value in pairs(overrides or {}) do base[key] = value end
  base.bucketKey = base.effectUri .. "|" .. (base.isLooping and "loop" or "once")
  return base
end

describe("宿主分桶 EffectPool", function()
  before_each(install_math_globals)
  after_each(restore_math_globals)

  it("循环与单次永不同桶，创建一步传齐且复用执行幂等重置", function()
    local world = make_fake_world()
    local created, log = {}, {}
    local pool = effect_pool.new({
      world = world,
      create = function(uri, props)
        local node = make_fake_node(uri, props, log)
        created[#created + 1] = { uri = uri, props = props, node = node }
        return node
      end,
    })
    pool:begin_frame(10, true)
    local onceSpec = spec({ anchorMode = "hull_local" })
    local loopSpec = spec({
      group = "shield_aura", effectUri = "official://effect/2728", isLooping = true,
      anchorMode = "hull_local", priority = "P0", enableColor = true,
      color = { r = 0, g = 0, b = 1, a = 1 },
      mute = true, volume = 0,
    })
    local host = { Kind = "WorldUnit" }
    local once = assert(pool:acquire(onceSpec, host))
    local loop = assert(pool:acquire(loopSpec, host))
    assert.are_not.equal(once, loop)
    assert.are.equal(2, #created)
    local onceCreate = created[1].props
    assert.are.equal(0, onceCreate.Duration)
    assert.is_false(onceCreate.ForceLoop)
    assert.is_false(onceCreate.IsMute)
    assert.are.equal(55, onceCreate.Volume)
    assert.are.equal(true, created[2].props.ForceLoop)
    assert.are.equal(0, created[2].props.Duration)
    assert.is_true(created[2].props.IsMute)

    once.PlayRate = 9
    once.Visible = false
    once.IsMute = true
    once.Volume = 0
    once.EnableColor = true
    once.EffectId = "hot_swapped"
    once.ForceLoop = true
    pool:release(once, 10)
    pool:release(loop, 10)
    assert.are.equal(2, pool:snapshot().idle)

    pool:begin_frame(11, true)
    local reuseSpec = spec({
      anchorMode = "hull_local", priority = "P2", ownerKey = "other",
      localOffset = { x = 0.9, y = 0.1, z = -0.2 },
      scale = { x = 2, y = 2, z = 2 }, playRate = 0.5,
      enableColor = false, mute = false, volume = 70,
    })
    for index = #log, 1, -1 do log[index] = nil end
    local reused = assert(pool:acquire(reuseSpec, host))
    assert.are.equal(once, reused)
    assert.are.equal("official://effect/2273", reused.EffectId)
    assert.is_false(reused.ForceLoop)
    assert.are.equal(0, reused.Duration)
    assert.are.equal(1, reused.clears)
    assert.are.equal(1, reused.restarts)
    assert.are.equal(false, reused.IsMute)
    assert.are.equal(70, reused.Volume)
    assert.are.equal(false, reused.EnableColor)
    assert.are.equal(true, reused.Visible)
    assert.are.equal(0.5, reused.PlayRate)
    assert.are.equal(0.9, reused.PivotLocalOffset.x)
    assert.are.equal(2, reused.Scale.x)
    assert.are.equal("clear", log[1])
    local restarted, unmuted = false, false
    for _, value in ipairs(log) do
      if value == "unmute" then unmuted = true end
      if value == "restart" then restarted = true end
    end
    assert.is_true(unmuted)
    assert.is_true(restarted)
    assert.are.equal(1, pool:snapshot().reused)
  end)

  it("每帧常规冷创建最多 4 个，P0 紧急令牌最多 8 个", function()
    local world = make_fake_world()
    local count = 0
    local pool = effect_pool.new({
      world = world,
      create = function(uri, props)
        count = count + 1
        return make_fake_node(uri, props, {})
      end,
    })
    pool:begin_frame(1, true)
    for index = 1, 4 do
      assert.is_truthy(pool:acquire(spec({ ownerKey = "o" .. index }), nil))
    end
    local throttled, reason = pool:acquire(spec({ ownerKey = "o5" }), nil)
    assert.is_nil(throttled)
    assert.are.equal("cold_throttled", reason)
    for index = 1, 8 do
      assert.is_truthy(pool:acquire(spec({ ownerKey = "p" .. index, priority = "P0" }), nil))
    end
    local emergencyThrottled = pool:acquire(spec({ ownerKey = "p9", priority = "P0" }), nil)
    assert.is_nil(emergencyThrottled)
    assert.are.equal(12, count)
    assert.are.equal(4, pool:snapshot().coldCreates - pool:snapshot().emergencyColdCreates)
    assert.are.equal(8, pool:snapshot().emergencyColdCreates)
    assert.are.equal(1, pool:snapshot().p0HardDropped)
    pool:begin_frame(2, true)
    assert.is_truthy(pool:acquire(spec({ ownerKey = "next" }), nil))
  end)

  it("循环池单独统计复用命中率，单次复用不计入循环分子", function()
    local world = make_fake_world()
    local pool = effect_pool.new({
      world = world,
      create = function(uri, props) return make_fake_node(uri, props, {}) end,
    })
    local loopSpec = spec({
      group = "shield_aura", effectUri = "official://effect/2728", isLooping = true,
      anchorMode = "hull_local", priority = "P1",
    })
    local onceSpec = spec({ group = "muzzle_cannon" })
    pool:begin_frame(1, true)
    local loop = assert(pool:acquire(loopSpec, nil))
    local once = assert(pool:acquire(onceSpec, nil))
    pool:release(loop, 1)
    pool:release(once, 1)
    assert.are.equal(1, pool:snapshot().loopCreated)
    assert.are.equal(0, pool:snapshot().loopReused)
    pool:begin_frame(2, true)
    assert.are.equal(once, assert(pool:acquire(onceSpec, nil)))
    assert.are.equal(0, pool:snapshot().loopReused)
    assert.are.equal(loop, assert(pool:acquire(loopSpec, nil)))
    local snapshot = pool:snapshot()
    assert.are.equal(1, snapshot.loopCreated)
    assert.are.equal(1, snapshot.loopReused)
    assert.are.equal(0.5, snapshot.loopReuseRate)
  end)

  it("宿主销毁前显式解挂：改回 world、隐藏、静音并推回闲置桶，不连带销毁", function()
    local world = make_fake_world()
    local pool = effect_pool.new({
      world = world,
      create = function(uri, props) return make_fake_node(uri, props, {}) end,
    })
    local hostA, hostB = { Kind = "WorldUnit", name = "A" }, { Kind = "WorldUnit", name = "B" }
    local loopSpec = spec({ isLooping = true, anchorMode = "hull_local", priority = "P0" })
    pool:begin_frame(1, true)
    local a1 = assert(pool:acquire(loopSpec, hostA))
    local a2 = assert(pool:acquire(loopSpec, hostB))
    assert.are.equal(hostA, a1.Parent)
    assert.are.equal(hostB, a2.Parent)
    local released = pool:release_by_host(hostA)
    assert.are.equal(1, released)
    assert.are.equal(world, a1.Parent)
    assert.is_false(a1.Visible)
    assert.is_true(a1.IsMute)
    assert.are.equal(0, a1.Volume)
    assert.are.equal(0, a1.destroyed)
    assert.are.equal(hostB, a2.Parent)
    assert.are.equal(1, pool:snapshot().active)
    assert.are.equal(1, pool:snapshot().idle)
    assert.are.equal(0, pool:release_by_host(hostA))
  end)

  it("空闲预热每心跳 1 个、每桶最多 4 个，TTL 到期回收且总量不超过 99", function()
    local world = make_fake_world()
    local count = 0
    local pool = effect_pool.new({
      world = world,
      create = function(uri, props)
        count = count + 1
        return make_fake_node(uri, props, {})
      end,
    })
    local warmSpec = spec({ group = "muzzle_cannon", anchorMode = "world" })
    pool:begin_frame(10, false)
    assert.is_true(pool:warm_one(warmSpec, 10))
    assert.is_false(pool:warm_one(warmSpec, 10))
    for now = 11, 20 do
      pool:begin_frame(now, false)
      pool:warm_one(warmSpec, now)
    end
    assert.are.equal(4, pool:snapshot().idle)
    assert.are.equal(0, pool:snapshot().loopCreated)
    assert.is_false(pool:warm_one(warmSpec, 21))
    pool:expire(100)
    assert.are.equal(0, pool:snapshot().idle)
    assert.are.equal(4, pool:snapshot().destroyed)
  end)

  it("预热循环体计入 loopCreated，复用率不因预热被高估", function()
    local world = make_fake_world()
    local pool = effect_pool.new({
      world = world,
      create = function(uri, props) return make_fake_node(uri, props, {}) end,
    })
    local loopSpec = spec({
      group = "shield_aura", effectUri = "official://effect/2728", isLooping = true,
      anchorMode = "hull_local", priority = "P0",
    })
    assert.is_true(pool:warm_one(loopSpec, 1))
    assert.are.equal(1, pool:snapshot().loopCreated)
    assert.are.equal(0, pool:snapshot().loopReused)
    pool:begin_frame(2, true)
    assert.is_truthy(pool:acquire(loopSpec, nil))
    assert.are.equal(1, pool:snapshot().loopCreated)
    assert.are.equal(1, pool:snapshot().loopReused)
    assert.are.equal(0.5, pool:snapshot().loopReuseRate)
  end)

  it("百船压力下活跃峰值不超过 96 且低优先级实例可被安全淘汰归池", function()
    local world = make_fake_world()
    local pool = effect_pool.new({
      world = world,
      create = function(uri, props) return make_fake_node(uri, props, {}) end,
    })
    local now = 0
    for index = 1, 96 do
      if (index - 1) % 4 == 0 then
        now = now + 1
        pool:begin_frame(now, true)
      end
      assert.is_truthy(pool:acquire(spec({
        ownerKey = "ship" .. index,
        priority = index <= 48 and "P2" or "P1",
      }), nil))
    end
    now = now + 1
    pool:begin_frame(now, true)
    assert.is_truthy(pool:acquire(spec({ ownerKey = "p0", priority = "P0" }), nil))
    local snapshot = pool:snapshot()
    assert.are.equal(96, snapshot.active)
    assert.is_true(snapshot.peakActive <= 96)
    assert.is_true(snapshot.preempted >= 1)
  end)
end)
