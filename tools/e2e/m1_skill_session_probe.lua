-- #41 skills 专项探针。复用 m1_contest_probe 的机器人与真实拾取，只额外记录当前 PC 的战斗事实。
local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local server = run:IsServer()
local main = require(server and "server.main" or "client.main")
if main.c3SkillProbe then return main.c3SkillProbe.read() end

local function compact(value)
  return tostring(value == nil and "nil" or value):gsub("%s+", "_")
end

local function joined(values, separator)
  if type(values) ~= "table" or #values == 0 then return "none" end
  local parts = {}
  for index = 1, #values do parts[index] = tostring(values[index]) end
  return table.concat(parts, separator or ",")
end

local function remaining(deadline, now)
  if type(deadline) ~= "number" then return 0 end
  return math.max(0, deadline - now)
end

if not server then
  local runtime = main.runtime
  local presenter = main.rewardPresenter
  local hud = main.combatHud
  local panel = main.skillPanel
  local world = game:GetService("World")
  local probe = {}
  local handle = {}

  local function read()
    local snapshot = assert(runtime.syncState.currentSnapshot, "请等本次 PC 入场")
    local combat = snapshot.combat or {}
    local growth = combat.growth or {}
    local now = world:GetServerTime()
    local fields = { "C3_SKILL", "run=" .. tostring(runtime.banner.runId) }
    local function add(key, value) fields[#fields + 1] = key .. "=" .. compact(value == nil and "nil" or value) end
    add("entry", snapshot.entryId)
    add("voyage", snapshot.voyageId)
    add("version", snapshot.snapshotVersion)
    add("controllable", snapshot.controllable == true)
    add("hp", combat.hp)
    add("maxHp", combat.maxHp)
    add("level", growth.level)
    add("xpQuarters", growth.experience and math.floor(growth.experience * 4 + 0.5) or nil)
    add("xp", growth.experience)
    add("balance", growth.balance)
    add("diamonds", snapshot.entitlements and snapshot.entitlements.diamondBalance)
    add("skills", joined(growth.skills))
    add("choices", joined(growth.choices))
    add("pendingChoices", growth.pendingChoices)
    add("dead", combat.death ~= nil or (type(combat.hp) == "number" and combat.hp <= 0))
    add("x", snapshot.shipPosition and snapshot.shipPosition.x)
    add("z", snapshot.shipPosition and snapshot.shipPosition.z)
    add("shieldRemain", remaining(combat.shieldUntil, now))
    add("boostRemain", remaining(combat.boostUntil, now))
    add("stormRemain", remaining(combat.stormUntil, now))
    add("rainRemain", remaining(combat.rainUntil, now))
    add("sealRemain", remaining(combat.sealedUntil, now))
    add("sprintRemain", remaining(combat.sprintUntil, now))
    local view = hud:get_debug_snapshot()
    add("hudHp", view.hp)
    add("hudMaxHp", view.maxHp)
    add("hudShield", view.shieldActive == true)
    add("hudShieldRemain", view.shieldRemaining)
    add("hudCannonCd", view.cannonCooldown)
    add("hudTorpedoCd", view.torpedoCooldown)
    add("hudSprintActive", view.sprintActive == true)
    add("hudSprintRemain", view.sprintRemaining)
    add("hudSprintCd", view.sprintCooldown)
    add("lastReason", view.lastReason)
    add("toast", view.toast and compact(view.toast) or "nil")
    add("feedbackCount", view.feedbackCount)
    add("requests", view.shipActionRequests)
    add("projectiles", view.vfx and view.vfx.activeProjectileCount)
    add("open", panel:is_open() == true)
    local interactables = panel:get_interactables()
    local choiceIds = {}
    for _, entry in ipairs(interactables.list or {}) do
      local center = entry.center
      if entry.name and entry.name:match("^choice") and entry.skillId then
        choiceIds[#choiceIds + 1] = tostring(entry.skillId)
        if entry.available and center then
          add("skill" .. tostring(entry.skillId) .. "_px",
            string.format("%.0f,%.0f", center.x, center.y))
        end
      elseif entry.name == "repair" then
        add("repairAvailable", entry.available == true)
        add("repairLabel", entry.repairLabel or "none")
        if entry.available and center then
          add("repair_px", string.format("%.0f,%.0f", center.x, center.y))
        end
      end
    end
    add("choiceIds", #choiceIds > 0 and table.concat(choiceIds, ",") or "none")
    local notice = presenter and presenter:get_notice() or nil
    add("notice", notice and compact(notice.text) or "none")
    add("noticeRemain", notice and notice.remaining or 0)
    add("rainFx", presenter and presenter.rainUnit ~= nil or false)
    return table.concat(fields, " ")
  end

  function probe.stop()
    if main.c3SkillProbe == handle then main.c3SkillProbe = nil end
    return "C3_CLIENT_STOP stopped=true"
  end

  handle.read, handle.stop = read, probe.stop
  main.c3SkillProbe = handle
  return read()
end

local scope = main.profileBridge.isolation.testScope
assert(scope and scope:match("^m1_contest_%w+$"), "请先绑定 m1_contest_ 隔离域，实际 " .. tostring(scope))
local contest = assert(main.contestProbe, "请先注入 m1_contest_probe.lua")
local runtime = main.runtime
local world = game:GetService("World")
local pickups = runtime.pickups
local pickups_rule = require("server.rules.pickups")
local ship_stats = require("common.m2.ship_stats")
local weapons = require("common.m2.weapons")
local effects = require("server.rules.continuous_effects")
local growth = require("common.m2.growth")

local probe = {}
local playerKey, botKey
for accountKey, current in pairs(runtime.registry.sessionsByAccount) do
  if current.actorKind == "player" then
    assert(not playerKey, "只支持单人 PC")
    playerKey = accountKey
  elseif accountKey == "bot_contest" then
    botKey = accountKey
  end
end
assert(playerKey and botKey, "需要 PC 与 m1_contest_probe 的机器人")

local function actor(side)
  local key = side == "B" and botKey or playerKey
  return assert(runtime.registry.sessionsByAccount[key], "会话不存在 side=" .. tostring(side))
end

local function read(side)
  side = side or "A"
  local key = side == "B" and botKey or playerKey
  local current = assert(runtime.registry.sessionsByAccount[key], "会话不存在 side=" .. tostring(side))
  local state = current.combat or {}
  local growthState = state.growth or {}
  local now = world:GetServerTime()
  local fields = { "C3_SKILL", "side=" .. side, "run=" .. tostring(runtime.banner.runId),
    "scope=" .. tostring(scope), "time=" .. string.format("%.6f", now) }
  local function add(name, value)
    fields[#fields + 1] = name .. "=" .. compact(value == nil and "nil" or value)
  end
  add("present", true)
  add("entry", current.entryId)
  add("voyage", current.voyageId)
  add("version", current.snapshotVersion)
  add("dead", state.death ~= nil or (type(state.hp) == "number" and state.hp <= 0))
  add("hp", state.hp)
  add("maxHp", state.maxHp)
  add("level", growthState.level)
  -- 战斗态只同步 experience（本级经验，单位与 xpQuarters/4 相同）；xpQuarters 仅存于主档 growth。
  local experience = growthState.experience or 0
  local levelInfo = growth.level_info(growthState.level or 1)
  add("xpQuarters", math.floor(experience * 4 + 0.5))
  add("xp", experience)
  add("xpToNext", levelInfo.xpToNext)
  add("totalXp", levelInfo.totalXp + experience)
  add("skills", joined(growthState.skills))
  add("choices", joined(growthState.choices))
  add("pendingChoices", math.max(0, (growthState.level or 1) - #(growthState.skills or {})))
  add("wallet", growthState.balance)
  local lease = main.profileStore:get_active_lease(key)
  if lease and lease.profile then
    local profile = lease.profile
    add("dbBalance", profile.wallet and profile.wallet.beriBalance)
    add("diamonds", profile.wallet and profile.wallet.diamondBalance)
    add("dbLevel", profile.growth and profile.growth.level)
    add("dbXpQuarters", profile.growth and profile.growth.xpQuarters)
    add("dbTotalXp", profile.growth and growth.cumulative_xp_quarters(profile.growth) / 4)
    add("dbSkills", profile.growth and joined(profile.growth.skills))
  end
  add("diamondView", current.entitlements and current.entitlements.diamondBalance)
  local pickup = state.pickup
  add("pickupRow", pickup and pickup.row)
  add("pickupStatus", pickup and pickup.status)
  add("pickupId", pickup and pickup.id)
  add("pickupAt", pickup and pickup.at)
  add("pickupMoved", pickup and pickup.moved)
  add("pickupXpQuarters", pickup and pickup.xpQuarters)
  local cooldowns = state.cooldowns or {}
  local deadlines = {
    shield = state.shieldUntil, boost = state.boostUntil, storm = state.stormUntil,
    rain = state.rainUntil, seal = state.sealedUntil, sprint = state.sprintUntil,
    repair = state.repairUntil, cannon = cooldowns.cannon, torpedo = cooldowns.torpedo,
    repairCd = cooldowns.repair, ram = cooldowns.ram, sprintCd = cooldowns.sprint,
  }
  for name, deadline in pairs(deadlines) do
    add(name .. "At", deadline)
    add(name .. "Remain", remaining(deadline, now))
  end
  local bucket = runtime.effectsByAccount[key]
  add("speedFactor", effects.speed_multiplier(bucket, state, now))
  add("chain", state.chainStacks or 0)
  add("ignite", state.igniteStacks or 0)
  local resolved = ship_stats.resolve(state)
  add("ramDamage", resolved.ram and resolved.ram.damage or 0)
  add("ramSelfDamage", resolved.ram and resolved.ram.selfDamage or 0)
  add("ramCooldown", resolved.ram and resolved.ram.cooldown or 0)
  add("repairHeal", resolved.repair and resolved.repair.heal or 0)
  add("repairCooldown", resolved.repair and resolved.repair.cooldown or 0)
  local cannon, torpedo = weapons.snapshot(resolved, "cannon", 0), weapons.snapshot(resolved, "torpedo", 0)
  add("cannonCooldownTotal", cannon and cannon.cooldown or 0)
  add("torpedoCooldownTotal", torpedo and torpedo.cooldown or 0)
  add("torpedoSpeed", torpedo and torpedo.speed or 0)
  local pose = current.shipPosition or {}
  add("x", pose.x)
  add("z", pose.z)
  add("heading", current.shipHeadingDeg)
  local unit = main.shipBody:get_ship_unit(key)
  add("hull", unit ~= nil)
  local activeSalvos, activeTorpedoes, salvos = 0, 0, {}
  for id, shot in pairs(runtime.areaState.shotsBySalvo) do
    if runtime.areaState.objects[id] and shot and shot.salvo then
      activeSalvos = activeSalvos + 1
      if shot.weapon == "torpedo" then activeTorpedoes = activeTorpedoes + 1 end
      salvos[#salvos + 1] = id .. "/" .. tostring(shot.weapon) .. "/" .. tostring(shot.speed)
    end
  end
  table.sort(salvos)
  add("activeSalvos", activeSalvos)
  add("activeTorpedoes", activeTorpedoes)
  add("salvos", #salvos > 0 and table.concat(salvos, ",") or "none")
  local site = pickups and pickups.sites and pickups.sites[1] or nil
  if site then
    add("chestId", site.object.id)
    add("chestBatch", site.batch)
    add("chestActive", site.active == true)
    add("chestRespawn", site.respawnAt)
    add("chestActiveFrom", site.activeFrom)
  end
  add("bottleCount", pickups and pickups.bottleCount)
  add("bottles", pickups and #pickups.bottles or 0)
  return table.concat(fields, " ")
end

local originalSubmit = runtime.submit_weapon_intent
local originalUpdate = runtime.update_combat_state
local originalRng = main.progression.ledger.rng
local receipts, hpChanges, installedRng = {}, {}, nil
local seq = 0

local function copiedScalar(value)
  if type(value) == "number" or type(value) == "string" or type(value) == "boolean" then return value end
  return nil
end

runtime.submit_weapon_intent = function(self, sender, payload, now, options)
  local result = originalSubmit(self, sender, payload, now, options)
  if type(sender) == "table" and sender.accountKey == playerKey and type(result) == "table"
    and type(result.message) == "table" then
    local message = result.message
    local kind = message.action or message.weapon
    if kind then
      seq = seq + 1
      local shot = result.shot or (message.salvo and runtime.areaState.shotsBySalvo[message.salvo.id] or nil)
      local item = {
        seq = seq, kind = tostring(kind), action = tostring(result.action or "unknown"),
        accepted = message.accepted == true, reason = message.reason or "nil",
        cooldownDelta = type(message.cooldownUntil) == "number" and now and (message.cooldownUntil - now) or nil,
        salvo = message.salvo and message.salvo.id or "nil",
        sprintDelta = type(message.sprintUntil) == "number" and now and (message.sprintUntil - now) or nil,
        ammoId = copiedScalar(message.ammoId),
      }
      if type(shot) == "table" and shot.salvo then
        item.speed = shot.speed
        item.duration = shot.salvo.duration
        item.firedAt = shot.salvo.firedAt
        item.readyDelta = shot.readyAt and shot.salvo.firedAt and (shot.readyAt - shot.salvo.firedAt) or nil
        item.damage = shot.damage
      end
      receipts[#receipts + 1] = item
    end
  end
  return result
end

runtime.update_combat_state = function(self, current, value, defer, ...)
  local beforeHp = current.combat and current.combat.hp
  local result = originalUpdate(self, current, value, defer, ...)
  if result and current.accountKey == playerKey and beforeHp ~= current.combat.hp then
    hpChanges[#hpChanges + 1] = {
      at = world:GetServerTime(), before = beforeHp, after = current.combat.hp,
    }
  end
  return result
end

function probe.read(side)
  return read(side)
end

function probe.receipts(kind)
  local lines = { "C3_RECEIPT" }
  for _, item in ipairs(receipts) do
    if not kind or item.kind == kind then
      lines[#lines + 1] = table.concat({
        "C3_RECEIPT", "seq=" .. tostring(item.seq), "kind=" .. item.kind, "action=" .. item.action,
        "accepted=" .. tostring(item.accepted), "reason=" .. item.reason,
        "cooldownDelta=" .. tostring(item.cooldownDelta or "nil"),
        "readyDelta=" .. tostring(item.readyDelta or "nil"), "salvo=" .. item.salvo,
        "speed=" .. tostring(item.speed or "nil"), "duration=" .. tostring(item.duration or "nil"),
        "firedAt=" .. tostring(item.firedAt or "nil"), "damage=" .. tostring(item.damage or "nil"),
        "sprintDelta=" .. tostring(item.sprintDelta or "nil"), "ammoId=" .. tostring(item.ammoId or "nil"),
      }, " ")
    end
  end
  return table.concat(lines, "\n")
end

function probe.hpChanges()
  local lines = { "C3_HP" }
  for _, item in ipairs(hpChanges) do
    lines[#lines + 1] = string.format("C3_HP at=%.6f before=%s after=%s", item.at, tostring(item.before), tostring(item.after))
  end
  return table.concat(lines, "\n")
end

-- 候选只影响自然升级后的发牌；选中技能仍必须由客户端可点按卡槽发出。抽数由 common.m2.growth 明示。
-- 正式 M1 默认抽数 {2,3,6} 只在首选 10 时得到表中的 {2,6,19}；专项选择其余技能须按真实 deal 的换位顺序给数。
local DRAWS_BY_PAIR = {
  ["1:2"] = { 5, 5, 5 }, ["1:6"] = { 2, 3, 6 }, ["1:19"] = { 1, 2, 4 },
  ["10:11"] = { 4, 4, 4 }, ["10:15"] = { 5, 5, 5 }, ["10:19"] = { 2, 3, 6 },
  ["23:24"] = { 6, 6, 6 },
}

function probe.prepare(firstSkill, targetSkill)
  assert(actor("A").voyageId and not actor("A").combat.death, "PC 当前不可操作")
  local draws, chosenRng
  if targetSkill then
    draws = assert(DRAWS_BY_PAIR[tostring(firstSkill) .. ":" .. tostring(targetSkill)],
      "未登记的首选与目标技能 " .. tostring(firstSkill) .. "," .. tostring(targetSkill))
    chosenRng = function(index, last) return math.min(draws[index] or index, last) end
    local offered = growth.deal({
      level = 2, xpQuarters = 0, skills = { firstSkill }, choices = {},
    }, chosenRng)
    local found = false
    for _, id in ipairs(offered) do if id == targetSkill then found = true end end
    assert(found, "候选未包含目标 " .. tostring(targetSkill) .. "，实际 " .. table.concat(offered, ","))
  else
    chosenRng = function(index, last) return math.min(({ 2, 3, 6 })[index] or index, last) end
  end
  installedRng = chosenRng
  main.progression.ledger.rng = chosenRng
  return "C3_PREPARE first=" .. tostring(firstSkill) .. " target=" .. tostring(targetSkill)
    .. " draws=" .. (draws and table.concat(draws, ",") or "2,3,6")
end

function probe.place(side, x, z, heading)
  return contest.place(side, x, z, heading)
end

function probe.hp(side, amount)
  return contest.hp(side, amount)
end

-- 只把已失效宝箱的刷新截止拨到当前帧，新批次仍由 battle.advance 的 chest_respawn 正常发布。
function probe.arm_chest()
  local site = assert(pickups and pickups.sites and pickups.sites[1], "没有宝箱位点")
  assert(not site.active and type(site.respawnAt) == "number", "宝箱仍在刷新倒计时外")
  site.respawnAt = world:GetServerTime() - 0.01
  return "C3_CHEST_ARM batch=" .. tostring(site.batch)
end

-- 用正式刷瓶函数补足测试样本，随后仍由 contestProbe.bottle 经船体接触与 battle.advance 结算。
function probe.stock_bottles(count)
  assert(type(count) == "number" and count >= 1 and count <= 40, "瓶子样本数必须为 1..40")
  local attempts = 0
  while pickups.bottleCount < count and attempts < 256 do
    attempts = attempts + 1
    pickups_rule.spawn_bottle(pickups, world:GetServerTime())
  end
  assert(pickups.bottleCount >= count, "刷瓶不足 预期 " .. tostring(count) .. " 实际 " .. tostring(pickups.bottleCount))
  return "C3_STOCK bottles=" .. tostring(pickups.bottleCount) .. " attempts=" .. tostring(attempts)
end

function probe.stop()
  if runtime.submit_weapon_intent == probe.submit then runtime.submit_weapon_intent = originalSubmit end
  if runtime.update_combat_state == probe.update then runtime.update_combat_state = originalUpdate end
  if main.progression.ledger.rng == installedRng then main.progression.ledger.rng = originalRng end
  installedRng = nil
  if main.c3SkillProbe == probe then main.c3SkillProbe = nil end
  return "C3_SERVER_STOP stopped=true"
end

-- 保存包装函数引用，退出时只摘除本探针安装的那一层。
probe.submit = runtime.submit_weapon_intent
probe.update = runtime.update_combat_state
main.c3SkillProbe = probe
return read("A")
