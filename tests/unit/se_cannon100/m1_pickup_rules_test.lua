local continuous_effects = require("server.rules.continuous_effects")
local pickups = require("server.rules.pickups")
local pickup_sea = require("server.rules.pickup_sea")
local scene = require("common.domain.scene_config").get_scene()

local function cycling_random()
  local calls = 0
  return function(low, high)
    calls = calls + 1
    return low + (calls * 37 % (high - low + 1))
  end
end

local function session(level, accountKey)
  return {
    accountKey = accountKey or "player",
    voyageId = "voyage-" .. (accountKey or "player"),
    combat = {
      hp = 500,
      maxHp = 500,
      growth = { level = level or 1 },
    },
  }
end

describe("M1 拾取纯规则：海域、生命周期与状态效果", function()
  it("严格校验 options 与 scene，并按 idPrefix 生成首轮宝箱", function()
    assert.has_error(function() pickups.new(nil, scene) end)
    assert.has_error(function() pickups.new({ idPrefix = "p" }, {}) end)
    assert.has_error(function() pickups.new({ idPrefix = "" }, scene) end)
    assert.has_error(function() pickups.new({ idPrefix = string.rep("x", 65) }, scene) end)
    assert.has_error(function() pickups.new({ idPrefix = "p", random = 1 }, scene) end)
    assert.has_error(function() pickups.new({ idPrefix = "p" }, { sea = scene.sea }) end)

    local state = pickups.new({ idPrefix = "server:a", random = cycling_random() }, scene)
    assert.are.equal(1, #state.sites)
    assert.are.equal("server:a:chest:1:1", state.sites[1].object.id)
    assert.are.equal("chest", state.sites[1].object.item)
    assert.are.equal(1, state.sites[1].object.batch)
    assert.are.same(scene.island.chest, state.sites[1].object.position)
    assert.are.equal(0, state.bottleCount)

    local frame = { start = 10 }
    assert.is_true(pickups.start(state, frame))
    assert.is_false(pickups.start(state, frame))
    assert.are.equal(15, state.nextBottleAt)
    pickups.sync_frame_chests(state, frame)
    assert.are.same({ state.sites[1].object }, frame.chests)
    assert.are.same({}, frame.chestActiveFrom)
  end)

  it("宝箱 180 秒后新批次可再开，旧批次重复领取无效", function()
    local state = pickups.new({ idPrefix = "server:b", random = cycling_random() }, scene)
    local frame = { start = 0 }
    pickups.start(state, frame)
    local first = state.sites[1].object
    assert.is_not_nil(pickups.claim_chest(state, first, 20))
    assert.is_nil(pickups.claim_chest(state, first, 20))
    assert.is_false(pickups.chest_active(state, first))
    local deadline, site = pickups.next_chest_respawn(state)
    assert.are.equal(200, deadline)
    assert.are.equal(state.sites[1], site)
    local emptyFrame = {}
    pickups.sync_frame_chests(state, emptyFrame)
    assert.are.same({}, emptyFrame.chests)

    pickups.respawn_chest(state, site, 200)
    local second = site.object
    assert.are.equal(2, second.batch)
    assert.are.equal("server:b:chest:1:2", second.id)
    assert.is_true(pickups.chest_active(state, second))
    assert.is_false(pickups.chest_active(state, first))
    assert.is_nil(pickups.claim_chest(state, first, 200))
    assert.is_nil(pickups.next_chest_respawn(state))
    pickups.sync_frame_chests(state, frame)
    assert.are.same({ second }, frame.chests)
    assert.are.equal(200, frame.chestActiveFrom[second.id])
  end)

  it("漂流瓶每 5 秒补位，50 只上限暂停，拾取后释放补位时钟", function()
    local state = pickups.new({ idPrefix = "server:c", random = cycling_random() }, scene)
    pickups.start(state, { start = 0 })
    for second = 5, 250, 5 do
      local record = assert(pickups.spawn_bottle(state, second))
      assert.are.equal("bottle", record.object.item)
      assert.is_true(pickup_sea.valid_bottle_position(
        state.obstacles, record.object.position, pickups.BOTTLE_RADIUS
      ))
      assert.are.equal(second <= 245 and second + 5 or nil, state.nextBottleAt)
    end
    assert.are.equal(50, state.bottleCount)
    assert.is_nil(pickups.spawn_bottle(state, 255))
    assert.is_nil(state.nextBottleAt)

    local chosenId = next(state.bottles)
    local chosen = state.bottles[chosenId]
    assert.is_not_nil(pickups.claim_bottle(state, chosen.object, 255))
    assert.is_nil(pickups.claim_bottle(state, chosen.object, 255))
    assert.are.equal(49, state.bottleCount)
    assert.are.equal(260, state.nextBottleAt)
    local refill = assert(pickups.spawn_bottle(state, 260))
    assert.is_true(pickups.bottle_active(state, refill.object))
    assert.are.equal(50, state.bottleCount)
    assert.is_nil(state.nextBottleAt)
  end)

  it("set_roll 固定 1..100 整数并覆盖两池全部取值与边界", function()
    local state = pickups.new({ idPrefix = "server:d", random = cycling_random() }, scene)
    local player = session(2)
    local function rejected(pool, roll)
      assert.has_error(function() pickups.set_roll(state, pool, roll) end)
    end
    rejected("chest", 0)
    rejected("chest", 101)
    rejected("chest", 2.5)
    rejected("bottle", 1.0)
    rejected("unknown", 1)
    assert.has_error(function() pickups.set_roll(state, "chest", "2") end)

    local chestRows = {}
    local bottleRows = {}
    for _, range in ipairs({
      { 1, 20, 2 }, { 21, 35, 3 }, { 36, 50, 4 }, { 51, 60, 5 }, { 61, 75, 6 },
      { 76, 85, 7 }, { 86, 90, 8 }, { 91, 97, 9 }, { 98, 100, 10 },
    }) do
      for roll = range[1], range[2] do
        chestRows[roll] = range[3]
      end
    end
    for _, range in ipairs({
      { 1, 25, 11 }, { 26, 40, 12 }, { 41, 50, 13 }, { 51, 60, 14 },
      { 61, 70, 15 }, { 71, 80, 16 }, { 81, 90, 17 }, { 91, 100, 18 },
    }) do
      for roll = range[1], range[2] do
        bottleRows[roll] = range[3]
      end
    end

    for roll = 1, 100 do
      pickups.set_roll(state, "chest", roll)
      local chest = pickups.resolve_reward(state, "chest", player)
      assert.are.equal(chestRows[roll], chest.row)
      pickups.set_roll(state, "bottle", roll)
      local bottle = pickups.resolve_reward(state, "bottle", player)
      assert.are.equal(bottleRows[roll], bottle.row)
    end
    pickups.set_roll(state, "chest", 1)
    assert.are.same({ row = 2, beri = 300 }, pickups.resolve_reward(state, "chest", player))
    pickups.set_roll(state, "bottle", 1)
    assert.are.same({ row = 11, beri = 50 }, pickups.resolve_reward(state, "bottle", player))
    pickups.set_roll(state, "chest", 91)
    assert.are.same({ row = 9, xpQuarters = 150 }, pickups.resolve_reward(state, "chest", player))
    pickups.set_roll(state, "chest", 98)
    assert.are.same({ row = 10, xpQuarters = 300 }, pickups.resolve_reward(state, "chest", player))

    pickups.set_roll(state, "chest", nil)
    local reward = pickups.resolve_reward(state, "chest", player)
    assert.is_true(reward.row >= 2 and reward.row <= 10)
    pickups.set_roll(state, "chest", 67)
    state.random = function()
      error("fixed roll must not draw random")
    end
    assert.are.same({ row = 6, diamonds = 50 }, pickups.resolve_reward(state, "chest", player))
  end)

  it("完全同刻按账号稳定排序并随批次轮换", function()
    assert.are.equal("alpha", pickups.winner_by_batch({ "beta", "alpha", "beta" }, 1))
    assert.are.equal("beta", pickups.winner_by_batch({ "beta", "alpha" }, 2))
    assert.are.equal("alpha", pickups.winner_by_batch({ "beta", "alpha" }, 3))
    assert.are.equal("alpha", pickups.winner_by_batch({ "gamma", "beta", "alpha" }, 1))
    assert.are.equal("beta", pickups.winner_by_batch({ "gamma", "beta", "alpha" }, 2))
    assert.are.equal("gamma", pickups.winner_by_batch({ "gamma", "beta", "alpha" }, 3))
    assert.are.equal("alpha", pickups.winner_by_batch({ "gamma", "beta", "alpha" }, 4))
    assert.is_nil(pickups.winner_by_batch({}, 1))
  end)

  it("瓶盾与复活盾分别记录截止，shieldUntil 始终为最晚值", function()
    local combat = { shieldUntil = 10 }
    local bucket = continuous_effects.new()
    bucket.voyageId = "voyage-player"
    assert.are.equal(10, pickups.sync_shield(combat, bucket))
    assert.are.equal(10, bucket.shieldReviveUntil)
    assert.is_nil(bucket.shieldBottleUntil)

    assert.are.equal(15, pickups.grant_shield(combat, bucket, 5, 10))
    assert.are.equal(10, bucket.shieldReviveUntil)
    assert.are.equal(15, bucket.shieldBottleUntil)
    assert.is_true(continuous_effects.is_shielded(combat, 10))
    assert.is_true(continuous_effects.is_shielded(combat, 14.999))
    assert.is_false(continuous_effects.is_shielded(combat, 15))

    combat.shieldUntil = 12
    assert.are.equal(15, pickups.sync_shield(combat, bucket))
    assert.are.equal(12, bucket.shieldReviveUntil)
    assert.are.equal(15, bucket.shieldBottleUntil)
    combat.shieldUntil = 25
    assert.are.equal(25, pickups.sync_shield(combat, bucket))
    assert.are.equal(25, bucket.shieldReviveUntil)
    assert.are.equal(15, bucket.shieldBottleUntil)
    assert.are.equal(25, pickups.grant_shield(combat, bucket, 12, 10))
    assert.are.equal(25, bucket.shieldReviveUntil)
    assert.are.equal(22, bucket.shieldBottleUntil)
  end)

  it("加速与风暴刷新保留连续起点，并供速度积分使用", function()
    local combat = {}
    local bucket = continuous_effects.new()
    bucket.voyageId = "voyage-player"
    assert.are.equal(9, pickups.grant_boost(combat, bucket, 4, 5))
    assert.are.equal(4, bucket.boostStartedAt)
    assert.are.equal(11, pickups.grant_boost(combat, bucket, 6, 5))
    assert.are.equal(4, bucket.boostStartedAt)
    assert.are.equal(17, pickups.grant_boost(combat, bucket, 12, 5))
    assert.are.equal(12, bucket.boostStartedAt)

    assert.are.equal(12, pickups.grant_storm(combat, bucket, 2, 10))
    assert.are.equal(2, bucket.stormStartedAt)
    assert.are.equal(15, pickups.grant_storm(combat, bucket, 5, 10))
    assert.are.equal(2, bucket.stormStartedAt)
    pickups.clear_storm(combat, bucket)
    assert.is_nil(combat.stormUntil)
    assert.is_nil(bucket.stormStartedAt)

    local active = session(1)
    active.combat = {}
    local activeBucket = continuous_effects.new()
    activeBucket.voyageId = active.voyageId
    pickups.grant_boost(active.combat, activeBucket, 10, 10)
    assert.is_near(1, continuous_effects.speed_factor_at(activeBucket, active.combat, active, 9, 5), 1e-12)
    assert.is_near(2, continuous_effects.speed_factor_at(activeBucket, active.combat, active, 10, 5), 1e-12)
    assert.is_near(2, continuous_effects.speed_factor_at(activeBucket, active.combat, active, 19.999, 5), 1e-12)
    assert.is_near(1, continuous_effects.speed_factor_at(activeBucket, active.combat, active, 20, 5), 1e-12)
  end)

  it("有效海域排除岛礁、港界与海面边界，新建瓶始终落在有效海面", function()
    local obstacles = pickup_sea.build(scene)
    assert.is_true(pickup_sea.valid_bottle_position(obstacles, { x = 0, z = 0 }, pickups.BOTTLE_RADIUS))
    assert.is_false(pickup_sea.valid_bottle_position(obstacles, scene.island.center, pickups.BOTTLE_RADIUS))
    assert.is_false(pickup_sea.valid_bottle_position(obstacles, scene.harbor.center, pickups.BOTTLE_RADIUS))
    assert.is_false(pickup_sea.valid_bottle_position(obstacles, { x = 299.9, z = 0 }, pickups.BOTTLE_RADIUS))
    assert.is_false(pickup_sea.valid_bottle_position(obstacles, { x = -300, z = 0 }, pickups.BOTTLE_RADIUS))
    assert.is_false(pickup_sea.valid_bottle_position(obstacles, { x = 0 / 0, z = 0 }, pickups.BOTTLE_RADIUS))

    local state = pickups.new({ idPrefix = "server:e", random = cycling_random() }, scene)
    local seen = {}
    for index = 1, 30 do
      local record = assert(pickups.spawn_bottle(state, index * 5))
      assert.is_true(pickup_sea.valid_bottle_position(
        state.obstacles, record.object.position, pickups.BOTTLE_RADIUS
      ))
      seen[record.object.position.x .. ":" .. record.object.position.z] = true
    end
    local count = 0
    for _ in pairs(seen) do
      count = count + 1
    end
    assert.is_true(count > 1)

    local blocked = {
      sea = scene.sea,
      islands = obstacles.islands,
      harbor = scene.harbor,
    }
    local random = cycling_random()
    local position = assert(pickup_sea.search(blocked, random, 1.5, function(point)
      return pickup_sea.valid_bottle_position(blocked, point, 0.5)
    end))
    assert.is_true(pickup_sea.valid_bottle_position(blocked, position, 0.5))
    assert.has_error(function()
      pickup_sea.search(blocked, function(low) return low - 1 end, 1.5, function() return true end)
    end)
  end)

  it("迷航只接受完整船体避开边界、岛港与其他舰船的首个备选落点", function()
    local state = pickups.new({ idPrefix = "server:f", random = cycling_random() }, scene)
    local others = { { x = 7, z = 0 } }
    assert.is_true(pickup_sea.valid_drift_position(state.obstacles, { x = 0, z = 0 }, others))
    assert.is_false(pickup_sea.valid_drift_position(state.obstacles, { x = 6, z = 0 }, others))
    assert.is_false(pickup_sea.valid_drift_position(state.obstacles, scene.island.center, others))
    assert.is_false(pickup_sea.valid_drift_position(state.obstacles, scene.harbor.center, others))
    assert.is_false(pickup_sea.valid_drift_position(state.obstacles, { x = 299, z = 0 }, others))

    state.driftCandidates = {
      { x = 150, z = 150 },
      { x = 187.5, z = 0 },
      { x = 6, z = 0 },
      { x = 0, z = 0 },
    }
    assert.are.same({ x = 0, y = 0, z = 0 }, pickups.drift_destination(state, others))
    state.driftCandidates = {}
    assert.is_nil(pickups.drift_destination(state, others))
    state.driftCandidates = { { x = 6, z = 0 } }
    assert.is_nil(pickups.drift_destination(state, others))

    state.driftCandidates = nil
    state.random = function(low) return low end
    local destination = assert(pickups.drift_destination(state, others))
    assert.is_true(pickup_sea.valid_drift_position(state.obstacles, destination, others))
  end)
end)
