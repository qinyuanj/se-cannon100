local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE Studio")
local stats = require("common.domain.ship_stats")
local growth = require("common.domain.growth")
local equipment = require("common.domain.equipment")
local weapons = require("common.domain.weapons")

local function promote(draft)
  local gained = growth.grant_xp(draft.growth, 150 * 4, function(first) return first end)
  assert(gained.ok, gained.reason)
  local choice = growth.choose(gained.growth, 27)
  assert(choice.ok, choice.reason)
  draft.growth = choice.growth
end

local function buy_sail(draft)
  local purchase = equipment.purchase(draft.equipment, 7, draft.growth, draft.wallet.beriBalance)
  assert(purchase.ok and purchase.cost == 300, purchase.reason)
  draft.wallet.beriBalance = purchase.balance
  draft.equipment = purchase.equipment
end

local function describe_upgrade(data)
  local ship = stats.resolve(data)
  local cannon = assert(weapons.snapshot(ship, "cannon", 0))
  return string.format("upgrade=%d,%d,%d,%d,%d,%d,%d", data.wallet.beriBalance, ship.hullTier, ship.maxHp,
    ship.speed, cannon.count, cannon.damage, cannon.cooldown)
end

if run:IsClient() then
  local preview = {
    growth = { level = 2, xpQuarters = 0, skills = { 10, 19 }, choices = {} },
    equipment = { ammoId = 2, owned = { 1, 2, 6, 14, 20 } },
    wallet = { beriBalance = 320 },
  }
  promote(preview)
  buy_sail(preview)
  return "M2_PREVIEW build=" .. require("client.main").runtime.banner.buildTag .. " " .. describe_upgrade(preview)
end

local main = require("server.main")
if main.m2GrowthProbe then return main.m2GrowthProbe.read() end
local bridge = require("server.host.datastore_bridge")
local growth_ledger = require("server.rules.growth_ledger")
local rewards = require("common.domain.rewards")
local world = game:GetService("World")
local key = "m2_" .. game:GenerateGUID():gsub("[^%w]", "")
local report = {
  "M2_GROWTH", "source=m1_ledger", "rewards=simulated", "run=" .. main.runtime.banner.runId,
  "build=" .. main.runtime.banner.buildTag, "account=" .. key,
}
local stage = "starting"
local success = false
local function read()
  return table.concat(report, " ") .. " stage=" .. stage .. " passed=" .. tostring(success)
end
main.m2GrowthProbe = { read = read }

local store, entry, ledger
local function check(result)
  assert(result.ok and not result.isLocalSnapshotFallback, result.reason or result.status or stage)
  return result.profile
end

local function acquire(options)
  store = bridge.new({ testScope = "m2_sail_probe", testAccountAlias = key }).store
  assert(store.persistent, "需要隔离 DataStore")
  options = options or { maxLevel = growth.MAX_LEVEL, is_cannon_ammo = weapons.is_cannon_ammo }
  options.profileStore = store
  ledger = growth_ledger.new(options)
  entry = { accountKey = key, entryId = game:GenerateGUID(), ownerId = game:GenerateGUID() }
  return check(store:acquire_entry(entry, world:GetServerTime()))
end

local function release()
  check(store:release_entry(entry, world:GetServerTime()))
  entry, store, ledger = nil, nil, nil
end

local function choose(number, skillId, id)
  return check(ledger:choose_skill({
    accountKey = key, entryId = entry.entryId, businessId = id, choiceNumber = number, skillId = skillId,
  }, world:GetServerTime()))
end

local function credit_chest(id, level, roll)
  local reward = assert(rewards.resolve("chest", roll, level))
  return ledger:credit_reward({
    accountKey = key, entryId = entry.entryId, eventType = "probe_chest", businessId = id,
    beri = reward.beri, xpQuarters = reward.xpQuarters, metadata = { roll = roll, row = reward.row },
  }, world:GetServerTime())
end

local function begin_m1()
  stage = "m1_new"
  -- 首选 10 后从合法池中按这三个位置抽出 2、6、19。
  local draws = { 2, 3, 6 }
  local fresh = acquire({ rng = function(index) return draws[index] end })
  assert(fresh.revision == 1 and fresh.growth.level == 1 and fresh.wallet.beriBalance == 0, "测试键已被占用")
  choose(1, 10, "learn10")
  stage = "m1_chest"
  local opening = credit_chest("chest1", 1, 1)
  local chest = check(opening)
  report[#report + 1] = "chestRow=" .. opening.opResult.metadata.row
  local buy = { accountKey = key, entryId = entry.entryId, businessId = "buy2", itemId = 2 }
  local bought = check(ledger:purchase(buy, world:GetServerTime()))
  local replay = ledger:purchase(buy, world:GetServerTime())
  assert(check(replay).revision == bought.revision and replay.idempotentReplay, "实心弹重放二次提交")
  check(ledger:equip_ammo({
    accountKey = key, entryId = entry.entryId, businessId = "equip2", ammoId = 2,
  }, world:GetServerTime()))

  local balances = { chest.wallet.beriBalance, bought.wallet.beriBalance }
  local target = growth.level_info(1)
  for i = 1, 2 do
    stage = "m1_kill" .. i
    local credited = check(ledger:credit_reward({
      accountKey = key, entryId = entry.entryId, eventType = "probe_kill", businessId = "kill" .. i,
      beri = target.baseBounty, xpQuarters = target.killXp * 4,
    }, world:GetServerTime()))
    balances[#balances + 1] = credited.wallet.beriBalance
    if i == 1 then
      assert(credited.growth.level == 1 and credited.growth.xpQuarters == 200, "首次击沉经验不符")
    else
      assert(table.concat(credited.growth.choices, ",") == "2,6,19", "二级候选不符")
    end
  end
  report[#report + 1] = "m1Balances=" .. table.concat(balances, ",")
  return choose(2, 19, "learn19")
end

local function learn_sail(id)
  stage = id .. "_reward"
  local first = check(credit_chest(id .. "_1", 2, 91))
  local second = check(credit_chest(id .. "_2", 2, 97))
  local total = growth.cumulative_xp_quarters(second.growth)
  assert(first.growth.xpQuarters == 150 and second.growth.xpQuarters == 300 and total == 700,
    "两笔 25% 宝箱经验不符")
  report[#report + 1] = string.format("%sXp=%.1f,%.1f,%.1f", id,
    first.growth.xpQuarters / 4, second.growth.xpQuarters / 4, total / 4)
  local earned = check(credit_chest(id .. "_3", 2, 98))
  local choices = table.concat(earned.growth.choices, ",")
  report[#report + 1] = id .. "=" .. choices
  for _ = 1, 2 do
    local persisted = store:read_account_profile({ accountKey = key })
    assert(persisted.ok and persisted.found, "无法回读待选")
    assert(persisted.record.wallet.beriBalance == earned.wallet.beriBalance and
      table.concat(persisted.record.growth.choices, ",") == choices, "回读时余额或候选改变")
  end
  stage = id .. "_choice"
  return choose(3, 27, id)
end

local function purchase_sail(replay)
  stage = replay and "replay_buy7" or "buy7"
  local result = ledger:purchase({
    accountKey = key, entryId = entry.entryId, businessId = "buy7", itemId = 7,
  }, world:GetServerTime())
  local data = check(result)
  assert(result.idempotentReplay == replay and result.opResult.costBeri == 300, "买帆回执与预期不符")
  return data
end

local function demote()
  stage = "penalty"
  return check(store:apply_business_event({
    accountKey = key, entryId = entry.entryId, eventType = "sail_probe", businessId = "penalty",
    mutator = function(draft)
      local penalty = growth.apply_death_penalty(draft.growth)
      assert(penalty.removedSkill == 27, "应移除最后学习的技能")
      draft.growth = penalty.growth
      return true, { balance = draft.wallet.beriBalance, level = draft.growth.level }
    end,
  }, world:GetServerTime()))
end

local function verify(label, data, level, balance, speed)
  local ship = stats.resolve(data)
  local g = data.growth
  report[#report + 1] = string.format("%s=%d,%d,%d,%d,%d,%d", label,
    g.level, g.xpQuarters, data.wallet.beriBalance, ship.hullTier, ship.speed, data.revision)
  assert(g.level == level and g.xpQuarters == 0 and data.wallet.beriBalance == balance, label)
  assert(g.skills[1] == 10 and g.skills[2] == 19 and #g.skills == level and #g.choices == 0, label)
  assert(ship.hullTier == level - 1 and ship.speed == speed, label)
  assert(equipment.is_owned(data.equipment.owned, 2) and ship.ammoId == 2, label)
  assert(equipment.is_owned(data.equipment.owned, 7) == (balance == 20), label)
end

-- 在独立会话中从读回的主档建船。临时船体只推进一个操控步，武器只检查发射快照。
local function verify_voyage(label, profile, expectedSpeed)
  stage = label
  local registry = require("server.rules.session_registry")
  local schema = require("server.rules.profile_schema")
  local battle = require("server.rules.battle")
  local protocol = require("common.protocol.protocol")
  local scene = require("common.domain.scene_config").get_scene()
  local now = world:GetServerTime()
  local origin = { x = -72, y = scene.sea.y, z = 90 }
  local sessions = registry.new({
    runId = key, spawnPoints = { { id = "probe", capacity = 1, position = origin } },
  })
  registry.register_player(sessions, { accountKey = key, requiresRecovery = true }, now)
  local restored = registry.complete_recovery(sessions, key, schema.to_session_profile_data(profile), now)
  assert(restored.action == "spawned" and protocol.validate_sync_snapshot(restored.message), "恢复快照无效")
  local session = restored.session
  local body = require("server.host.ship_body").create()
  local ok, result = pcall(function()
    local ship, unit = body:spawn_for_session(session)
    assert(unit and ship.baseSpeed == expectedSpeed, "前桅属性未用于实船")
    local input = protocol.build_control_input({
      entryId = session.entryId, voyageId = session.voyageId, inputSeq = 1, dirZ = 1, throttle = 1,
    })
    assert(body:submit_input(session, input).accepted, "操船请求被拒")
    local dt = 0.1
    body:step_simulation(dt)
    local position = unit:GetPivot().Position
    local speed = (position.z - origin.z) / dt
    assert(math.abs(speed - expectedSpeed) < 0.001, "实船位移不符 " .. speed)
    registry.update_ship_pose(sessions, key, { x = position.x, y = position.y, z = position.z }, ship.headingDeg)
    local decision = battle.fire(battle.new({ scene = scene }), registry.get_session(sessions, key),
      { weapon = "cannon", aimMode = "tap" }, now)
    local shot = assert(decision.shot, decision.reason)
    assert(shot.count == (expectedSpeed == 13 and 4 or 3) and shot.damage == 80 and shot.cooldown == 5,
      "重进后开火属性不符")
    return string.format("%s=%.3f,%d,%d,%d", label, speed, shot.count, shot.damage, shot.cooldown)
  end)
  body:cleanup_for_session(session)
  registry.leave_session(sessions, key, world:GetServerTime())
  assert(not body:get_ship_unit(key) and #body:list_ship_poses() == 0 and sessions.occupiedCapacity == 0,
    "隔离船体或泊位未释放")
  assert(ok, result)
  report[#report + 1] = result
end

local function test()
  verify("handoff", begin_m1(), 2, 320, 10)
  release()
  stage = "restore"
  local restored = acquire()
  verify("restored", restored, 2, 320, 10)
  for index = 1, 2 do
    local persisted = store:read_account_profile({ accountKey = key })
    assert(persisted.ok and persisted.found and persisted.record.revision == restored.revision, "交接档回读失败")
    verify("load" .. index, persisted.record, 2, 320, 10)
  end
  local old = credit_chest("chest1", 1, 1)
  assert(check(old).revision == restored.revision and old.idempotentReplay and old.opResult.beriAfter == 300,
    "跨阶段重放丢失原回执")
  verify("oldReward", old.profile, 2, 320, 10)
  verify("promoted", learn_sail("learn27"), 3, 320, 10)
  local bought = purchase_sail(false)
  verify("bought", bought, 3, 20, 13)
  report[#report + 1] = describe_upgrade(bought)
  local replay = purchase_sail(true)
  verify("replay", replay, 3, 20, 13)
  assert(replay.revision == bought.revision, "重放发生二次提交")
  verify("disabled", demote(), 2, 20, 10)
  release()
  stage = "reentry"
  local reentry = acquire()
  verify("reentry", reentry, 2, 20, 10)
  verify_voyage("disabledHull", reentry, 10)
  verify("enabled", learn_sail("relearn27"), 3, 20, 13)
  release()
  stage = "readback"
  local readback = acquire()
  verify("readback", readback, 3, 20, 13)
  verify_voyage("enabledHull", readback, 13)
  assert(describe_upgrade(bought) == describe_upgrade(readback), "重进属性与首次购买不符")
  release()
end

game:GetService("Task"):Spawn(function()
  local ok, err = pcall(test)
  if ok then
    stage, success = "complete", true
  else
    if entry and store then pcall(release) end
    report[#report + 1] = "error=" .. tostring(err):gsub("%s+", "_")
    stage = "failed_" .. stage
  end
  print(read())
end)
return read()
