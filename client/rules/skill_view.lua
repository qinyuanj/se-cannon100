local constants = require("common.core.constants")
local official_catalog = require("common.assets.official_catalog")
local growth = require("common.domain.growth")
local ship_stats = require("common.domain.ship_stats")
local weapons = require("common.domain.weapons")

local skill_view = {}

local REQUEST_TIMEOUT_SECONDS = constants.SYNC_RETRY_INTERVAL_SECONDS
  * (constants.SYNC_MAX_RETRY_COUNT + 1) + 1
local FEEDBACK_DURATION_SECONDS = 2.5
skill_view.REQUEST_TIMEOUT_SECONDS = REQUEST_TIMEOUT_SECONDS

local GROUP_NAMES = {
  ram = "无畏撞击",
  torpedo_speed = "鱼雷加速",
  torpedo_reload = "鱼雷填装",
  repair = "损坏管制",
  repair_heal = "损管强化",
  repair_cooldown = "损管特训",
  cannon_reload = "炮弹填装",
  hull_reinforcement = "舰体强化",
  hull_upgrade = "舰体升级",
}

local GROUP_FIRST_IDS = {
  torpedo_speed = 2,
  torpedo_reload = 6,
  repair_heal = 11,
  repair_cooldown = 15,
  cannon_reload = 19,
  hull_reinforcement = 23,
  hull_upgrade = 27,
}

local defaultDescriptions = {}

local REASON_TEXTS = {
  invalid_payload = "请求无效",
  session_not_active = "战斗会话未就绪",
  stale_choice = "候选已过期，请重新选择",
  hidden_choice = "该技能不在本次候选中",
  no_pending_choice = "当前没有待选技能",
  ineligible_skill = "技能前置条件未满足",
  invalid_skill = "技能编号无效",
  invalid_choice = "候选位置无效",
  cooldown = "冷却尚未结束",
  dead = "已沉船，等待复活",
  sealed = "封印中，暂时不能操作",
  repair_locked = "尚未习得损坏管制",
  request_pending = "请求处理中，请稍候",
  panel_collapsed = "选卡面板已收起",
  panel_open = "选卡期间不能释放损管",
  send_failed = "请求发送失败",
  request_timeout = "请求超时，请重试",
  rate_limited = "操作过于频繁",
  first_choice_required = "请先在港内选择第一项技能",
  stale_voyage = "航次已过期",
  stale_connection = "连接已更新",
  stale_entry = "入场已过期",
  invalid_action = "操作无效",
  weapon_unhandled = "操作暂未接入",
  weapon_rule_failed = "操作处理失败",
}

local function finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function integer(value)
  return finite_number(value) and value == math.floor(value)
end

local function non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function valid_id_list(values)
  if type(values) ~= "table" then
    return nil
  end
  local result = {}
  local seen = {}
  for index = 1, #values do
    local value = values[index]
    if not integer(value) then
      return nil
    end
    local normalized = math.tointeger(value)
    if normalized < 1 or normalized > growth.SKILL_COUNT or seen[normalized] then
      return nil
    end
    seen[normalized] = true
    result[index] = normalized
  end
  for key in pairs(values) do
    if math.type(key) ~= "integer" or key < 1 or key > #values then
      return nil
    end
  end
  return result
end

local function normalize_growth(raw)
  if type(raw) ~= "table"
    or not integer(raw.level)
    or raw.level < 1
    or raw.level > growth.MAX_LEVEL
    or not finite_number(raw.experience)
    or raw.experience < 0
    or math.abs(raw.experience * 4 - math.floor(raw.experience * 4 + 0.5)) > 1e-6 then
    return nil
  end
  local skills = valid_id_list(raw.skills)
  local choices = valid_id_list(raw.choices)
  if not skills or not choices then
    return nil
  end
  if raw.pendingChoices ~= nil
    and (not integer(raw.pendingChoices) or raw.pendingChoices < 0) then
    return nil
  end
  return {
    level = math.tointeger(raw.level),
    experience = raw.experience,
    balance = integer(raw.balance) and math.tointeger(raw.balance) or 0,
    skills = skills,
    choices = choices,
    pendingChoices = math.max(0, math.tointeger(raw.level) - #skills),
  }
end

local function format_amount(value)
  local rounded = math.floor(value * 100 + 0.5) / 100
  if rounded == math.floor(rounded) then
    return tostring(math.tointeger(rounded))
  end
  local text = string.format("%.2f", rounded)
  text = text:gsub("0+$", "")
  return (text:gsub("%.$", ""))
end

local function skill_rank(id, info)
  local first = GROUP_FIRST_IDS[info.group]
  return first and (id - first + 1) or 1
end

local function skill_description(info, stats)
  local group = info.group
  if group == "ram" then
    return string.format("伤害 %d · 自损 %d\n冷却 %d 秒", stats.ram.damage, stats.ram.selfDamage, stats.ram.cooldown)
  elseif group == "repair" or group == "repair_heal" or group == "repair_cooldown" then
    local repair = stats.repair
    if not repair then return "需先学损坏管制" end
    return string.format("清除点燃和链弹\n回复 %d×%d · 冷却 %d 秒", repair.heal, repair.ticks, repair.cooldown)
  elseif group == "torpedo_speed" then
    return string.format("鱼雷速度 %g 米/秒", weapons.snapshot(stats, "torpedo", 0).speed)
  elseif group == "torpedo_reload" then
    return string.format("鱼雷冷却 %d 秒", weapons.cooldown("torpedo", stats.level, stats.learned))
  elseif group == "cannon_reload" then
    return string.format("火炮冷却 %d 秒", weapons.cooldown("cannon", stats.level, stats.learned))
  elseif group == "hull_reinforcement" then
    return string.format("最大生命 %d\n强化加成 %d%%", stats.maxHp, stats.reinforcement)
  end
  return string.format("舰体升至 %d 阶\n单舷 %d 炮 · %d 管鱼雷", stats.hullTier, stats.cannonCount, stats.torpedoCount)
end

local function preview_description(info, growthValue, combat)
  local skills = { table.unpack(growthValue.skills) }
  skills[#skills + 1] = info.id
  return skill_description(info, ship_stats.resolve({
    level = growthValue.level, skills = skills, equipment = combat.equipment, skin = combat.skin,
  }))
end

local function default_description(info)
  if not defaultDescriptions[info.id] then
    local skills, id = {}, info.id
    while id do
      skills[#skills + 1] = id
      id = growth.skill_info(id).prerequisite
    end
    defaultDescriptions[info.id] = skill_description(info, ship_stats.resolve({ level = info.minLevel, skills = skills }))
  end
  return defaultDescriptions[info.id]
end

function skill_view.skill_meta(skillId, customImages)
  local info = growth.skill_info(skillId)
  if not info then
    return nil
  end
  local rank = skill_rank(skillId, info)
  local baseName = GROUP_NAMES[info.group] or ("技能 " .. tostring(skillId))
  local key = string.format("icon_skill_%02d", skillId)
  local entry = official_catalog.get_entry(key)
  local name = entry and type(entry.displayName) == "string" and #entry.displayName > 0
    and entry.displayName or baseName
  return {
    id = skillId,
    group = info.group,
    rank = rank,
    name = name,
    description = default_description(info),
    icon = official_catalog.icon_uri(key, customImages),
  }
end

function skill_view.reason_text(reason, action)
  if reason == "cooldown" and action == "repair" then
    return "损管冷却中"
  elseif reason == "cooldown" and action == "choose_skill" then
    return "选卡请求冷却中"
  end
  if type(reason) == "string" and #reason > 0 then
    return REASON_TEXTS[reason] or reason
  end
  return "操作被拒绝"
end

function skill_view.new(opts)
  return {
    customImages = opts and opts.customImages or nil,
    snapshot = nil,
    runtimeStatus = constants.RECOVERY_STATUS.RECOVERING,
    scopeKey = nil,
    handKey = nil,
    collapsed = false,
    feedback = nil,
    pendingOperation = nil,
    operationSeq = 0,
  }
end

function skill_view.reset(state)
  state.snapshot = nil
  state.runtimeStatus = constants.RECOVERY_STATUS.RECOVERING
  state.scopeKey = nil
  state.handKey = nil
  state.collapsed = false
  state.feedback = nil
  state.pendingOperation = nil
  state.operationSeq = 0
end

local function scope_key(snapshot)
  if type(snapshot) ~= "table" then
    return nil
  end
  return table.concat({
    tostring(snapshot.entryId or ""),
    tostring(snapshot.voyageId or ""),
    tostring(snapshot.connectionEpoch or ""),
  }, "|")
end

local function hand_key(snapshot)
  local combat = type(snapshot) == "table" and snapshot.combat or nil
  local raw = type(combat) == "table" and combat.growth or nil
  local normalized = normalize_growth(raw)
  if not normalized then
    return nil
  end
  return table.concat({
    tostring(normalized.level),
    table.concat(normalized.skills, ","),
    table.concat(normalized.choices, ","),
    tostring(normalized.pendingChoices),
  }, "|")
end

local function repair_snapshot_changed(previous, next)
  if type(previous) ~= "table" or type(next) ~= "table" then
    return false
  end
  local before = type(previous) == "table" and previous.combat or {}
  local after = type(next) == "table" and next.combat or {}
  local beforeDeath = type(before.death) == "table" and before.death or {}
  local afterDeath = type(after.death) == "table" and after.death or {}
  local beforeCooldown = type(before.cooldowns) == "table" and before.cooldowns.repair or nil
  local afterCooldown = type(after.cooldowns) == "table" and after.cooldowns.repair or nil
  if beforeCooldown ~= afterCooldown then
    return true
  end
  if beforeDeath.id ~= afterDeath.id or beforeDeath.reviveAt ~= afterDeath.reviveAt then
    return true
  end
  return finite_number(before.hp) and finite_number(after.hp) and after.hp > before.hp
end

local function operation_expired(operation, nowSeconds)
  if type(operation) ~= "table" then
    return false
  end
  local startedAt = operation.receiptAt or operation.sentAt or nowSeconds
  return finite_number(nowSeconds) and nowSeconds - startedAt >= REQUEST_TIMEOUT_SECONDS
end

function skill_view.prune(state, nowSeconds)
  if state.pendingOperation and operation_expired(state.pendingOperation, nowSeconds) then
    local action = state.pendingOperation.action
    state.pendingOperation = nil
    state.feedback = {
      text = skill_view.reason_text("request_timeout", action),
      reason = "request_timeout",
      kind = "error",
      at = nowSeconds,
    }
    return true
  end
  return false
end

function skill_view.set_recovery_status(state, recoveryStatus)
  state.runtimeStatus = recoveryStatus or constants.RECOVERY_STATUS.RECOVERING
end

function skill_view.apply_snapshot(state, snapshot, _nowSeconds)
  local previousScope = state.scopeKey
  local previousHand = state.handKey
  local previousRepairCombat = state.snapshot
  local nextScope = scope_key(snapshot)
  local nextHand = hand_key(snapshot)
  local scopeChanged = snapshot == nil or nextScope ~= previousScope

  if snapshot == nil then
    state.snapshot = nil
    state.scopeKey = nil
    state.handKey = nil
    state.collapsed = false
    state.feedback = nil
    state.pendingOperation = nil
    return { scopeChanged = true, handChanged = previousHand ~= nil }
  end

  state.snapshot = snapshot
  state.runtimeStatus = snapshot.recoveryStatus or state.runtimeStatus
  state.scopeKey = nextScope
  local handChanged = nextHand ~= nil and nextHand ~= previousHand
  if scopeChanged then
    state.collapsed = false
    state.feedback = nil
    state.pendingOperation = nil
  elseif state.pendingOperation then
    local pendingAction = state.pendingOperation.action
    if handChanged
      or (pendingAction == "repair" and repair_snapshot_changed(previousRepairCombat, snapshot)) then
      state.pendingOperation = nil
    end
  end

  if nextHand then
    state.handKey = nextHand
    if handChanged then
      state.collapsed = false
      state.feedback = nil
    end
  else
    state.handKey = nil
    state.collapsed = false
  end
  return { scopeChanged = scopeChanged, handChanged = handChanged }
end

local function contains_id(values, target)
  for index = 1, #values do
    if values[index] == target then
      return true
    end
  end
  return false
end

function skill_view.project(state, nowSeconds)
  local snapshot = state.snapshot
  local recoveryStatus = state.runtimeStatus
  local combat = type(snapshot) == "table" and snapshot.combat or nil
  local normalized = type(combat) == "table" and normalize_growth(combat.growth) or nil
  local dead = type(combat) == "table"
    and ((combat.death ~= nil and combat.death ~= false) or (finite_number(combat.hp) and combat.hp <= 0))
  local ready = type(snapshot) == "table"
    and recoveryStatus == constants.RECOVERY_STATUS.READY
    and non_empty_string(snapshot.entryId)
    and non_empty_string(snapshot.voyageId)
    and normalized ~= nil
    and not dead

  local pendingCount = 0
  local choices = {}
  local learned = {}
  local firstChoice = false
  local canCollapse = false
  local locksHarbor = false
  local experienceLabel = "0/100"
  local learnedLabel = "已学技能：无"
  local passiveLabel = "撞击未习得 | 损管未习得 | 炮 6s | 雷 10s"
  local ramLabel = "未习得"
  local ramRemaining = 0
  local repairRemaining = 0
  local repairCooldownTotal = 0
  local hasRepairSkill = false
  local sealed = false
  local chooseLocked = state.pendingOperation ~= nil
    and not operation_expired(state.pendingOperation, nowSeconds)

  if normalized then
    pendingCount = math.max(0, normalized.level - #normalized.skills)
    local levelInfo = growth.level_info(normalized.level)
    experienceLabel = normalized.level == growth.MAX_LEVEL and "满级"
      or format_amount(normalized.experience) .. "/" .. tostring(levelInfo.xpToNext)
    for index = 1, #normalized.skills do
      local meta = skill_view.skill_meta(normalized.skills[index], state.customImages)
      if meta then
        learned[#learned + 1] = {
          skillId = meta.id,
          name = meta.name,
          group = meta.group,
          rank = meta.rank,
          description = meta.description,
        }
      end
    end
    local learnedNames = {}
    for index = 1, #learned do
      learnedNames[index] = learned[index].name
    end
    if #learnedNames > 4 then
      learnedLabel = string.format("已学 %d 项 · 最近学习：%s", #learnedNames, table.concat(
        learnedNames, " → ", #learnedNames - 2
      ))
    elseif #learnedNames > 0 then
      learnedLabel = "已学技能：" .. table.concat(learnedNames, " → ")
    end

    local stats, shotCannon, shotTorpedo
    local ok, resolved = pcall(ship_stats.resolve, { level = normalized.level, skills = normalized.skills })
    if ok then
      stats = resolved
      local cannonOk, cannonShot = pcall(weapons.snapshot, stats, "cannon", 0)
      shotCannon = cannonOk and cannonShot or nil
      local torpedoOk, torpedoShot = pcall(weapons.snapshot, stats, "torpedo", 0)
      shotTorpedo = torpedoOk and torpedoShot or nil
    end
    local cooldowns = type(combat.cooldowns) == "table" and combat.cooldowns or {}
    local ramDeadline = finite_number(cooldowns.ram) and cooldowns.ram or 0
    local repairDeadline = finite_number(cooldowns.repair) and cooldowns.repair or 0
    ramRemaining = math.max(0, ramDeadline - (tonumber(nowSeconds) or 0))
    repairRemaining = math.max(0, repairDeadline - (tonumber(nowSeconds) or 0))
    sealed = finite_number(combat.sealedUntil) and combat.sealedUntil > (tonumber(nowSeconds) or 0)
    hasRepairSkill = contains_id(normalized.skills, 10)

    if contains_id(normalized.skills, 1) then
      if ramRemaining > 0.05 then
        ramLabel = string.format("冷却 %.1fs", ramRemaining)
      else
        ramLabel = "就绪"
      end
    end
    if stats and stats.repair then
      repairCooldownTotal = stats.repair.cooldown
    end
    passiveLabel = string.format(
      "撞击：%s | 损管：%s | 炮 %.0fs | 雷 %.0fs",
      ramLabel,
      hasRepairSkill and stats and stats.repair
        and string.format("%d×%d / %ds", stats.repair.heal, stats.repair.ticks, stats.repair.cooldown)
        or "未习得",
      shotCannon and shotCannon.cooldown or 6,
      shotTorpedo and shotTorpedo.cooldown or 10
    )

    firstChoice = pendingCount > 0 and #normalized.skills == 0
    canCollapse = ready and pendingCount > 0 and #normalized.skills > 0
    locksHarbor = ready and firstChoice
    for slot = 1, #normalized.choices do
      local skillId = normalized.choices[slot]
      local meta = skill_view.skill_meta(skillId, state.customImages)
      if meta then
        choices[slot] = {
          index = slot,
          skillId = skillId,
          name = meta.name,
          group = meta.group,
          rank = meta.rank,
          description = preview_description(growth.skill_info(skillId), normalized, combat),
          enabled = ready and pendingCount > 0 and not chooseLocked,
          icon = meta.icon,
        }
      end
    end
  end

  local feedback
  if state.feedback and finite_number(nowSeconds)
    and nowSeconds - (state.feedback.at or nowSeconds) <= FEEDBACK_DURATION_SECONDS then
    feedback = {
      text = state.feedback.text,
      reason = state.feedback.reason,
      kind = state.feedback.kind,
    }
  end

  local needsPrompt = ready and pendingCount > 0
  local open = needsPrompt and not state.collapsed
  local canRepair = ready and hasRepairSkill and repairRemaining <= 0.05 and not sealed and not chooseLocked
  local showRepair = ready
  local repairReason
  if not ready then
    repairReason = dead and "dead" or "session_not_active"
  elseif not hasRepairSkill then
    repairReason = "repair_locked"
  elseif sealed then
    repairReason = "sealed"
  elseif repairRemaining > 0.05 then
    repairReason = "cooldown"
  elseif chooseLocked then
    repairReason = "request_pending"
  end

  local finalRepairLabel = "未习得"
  if ready and hasRepairSkill then
    if dead then
      finalRepairLabel = "已沉船"
    elseif sealed then
      finalRepairLabel = "封印中"
    elseif repairRemaining > 0.05 then
      finalRepairLabel = string.format("%ds", math.ceil(repairRemaining))
    elseif chooseLocked then
      finalRepairLabel = "处理中"
    else
      finalRepairLabel = "就绪"
    end
  end

  local statusLabel
  if dead then
    statusLabel = "已沉船，等待复活"
  elseif not ready then
    statusLabel = "等待主档与航次恢复"
  elseif firstChoice then
    statusLabel = "港内首选    选一项技能后即可出港"
  elseif pendingCount > 0 then
    statusLabel = "选一项技能，或先收起面板继续战斗"
  else
    statusLabel = "当前没有待选技能"
  end

  local pendingPrompt = pendingCount > 0
    and string.format("待选 %d 项 · 展开选卡", pendingCount)
    or ""

  return {
    ready = ready,
    recoveryStatus = recoveryStatus,
    scopeKey = state.scopeKey,
    level = normalized and normalized.level or 0,
    experience = normalized and normalized.experience or 0,
    balance = normalized and normalized.balance or 0,
    experienceLabel = experienceLabel,
    pendingCount = pendingCount,
    pendingChoices = normalized and normalized.pendingChoices or 0,
    choices = choices,
    learned = learned,
    learnedLabel = learnedLabel,
    passiveLabel = passiveLabel,
    statusLabel = statusLabel,
    firstChoice = firstChoice,
    locksHarbor = locksHarbor,
    canCollapse = canCollapse,
    needsPrompt = needsPrompt,
    collapsed = needsPrompt and state.collapsed,
    open = open,
    dead = dead == true,
    canChoose = ready and pendingCount > 0 and #choices > 0 and not chooseLocked,
    chooseLocked = chooseLocked,
    hasRepairSkill = hasRepairSkill,
    showRepair = showRepair,
    canRepair = canRepair,
    repairLocked = not canRepair,
    repairReason = repairReason,
    repairLabel = finalRepairLabel,
    repairCooldownRemaining = repairRemaining,
    repairCooldownTotal = repairCooldownTotal,
    ramCooldownRemaining = ramRemaining,
    ramLabel = ramLabel,
    sealed = sealed,
    pendingPrompt = pendingPrompt,
    feedback = feedback,
    pendingOperation = state.pendingOperation,
  }
end

function skill_view.collapse(state, nowSeconds)
  local view = skill_view.project(state, nowSeconds)
  if not view.open or not view.canCollapse then
    return false, view
  end
  state.collapsed = true
  view.collapsed = true
  view.open = false
  return true, view
end

function skill_view.expand(state, nowSeconds)
  local view = skill_view.project(state, nowSeconds)
  if not view.needsPrompt or not state.collapsed then
    return view.open == true, view
  end
  state.collapsed = false
  view.collapsed = false
  view.open = true
  return true, view
end

local function blocked(reason)
  return { action = "blocked", reason = reason }
end

function skill_view.request_choice(state, choiceIndex, nowSeconds)
  skill_view.prune(state, nowSeconds)
  local view = skill_view.project(state, nowSeconds)
  if not view.ready then
    return blocked(view.dead and "dead" or "session_not_active")
  end
  if not view.open then
    return blocked("panel_collapsed")
  end
  if view.pendingOperation then
    return blocked("request_pending")
  end
  if type(choiceIndex) ~= "number" or choiceIndex % 1 ~= 0 then
    return blocked("invalid_choice")
  end
  local choice = view.choices[choiceIndex]
  if not choice then
    return blocked("invalid_choice")
  end
  if not choice.enabled then
    return blocked("request_pending")
  end
  local normalized = normalize_growth(state.snapshot.combat.growth)
  local choiceNumber = #normalized.skills + 1
  return {
    action = "send_ship_action",
    intent = {
      action = "choose_skill",
      choiceNumber = choiceNumber,
      skillId = choice.skillId,
    },
    choiceIndex = choiceIndex,
    choiceNumber = choiceNumber,
    skillId = choice.skillId,
  }
end

function skill_view.request_repair(state, nowSeconds)
  skill_view.prune(state, nowSeconds)
  local view = skill_view.project(state, nowSeconds)
  if not view.showRepair then
    return blocked(view.dead and "dead" or "session_not_active")
  end
  if view.open then
    return blocked("panel_open")
  end
  if view.pendingOperation then
    return blocked("request_pending")
  end
  if view.repairReason then
    return blocked(view.repairReason)
  end
  return {
    action = "send_ship_action",
    intent = { action = "repair" },
  }
end

local function set_feedback(state, text, reason, kind, nowSeconds)
  state.feedback = {
    text = text,
    reason = reason,
    kind = kind,
    at = nowSeconds,
  }
end

function skill_view.record_send(state, intent, result, nowSeconds)
  state.operationSeq = state.operationSeq + 1
  local action = intent.action
  if type(result) ~= "table" then
    state.pendingOperation = nil
    set_feedback(state, skill_view.reason_text("send_failed", action), "send_failed", "error", nowSeconds)
    return { action = "failed", reason = "send_failed" }
  end
  if result.accepted == false then
    local reason = result.reason or "send_failed"
    state.pendingOperation = nil
    set_feedback(state, skill_view.reason_text(reason, action), reason, "error", nowSeconds)
    return { action = "rejected", reason = reason, operationId = result.operationId }
  end
  local operationId = result.operationId
    or string.format("client-local:%s:%d", tostring(action), state.operationSeq)
  state.pendingOperation = {
    operationId = operationId,
    action = action,
    choiceNumber = intent.choiceNumber,
    skillId = intent.skillId,
    sentAt = nowSeconds,
    accepted = result.accepted == true,
    receiptAt = result.accepted == true and nowSeconds or nil,
  }
  if result.accepted == true then
    set_feedback(
      state,
      action == "repair" and "损管已释放" or "已选择，等待同步",
      nil,
      "success",
      nowSeconds
    )
    return { action = "accepted", operationId = operationId }
  end
  return { action = "sent", operationId = operationId }
end

function skill_view.record_send_failure(state, action, reason, nowSeconds)
  local normalized = reason or "send_failed"
  state.pendingOperation = nil
  set_feedback(state, skill_view.reason_text(normalized, action), normalized, "error", nowSeconds)
  return { action = "failed", reason = normalized }
end

function skill_view.handle_receipt(state, receipt, nowSeconds)
  if type(receipt) ~= "table" then
    return { action = "ignored" }
  end
  local operation = state.pendingOperation
  if not operation then
    return { action = "ignored", reason = "no_pending_operation" }
  end
  if receipt.operationId ~= operation.operationId then
    return { action = "ignored", reason = "operation_mismatch" }
  end
  if type(receipt.accepted) ~= "boolean" then
    return { action = "ignored", reason = "invalid_receipt" }
  end
  if receipt.action ~= nil and receipt.action ~= operation.action then
    return { action = "ignored", reason = "action_mismatch" }
  end
  if receipt.accepted == true then
    operation.accepted = true
    operation.receiptAt = nowSeconds
    set_feedback(
      state,
      operation.action == "repair" and "损管已释放" or "已选择，等待同步",
      nil,
      "success",
      nowSeconds
    )
    return { action = "accepted", operationId = operation.operationId, reason = nil }
  end
  local reason = receipt.reason or "send_failed"
  state.pendingOperation = nil
  set_feedback(state, skill_view.reason_text(reason, operation.action), reason, "error", nowSeconds)
  return { action = "rejected", operationId = operation.operationId, reason = reason }
end

function skill_view.handle_timeout(state, operationId, nowSeconds)
  local operation = state.pendingOperation
  if not operation then
    return { action = "ignored", reason = "no_pending_operation" }
  end
  if operationId ~= nil and operation.operationId ~= operationId then
    return { action = "ignored", reason = "operation_mismatch" }
  end
  state.pendingOperation = nil
  set_feedback(
    state,
    skill_view.reason_text("request_timeout", operation.action),
    "request_timeout",
    "error",
    nowSeconds
  )
  return { action = "timeout", operationId = operation.operationId, reason = "request_timeout" }
end

return skill_view
