local ballistics = require("common.domain.ballistics")
local combat_protocol = require("common.protocol.combat_protocol")
local growth = require("common.domain.growth")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")
local geometry = require("server.rules.combat_geometry")
local ship_grid = require("server.rules.ship_grid")
local area = require("server.rules.area_sync")
local projectile = require("server.rules.projectile")
local continuous_effects = require("server.rules.continuous_effects")
local ram_rules = require("server.rules.ram")
local pickups = require("server.rules.pickups")

local battle = {}
local sprint = ship_stats.resolve({}).sprint
local BOTTLE_RADIUS = pickups.BOTTLE_RADIUS

local TIME_EPSILON = 1e-9
local EFFECT_ORDER_STRIDE = 1000000
local EVENT_RANK = {
  boundary = 1,
  repair_action = 2,
  repair_tick = 3,
  harbor_repair = 4,
  chain_expire = 5,
  ignite_tick = 6,
  chest_respawn = 7,
  bottle_spawn = 8,
  shot = 9,
  ram = 10,
  bottle_pickup = 11,
}

local function deny(reason, deadline)
  return { accepted = false, reason = reason, cooldownUntil = deadline }
end

local function ensure_private_state(state)
  if not state.effects then
    state.effects = { byAccount = {} }
  elseif not state.effects.byAccount then
    state.effects.byAccount = {}
  end
  state.ramContacts = state.ramContacts or {}
end

local function effect_bucket(state, session)
  ensure_private_state(state)
  local current = state.effects.byAccount[session.accountKey]
  if not current or current.voyageId ~= session.voyageId then
    current = continuous_effects.new()
    current.voyageId = session.voyageId
    current.manageCombatFields = false
    state.effects.byAccount[session.accountKey] = current
  end
  return current
end

local function copy_position(position)
  return { x = position.x, y = position.y, z = position.z }
end

local function same_position(first, second)
  return first ~= nil and second ~= nil
    and first.x == second.x and first.y == second.y and first.z == second.z
end

local function heap_push(heap, item, less)
  local index = #heap + 1
  heap[index] = item
  while index > 1 do
    local parent = index // 2
    if not less(heap[index], heap[parent]) then
      return
    end
    heap[index], heap[parent] = heap[parent], heap[index]
    index = parent
  end
end

local function heap_pop(heap, less)
  local top = heap[1]
  local last = table.remove(heap)
  local size = #heap
  if size > 0 then
    heap[1] = last
    local index = 1
    while true do
      local left = index * 2
      if left > size then
        break
      end
      local smallest = left
      local right = left + 1
      if right <= size and less(heap[right], heap[left]) then
        smallest = right
      end
      if not less(heap[smallest], heap[index]) then
        break
      end
      heap[index], heap[smallest] = heap[smallest], heap[index]
      index = smallest
    end
  end
  return top
end

function battle.new(options)
  local state = {
    scene = options.scene,
    sweep = options.sweep,
    nearTerrain = options.nearTerrain,
    sequence = 0,
    previous = {},
    lastTime = nil,
    layouts = {},
    effects = { byAccount = {} },
    ramContacts = {},
  }
  if options.pickups then
    state.pickups = pickups.new(options.pickups, options.scene)
  end
  return state
end

function battle.speed_multiplier(first, second, third)
  local state, session, now
  if type(third) == "number" then
    state, session, now = first, second, third
  else
    session, now = first, second
  end
  local combat = session.combat or {}
  local bucket
  if state and state.effects and state.effects.byAccount then
    local candidate = state.effects.byAccount[session.accountKey]
    if candidate and candidate.voyageId == session.voyageId then
      bucket = candidate
    end
  end
  return continuous_effects.speed_multiplier(bucket, combat, now)
end

function battle.is_stunned(session, now)
  local combat = session.combat or {}
  return combat.stunnedUntil ~= nil and now < combat.stunnedUntil
end

local function sync_effect_fields(session, bucket)
  local combat = session.combat
  if bucket.manageCombatFields or combat.chainStacks ~= nil or combat.igniteStacks ~= nil then
    bucket.manageCombatFields = true
    combat.chainStacks = continuous_effects.chain_stacks(bucket)
    combat.igniteStacks = continuous_effects.ignite_stacks(bucket)
  end
end

local function clear_harbor_effects(ship)
  local bucket = ship.effects
  continuous_effects.clear_damage(bucket)
  pickups.clear_storm(ship.session.combat, bucket)
  sync_effect_fields(ship.session, bucket)
end

local function accept_repair(state, session, now)
  local combat = session.combat
  if combat_protocol.is_sunk(combat) then
    return deny("dead")
  end
  local ship = ship_stats.resolve(combat)
  local repair = ship.repair
  if not repair then
    return deny("repair_locked")
  end
  if combat.sealedUntil and now < combat.sealedUntil then
    return deny("sealed")
  end
  local deadline = combat.cooldowns and combat.cooldowns.repair
  if deadline and now < deadline then
    return deny("cooldown", deadline)
  end

  local bucket = effect_bucket(state, session)
  local removed = continuous_effects.clear_damage(bucket)
  local maxHp = combat.maxHp or ship.maxHp
  if combat.hp > 0 then
    combat.hp = math.min(maxHp, combat.hp + repair.heal)
  end
  local cooldownUntil = now + repair.cooldown
  combat.cooldowns = combat.cooldowns or {}
  combat.cooldowns.repair = cooldownUntil
  local repairTicks = math.max(0, (repair.ticks or 10) - 1)
  local repairUntil = now + repairTicks
  combat.repairUntil = repairUntil
  if repairTicks > 0 then
    continuous_effects.start_repair(bucket, now, repair.heal, repairTicks)
  else
    bucket.repair = nil
  end
  sync_effect_fields(session, bucket)
  return {
    accepted = true,
    cooldownUntil = cooldownUntil,
    repairUntil = repairUntil,
    hp = combat.hp,
    clearedChainStacks = removed.chain,
    clearedIgniteStacks = removed.ignite,
  }
end

function battle.ship_action(first, second, third, fourth)
  local state, session, intent, now
  if fourth ~= nil then
    state, session, intent, now = first, second, third, fourth
  else
    session, intent, now = first, second, third
  end
  local combat = session.combat
  if combat_protocol.is_sunk(combat) then
    return deny("dead")
  end
  if intent.action == "select_ammo" then
    for _, id in ipairs(combat.ownedAmmo or {}) do
      if id == intent.ammoId then
        return { accepted = true, ammoId = id }
      end
    end
    return deny("ammo_locked")
  end
  if intent.action == "repair" then
    if not state then
      return deny("repair_requires_advance")
    end
    return accept_repair(state, session, now)
  end
  if intent.action ~= "sprint" then
    return deny("invalid_action")
  end
  if combat.sealedUntil and now < combat.sealedUntil then
    return deny("sealed")
  end
  local deadline = combat.cooldowns and combat.cooldowns.sprint
  if deadline and now < deadline then
    return deny("cooldown", deadline)
  end
  return {
    accepted = true,
    sprintUntil = now + sprint.duration,
    cooldownUntil = now + sprint.cooldown,
  }
end

function battle.fire(state, session, intent, now)
  local combat = session.combat
  if combat_protocol.is_sunk(combat) then
    return deny("dead")
  end
  if geometry.in_harbor(state.scene, session.shipPosition) then
    return deny("in_harbor")
  end
  if combat.sealedUntil and now < combat.sealedUntil then
    return deny("sealed")
  end
  local cooldownDeadline = combat.cooldowns and combat.cooldowns[intent.weapon]
  if cooldownDeadline and now < cooldownDeadline then
    return deny("cooldown", cooldownDeadline)
  end

  local ship = ship_stats.resolve(combat)
  local pose = {
    accountKey = session.accountKey,
    entryId = session.entryId,
    voyageId = session.voyageId,
    position = session.shipPosition,
    headingDeg = session.shipHeadingDeg,
  }
  if intent.weapon == "cannon" and intent.target
    and not projectile.valid_target(state.scene, intent.target) then
    return deny("invalid_target")
  end
  local id = session.runId .. ":salvo:" .. (state.sequence + 1)
  local shot, reason = ballistics.project(ship, pose, intent, now, id)
  if not shot then
    return deny(reason)
  end
  if shot.requestedDistance > shot.range then
    return deny("out_of_range")
  end
  state.sequence = state.sequence + 1
  shot.sequence = state.sequence
  return { accepted = true, cooldownUntil = shot.readyAt, salvo = shot.salvo, shot = shot }
end

local function resolved_max_hp(combat)
  if combat.maxHp then
    return combat.maxHp
  end
  return ship_stats.resolve(combat).maxHp
end

local function heal_ship(ship, amount)
  local combat = ship.session.combat
  if combat_protocol.is_sunk(combat) then
    return
  end
  combat.hp = math.min(resolved_max_hp(combat), combat.hp + amount)
end

local function snapshot_combat(combat)
  return {
    hp = combat.hp,
    maxHp = combat.maxHp,
    chainStacks = combat.chainStacks,
    igniteStacks = combat.igniteStacks,
    stunnedUntil = combat.stunnedUntil,
    repairUntil = combat.repairUntil,
    sprintUntil = combat.sprintUntil,
    shieldUntil = combat.shieldUntil,
    boostUntil = combat.boostUntil,
    stormUntil = combat.stormUntil,
    sealedUntil = combat.sealedUntil,
    rainUntil = combat.rainUntil,
    cooldownRam = combat.cooldowns and combat.cooldowns.ram,
    cooldownRepair = combat.cooldowns and combat.cooldowns.repair,
    deathId = combat.death and combat.death.id,
  }
end

local function numbers_differ(first, second)
  if first == second then
    return false
  end
  if type(first) == "number" and type(second) == "number" then
    return math.abs(first - second) > 1e-12
  end
  return true
end

local function combat_changed(initial, combat)
  if numbers_differ(initial.hp, combat.hp)
    or numbers_differ(initial.maxHp, combat.maxHp)
    or numbers_differ(initial.chainStacks, combat.chainStacks)
    or numbers_differ(initial.igniteStacks, combat.igniteStacks)
    or numbers_differ(initial.stunnedUntil, combat.stunnedUntil)
    or numbers_differ(initial.repairUntil, combat.repairUntil)
    or numbers_differ(initial.sprintUntil, combat.sprintUntil)
    or numbers_differ(initial.shieldUntil, combat.shieldUntil)
    or numbers_differ(initial.boostUntil, combat.boostUntil)
    or numbers_differ(initial.stormUntil, combat.stormUntil)
    or numbers_differ(initial.sealedUntil, combat.sealedUntil)
    or numbers_differ(initial.rainUntil, combat.rainUntil)
    or numbers_differ(initial.cooldownRam, combat.cooldowns and combat.cooldowns.ram)
    or numbers_differ(initial.cooldownRepair, combat.cooldowns and combat.cooldowns.repair)
    or initial.deathId ~= (combat.death and combat.death.id) then
    return true
  end
  return false
end

local function publish_record(field, record)
  if not area.publish(field, record.object) then
    return nil
  end
  local stored = field.objects[record.object.id]
  record.object = stored
  record.publishedPosition = copy_position(stored.position)
  return stored
end

-- 探针可直接改动瓶对象坐标；这里把新坐标重新发布，保证物理与区域同步读取同一份位置。
local function sync_bottle_positions(field, state)
  for _, record in pairs(state.bottles) do
    if not same_position(record.publishedPosition, record.object.position) then
      publish_record(field, record)
    end
  end
end

local function collect_frame_chests(frame, field, state)
  if not state.pickups then
    for _, object in pairs(field.objects) do
      if object.kind == "pickup" and object.item == "chest" then
        frame.chests[#frame.chests + 1] = object
      end
    end
    table.sort(frame.chests, function(first, second)
      return first.id < second.id
    end)
    return
  end
  sync_bottle_positions(field, state.pickups)
  if pickups.start(state.pickups, frame) then
    for _, site in ipairs(state.pickups.sites) do
      publish_record(field, site)
    end
  end
  pickups.sync_frame_chests(state.pickups, frame)
end

local function remove_frame_chest(frame, object)
  for index = #frame.chests, 1, -1 do
    local current = frame.chests[index]
    if current.id == object.id then
      table.remove(frame.chests, index)
    end
  end
  if frame.chestActiveFrom then
    frame.chestActiveFrom[object.id] = nil
  end
end

local function add_frame_chest(frame, object, activeFrom)
  frame.chests[#frame.chests + 1] = object
  table.sort(frame.chests, function(first, second)
    return first.id < second.id
  end)
  if frame.chestActiveFrom and activeFrom then
    frame.chestActiveFrom[object.id] = activeFrom
  end
end

local function frame_ratio(frame, time)
  local elapsed = frame.now - frame.start
  if elapsed <= TIME_EPSILON then
    return 1
  end
  return math.max(0, math.min(1, (time - frame.start) / elapsed))
end

local function ratio_time(frame, ratio)
  return frame.start + (frame.now - frame.start) * ratio
end

local function original_pose(ship, ratio)
  return geometry.interpolate_pose(ship.from, ship.to, ratio)
end

local function runtime_pose(ship, ratio)
  if ship.driftPose and ship.driftRatio and ratio >= ship.driftRatio - TIME_EPSILON then
    return ship.driftPose
  end
  return original_pose(ship, ratio)
end

local function schedule_harbor_repair(frame, ship, enter, leave, since, out)
  if not enter then
    return nil
  end
  local dt = frame.now - frame.start
  if enter > 0 or not since then
    since = frame.start + dt * enter
  end
  local untilTime = frame.start + dt * leave
  local ticks = math.floor(untilTime - since + 1e-6)
  if ticks > 0 then
    out[#out + 1] = {
      time = untilTime,
      repair = ticks,
      target = ship,
      kind = "harbor_repair",
      order = ship.index,
    }
  end
  if leave == 1 then
    return since + ticks
  end
  return nil
end

local function add_ship(frame, previous, session, harborEntries, harborRepairs)
  local initialCombat = snapshot_combat(session.combat)
  local pose = { position = session.shipPosition, headingDeg = session.shipHeadingDeg }
  local from = previous and previous.pose or pose
  local a, b = from.position, pose.position
  local hull = ship_stats.hull(session.combat.hullTier, session.combat.streak)
  local ship = {
    index = #frame.ships + 1,
    session = session,
    hull = hull,
    from = from,
    to = pose,
    initialHp = session.combat.hp,
    initialCombat = initialCombat,
    effects = effect_bucket(frame.state, session),
    minX = math.min(a.x, b.x),
    maxX = math.max(a.x, b.x),
    minY = math.min(a.y, b.y) - hull.size.y / 2,
    maxY = math.max(a.y, b.y) + hull.size.y / 2,
    minZ = math.min(a.z, b.z),
    maxZ = math.max(a.z, b.z),
    generation = 0,
    drifted = false,
  }
  frame.ships[#frame.ships + 1] = ship
  if frame.state.pickups then
    pickups.sync_shield(session.combat, ship.effects)
  end

  local enter, leave = geometry.harbor_interval(frame.scene, a, b)
  if enter then
    local dt = frame.now - frame.start
    harborEntries[#harborEntries + 1] = {
      time = frame.start + dt * enter,
      ratio = enter,
      exitRatio = leave,
      target = ship,
      kind = "boundary",
      order = ship.index,
    }
  end
  return {
    pose = pose,
    leftHarbor = enter == 0 and leave < 1,
    repairSince = schedule_harbor_repair(
      frame, ship, enter, leave, previous and previous.repairSince, harborRepairs
    ),
  }
end

local function shot_state_less(first, second)
  local a, b = first.event, second.event
  if math.abs(a.time - b.time) > TIME_EPSILON then
    return a.time < b.time
  end
  local firstSequence = a.shot.sequence or 0
  local secondSequence = b.shot.sequence or 0
  if firstSequence ~= secondSequence then
    return firstSequence < secondSequence
  end
  if a.shot.salvo.id ~= b.shot.salvo.id then
    return a.shot.salvo.id < b.shot.salvo.id
  end
  return a.index < b.index
end

local function ram_candidate_less(first, second)
  if math.abs(first.time - second.time) > TIME_EPSILON then
    return first.time < second.time
  end
  return first.pairOrder < second.pairOrder
end

local function bottle_candidate_less(first, second)
  if math.abs(first.time - second.time) > TIME_EPSILON then
    return first.time < second.time
  end
  if first.object.batch ~= second.object.batch then
    return first.object.batch < second.object.batch
  end
  return first.ship.index < second.ship.index
end

local function swept_bottle_ratio(ship, position, radius)
  local driftRatio = ship.driftRatio
  if not ship.driftPose or not driftRatio then
    return geometry.hull_contact(position, position, ship.from, ship.to, ship.hull.size, radius)
  end
  if driftRatio > TIME_EPSILON then
    local atDrift = original_pose(ship, driftRatio)
    local first = geometry.hull_contact(position, position, ship.from, atDrift, ship.hull.size, radius)
    if first then
      return first * driftRatio
    end
  end
  if geometry.hull_distance_squared(position, ship.driftPose, ship.hull.size)
      <= radius * radius + TIME_EPSILON then
    return driftRatio
  end
  return nil
end

local function bottle_contact_time(frame, ship, object, notBefore)
  local ratio = swept_bottle_ratio(ship, object.position, BOTTLE_RADIUS)
  if not ratio then
    return nil
  end
  local contactTime = ratio_time(frame, ratio)
  if notBefore and contactTime < notBefore - TIME_EPSILON then
    local spawnRatio = frame_ratio(frame, notBefore)
    local pose = runtime_pose(ship, spawnRatio)
    if geometry.hull_distance_squared(object.position, pose, ship.hull.size)
      <= BOTTLE_RADIUS * BOTTLE_RADIUS + TIME_EPSILON then
      return notBefore, spawnRatio
    end
    return nil
  end
  if contactTime < frame.start - TIME_EPSILON or contactTime > frame.now + TIME_EPSILON then
    return nil
  end
  return contactTime, ratio
end

local function schedule_bottle_candidate(frame, heap, ship, record, notBefore)
  local state = frame.state.pickups
  if not state or combat_protocol.is_sunk(ship.session.combat) then
    return
  end
  if not pickups.bottle_active(state, record.object) then
    return
  end
  local time, ratio = bottle_contact_time(frame, ship, record.object, notBefore)
  if time then
    heap_push(heap, {
      time = time,
      ratio = ratio,
      kind = "bottle_pickup",
      order = ship.index,
      ship = ship,
      object = record.object,
      bottleId = record.object.id,
      generation = ship.generation,
    }, bottle_candidate_less)
  end
end

local function ram_contact_between(firstShip, secondShip)
  local cuts = { 0, 1 }
  if firstShip.driftRatio then
    cuts[#cuts + 1] = firstShip.driftRatio
  end
  if secondShip.driftRatio then
    cuts[#cuts + 1] = secondShip.driftRatio
  end
  table.sort(cuts)
  local unique = {}
  for _, value in ipairs(cuts) do
    if #unique == 0 or math.abs(value - unique[#unique]) > TIME_EPSILON then
      unique[#unique + 1] = value
    end
  end
  for index = 1, #unique - 1 do
    local fromRatio, toRatio = unique[index], unique[index + 1]
    if toRatio > fromRatio + TIME_EPSILON then
      local firstStart, firstEnd, secondStart, secondEnd
      if firstShip.driftPose and fromRatio >= firstShip.driftRatio - TIME_EPSILON then
        firstStart, firstEnd = firstShip.driftPose, firstShip.driftPose
      else
        firstStart, firstEnd = original_pose(firstShip, fromRatio), original_pose(firstShip, toRatio)
      end
      if secondShip.driftPose and fromRatio >= secondShip.driftRatio - TIME_EPSILON then
        secondStart, secondEnd = secondShip.driftPose, secondShip.driftPose
      else
        secondStart, secondEnd = original_pose(secondShip, fromRatio), original_pose(secondShip, toRatio)
      end
      local localRatio = ram_rules.first_contact_ratio(
        firstStart, firstEnd, secondStart, secondEnd, firstShip.hull.radius + secondShip.hull.radius
      )
      if localRatio then
        local ratio = fromRatio + (toRatio - fromRatio) * localRatio
        return ratio,
          ram_rules.interpolate_pose(firstStart, firstEnd, localRatio),
          ram_rules.interpolate_pose(secondStart, secondEnd, localRatio)
      end
    end
  end
  return nil
end

local function schedule_ram_pair(state, frame, heap, ramProcessed, first, second)
  local key = first.session.voyageId .. "\0" .. second.session.voyageId
  if first.session.voyageId > second.session.voyageId then
    key = second.session.voyageId .. "\0" .. first.session.voyageId
  end
  if ramProcessed[key] or combat_protocol.is_sunk(first.session.combat)
    or combat_protocol.is_sunk(second.session.combat) then
    return
  end
  local clearSquared = ram_rules.clear_distance_squared(first.hull.radius, second.hull.radius)
  local startDistance = ram_rules.pose_distance_squared(first.from, second.from)
  local latch = state.ramContacts[key]
  if latch and startDistance > clearSquared then
    state.ramContacts[key] = nil
    latch = nil
  end
  if latch then
    return
  end
  local ratio, firstPose, secondPose = ram_contact_between(first, second)
  if not ratio then
    return
  end
  local time = ratio_time(frame, ratio)
  if time < frame.start - TIME_EPSILON or time > frame.now + TIME_EPSILON then
    return
  end
  heap_push(heap, {
    time = time,
    ratio = ratio,
    kind = "ram",
    first = first,
    second = second,
    key = key,
    pairOrder = first.index * 100000 + second.index,
    firstGeneration = first.generation,
    secondGeneration = second.generation,
    firstPose = firstPose,
    secondPose = secondPose,
  }, ram_candidate_less)
end

local function sink_ship(frame, ship, time, attribution, eventOrder)
  local session = ship.session
  local combat = session.combat
  if combat.death then
    return combat.death.id
  end
  combat.hp = 0
  local level = combat.growth and combat.growth.level or 1
  local deathId = session.voyageId .. ":death"
  combat.death = { id = deathId, reviveAt = time + growth.revive_delay_seconds(level) }
  continuous_effects.clear_all(ship.effects)
  ship.nextEffect = nil
  local record = {
    victim = session,
    attacker = attribution and attribution.attacker or nil,
    attackerEntryId = attribution and attribution.attackerEntryId or nil,
    attackerVoyageId = attribution and attribution.attackerVoyageId or nil,
    salvoId = attribution and attribution.salvoId or nil,
    shotIndex = attribution and attribution.shotIndex or nil,
    time = time,
    cause = attribution and attribution.cause or "projectile",
    eventOrder = eventOrder,
  }
  if attribution and attribution.selfInflicted then
    record.selfInflicted = true
  end
  frame.sunk[#frame.sunk + 1] = record
  return deathId
end

local function shot_source(shot, shotIndex)
  return {
    accountKey = shot.accountKey,
    entryId = shot.entryId,
    voyageId = shot.salvo.voyageId,
    salvoId = shot.salvo.id,
    shotIndex = shotIndex,
    weapon = shot.weapon,
    ammo = shot.ammo,
  }
end

local function candidate_before(first, second)
  if first.time < second.time - TIME_EPSILON then
    return true
  end
  if second.time < first.time - TIME_EPSILON then
    return false
  end
  local firstRank, secondRank = EVENT_RANK[first.kind], EVENT_RANK[second.kind]
  if firstRank ~= secondRank then
    return firstRank < secondRank
  end
  return (first.order or 0) < (second.order or 0)
end

-- 每船只排入本步最早的持续事件。入港、损管或沉没使旧候选失效，出堆时按引用核对。
local function schedule_effect(frame, ship)
  local bucket = ship.effects
  local earliest
  local function consider(time, kind, order, layer)
    if not time or time > frame.now + TIME_EPSILON then return end
    local candidate = { time = time, kind = kind, order = order, target = ship, layer = layer }
    if not earliest or candidate_before(candidate, earliest) then earliest = candidate end
  end
  local tickTime, layer = continuous_effects.next_ignite_tick(bucket)
  consider(continuous_effects.next_repair_tick(bucket), "repair_tick", ship.index)
  local order = ship.index * EFFECT_ORDER_STRIDE
  consider(continuous_effects.next_chain_expiry(bucket), "chain_expire", order)
  if layer then consider(tickTime, "ignite_tick", order + layer.order, layer) end
  ship.nextEffect = earliest
  if earliest then heap_push(frame.effectHeap, earliest, candidate_before) end
end

local function apply_projectile_effect(frame, ship, event)
  local combat = ship.session.combat
  if combat_protocol.is_sunk(combat) then
    return
  end
  local bucket = ship.effects
  local added
  if event.shot.ammo == "chain" then
    added = continuous_effects.add_chain(bucket, shot_source(event.shot, event.index), event.time)
  elseif event.shot.ammo == "incendiary" then
    local tickDamage = weapons.ignite_tick_damage(event.shot.skinKey)
    added = continuous_effects.add_ignite(bucket, shot_source(event.shot, event.index), event.time, tickDamage)
  end
  if added then
    bucket.manageCombatFields = true
    sync_effect_fields(ship.session, bucket)
    schedule_effect(frame, ship)
  end
end

local function projectile_damage(frame, event, ship, eventOrder)
  local session = ship.session
  local combat = session.combat
  local shot = event.shot
  if session.accountKey == shot.accountKey or combat_protocol.is_sunk(combat) then
    return nil
  end
  local pose = runtime_pose(ship, event.ratio)
  if ship ~= event.target
    and geometry.hull_distance_squared(event.position, pose, ship.hull.size) > shot.radius ^ 2 then
    return nil
  end
  if geometry.in_harbor(frame.scene, pose.position) then
    return nil, "gate"
  end
  if continuous_effects.is_shielded(combat, event.time) then
    return nil, "shield"
  end

  combat.hp = math.max(0, combat.hp - shot.damage)
  if combat.hp == 0 then
    sink_ship(frame, ship, event.time, {
      attacker = shot.accountKey,
      attackerEntryId = shot.entryId,
      attackerVoyageId = shot.salvo.voyageId,
      salvoId = shot.salvo.id,
      shotIndex = event.index,
      cause = "projectile",
    }, eventOrder)
  else
    apply_projectile_effect(frame, ship, event)
  end
  return {
    targetVoyageId = session.voyageId,
    hp = combat.hp,
    deathId = combat.death and combat.death.id,
  }
end

local function resolve_projectile(frame, event, eventOrder)
  local explosive = event.kind == "ship"
    or (event.shot.weapon == "cannon" and event.kind ~= "gate" and event.kind ~= "boundary")
  event.radius = explosive and event.shot.radius or 0
  event.victims = {}
  local shielded, harborBlocked = {}, false
  if explosive then
    local point = event.position
    local nearby = ship_grid.query(frame.grid, point.x, point.x, point.z, point.z, event.radius)
    for _, ship in ipairs(nearby) do
      local result, protection = projectile_damage(frame, event, ship, eventOrder)
      if result then
        if ship == event.target then
          table.insert(event.victims, 1, result)
        else
          event.victims[#event.victims + 1] = result
        end
      elseif protection == "shield" then
        shielded[#shielded + 1] = ship
      elseif protection == "gate" then
        harborBlocked = true
      end
    end
  end
  if #event.victims > 0 then
    event.surface = "ship"
    event.shieldedVoyageId = nil
  elseif #shielded > 0 then
    local chosen
    for _, ship in ipairs(shielded) do
      if ship == event.target then
        chosen = ship
        break
      end
    end
    if not chosen then
      local bestDistance, bestId
      for _, ship in ipairs(shielded) do
        local pose = runtime_pose(ship, event.ratio)
        local dx, dz = pose.position.x - event.position.x, pose.position.z - event.position.z
        local distance = dx * dx + dz * dz
        local id = tostring(ship.session.voyageId)
        if not chosen or distance < bestDistance - 1e-9
          or (math.abs(distance - bestDistance) <= 1e-9 and id < bestId) then
          chosen, bestDistance, bestId = ship, distance, id
        end
      end
    end
    event.surface = "shield"
    event.shieldedVoyageId = chosen.session.voyageId
  elseif harborBlocked then
    event.surface = "gate"
  else
    event.surface = event.kind == "range" and "water" or event.kind
  end
  frame.impacts[#frame.impacts + 1] = event
end

local function resolve_ignite_tick(frame, ship, bucket, layer, eventOrder)
  local tick = continuous_effects.consume_ignite_tick(bucket, layer)
  if not tick then
    return
  end
  local combat = ship.session.combat
  if combat_protocol.is_sunk(combat) then
    return
  end
  local ratio = frame_ratio(frame, tick.time)
  local pose = runtime_pose(ship, ratio)
  local skippedShield = false
  if geometry.in_harbor(frame.scene, pose.position) then
    continuous_effects.clear_damage(bucket)
  else
    skippedShield = continuous_effects.is_shielded(combat, tick.time)
    if not skippedShield then
      combat.hp = math.max(0, combat.hp - tick.damage)
      if combat.hp == 0 then
        sink_ship(frame, ship, tick.time, {
          attacker = tick.accountKey,
          attackerEntryId = tick.entryId,
          attackerVoyageId = tick.voyageId,
          salvoId = tick.salvoId,
          shotIndex = tick.shotIndex,
          cause = "ignite",
        }, eventOrder)
      end
    end
  end
  if not combat_protocol.is_sunk(combat) then
    sync_effect_fields(ship.session, bucket)
  end
  frame.ticks[#frame.ticks + 1] = {
    time = tick.time,
    targetVoyageId = ship.session.voyageId,
    damage = tick.damage,
    hp = combat.hp,
    skippedShield = skippedShield,
    accountKey = tick.accountKey,
    salvoId = tick.salvoId,
    shotIndex = tick.shotIndex,
  }
end

local function directed_ram_attack(attackerShip, targetShip, attackerPose, targetPose, time)
  local attacker = attackerShip.session.combat
  local target = targetShip.session.combat
  if combat_protocol.is_sunk(attacker) or combat_protocol.is_sunk(target) then
    return nil
  end
  if attacker.sealedUntil and time < attacker.sealedUntil then
    return nil
  end
  if attacker.stunnedUntil and time < attacker.stunnedUntil then
    return nil
  end
  local deadline = attacker.cooldowns and attacker.cooldowns.ram
  if deadline and time < deadline then
    return nil
  end
  if continuous_effects.is_shielded(target, time) then
    return nil
  end
  if not ram_rules.in_bow_cone(attackerPose, targetPose) then
    return nil
  end
  local stats = ship_stats.resolve(attacker)
  if not stats.ram then
    return nil
  end
  return stats.ram
end

local function resolve_ram(state, frame, candidate, rammedThisFrame, eventOrder)
  local first, second = candidate.first, candidate.second
  state.ramContacts[candidate.key] = {
    firstVoyage = first.session.voyageId,
    secondVoyage = second.session.voyageId,
  }
  if rammedThisFrame[first.session.accountKey] or rammedThisFrame[second.session.accountKey] then
    return
  end
  if combat_protocol.is_sunk(first.session.combat) or combat_protocol.is_sunk(second.session.combat) then
    return
  end
  local firstPose, secondPose = candidate.firstPose, candidate.secondPose
  if geometry.in_harbor(frame.scene, firstPose.position)
    or geometry.in_harbor(frame.scene, secondPose.position) then
    return
  end

  local outgoing = {}
  local firstConfig = directed_ram_attack(first, second, firstPose, secondPose, candidate.time)
  if firstConfig then
    outgoing[#outgoing + 1] = { attackerShip = first, targetShip = second, config = firstConfig }
  end
  local secondConfig = directed_ram_attack(second, first, secondPose, firstPose, candidate.time)
  if secondConfig then
    outgoing[#outgoing + 1] = { attackerShip = second, targetShip = first, config = secondConfig }
  end
  if #outgoing == 0 then
    return
  end

  rammedThisFrame[first.session.accountKey] = true
  rammedThisFrame[second.session.accountKey] = true
  local stunUntil = candidate.time + ram_rules.STUN_SECONDS
  local attackByTarget = {}
  for _, attack in ipairs(outgoing) do
    local attacker = attack.attackerShip.session.combat
    attacker.cooldowns = attacker.cooldowns or {}
    attack.cooldownUntil = candidate.time + attack.config.cooldown
    attacker.cooldowns.ram = attack.cooldownUntil
    attackByTarget[attack.targetShip] = attack
  end
  for _, ship in ipairs({ first, second }) do
    local combat = ship.session.combat
    if not combat.stunnedUntil or stunUntil > combat.stunnedUntil then
      combat.stunnedUntil = stunUntil
    end
  end
  for _, attack in ipairs(outgoing) do
    local target = attack.targetShip.session.combat
    target.hp = math.max(0, target.hp - attack.config.damage)
  end
  for _, ship in ipairs({ first, second }) do
    local combat = ship.session.combat
    local attack = attackByTarget[ship]
    if combat.hp == 0 and not combat.death then
      local attackerSession = attack.attackerShip.session
      sink_ship(frame, ship, candidate.time, {
        attacker = attackerSession.accountKey,
        attackerEntryId = attackerSession.entryId,
        attackerVoyageId = attackerSession.voyageId,
        cause = "ram",
      }, eventOrder)
    end
  end
  for _, attack in ipairs(outgoing) do
    local attackerShip = attack.attackerShip
    local combat = attackerShip.session.combat
    if combat.hp > 0 and not combat_protocol.is_sunk(combat)
      and not continuous_effects.is_shielded(combat, candidate.time) then
      combat.hp = math.max(0, combat.hp - attack.config.selfDamage)
      if combat.hp == 0 then
        sink_ship(frame, attackerShip, candidate.time, {
          cause = "ram_self",
          selfInflicted = true,
        }, eventOrder)
      end
    end
  end

  local publicOutgoing = {}
  for _, attack in ipairs(outgoing) do
    publicOutgoing[#publicOutgoing + 1] = {
      attackerAccountKey = attack.attackerShip.session.accountKey,
      targetAccountKey = attack.targetShip.session.accountKey,
      damage = attack.config.damage,
      selfDamage = attack.config.selfDamage,
      cooldownUntil = attack.cooldownUntil,
    }
  end
  local firstRadius = first.hull and first.hull.radius or 0
  local dx = secondPose.position.x - firstPose.position.x
  local dz = secondPose.position.z - firstPose.position.z
  local length = math.sqrt(dx * dx + dz * dz)
  local contactX, contactZ
  if length > 1e-9 then
    contactX = firstPose.position.x + dx / length * firstRadius
    contactZ = firstPose.position.z + dz / length * firstRadius
  else
    contactX = (firstPose.position.x + secondPose.position.x) * 0.5
    contactZ = (firstPose.position.z + secondPose.position.z) * 0.5
  end
  frame.rams[#frame.rams + 1] = {
    time = candidate.time,
    ratio = candidate.ratio,
    firstVoyageId = first.session.voyageId,
    secondVoyageId = second.session.voyageId,
    stunnedUntil = stunUntil,
    position = {
      x = contactX,
      y = (firstPose.position.y + secondPose.position.y) * 0.5,
      z = contactZ,
    },
    outgoing = publicOutgoing,
  }
end

local function put_repair_result(frame, accountKey, operationId, result)
  local byAccount = frame.repairs[accountKey]
  if not byAccount then
    byAccount = {}
    frame.repairs[accountKey] = byAccount
  end
  byAccount[operationId] = result
end

function battle.advance(state, sessions, field, now, repairs)
  ensure_private_state(state)
  local frame = {
    state = state,
    scene = state.scene,
    sweep = state.sweep,
    start = state.lastTime or now,
    now = now,
    ships = {},
    chests = {},
    chestActiveFrom = {},
    events = {},
    impacts = {},
    pickups = {},
    sunk = {},
    changes = {},
    repairs = {},
    effectHeap = {},
    ticks = {},
    rams = {},
    layouts = {},
  }
  local boundaryEvents, harborRepairs, ramEvents, actionEvents = {}, {}, {}, {}
  local history = {}
  local shipByAccount, sessionByAccount = {}, {}
  for _, session in ipairs(sessions) do
    sessionByAccount[session.accountKey] = session
    local id = session.voyageId
    if id and session.combat.hp and session.combat.hp > 0 and not session.combat.death then
      history[id] = add_ship(frame, state.previous[id], session, boundaryEvents, harborRepairs)
      shipByAccount[session.accountKey] = frame.ships[#frame.ships]
    end
  end
  for index, request in ipairs(repairs or {}) do
    actionEvents[#actionEvents + 1] = {
      time = now,
      kind = "repair_action",
      order = index,
      request = request,
    }
  end

  collect_frame_chests(frame, field, state)
  table.sort(boundaryEvents, function(first, second)
    if math.abs(first.time - second.time) > TIME_EPSILON then
      return first.time < second.time
    end
    return first.order < second.order
  end)
  table.sort(harborRepairs, function(first, second)
    if math.abs(first.time - second.time) > TIME_EPSILON then
      return first.time < second.time
    end
    return first.order < second.order
  end)

  local shotStates = {}
  if next(field.shotsBySalvo) then
    for id, shot in pairs(field.shotsBySalvo) do
      local object = field.objects[id]
      if object and object.inFlight then
        for _, index in ipairs(object.inFlight) do
          shotStates[#shotStates + 1] = {
            shot = shot,
            index = index,
            resolved = false,
            ignoreChests = false,
            event = nil,
          }
        end
      end
    end
  end

  local shotHeap = {}
  frame.grid = ship_grid.new(frame.ships)
  local function refresh_shots(removedChest)
    shotHeap = {}
    frame.paths = {}
    for _, shotState in ipairs(shotStates) do
      if not shotState.resolved then
        if not removedChest or (shotState.event and shotState.event.target == removedChest) then
          shotState.event = projectile.trace(frame, shotState.shot, shotState.index, shotState.ignoreChests)
        end
        if shotState.event then
          heap_push(shotHeap, shotState, shot_state_less)
        end
      end
    end
  end
  refresh_shots()

  local ramProcessed = {}
  local rammedThisFrame = {}

  local function reschedule_ram_for_ship(ship)
    for _, other in ipairs(frame.ships) do
      if other ~= ship then
        if ship.index < other.index then
          schedule_ram_pair(state, frame, ramEvents, ramProcessed, ship, other)
        else
          schedule_ram_pair(state, frame, ramEvents, ramProcessed, other, ship)
        end
      end
    end
  end
  for _, first in ipairs(frame.ships) do
    local nearby = ship_grid.query(frame.grid, first.minX, first.maxX, first.minZ, first.maxZ, first.hull.reach)
    for _, second in ipairs(nearby) do
      if first.index < second.index then
        schedule_ram_pair(state, frame, ramEvents, ramProcessed, first, second)
      end
    end
  end

  local bottleHeap = {}
  local function schedule_bottles_for_ship(ship, notBefore)
    if not state.pickups then
      return
    end
    for _, record in pairs(state.pickups.bottles) do
      schedule_bottle_candidate(frame, bottleHeap, ship, record, notBefore or record.spawnTime)
    end
  end
  for _, ship in ipairs(frame.ships) do
    schedule_bottles_for_ship(ship, nil)
    schedule_effect(frame, ship)
  end

  local function peek_ram()
    while ramEvents[1] do
      local candidate = ramEvents[1]
      if candidate.firstGeneration ~= candidate.first.generation
        or candidate.secondGeneration ~= candidate.second.generation
        or ramProcessed[candidate.key]
        or combat_protocol.is_sunk(candidate.first.session.combat)
        or combat_protocol.is_sunk(candidate.second.session.combat) then
        heap_pop(ramEvents, ram_candidate_less)
      else
        return candidate
      end
    end
    return nil
  end

  local function peek_bottle()
    while bottleHeap[1] do
      local candidate = bottleHeap[1]
      local record = candidate.bottleId and state.pickups.bottles[candidate.bottleId] or nil
      if candidate.generation ~= candidate.ship.generation
        or not record or record.object ~= candidate.object
        or combat_protocol.is_sunk(candidate.ship.session.combat) then
        heap_pop(bottleHeap, bottle_candidate_less)
      else
        return candidate
      end
    end
    return nil
  end

  local function apply_drift(ship, ratio, destination)
    ship.driftPose = {
      position = copy_position(destination),
      headingDeg = ship.to.headingDeg,
    }
    ship.driftRatio = ratio
    ship.generation = ship.generation + 1
    ship.drifted = true
    ship.minX = math.min(ship.minX, destination.x)
    ship.maxX = math.max(ship.maxX, destination.x)
    ship.minY = math.min(ship.minY, destination.y - ship.hull.size.y / 2)
    ship.maxY = math.max(ship.maxY, destination.y + ship.hull.size.y / 2)
    ship.minZ = math.min(ship.minZ, destination.z)
    ship.maxZ = math.max(ship.maxZ, destination.z)
    ship.session.shipPosition = copy_position(destination)
    local entry = history[ship.session.voyageId]
    if entry then
      entry.pose = ship.driftPose
      entry.repairSince = nil
    end
    frame.grid = ship_grid.new(frame.ships)
    refresh_shots()
    reschedule_ram_for_ship(ship)
    schedule_bottles_for_ship(ship, nil)
  end

  local function attacker_for_shot(shot)
    local attacker = sessionByAccount[shot.accountKey]
    if not attacker then
      return nil
    end
    if attacker.voyageId ~= shot.salvo.voyageId then
      return nil
    end
    if shot.entryId ~= nil and attacker.entryId ~= shot.entryId then
      return nil
    end
    return attacker
  end

  local function resolve_managed_chest_shot(poppedState, firstEvent, eventOrder)
    local target = firstEvent.target
    local simultaneous = { poppedState }
    while shotHeap[1] and shotHeap[1].event.time <= firstEvent.time + TIME_EPSILON do
      simultaneous[#simultaneous + 1] = heap_pop(shotHeap, shot_state_less)
    end
    local states = {}
    for _, shotState in ipairs(simultaneous) do
      local stateEvent = shotState.event
      if stateEvent and stateEvent.kind == "chest"
        and stateEvent.target.id == target.id and stateEvent.target.batch == target.batch then
        states[#states + 1] = shotState
      end
    end
    local active = pickups.chest_active(state.pickups, target)
    local eligible = {}
    if active then
      for _, shotState in ipairs(states) do
        local stateEvent = shotState.event
        if stateEvent and stateEvent.kind == "chest"
          and stateEvent.target.id == target.id and stateEvent.target.batch == target.batch then
          local attacker = attacker_for_shot(shotState.shot)
          if attacker then
            eligible[#eligible + 1] = { state = shotState, session = attacker }
          else
            shotState.ignoreChests = true
          end
        end
      end
    else
      remove_frame_chest(frame, target)
      for _, shotState in ipairs(states) do
        local stateEvent = shotState.event
        if stateEvent and stateEvent.kind == "chest"
          and stateEvent.target.id == target.id and stateEvent.target.batch == target.batch then
          shotState.ignoreChests = true
        end
      end
    end

    if #eligible > 0 then
      local accounts = {}
      for _, entry in ipairs(eligible) do
        accounts[#accounts + 1] = entry.state.shot.accountKey
      end
      local winnerKey = pickups.winner_by_batch(accounts, target.batch)
      local winner
      for _, entry in ipairs(eligible) do
        if entry.state.shot.accountKey == winnerKey
          and (not winner or shot_state_less(entry.state, winner.state)) then
          winner = entry
        end
      end
      local winnerEvent = winner.state.event
      local site = pickups.claim_chest(state.pickups, target, winnerEvent.time)
      if site then
        winner.state.resolved = true
        remove_frame_chest(frame, target)
        local reward = pickups.resolve_reward(state.pickups, "chest", winner.session)
        local pickupEvent = {
          session = winner.session,
          object = target,
          time = winnerEvent.time,
          reward = reward,
          eventOrder = eventOrder,
        }
        resolve_projectile(frame, winnerEvent, eventOrder)
        frame.pickups[#frame.pickups + 1] = pickupEvent
      else
        remove_frame_chest(frame, target)
        for _, entry in ipairs(eligible) do
          entry.state.ignoreChests = true
        end
      end
    end
    refresh_shots(target)
  end

  local function resolve_bottle_pickup(chosen, eventOrder)
    local timeLimit = chosen.time
    local ties = { chosen }
    while true do
      local candidate = peek_bottle()
      if not candidate or candidate.time > timeLimit + TIME_EPSILON then
        break
      end
      ties[#ties + 1] = heap_pop(bottleHeap, bottle_candidate_less)
    end
    local group, deferred = {}, {}
    for _, candidate in ipairs(ties) do
      if candidate.object == chosen.object and candidate.bottleId == chosen.bottleId then
        group[#group + 1] = candidate
      else
        deferred[#deferred + 1] = candidate
      end
    end
    local target = chosen.object
    local winner
    if #group > 0 then
      local accounts = {}
      for _, candidate in ipairs(group) do
        accounts[#accounts + 1] = candidate.ship.session.accountKey
      end
      local winnerKey = pickups.winner_by_batch(accounts, target.batch)
      for _, candidate in ipairs(group) do
        if candidate.ship.session.accountKey == winnerKey then
          winner = candidate
          break
        end
      end
    end
    if not winner or not pickups.claim_bottle(state.pickups, target, winner.time) then
      for _, candidate in ipairs(deferred) do
        heap_push(bottleHeap, candidate, bottle_candidate_less)
      end
      return
    end
    for _, candidate in ipairs(deferred) do
      heap_push(bottleHeap, candidate, bottle_candidate_less)
    end
    area.remove(field, target.id)

    local ship = winner.ship
    local session = ship.session
    local combat = session.combat
    local pickupTime = winner.time
    local reward = pickups.resolve_reward(state.pickups, "bottle", session)
    local pickupEvent = {
      session = session,
      object = target,
      time = pickupTime,
      reward = reward,
      eventOrder = eventOrder,
    }
    local effect = reward.effect
    if effect == "shield" then
      pickups.grant_shield(combat, ship.effects, pickupTime, reward.duration)
    elseif effect == "speed_boost" then
      pickups.grant_boost(combat, ship.effects, pickupTime, reward.duration)
    elseif effect == "seal" then
      pickups.grant_seal(combat, pickupTime, reward.duration)
    elseif effect == "heal" then
      pickups.grant_heal(combat, reward.healPercent, resolved_max_hp(combat))
    elseif effect == "storm" then
      pickups.grant_rain(combat, pickupTime, pickups.STORM_RAIN_SECONDS)
      local affected = {}
      local origin = runtime_pose(ship, winner.ratio).position
      for _, otherShip in ipairs(frame.ships) do
        if otherShip ~= ship and not combat_protocol.is_sunk(otherShip.session.combat) then
          local otherCombat = otherShip.session.combat
          local otherPose = runtime_pose(otherShip, winner.ratio)
          local dx = otherPose.position.x - origin.x
          local dz = otherPose.position.z - origin.z
          if dx * dx + dz * dz <= reward.radius * reward.radius + TIME_EPSILON
            and not geometry.in_harbor(frame.scene, otherPose.position)
            and not continuous_effects.is_shielded(otherCombat, pickupTime) then
            pickups.grant_storm(otherCombat, otherShip.effects, pickupTime, reward.duration)
            pickups.grant_rain(otherCombat, pickupTime, pickups.STORM_RAIN_SECONDS)
            affected[#affected + 1] = otherShip.session
          end
        end
      end
      pickupEvent.affected = affected
    elseif effect == "drift" then
      local others = {}
      for _, otherShip in ipairs(frame.ships) do
        if otherShip ~= ship and not combat_protocol.is_sunk(otherShip.session.combat) then
          local pose = runtime_pose(otherShip, winner.ratio)
          others[#others + 1] = { x = pose.position.x, z = pose.position.z, reach = otherShip.hull.reach }
        end
      end
      local destination = pickups.drift_destination(state.pickups, others, ship.hull.reach)
      if destination then
        pickupEvent.destination = destination
        apply_drift(ship, winner.ratio, destination)
      end
    end
    frame.pickups[#frame.pickups + 1] = pickupEvent
  end

  local cursors = { boundary = 1, actions = 1, harbor_repair = 1 }
  while true do
    local chosen, source
    local function offer(candidate, candidateSource)
      if not candidate or candidate.time > now + TIME_EPSILON then
        return
      end
      if not chosen or candidate_before(candidate, chosen) then
        chosen, source = candidate, candidateSource
      end
    end

    while boundaryEvents[cursors.boundary] do
      local candidate = boundaryEvents[cursors.boundary]
      local ship = candidate.target
      if ship.driftPose and candidate.ratio > ship.driftRatio + TIME_EPSILON then
        cursors.boundary = cursors.boundary + 1
      else
        break
      end
    end
    while harborRepairs[cursors.harbor_repair] do
      local candidate = harborRepairs[cursors.harbor_repair]
      local ship = candidate.target
      if ship.driftPose and candidate.time > ratio_time(frame, ship.driftRatio) + TIME_EPSILON then
        cursors.harbor_repair = cursors.harbor_repair + 1
      else
        break
      end
    end

    offer(boundaryEvents[cursors.boundary], "boundary")
    offer(actionEvents[cursors.actions], "actions")
    offer(harborRepairs[cursors.harbor_repair], "harbor_repair")
    local shotTop = shotHeap[1]
    if shotTop then
      offer({ time = shotTop.event.time, kind = "shot", shotState = shotTop }, "shot")
    end
    local ramTop = peek_ram()
    if ramTop then
      offer(ramTop, "ram")
    end
    local bottleTop = peek_bottle()
    if bottleTop then
      offer(bottleTop, "bottle")
    end
    if state.pickups then
      local deadline, site = pickups.next_chest_respawn(state.pickups)
      if deadline then
        offer({ time = deadline, kind = "chest_respawn", order = site.index, site = site }, "chest_respawn")
      end
      if state.pickups.nextBottleAt then
        offer({ time = state.pickups.nextBottleAt, kind = "bottle_spawn", order = 0 }, "bottle_spawn")
      end
    end

    local effect = frame.effectHeap[1]
    while effect and effect.target.nextEffect ~= effect do
      heap_pop(frame.effectHeap, candidate_before)
      effect = frame.effectHeap[1]
    end
    offer(effect, "effect")

    if not chosen then
      break
    end
    if source == "boundary" then
      cursors.boundary = cursors.boundary + 1
    elseif source == "actions" then
      cursors.actions = cursors.actions + 1
    elseif source == "harbor_repair" then
      cursors.harbor_repair = cursors.harbor_repair + 1
    elseif source == "shot" then
      heap_pop(shotHeap, shot_state_less)
    elseif source == "ram" then
      heap_pop(ramEvents, ram_candidate_less)
    elseif source == "bottle" then
      heap_pop(bottleHeap, bottle_candidate_less)
    elseif source == "effect" then
      heap_pop(frame.effectHeap, candidate_before)
    end

    frame.events[#frame.events + 1] = chosen
    local eventOrder = #frame.events

    if chosen.kind == "boundary" then
      clear_harbor_effects(chosen.target)
      schedule_effect(frame, chosen.target)
    elseif chosen.kind == "repair_action" then
      local request = chosen.request or {}
      local accountKey = request.accountKey
      local ship = accountKey and shipByAccount[accountKey] or nil
      local operationId = request.operationId or ("repair:" .. tostring(chosen.order))
      local result = ship and accept_repair(state, ship.session, chosen.time) or deny("dead")
      if result.accepted then schedule_effect(frame, ship) end
      put_repair_result(frame, accountKey or "unknown", operationId, result)
    elseif chosen.kind == "repair_tick" then
      local tick = continuous_effects.consume_repair_tick(chosen.target.effects)
      if tick then
        heal_ship(chosen.target, tick.heal)
      end
    elseif chosen.kind == "harbor_repair" then
      local combat = chosen.target.session.combat
      if not combat_protocol.is_sunk(combat) then
        local maxHp = resolved_max_hp(combat)
        combat.hp = math.min(maxHp, combat.hp + maxHp * chosen.repair / 100)
      end
    elseif chosen.kind == "chain_expire" then
      local bucket = chosen.target.effects
      local removed = continuous_effects.expire_chains(bucket, chosen.time)
      if #removed > 0 then
        sync_effect_fields(chosen.target.session, bucket)
      end
    elseif chosen.kind == "ignite_tick" then
      resolve_ignite_tick(frame, chosen.target, chosen.target.effects, chosen.layer, eventOrder)
    elseif chosen.kind == "chest_respawn" then
      local site = pickups.respawn_chest(state.pickups, chosen.site, chosen.time)
      local stored = publish_record(field, site)
      add_frame_chest(frame, stored or site.object, site.activeFrom)
      refresh_shots()
    elseif chosen.kind == "bottle_spawn" then
      local record = pickups.spawn_bottle(state.pickups, chosen.time)
      if record and publish_record(field, record) then
        for _, ship in ipairs(frame.ships) do
          schedule_bottle_candidate(frame, bottleHeap, ship, record, chosen.time)
        end
      end
    elseif chosen.kind == "shot" then
      local shotState = chosen.shotState
      local shotEvent = shotState.event
      if state.pickups and shotEvent.kind == "chest" then
        resolve_managed_chest_shot(shotState, shotEvent, eventOrder)
      else
        shotState.resolved = true
        resolve_projectile(frame, shotEvent, eventOrder)
      end
    elseif chosen.kind == "ram" then
      ramProcessed[chosen.key] = true
      resolve_ram(state, frame, chosen, rammedThisFrame, eventOrder)
    elseif chosen.kind == "bottle_pickup" then
      resolve_bottle_pickup(chosen, eventOrder)
    end
    if source == "effect" then schedule_effect(frame, chosen.target) end
  end

  for _, ship in ipairs(frame.ships) do
    sync_effect_fields(ship.session, ship.effects)
  end

  local liveVoyages = {}
  for _, ship in ipairs(frame.ships) do
    if not combat_protocol.is_sunk(ship.session.combat) then
      liveVoyages[ship.session.voyageId] = ship
    end
  end
  for key, latch in pairs(state.ramContacts) do
    local first = liveVoyages[latch.firstVoyage]
    local second = liveVoyages[latch.secondVoyage]
    if not first or not second
      or ram_rules.pose_distance_squared(runtime_pose(first, 1), runtime_pose(second, 1))
        > ram_rules.clear_distance_squared(first.hull.radius, second.hull.radius) then
      state.ramContacts[key] = nil
    end
  end
  local keepEffects = {}
  for accountKey, ship in pairs(shipByAccount) do
    if not combat_protocol.is_sunk(ship.session.combat) then
      keepEffects[accountKey] = ship.session.voyageId
    end
  end
  for accountKey, bucket in pairs(state.effects.byAccount) do
    if keepEffects[accountKey] ~= bucket.voyageId then
      state.effects.byAccount[accountKey] = nil
    end
  end
  for _, ship in ipairs(frame.ships) do
    if ship.drifted or combat_changed(ship.initialCombat, ship.session.combat) then
      frame.changes[#frame.changes + 1] = ship.session
    end
  end
  state.lastTime, state.previous, state.layouts = now, history, frame.layouts
  return frame
end

return battle
