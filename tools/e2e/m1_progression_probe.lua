local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local isServer = run:IsServer()
local main = require(isServer and "server.main" or "client.main")
local runtime = main.runtime
local world = game:GetService("World")
local stats = require("common.domain.ship_stats")
local probe = {}
local actor

local function observe()
  if not isServer then return assert(runtime.syncState.currentSnapshot) end
  for _, session in pairs(runtime.registry.sessionsByAccount) do
    if session.actorKind == "player" then return session end
  end
  error("需要玩家已入场的单人 PC 试玩")
end

local function coordinates(point)
  local input = game:GetService("UserInputService")
  local pixel = input:ConvertUIToScreenPosition(point)
  return string.format("%.0f,%.0f", pixel.x, pixel.y)
end

local function panel_points(fields)
  local panel = main.skillPanel
  for _, item in ipairs(panel:get_interactables().list) do
    if item.available and item.center then
      local name = item.index and "skill" .. item.skillId or item.name
      fields[#fields + 1] = string.format("%s_px=%.0f,%.0f", name, item.center.x, item.center.y)
    end
  end
  local revival = main.revivalPanel
  if revival.root and revival.root.Visible then
    for name, button in pairs(revival.buttons) do
      if not button.Disabled then fields[#fields + 1] = name .. "_px=" .. coordinates(button:GetWorldPosition()) end
    end
    fields[#fields + 1] = "revivalShop_px=" .. coordinates(revival.shopButton:GetWorldPosition())
  end
end

local function list(values)
  return #values > 0 and table.concat(values, ",") or "none"
end

function probe.read()
  local session = observe()
  local combat, now = session.combat, (main.gmClock and main.gmClock.now() or world:GetServerTime())
  local growth, death = assert(combat.growth), combat.death
  local ship = stats.resolve(combat)
  local fields = { "M1_PROGRESS", "run=" .. runtime.banner.runId }
  local function add(key, value) fields[#fields + 1] = key .. "=" .. tostring(value) end
  add("entry", session.entryId)
  add("voyage", session.voyageId)
  add("version", session.snapshotVersion)
  add("level", growth.level)
  add("xp", growth.experience)
  add("balance", growth.balance)
  add("skills", list(growth.skills))
  add("choices", list(growth.choices))
  add("pending", growth.pendingChoices)
  add("hp", combat.hp)
  add("maxHp", combat.maxHp)
  add("hull", ship.hullTier)
  add("cannons", ship.cannonCount)
  add("ammo", combat.ammoId)
  add("owned", list(combat.ownedAmmo))
  add("cannonCd", combat.cooldowns.cannon)
  add("repairCd", combat.cooldowns.repair)
  add("repairUntil", combat.repairUntil)
  add("ignite", combat.igniteStacks or 0)
  add("chain", combat.chainStacks or 0)
  add("death", death and death.id)
  add("paused", death and death.paused)
  add("remaining", death and math.max(death.paused and 1 or 0, death.reviveAt - now))
  add("shield", math.max(0, (combat.shieldUntil or 0) - now))
  add("time", now)
  if isServer then
    local lease = assert(main.profileStore:get_active_lease(session.accountKey))
    local record = lease.profile
    local last = record.deathHistory[#record.deathHistory]
    local spawn = record.revivalSpawn
    add("scope", lease.isolation.testScope)
    add("revision", record.revision)
    add("dbBalance", record.wallet.beriBalance)
    add("dbAmmo", record.equipment.ammoId)
    add("dbSkills", list(record.growth.skills))
    add("dbChoices", list(record.growth.choices))
    add("nowLeft", record.reviveCounts.revive_now)
    add("safeLeft", record.reviveCounts.revive_safe)
    add("history", #record.deathHistory)
    add("route", last and last.settlementMode)
    add("lastDeath", last and last.deathId)
    add("shieldDuration", spawn and spawn.spawnedConfirmed and spawn.shieldUntilSeconds - spawn.firstSpawnAtSeconds)
    add("shipExists", main.shipBody:get_ship_unit(session.accountKey) ~= nil)
    add("targetHp", actor and actor.combat.hp)
    add("write", probe.lastWrite)
  else
    add("controllable", session.controllable)
    add("open", main.skillPanel:is_open())
    add("collapsed", main.skillPanel:get_interactables().pending.visible)
    add("shop", main.shopPanel:is_ammo_shop_open())
    panel_points(fields)
  end
  return table.concat(fields, " ")
end

if not isServer then return probe.read() end
if main.progressProbe then return main.progressProbe.read() end
local scope = main.profileBridge.isolation.testScope
if not scope:match("^m1_progress_%w+$") then return probe.read() end

local ledger = require("server.rules.growth_ledger")
local protocol = require("common.protocol.combat_protocol")

local function submit(method, fields)
  probe.lastWrite = "pending"
  main.progression:write(runtime, observe(), method, fields, function(result)
    probe.lastWrite = result.ok and "confirmed" or result.reason
  end)
  return probe.read()
end

function probe.reward(stage)
  local grants = {
    low = { beri = 99 }, full = { beri = 201 }, level = { xpQuarters = 400 },
    inflight = { xpQuarters = 200, beri = 60 },
  }
  local grant = assert(grants[stage], "未知测试奖励")
  local session = observe()
  grant.eventType = "progress_probe"
  grant.businessId = session.entryId .. ":" .. stage
  if stage == "inflight" then
    grant.businessId = assert(session.combat.death).id .. ":after"
  end
  return submit(function(current, params, now)
    local draws = { 2, 3, 6 }
    local seeded = ledger.new({
      profileStore = current.profileStore, maxLevel = current.maxLevel,
      rng = function(index) return draws[index] end,
    })
    return seeded:credit_reward(params, now)
  end, grant)
end

function probe.prepare(level)
  assert(level == 1 or level == 8)
  assert(not observe().combat.death)
  return submit(function(current, fields, now)
    fields.mutator = function(draft)
      assert(not draft.pendingDeath)
      draft.growth = level == 8
        and { level = 8, xpQuarters = 300, skills = { 10, 19, 27, 20, 21, 22, 28 }, choices = { 1, 2, 6 } }
        or { level = 1, xpQuarters = 300, skills = { 10 }, choices = {} }
      draft.wallet.beriBalance = 150
      draft.equipment = require("common.domain.equipment").new()
      draft.reviveCounts = { revive_now = 1, revive_safe = 1 }
      return true
    end
    return current.profileStore:apply_account_mutation(fields, now)
  end, {})
end

function probe.counter(ammoId, fatal)
  local player = observe()
  actor = assert(runtime.registry.sessionsByAccount.bot_m1_target, "先在试射点启动 m1_combat_probe")
  local target = require("server.rules.session_registry").get_session(runtime.registry, actor.accountKey)
  local state = target.combat
  state.ownedAmmo, state.ammoId = { 1, 2, 3, 4, 5 }, ammoId
  assert(runtime:update_combat_state(target, state))
  if fatal then
    local damaged = protocol.copy(player.combat)
    damaged.hp = 1
    assert(runtime:update_combat_state(player, damaged))
  end
  local intent = assert(protocol.build_weapon_intent(actor.entryId, actor.voyageId, game:GenerateGUID(), {
    weapon = "cannon", aimMode = "tap", direction = { x = 0, z = -1 }, rangeFraction = 1,
  }, actor.connectionEpoch))
  local result = runtime:submit_weapon_intent(actor, intent)
  assert(result.message and result.message.accepted, result.message and result.message.reason or result.action)
  return result.message.salvo.id
end

function probe.stop()
  main.progressProbe = nil
  return "stopped"
end

main.progressProbe = probe
return probe.read()
