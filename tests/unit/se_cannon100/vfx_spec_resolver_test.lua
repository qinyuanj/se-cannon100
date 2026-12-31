local resolver = require("client.rules.vfx_spec_resolver")
local catalog = require("common.assets.official_catalog")

local function observer()
  return {
    now = 100,
    selfVoyageId = "self",
    observerPosition = { x = 0, y = 0, z = 0 },
    pivotYOffset = 0.7,
  }
end

describe("纯规则 EffectSpec 解析器", function()
  it("按距离与归属划分优先级并应用 P0-P3 距离衰减", function()
    local r = resolver.new()
    local ctx = observer()
    local self = r:resolve({
      group = "hit_explosion", voyageId = "self", targetVoyageId = "e1",
      position = { x = 0, y = 1, z = 90 }, radius = 4,
    }, ctx)
    assert.are.equal("P0", self.priority)
    assert.are.equal(1, self.distanceFactor)
    local near = r:resolve({
      group = "hit_explosion", voyageId = "e2", targetVoyageId = "e2",
      position = { x = 20, y = 0, z = 0 }, radius = 4,
    }, ctx)
    assert.are.equal("P1", near.priority)
    local mid = r:resolve({
      group = "hit_explosion", voyageId = "e3", targetVoyageId = "e3",
      position = { x = 60, y = 0, z = 0 }, radius = 4,
    }, ctx)
    assert.are.equal("P2", mid.priority)
    assert.are.equal(0.80, mid.distanceFactor)
    local far = r:resolve({
      group = "hit_explosion", voyageId = "e4", targetVoyageId = "e4",
      position = { x = 90, y = 0, z = 0 }, radius = 4,
    }, ctx)
    assert.are.equal("P3", far.priority)
    assert.are.equal(0.65, far.distanceFactor)
    local rejected, reason = r:resolve({
      group = "muzzle_cannon", voyageId = "e5", position = { x = 120, y = 0, z = 0 },
    }, ctx)
    assert.is_nil(rejected)
    assert.are.equal("out_of_range", reason)
    assert.is_nil(r:resolve({
      group = "muzzle_cannon", voyageId = "e6", position = { x = 85, y = 0, z = 0 },
    }, ctx))
    assert.is_truthy(r:resolve({
      group = "torpedo_trail", isLooping = true, voyageId = "t1",
      position = { x = 53, y = 0, z = 0 },
    }, ctx))
    assert.is_nil(r:resolve({
      group = "ship_wake", isLooping = true, voyageId = "w0", speed = 0.5,
      position = { x = 10, y = 0, z = 0 },
    }, ctx))
  end)

  it("按船体几何计算护盾、航迹、炮口、鱼雷、沉船与暴雨锚点尺度", function()
    local r = resolver.new()
    local ctx = observer()
    local shield = r:resolve({
      group = "shield_aura", isLooping = true, isSelf = true, voyageId = "self",
      hullKey = "skin_07", hullTier = 7, scaleMultiplier = 1.5,
      position = { x = 0, y = 0, z = 0 },
    }, ctx)
    assert.are.equal("hull_local", shield.anchorMode)
    assert.is_near(-0.027541955 * 1.5, shield.localOffset.x, 1e-6)
    assert.is_near(0.75 + 0.7, shield.localOffset.y, 1e-6)
    assert.is_near(1.697036743 * 1.5, shield.localOffset.z, 1e-6)
    assert.is_near(15.5691375735 / 3.4, shield.scale.y, 1e-6)
    assert.is_near(1.073, shield.scale.x, 1e-3)
    assert.is_near(1.45 * shield.scale.x, shield.scale.z, 1e-6)

    local wake = r:resolve({
      group = "ship_wake", isLooping = true, isSelf = true, voyageId = "self",
      hullKey = "skin_07", hullTier = 7, scaleMultiplier = 1,
      position = { x = 0, y = 0, z = 0 },
    }, ctx)
    assert.are.equal("hull_local", wake.anchorMode)
    assert.is_near(-3.492675781 - 0.25, wake.localOffset.z, 1e-6)
    assert.is_near(0.90, wake.scale.x, 1e-6)

    local muzzle = r:resolve({
      group = "muzzle_cannon", isSelf = true, voyageId = "self", side = "left",
      hullKey = "ship_lv1", hullTier = 1, scaleMultiplier = 1.5,
      muzzleOffset = { x = 1.10, y = 0.32, z = 0 },
      position = { x = 0, y = 0, z = 0 },
    }, ctx)
    assert.is_near(-1.65, muzzle.localOffset.x, 1e-6)
    assert.is_near(0.32 * 1.5 + 0.7, muzzle.localOffset.y, 1e-6)
    assert.is_near(1.15, muzzle.scale.x, 1e-6)

    local launch = r:resolve({
      group = "surface_hit", launch = true, isSelf = true, voyageId = "self",
      position = { x = 3, y = 0.12, z = 4 }, radius = 0.45,
    }, ctx)
    assert.are.equal(catalog.get_entry("vfx_water_splash").assetUri, launch.effectUri)
    assert.are.equal("world", launch.anchorMode)
    assert.is_near(0.45, launch.scale.x, 1e-6)

    local trail = r:resolve({
      group = "torpedo_trail", isLooping = true, ownerKey = "t:1",
      position = { x = 0, y = 0, z = 0 }, distance = 10,
    }, ctx)
    assert.are.equal("projectile_local", trail.anchorMode)
    assert.is_near(-0.55, trail.localOffset.z, 1e-6)
    assert.are.equal(0.90, trail.scale.x)

    local sink = r:resolve({
      group = "ship_sink", voyageId = "enemy", targetVoyageId = "enemy",
      hullKey = "skin_07", hullTier = 7, scaleMultiplier = 1.5,
      position = { x = 60, y = 0.15, z = 0 },
    }, ctx)
    assert.is_near(1.40, sink.scale.x, 1e-6)
    assert.are.equal(0.15, sink.worldPosition.y)

    local rain = r:resolve({
      group = "rain", isLooping = true, isSelf = true, voyageId = "self",
      hullKey = "ship_lv1", hullTier = 1, scaleMultiplier = 1,
      position = { x = 0, y = 0, z = 0 },
    }, ctx)
    assert.are.equal("hull_local", rain.anchorMode)
    assert.is_near(6.0 + 0.7, rain.localOffset.y, 1e-6)
    assert.are.equal(2.0, rain.scale.x)
    assert.is_true(rain.isLooping)
    assert.are.equal(rain.effectUri .. "|loop", rain.bucketKey)
  end)

  it("爆炸按半径与 grape 弹种缩放，护盾波纹与水花按范围钳制", function()
    local r = resolver.new()
    local ctx = observer()
    local solid = r:resolve({
      group = "hit_explosion", isSelf = true, voyageId = "self",
      targetVoyageId = "a", position = { x = 0, y = 0, z = 5 }, radius = 9, ammo = "solid",
    }, ctx)
    assert.is_near(0.95, solid.scale.x, 1e-6)
    local grape = r:resolve({
      group = "hit_explosion", isSelf = true, voyageId = "self",
      targetVoyageId = "b", position = { x = 0, y = 0, z = 5 }, radius = 9, ammo = "grape",
    }, ctx)
    assert.is_near(0.28, grape.scale.x, 1e-6)
    assert.is_true(grape.scale.x <= solid.scale.x)
    local ripple = r:resolve({
      group = "shield_ripple", isSelf = true, voyageId = "self", targetVoyageId = "self",
      position = { x = 0, y = 1, z = 0 }, hullKey = "skin_07", hullTier = 7, scaleMultiplier = 1.5,
    }, ctx)
    assert.is_near(3.10, ripple.scale.x, 1e-6)
    local splash = r:resolve({
      group = "surface_hit", isSelf = true, voyageId = "self",
      position = { x = 0, y = 0, z = 4 }, radius = 16,
    }, ctx)
    assert.is_near(0.72, splash.scale.x, 1e-6)
  end)

  it("实现合并窗口、死亡幂等、同目标上限、循环唯一与桶隔离", function()
    local r = resolver.new()
    local ctx = observer()
    local first = r:resolve({
      group = "shield_ripple", isSelf = true, voyageId = "self", targetVoyageId = "self",
      position = { x = 0, y = 1, z = 0 },
    }, ctx)
    assert.is_truthy(first)
    local merged, reason = r:resolve({
      group = "shield_ripple", isSelf = true, voyageId = "self", targetVoyageId = "self",
      position = { x = 0, y = 1, z = 0 },
    }, ctx)
    assert.is_nil(merged)
    assert.are.equal("merged", reason)
    ctx.now = 100.16
    assert.is_truthy(r:resolve({
      group = "shield_ripple", isSelf = true, voyageId = "self", targetVoyageId = "self",
      position = { x = 0, y = 1, z = 0 },
    }, ctx))

    local g1 = r:resolve({
      group = "hit_explosion", isSelf = true, voyageId = "self", targetVoyageId = "x",
      position = { x = 0, y = 0, z = 2 }, ammo = "grape",
    }, ctx)
    assert.is_truthy(g1)
    local g2, grapeReason = r:resolve({
      group = "hit_explosion", isSelf = true, voyageId = "self", targetVoyageId = "x",
      position = { x = 0, y = 0, z = 2 }, ammo = "grape",
    }, ctx)
    assert.is_nil(g2)
    assert.are.equal("merged", grapeReason)
    assert.is_truthy(r:resolve({
      group = "hit_explosion", isSelf = true, voyageId = "self", targetVoyageId = "x",
      position = { x = 0, y = 0, z = 2 }, ammo = "solid", now = ctx.now + 0.01,
    }, ctx))
    local capped, capReason = r:resolve({
      group = "hit_explosion", isSelf = true, voyageId = "self", targetVoyageId = "x",
      position = { x = 0, y = 0, z = 2 }, ammo = "solid", now = ctx.now + 0.02,
    }, ctx)
    assert.is_nil(capped)
    assert.are.equal("target_cap", capReason)

    local sinkEvent = {
      group = "ship_sink", isSelf = true, voyageId = "self", targetVoyageId = "e",
      position = { x = 4, y = 0.15, z = 4 }, deathId = "death-1", now = 110,
    }
    assert.is_truthy(r:resolve(sinkEvent, ctx))
    ctx.now = 111
    sinkEvent.now = 111
    local again, sinkReason = r:resolve(sinkEvent, ctx)
    assert.is_nil(again)
    assert.are.equal("merged", sinkReason)

    local loopCtx = observer()
    loopCtx.now = 120
    assert.is_truthy(r:resolve({
      group = "shield_aura", isLooping = true, isSelf = true, voyageId = "self",
      position = { x = 0, y = 0, z = 0 },
    }, loopCtx))
    local duplicate, loopReason = r:resolve({
      group = "shield_aura", isLooping = true, isSelf = true, voyageId = "self",
      position = { x = 0, y = 0, z = 0 },
    }, loopCtx)
    assert.is_nil(duplicate)
    assert.are.equal("merged", loopReason)
    local once = r:resolve({
      group = "muzzle_cannon", isSelf = true, voyageId = "self",
      position = { x = 0, y = 0, z = 0 },
    }, loopCtx)
    assert.is_truthy(once)
    assert.are_not.equal(loopCtx.now, nil)
    assert.are_not.equal("|loop", once.bucketKey:sub(-5))
  end)

  it("本船落水每 150ms 最多三簇，他船按 4m 网格去重", function()
    local r = resolver.new()
    local ctx = observer()
    for index = 1, 3 do
      assert.is_truthy(r:resolve({
        group = "surface_hit", isSelf = true, voyageId = "self",
        position = { x = index, y = 0, z = 2 }, radius = 1,
      }, ctx))
    end
    local fourth, reason = r:resolve({
      group = "surface_hit", isSelf = true, voyageId = "self",
      position = { x = 4, y = 0, z = 2 }, radius = 1,
    }, ctx)
    assert.is_nil(fourth)
    assert.are.equal("merged", reason)
    local other = r:resolve({
      group = "surface_hit", voyageId = "enemy", position = { x = 50, y = 0, z = 2 }, radius = 1,
    }, ctx)
    assert.is_truthy(other)
    local dedup = r:resolve({
      group = "surface_hit", voyageId = "enemy", position = { x = 51, y = 0, z = 3 }, radius = 1,
    }, ctx)
    assert.is_nil(dedup)
    local nextCell = r:resolve({
      group = "surface_hit", voyageId = "enemy", position = { x = 55, y = 0, z = 2 }, radius = 1,
    }, ctx)
    assert.is_truthy(nextCell)
  end)

  it("预算满时低优先级可被抢占且 P1 同级需过半寿命并更近", function()
    local r = resolver.new()
    local ctx = observer()
    for index = 1, 18 do
      assert.is_truthy(r:resolve({
        group = "hit_explosion", voyageId = "e" .. index, targetVoyageId = "t" .. index,
        position = { x = 60, y = 0, z = 0 }, now = 100,
      }, ctx))
    end
    assert.are.equal(18, r:count_active())
    local selfHit = r:resolve({
      group = "hit_explosion", isSelf = true, voyageId = "self", targetVoyageId = "selfTarget",
      position = { x = 0, y = 1, z = 0 }, now = 100.1,
    }, ctx)
    assert.is_truthy(selfHit)
    assert.are.equal("P0", selfHit.priority)
    assert.are.equal(18, r:count_active())
    assert.is_true(r:snapshot().preempted >= 1)
    local rejected, reason = r:resolve({
      group = "hit_explosion", voyageId = "late", targetVoyageId = "lateTarget",
      position = { x = 60, y = 0, z = 0 }, now = 100.15,
    }, ctx)
    assert.is_nil(rejected)
    assert.are.equal("budget_full", reason)

    local r2 = resolver.new()
    local ctx2 = observer()
    for index = 1, 18 do
      assert.is_truthy(r2:resolve({
        group = "hit_explosion", voyageId = "near" .. index, targetVoyageId = "nt" .. index,
        position = { x = 20, y = 0, z = 0 }, now = 100,
      }, ctx2))
    end
    local tooEarly, earlyReason = r2:resolve({
      group = "hit_explosion", voyageId = "closer", targetVoyageId = "ct",
      position = { x = 10, y = 0, z = 0 }, now = 100.2,
    }, ctx2)
    assert.is_nil(tooEarly)
    assert.are.equal("budget_full", earlyReason)
    local replaced = r2:resolve({
      group = "hit_explosion", voyageId = "closer", targetVoyageId = "ct",
      position = { x = 10, y = 0, z = 0 }, now = 100.5,
    }, ctx2)
    assert.is_truthy(replaced)
    assert.are.equal(18, r2:count_active())
  end)

  it("远船循环桶满额时由更近的候选接替最远实例", function()
    local r = resolver.new()
    local ctx = observer()
    for index = 1, 12 do
      assert.is_truthy(r:resolve({
        group = "shield_aura", isLooping = true, voyageId = "a" .. index,
        position = { x = 40 + index, y = 0, z = 0 }, now = 100,
      }, ctx))
    end
    local closer = r:resolve({
      group = "shield_aura", isLooping = true, voyageId = "closest",
      position = { x = 10, y = 0, z = 0 }, now = 100,
    }, ctx)
    assert.is_truthy(closer)
    assert.are.equal(12, r:count_active())
    local activeOwners = {}
    for _, entry in pairs(r.entries) do
      assert.are.equal("shield_aura", entry.spec.group)
      activeOwners[entry.spec.ownerKey] = true
    end
    assert.is_true(activeOwners.closest)
    assert.is_nil(activeOwners.a12)
  end)

  it("百船压力下全局活跃不超过 96，预热/P0 不被硬丢弃", function()
    local r = resolver.new()
    local ctx = observer()
    ctx.observerPosition = { x = 0, y = 0, z = 0 }
    local now = 200
    local function try(event)
      event.now = now
      return r:resolve(event, ctx)
    end
    for index = 1, 12 do
      assert.is_truthy(try({
        group = "muzzle_cannon", voyageId = "m" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 18 do
      assert.is_truthy(try({
        group = "hit_explosion", voyageId = "h" .. index, targetVoyageId = "ht" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 6 do
      assert.is_truthy(try({
        group = "shield_ripple", voyageId = "r" .. index, targetVoyageId = "rt" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 11 do
      local offsetX = ((index % 3) - 1) * 4
      local offsetZ = math.floor((index - 1) / 3) * 4
      assert.is_truthy(try({
        group = "surface_hit", voyageId = "s" .. index,
        position = { x = 50 + offsetX, y = 0, z = offsetZ },
      }))
    end
    for index = 1, 5 do
      assert.is_truthy(try({
        group = "ship_sink", voyageId = "k" .. index, targetVoyageId = "kt" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 12 do
      assert.is_truthy(try({
        group = "shield_aura", isLooping = true, voyageId = "a" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 14 do
      assert.is_truthy(try({
        group = "torpedo_trail", isLooping = true, voyageId = "p" .. index,
        position = { x = 40, y = 0, z = 0 },
      }))
    end
    for index = 1, 10 do
      assert.is_truthy(try({
        group = "ship_wake", isLooping = true, voyageId = "w" .. index,
        position = { x = 40, y = 0, z = 0 },
      }))
    end
    for index = 1, 8 do
      assert.is_truthy(try({
        group = "status_loop", isLooping = true, voyageId = "q" .. index,
        slot = index, position = { x = 30, y = 0, z = 0 },
      }))
    end
    assert.are.equal(96, r:count_active())
    local p0 = try({
      group = "hit_explosion", isSelf = true, voyageId = "self", targetVoyageId = "selfBoss",
      position = { x = 0, y = 1, z = 0 },
    })
    assert.is_truthy(p0)
    assert.are.equal("P0", p0.priority)
    local snapshot = r:snapshot()
    assert.is_true(snapshot.peakActive <= 96)
    assert.is_true(snapshot.active <= 96)
    assert.is_true(snapshot.emergencyColdCreates >= 1 or snapshot.preempted >= 1)
  end)

  it("96 个 P0 预算全满且无可抢占时单列硬丢弃，不混入低优先级拒绝", function()
    local r = resolver.new()
    local ctx = observer()
    local now = 300
    local function try(event)
      event.priority = "P0"
      event.now = now
      return r:resolve(event, ctx)
    end
    for index = 1, 12 do
      assert.is_truthy(try({ group = "muzzle_cannon", voyageId = "m" .. index, position = { x = 50, y = 0, z = 0 } }))
    end
    for index = 1, 18 do
      assert.is_truthy(try({
        group = "hit_explosion", voyageId = "h" .. index, targetVoyageId = "ht" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 6 do
      assert.is_truthy(try({
        group = "shield_ripple", voyageId = "r" .. index, targetVoyageId = "rt" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 11 do
      local offsetX = ((index % 3) - 1) * 4
      local offsetZ = math.floor((index - 1) / 3) * 4
      assert.is_truthy(try({
        group = "surface_hit", voyageId = "s" .. index,
        position = { x = 50 + offsetX, y = 0, z = offsetZ },
      }))
    end
    for index = 1, 5 do
      assert.is_truthy(try({
        group = "ship_sink", voyageId = "k" .. index, targetVoyageId = "kt" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 12 do
      assert.is_truthy(try({
        group = "shield_aura", isLooping = true, voyageId = "a" .. index,
        position = { x = 50, y = 0, z = 0 },
      }))
    end
    for index = 1, 14 do
      assert.is_truthy(try({
        group = "torpedo_trail", isLooping = true, voyageId = "p" .. index,
        position = { x = 40, y = 0, z = 0 },
      }))
    end
    for index = 1, 10 do
      assert.is_truthy(try({
        group = "ship_wake", isLooping = true, voyageId = "w" .. index,
        position = { x = 40, y = 0, z = 0 },
      }))
    end
    for index = 1, 8 do
      assert.is_truthy(try({
        group = "status_loop", isLooping = true, voyageId = "q" .. index,
        position = { x = 30, y = 0, z = 0 },
      }))
    end
    assert.are.equal(96, r:count_active())
    local rejected, reason = try({
      group = "hit_explosion", voyageId = "overflow", targetVoyageId = "overflowTarget",
      position = { x = 0, y = 1, z = 0 },
    })
    assert.is_nil(rejected)
    assert.are.equal("p0_budget_full", reason)
    local snapshot = r:snapshot()
    assert.are.equal(1, snapshot.p0HardDropped)
    assert.are.equal(96, snapshot.active)
  end)

  it("七类表面各自唯一路由：ship/chest/terrain 走纯火球，shield/gate 走波纹，water 走水花，boundary 静默", function()
    local ctx = observer()
    local function resolve(surface, extra)
      local event = {
        group = "impact", surface = surface, voyageId = "self",
        position = { x = 2, y = 1, z = 4 }, radius = 4, now = 100,
      }
      for key, value in pairs(extra or {}) do event[key] = value end
      return resolver.new():resolve(event, ctx)
    end
    local ship = assert(resolve("ship", { targetVoyageId = "enemy", ammo = "solid" }))
    assert.are.equal("hit_explosion", ship.group)
    assert.are.equal("official://effect/1405", ship.effectUri)
    assert.are.equal("official://effect/1405|once", ship.bucketKey)
    assert.are.equal(0.75, ship.duration)
    local chest = assert(resolve("chest"))
    assert.are.equal("hit_explosion", chest.group)
    assert.are.equal("official://effect/1405", chest.effectUri)
    local terrain = assert(resolve("terrain"))
    assert.are.equal("hit_explosion", terrain.group)
    assert.are.equal("official://effect/1405", terrain.effectUri)
    assert.is_near(0.22, terrain.scale.x, 1e-6)
    local shield = assert(resolve("shield", {
      shieldedVoyageId = "ally", targetVoyageId = nil,
      hullKey = "skin_07", hullTier = 7, scaleMultiplier = 1.5,
    }))
    assert.are.equal("shield_ripple", shield.group)
    assert.are.equal("official://effect/3290", shield.effectUri)
    assert.are.equal("ally", shield.targetId)
    assert.is_near(3.10, shield.scale.x, 1e-6)
    assert.are.equal(0.50, shield.duration)
    local gate = assert(resolve("gate", { targetVoyageId = nil }))
    assert.are.equal("shield_ripple", gate.group)
    assert.are.equal("official://effect/3290", gate.effectUri)
    assert.is_near(0.95, gate.scale.x, 1e-6)
    assert.are.equal(0.50, gate.duration)
    local water = assert(resolve("water"))
    assert.are.equal("surface_hit", water.group)
    assert.are.equal("official://effect/2638", water.effectUri)
    assert.is_near(0.64, water.scale.x, 1e-6)
    local boundary, boundaryReason = resolve("boundary")
    assert.is_nil(boundary)
    assert.are.equal("silent_surface", boundaryReason)
    for _, spec in ipairs({ ship, chest, terrain, shield, gate, water }) do
      assert.are_not.equal("official://effect/1288", spec.effectUri)
      assert.is_true(spec.bucketKey == spec.effectUri .. "|once")
    end
  end)

  it("护盾波纹按受击船水线跨度快照缩放、同船 150ms 合并并剔除 75m 外目标", function()
    local r = resolver.new()
    local ctx = observer()
    local function ripple(now, shielded, attacker, x)
      return r:resolve({
        surface = "shield", shieldedVoyageId = shielded, voyageId = attacker or "enemy",
        position = { x = x or 20, y = 1, z = 0 }, radius = 1, now = now,
        hullKey = "skin_07", hullTier = 7, scaleMultiplier = 1.5,
      }, ctx)
    end
    local first = assert(ripple(100, "ally"))
    assert.are.equal("P1", first.priority)
    assert.is_near(3.10, first.scale.x, 1e-6)
    local merged, reason = ripple(100.10, "ally")
    assert.is_nil(merged)
    assert.are.equal("merged", reason)
    assert.is_truthy(ripple(100.16, "ally"))
    assert.is_nil(ripple(101, "farAlly", "enemy", 80))
    local smallCtx = observer()
    smallCtx.selfVoyageId = "self"
    local small = resolver.new():resolve({
      surface = "shield", shieldedVoyageId = "small", voyageId = "enemy",
      position = { x = 10, y = 1, z = 0 }, hullKey = "ship_lv1", hullTier = 1,
      scaleMultiplier = 1, now = 100,
    }, smallCtx)
    assert.is_truthy(small)
    local bounds = require("common.assets.migrated_manifest").resolve_vfx_bounds("ship_lv1", {
      scaleMultiplier = 1, hullSize = require("common.domain.ship_stats").hull(1, 0).size,
    })
    local span = math.max(bounds.waterlineSize.x, bounds.waterlineSize.z)
    local expected = math.max(1.50, math.min(3.10, 1.95 * span / resolver.REF_SPAN))
    assert.is_near(expected, small.scale.x, 1e-6)
  end)

  it("本船同轮 18 发落水在 150ms 内最多 3 簇，他船落水 4m 网格去重且 60m 外剔除", function()
    local r = resolver.new()
    local ctx = observer()
    local accepted = 0
    for index = 1, 18 do
      local spec, reason = r:resolve({
        surface = "water", voyageId = "self", position = { x = index * 0.5, y = 0, z = 3 },
        radius = 1, now = 100,
      }, ctx)
      if spec then
        accepted = accepted + 1
        assert.are.equal("surface_hit", spec.group)
      else
        assert.are.equal("merged", reason)
      end
    end
    assert.are.equal(3, accepted)
    local other = assert(r:resolve({
      surface = "water", voyageId = "enemy", position = { x = 50, y = 0, z = 3 },
      radius = 1, now = 100,
    }, ctx))
    assert.are.equal("P3", other.priority)
    assert.is_nil(r:resolve({
      surface = "water", voyageId = "enemy", position = { x = 50.5, y = 0, z = 3.5 },
      radius = 1, now = 100.1,
    }, ctx))
    assert.is_nil(r:resolve({
      surface = "water", voyageId = "enemy", position = { x = 61, y = 0, z = 3 },
      radius = 1, now = 100.2,
    }, ctx))
  end)

  it("纯火球默认 1405，保留 2270 与校准系数配置口，非霰弹严格单调且硬封顶", function()
    local ctx = observer()
    local function solid(radius, instance)
      return assert((instance or resolver.new()):resolve({
        surface = "ship", voyageId = "self", targetVoyageId = "t" .. tostring(radius),
        position = { x = 0, y = 1, z = 4 }, radius = radius, ammo = "solid", now = 100,
      }, ctx))
    end
    local small = solid(1)
    local medium = solid(4)
    local large = solid(9)
    local huge = solid(25)
    assert.is_near(0.72, small.scale.x, 1e-6)
    assert.is_near(0.86, medium.scale.x, 1e-6)
    assert.is_near(0.95, large.scale.x, 1e-6)
    assert.is_near(0.95, huge.scale.x, 1e-6)
    assert.is_true(small.scale.x < medium.scale.x and medium.scale.x < large.scale.x)
    assert.is_true(huge.scale.x <= 0.95 + 1e-9)
    local explosive = assert((resolver.new()):resolve({
      surface = "ship", voyageId = "self", targetVoyageId = "explosive",
      position = { x = 0, y = 1, z = 4 }, radius = 2, ammo = "explosive", now = 100,
    }, ctx))
    assert.is_near(0.58 + 0.14 * math.sqrt(2), explosive.scale.x, 1e-6)
    assert.are.equal(0.58, resolver.EXPLOSION.calibration.base)
    assert.are.equal(0.14, resolver.EXPLOSION.calibration.gain)
    assert.are.equal(0.60, resolver.EXPLOSION.calibration.min)
    assert.are.equal(0.95, resolver.EXPLOSION.calibration.max)
    assert.are.equal("official://effect/1405", large.effectUri)
    assert.are.equal("official://effect/1405", resolver.EXPLOSION.uri)
    local tunedConfig = resolver.explosion_config({
      uri = "official://effect/2270", base = 0.30, gain = 0.05, min = 0.30, max = 0.50,
    })
    assert.are.equal("official://effect/2270", tunedConfig.uri)
    local tuned = solid(4, resolver.new({
      explosion = { uri = "official://effect/2270", base = 0.30, gain = 0.05, min = 0.30, max = 0.50 },
    }))
    assert.are.equal("official://effect/2270", tuned.effectUri)
    assert.are.equal("official://effect/2270|once", tuned.bucketKey)
    assert.is_near(0.40, tuned.scale.x, 1e-6)
    assert.has_error(function()
      resolver.explosion_config({ uri = "official://effect/1288" })
    end)
  end)

  it("grape 霰弹固定 0.28 紧凑值、同船 150ms 最多 1 主爆且拥挤桶加速 PlayRate", function()
    local r = resolver.new()
    local ctx = observer()
    local function shot(ammo, target, now, radius)
      return r:resolve({
        surface = "ship", voyageId = "self", targetVoyageId = target,
        position = { x = 0, y = 1, z = 4 }, radius = radius or 9, ammo = ammo, now = now,
      }, ctx)
    end
    local solid = assert(shot("solid", "a", 100))
    local grape = assert(shot("grape", "b", 100))
    assert.is_near(0.28, grape.scale.x, 1e-6)
    assert.is_true(grape.scale.x <= solid.scale.x)
    assert.are.equal(1, grape.playRate)
    local chestGrape = assert(r:resolve({
      surface = "chest", voyageId = "self", position = { x = 0, y = 1, z = 4 },
      radius = 9, ammo = "grape", now = 100,
    }, ctx))
    assert.is_near(0.28, chestGrape.scale.x, 1e-6)
    local second, reason = shot("grape", "b", 100.05)
    assert.is_nil(second)
    assert.are.equal("merged", reason)
    assert.is_truthy(shot("grape", "b", 100.2))
    ctx.now = 101
    local crowded = resolver.new()
    local function crowdShot(index, ammo)
      return crowded:resolve({
        surface = "ship", voyageId = "self", targetVoyageId = "target" .. index,
        position = { x = 0, y = 1, z = 4 }, radius = 4, ammo = ammo, now = 101,
      }, ctx)
    end
    for index = 1, 14 do assert.is_truthy(crowdShot(index, "solid")) end
    local accelerated = assert(crowdShot(15, "solid"))
    assert.are.equal(1.25, accelerated.playRate)
    local acceleratedGrape = assert(crowdShot(16, "grape"))
    assert.are.equal(1.25, acceleratedGrape.playRate)
  end)

  it("三类 status_loop 按甲板/水线/船舷公式挂船壳并区分静音与资源，本船最多 2 个且他船受 40m 限制", function()
    local manifest = require("common.assets.migrated_manifest")
    local r = resolver.new()
    local ctx = observer()
    local function bounds(key, factor)
      return manifest.resolve_vfx_bounds(key, {
        scaleMultiplier = factor,
        hullSize = require("common.domain.ship_stats").hull(1, 0).size,
      })
    end
    local ignite = assert(r:resolve({
      group = "status_loop", isLooping = true, statusKind = "ignite", stacks = 4,
      isSelf = true, voyageId = "self", hullKey = "ship_lv1", hullTier = 1, scaleMultiplier = 1.5,
      position = { x = 0, y = 0, z = 0 },
    }, ctx))
    local b15 = bounds("ship_lv1", 1.5)
    assert.are.equal("official://effect/786", ignite.effectUri)
    assert.are.equal("official://effect/786|loop", ignite.bucketKey)
    assert.are.equal("hull_local", ignite.anchorMode)
    assert.is_near(b15.waterlineCenter.x, ignite.localOffset.x, 1e-6)
    assert.is_near(1.05 * 1.5 + 0.7, ignite.localOffset.y, 1e-6)
    assert.is_near(b15.waterlineCenter.z, ignite.localOffset.z, 1e-6)
    local igniteScale = math.max(0.95, math.min(1.70, (1.05 + 0.06 * 4) * (1.5 / 1.5)))
    assert.is_near(igniteScale, ignite.scale.x, 1e-6)
    assert.is_true(ignite.mute)
    assert.are.equal(0, ignite.volume)

    local repair = assert(r:resolve({
      group = "status_loop", isLooping = true, statusKind = "repair", isSelf = true,
      voyageId = "self", hullKey = "ship_lv1", hullTier = 1, scaleMultiplier = 1,
      position = { x = 0, y = 0, z = 0 },
    }, ctx))
    local b1 = bounds("ship_lv1", 1)
    local span = math.max(b1.waterlineSize.x, b1.waterlineSize.z)
    assert.are.equal("official://effect/2220", repair.effectUri)
    assert.is_near(0.65 + 0.7, repair.localOffset.y, 1e-6)
    assert.is_near(math.max(1.45, math.min(2.70, 1.85 * (span / 7.42))), repair.scale.x, 1e-6)
    assert.is_false(repair.mute)

    local capped, capReason = r:resolve({
      group = "status_loop", isLooping = true, statusKind = "chain", isSelf = true,
      voyageId = "self", hullKey = "ship_lv1", hullTier = 1, scaleMultiplier = 1,
      position = { x = 0, y = 0, z = 0 },
    }, ctx)
    assert.is_nil(capped)
    assert.are.equal("merged", capReason)

    local enemy = assert(r:resolve({
      group = "status_loop", isLooping = true, statusKind = "chain", voyageId = "enemy",
      hullKey = "ship_lv1", hullTier = 1, scaleMultiplier = 1,
      position = { x = 35, y = 0, z = 0 },
    }, ctx))
    assert.are.equal("official://effect/2989", enemy.effectUri)
    assert.is_near(0.75 + 0.7, enemy.localOffset.y, 1e-6)
    assert.is_near(math.max(1.25, math.min(2.35, 1.60 * (span / 7.42))), enemy.scale.x, 1e-6)
    local far, farReason = r:resolve({
      group = "status_loop", isLooping = true, statusKind = "chain", voyageId = "far",
      position = { x = 41, y = 0, z = 0 },
    }, ctx)
    assert.is_nil(far)
    assert.are.equal("out_of_range", farReason)

    for index = 1, 5 do
      assert.is_truthy(r:resolve({
        group = "status_loop", isLooping = true, statusKind = "ignite", voyageId = "near" .. index,
        position = { x = index * 5, y = 0, z = 0 },
      }, ctx))
    end
    assert.are.equal(8, r:count_active())
    local closer = assert(r:resolve({
      group = "status_loop", isLooping = true, statusKind = "ignite", voyageId = "closer",
      position = { x = 2, y = 0, z = 0 },
    }, ctx))
    assert.is_truthy(closer)
    assert.are.equal(8, r:count_active())
  end)

  it("换肤/升阶刷新保留 status_loop 类型与层数，撞击固定尺度走微火花与水花池", function()
    local r = resolver.new()
    local ctx = observer()
    local spec = assert(r:resolve({
      group = "status_loop", isLooping = true, statusKind = "ignite", stacks = 2,
      isSelf = true, voyageId = "self", hullKey = "ship_lv1", hullTier = 1, scaleMultiplier = 1,
      position = { x = 0, y = 0, z = 0 },
    }, ctx))
    assert.is_near(0.95, spec.scale.x, 1e-6)
    r:refresh_owner("self", {
      appearance = { key = "ship_lv1", hullTier = 1, scaleMultiplier = 1.5 },
      hullKey = "ship_lv1", hullTier = 1, scaleMultiplier = 1.5, pivotYOffset = 0.7,
    })
    assert.are.equal("ignite", spec.statusKind)
    assert.are.equal(2, spec.stacks)
    assert.are.equal("official://effect/786", spec.effectUri)
    assert.is_near(1.05 * 1.5 + 0.7, spec.localOffset.y, 1e-6)
    assert.is_near(1.17, spec.scale.x, 1e-6)

    local spark = assert(r:resolve({
      surface = "ship", voyageId = "self", targetVoyageId = "enemy",
      position = { x = 1, y = 0, z = 1 }, scaleOverride = 0.34, now = 100,
    }, ctx))
    assert.are.equal("hit_explosion", spark.group)
    assert.is_near(0.34, spark.scale.x, 1e-6)
    local splash = assert(r:resolve({
      group = "surface_hit", voyageId = "self", targetVoyageId = "enemy",
      position = { x = 1, y = 0, z = 1 }, scaleOverride = 0.85, now = 100,
    }, ctx))
    assert.are.equal("surface_hit", splash.group)
    assert.is_near(0.85, splash.scale.x, 1e-6)
  end)
end)
