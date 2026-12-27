-- 击沉双档四步核对纯规则（#36 / ADR 0005）。零引擎依赖，写操作只作用于传入的 draft。
local profile_schema = require("server.rules.profile_schema")
local growth = require("common.m2.growth")

local kill_settlement = {
  EVENT_TYPE = {
    CLUE = "kill_clue",
    CONFIRM = "kill_death_confirm",
    CREDIT = "kill_credit",
    RECEIPT = "kill_receipt",
    CANCEL = "kill_clue_cancel",
  },
  INCOMING = {
    CLUE_PENDING = "clue_pending",
    CREDITED = "credited",
    CANCELLED = "cancelled",
  },
  OUTGOING = {
    PENDING = "reward_pending",
    CONFIRMED = "confirmed",
  },
}

local function duplicate(reason, receipt)
  return false, { reason = reason, receipt = receipt }
end

-- 赏格倍率表：0/1 杀 1 倍，2～4 杀 1.5/2/2.5，5 杀 3，6～9 杀 3.5～5，10 杀 10，11 杀起按连杀数。
function kill_settlement.bounty_amount(base, streak)
  local count = math.max(0, math.floor(tonumber(streak) or 0))
  if count >= 10 then
    return base * count
  end
  return base * math.max(2, count + 1) // 2
end

function kill_settlement.current_bounty(level, streak)
  return kill_settlement.bounty_amount(growth.level_info(level).baseBounty, streak)
end

function kill_settlement.reward_for_victim(level, streak)
  local info = growth.level_info(level)
  local frozenBounty = kill_settlement.bounty_amount(info.baseBounty, streak)
  return {
    xpQuarters = info.killXp * 4,
    beri = frozenBounty,
    frozenBounty = frozenBounty,
    victimLevel = level,
    victimStreak = math.max(0, math.floor(tonumber(streak) or 0)),
  }
end

function kill_settlement.find_record(records, deathId)
  if type(records) ~= "table" then return nil, nil end
  for index = 1, #records do
    if records[index].deathId == deathId then
      return records[index], index
    end
  end
  return nil, nil
end

local function credit_op_id(deathId)
  return profile_schema.make_event_op_id(kill_settlement.EVENT_TYPE.CREDIT, deathId)
end

kill_settlement.credit_op_id = credit_op_id

local function copy_clue_fields(params)
  return {
    deathId = params.deathId,
    killerAccountKey = params.killerAccountKey,
    killerEntryId = params.killerEntryId,
    killerVoyageId = params.killerVoyageId,
    killerEpoch = params.killerEpoch,
    killerActorKind = params.killerActorKind,
    victimAccountKey = params.victimAccountKey,
    victimEntryId = params.victimEntryId,
    victimVoyageId = params.victimVoyageId,
    victimEpoch = params.victimEpoch,
    victimActorKind = params.victimActorKind,
    victimLevel = params.victimLevel,
    victimStreak = params.victimStreak,
    frozenBounty = params.frozenBounty,
    reviveAtSeconds = params.reviveAtSeconds,
    hitOrder = params.hitOrder,
    xpQuarters = params.xpQuarters,
    beri = params.beri,
  }
end

function kill_settlement.build_clue(params, nowSeconds)
  local record = copy_clue_fields(params)
  record.status = kill_settlement.INCOMING.CLUE_PENDING
  record.registeredAtSeconds = nowSeconds
  return record
end

-- 第 1 步：击沉方档案登记线索，不动余额与经验。已取消线索不能被迟到重试复活。
function kill_settlement.apply_clue(draft, params, nowSeconds)
  local incoming = draft.reconciliation.incomingKills
  local existing = kill_settlement.find_record(incoming, params.deathId)
  if existing then
    if existing.status == kill_settlement.INCOMING.CANCELLED then
      return false, "clue_cancelled"
    end
    return duplicate("kill_clue_exists", {
      deathId = existing.deathId, status = existing.status,
      xpQuarters = existing.xpQuarters, beri = existing.beri,
    })
  end
  local record = kill_settlement.build_clue(params, nowSeconds)
  incoming[#incoming + 1] = record
  return true, {
    deathId = record.deathId, status = record.status,
    xpQuarters = record.xpQuarters, beri = record.beri, hitOrder = record.hitOrder,
  }
end

function kill_settlement.build_outgoing(params, nowSeconds)
  local record = copy_clue_fields(params)
  record.status = kill_settlement.OUTGOING.PENDING
  record.confirmedAtSeconds = nowSeconds
  return record
end

-- 乙档真实死因凭据：pendingDeath 或 deathHistory 中存在同 deathId 且航次一致的记录。
function kill_settlement.find_victim_death(record, deathId, voyageId)
  if type(record) ~= "table" then return nil end
  local pending = record.pendingDeath
  if type(pending) == "table" and pending.deathId == deathId then
    if voyageId == nil or pending.voyageId == nil or pending.voyageId == voyageId then
      return pending, "pendingDeath"
    end
  end
  for _, entry in ipairs(record.deathHistory or {}) do
    if entry.deathId == deathId then
      if voyageId == nil or entry.previousVoyageId == nil or entry.previousVoyageId == voyageId then
        return entry, "deathHistory"
      end
    end
  end
  return nil
end

-- 第 2 步：阵亡方档案确认收款人、固定经验、赏金与待发状态，独立于 pendingDeath 生命周期。
function kill_settlement.apply_confirm(draft, params, nowSeconds)
  local outgoing = draft.reconciliation.outgoingDeaths
  local existing = kill_settlement.find_record(outgoing, params.deathId)
  if existing then
    if existing.killerAccountKey ~= params.killerAccountKey then
      return false, "killer_mismatch"
    end
    return duplicate("outgoing_death_exists", {
      deathId = existing.deathId, status = existing.status,
      xpQuarters = existing.xpQuarters, beri = existing.beri,
    })
  end
  if not kill_settlement.find_victim_death(draft, params.deathId, params.victimVoyageId) then
    return false, "victim_death_not_recorded"
  end
  local record = kill_settlement.build_outgoing(params, nowSeconds)
  outgoing[#outgoing + 1] = record
  return true, {
    deathId = record.deathId, status = record.status,
    xpQuarters = record.xpQuarters, beri = record.beri, hitOrder = record.hitOrder,
  }
end

-- 第 4 步：阵亡方核对击沉方已入账后补写完成回执。
function kill_settlement.apply_receipt(draft, params, nowSeconds)
  local entry = kill_settlement.find_record(draft.reconciliation.outgoingDeaths, params.deathId)
  if not entry then
    return false, "outgoing_not_found"
  end
  if entry.status == kill_settlement.OUTGOING.CONFIRMED then
    return duplicate("kill_receipt_exists", { deathId = entry.deathId, status = entry.status })
  end
  if entry.status ~= kill_settlement.OUTGOING.PENDING then
    return false, "outgoing_status_invalid"
  end
  entry.status = kill_settlement.OUTGOING.CONFIRMED
  entry.receiptConfirmedAtSeconds = nowSeconds
  return true, {
    deathId = entry.deathId, status = entry.status,
    xpQuarters = entry.xpQuarters, beri = entry.beri,
  }
end

function kill_settlement.apply_cancel(draft, params, nowSeconds)
  local entry = kill_settlement.find_record(draft.reconciliation.incomingKills, params.deathId)
  if not entry then
    return false, "clue_not_found"
  end
  if entry.status == kill_settlement.INCOMING.CANCELLED then
    return duplicate("kill_clue_already_cancelled", { deathId = entry.deathId, status = entry.status })
  end
  if entry.status == kill_settlement.INCOMING.CREDITED then
    return false, "kill_already_credited"
  end
  entry.status = kill_settlement.INCOMING.CANCELLED
  entry.cancelReason = params.reason or "victim_record_absent"
  entry.cancelledAtSeconds = nowSeconds
  return true, { deathId = entry.deathId, status = entry.status, cancelReason = entry.cancelReason }
end

function kill_settlement.verify_victim_confirmation(victimRecord, clue)
  if type(victimRecord) ~= "table" or victimRecord.accountKey ~= clue.victimAccountKey then
    return false, "victim_account_mismatch"
  end
  local reconciliation = victimRecord.reconciliation
  local entry = reconciliation and kill_settlement.find_record(reconciliation.outgoingDeaths, clue.deathId)
  if not entry then
    return false, "victim_unconfirmed"
  end
  if entry.killerAccountKey ~= clue.killerAccountKey or entry.killerEntryId ~= clue.killerEntryId then
    return false, "killer_identity_mismatch"
  end
  if entry.victimEntryId ~= clue.victimEntryId then
    return false, "victim_entry_mismatch"
  end
  if entry.xpQuarters ~= clue.xpQuarters or entry.beri ~= clue.beri then
    return false, "reward_amount_mismatch"
  end
  if entry.status ~= kill_settlement.OUTGOING.PENDING
    and entry.status ~= kill_settlement.OUTGOING.CONFIRMED then
    return false, "outgoing_status_invalid"
  end
  return true, entry
end

function kill_settlement.verify_killer_credit(killerRecord, deathId, killerAccountKey)
  if type(killerRecord) ~= "table" then
    return false, "killer_record_missing"
  end
  if killerAccountKey and killerRecord.accountKey ~= killerAccountKey then
    return false, "killer_account_mismatch"
  end
  local reconciliation = killerRecord.reconciliation
  local entry = reconciliation and kill_settlement.find_record(reconciliation.incomingKills, deathId)
  if not entry or entry.status ~= kill_settlement.INCOMING.CREDITED then
    return false, "killer_not_credited"
  end
  return true, entry
end

-- 未确认线索撤销守卫：只在乙档明确释放同代租约或切至更新代次，且查无对应阵亡/待发记录时撤销。
function kill_settlement.can_cancel_clue(victimRead, clue)
  if type(victimRead) ~= "table" or not victimRead.ok then
    return false, "read_failed"
  end
  local record = victimRead.record
  if not victimRead.found or type(record) ~= "table" then
    return false, "victim_profile_missing"
  end
  local reconciliation = record.reconciliation
  if reconciliation and kill_settlement.find_record(reconciliation.outgoingDeaths, clue.deathId) then
    return false, "confirmation_exists"
  end
  if type(record.pendingDeath) == "table" and record.pendingDeath.deathId == clue.deathId then
    return false, "victim_death_pending"
  end
  local lease = record.lease or {}
  local clueEpoch = clue.victimEpoch or 0
  if (lease.epoch or 0) > clueEpoch then
    return true, "victim_epoch_advanced"
  end
  if lease.ownerId == nil and lease.releasedAtSeconds ~= nil and lease.epoch == clue.victimEpoch then
    return true, "victim_lease_released"
  end
  return false, "awaiting_victim_confirmation"
end

return kill_settlement
