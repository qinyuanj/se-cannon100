local run = game:GetService("RunService")
if not run:IsStudio() or not run:IsServer() then return "ERROR 仅限 Studio 服务端" end

local main = require("server.main")
local runtime = main.runtime
local scope = main.profileBridge.isolation.testScope or ""
local token = scope:match("^m1_contest_gm([0-9a-f]+)$")
if not token or #token ~= 12 then return "ERROR 请用 gm.ps1 Start 启动独立试玩" end
if main.gm then return main.gm.status() end

local world = game:GetService("World")
local combat = require("common.protocol.combat_protocol")
local equipment = require("common.domain.equipment")
local growth = require("common.domain.growth")
local shipStats = require("common.domain.ship_stats")
local rewards = require("common.domain.rewards")
local pickups = require("server.rules.pickups")
local loot = require("server.host.pickup_flow").new(main.progression)
local sea = runtime.pickups
local gm, replies, scaled = {}, {}, {}
local speed = 1
local drop, heartbeat

local function player()
  if not run:IsStudio() or not run:IsServer() or main.profileBridge.isolation.testScope ~= scope then return end
  local current
  for _, session in pairs(runtime.registry.sessionsByAccount) do
    if session.actorKind == "player" then
      if current then return end
      current = session
    end
  end
  if current and current.combat and current.voyageId then return current end
end

local function status(session)
  local state = session.combat
  local lease = main.profileStore:get_active_lease(session.accountKey)
  if not lease then return "ERROR 等待主档就绪" end
  local profile = lease.profile
  local stats = shipStats.resolve(state)
  local now = (main.gmClock and main.gmClock.now() or world:GetServerTime())
  local fields = {
    "OK", "mode=debug", "scope=" .. scope, "speed=" .. speed, "hp=" .. state.hp .. "/" .. state.maxHp,
    "level=" .. stats.level, "hull=" .. stats.hullTier, "skills=" .. table.concat(state.growth.skills, ","),
    "guns=" .. stats.cannonCount, "tubes=" .. stats.torpedoCount,
    string.format("position=%.2f,%.2f,%.1f", session.shipPosition.x, session.shipPosition.z, session.shipHeadingDeg),
    "beri=" .. profile.wallet.beriBalance, "diamonds=" .. profile.wallet.diamondBalance,
    "owned=" .. table.concat(profile.equipment.owned, ","), "ammo=" .. state.ammoId,
  }
  for _, name in ipairs({ "cannon", "torpedo", "sprint", "repair", "ram" }) do
    local left = (state.cooldowns[name] or 0) - now
    fields[#fields + 1] = string.format("%s=%.2f", name, math.max(0, left))
  end
  return table.concat(fields, " ")
end

function gm.status()
  local session = player()
  if not session then return "ERROR 需要独立 GM 局内的一名 PC 玩家" end
  return status(session)
end

-- 仅在出现新截止时间或切换倍率时换算，避免每帧重复除以倍率。
local function adjust(session, factor)
  local now = (main.gmClock and main.gmClock.now() or world:GetServerTime())
  local state = session.combat
  local changed = false
  for name, deadline in pairs(state.cooldowns) do
    local previous = scaled[name] == deadline and speed or 1
    if deadline > now and previous ~= factor then
      local adjusted = now + (deadline - now) * previous / factor
      state.cooldowns[name], scaled[name] = adjusted, adjusted
      changed = true
    end
  end
  speed = factor
  if changed then runtime:update_combat_state(session, state) end
end

local function build_skills(profile, action, value)
  local skills = {}
  if action == "build" then
    if type(value) ~= "string" or not value:match("^%d[%d,]*$") then return end
    for digits in value:gmatch("%d+") do
      local skill = tonumber(digits)
      if not growth.is_legal(skill, skills, #skills + 1) then return end
      skills[#skills + 1] = skill
    end
    if table.concat(skills, ",") ~= value then return end
  else
    for level = 1, value do
      local nextHull = 26 + growth.hull_tier(skills, level)
      local skill = profile.growth.skills[level]
      if not skill and growth.is_legal(nextHull, skills, level) then skill = nextHull end
      skills[level] = skill or growth.legal_skills(skills, level)[1]
    end
  end
  return skills
end

local function edit_profile(session, action, value, id)
  local relevel = action == "level" or action == "build"
  main.profileBridge:enqueue_write(runtime, {
    accountKey = session.accountKey, entryId = session.entryId, businessId = id,
    eventType = "studio_gm_" .. action,
    mutator = function(profile)
      if relevel then
        local skills = build_skills(profile, action, value)
        if not skills then return false, "技能顺序、最低等级或前置技能不符" end
        profile.growth = { level = #skills, xpQuarters = 0, skills = skills, choices = {} }
      elseif action == "beri" then
        profile.wallet.beriBalance = profile.wallet.beriBalance + value
      else
        local owned = profile.equipment.owned
        if not equipment.is_owned(owned, value) then
          owned[#owned + 1] = value
          table.sort(owned)
        end
      end
      return true, { action = action, value = value }
    end,
  }, function(store, params, now)
    return store:apply_business_event(params, now)
  end, function(result, valid)
    if not valid or not result.ok then
      replies[id] = "ERROR " .. tostring(result.reason or "入场已失效")
      return
    end
    if relevel and not combat.is_sunk(session.combat) then session.combat.hp = session.combat.maxHp end
    runtime:apply_profile(session, result.sessionProfileData)
    replies[id] = status(session)
  end)
end

local function release_bottle()
  if drop and drop.bottle then
    pickups.set_roll(sea, "bottle", drop.previous)
    drop.bottle = nil
  end
end

local function deliver(session, row, id)
  if drop then return "ERROR 上一笔奖励仍在结算" end
  local pool = row <= 10 and "chest" or "bottle"
  local now = (main.gmClock and main.gmClock.now() or world:GetServerTime())
  for roll = 1, 100 do
    local reward = rewards.resolve(pool, roll, session.combat.growth.level)
    if reward.row == row then
      if pool == "chest" then
        local object = { id = "gm:chest:" .. id, item = pool, batch = 1 }
        drop = { id = id, item = object.id, row = row, at = now }
        loot:claim(runtime, { session = session, object = object, time = now, reward = reward })
      else
        local _, bottle = next(sea.bottles)
        bottle = bottle or pickups.spawn_bottle(sea, now)
        if not bottle then return "ERROR 无可用漂流瓶" end
        local object = bottle.object
        drop = { id = id, item = object.id, row = row, at = now, bottle = true, previous = sea.rolls.bottle }
        pickups.set_roll(sea, pool, roll)
        local pos = session.shipPosition
        object.position = { x = pos.x, y = object.position.y, z = pos.z }
      end
      return
    end
  end
  return "ERROR 奖励表没有该行"
end

local function observe_drop(session)
  local now = (main.gmClock and main.gmClock.now() or world:GetServerTime())
  if not sea.bottles[drop.item] then release_bottle() end
  loot:retry(runtime, now)
  local receipt = session.combat.pickup
  if receipt and receipt.id == drop.item and receipt.row == drop.row and receipt.status == "confirmed" then
    replies[drop.id] = status(session) .. " row=" .. drop.row
  elseif now - drop.at > 10 then
    replies[drop.id] = "ERROR 奖励未确认，请先核对 Status"
  else
    return
  end
  release_bottle()
  drop = nil
end

local function warp(session, value)
  if type(value) ~= "string" then return "ERROR 需要 x,z,heading" end
  local x, z, heading = value:match("^([^,]+),([^,]+),([^,]+)$")
  x, z, heading = tonumber(x), tonumber(z), tonumber(heading)
  local bounds = sea.scene.sea
  if not x or not z or not heading or math.abs(heading) == math.huge
    or x <= bounds.minX or x >= bounds.maxX or z <= bounds.minZ or z >= bounds.maxZ then
    return "ERROR 需要海域内坐标和有效朝向"
  end
  local ship = main.shipBody.controller.shipsByAccount[session.accountKey]
  if not ship or ship.isMoving then return "ERROR 请先停船" end
  local position = { x = x, y = session.shipPosition.y, z = z }
  ship.headingDeg = heading % 360
  runtime.hooks.onShipRelocated(runtime, session, position)
  runtime:update_ship_pose(session.accountKey, position, ship.headingDeg)
  return status(session)
end

local function execute(session, action, value, id)
  if action == "status" then return status(session) end
  if action == "stop" then
    release_bottle()
    adjust(session, 1)
    heartbeat:Disconnect()
    main.gm = nil
    return "OK stopped=true scope=" .. scope
  end
  if combat.is_sunk(session.combat) then return "ERROR 请先复活" end
  if action == "warp" then return warp(session, value) end
  if action == "build" then return edit_profile(session, action, value, id) end
  if math.type(value) ~= "integer" then return "ERROR 参数需要整数" end
  if action == "ready" then
    session.combat.cooldowns = {}
    scaled = {}
    runtime:update_combat_state(session, session.combat)
  elseif action == "speed" and value >= 1 and value <= 100 then
    adjust(session, value)
  elseif action == "hp" and value >= 1 and value <= session.combat.maxHp then
    session.combat.hp = value
    runtime:update_combat_state(session, session.combat)
  elseif (action == "give" and equipment.item_info(value))
    or (action == "beri" and value >= 1 and value <= 1000000)
    or (action == "level" and value >= 1 and value <= growth.MAX_LEVEL) then
    return edit_profile(session, action, value, id)
  elseif action == "drop" and value >= 2 and value <= 18 then
    return deliver(session, value, id)
  else
    return "ERROR 未知操作或参数超出范围"
  end
  return status(session)
end

function gm.run(action, value, id)
  local session = player()
  if not session then return "ERROR 需要独立 GM 局内的一名 PC 玩家" end
  if type(id) ~= "string" or #id ~= 32 or not id:match("^[0-9a-f]+$") then return "ERROR 无效操作号" end
  if replies[id] then return replies[id] end
  print("[Studio GM] scope=" .. scope .. " action=" .. action .. " value=" .. tostring(value) .. " id=" .. id)
  replies[id] = "PENDING " .. id
  local result = execute(session, action, value, id)
  if result then replies[id] = result end
  return replies[id]
end

function gm.result(id)
  if not player() then return "ERROR 试玩已切换" end
  return replies[id] or "ERROR 未知操作号"
end

local initial = gm.status()
if not initial:match("^OK ") then return initial end
heartbeat = run.Heartbeat:Connect(function()
  if speed == 1 and not drop then return end
  local session = player()
  if not session then
    release_bottle()
    return
  end
  if speed > 1 then adjust(session, speed) end
  if drop then observe_drop(session) end
end)
main.gm = gm
return initial
