-- M4-A1 发布期主档四态兼容检查与迁移纯规则（L1 共享领域层，零引擎依赖）。
-- 不变式：
-- 1. 绝不原地修改入参；任何成功结果均为深拷贝，任何拒绝结果的 profile 恒为 nil。
-- 2. 未知新版档（schemaVersion > supportedSchemaVersion）与关键字段损坏档严禁覆写，输出恢复态保护信号。
-- 3. 顶层与嵌套未知扩展字段一律原样保留，不因兼容迁移或回读裁剪丢失。
local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local growth_rules = require("common.domain.growth")
local equipment_rules = require("common.domain.equipment")
local ship_stats = require("common.domain.ship_stats")
local bounty_rules = require("common.domain.bounty_rules")
local weapons = require("common.domain.weapons")
local activity_catalog = require("common.domain.activity_catalog")
local history_rank_schema = require("common.domain.history_rank_schema")

local schema_compat = {
  LEGACY_SCHEMA_VERSION = 1,
  CURRENT_SCHEMA_VERSION = 3,
  MAX_SAFE_INTEGER = history_rank_schema.MAX_SAFE_INTEGER,
  MAX_IDENTIFIER_BYTES = 160,
  DEFAULT_SHIELD_DURATION_SECONDS = 5,

  PROFILE_STATES = {
    LEGACY = "legacy",
    MISSING_FIELDS = "missing_fields",
    CURRENT = "current",
    UNKNOWN_FUTURE = "unknown_future",
    CORRUPTED = "corrupted",
  },

  RECOVERY_STATES = {
    NONE = "none",
    RECOVERING = constants.RECOVERY_STATUS.RECOVERING,
  },

  REASONS = {
    NOT_A_TABLE = "not_a_table",
    INVALID_PROFILE = "invalid_profile",
    UNSUPPORTED_SCHEMA_VERSION = "unsupported_schema_version",
    CORRUPTED_CORE_FIELD = "corrupted_core_field",
    CORRUPTED_DOMAIN_FIELD = "corrupted_domain_field",
  },
}

local KNOWN_TOP_FIELDS_V2 = {
  schemaVersion = true,
  revision = true,
  accountKey = true,
  actorKind = true,
  storageKey = true,
  isolation = true,
  lease = true,
  testProgress = true,
  processedOps = true,
  growth = true,
  wallet = true,
  reviveCounts = true,
  equipment = true,
  deathHistory = true,
  reconciliation = true,
  entitlements = true,
  pendingDeath = true,
  revivalSpawn = true,
  statistics = true,
}

local KNOWN_TOP_FIELDS = {
  schemaVersion = true,
  revision = true,
  accountKey = true,
  actorKind = true,
  storageKey = true,
  isolation = true,
  lease = true,
  testProgress = true,
  processedOps = true,
  growth = true,
  wallet = true,
  reviveCounts = true,
  equipment = true,
  deathHistory = true,
  reconciliation = true,
  entitlements = true,
  pendingDeath = true,
  revivalSpawn = true,
  statistics = true,
  activity = true,
  historyRank = true,
}

local function known_top_fields_for(version)
  if type(version) == "number" and version < 3 then
    return KNOWN_TOP_FIELDS_V2
  end
  return KNOWN_TOP_FIELDS
end

local RECONCILIATION_INT_FIELDS = {
  "hitOrder",
  "xpQuarters",
  "beri",
  "victimEpoch",
  "killerEpoch",
  "killerLevel",
  "victimLevel",
  "victimStreak",
  "frozenBounty",
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_valid_identifier(value)
  return type(value) == "string" and #value > 0 and #value <= schema_compat.MAX_IDENTIFIER_BYTES
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_integer_number(value)
  return history_rank_schema.is_valid_integer(value)
end

local function is_non_negative_integer(value)
  return is_integer_number(value) and value >= 0
end

local function is_non_negative_number(value)
  return is_finite_number(value) and value >= 0
end

local function is_positive_integer(value)
  return is_integer_number(value) and value >= 1
end

local function is_dense_sequence(value, validate_item)
  if type(value) ~= "table" then
    return false
  end
  local maxIndex = 0
  for key in pairs(value) do
    if type(key) ~= "number" or not is_positive_integer(key) then
      return false
    end
    if key > maxIndex then
      maxIndex = key
    end
  end
  for index = 1, maxIndex do
    local item = value[index]
    if item == nil or (validate_item and not validate_item(item)) then
      return false
    end
  end
  return true
end

local function is_unique_positive_integer_sequence(value)
  local seen = {}
  return is_dense_sequence(value, function(item)
    if not is_positive_integer(item) or seen[item] then
      return false
    end
    seen[item] = true
    return true
  end)
end

function schema_compat.deep_copy(value, fromStorage)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[schema_compat.deep_copy(key, false)] = schema_compat.deep_copy(item, fromStorage)
  end
  -- SE DataStore 回读的非空数组会附带 __count；仅在剥离后仍为稠密序列时清除，避免误伤未知业务对象。
  if fromStorage and #copy > 0 and copy.__count == #copy then
    copy.__count = nil
    if not is_dense_sequence(copy) then
      copy.__count = value.__count
    end
  end
  return copy
end

function schema_compat.deep_equals(a, b)
  if type(a) ~= type(b) then
    return false
  end
  if type(a) ~= "table" then
    return a == b
  end
  for key, value in pairs(a) do
    if not schema_compat.deep_equals(value, b[key]) then
      return false
    end
  end
  for key in pairs(b) do
    if a[key] == nil then
      return false
    end
  end
  return true
end

local function collect_unknown_top_fields(record, supportedVersion)
  local unknown = {}
  if type(record) ~= "table" then
    return unknown
  end
  local known = known_top_fields_for(supportedVersion)
  for key in pairs(record) do
    if not known[key] then
      unknown[#unknown + 1] = tostring(key)
    end
  end
  table.sort(unknown)
  return unknown
end

local function normalize_empty_counted_sequence(value)
  if type(value) ~= "table" then
    return value
  end
  local firstKey = next(value)
  if firstKey == "__count" and value[firstKey] == 0 and next(value, firstKey) == nil then
    return {}
  end
  return value
end

local function normalize_sequence_field(container, field)
  if type(container) ~= "table" or container[field] == nil then
    return
  end
  container[field] = normalize_empty_counted_sequence(container[field])
end

local function normalize_stored_sequences(draft)
  normalize_sequence_field(draft, "deathHistory")
  if type(draft.activity) == "table" then
    normalize_sequence_field(draft.activity.signIn, "claimedHistory")
  end
  normalize_sequence_field(draft.growth, "skills")
  normalize_sequence_field(draft.growth, "choices")
  normalize_sequence_field(draft.equipment, "owned")
  normalize_sequence_field(draft.reconciliation, "incomingKills")
  normalize_sequence_field(draft.reconciliation, "outgoingDeaths")
  if type(draft.entitlements) == "table" then
    -- 旧账本向 SE 空数组追加记录后仍可能附带 __count=0，剥离后交由稠密序列校验。
    for _, field in ipairs({ "pendingVerifications", "revocationRecords" }) do
      local entries = draft.entitlements[field]
      if type(entries) == "table" and entries.__count == 0 then
        entries.__count = nil
      end
    end
  end
  if type(draft.pendingDeath) == "table" then
    normalize_sequence_field(draft.pendingDeath, "skills")
    normalize_sequence_field(draft.pendingDeath, "choices")
    normalize_sequence_field(draft.pendingDeath, "postDeathRewards")
    normalize_sequence_field(draft.pendingDeath, "pauseReasons")
    normalize_sequence_field(draft.pendingDeath.growthSnapshot, "skills")
    normalize_sequence_field(draft.pendingDeath.growthSnapshot, "choices")
  end
end

local function default_wallet()
  return { diamondBalance = 0, beriBalance = 0 }
end

local function default_revive_counts()
  return { revive_now = 0, revive_safe = 0 }
end

local function default_reconciliation()
  return { incomingKills = {}, outgoingDeaths = {} }
end

local function default_entitlements()
  return {
    autoAimOwned = false,
    autoAimEnabled = false,
    packs = {},
    skins = {},
    creditedCounts = {},
    deliveryEvidence = {},
    pendingVerifications = {},
    revocationRecords = {},
    pendingReconcile = false,
  }
end

local function default_permanent_task_claimed()
  local claimed = {}
  for _, id in ipairs(activity_catalog.PERMANENT_TASK_ORDER) do
    claimed[id] = false
  end
  return claimed
end

local function default_activity()
  return {
    schemaVersion = 1,
    grantedTotals = {
      diamonds = 0,
      beri = 0,
    },
    signIn = {
      claimedDays = 0,
      lastClaimDayIndex = nil,
      lastClaimDayKey = nil,
      claimedByDayKey = {},
      claimedHistory = {},
    },
    dailyShare = {
      claimedByDayKey = {},
      claimedCount = 0,
    },
    permanentTasks = {
      claimed = default_permanent_task_claimed(),
      pendingVerification = {},
    },
    invite = {
      highestObservedCount = 0,
      claimedThresholds = {},
      totalGrantedDiamonds = 0,
    },
    fanClub = {
      claimedHighestLevel = 0,
      highestObservedLevel = 0,
      totalGrantedBeri = 0,
      pendingVerification = nil,
    },
  }
end

local function default_history_rank()
  local stats = history_rank_schema.new_history_stats()
  return {
    revision = 0,
    dirtyBoards = {},
    boardRevisions = stats.boardRevisions,
    syncedRevisions = stats.syncedRevisions,
  }
end

local function sync_history_rank_from_statistics(draft)
  local counts = type(draft.statistics) == "table" and type(draft.statistics.history) == "table"
    and draft.statistics.history or {}
  local rank = draft.historyRank
  local current = history_rank_schema.extract_board_values(history_rank_schema.new_history_stats({
    totalKills = counts.kills,
    totalDeaths = counts.deaths,
    maxBounty = counts.maxBounty,
    totalBounty = counts.bountyEarned,
  }))
  local rev = math.floor(draft.revision)
  for _, id in ipairs(history_rank_schema.BOARD_ORDER) do
    if current[id] ~= 0 then
      rank.revision = rev
      rank.boardRevisions[id] = rev
      rank.dirtyBoards[id] = true
    end
  end
end

local function empty_stats()
  return { kills = 0, deaths = 0, bestStreak = 0, maxBounty = 0, bountyEarned = 0 }
end

local function restore_statistics(draft)
  local history = empty_stats()
  local voyages = {}
  history.deaths = #draft.deathHistory + (draft.pendingDeath and 1 or 0)
  history.maxBounty = bounty_rules.current_bounty(math.floor(draft.growth.level), 0)
  if draft.pendingDeath then
    history.maxBounty = math.max(history.maxBounty, math.floor(draft.pendingDeath.frozenBounty or 0))
  end
  for _, item in ipairs(draft.reconciliation.incomingKills) do
    if item.status == "credited" then
      local voyage = item.killerVoyageId or item.deathId
      voyages[voyage] = (voyages[voyage] or 0) + 1
      history.kills = history.kills + 1
      if not item.bountyPending then
        history.bountyEarned = history.bountyEarned + math.floor(item.beri or 0)
      end
      history.bestStreak = math.max(history.bestStreak, voyages[voyage])
      local op = draft.processedOps["kill_credit:" .. item.deathId]
      local result = type(op) == "table" and op.result or nil
      local rawLevel = type(result) == "table" and result.levelAfter or nil
      if is_positive_integer(rawLevel) and rawLevel <= growth_rules.MAX_LEVEL then
        local levelAfter = math.floor(rawLevel)
        history.maxBounty = math.max(history.maxBounty, bounty_rules.current_bounty(levelAfter, voyages[voyage]))
      end
    end
  end
  for _, item in ipairs(draft.reconciliation.outgoingDeaths) do
    history.maxBounty = math.max(history.maxBounty, math.floor(item.frozenBounty or 0))
    history.bestStreak = math.max(history.bestStreak, math.floor(item.victimStreak or 0))
  end
  return { history = history, entry = empty_stats() }
end

local function is_product_count_key(key)
  if type(key) ~= "string" then
    return false
  end
  local baseId = key:match("^[^:]+")
  return catalog.is_valid_business_id(baseId)
end

local function validate_growth_fields(growth)
  return type(growth) == "table"
    and is_positive_integer(growth.level)
    and growth.level <= growth_rules.MAX_LEVEL
    and is_non_negative_integer(growth.xpQuarters)
    and growth.xpQuarters <= growth_rules.level_info(math.floor(growth.level)).xpToNext * 4
    and is_unique_positive_integer_sequence(growth.skills)
    and is_unique_positive_integer_sequence(growth.choices)
    and growth_rules.valid_selection(growth)
end

local function validate_equipment_fields(equipment)
  return type(equipment) == "table"
    and is_unique_positive_integer_sequence(equipment.owned)
    and (equipment.skinKey == nil or is_valid_identifier(ship_stats.normalize_skin_key(equipment.skinKey)))
    and is_integer_number(equipment.ammoId)
    and weapons.is_cannon_ammo(math.floor(equipment.ammoId))
end

local function validate_revive_counts(value)
  return type(value) == "table"
    and is_non_negative_integer(value.revive_now)
    and is_non_negative_integer(value.revive_safe)
end

local function validate_post_death_rewards(rewards)
  return is_dense_sequence(rewards, function(entry)
    return type(entry) == "table"
      and is_non_negative_integer(entry.xpQuarters)
      and (entry.beri == nil or is_non_negative_integer(entry.beri))
      and (entry.hitOrder == nil or is_non_negative_integer(entry.hitOrder))
      and (entry.businessId == nil or is_non_empty_string(entry.businessId))
      and (entry.eventType == nil or is_non_empty_string(entry.eventType))
  end)
end

local function is_valid_pause_reasons(reasons)
  if type(reasons) ~= "table" then
    return false
  end
  for key, value in pairs(reasons) do
    local isCountMarker = key == "__count" and is_non_negative_integer(value)
    if not isCountMarker and (type(key) ~= "string" or #key == 0 or value ~= true) then
      return false
    end
  end
  return true
end

local function validate_pending_death(pending)
  return type(pending) == "table"
    and is_valid_identifier(pending.deathId)
    and pending.status == "pending"
    and validate_growth_fields(pending)
    and (pending.growthSnapshot == nil or validate_growth_fields(pending.growthSnapshot))
    and (pending.postDeathRewards == nil or validate_post_death_rewards(pending.postDeathRewards))
    and (pending.reviveAtSeconds == nil or is_finite_number(pending.reviveAtSeconds))
    and (pending.frozenAtSeconds == nil or is_finite_number(pending.frozenAtSeconds))
    and (pending.hitOrder == nil or is_non_negative_integer(pending.hitOrder))
    and (pending.voyageId == nil or is_valid_identifier(pending.voyageId))
    and (pending.entryId == nil or is_valid_identifier(pending.entryId))
    and (pending.remainingSeconds == nil or is_non_negative_number(pending.remainingSeconds))
    and (pending.timerAnchorSeconds == nil or is_finite_number(pending.timerAnchorSeconds))
    and (pending.pausedAtSeconds == nil or is_finite_number(pending.pausedAtSeconds))
    and (pending.frozenBounty == nil or is_non_negative_integer(pending.frozenBounty))
    and (pending.pauseReasons == nil or is_valid_pause_reasons(pending.pauseReasons))
end

local function validate_death_history_entry(entry)
  if type(entry) ~= "table" or not is_non_empty_string(entry.deathId) then
    return false
  end
  if entry.beforePenalty ~= nil then
    local bp = entry.beforePenalty
    if type(bp) ~= "table"
      or not is_positive_integer(bp.level)
      or bp.level > growth_rules.MAX_LEVEL
      or not is_non_negative_integer(bp.xpQuarters)
      or bp.xpQuarters > growth_rules.level_info(math.floor(bp.level)).xpToNext * 4 then
      return false
    end
    if bp.retainedSkill ~= nil then
      if bp.level ~= 1
        or not is_positive_integer(bp.retainedSkill)
        or not growth_rules.is_legal(math.floor(bp.retainedSkill), {}, 1) then
        return false
      end
    end
  end
  return (entry.settlementMode == nil or is_non_empty_string(entry.settlementMode))
    and (entry.route == nil or is_non_empty_string(entry.route))
    and (entry.requestId == nil or is_non_empty_string(entry.requestId))
    and (entry.opId == nil or is_non_empty_string(entry.opId))
    and (entry.entryId == nil or is_non_empty_string(entry.entryId))
    and (entry.newVoyageId == nil or is_valid_identifier(entry.newVoyageId))
    and (entry.previousVoyageId == nil or is_valid_identifier(entry.previousVoyageId))
    and (entry.settledAtSeconds == nil or is_finite_number(entry.settledAtSeconds))
    and (entry.receiveSeq == nil or is_non_negative_integer(entry.receiveSeq))
    and (entry.hitOrder == nil or is_non_negative_integer(entry.hitOrder))
    and (entry.removedSkill == nil or is_positive_integer(entry.removedSkill))
    and (entry.spentReviveCount == nil or is_non_negative_integer(entry.spentReviveCount))
end

local function validate_revival_spawn(value)
  return type(value) == "table"
    and is_non_empty_string(value.deathId)
    and is_valid_identifier(value.voyageId)
    and is_non_empty_string(value.settlementMode)
    and type(value.spawnedConfirmed) == "boolean"
    and (value.voyageEnded == nil or type(value.voyageEnded) == "boolean")
    and is_finite_number(value.committedAtSeconds)
    and (value.shieldDurationSeconds == nil or is_non_negative_number(value.shieldDurationSeconds))
    and (value.firstSpawnAtSeconds == nil or is_finite_number(value.firstSpawnAtSeconds))
    and (value.shieldUntilSeconds == nil or is_finite_number(value.shieldUntilSeconds))
end

local function validate_reconciliation_records(records)
  return is_dense_sequence(records, function(entry)
    return type(entry) == "table"
      and is_non_empty_string(entry.deathId)
      and (entry.status == nil or is_non_empty_string(entry.status))
      and (entry.hitOrder == nil or is_non_negative_integer(entry.hitOrder))
      and (entry.xpQuarters == nil or is_non_negative_integer(entry.xpQuarters))
      and (entry.beri == nil or is_non_negative_integer(entry.beri))
      and (entry.victimAccountKey == nil or is_non_empty_string(entry.victimAccountKey))
      and (entry.victimEntryId == nil or is_non_empty_string(entry.victimEntryId))
      and (entry.killerAccountKey == nil or is_non_empty_string(entry.killerAccountKey))
      and (entry.killerEntryId == nil or is_non_empty_string(entry.killerEntryId))
      and (entry.victimVoyageId == nil or is_non_empty_string(entry.victimVoyageId))
      and (entry.killerVoyageId == nil or is_non_empty_string(entry.killerVoyageId))
      and (entry.victimActorKind == nil or is_non_empty_string(entry.victimActorKind))
      and (entry.killerActorKind == nil or is_non_empty_string(entry.killerActorKind))
      and (entry.victimEpoch == nil or is_non_negative_integer(entry.victimEpoch))
      and (entry.killerEpoch == nil or is_non_negative_integer(entry.killerEpoch))
      and (entry.killerLevel == nil or (is_positive_integer(entry.killerLevel)
        and entry.killerLevel <= growth_rules.MAX_LEVEL))
      and (entry.victimLevel == nil or is_positive_integer(entry.victimLevel))
      and (entry.victimStreak == nil or is_non_negative_integer(entry.victimStreak))
      and (entry.frozenBounty == nil or is_non_negative_integer(entry.frozenBounty))
      and (entry.reviveAtSeconds == nil or is_finite_number(entry.reviveAtSeconds))
      and (entry.bountyPending == nil or type(entry.bountyPending) == "boolean")
      and (entry.deferredUntilRevival == nil or type(entry.deferredUntilRevival) == "boolean")
      and (entry.cancelReason == nil or is_non_empty_string(entry.cancelReason))
      and (entry.confirmedAtSeconds == nil or is_finite_number(entry.confirmedAtSeconds))
      and (entry.registeredAtSeconds == nil or is_finite_number(entry.registeredAtSeconds))
      and (entry.creditedAtSeconds == nil or is_finite_number(entry.creditedAtSeconds))
      and (entry.receiptConfirmedAtSeconds == nil or is_finite_number(entry.receiptConfirmedAtSeconds))
      and (entry.cancelledAtSeconds == nil or is_finite_number(entry.cancelledAtSeconds))
  end)
end

local function validate_shop_records(entitlements)
  if type(entitlements.packs) ~= "table" then
    return false
  end
  for id, pack in pairs(entitlements.packs) do
    local item = catalog.get_default_item(id)
    if not item or not item.pack or type(pack) ~= "table"
      or type(pack.shown) ~= "boolean"
      or type(pack.purchased) ~= "boolean"
      or type(pack.granted) ~= "boolean"
      or (pack.granted and not pack.purchased) then
      return false
    end
  end
  if type(entitlements.skins) ~= "table" then
    return false
  end
  for id, skin in pairs(entitlements.skins) do
    local item = catalog.get_default_item(id)
    if not item or not item.diamondPrice or type(skin) ~= "table"
      or not is_non_negative_integer(skin.paid)
      or type(skin.gold) ~= "boolean"
      or type(skin.refunded) ~= "boolean"
      or (skin.refunded and not skin.gold)
      or (not skin.gold and skin.paid == 0) then
      return false
    end
  end
  return true
end

local function validate_entitlements(entitlements)
  if type(entitlements) ~= "table" then
    return false
  end
  if type(entitlements.autoAimOwned) ~= "boolean"
    or type(entitlements.autoAimEnabled) ~= "boolean"
    or not validate_shop_records(entitlements)
    or type(entitlements.creditedCounts) ~= "table"
    or type(entitlements.deliveryEvidence) ~= "table"
    or not is_dense_sequence(entitlements.pendingVerifications)
    or not is_dense_sequence(entitlements.revocationRecords)
    or type(entitlements.pendingReconcile) ~= "boolean" then
    return false
  end
  for key, value in pairs(entitlements.creditedCounts) do
    if is_product_count_key(key) and not is_non_negative_integer(tonumber(value)) then
      return false
    end
  end
  return true
end

local function validate_stats_block(stats)
  return type(stats) == "table"
    and is_non_negative_integer(stats.kills)
    and is_non_negative_integer(stats.deaths)
    and is_non_negative_integer(stats.bestStreak)
    and is_non_negative_integer(stats.maxBounty)
    and is_non_negative_integer(stats.bountyEarned)
end

local function validate_history_rank(rank, profileRevision)
  if type(rank) ~= "table"
    or not is_non_negative_integer(rank.revision)
    or rank.revision > profileRevision
    or type(rank.boardRevisions) ~= "table"
    or type(rank.syncedRevisions) ~= "table"
    or type(rank.dirtyBoards) ~= "table" then
    return false
  end
  for _, id in ipairs(history_rank_schema.BOARD_ORDER) do
    local revision = rank.boardRevisions[id]
    local synced = rank.syncedRevisions[id]
    if not is_non_negative_integer(revision)
      or not is_non_negative_integer(synced)
      or revision > rank.revision
      or synced > revision
      or (rank.dirtyBoards[id] == true) ~= (revision > synced) then
      return false
    end
  end
  return true
end

local function validate_activity_sign_in(sign)
  return type(sign) == "table"
    and is_non_negative_integer(sign.claimedDays)
    and sign.claimedDays <= activity_catalog.SIGN_IN_MAX_DAYS
    and type(sign.claimedByDayKey) == "table"
    and is_dense_sequence(sign.claimedHistory)
    and #sign.claimedHistory == sign.claimedDays
end

local function validate_activity_tasks(tasks)
  if type(tasks) ~= "table"
    or type(tasks.claimed) ~= "table"
    or type(tasks.pendingVerification) ~= "table" then
    return false
  end
  for _, id in ipairs(activity_catalog.PERMANENT_TASK_ORDER) do
    if type(tasks.claimed[id]) ~= "boolean" then
      return false
    end
  end
  local pending = tasks.pendingVerification.subscribe
  return pending == nil or type(pending) == "table"
end

local function validate_activity_social(invite, fan)
  return type(invite) == "table"
    and is_non_negative_integer(invite.highestObservedCount)
    and type(invite.claimedThresholds) == "table"
    and type(fan) == "table"
    and is_non_negative_integer(fan.claimedHighestLevel)
    and is_non_negative_integer(fan.highestObservedLevel)
    and (fan.pendingVerification == nil or type(fan.pendingVerification) == "table")
end

local function validate_activity(state)
  if type(state) ~= "table" or state.schemaVersion ~= 1 then
    return false
  end
  local share = state.dailyShare
  return type(share) == "table"
    and is_non_negative_integer(share.claimedCount)
    and type(share.claimedByDayKey) == "table"
    and validate_activity_sign_in(state.signIn)
    and validate_activity_tasks(state.permanentTasks)
    and validate_activity_social(state.invite, state.fanClub)
end

local function validate_core_fields(draft)
  if not is_positive_integer(draft.revision) then
    return false
  end
  if type(draft.lease) ~= "table" then
    return false
  end
  if not is_positive_integer(draft.lease.epoch) or not is_finite_number(draft.lease.expiresAtSeconds) then
    return false
  end
  if draft.lease.ownerId ~= nil and not is_non_empty_string(draft.lease.ownerId) then
    return false
  end
  if type(draft.processedOps) ~= "table" then
    return false
  end
  if draft.accountKey ~= nil and not is_non_empty_string(draft.accountKey) then
    return false
  end
  if draft.actorKind ~= nil
    and draft.actorKind ~= constants.ACTOR_KINDS.PLAYER
    and draft.actorKind ~= constants.ACTOR_KINDS.LOCAL_BOT then
    return false
  end
  if draft.storageKey ~= nil and not is_non_empty_string(draft.storageKey) then
    return false
  end
  return true
end

local function validate_domain_fields(draft)
  if not is_non_negative_integer(draft.testProgress) then
    return false
  end
  if type(draft.wallet) ~= "table"
    or not is_non_negative_integer(draft.wallet.diamondBalance)
    or not is_non_negative_integer(draft.wallet.beriBalance) then
    return false
  end
  if not validate_growth_fields(draft.growth) then
    return false
  end
  if not validate_equipment_fields(draft.equipment) then
    return false
  end
  if not validate_revive_counts(draft.reviveCounts) then
    return false
  end
  if not is_dense_sequence(draft.deathHistory, validate_death_history_entry) then
    return false
  end
  if type(draft.reconciliation) ~= "table"
    or not validate_reconciliation_records(draft.reconciliation.incomingKills)
    or not validate_reconciliation_records(draft.reconciliation.outgoingDeaths) then
    return false
  end
  if not validate_entitlements(draft.entitlements) then
    return false
  end
  if draft.pendingDeath ~= nil and not validate_pending_death(draft.pendingDeath) then
    return false
  end
  if draft.revivalSpawn ~= nil and not validate_revival_spawn(draft.revivalSpawn) then
    return false
  end
  -- 与 profile_schema.validate_profile 保持一致：statistics 为 nil 时合法，存在时联动校验 lease.entryId。
  if draft.statistics ~= nil then
    if type(draft.statistics) ~= "table"
      or not validate_stats_block(draft.statistics.entry)
      or not validate_stats_block(draft.statistics.history)
      or (draft.lease.entryId ~= nil and not is_non_empty_string(draft.lease.entryId)) then
      return false
    end
  end
  if draft.schemaVersion >= 3 then
    if not validate_history_rank(draft.historyRank, draft.revision)
      or not validate_activity(draft.activity) then
      return false
    end
  end
  return true
end

local function fill_table_defaults(draft, field, defaults, repaired)
  local current = draft[field]
  if current == nil then
    draft[field] = defaults
    repaired[#repaired + 1] = field
    return true
  end
  if type(current) ~= "table" then
    return false
  end
  local keys = {}
  for key in pairs(defaults) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for index = 1, #keys do
    local key = keys[index]
    if current[key] == nil then
      current[key] = defaults[key]
      repaired[#repaired + 1] = field .. "." .. key
    end
  end
  return true
end

local function repair_growth_defaults(draft, repaired)
  if draft.growth == nil then
    draft.growth = growth_rules.new()
    repaired[#repaired + 1] = "growth"
    return true
  end
  if type(draft.growth) ~= "table" then
    return false
  end
  local g = draft.growth
  if g.level == nil then
    g.level = 1
    repaired[#repaired + 1] = "growth.level"
  end
  if g.xpQuarters == nil then
    g.xpQuarters = 0
    repaired[#repaired + 1] = "growth.xpQuarters"
  end
  if g.skills == nil then
    g.skills = {}
    repaired[#repaired + 1] = "growth.skills"
  end
  if g.choices == nil then
    if type(g.skills) == "table" and #g.skills > 0 then
      g.choices = {}
    elseif g.level == 1 and type(g.skills) == "table" and #g.skills == 0 then
      g.choices = growth_rules.new().choices
    else
      g.choices = {}
    end
    repaired[#repaired + 1] = "growth.choices"
  end
  return true
end

local function repair_optional_subrecords(draft, repaired)
  if draft.pendingDeath ~= nil then
    if type(draft.pendingDeath) ~= "table" then
      return false
    end
    if draft.pendingDeath.status == nil then
      draft.pendingDeath.status = "pending"
      repaired[#repaired + 1] = "pendingDeath.status"
    end
    if draft.pendingDeath.postDeathRewards == nil then
      draft.pendingDeath.postDeathRewards = {}
      repaired[#repaired + 1] = "pendingDeath.postDeathRewards"
    end
    if draft.pendingDeath.pauseReasons == nil then
      draft.pendingDeath.pauseReasons = {}
      repaired[#repaired + 1] = "pendingDeath.pauseReasons"
    end
  end
  if draft.revivalSpawn ~= nil then
    if type(draft.revivalSpawn) ~= "table" then
      return false
    end
    if draft.revivalSpawn.shieldDurationSeconds == nil then
      draft.revivalSpawn.shieldDurationSeconds = schema_compat.DEFAULT_SHIELD_DURATION_SECONDS
      repaired[#repaired + 1] = "revivalSpawn.shieldDurationSeconds"
    end
  end
  return true
end

local function repair_missing_fields(draft)
  local repaired = {}
  if draft.testProgress == nil then
    draft.testProgress = 0
    repaired[#repaired + 1] = "testProgress"
  end
  if not fill_table_defaults(draft, "wallet", default_wallet(), repaired) then
    return false, repaired
  end
  if not repair_growth_defaults(draft, repaired) then
    return false, repaired
  end
  if not fill_table_defaults(draft, "equipment", equipment_rules.new(), repaired) then
    return false, repaired
  end
  if not fill_table_defaults(draft, "reviveCounts", default_revive_counts(), repaired) then
    return false, repaired
  end
  if draft.deathHistory == nil then
    draft.deathHistory = {}
    repaired[#repaired + 1] = "deathHistory"
  elseif type(draft.deathHistory) ~= "table" then
    return false, repaired
  end
  if not fill_table_defaults(draft, "reconciliation", default_reconciliation(), repaired) then
    return false, repaired
  end
  if not fill_table_defaults(draft, "entitlements", default_entitlements(), repaired) then
    return false, repaired
  end
  if not repair_optional_subrecords(draft, repaired) then
    return false, repaired
  end
  return true, repaired
end

local function normalize_indices(values)
  for index = 1, #values do
    values[index] = math.floor(values[index])
  end
end

local function normalize_growth(value)
  value.level = math.floor(value.level)
  value.xpQuarters = math.floor(value.xpQuarters)
  normalize_indices(value.skills)
  normalize_indices(value.choices)
end

local function normalize_stats_block(stats)
  stats.kills = math.floor(stats.kills)
  stats.deaths = math.floor(stats.deaths)
  stats.bestStreak = math.floor(stats.bestStreak)
  stats.maxBounty = math.floor(stats.maxBounty)
  stats.bountyEarned = math.floor(stats.bountyEarned)
end

local function normalize_pending_death_integers(pending)
  normalize_growth(pending)
  if pending.growthSnapshot then
    normalize_growth(pending.growthSnapshot)
  end
  if pending.hitOrder ~= nil then
    pending.hitOrder = math.floor(pending.hitOrder)
  end
  if pending.frozenBounty ~= nil then
    pending.frozenBounty = math.floor(pending.frozenBounty)
  end
  for _, reward in ipairs(pending.postDeathRewards) do
    reward.xpQuarters = math.floor(reward.xpQuarters)
    if reward.beri ~= nil then
      reward.beri = math.floor(reward.beri)
    end
    if reward.hitOrder ~= nil then
      reward.hitOrder = math.floor(reward.hitOrder)
    end
  end
end

local function normalize_history_and_reconciliation_integers(draft)
  for _, death in ipairs(draft.deathHistory) do
    if death.beforePenalty then
      death.beforePenalty.level = math.floor(death.beforePenalty.level)
      death.beforePenalty.xpQuarters = math.floor(death.beforePenalty.xpQuarters)
      if death.beforePenalty.retainedSkill ~= nil then
        death.beforePenalty.retainedSkill = math.floor(death.beforePenalty.retainedSkill)
      end
    end
    if death.hitOrder ~= nil then
      death.hitOrder = math.floor(death.hitOrder)
    end
    if death.receiveSeq ~= nil then
      death.receiveSeq = math.floor(death.receiveSeq)
    end
    if death.removedSkill ~= nil then
      death.removedSkill = math.floor(death.removedSkill)
    end
    if death.spentReviveCount ~= nil then
      death.spentReviveCount = math.floor(death.spentReviveCount)
    end
  end
  for _, field in ipairs({ "incomingKills", "outgoingDeaths" }) do
    for _, entry in ipairs(draft.reconciliation[field]) do
      for _, key in ipairs(RECONCILIATION_INT_FIELDS) do
        if type(entry[key]) == "number" then
          entry[key] = math.floor(entry[key])
        end
      end
    end
  end
end

local function fill_nested_defaults(container, prefix, field, defaults, repaired)
  local current = container[field]
  if current == nil then
    container[field] = defaults
    repaired[#repaired + 1] = prefix .. "." .. field
    return true
  end
  if type(current) ~= "table" then
    return false
  end
  local keys = {}
  for key in pairs(defaults) do
    keys[#keys + 1] = key
  end
  table.sort(keys)
  for index = 1, #keys do
    local key = keys[index]
    if current[key] == nil then
      current[key] = defaults[key]
      repaired[#repaired + 1] = prefix .. "." .. field .. "." .. key
    end
  end
  return true
end

local function repair_activity_defaults(draft, repaired)
  if draft.activity == nil then
    draft.activity = default_activity()
    repaired[#repaired + 1] = "activity"
    return true
  end
  if type(draft.activity) ~= "table" then
    return false
  end
  local act = draft.activity
  if act.schemaVersion == nil then
    act.schemaVersion = 1
    repaired[#repaired + 1] = "activity.schemaVersion"
  end
  local defaults = default_activity()
  if not fill_nested_defaults(act, "activity", "grantedTotals", defaults.grantedTotals, repaired) then
    return false
  end
  if not fill_nested_defaults(act, "activity", "signIn", {
    claimedDays = 0,
    claimedByDayKey = {},
    claimedHistory = {},
  }, repaired) then
    return false
  end
  if not fill_nested_defaults(act, "activity", "dailyShare", defaults.dailyShare, repaired) then
    return false
  end
  if act.permanentTasks == nil then
    act.permanentTasks = defaults.permanentTasks
    repaired[#repaired + 1] = "activity.permanentTasks"
  elseif type(act.permanentTasks) ~= "table" then
    return false
  else
    if not fill_nested_defaults(
      act.permanentTasks,
      "activity.permanentTasks",
      "claimed",
      default_permanent_task_claimed(),
      repaired
    ) then
      return false
    end
    if act.permanentTasks.pendingVerification == nil then
      act.permanentTasks.pendingVerification = {}
      repaired[#repaired + 1] = "activity.permanentTasks.pendingVerification"
    elseif type(act.permanentTasks.pendingVerification) ~= "table" then
      return false
    end
  end
  if not fill_nested_defaults(act, "activity", "invite", defaults.invite, repaired) then
    return false
  end
  if not fill_nested_defaults(act, "activity", "fanClub", {
    claimedHighestLevel = 0,
    highestObservedLevel = 0,
    totalGrantedBeri = 0,
  }, repaired) then
    return false
  end
  return true
end

local function repair_history_rank_defaults(draft, repaired)
  if draft.historyRank == nil then
    draft.historyRank = default_history_rank()
    sync_history_rank_from_statistics(draft)
    repaired[#repaired + 1] = "historyRank"
    return true
  end
  if type(draft.historyRank) ~= "table" then
    return false
  end
  local rank = draft.historyRank
  if rank.revision == nil then
    rank.revision = 0
    repaired[#repaired + 1] = "historyRank.revision"
  end
  local defaults = default_history_rank()
  if not fill_nested_defaults(rank, "historyRank", "boardRevisions", defaults.boardRevisions, repaired) then
    return false
  end
  if not fill_nested_defaults(rank, "historyRank", "syncedRevisions", defaults.syncedRevisions, repaired) then
    return false
  end
  if rank.dirtyBoards == nil then
    rank.dirtyBoards = {}
    for _, id in ipairs(history_rank_schema.BOARD_ORDER) do
      local boardRev = rank.boardRevisions[id]
      local syncedRev = rank.syncedRevisions[id]
      if is_non_negative_integer(boardRev) and is_non_negative_integer(syncedRev) and boardRev > syncedRev then
        rank.dirtyBoards[id] = true
      end
    end
    repaired[#repaired + 1] = "historyRank.dirtyBoards"
  elseif type(rank.dirtyBoards) ~= "table" then
    return false
  end
  return true
end

local function ensure_v3_fields_repaired(draft, repairedFields, effectiveVersion)
  if effectiveVersion < 3 then
    return true
  end
  if not repair_activity_defaults(draft, repairedFields) then
    return false
  end
  if not repair_history_rank_defaults(draft, repairedFields) then
    return false
  end
  return true
end

local function normalize_activity_entry_numbers(entry)
  if type(entry) ~= "table" then
    return
  end
  if is_integer_number(entry.dayIndex) then
    entry.dayIndex = math.floor(entry.dayIndex)
  end
  if is_integer_number(entry.rewardDiamonds) then
    entry.rewardDiamonds = math.floor(entry.rewardDiamonds)
  end
end

-- SE 可把整数回读为浮点数并将非连续档位键转为字符串，归整为精确整数与数字档位键以对齐 activity_ledger/profile_schema。
local function normalize_activity(state)
  state.schemaVersion = math.floor(state.schemaVersion)
  local sign, share, invite, fan = state.signIn, state.dailyShare, state.invite, state.fanClub
  sign.claimedDays = math.floor(sign.claimedDays)
  sign.lastClaimDayIndex = math.tointeger(sign.lastClaimDayIndex)
  for index = 1, #sign.claimedHistory do
    normalize_activity_entry_numbers(sign.claimedHistory[index])
  end
  local totals = state.grantedTotals
  if type(totals) == "table" then
    totals.diamonds = math.tointeger(totals.diamonds)
    totals.beri = math.tointeger(totals.beri)
  end
  share.claimedCount = math.floor(share.claimedCount)
  for _, entry in pairs(share.claimedByDayKey) do
    normalize_activity_entry_numbers(entry)
  end
  invite.highestObservedCount = math.floor(invite.highestObservedCount)
  invite.totalGrantedDiamonds = math.tointeger(invite.totalGrantedDiamonds)
  local claimed = invite.claimedThresholds
  for _, tier in ipairs(activity_catalog.list_invite_tiers()) do
    local key = tostring(tier.threshold)
    if claimed[key] == true then
      claimed[tier.threshold], claimed[key] = true, nil
    end
  end
  fan.claimedHighestLevel = math.floor(fan.claimedHighestLevel)
  fan.highestObservedLevel = math.floor(fan.highestObservedLevel)
  fan.totalGrantedBeri = math.tointeger(fan.totalGrantedBeri)
  if type(fan.pendingVerification) == "table" then
    for _, key in ipairs({ "observedLevel", "verifiedMaxLevel", "unverifiedLevels" }) do
      if is_integer_number(fan.pendingVerification[key]) then
        fan.pendingVerification[key] = math.floor(fan.pendingVerification[key])
      end
    end
  end
end

local function normalize_history_rank(rank)
  rank.revision = math.floor(rank.revision)
  for _, id in ipairs(history_rank_schema.BOARD_ORDER) do
    rank.boardRevisions[id] = math.floor(rank.boardRevisions[id])
    rank.syncedRevisions[id] = math.floor(rank.syncedRevisions[id])
  end
end

local function normalize_integer_fields(draft)
  draft.schemaVersion = math.floor(draft.schemaVersion)
  draft.revision = math.floor(draft.revision)
  draft.lease.epoch = math.floor(draft.lease.epoch)
  draft.testProgress = math.floor(draft.testProgress)
  draft.wallet.diamondBalance = math.floor(draft.wallet.diamondBalance)
  draft.wallet.beriBalance = math.floor(draft.wallet.beriBalance)
  draft.reviveCounts.revive_now = math.floor(draft.reviveCounts.revive_now)
  draft.reviveCounts.revive_safe = math.floor(draft.reviveCounts.revive_safe)
  normalize_growth(draft.growth)
  draft.equipment.ammoId = math.floor(draft.equipment.ammoId)
  normalize_indices(draft.equipment.owned)
  for _, skin in pairs(draft.entitlements.skins) do
    skin.paid = math.floor(skin.paid)
  end
  for key, value in pairs(draft.entitlements.creditedCounts) do
    if is_product_count_key(key) then
      draft.entitlements.creditedCounts[key] = math.floor(tonumber(value))
    end
  end
  if draft.pendingDeath then
    normalize_pending_death_integers(draft.pendingDeath)
  end
  normalize_history_and_reconciliation_integers(draft)
  if draft.statistics ~= nil then
    normalize_stats_block(draft.statistics.entry)
    normalize_stats_block(draft.statistics.history)
  end
  if draft.schemaVersion >= 3 then
    normalize_activity(draft.activity)
    normalize_history_rank(draft.historyRank)
  end
end

local function resolve_options(options)
  local opts = type(options) == "table" and options or {}
  local supported = opts.supportedSchemaVersion or schema_compat.CURRENT_SCHEMA_VERSION
  local target = opts.targetSchemaVersion or supported
  assert(is_positive_integer(supported), "supportedSchemaVersion must be a positive integer")
  assert(is_positive_integer(target), "targetSchemaVersion must be a positive integer")
  assert(target <= supported, "schema version bounds must satisfy target <= supported")
  return {
    supported = supported,
    target = target,
    fromStorage = opts.fromStorage ~= false,
  }
end

local function make_rejected_result(state, reason, opts, sourceVersion, originalRecord, unknownTopFields)
  return {
    ok = false,
    state = state,
    allowOverwrite = false,
    recoveryProtected = true,
    recoveryState = schema_compat.RECOVERY_STATES.RECOVERING,
    reason = reason,
    changed = false,
    migrated = false,
    sourceSchemaVersion = sourceVersion,
    targetSchemaVersion = opts.target,
    supportedSchemaVersion = opts.supported,
    profile = nil,
    originalSnapshot = type(originalRecord) == "table" and schema_compat.deep_copy(originalRecord, false) or nil,
    repairedFields = {},
    preservedUnknownFields = unknownTopFields or {},
  }
end

local function can_derive_statistics(draft)
  return validate_growth_fields(draft.growth)
    and is_dense_sequence(draft.deathHistory, validate_death_history_entry)
    and type(draft.reconciliation) == "table"
    and validate_reconciliation_records(draft.reconciliation.incomingKills)
    and validate_reconciliation_records(draft.reconciliation.outgoingDeaths)
    and (draft.pendingDeath == nil or validate_pending_death(draft.pendingDeath))
end

local function ensure_statistics_repaired(draft, repairedFields, isLegacyUpgrade)
  if draft.statistics == nil then
    -- 新建当前版主档允许 statistics == nil；仅旧版档升级时按既有规则派生统计基线。
    if not isLegacyUpgrade then
      return true
    end
    if not can_derive_statistics(draft) then
      return false
    end
    draft.statistics = restore_statistics(draft)
    repairedFields[#repairedFields + 1] = "statistics"
    return true
  end

  if type(draft.statistics) ~= "table" then
    return false
  end
  if draft.statistics.entry == nil then
    draft.statistics.entry = empty_stats()
    repairedFields[#repairedFields + 1] = "statistics.entry"
  elseif not fill_table_defaults(draft.statistics, "entry", empty_stats(), repairedFields) then
    return false
  end
  if draft.statistics.history == nil then
    if not can_derive_statistics(draft) then
      return false
    end
    draft.statistics.history = restore_statistics(draft).history
    repairedFields[#repairedFields + 1] = "statistics.history"
  elseif type(draft.statistics.history) ~= "table" then
    return false
  else
    local derived = nil
    for _, key in ipairs({ "kills", "deaths", "bestStreak", "maxBounty", "bountyEarned" }) do
      if draft.statistics.history[key] == nil then
        if derived == nil then
          if not can_derive_statistics(draft) then
            return false
          end
          derived = restore_statistics(draft).history
        end
        draft.statistics.history[key] = derived[key]
        repairedFields[#repairedFields + 1] = "statistics.history." .. key
      end
    end
  end
  return true
end

local function check_version_header(record, opts, unknownTopFields)
  local rawVersion = record.schemaVersion
  if not is_positive_integer(rawVersion) then
    return nil, make_rejected_result(
      schema_compat.PROFILE_STATES.CORRUPTED,
      schema_compat.REASONS.INVALID_PROFILE,
      opts,
      type(rawVersion) == "number" and rawVersion or nil,
      record,
      unknownTopFields
    )
  end
  local sourceVersion = math.floor(rawVersion)
  if sourceVersion > opts.supported then
    return nil, make_rejected_result(
      schema_compat.PROFILE_STATES.UNKNOWN_FUTURE,
      schema_compat.REASONS.UNSUPPORTED_SCHEMA_VERSION,
      opts,
      sourceVersion,
      record,
      unknownTopFields
    )
  end
  return sourceVersion, nil
end

function schema_compat.migrate_profile(record, options)
  local opts = resolve_options(options)
  if type(record) ~= "table" then
    return make_rejected_result(
      schema_compat.PROFILE_STATES.CORRUPTED,
      schema_compat.REASONS.NOT_A_TABLE,
      opts,
      nil,
      nil,
      {}
    )
  end

  local unknownTopFields = collect_unknown_top_fields(record, opts.supported)
  local sourceVersion, headerRejection = check_version_header(record, opts, unknownTopFields)
  if headerRejection then
    return headerRejection
  end

  local draft = schema_compat.deep_copy(record, opts.fromStorage)
  if opts.fromStorage then
    normalize_stored_sequences(draft)
  end

  if not validate_core_fields(draft) then
    return make_rejected_result(
      schema_compat.PROFILE_STATES.CORRUPTED,
      schema_compat.REASONS.CORRUPTED_CORE_FIELD,
      opts,
      sourceVersion,
      record,
      unknownTopFields
    )
  end

  local migrated = sourceVersion < opts.target
  local effectiveVersion = migrated and opts.target or sourceVersion
  local repairedOk, repairedFields = repair_missing_fields(draft)
  if not repairedOk
    or not ensure_statistics_repaired(draft, repairedFields, migrated)
    or not ensure_v3_fields_repaired(draft, repairedFields, effectiveVersion) then
    return make_rejected_result(
      schema_compat.PROFILE_STATES.CORRUPTED,
      schema_compat.REASONS.CORRUPTED_DOMAIN_FIELD,
      opts,
      sourceVersion,
      record,
      unknownTopFields
    )
  end

  if migrated then
    draft.schemaVersion = opts.target
  end

  if not validate_domain_fields(draft) then
    return make_rejected_result(
      schema_compat.PROFILE_STATES.CORRUPTED,
      schema_compat.REASONS.CORRUPTED_DOMAIN_FIELD,
      opts,
      sourceVersion,
      record,
      unknownTopFields
    )
  end

  normalize_integer_fields(draft)
  table.sort(repairedFields)

  local changed = migrated or #repairedFields > 0 or not schema_compat.deep_equals(record, draft)
  local state = migrated and schema_compat.PROFILE_STATES.LEGACY
    or (#repairedFields > 0 and schema_compat.PROFILE_STATES.MISSING_FIELDS)
    or schema_compat.PROFILE_STATES.CURRENT

  return {
    ok = true,
    state = state,
    allowOverwrite = true,
    recoveryProtected = false,
    recoveryState = schema_compat.RECOVERY_STATES.NONE,
    reason = nil,
    changed = changed,
    migrated = migrated,
    sourceSchemaVersion = sourceVersion,
    targetSchemaVersion = opts.target,
    supportedSchemaVersion = opts.supported,
    profile = draft,
    originalSnapshot = nil,
    repairedFields = repairedFields,
    preservedUnknownFields = unknownTopFields,
  }
end

function schema_compat.classify_profile(record, options)
  local res = schema_compat.migrate_profile(record, options)
  return {
    ok = res.ok,
    state = res.state,
    allowOverwrite = res.allowOverwrite,
    recoveryProtected = res.recoveryProtected,
    recoveryState = res.recoveryState,
    reason = res.reason,
    sourceSchemaVersion = res.sourceSchemaVersion,
    targetSchemaVersion = res.targetSchemaVersion,
    supportedSchemaVersion = res.supportedSchemaVersion,
    missingFields = res.repairedFields,
    unknownTopFields = res.preservedUnknownFields,
  }
end

local KNOWN_STATS_BLOCK_FIELDS = {
  kills = true,
  deaths = true,
  bestStreak = true,
  maxBounty = true,
  bountyEarned = true,
}

local KNOWN_DEATH_HISTORY_ENTRY_FIELDS = {
  deathId = true,
  settlementMode = true,
  route = true,
  requestId = true,
  opId = true,
  entryId = true,
  newVoyageId = true,
  previousVoyageId = true,
  settledAtSeconds = true,
  receiveSeq = true,
  hitOrder = true,
  beforePenalty = true,
  removedSkill = true,
  spentReviveCount = true,
}

local KNOWN_NESTED_FIELDS = {
  isolation = {
    mapId = true,
    environment = true,
    dataStoreName = true,
    testScope = true,
    testAccountAlias = true,
  },
  lease = {
    ownerId = true,
    epoch = true,
    expiresAtSeconds = true,
    acquiredAtSeconds = true,
    renewedAtSeconds = true,
    releasedAtSeconds = true,
    entryId = true,
    releaseReceipt = true,
  },
  wallet = {
    diamondBalance = true,
    beriBalance = true,
  },
  growth = {
    level = true,
    xpQuarters = true,
    skills = true,
    choices = true,
  },
  equipment = {
    owned = true,
    ammoId = true,
    skinKey = true,
  },
  reviveCounts = {
    revive_now = true,
    revive_safe = true,
  },
  reconciliation = {
    incomingKills = true,
    outgoingDeaths = true,
  },
  entitlements = {
    autoAimOwned = true,
    autoAimEnabled = true,
    packs = true,
    skins = true,
    creditedCounts = true,
    deliveryEvidence = true,
    pendingVerifications = true,
    revocationRecords = true,
    pendingReconcile = true,
  },
  statistics = {
    entry = true,
    history = true,
  },
  pendingDeath = {
    deathId = true,
    status = true,
    level = true,
    xpQuarters = true,
    skills = true,
    choices = true,
    growthSnapshot = true,
    postDeathRewards = true,
    reviveAtSeconds = true,
    frozenAtSeconds = true,
    hitOrder = true,
    voyageId = true,
    entryId = true,
    remainingSeconds = true,
    timerAnchorSeconds = true,
    pausedAtSeconds = true,
    frozenBounty = true,
    pauseReasons = true,
  },
  revivalSpawn = {
    deathId = true,
    voyageId = true,
    settlementMode = true,
    spawnedConfirmed = true,
    voyageEnded = true,
    committedAtSeconds = true,
    shieldDurationSeconds = true,
    firstSpawnAtSeconds = true,
    shieldUntilSeconds = true,
  },
  activity = {
    schemaVersion = true,
    grantedTotals = true,
    signIn = true,
    dailyShare = true,
    permanentTasks = true,
    invite = true,
    fanClub = true,
  },
  historyRank = {
    revision = true,
    dirtyBoards = true,
    boardRevisions = true,
    syncedRevisions = true,
  },
}

local KNOWN_ACTIVITY_SUB_FIELDS = {
  grantedTotals = {
    diamonds = true,
    beri = true,
  },
  signIn = {
    claimedDays = true,
    lastClaimDayIndex = true,
    lastClaimDayKey = true,
    claimedByDayKey = true,
    claimedHistory = true,
  },
  dailyShare = {
    claimedByDayKey = true,
    claimedCount = true,
  },
  permanentTasks = {
    claimed = true,
    pendingVerification = true,
  },
  invite = {
    highestObservedCount = true,
    claimedThresholds = true,
    totalGrantedDiamonds = true,
  },
  fanClub = {
    claimedHighestLevel = true,
    highestObservedLevel = true,
    totalGrantedBeri = true,
    pendingVerification = true,
  },
}

local function unknown_keys_preserved_in_table(beforeSub, afterSub, knownKeys)
  if type(beforeSub) ~= "table" then
    return true
  end
  if type(afterSub) ~= "table" then
    return false
  end
  for key, value in pairs(beforeSub) do
    if not knownKeys[key] and not schema_compat.deep_equals(value, afterSub[key]) then
      return false
    end
  end
  return true
end

local function unknown_fields_preserved(beforeRecord, afterRecord, supportedVersion)
  if type(beforeRecord) ~= "table" or type(afterRecord) ~= "table" then
    return false
  end
  local knownTop = known_top_fields_for(supportedVersion)
  if not unknown_keys_preserved_in_table(beforeRecord, afterRecord, knownTop) then
    return false
  end
  for containerName, knownKeys in pairs(KNOWN_NESTED_FIELDS) do
    if knownTop[containerName]
      and not unknown_keys_preserved_in_table(beforeRecord[containerName], afterRecord[containerName], knownKeys) then
      return false
    end
  end
  if knownTop.activity and type(beforeRecord.activity) == "table" then
    if type(afterRecord.activity) ~= "table" then
      return false
    end
    for subName, subKnown in pairs(KNOWN_ACTIVITY_SUB_FIELDS) do
      if not unknown_keys_preserved_in_table(
        beforeRecord.activity[subName],
        afterRecord.activity[subName],
        subKnown
      ) then
        return false
      end
    end
  end
  if type(beforeRecord.statistics) == "table" then
    if type(afterRecord.statistics) ~= "table" then
      return false
    end
    for _, subKey in ipairs({ "entry", "history" }) do
      if not unknown_keys_preserved_in_table(
        beforeRecord.statistics[subKey],
        afterRecord.statistics[subKey],
        KNOWN_STATS_BLOCK_FIELDS
      ) then
        return false
      end
    end
  end
  if type(beforeRecord.deathHistory) == "table" then
    if type(afterRecord.deathHistory) ~= "table" then
      return false
    end
    local afterByDeathId = {}
    for index = 1, #afterRecord.deathHistory do
      local item = afterRecord.deathHistory[index]
      if type(item) == "table" and is_non_empty_string(item.deathId) then
        afterByDeathId[item.deathId] = item
      end
    end
    for index = 1, #beforeRecord.deathHistory do
      local beforeEntry = beforeRecord.deathHistory[index]
      if type(beforeEntry) == "table" then
        local afterEntry = is_non_empty_string(beforeEntry.deathId)
          and afterByDeathId[beforeEntry.deathId]
          or afterRecord.deathHistory[index]
        if not unknown_keys_preserved_in_table(beforeEntry, afterEntry, KNOWN_DEATH_HISTORY_ENTRY_FIELDS) then
          return false
        end
      end
    end
  end
  return true
end

local function map_entries_preserved(beforeMap, afterMap)
  if type(beforeMap) ~= "table" then
    return true
  end
  if type(afterMap) ~= "table" then
    return false
  end
  for key, value in pairs(beforeMap) do
    if not schema_compat.deep_equals(value, afterMap[key]) then
      return false
    end
  end
  return true
end

local function credited_counts_monotonic_preserved(beforeCounts, afterCounts)
  if type(beforeCounts) ~= "table" then
    return true
  end
  if type(afterCounts) ~= "table" then
    return false
  end
  for key, beforeVal in pairs(beforeCounts) do
    local afterVal = afterCounts[key]
    if type(beforeVal) == "number" then
      if not is_non_negative_integer(afterVal) or afterVal < beforeVal then
        return false
      end
    elseif not schema_compat.deep_equals(beforeVal, afterVal) then
      return false
    end
  end
  return true
end

local function version_evidence_monotonic_preserved(beforeVersions, afterVersions)
  if type(beforeVersions) ~= "table" then
    return true
  end
  if type(afterVersions) ~= "table" then
    return false
  end
  for verKey, beforeVal in pairs(beforeVersions) do
    local afterVal = afterVersions[verKey]
    if type(beforeVal) == "number" then
      if not is_non_negative_integer(afterVal) or afterVal < beforeVal then
        return false
      end
    elseif type(beforeVal) == "table" then
      if type(afterVal) ~= "table" then
        return false
      end
      if type(beforeVal.lastCreditedCount) == "number"
        and (type(afterVal.lastCreditedCount) ~= "number" or afterVal.lastCreditedCount < beforeVal.lastCreditedCount) then
        return false
      end
      if type(beforeVal.highWaterObservedCount) == "number"
        and (type(afterVal.highWaterObservedCount) ~= "number"
          or afterVal.highWaterObservedCount < beforeVal.highWaterObservedCount) then
        return false
      end
    elseif not schema_compat.deep_equals(beforeVal, afterVal) then
      return false
    end
  end
  return true
end

local function delivery_evidence_monotonic_preserved(beforeEvMap, afterEvMap)
  if type(beforeEvMap) ~= "table" then
    return true
  end
  if type(afterEvMap) ~= "table" then
    return false
  end
  for businessId, beforeEv in pairs(beforeEvMap) do
    local afterEv = afterEvMap[businessId]
    if type(beforeEv) ~= "table" then
      if not schema_compat.deep_equals(beforeEv, afterEv) then
        return false
      end
    else
      if type(afterEv) ~= "table" then
        return false
      end
      if not map_entries_preserved(beforeEv.deliveries, afterEv.deliveries) then
        return false
      end
      if type(beforeEv.bySource) == "table" then
        if type(afterEv.bySource) ~= "table" then
          return false
        end
        for srcKey, beforeSrc in pairs(beforeEv.bySource) do
          local afterSrc = afterEv.bySource[srcKey]
          if type(beforeSrc) == "table" then
            if type(afterSrc) ~= "table" or afterSrc.basis ~= beforeSrc.basis then
              return false
            end
          elseif type(beforeSrc) == "number" then
            if type(afterSrc) ~= "number" or afterSrc < beforeSrc then
              return false
            end
          elseif not schema_compat.deep_equals(beforeSrc, afterSrc) then
            return false
          end
        end
      end
      if not version_evidence_monotonic_preserved(beforeEv.versions, afterEv.versions) then
        return false
      end
      for k, v in pairs(beforeEv) do
        if k ~= "deliveries" and k ~= "bySource" and k ~= "versions" then
          if not schema_compat.deep_equals(v, afterEv[k]) then
            return false
          end
        end
      end
    end
  end
  return true
end

local RECONCILIATION_IMMUTABLE_KEYS = {
  "deathId",
  "victimAccountKey",
  "killerAccountKey",
  "hitOrder",
  "xpQuarters",
  "beri",
  "frozenBounty",
}

local TERMINAL_RECONCILIATION_STATUS = {
  credited = true,
  confirmed = true,
  cancelled = true,
}

local function reconciliation_list_monotonic_preserved(beforeList, afterList)
  if type(beforeList) ~= "table" then
    return true
  end
  if type(afterList) ~= "table" then
    return false
  end
  local afterByDeathId = {}
  for index = 1, #afterList do
    local item = afterList[index]
    if type(item) == "table" and is_non_empty_string(item.deathId) then
      afterByDeathId[item.deathId] = item
    end
  end
  for index = 1, #beforeList do
    local beforeItem = beforeList[index]
    if type(beforeItem) == "table" and is_non_empty_string(beforeItem.deathId) then
      local afterItem = afterByDeathId[beforeItem.deathId]
      if type(afterItem) ~= "table" then
        return false
      end
      for _, key in ipairs(RECONCILIATION_IMMUTABLE_KEYS) do
        if beforeItem[key] ~= nil and afterItem[key] ~= beforeItem[key] then
          return false
        end
      end
      if TERMINAL_RECONCILIATION_STATUS[beforeItem.status] and afterItem.status ~= beforeItem.status then
        return false
      end
    end
  end
  return true
end

local function delivery_basis_preserved(beforeProfile, afterProfile)
  if not map_entries_preserved(beforeProfile.processedOps, afterProfile.processedOps) then
    return false
  end
  local beforeEnt = beforeProfile.entitlements
  local afterEnt = afterProfile.entitlements
  if not credited_counts_monotonic_preserved(beforeEnt.creditedCounts, afterEnt.creditedCounts) then
    return false
  end
  if not delivery_evidence_monotonic_preserved(beforeEnt.deliveryEvidence, afterEnt.deliveryEvidence) then
    return false
  end
  local beforeRec = beforeProfile.reconciliation
  local afterRec = afterProfile.reconciliation
  if not reconciliation_list_monotonic_preserved(beforeRec.incomingKills, afterRec.incomingKills) then
    return false
  end
  if not reconciliation_list_monotonic_preserved(beforeRec.outgoingDeaths, afterRec.outgoingDeaths) then
    return false
  end
  return true
end

function schema_compat.check_previous_build_compatibility(upgradedRecord, options)
  local opts = type(options) == "table" and options or {}
  local previousVersion = opts.previousSupportedVersion or schema_compat.CURRENT_SCHEMA_VERSION
  local prevOpts = {
    supportedSchemaVersion = previousVersion,
    targetSchemaVersion = previousVersion,
    fromStorage = opts.fromStorage ~= false,
  }

  local initial = schema_compat.migrate_profile(upgradedRecord, prevOpts)
  if initial.state == schema_compat.PROFILE_STATES.UNKNOWN_FUTURE then
    local protectedIntact = not initial.allowOverwrite
      and initial.recoveryProtected
      and initial.profile == nil
      and schema_compat.deep_equals(upgradedRecord, initial.originalSnapshot)
    return {
      ok = protectedIntact,
      mode = "protected_reject_overwrite",
      allowOverwrite = initial.allowOverwrite,
      recoveryProtected = initial.recoveryProtected,
      recoveryState = initial.recoveryState,
      reason = initial.reason,
      profile = nil,
      originalSnapshot = initial.originalSnapshot,
      unknownFieldsPreserved = protectedIntact,
      deliveryBasisPreserved = protectedIntact,
      preservedUnknownFields = initial.preservedUnknownFields,
    }
  end

  if not initial.ok then
    return {
      ok = false,
      mode = "corrupted_rejected",
      allowOverwrite = false,
      recoveryProtected = true,
      recoveryState = initial.recoveryState,
      reason = initial.reason,
      profile = nil,
      originalSnapshot = initial.originalSnapshot,
      unknownFieldsPreserved = false,
      deliveryBasisPreserved = false,
      preservedUnknownFields = initial.preservedUnknownFields,
    }
  end

  local candidateRecord = type(opts.afterRecord) == "table" and opts.afterRecord or initial.profile
  local roundTrip = schema_compat.migrate_profile(candidateRecord, prevOpts)
  if not roundTrip.ok then
    return {
      ok = false,
      mode = "compatible_passthrough",
      allowOverwrite = false,
      recoveryProtected = true,
      recoveryState = roundTrip.recoveryState,
      reason = roundTrip.reason,
      profile = nil,
      unknownFieldsPreserved = false,
      deliveryBasisPreserved = false,
      preservedUnknownFields = roundTrip.preservedUnknownFields,
    }
  end

  local unknownOk = unknown_fields_preserved(upgradedRecord, roundTrip.profile, previousVersion)
  local deliveryOk = delivery_basis_preserved(initial.profile, roundTrip.profile)
  local failureReason = nil
  if not unknownOk then
    failureReason = "unknown_fields_lost"
  elseif not deliveryOk then
    failureReason = "delivery_basis_lost"
  end

  return {
    ok = unknownOk and deliveryOk,
    mode = "compatible_passthrough",
    allowOverwrite = roundTrip.allowOverwrite,
    recoveryProtected = roundTrip.recoveryProtected,
    recoveryState = roundTrip.recoveryState,
    reason = failureReason,
    profile = roundTrip.profile,
    unknownFieldsPreserved = unknownOk,
    deliveryBasisPreserved = deliveryOk,
    preservedUnknownFields = roundTrip.preservedUnknownFields,
  }
end

return schema_compat
