local constants = require("common.m0.constants")
local ballistics = require("common.m1.ballistics")
local combat_protocol = require("common.m1.combat_protocol")
local ship_stats = require("common.m1.ship_stats")
local weapons = require("common.m2.weapons")
local geometry = require("server.rules.combat_geometry")
local projectile = require("server.rules.projectile")
local continuous_effects = require("server.rules.continuous_effects")
local ram_rules = require("server.rules.ram")

local battle = {}
local sprint = ship_stats.resolve({}).sprint

local TIME_EPSILON = 1e-9
local EVENT_RANK = {
  boundary = 1,
  repair_action = 2,
  repair_tick = 3,
  harbor_repair = 4,
  chain_expire = 5,
  ignite_tick = 6,
  shot = 7,
  ram = 8,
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

function battle.new(options)
  return {
    scene = options.scene,
    sweep = options.sweep,
    sequence = 0,
    previous = {},
    lastTime = nil,
    effects = { byAccount = {} },
    ramContacts = {},
  }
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

local function clear_damage_effects(state, session)
  local bucket = effect_bucket(state, session)
  local removed = continuous_effects.clear_damage(bucket)
  sync_effect_fields(session, bucket)
  return removed
end

local function accept_repair(state, session, now)
  local combat = session.combat
  if combat_protocol.is_sunk(combat) then return deny("dead") end
  local ship = ship_stats.resolve(combat)
  local repair = ship.repair
  if not repair then return deny("repair_locked") end
  if combat.sealedUntil and now < combat.sealedUntil then return deny("sealed") end
  local deadline = combat.cooldowns and combat.cooldowns.repair
  if deadline and now < deadline then return deny("cooldown", deadline) end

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
  if combat_protocol.is_sunk(combat) then return deny("dead") end
  if intent.action == "select_ammo" then
    for _, id in ipairs(combat.ownedAmmo or {}) do
      if id == intent.ammoId then return { accepted = true, ammoId = id } end
    end
    return deny("ammo_locked")
  end
  if intent.action == "repair" then
    if not state then return deny("repair_requires_advance") end
    return accept_repair(state, session, now)
  end
  if intent.action ~= "sprint" then return deny("invalid_action") end
  if combat.sealedUntil and now < combat.sealedUntil then return deny("sealed") end
  local deadline = combat.cooldowns and combat.cooldowns.sprint
  if deadline and now < deadline then return deny("cooldown", deadline) end
  return { accepted = true, sprintUntil = now + sprint.duration, cooldownUntil = now + sprint.cooldown }
end

function battle.fire(state, session, intent, now)
  local combat = session.combat
  if combat_protocol.is_sunk(combat) then return deny("dead") end
  if geometry.in_harbor(state.scene.harbor, session.shipPosition) then return deny("in_harbor") end
  if combat.sealedUntil and now < combat.sealedUntil then return deny("sealed") end
  local cooldownDeadline = combat.cooldowns and combat.cooldowns[intent.weapon]
  if cooldownDeadline and now < cooldownDeadline then return deny("cooldown", cooldownDeadline) end

  local ship = ship_stats.resolve(combat)
  local pose = {
    accountKey = session.accountKey,
    entryId = session.entryId,
    voyageId = session.voyageId,
    position = session.shipPosition,
    headingDeg = session.shipHeadingDeg,
  }
  if intent.weapon == "cannon" and intent.target and not projectile.valid_target(state.scene, intent.target) then
    return deny("invalid_target")
  end
  local id = session.runId .. ":salvo:" .. (state.sequence + 1)
  local shot, reason = ballistics.project(ship, pose, intent, now, id)
  if not shot then return deny(reason) end
  if shot.requestedDistance > shot.range then return deny("out_of_range") end
  state.sequence = state.sequence + 1
  shot.sequence = state.sequence
  return { accepted = true, cooldownUntil = shot.readyAt, salvo = shot.salvo, shot = shot }
end

local function resolved_max_hp(combat)
  if combat.maxHp then return combat.maxHp end
  return ship_stats.resolve(combat).maxHp
end

local function heal_ship(ship, amount)
  local combat = ship.session.combat
  if combat_protocol.is_sunk(combat) then return end
  combat.hp = math.min(resolved_max_hp(combat), combat.hp + amount)
end

local function schedule_harbor_repair(frame, ship, since, out)
  local enter, leave = geometry.harbor_interval(frame.scene.harbor, ship.from.position, ship.to.position)
  if not enter then return nil end
  local dt = frame.now - frame.start
  if enter > 0 or not since then since = frame.start + dt * enter end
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
  if leave == 1 then return since + ticks end
end

local function add_ship(frame, previous, session, harborEntries, harborRepairs)
  local pose = { position = session.shipPosition, headingDeg = session.shipHeadingDeg }
  local from = previous and previous.pose or pose
  local a, b = from.position, pose.position
  local ship = {
    index = #frame.ships + 1,
    session = session,
    from = from,
    to = pose,
    initialHp = session.combat.hp,
    effects = effect_bucket(frame.state, session),
    minX = math.min(a.x, b.x),
    maxX = math.max(a.x, b.x),
    minZ = math.min(a.z, b.z),
    maxZ = math.max(a.z, b.z),
  }
  frame.ships[#frame.ships + 1] = ship

  local enter, leave = geometry.harbor_interval(frame.scene.harbor, a, b)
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
    repairSince = schedule_harbor_repair(frame, ship, previous and previous.repairSince, harborRepairs),
  }
end

local function collect_events(frame, field, shotEvents)
  if not next(field.shotsBySalvo) then return end
  for _, object in pairs(field.objects) do
    if object.kind == "pickup" and object.item == "chest" then
      frame.chests[#frame.chests + 1] = object
    end
  end
  table.sort(frame.chests, function(a, b) return a.id < b.id end)
  for id, shot in pairs(field.shotsBySalvo) do
    for _, index in ipairs(field.objects[id].inFlight) do
      local event = projectile.trace(frame, shot, index)
      if event then
        shotEvents[#shotEvents + 1] = {
          time = event.time,
          kind = "shot",
          event = event,
        }
      end
    end
  end
  table.sort(shotEvents, function(a, b)
    if math.abs(a.time - b.time) > TIME_EPSILON then return a.time < b.time end
    if a.event.shot.sequence ~= b.event.shot.sequence then
      return a.event.shot.sequence < b.event.shot.sequence
    end
    return a.event.index < b.event.index
  end)
  for index, candidate in ipairs(shotEvents) do
    candidate.order = index
  end
end

local function snapshot_combat(combat)
  return {
    hp = combat.hp,
    chainStacks = combat.chainStacks,
    igniteStacks = combat.igniteStacks,
    stunnedUntil = combat.stunnedUntil,
    repairUntil = combat.repairUntil,
    cooldownRam = combat.cooldowns and combat.cooldowns.ram,
    cooldownRepair = combat.cooldowns and combat.cooldowns.repair,
    deathId = combat.death and combat.death.id,
  }
end

local function numbers_differ(first, second)
  if first == second then return false end
  if type(first) == "number" and type(second) == "number" then
    return math.abs(first - second) > 1e-12
  end
  return true
end

local function combat_changed(initial, combat)
  if numbers_differ(initial.hp, combat.hp)
    or numbers_differ(initial.chainStacks, combat.chainStacks)
    or numbers_differ(initial.igniteStacks, combat.igniteStacks)
    or numbers_differ(initial.stunnedUntil, combat.stunnedUntil)
    or numbers_differ(initial.repairUntil, combat.repairUntil)
    or numbers_differ(initial.cooldownRam, combat.cooldowns and combat.cooldowns.ram)
    or numbers_differ(initial.cooldownRepair, combat.cooldowns and combat.cooldowns.repair)
    or initial.deathId ~= (combat.death and combat.death.id) then
    return true
  end
  return false
end

local function frame_ratio(frame, time)
  local elapsed = frame.now - frame.start
  if elapsed <= TIME_EPSILON then return 1 end
  return math.max(0, math.min(1, (time - frame.start) / elapsed))
end

local function sink_ship(frame, ship, time, attribution)
  local session = ship.session
  local combat = session.combat
  if combat.death then return combat.death.id end
  combat.hp = 0
  local level = combat.growth and combat.growth.level or 1
  local deathId = session.voyageId .. ":death"
  combat.death = { id = deathId, reviveAt = time + 10 + 5 * level }
  continuous_effects.clear_all(ship.effects)
  local record = {
    victim = session,
    attacker = attribution and attribution.attacker or nil,
    attackerEntryId = attribution and attribution.attackerEntryId or nil,
    attackerVoyageId = attribution and attribution.attackerVoyageId or nil,
    salvoId = attribution and attribution.salvoId or nil,
    shotIndex = attribution and attribution.shotIndex or nil,
    time = time,
    cause = attribution and attribution.cause or "projectile",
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

local function apply_projectile_effect(ship, event, source)
  local combat = ship.session.combat
  if combat_protocol.is_sunk(combat) then return end
  local bucket = ship.effects
  if event.shot.ammo == "chain" then
    local added = continuous_effects.add_chain(bucket, source, event.time)
    if added then
      bucket.manageCombatFields = true
      sync_effect_fields(ship.session, bucket)
    end
  elseif event.shot.ammo == "incendiary" then
    local tickDamage = weapons.ignite_tick_damage(event.shot.skinKey)
    local added = continuous_effects.add_ignite(bucket, source, event.time, tickDamage)
    if added then
      bucket.manageCombatFields = true
      sync_effect_fields(ship.session, bucket)
    end
  end
end

local function projectile_damage(frame, event, ship)
  local session = ship.session
  local combat = session.combat
  local shot = event.shot
  if session.accountKey == shot.accountKey or combat_protocol.is_sunk(combat) then return nil end
  local pose = geometry.interpolate_pose(ship.from, ship.to, event.ratio)
  if geometry.in_harbor(frame.scene.harbor, pose.position)
    or continuous_effects.is_shielded(combat, event.time) then return nil end
  if ship ~= event.target
    and geometry.hull_distance_squared(event.position, pose, constants.SHIP_HULL_SIZE) > shot.radius ^ 2 then
    return nil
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
    })
  else
    apply_projectile_effect(ship, event, shot_source(shot, event.index))
  end
  return {
    targetVoyageId = session.voyageId,
    hp = combat.hp,
    deathId = combat.death and combat.death.id,
  }
end

local function resolve_projectile(frame, event)
  local explosive = event.kind == "ship" or
    (event.shot.weapon == "cannon" and event.kind ~= "gate" and event.kind ~= "boundary")
  event.radius = explosive and event.shot.radius or 0
  event.victims = {}
  if explosive then
    for _, ship in ipairs(frame.ships) do
      local result = projectile_damage(frame, event, ship)
      if result then
        if ship == event.target then
          table.insert(event.victims, 1, result)
        else
          event.victims[#event.victims + 1] = result
        end
      end
    end
  end
  frame.impacts[#frame.impacts + 1] = event
end

local function resolve_ignite_tick(frame, ship, bucket, layer)
  local tick = continuous_effects.consume_ignite_tick(bucket, layer)
  if not tick then return end
  local combat = ship.session.combat
  if combat_protocol.is_sunk(combat) then return end
  local ratio = frame_ratio(frame, tick.time)
  local pose = geometry.interpolate_pose(ship.from, ship.to, ratio)
  local skippedShield = false
  if geometry.in_harbor(frame.scene.harbor, pose.position) then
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
        })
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

local function ram_pair_key(firstShip, secondShip)
  local first, second = firstShip.session.voyageId, secondShip.session.voyageId
  if first > second then first, second = second, first end
  return first .. "\0" .. second
end

local function collect_ram_events(state, frame, ramEvents)
  local ships = frame.ships
  local clearSquared = ram_rules.CLEAR_RADIUS ^ 2
  for firstIndex = 1, #ships - 1 do
    local first = ships[firstIndex]
    for secondIndex = firstIndex + 1, #ships do
      local second = ships[secondIndex]
      local key = ram_pair_key(first, second)
      local latch = state.ramContacts[key]
      local startDistance = ram_rules.pose_distance_squared(first.from, second.from)
      if latch and startDistance > clearSquared then
        state.ramContacts[key] = nil
        latch = nil
      end
      if not latch then
        local ratio = ram_rules.first_contact_ratio(first.from, first.to, second.from, second.to)
        if ratio then
          ramEvents[#ramEvents + 1] = {
            time = frame.start + (frame.now - frame.start) * ratio,
            ratio = ratio,
            kind = "ram",
            first = first,
            second = second,
            key = key,
            pairOrder = firstIndex * 100000 + secondIndex,
          }
        end
      end
    end
  end
  table.sort(ramEvents, function(a, b)
    if math.abs(a.time - b.time) > TIME_EPSILON then return a.time < b.time end
    return a.pairOrder < b.pairOrder
  end)
  for index, candidate in ipairs(ramEvents) do
    candidate.order = index
  end
end

local function directed_ram_attack(attackerShip, targetShip, attackerPose, targetPose, time)
  local attacker = attackerShip.session.combat
  local target = targetShip.session.combat
  if combat_protocol.is_sunk(attacker) or combat_protocol.is_sunk(target) then return nil end
  if attacker.sealedUntil and time < attacker.sealedUntil then return nil end
  if attacker.stunnedUntil and time < attacker.stunnedUntil then return nil end
  local deadline = attacker.cooldowns and attacker.cooldowns.ram
  if deadline and time < deadline then return nil end
  if continuous_effects.is_shielded(target, time) then return nil end
  if not ram_rules.in_bow_cone(attackerPose, targetPose) then return nil end
  local stats = ship_stats.resolve(attacker)
  if not stats.ram then return nil end
  return stats.ram
end

local function resolve_ram(state, frame, candidate, rammedThisFrame)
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
  local firstPose = ram_rules.interpolate_pose(first.from, first.to, candidate.ratio)
  local secondPose = ram_rules.interpolate_pose(second.from, second.to, candidate.ratio)
  if geometry.in_harbor(frame.scene.harbor, firstPose.position)
    or geometry.in_harbor(frame.scene.harbor, secondPose.position) then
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
  if #outgoing == 0 then return end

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
      })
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
        })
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
  frame.rams[#frame.rams + 1] = {
    time = candidate.time,
    ratio = candidate.ratio,
    firstVoyageId = first.session.voyageId,
    secondVoyageId = second.session.voyageId,
    stunnedUntil = stunUntil,
    outgoing = publicOutgoing,
  }
end

local function candidate_before(first, second)
  if first.time < second.time - TIME_EPSILON then return true end
  if second.time < first.time - TIME_EPSILON then return false end
  local firstRank, secondRank = EVENT_RANK[first.kind], EVENT_RANK[second.kind]
  if firstRank ~= secondRank then return firstRank < secondRank end
  return (first.order or 0) < (second.order or 0)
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
    events = {},
    impacts = {},
    sunk = {},
    changes = {},
    repairs = {},
    ticks = {},
    rams = {},
  }
  local boundaryEvents, harborRepairs, shotEvents, ramEvents, actionEvents = {}, {}, {}, {}, {}
  local history = {}
  local shipByAccount = {}
  for _, session in ipairs(sessions) do
    local id = session.voyageId
    if id and session.combat.hp and session.combat.hp > 0 and not session.combat.death then
      history[id] = add_ship(frame, state.previous[id], session, boundaryEvents, harborRepairs)
      local ship = frame.ships[#frame.ships]
      ship.initialCombat = snapshot_combat(session.combat)
      shipByAccount[session.accountKey] = ship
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

  collect_events(frame, field, shotEvents)
  collect_ram_events(state, frame, ramEvents)
  table.sort(boundaryEvents, function(a, b)
    if math.abs(a.time - b.time) > TIME_EPSILON then return a.time < b.time end
    return a.order < b.order
  end)
  table.sort(harborRepairs, function(a, b)
    if math.abs(a.time - b.time) > TIME_EPSILON then return a.time < b.time end
    return a.order < b.order
  end)

  local cursors = { boundary = 1, actions = 1, harbor_repair = 1, shot = 1, ram = 1 }
  local lists = {
    boundary = boundaryEvents,
    actions = actionEvents,
    harbor_repair = harborRepairs,
    shot = shotEvents,
    ram = ramEvents,
  }
  local rammedThisFrame = {}

  while true do
    local chosen, source
    local function offer(candidate, candidateSource)
      if not candidate or candidate.time > now + TIME_EPSILON then return end
      if not chosen or candidate_before(candidate, chosen) then
        chosen, source = candidate, candidateSource
      end
    end

    offer(lists.boundary[cursors.boundary], "boundary")
    offer(lists.actions[cursors.actions], "actions")
    offer(lists.harbor_repair[cursors.harbor_repair], "harbor_repair")
    offer(lists.shot[cursors.shot], "shot")
    offer(lists.ram[cursors.ram], "ram")

    for _, ship in ipairs(frame.ships) do
      if not combat_protocol.is_sunk(ship.session.combat) then
        local bucket = ship.effects
        local repairTime = continuous_effects.next_repair_tick(bucket)
        if repairTime then
          offer({
            time = repairTime,
            kind = "repair_tick",
            order = ship.index,
            target = ship,
          })
        end
        local chainTime = continuous_effects.next_chain_expiry(bucket)
        if chainTime then
          offer({
            time = chainTime,
            kind = "chain_expire",
            order = ship.index * 1000000,
            target = ship,
          })
        end
        local tickTime, tickLayer = continuous_effects.next_ignite_tick(bucket)
        if tickTime then
          offer({
            time = tickTime,
            kind = "ignite_tick",
            order = ship.index * 1000000 + (tickLayer.order or 0),
            target = ship,
            layer = tickLayer,
          })
        end
      end
    end

    if not chosen then break end
    if source then
      cursors[source] = cursors[source] + 1
    end
    frame.events[#frame.events + 1] = chosen

    if chosen.kind == "boundary" then
      clear_damage_effects(state, chosen.target.session)
    elseif chosen.kind == "repair_action" then
      local request = chosen.request or {}
      local accountKey = request.accountKey
      local ship = accountKey and shipByAccount[accountKey] or nil
      local operationId = request.operationId or ("repair:" .. tostring(chosen.order))
      local result = ship and accept_repair(state, ship.session, chosen.time) or deny("dead")
      put_repair_result(frame, accountKey or "unknown", operationId, result)
    elseif chosen.kind == "repair_tick" then
      local tick = continuous_effects.consume_repair_tick(chosen.target.effects)
      if tick then heal_ship(chosen.target, tick.heal) end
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
      resolve_ignite_tick(frame, chosen.target, chosen.target.effects, chosen.layer)
    elseif chosen.kind == "shot" then
      resolve_projectile(frame, chosen.event)
    elseif chosen.kind == "ram" then
      resolve_ram(state, frame, chosen, rammedThisFrame)
    end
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
  local clearSquared = ram_rules.CLEAR_RADIUS ^ 2
  for key, latch in pairs(state.ramContacts) do
    local first = liveVoyages[latch.firstVoyage]
    local second = liveVoyages[latch.secondVoyage]
    if not first or not second
      or ram_rules.pose_distance_squared(first.to, second.to) > clearSquared then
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
    if combat_changed(ship.initialCombat, ship.session.combat) then
      frame.changes[#frame.changes + 1] = ship.session
    end
  end
  state.lastTime, state.previous = now, history
  return frame
end

return battle
