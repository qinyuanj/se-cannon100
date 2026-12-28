-- 海岛宝箱与漂流瓶生命周期、奖励抽取和状态效果纯规则（零引擎依赖）。
-- 不变式：每只宝箱或漂流瓶在同一批次只发出一次奖励；旧批次、已消失目标与离场攻方不产生新奖励。
local growth = require("common.domain.growth")
local rewards = require("common.domain.rewards")
local pickup_sea = require("server.rules.pickup_sea")

local pickups = {}

local TIME_EPSILON = 1e-9

pickups.CHEST_RESPAWN_SECONDS = 180
pickups.BOTTLE_INTERVAL_SECONDS = 5
pickups.BOTTLE_LIMIT = 50
pickups.BOTTLE_RADIUS = 0.5
pickups.STORM_RAIN_SECONDS = 2

local function is_finite(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function copy_position(position, fallbackY)
  assert(type(position) == "table" and is_finite(position.x) and is_finite(position.z),
    "pickup position must have finite x and z")
  return {
    x = position.x,
    y = is_finite(position.y) and position.y or (fallbackY or 0),
    z = position.z,
  }
end

local function make_chest_object(state, siteIndex, position, batch)
  return {
    kind = "pickup",
    id = string.format("%s:chest:%d:%d", state.idPrefix, siteIndex, batch),
    item = "chest",
    batch = batch,
    position = copy_position(position),
  }
end

function pickups.new(options, scene)
  assert(type(options) == "table", "pickups options must be a table")
  assert(type(scene) == "table" and type(scene.sea) == "table", "scene required for pickups")
  local prefix = options.idPrefix
  assert(type(prefix) == "string" and #prefix > 0 and #prefix <= 64,
    "pickups.idPrefix must be a non-empty short string")
  local random = options.random
  if random == nil then
    random = math.random
  end
  assert(type(random) == "function", "pickups.random must be a function")

  local obstacles = pickup_sea.build(scene)
  assert(#obstacles.chests > 0, "scene requires at least one island chest")
  local state = {
    scene = scene,
    obstacles = obstacles,
    idPrefix = prefix,
    random = random,
    sites = {},
    bottles = {},
    bottleCount = 0,
    bottleSeq = 0,
    nextBottleAt = nil,
    started = false,
    rolls = { chest = nil, bottle = nil },
    driftCandidates = nil,
  }
  for index, position in ipairs(obstacles.chests) do
    local sitePosition = copy_position(position)
    state.sites[index] = {
      index = index,
      position = sitePosition,
      batch = 1,
      object = make_chest_object(state, index, sitePosition, 1),
      active = true,
      respawnAt = nil,
      activeFrom = nil,
      publishedPosition = nil,
    }
  end
  return state
end

-- 首帧启动漂流瓶刷新时钟；宝箱与瓶对象由战斗层发布到区域后回填同一对象引用。
function pickups.start(state, frame)
  if state.started then
    return false
  end
  state.started = true
  state.nextBottleAt = frame.start + pickups.BOTTLE_INTERVAL_SECONDS
  return true
end

function pickups.sync_frame_chests(state, frame)
  local chests = {}
  local activeFrom = {}
  for _, site in ipairs(state.sites) do
    if site.active then
      chests[#chests + 1] = site.object
      if site.activeFrom then
        activeFrom[site.object.id] = site.activeFrom
      end
    end
  end
  table.sort(chests, function(first, second)
    return first.id < second.id
  end)
  frame.chests = chests
  frame.chestActiveFrom = activeFrom
end

local function find_chest_site(state, object)
  if type(object) ~= "table" then
    return nil
  end
  for _, site in ipairs(state.sites) do
    if site.active and site.object.id == object.id and site.object.batch == object.batch then
      return site
    end
  end
  return nil
end

function pickups.chest_active(state, object)
  return find_chest_site(state, object) ~= nil
end

function pickups.claim_chest(state, object, time)
  local site = find_chest_site(state, object)
  if not site then
    return nil
  end
  site.active = false
  site.respawnAt = time + pickups.CHEST_RESPAWN_SECONDS
  return site
end

function pickups.next_chest_respawn(state)
  local bestTime, bestSite
  for _, site in ipairs(state.sites) do
    local deadline = site.respawnAt
    if deadline and (not bestTime or deadline < bestTime - TIME_EPSILON
      or (math.abs(deadline - bestTime) <= TIME_EPSILON and site.index < bestSite.index)) then
      bestTime, bestSite = deadline, site
    end
  end
  return bestTime, bestSite
end

function pickups.respawn_chest(state, site, time)
  local batch = site.batch + 1
  site.batch = batch
  site.object = make_chest_object(state, site.index, site.position, batch)
  site.active = true
  site.respawnAt = nil
  site.activeFrom = time
  return site
end

local function register_bottle(state, position, time)
  local batch = state.bottleSeq + 1
  state.bottleSeq = batch
  local object = {
    kind = "pickup",
    id = string.format("%s:bottle:%d", state.idPrefix, batch),
    item = "bottle",
    batch = batch,
    position = copy_position(position, state.obstacles.sea.y or 0),
  }
  local record = {
    object = object,
    spawnTime = time,
    publishedPosition = nil,
  }
  state.bottles[object.id] = record
  state.bottleCount = state.bottleCount + 1
  return record
end

function pickups.spawn_bottle(state, time)
  if state.bottleCount >= pickups.BOTTLE_LIMIT then
    state.nextBottleAt = nil
    return nil
  end
  local radius = pickups.BOTTLE_RADIUS
  local inset = radius + pickup_sea.HARBOR_BUFFER
  local position = pickup_sea.search(
    state.obstacles,
    state.random,
    inset,
    function(candidate)
      return pickup_sea.valid_bottle_position(state.obstacles, candidate, radius)
    end
  )
  if not position then
    state.nextBottleAt = time + pickups.BOTTLE_INTERVAL_SECONDS
    return nil
  end
  local record = register_bottle(state, position, time)
  if state.bottleCount >= pickups.BOTTLE_LIMIT then
    state.nextBottleAt = nil
  else
    state.nextBottleAt = time + pickups.BOTTLE_INTERVAL_SECONDS
  end
  return record
end

function pickups.bottle_active(state, object)
  if type(object) ~= "table" then
    return false
  end
  local record = state.bottles[object.id]
  return record ~= nil and record.object == object
end

function pickups.claim_bottle(state, object, time)
  if not pickups.bottle_active(state, object) then
    return nil
  end
  local record = state.bottles[object.id]
  state.bottles[object.id] = nil
  state.bottleCount = math.max(0, state.bottleCount - 1)
  if state.nextBottleAt == nil then
    state.nextBottleAt = time + pickups.BOTTLE_INTERVAL_SECONDS
  end
  return record
end

function pickups.set_roll(state, pool, roll)
  assert(pool == "chest" or pool == "bottle", "invalid pickup pool")
  if roll == nil then
    state.rolls[pool] = nil
    return
  end
  assert(math.type(roll) == "integer" and roll >= 1 and roll <= 100,
    "pickup roll must be an integer in 1..100")
  state.rolls[pool] = roll
end

local function session_level(session)
  local growthState = session and session.combat and session.combat.growth
  local level = growthState and growthState.level
  if math.type(level) == "integer" and level >= 1 and level <= growth.MAX_LEVEL then
    return level
  end
  return 1
end

function pickups.resolve_reward(state, pool, session)
  local level = session_level(session)
  local roll = state.rolls[pool]
  if roll == nil then
    roll = state.random(1, 100)
  end
  assert(math.type(roll) == "integer" and roll >= 1 and roll <= 100,
    "pickup roll must be an integer in 1..100")
  return assert(rewards.resolve(pool, roll, level), "invalid pickup reward")
end

-- 完全同刻接触：按账号稳定排序后随刷新批次轮换优先方。
function pickups.winner_by_batch(accountKeys, batch)
  local seen, ordered = {}, {}
  for index = 1, #accountKeys do
    local key = accountKeys[index]
    if key ~= nil and not seen[key] then
      seen[key] = true
      ordered[#ordered + 1] = key
    end
  end
  table.sort(ordered)
  if #ordered == 0 then
    return nil
  end
  local offset = math.max(0, (math.tointeger(batch) or 1) - 1)
  return ordered[(offset % #ordered) + 1]
end

local function same_deadline(first, second)
  if first == nil or second == nil then
    return first == nil and second == nil
  end
  return math.abs(first - second) <= TIME_EPSILON
end

local function max_deadline(first, second)
  if first == nil then
    return second
  end
  if second == nil then
    return first
  end
  return second > first and second or first
end

-- shieldUntil 是最终最晚护盾；瓶盾与复活/外部写入的护盾截止分别保存在 bucket 与 combat。
function pickups.sync_shield(combat, bucket)
  local current = combat.shieldUntil
  if not bucket.shieldTracked then
    bucket.shieldTracked = true
    bucket.shieldReviveUntil = current
    bucket.lastShieldUntil = current
  elseif not same_deadline(current, bucket.lastShieldUntil) then
    bucket.shieldReviveUntil = current
  end
  local final = max_deadline(bucket.shieldReviveUntil, bucket.shieldBottleUntil)
  combat.shieldUntil = final
  bucket.lastShieldUntil = final
  return final
end

function pickups.grant_shield(combat, bucket, at, duration)
  bucket.shieldBottleUntil = max_deadline(bucket.shieldBottleUntil, at + duration)
  return pickups.sync_shield(combat, bucket)
end

function pickups.grant_boost(combat, bucket, at, duration)
  local previous = combat.boostUntil
  if not previous or previous <= at + TIME_EPSILON then
    bucket.boostStartedAt = at
  end
  combat.boostUntil = max_deadline(previous, at + duration)
  return combat.boostUntil
end

function pickups.grant_seal(combat, at, duration)
  combat.sealedUntil = max_deadline(combat.sealedUntil, at + duration)
  return combat.sealedUntil
end

function pickups.grant_rain(combat, at, duration)
  combat.rainUntil = max_deadline(combat.rainUntil, at + duration)
  return combat.rainUntil
end

function pickups.grant_storm(combat, bucket, at, duration)
  local previous = combat.stormUntil
  if not previous or previous <= at + TIME_EPSILON then
    bucket.stormStartedAt = at
  end
  combat.stormUntil = max_deadline(previous, at + duration)
  return combat.stormUntil
end

function pickups.clear_storm(combat, bucket)
  combat.stormUntil = nil
  if bucket then
    bucket.stormStartedAt = nil
  end
end

function pickups.grant_heal(combat, percent, maxHp)
  if combat.hp == nil or combat.hp <= 0 then
    return combat.hp
  end
  local cap = maxHp or combat.maxHp
  if not cap or cap <= 0 then
    return combat.hp
  end
  combat.hp = math.min(cap, combat.hp + cap * (percent or 0) / 100)
  return combat.hp
end

-- state.driftCandidates 非 nil 时只验证给定备选顺序，空表即无可用落点。
function pickups.drift_destination(state, others, reach)
  reach = reach or pickup_sea.HULL_RADIUS
  local seaY = is_finite(state.obstacles.sea.y) and state.obstacles.sea.y or 0
  local function accept(candidate)
    return pickup_sea.valid_drift_position(state.obstacles, candidate, others, reach)
  end
  if state.driftCandidates ~= nil then
    assert(type(state.driftCandidates) == "table", "driftCandidates must be a list")
    for _, candidate in ipairs(state.driftCandidates) do
      if accept(candidate) then
        return { x = candidate.x, y = seaY, z = candidate.z }
      end
    end
    return nil
  end
  local inset = reach + pickup_sea.SHIP_BUFFER / 2
  return pickup_sea.search(state.obstacles, state.random, inset, accept)
end

return pickups
