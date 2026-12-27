-- M1 选卡 EUI 与真实成长链探针。客户端侧只读主线导出的 skillPanel，不建第二套视图；
-- 服务端侧在隔离测试键上跑真实 ledger，并检查正式协议是否已接入 choose_skill / repair。
local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE Studio")

local function compress(text)
  return tostring(text):gsub("%s+", "_")
end

if run:IsClient() then
  local main = require("client.main")
  if main.m1SkillProbe then
    return main.m1SkillProbe.read()
  end
  local build = main.runtime and main.runtime.banner and main.runtime.banner.buildTag or "unknown"
  local panel = main.skillPanel
  if type(panel) ~= "table" or type(panel.get_interactables) ~= "function" then
    return string.format("M1_SKILL side=client build=%s missing=skillPanel", tostring(build))
  end

  local skill_view = require("client.rules.skill_view")
  local function read()
    local interactables = panel:get_interactables()
    local screen = interactables.screen or {}
    local pieces = {
      "M1_SKILL", "side=client", "build=" .. tostring(build),
      "open=" .. tostring(panel:is_open() == true),
      "locksHarbor=" .. tostring(type(panel.locks_harbor) == "function" and panel:locks_harbor() == true),
      string.format("screen=%.1f,%.1f", tonumber(screen.x) or 0, tonumber(screen.y) or 0),
    }

    local syncState = main.runtime and main.runtime.syncState
    local snapshot = syncState and syncState.currentSnapshot
    local combat = snapshot and snapshot.combat
    local growth = combat and combat.growth
    if growth then
      pieces[#pieces + 1] = string.format(
        "lv=%s,xp=%s,bal=%s,skills=%s,choices=%s,pending=%s,controllable=%s",
        tostring(growth.level),
        tostring(growth.experience),
        tostring(growth.balance),
        table.concat(growth.skills or {}, ","),
        table.concat(growth.choices or {}, ","),
        tostring(growth.pendingChoices),
        tostring(snapshot.controllable)
      )
    else
      pieces[#pieces + 1] = "growth=none"
    end
    local cooldowns = combat and combat.cooldowns or {}
    pieces[#pieces + 1] = string.format(
      "repairCd=%s,ramCd=%s,dead=%s,sync=%s",
      tostring(cooldowns.repair), tostring(cooldowns.ram),
      tostring(combat and (combat.death ~= nil or (type(combat.hp) == "number" and combat.hp <= 0)) or false),
      tostring(syncState and syncState.recoveryStatus)
    )

    local mismatches = {}
    for index, entry in ipairs(interactables.list or {}) do
      local skillId = entry.skillId
      local meta = skillId and skill_view.skill_meta(skillId) or nil
      local center = entry.center
      local px = "none"
      if center then
        px = string.format("%.1f,%.1f", center.x, center.y)
      end
      if skillId and (not meta or (entry.skillName and meta.name ~= entry.skillName)) then
        mismatches[#mismatches + 1] = tostring(index) .. ":" .. tostring(skillId)
      end
      pieces[#pieces + 1] = string.format(
        "entry%d=%s;skill=%s;available=%s;visible=%s;px=%s;name=%s",
        index,
        compress(entry.name or "-"),
        tostring(skillId or "-"),
        tostring(entry.available == true),
        tostring(entry.visible == true),
        px,
        compress(meta and meta.name or entry.skillName or "-")
      )
    end
    pieces[#pieces + 1] = "meta=" .. (#mismatches == 0 and "ok" or ("mismatch:" .. table.concat(mismatches, ",")))
    return table.concat(pieces, " ")
  end

  main.m1SkillProbe = { read = read }
  local text = read()
  print(text)
  return text
end

local main = require("server.main")
if main.m1SkillProbe then
  return main.m1SkillProbe.read()
end
local report = {
  "M1_SKILL", "side=server",
  "run=" .. tostring(main.runtime and main.runtime.banner and main.runtime.banner.runId or "unknown"),
  "build=" .. tostring(main.runtime and main.runtime.banner and main.runtime.banner.buildTag or "unknown"),
}
local stage, passed = "starting", false
local read
read = function()
  return table.concat(report, " ") .. " stage=" .. stage .. " passed=" .. tostring(passed)
end
main.m1SkillProbe = { read = read }

game:GetService("Task"):Spawn(function()
  local ok, err = pcall(function()
    local protocol = require("common.m1.combat_protocol")
    local chooseMessage, chooseReason = protocol.build_ship_action(
      "probe-entry", "probe-voyage", "probe-op-choose",
      { action = "choose_skill", choiceNumber = 1, skillId = 10 }, 1
    )
    local repairMessage, repairReason = protocol.build_ship_action(
      "probe-entry", "probe-voyage", "probe-op-repair", { action = "repair" }, 1
    )
    local protocolOk = chooseMessage ~= nil and repairMessage ~= nil
    report[#report + 1] = string.format(
      "protocol=%s(choose=%s,repair=%s)",
      protocolOk and "ok" or "missing",
      tostring(chooseMessage and chooseMessage.action or chooseReason),
      tostring(repairMessage and repairMessage.action or repairReason)
    )

    stage = "ledger"
    local bridge = require("server.host.datastore_bridge")
    local growth_ledger = require("server.rules.growth_ledger")
    local ship_stats = require("common.m2.ship_stats")
    local weapons = require("common.m2.weapons")
    local world = game:GetService("World")
    local key = "m1_skill_" .. game:GenerateGUID():gsub("[^%w]", "")
    local store = bridge.new({ testScope = "m1_skill_probe", testAccountAlias = key }).store
    assert(store and store.persistent, "需要隔离 DataStore")
    local entry = { accountKey = key, entryId = game:GenerateGUID(), ownerId = game:GenerateGUID() }
    local acquired = store:acquire_entry(entry, world:GetServerTime())
    assert(acquired.ok and not acquired.isLocalSnapshotFallback, acquired.reason or acquired.status or "acquire_failed")
    local ledger = growth_ledger.new({
      profileStore = store,
      maxLevel = 2,
      rng = function(minimum) return minimum end,
    })
    local learned, chosenReason = ledger:choose_skill({
      accountKey = key, entryId = entry.entryId, businessId = "probe-first",
      choiceNumber = 1, skillId = 10,
    }, world:GetServerTime())
    assert(learned.ok, chosenReason or learned.reason)
    stage = "reward"
    local rewarded = ledger:credit_reward({
      accountKey = key, entryId = entry.entryId, eventType = "probe_reward", businessId = "probe-xp",
      xpQuarters = 1000, beri = 320,
    }, world:GetServerTime())
    assert(rewarded.ok and rewarded.profile.growth.level == 2, rewarded.reason or "reward_failed")
    local target = rewarded.profile.growth.choices
    assert(#target >= 1, "升级后无候选")
    stage = "stale"
    local stale = ledger:choose_skill({
      accountKey = key, entryId = entry.entryId, businessId = "probe-stale",
      choiceNumber = 1, skillId = 1,
    }, world:GetServerTime())
    assert(not stale.ok and stale.reason == "stale_choice", stale.reason or "stale_not_rejected")
    local nextId = nil
    for _, id in ipairs(target) do
      if id == 19 or id == 6 or id == 1 or id == 2 then
        nextId = id
        break
      end
    end
    assert(nextId, "候选缺少可验证的武器向技能")
    local second = ledger:choose_skill({
      accountKey = key, entryId = entry.entryId, businessId = "probe-second",
      choiceNumber = 2, skillId = nextId,
    }, world:GetServerTime())
    assert(second.ok, second.reason or "second_failed")
    local persisted = store:read_account_profile({ accountKey = key })
    assert(persisted.ok and persisted.found, "回读失败")
    local profile = persisted.record
    local ship = ship_stats.resolve(profile)
    local cannon = weapons.snapshot(ship, "cannon", 0)
    local expectedSkills = table.concat(profile.growth.skills, ",")
    assert(expectedSkills == "10," .. tostring(nextId), "主档技能不符")
    assert(ship.repair and ship.repair.cooldown == 60, "损管属性不符")
    report[#report + 1] = string.format(
      "ledger=ok,target=%s,skills=%s,level=%d,xpQ=%d,balance=%d,cannonCd=%d,repair=%d/%d/%d",
      table.concat(target, ","), expectedSkills, profile.growth.level, profile.growth.xpQuarters,
      profile.wallet.beriBalance, cannon and cannon.cooldown or -1,
      ship.repair.heal, ship.repair.ticks, ship.repair.cooldown
    )
    stage = "release"
    local released = store:release_entry(entry, world:GetServerTime())
    assert(released.ok, released.reason or "release_failed")
    passed = protocolOk
    stage = passed and "complete" or "protocol_missing"
  end)
  if not ok then
    report[#report + 1] = "error=" .. compress(err)
    stage = "failed_" .. stage
  end
  print(read())
end)
return read()
