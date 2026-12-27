local constants = require("common.m0.constants")
local ballistics = require("common.m1.ballistics")
local ship_stats = require("common.m1.ship_stats")
local geometry = require("server.rules.combat_geometry")
local projectile = require("server.rules.projectile")

local battle = {}
local sprint = ship_stats.resolve({}).sprint

function battle.new(options)
  return {
    scene = options.scene, sweep = options.sweep, sequence = 0,
    previous = {}, lastTime = nil,
  }
end

local function deny(reason, deadline)
  return { accepted = false, reason = reason, cooldownUntil = deadline }
end

function battle.ship_action(session, intent, now)
  local combat = session.combat
  if combat.death or combat.hp == 0 then return deny("dead") end
  if intent.action == "select_ammo" then
    for _, id in ipairs(combat.ownedAmmo) do
      if id == intent.ammoId then return { accepted = true, ammoId = id } end
    end
    return deny("ammo_locked")
  end
  if combat.sealedUntil and now < combat.sealedUntil then return deny("sealed") end
  local deadline = combat.cooldowns.sprint
  if deadline and now < deadline then return deny("cooldown", deadline) end
  return { accepted = true, sprintUntil = now + sprint.duration, cooldownUntil = now + sprint.cooldown }
end

function battle.fire(state, session, intent, now)
  local combat = session.combat
  if combat.death or combat.hp == 0 then return deny("dead") end
  if geometry.in_harbor(state.scene.harbor, session.shipPosition) then return deny("in_harbor") end
  if combat.sealedUntil and now < combat.sealedUntil then return deny("sealed") end
  local deadline = combat.cooldowns[intent.weapon]
  if deadline and now < deadline then return deny("cooldown", deadline) end

  local growth = combat.growth or {}
  local ship = ship_stats.resolve({
    level = growth.level, skills = growth.skills, ammoId = combat.ammoId, skinKey = combat.skin,
  })
  local pose = {
    accountKey = session.accountKey, entryId = session.entryId, voyageId = session.voyageId,
    position = session.shipPosition, headingDeg = session.shipHeadingDeg,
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

local function schedule_harbor_repair(frame, ship, since)
  local enter, leave = geometry.harbor_interval(frame.scene.harbor, ship.from.position, ship.to.position)
  if not enter then return nil end
  local dt = frame.now - frame.start
  if enter > 0 or not since then since = frame.start + dt * enter end
  local untilTime = frame.start + dt * leave
  local ticks = math.floor(untilTime - since + 1e-6)
  if ticks > 0 then
    frame.events[#frame.events + 1] = { time = untilTime, repair = ticks, target = ship }
  end
  if leave == 1 then return since + ticks end
end

local function add_ship(frame, previous, session)
  local pose = { position = session.shipPosition, headingDeg = session.shipHeadingDeg }
  local from = previous and previous.pose or pose
  local a, b = from.position, pose.position
  local ship = {
    session = session, from = from, to = pose, initialHp = session.combat.hp,
    minX = math.min(a.x, b.x), maxX = math.max(a.x, b.x),
    minZ = math.min(a.z, b.z), maxZ = math.max(a.z, b.z),
  }
  frame.ships[#frame.ships + 1] = ship
  return { pose = pose, repairSince = schedule_harbor_repair(frame, ship, previous and previous.repairSince) }
end

local function collect_events(frame, field)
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
      if event then frame.events[#frame.events + 1] = event end
    end
  end
end

local function earlier(a, b)
  if a.time ~= b.time then return a.time < b.time end
  if a.repair or b.repair then return a.repair ~= nil and b.repair == nil end
  if a.shot.sequence ~= b.shot.sequence then return a.shot.sequence < b.shot.sequence end
  return a.index < b.index
end

local function damage(frame, event, ship)
  local session = ship.session
  local combat = session.combat
  local shot = event.shot
  if session.accountKey == shot.accountKey or combat.hp == 0 then return end
  local pose = geometry.interpolate_pose(ship.from, ship.to, event.ratio)
  if geometry.in_harbor(frame.scene.harbor, pose.position)
    or (combat.shieldUntil and event.time < combat.shieldUntil) then return end
  if ship ~= event.target and
    geometry.hull_distance_squared(event.position, pose, constants.SHIP_HULL_SIZE) > shot.radius ^ 2 then return end

  combat.hp = math.max(0, combat.hp - shot.damage)
  if combat.hp == 0 then
    local level = combat.growth and combat.growth.level or 1
    combat.death = { id = session.voyageId .. ":death", reviveAt = event.time + 10 + 5 * level }
    frame.sunk[#frame.sunk + 1] = {
      victim = session, attacker = shot.accountKey, attackerEntryId = shot.entryId,
      salvoId = shot.salvo.id, shotIndex = event.index, time = event.time,
    }
  end
  local result = {
    targetVoyageId = session.voyageId, hp = combat.hp, deathId = combat.death and combat.death.id,
  }
  if ship == event.target then
    table.insert(event.victims, 1, result)
  else
    event.victims[#event.victims + 1] = result
  end
end

local function resolve(frame, event)
  if event.repair then
    local combat = event.target.session.combat
    if combat.hp > 0 then
      combat.hp = math.min(combat.maxHp, combat.hp + combat.maxHp * event.repair / 100)
    end
    return
  end
  local explosive = event.kind == "ship" or
    (event.shot.weapon == "cannon" and event.kind ~= "gate" and event.kind ~= "boundary")
  event.radius = explosive and event.shot.radius or 0
  event.victims = {}
  if explosive then
    for _, ship in ipairs(frame.ships) do damage(frame, event, ship) end
  end
  frame.impacts[#frame.impacts + 1] = event
end

function battle.advance(state, sessions, field, now)
  local frame = {
    scene = state.scene, sweep = state.sweep, start = state.lastTime or now, now = now,
    ships = {}, chests = {}, events = {}, impacts = {}, sunk = {}, changes = {},
  }
  local history = {}
  for _, session in ipairs(sessions) do
    local id = session.voyageId
    if id and session.combat.hp and session.combat.hp > 0 and not session.combat.death then
      history[id] = add_ship(frame, state.previous[id], session)
    end
  end
  collect_events(frame, field)
  table.sort(frame.events, earlier)
  for _, event in ipairs(frame.events) do resolve(frame, event) end
  for _, ship in ipairs(frame.ships) do
    if ship.initialHp ~= ship.session.combat.hp then frame.changes[#frame.changes + 1] = ship.session end
  end
  state.lastTime, state.previous = now, history
  return frame
end

return battle
