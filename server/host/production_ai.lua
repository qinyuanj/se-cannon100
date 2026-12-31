-- 正式服补房 AI 驱动：复用权威会话、船控、战斗与自主策略，只维护运行期内存状态。
local constants = require("common.core.constants")
local combat = require("common.protocol.combat_protocol")
local ship_stats = require("common.domain.ship_stats")
local bounty_rules = require("common.domain.bounty_rules")
local registry = require("server.rules.session_registry")
local ai_population = require("server.rules.ai_population")
local ai_names = require("server.rules.ai_names")
local production_ai_profile = require("server.rules.production_ai_profile")
local profile_schema = require("server.rules.profile_schema")
local revival = require("server.rules.revival")
local autonomous_bot = require("server.rules.autonomous_bot")
local kill_settlement = require("server.rules.kill_settlement")

local production_ai = {}
local Methods = {}
Methods.__index = Methods

local CONTROL_REFRESH_SECONDS = constants.CONTROL_INPUT_KEEPALIVE_SECONDS
local FIRE_RETRY_SECONDS = 0.25
local EPSILON = 1e-9
local MOVING_SPEED_THRESHOLD_MPS = 0.05

function production_ai.new(params)
  local cfg = type(params) == "table" and params or {}
  return setmetatable({
    runtime = cfg.runtime,
    scene = cfg.scene,
    population = ai_population.new({ nextPatrolAt = 0 }),
    records = {},
    deathOrder = 0,
    frameSeq = 0,
  }, Methods)
end

function Methods:real_count()
  local count = 0
  for _, session in pairs(self.runtime.registry.sessionsByAccount) do
    if session.actorKind == constants.ACTOR_KINDS.PLAYER then
      count = count + 1
    end
  end
  return count
end

function Methods:_config()
  return self.runtime.production_ai_config()
end

function Methods:_ranked_alive_account_keys()
  local keys = {}
  local rankings = self.runtime.rankings
  if rankings ~= nil then
    local rows = rankings.board:get_board(bounty_rules.BOARDS.BOUNTY)
    for index = 1, #rows do
      if rows[index].alive then
        keys[#keys + 1] = rows[index].accountKey
      end
    end
  end
  return keys
end

function Methods:_sorted_record_keys()
  local keys = {}
  for accountKey in pairs(self.records) do
    keys[#keys + 1] = accountKey
  end
  table.sort(keys)
  return keys
end

function Methods:get_record(accountKey)
  return self.records[accountKey]
end

function Methods:snapshot()
  local population = self.population:snapshot()
  population.records = 0
  for _ in pairs(self.records) do
    population.records = population.records + 1
  end
  population.deathOrder = self.deathOrder
  return population
end

function Methods:_retire_record(accountKey, reason, now)
  self.records[accountKey] = nil
  return self.runtime:retire_production_ai(accountKey, reason, now)
end

function Methods:_spawn_record(accountKey, displayName, now)
  local memory = production_ai_profile.new(accountKey, now)
  local record = {
    accountKey = accountKey,
    memory = memory,
    controller = autonomous_bot.new(),
    inputSeq = 0,
    weaponSeq = 0,
    lastControl = nil,
    retryAfter = 0,
    enemyPositions = {},
  }
  self.records[accountKey] = record
  local result = self.runtime:register_production_ai({
    accountKey = accountKey,
    playerId = accountKey,
    displayName = displayName,
    profile = memory.profile,
    now = now,
  })
  if result.action ~= "spawned" then
    self.records[accountKey] = nil
    self.population:remove_bot(accountKey)
    return nil, result
  end
  return record, result
end

function Methods:_handle_actions(actions, now)
  local retired = false
  local availableNames
  for index = 1, #actions do
    local action = actions[index]
    if action.kind == "spawn" then
      availableNames = availableNames or ai_names.available(self.runtime.registry.sessionsByAccount)
      local displayName = table.remove(availableNames, math.random(1, #availableNames))
      local record = self:_spawn_record(action.accountKey, displayName, now)
      if record == nil then
        for nextIndex = index + 1, #actions do
          local later = actions[nextIndex]
          if later.kind == "spawn" then
            self.population:remove_bot(later.accountKey)
          end
        end
        break
      end
    elseif action.kind == "retire" then
      self:_retire_record(action.accountKey, action.reason, now)
      retired = true
    end
  end
  if retired then
    self.runtime:refresh_production_ai_rankings()
  end
end

function Methods:on_ship_sunk(victim, frameId)
  if victim == nil then
    return
  end
  self.deathOrder = self.deathOrder + 1
  if victim.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI then
    self.population:on_bot_sunk(victim.accountKey, self.deathOrder, frameId)
  end
end

function Methods:choose_skill(accountKey, skillId, choiceNumber)
  local record = self.records[accountKey]
  if not record then
    return { ok = false, reason = "production_ai_not_found" }
  end
  return production_ai_profile.choose_skill(record.memory, skillId, choiceNumber)
end

function Methods:apply_memory_profile(accountKey)
  local record = self.records[accountKey]
  if not record then
    return false
  end
  self.runtime:apply_production_ai_profile(accountKey, record.memory.profile)
  return true
end

function Methods:credit_pickup(event)
  local owner = event.session
  local record = owner and self.records[owner.accountKey]
  if not record then
    return false
  end
  local reward = event.reward or {}
  production_ai_profile.credit_pickup(record.memory, reward)
  local receipt = {
    id = event.object.id,
    row = reward.row,
    at = event.time,
    xpQuarters = reward.xpQuarters,
    status = "confirmed",
  }
  if reward.effect == "drift" then
    receipt.moved = event.destination ~= nil
  end
  registry.set_pickup_receipt(
    self.runtime.registry,
    owner.accountKey,
    owner.entryId,
    owner.voyageId,
    receipt
  )
  self:apply_memory_profile(owner.accountKey)
  return true
end

function Methods:credit_kill(accountKey, killResult, now)
  local record = self.records[accountKey]
  if not record then
    return false
  end
  if type(killResult) ~= "table" or killResult.ok ~= true or type(killResult.frozenVictim) ~= "table" then
    return false
  end
  local row = self.runtime.rankings.board:get_player_snapshot(accountKey)
  local alive = row ~= nil and row.alive == true
  local frozenLevel = killResult.frozenVictim.level
  local frozenStreak = killResult.frozenVictim.streak or 0
  local reward = {
    beri = killResult.reward and killResult.reward.beri or 0,
    xpQuarters = kill_settlement.reward_for_victim(frozenLevel, frozenStreak).xpQuarters,
  }
  production_ai_profile.credit_kill(record.memory, reward, alive)
  self:apply_memory_profile(accountKey)
  local session = self.runtime.registry.sessionsByAccount[accountKey]
  if session ~= nil then
    self.runtime:update_kill_state(accountKey, session.entryId, {
      streak = row and row.streak or 0,
      bountyEarned = record.memory.profile.statistics.entry.bountyEarned,
      killReward = {
        deathId = killResult.deathId,
        status = "confirmed",
        beri = reward.beri,
        xpQuarters = alive and reward.xpQuarters or 0,
      },
    }, now)
  end
  return true
end

function Methods:_enemies(record, accountKey, now)
  local sessions = self.runtime.registry.sessionsByAccount
  local keys = {}
  for key in pairs(sessions) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  local enemies = {}
  local seen = {}
  for index = 1, #keys do
    local key = keys[index]
    local other = sessions[key]
    if key ~= accountKey and other.voyageId and other.state == constants.SESSION_STATE.ACTIVE
      and other.shipPosition and other.combat and not combat.is_sunk(other.combat) then
      local position = other.shipPosition
      local previous = record.enemyPositions[key]
      local enemy = {
        accountKey = key,
        voyageId = other.voyageId,
        position = { x = position.x, y = position.y, z = position.z },
        headingDeg = other.shipHeadingDeg or 0,
        hp = other.combat.hp,
        shieldUntil = other.combat.shieldUntil,
        isMoving = false,
      }
      if previous and previous.voyageId == other.voyageId and now > previous.at + EPSILON then
        local dx, dz = position.x - previous.x, position.z - previous.z
        local distance = math.sqrt(dx * dx + dz * dz)
        local dt = now - previous.at
        if distance > EPSILON then
          local speed = distance / dt
          enemy.moveDirX, enemy.moveDirZ = dx / distance, dz / distance
          enemy.isMoving = speed > MOVING_SPEED_THRESHOLD_MPS
          enemy.baseSpeed = ship_stats.resolve(other.combat).speed
          enemy.throttle = math.min(1, speed / math.max(1, enemy.baseSpeed))
        end
      end
      record.enemyPositions[key] = {
        voyageId = other.voyageId,
        x = position.x,
        z = position.z,
        at = now,
      }
      enemies[#enemies + 1] = enemy
      seen[key] = true
    end
  end
  for key in pairs(record.enemyPositions) do
    if not seen[key] then
      record.enemyPositions[key] = nil
    end
  end
  return enemies
end

function Methods:_submit_control(record, session, fields, now)
  record.inputSeq = record.inputSeq + 1
  local accepted = self.runtime:submit_production_ai_control(session.accountKey, {
    entryId = session.entryId,
    voyageId = session.voyageId,
    connectionEpoch = session.connectionEpoch,
    inputSeq = record.inputSeq,
    dirX = fields.dirX or 0,
    dirZ = fields.dirZ or 0,
    throttle = fields.throttle or 0,
    isStop = fields.isStop == true,
  }, now)
  if accepted then
    if fields.isStop then
      record.lastControl = {
        kind = "stop",
        voyageId = session.voyageId,
        at = now,
      }
    else
      record.lastControl = {
        kind = "turn",
        voyageId = session.voyageId,
        at = now,
        dirX = fields.dirX,
        dirZ = fields.dirZ,
        throttle = fields.throttle,
      }
    end
  end
  return accepted
end

function Methods:_stop_control(record, session, now)
  local last = record.lastControl
  if last and last.kind == "stop" and last.voyageId == session.voyageId then
    return true, false
  end
  local accepted = self:_submit_control(record, session, { isStop = true }, now)
  return accepted, accepted
end

function Methods:_turn_control(record, session, plan, now)
  local last = record.lastControl
  local changed = not last or last.kind ~= "turn" or last.voyageId ~= session.voyageId
    or math.abs(last.dirX - plan.dirX) > 0.001
    or math.abs(last.dirZ - plan.dirZ) > 0.001
    or math.abs(last.throttle - plan.throttle) > 0.02
  local stale = not last or (now - last.at) >= CONTROL_REFRESH_SECONDS
  if not changed and not stale then
    return true
  end
  return self:_submit_control(record, session, {
    dirX = plan.dirX,
    dirZ = plan.dirZ,
    throttle = plan.throttle,
    isStop = false,
  }, now)
end

function Methods:_fire(record, session, plan, now)
  if now < record.retryAfter then
    return
  end
  record.weaponSeq = record.weaponSeq + 1
  local operationId = string.format("%s:production_ai:%d", session.voyageId, record.weaponSeq)
  local payload = combat.build_weapon_intent(
    session.entryId,
    session.voyageId,
    operationId,
    plan.intent,
    session.connectionEpoch
  )
  if not payload then
    record.retryAfter = now + FIRE_RETRY_SECONDS
    return
  end
  local sender = {
    accountKey = session.accountKey,
    playerId = session.playerId,
    displayName = session.displayName,
    actorKind = constants.ACTOR_KINDS.PRODUCTION_AI,
    connectionId = session.connectionId,
  }
  local result = self.runtime:submit_weapon_intent(sender, payload, now, {
    skipReceiptMessage = true,
  })
  local receipt = type(result) == "table" and result.message or nil
  if result.action == "receipt" and receipt and receipt.accepted == true then
    record.retryAfter = 0
    return
  end
  record.retryAfter = now + FIRE_RETRY_SECONDS
  if receipt and type(receipt.cooldownUntil) == "number" then
    record.retryAfter = math.max(record.retryAfter, receipt.cooldownUntil)
  end
end

function Methods:_execute_plan(record, session, plan, now)
  if plan.action == "turn" then
    self:_turn_control(record, session, plan, now)
  elseif plan.action == "stop" or plan.action == "wait" then
    self:_stop_control(record, session, now)
  elseif plan.action == "fire" then
    local stopped, stopSent = self:_stop_control(record, session, now)
    if not stopped or stopSent then
      return
    end
    self:_fire(record, session, plan, now)
  end
end

function Methods:_step_dead(record, session, now)
  local death = session.combat and session.combat.death
  if not death or now + EPSILON < death.reviveAt then
    return false
  end
  local config = self:_config()
  local population = self.population:snapshot()
  local retire = self.population:should_retire_on_respawn(session.accountKey, {
    enabled = config.enabled,
    targetPopulation = config.targetPopulation,
    realCount = self:real_count(),
    botCount = population.botCount,
  })
  if retire then
    self.population:on_bot_retired(session.accountKey, now, {
      enabled = config.enabled,
      targetPopulation = config.targetPopulation,
      realCount = self:real_count(),
    })
    self:_retire_record(session.accountKey, "respawn_retire", now)
    self.runtime:refresh_production_ai_rankings()
    return true
  end

  local penalty = production_ai_profile.prepare_death_penalty(record.memory)
  if penalty == nil then
    return false
  end
  local temporary = profile_schema.clone_profile(record.memory.profile)
  temporary.growth = penalty.growth
  local result = self.runtime:respawn(session, {
    deathId = death.id,
    voyageId = registry.next_voyage_id(self.runtime.registry),
    shieldDurationSeconds = revival.SHIELD_SECONDS,
    profile = temporary,
  }, now)
  if result.action ~= "spawned" then
    return false
  end
  production_ai_profile.commit_respawn(record.memory, penalty)
  production_ai_profile.commit_posthumous(record.memory)
  record.enemyPositions = {}
  record.lastControl = nil
  record.retryAfter = 0
  self.population:on_bot_respawned(session.accountKey)
  self:apply_memory_profile(session.accountKey)
  return true
end

function Methods:_step_alive(record, session, now)
  if combat.is_sunk(session.combat) or session.state ~= constants.SESSION_STATE.ACTIVE then
    return
  end
  local pending = production_ai_profile.next_pending_choice(record.memory)
  if pending ~= nil then
    local payload = combat.build_ship_action(
      session.entryId,
      session.voyageId,
      string.format("%s:choice:%d", session.voyageId, pending.choiceNumber),
      { action = "choose_skill", choiceNumber = pending.choiceNumber, skillId = pending.skillId },
      session.connectionEpoch
    )
    if payload ~= nil then
      local sender = {
        accountKey = session.accountKey,
        playerId = session.playerId,
        displayName = session.displayName,
        actorKind = constants.ACTOR_KINDS.PRODUCTION_AI,
        connectionId = session.connectionId,
      }
      self.runtime:submit_weapon_intent(sender, payload, now, { skipReceiptMessage = true })
    end
    return
  end
  if combat.needs_first_choice(session.combat) then
    return
  end
  if not session.shipPosition then
    return
  end
  local speed = ship_stats.resolve(session.combat).speed
  local pose = {
    position = session.shipPosition,
    headingDeg = session.shipHeadingDeg or 0,
    baseSpeed = speed,
    isMoving = record.lastControl ~= nil and record.lastControl.kind == "turn",
  }
  if record.lastControl and record.lastControl.kind == "turn" then
    pose.moveDirX = record.lastControl.dirX
    pose.moveDirZ = record.lastControl.dirZ
    pose.throttle = record.lastControl.throttle
  end
  local snapshot = {
    scene = self.scene,
    pose = pose,
    combat = session.combat,
    voyageId = session.voyageId,
    objects = self.runtime.areaState and self.runtime.areaState.objects or {},
    enemies = self:_enemies(record, session.accountKey, now),
    now = now,
  }
  local plan = autonomous_bot.step(record.controller, snapshot, now)
  self:_execute_plan(record, session, plan, now)
end

function Methods:_step_records(now)
  local keys = self:_sorted_record_keys()
  for index = 1, #keys do
    local accountKey = keys[index]
    local record = self.records[accountKey]
    if record ~= nil then
      local session = self.runtime.registry.sessionsByAccount[accountKey]
      if session == nil then
        self.records[accountKey] = nil
        self.population:remove_bot(accountKey)
      elseif session.combat and session.combat.death ~= nil then
        self:_step_dead(record, session, now)
      else
        self:_step_alive(record, session, now)
      end
    end
  end
end

function Methods:step(now, options)
  local opts = type(options) == "table" and options or {}
  local config = self:_config()
  local frameId = opts.frameId or (self.frameSeq + 1)
  self.frameSeq = math.max(self.frameSeq, frameId)
  local result = self.population:step(now, {
    enabled = config.enabled,
    targetPopulation = config.targetPopulation,
    realCount = self:real_count(),
    frameId = frameId,
    rankedAliveAccountKeys = self:_ranked_alive_account_keys(),
  })
  self:_handle_actions(result.actions, now)
  local botCount = self.population:snapshot().botCount
  result.botCount = botCount
  result.total = result.realCount + botCount
  self:_step_records(now)
  return result
end

function Methods:on_real_player_left(now, frameId)
  local config = self:_config()
  local result = self.population:on_real_left(now, {
    enabled = config.enabled,
    targetPopulation = config.targetPopulation,
    realCount = self:real_count(),
    frameId = frameId or self.frameSeq,
  })
  self:_handle_actions(result.actions, now)
  return result
end

function Methods:retire_all(reason, now)
  local keys = self:_sorted_record_keys()
  for index = 1, #keys do
    local accountKey = keys[index]
    self.population:remove_bot(accountKey)
    self:_retire_record(accountKey, reason or "ai_retired", now or 0)
  end
  if #keys > 0 then
    self.runtime:refresh_production_ai_rankings()
  end
  return #keys
end

function Methods:make_room_for_player(now, frameId)
  local total = 0
  for _ in pairs(self.runtime.registry.sessionsByAccount) do
    total = total + 1
  end
  if total < ai_population.MAX_POPULATION then
    return false
  end
  local selection = self.population:select_admission_retire(
    self:_ranked_alive_account_keys(),
    frameId or self.frameSeq
  )
  if selection == nil then
    return false
  end
  self.population:remove_bot(selection.accountKey)
  self:_retire_record(selection.accountKey, selection.reason, now)
  self.runtime:refresh_production_ai_rankings()
  return true
end

return production_ai
