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
    assert.is_near(0.48, solid.scale.x, 1e-6)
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
end)
