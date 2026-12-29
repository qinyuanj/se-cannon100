local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local combat_protocol = require("common.protocol.combat_protocol")
local growth_rules = require("common.domain.growth")
local equipment_rules = require("common.domain.equipment")
local ship_stats = require("common.domain.ship_stats")
local schema_compat = require("common.domain.schema_compat")

local activity_ledger = require("server.rules.activity_ledger")
local activity_catalog = require("common.domain.activity_catalog")
local history = require("common.domain.history_rank_schema")
local settlement = require("server.rules.kill_settlement")

local profile_schema = {
  LEGACY_SCHEMA_VERSION = 1,
  SCHEMA_VERSION = schema_compat.CURRENT_SCHEMA_VERSION,

  -- SE DataStore 集合名与作用域长度与字符约束（见 EggyAPI Enums.DataStoreErrorCode）。
  MAX_DATASTORE_IDENTIFIER_LENGTH = 50,

  DEFAULT_DATASTORE_NAME = "se_cannon100_m0_profiles",
  DEFAULT_TEST_SCOPE = "m0_test",
  DEFAULT_ENVIRONMENT = "studio_test",
  SERVER_TEST_ENVIRONMENT = "server_test",
  PRODUCTION_ENVIRONMENT = "production",
  PRODUCTION_DATASTORE_SCOPE = "production",
  DEFAULT_MAP_ID = "m0_map",
  DEFAULT_TEST_ACCOUNT_ALIAS = "test_default",

  DEFAULT_TEST_GATE_MODE = "production",
  TEST_GATE_MODES = {
    PRODUCTION = "production",
    RELEASE = "release",
    TEST = "test",
  },
  TEST_GATE_REASONS = {
    TEST_MODE_DISABLED = "test_mode_disabled",
    NOT_STUDIO = "not_studio",
    PRODUCTION_SCOPE = "production_scope",
    HOST_IDENTITY_UNKNOWN = "host_identity_unknown",
    UNKNOWN_MODE = "unknown_mode",
    SCOPE_MISSING = "scope_missing",
    SCOPE_INVALID = "scope_invalid",
  },

  DEFAULT_LEASE_TTL_SECONDS = 45,
  DEFAULT_LEASE_RENEW_INTERVAL_SECONDS = 32,
  DEFAULT_LEASE_WAIT_RETRY_SECONDS = 1,
  DEFAULT_MAX_CONFLICT_RETRIES = 5,
  DEFAULT_SHUTDOWN_WAIT_TIMEOUT_SECONDS = 30,

  MAX_LEVEL = growth_rules.MAX_LEVEL,
  MAX_SAFE_INTEGER = 9007199254740991,

  BOT_STORAGE_KEY_PREFIX = "bot_",

  RECOVERY_SOURCE = {
    DATASTORE = "datastore",
    LOCAL_SNAPSHOT_FALLBACK = "local_snapshot_fallback",
  },

  COMMIT_STATUS = {
    COMMITTED = "committed",
    CANCELLED = "cancelled",
    UNKNOWN = "unknown",
  },

  CANCEL_REASON = {
    LEASE_HELD_BY_OTHER = "lease_held_by_other",
    LEASE_LOST = "lease_lost",
    EPOCH_MISMATCH = "epoch_mismatch",
    LEASE_EXPIRED = "lease_expired",
    LEASE_RENEW_FAILED = "lease_renew_failed",
    DUPLICATE_OP = "duplicate_op",
    CREATE_NOT_ALLOWED = "create_not_allowed",
    INVALID_PROFILE = "invalid_profile",
    UNSUPPORTED_SCHEMA_VERSION = "unsupported_schema_version",
    ABORTED_BY_MUTATOR = "aborted_by_mutator",
  },
}

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_integer_number(value)
  return is_finite_number(value)
    and math.abs(value) <= profile_schema.MAX_SAFE_INTEGER
    and value == math.floor(value)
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

local function is_valid_datastore_identifier(value)
  return is_non_empty_string(value)
    and #value <= profile_schema.MAX_DATASTORE_IDENTIFIER_LENGTH
    and value:match("^[%w_]+$") ~= nil
end

local STORAGE_KEY_ENCODED_PREFIX = "enc_"

local function encode_storage_key(value)
  local needsEncoding = not is_valid_datastore_identifier(value)
    or value:sub(1, #STORAGE_KEY_ENCODED_PREFIX) == STORAGE_KEY_ENCODED_PREFIX
  if not needsEncoding then
    return value
  end
  local bytes = {}
  for index = 1, #value do
    bytes[index] = string.format("%02x", string.byte(value, index))
  end
  local encoded = STORAGE_KEY_ENCODED_PREFIX .. table.concat(bytes)
  assert(
    is_valid_datastore_identifier(encoded),
    "encoded storageKey must contain only letters, digits, underscore and length <= 50"
  )
  return encoded
end

function profile_schema.decode_storage_key(key)
  local hex = key:match("^" .. STORAGE_KEY_ENCODED_PREFIX .. "(%x+)$")
  if not hex or #hex % 2 ~= 0 then return key end
  local raw = hex:gsub("%x%x", function(pair) return string.char(tonumber(pair, 16)) end)
  if encode_storage_key(raw) == key then return raw end
  return key
end

function profile_schema.deep_copy(value, fromStorage)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[profile_schema.deep_copy(key)] = profile_schema.deep_copy(item, fromStorage)
  end
  -- SE 回读的非空数组附带 __count。空数组形状与业务对象相同，只在已知序列槽位归一化。
  if fromStorage and #copy > 0 and copy.__count == #copy then
    copy.__count = nil
    if not is_dense_sequence(copy) then copy.__count = value.__count end
  end
  return copy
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
  if type(draft) ~= "table" then
    return
  end
  normalize_sequence_field(draft, "deathHistory")
  if type(draft.activity) == "table" then normalize_sequence_field(draft.activity.signIn, "claimedHistory") end
  normalize_sequence_field(draft.growth, "skills")
  normalize_sequence_field(draft.growth, "choices")
  normalize_sequence_field(draft.equipment, "owned")
  normalize_sequence_field(draft.reconciliation, "incomingKills")
  normalize_sequence_field(draft.reconciliation, "outgoingDeaths")
  if type(draft.entitlements) == "table" then
    -- 旧账本向 SE 空数组追加记录后仍可能带着 __count=0。保留已有记录，再校验连续下标。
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

function profile_schema.default_wallet()
  return {
    diamondBalance = 0,
    beriBalance = 0,
  }
end

function profile_schema.default_revive_counts()
  return {
    revive_now = 0,
    revive_safe = 0,
  }
end

function profile_schema.default_reconciliation()
  return {
    incomingKills = {},
    outgoingDeaths = {},
  }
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

function profile_schema.make_event_op_id(eventType, businessId)
  assert(is_non_empty_string(eventType), "eventType must be a non-empty string")
  assert(not eventType:find(":", 1, true), "eventType must not contain ':'")
  assert(is_non_empty_string(businessId), "businessId must be a non-empty string")
  return eventType .. ":" .. businessId
end

function profile_schema.build_isolation_metadata(params)
  assert(type(params) == "table", "isolation params must be a table")
  assert(is_non_empty_string(params.mapId), "mapId must be a non-empty string")
  assert(is_non_empty_string(params.environment), "environment must be a non-empty string")
  assert(
    is_valid_datastore_identifier(params.dataStoreName),
    "dataStoreName must contain only letters, digits, underscore and length <= 50"
  )
  assert(
    is_valid_datastore_identifier(params.testScope),
    "testScope must contain only letters, digits, underscore and length <= 50"
  )
  assert(is_non_empty_string(params.testAccountAlias), "testAccountAlias must be a non-empty string")

  return {
    mapId = params.mapId,
    environment = params.environment,
    dataStoreName = params.dataStoreName,
    testScope = params.testScope,
    testAccountAlias = params.testAccountAlias,
  }
end

function profile_schema.format_isolation_metadata(meta)
  assert(type(meta) == "table", "isolation metadata must be a table")
  return string.format(
    "map=%s env=%s store=%s scope=%s alias=%s",
    tostring(meta.mapId),
    tostring(meta.environment),
    tostring(meta.dataStoreName),
    tostring(meta.testScope),
    tostring(meta.testAccountAlias)
  )
end

local UNKNOWN_TEST_GATE_MODE = "unknown"

local function normalize_test_gate_mode(mode)
  if mode == nil then
    return profile_schema.TEST_GATE_MODES.PRODUCTION, nil
  end
  if mode == profile_schema.TEST_GATE_MODES.PRODUCTION
    or mode == profile_schema.TEST_GATE_MODES.RELEASE
    or mode == profile_schema.TEST_GATE_MODES.TEST then
    return mode, nil
  end
  return UNKNOWN_TEST_GATE_MODE, profile_schema.TEST_GATE_REASONS.UNKNOWN_MODE
end

local function resolve_host_identity(cfg)
  local hostIdentity = cfg.hostIdentity
  if hostIdentity ~= nil then
    if hostIdentity == "studio" then
      return "studio", true
    end
    if hostIdentity == "server" then
      return "server", false
    end
    return "unknown", nil
  end
  if cfg.isStudio == true then
    return "studio", true
  end
  if cfg.isStudio == false then
    return "server", false
  end
  return "unknown", nil
end

function profile_schema.is_production_scope(params)
  if type(params) ~= "table" then
    return false
  end
  if params.production == true or params.productionScope == true then
    return true
  end
  return params.environment == profile_schema.PRODUCTION_ENVIRONMENT
    or params.testScope == profile_schema.PRODUCTION_DATASTORE_SCOPE
end

-- 单一关测开关：仅显式 test 模式、Studio 运行且非正式存档作用域时，机器人与测试入口才可达。
function profile_schema.resolve_test_gates(params)
  local cfg = type(params) == "table" and params or {}
  local mode, modeReason = normalize_test_gate_mode(cfg.mode)
  local scope = cfg.storageScope
  local scopeValid = type(scope) == "table"
    and type(scope.production) == "boolean"
    and is_non_empty_string(scope.environment)
    and is_non_empty_string(scope.testScope)
  -- 单一 storageScope 结果才可作为关测依据；production 标记与正式域字符串任一命中即按正式作用域处理。
  local productionScope = scopeValid and profile_schema.is_production_scope(scope) or false
  local isolatedScope = scopeValid
    and scope.testScope ~= "global"
    and scope.environment ~= "global"
  local result = {
    mode = mode,
    productionScope = productionScope,
    testEntriesEnabled = false,
    localBotEnabled = false,
    reason = nil,
  }
  if mode == UNKNOWN_TEST_GATE_MODE then
    result.reason = modeReason
    return result
  end
  if mode ~= profile_schema.TEST_GATE_MODES.TEST then
    result.reason = profile_schema.TEST_GATE_REASONS.TEST_MODE_DISABLED
    return result
  end
  local hostIdentity = resolve_host_identity(cfg)
  if hostIdentity == "unknown" then
    result.reason = profile_schema.TEST_GATE_REASONS.HOST_IDENTITY_UNKNOWN
    return result
  end
  if hostIdentity ~= "studio" then
    result.reason = profile_schema.TEST_GATE_REASONS.NOT_STUDIO
    return result
  end
  if scope == nil then
    result.reason = profile_schema.TEST_GATE_REASONS.SCOPE_MISSING
    return result
  end
  if not scopeValid then
    result.reason = profile_schema.TEST_GATE_REASONS.SCOPE_INVALID
    return result
  end
  if productionScope then
    result.reason = profile_schema.TEST_GATE_REASONS.PRODUCTION_SCOPE
    return result
  end
  if not isolatedScope then
    result.reason = profile_schema.TEST_GATE_REASONS.PRODUCTION_SCOPE
    return result
  end
  result.testEntriesEnabled = true
  result.localBotEnabled = true
  return result
end

-- 正式服务器写入 production 正式作用域；Studio 试玩永不复用正式档，始终隔离在测试作用域。
function profile_schema.resolve_storage_scope(params)
  local cfg = type(params) == "table" and params or {}
  local mode, modeReason = normalize_test_gate_mode(cfg.mode)
  local hostIdentity = resolve_host_identity(cfg)
  if modeReason ~= nil then
    return {
      mode = mode,
      production = false,
      environment = hostIdentity == "studio"
        and profile_schema.DEFAULT_ENVIRONMENT or profile_schema.SERVER_TEST_ENVIRONMENT,
      testScope = profile_schema.DEFAULT_TEST_SCOPE,
      dataStoreName = profile_schema.DEFAULT_DATASTORE_NAME,
      reason = modeReason,
    }
  end
  if hostIdentity == "unknown" then
    return {
      mode = mode,
      production = false,
      environment = profile_schema.SERVER_TEST_ENVIRONMENT,
      testScope = profile_schema.DEFAULT_TEST_SCOPE,
      dataStoreName = profile_schema.DEFAULT_DATASTORE_NAME,
      reason = profile_schema.TEST_GATE_REASONS.HOST_IDENTITY_UNKNOWN,
    }
  end
  if hostIdentity == "server" and mode ~= profile_schema.TEST_GATE_MODES.TEST then
    -- 正式服务器沿用 se_cannon100_m0_profiles 集合名与 production 作用域；旧 m0_test 测试档不迁移。
    return {
      mode = mode,
      production = true,
      environment = profile_schema.PRODUCTION_ENVIRONMENT,
      testScope = profile_schema.PRODUCTION_DATASTORE_SCOPE,
      dataStoreName = profile_schema.DEFAULT_DATASTORE_NAME,
      reason = nil,
    }
  end
  return {
    mode = mode,
    production = false,
    environment = hostIdentity == "studio"
      and profile_schema.DEFAULT_ENVIRONMENT or profile_schema.SERVER_TEST_ENVIRONMENT,
    testScope = profile_schema.DEFAULT_TEST_SCOPE,
    dataStoreName = profile_schema.DEFAULT_DATASTORE_NAME,
    reason = hostIdentity == "studio" and mode ~= profile_schema.TEST_GATE_MODES.TEST and "studio_isolated" or nil,
  }
end

function profile_schema.build_storage_key(accountKey, actorKind)
  assert(is_non_empty_string(accountKey), "accountKey must be a non-empty string")
  local kind = actorKind or constants.ACTOR_KINDS.PLAYER
  local storageKey
  if kind == constants.ACTOR_KINDS.LOCAL_BOT then
    if accountKey:sub(1, #profile_schema.BOT_STORAGE_KEY_PREFIX) == profile_schema.BOT_STORAGE_KEY_PREFIX then
      storageKey = accountKey
    else
      storageKey = profile_schema.BOT_STORAGE_KEY_PREFIX .. accountKey
    end
  else
    assert(
      accountKey:sub(1, #profile_schema.BOT_STORAGE_KEY_PREFIX) ~= profile_schema.BOT_STORAGE_KEY_PREFIX,
      "player accountKey must not use bot storage prefix"
    )
    storageKey = accountKey
  end
  return encode_storage_key(storageKey)
end

local function new_activity()
  local activity = activity_ledger.new_state()
  activity.wallet = nil
  return activity
end

local function new_rank()
  local stats = history.new_history_stats()
  return {
    revision = 0, dirtyBoards = {}, boardRevisions = stats.boardRevisions, syncedRevisions = stats.syncedRevisions,
  }
end

-- 统计原值仍由击沉账本维护。榜单只另外保存待写标记和每榜修订，避免并行累加两份收益。
function profile_schema.history_stats(profile)
  local counts = profile.statistics and profile.statistics.history or {}
  local rank = profile.historyRank
  return history.new_history_stats({
    totalKills = counts.kills, totalDeaths = counts.deaths,
    maxBounty = counts.maxBounty, totalBounty = counts.bountyEarned,
    revision = rank.revision, dirtyBoards = rank.dirtyBoards,
    boardRevisions = rank.boardRevisions, syncedRevisions = rank.syncedRevisions,
  })
end

function profile_schema.update_history(profile, previous)
  local current = history.extract_board_values(profile_schema.history_stats(profile))
  local before = previous and previous.historyRank and history.extract_board_values(profile_schema.history_stats(previous))
  local rank = profile.historyRank
  for _, id in ipairs(history.BOARD_ORDER) do
    if current[id] ~= (before and before[id] or 0) then
      rank.revision = profile.revision
      rank.boardRevisions[id] = profile.revision
      rank.dirtyBoards[id] = true
    end
  end
end

function profile_schema.create_new_profile(params)
  assert(type(params) == "table", "params must be a table")
  assert(is_non_empty_string(params.accountKey), "accountKey required")
  assert(is_non_empty_string(params.ownerId), "ownerId required")
  assert(is_finite_number(params.nowSeconds), "nowSeconds must be a finite number")

  local actorKind = params.actorKind or constants.ACTOR_KINDS.PLAYER
  local storageKey = params.storageKey or profile_schema.build_storage_key(params.accountKey, actorKind)
  local isolation = profile_schema.build_isolation_metadata(params.isolation)
  local leaseTtlSeconds = params.leaseTtlSeconds or profile_schema.DEFAULT_LEASE_TTL_SECONDS
  assert(is_finite_number(leaseTtlSeconds) and leaseTtlSeconds > 0, "leaseTtlSeconds must be positive")

  return {
    schemaVersion = profile_schema.SCHEMA_VERSION,
    activity = new_activity(),
    historyRank = new_rank(),
    revision = 1,
    accountKey = params.accountKey,
    actorKind = actorKind,
    storageKey = storageKey,
    isolation = isolation,
    lease = {
      ownerId = params.ownerId,
      epoch = 1,
      expiresAtSeconds = params.nowSeconds + leaseTtlSeconds,
      acquiredAtSeconds = params.nowSeconds,
      renewedAtSeconds = params.nowSeconds,
      releasedAtSeconds = nil,
    },
    testProgress = 0,
    processedOps = {},
    growth = growth_rules.new(),
    wallet = profile_schema.default_wallet(),
    reviveCounts = profile_schema.default_revive_counts(),
    equipment = equipment_rules.new(),
    deathHistory = {},
    reconciliation = profile_schema.default_reconciliation(),
    entitlements = default_entitlements(),
  }
end

local function validate_growth_fields(growth)
  return type(growth) == "table"
    and is_positive_integer(growth.level)
    and growth.level <= profile_schema.MAX_LEVEL
    and is_non_negative_integer(growth.xpQuarters)
    and growth.xpQuarters <= growth_rules.level_info(growth.level).xpToNext * 4
    and is_unique_positive_integer_sequence(growth.skills)
    and is_unique_positive_integer_sequence(growth.choices)
    and growth_rules.valid_selection(growth)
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
    and combat_protocol.valid_identifier(pending.deathId)
    and pending.status == "pending"
    and validate_growth_fields(pending)
    and (pending.growthSnapshot == nil or validate_growth_fields(pending.growthSnapshot))
    and (pending.postDeathRewards == nil or validate_post_death_rewards(pending.postDeathRewards))
    and (pending.reviveAtSeconds == nil or is_finite_number(pending.reviveAtSeconds))
    and (pending.frozenAtSeconds == nil or is_finite_number(pending.frozenAtSeconds))
    and (pending.hitOrder == nil or is_non_negative_integer(pending.hitOrder))
    and (pending.voyageId == nil or combat_protocol.valid_identifier(pending.voyageId))
    and (pending.entryId == nil or combat_protocol.valid_identifier(pending.entryId))
    and (pending.remainingSeconds == nil or is_non_negative_number(pending.remainingSeconds))
    and (pending.timerAnchorSeconds == nil or is_finite_number(pending.timerAnchorSeconds))
    and (pending.pausedAtSeconds == nil or is_finite_number(pending.pausedAtSeconds))
    and (pending.frozenBounty == nil or is_non_negative_integer(pending.frozenBounty))
    and (pending.pauseReasons == nil or is_valid_pause_reasons(pending.pauseReasons))
end

local function validate_death_history(records)
  return is_dense_sequence(records, function(entry)
    return type(entry) == "table"
      and is_non_empty_string(entry.deathId)
      and (entry.settlementMode == nil or is_non_empty_string(entry.settlementMode))
      and (entry.route == nil or is_non_empty_string(entry.route))
      and (entry.requestId == nil or is_non_empty_string(entry.requestId))
      and (entry.opId == nil or is_non_empty_string(entry.opId))
      and (entry.entryId == nil or is_non_empty_string(entry.entryId))
      and (entry.newVoyageId == nil or combat_protocol.valid_identifier(entry.newVoyageId))
      and (entry.previousVoyageId == nil or combat_protocol.valid_identifier(entry.previousVoyageId))
      and (entry.settledAtSeconds == nil or is_finite_number(entry.settledAtSeconds))
      and (entry.receiveSeq == nil or is_non_negative_integer(entry.receiveSeq))
      and (entry.hitOrder == nil or is_non_negative_integer(entry.hitOrder))
      and (entry.beforePenalty == nil or (type(entry.beforePenalty) == "table"
        and is_positive_integer(entry.beforePenalty.level) and entry.beforePenalty.level <= profile_schema.MAX_LEVEL
        and (entry.beforePenalty.retainedSkill == nil or (entry.beforePenalty.level == 1
          and is_positive_integer(entry.beforePenalty.retainedSkill)
          and growth_rules.is_legal(math.floor(entry.beforePenalty.retainedSkill), {}, 1)))
        and is_non_negative_integer(entry.beforePenalty.xpQuarters)
        and entry.beforePenalty.xpQuarters <= growth_rules.level_info(entry.beforePenalty.level).xpToNext * 4))
      and (entry.removedSkill == nil or is_positive_integer(entry.removedSkill))
      and (entry.spentReviveCount == nil or is_non_negative_integer(entry.spentReviveCount))
  end)
end

function profile_schema.is_revive_business_id(value)
  return catalog.REVIVE_COUNT_FIELDS[value] ~= nil
end

local function validate_revive_counts(value)
  return type(value) == "table"
    and (value.revive_now == nil or is_non_negative_integer(value.revive_now))
    and (value.revive_safe == nil or is_non_negative_integer(value.revive_safe))
end

local function validate_revival_spawn(value)
  return type(value) == "table"
    and is_non_empty_string(value.deathId)
    and combat_protocol.valid_identifier(value.voyageId)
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
      and (entry.killerLevel == nil or (is_positive_integer(entry.killerLevel) and entry.killerLevel <= profile_schema.MAX_LEVEL))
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

local function validate_reconciliation(reconciliation)
  return type(reconciliation) == "table"
    and validate_reconciliation_records(reconciliation.incomingKills)
    and validate_reconciliation_records(reconciliation.outgoingDeaths)
end

local function validate_equipment(equipment)
  return type(equipment) == "table"
    and is_unique_positive_integer_sequence(equipment.owned)
    and (equipment.skinKey == nil or combat_protocol.valid_identifier(ship_stats.normalize_skin_key(equipment.skinKey)))
    and is_integer_number(equipment.ammoId)
    and equipment.ammoId >= 1
    and equipment.ammoId <= 5
end

local function is_product_count_key(key)
  -- 同一商品同时保存累计份数和各版本份数，例如 diamond_100 与 diamond_100:10002。
  if type(key) ~= "string" then
    return false
  end
  local baseId = key:match("^[^:]+")
  return catalog.is_valid_business_id(baseId)
end

local function valid_shop_records(entitlements)
  if entitlements.packs ~= nil then
    if type(entitlements.packs) ~= "table" then return false end
    for id, pack in pairs(entitlements.packs) do
      local item = catalog.get_default_item(id)
      if not item or not item.pack or type(pack) ~= "table"
        or type(pack.shown) ~= "boolean" or type(pack.purchased) ~= "boolean"
        or type(pack.granted) ~= "boolean" or (pack.granted and not pack.purchased) then return false end
    end
  end
  if entitlements.skins ~= nil then
    if type(entitlements.skins) ~= "table" then return false end
    for id, skin in pairs(entitlements.skins) do
      local item = catalog.get_default_item(id)
      if not item or not item.diamondPrice or type(skin) ~= "table"
        or not is_non_negative_integer(skin.paid) or type(skin.gold) ~= "boolean"
        or type(skin.refunded) ~= "boolean" or (skin.refunded and not skin.gold)
        or (not skin.gold and skin.paid == 0) then return false end
    end
  end
  return true
end

local function valid_stats(stats)
  return type(stats) == "table" and is_non_negative_integer(stats.kills)
    and is_non_negative_integer(stats.deaths) and is_non_negative_integer(stats.bestStreak)
    and is_non_negative_integer(stats.maxBounty) and is_non_negative_integer(stats.bountyEarned)
end

local function valid_rank(rank)
  if type(rank) ~= "table" or not is_non_negative_integer(rank.revision)
    or type(rank.boardRevisions) ~= "table" or type(rank.syncedRevisions) ~= "table"
    or type(rank.dirtyBoards) ~= "table" then return false end
  for _, id in ipairs(history.BOARD_ORDER) do
    local revision, synced = rank.boardRevisions[id], rank.syncedRevisions[id]
    if not is_non_negative_integer(revision) or not is_non_negative_integer(synced)
      or revision > rank.revision or synced > revision
      or (rank.dirtyBoards[id] == true) ~= (revision > synced) then return false end
  end
  return true
end

local function valid_sign_in(sign)
  return type(sign) == "table" and is_non_negative_integer(sign.claimedDays)
    and sign.claimedDays <= activity_catalog.SIGN_IN_MAX_DAYS and type(sign.claimedByDayKey) == "table"
    and is_dense_sequence(sign.claimedHistory) and #sign.claimedHistory == sign.claimedDays
end

local function valid_tasks(tasks)
  if type(tasks) ~= "table" or type(tasks.claimed) ~= "table"
    or type(tasks.pendingVerification) ~= "table" then return false end
  for _, id in ipairs(activity_catalog.PERMANENT_TASK_ORDER) do
    if type(tasks.claimed[id]) ~= "boolean" then return false end
  end
  local pending = tasks.pendingVerification.subscribe
  return pending == nil or type(pending) == "table"
end

local function valid_social_progress(invite, fan)
  return type(invite) == "table" and is_non_negative_integer(invite.highestObservedCount)
    and type(invite.claimedThresholds) == "table" and type(fan) == "table"
    and is_non_negative_integer(fan.claimedHighestLevel) and is_non_negative_integer(fan.highestObservedLevel)
    and (fan.pendingVerification == nil or type(fan.pendingVerification) == "table")
end

local function valid_activity(state)
  if type(state) ~= "table" or state.schemaVersion ~= 1 then return false end
  local share = state.dailyShare
  return type(share) == "table" and is_non_negative_integer(share.claimedCount)
    and type(share.claimedByDayKey) == "table" and valid_sign_in(state.signIn)
    and valid_tasks(state.permanentTasks) and valid_social_progress(state.invite, state.fanClub)
end

function profile_schema.validate_profile(record)
  if type(record) ~= "table" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not is_integer_number(record.schemaVersion) or record.schemaVersion < 1 then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if record.schemaVersion > profile_schema.SCHEMA_VERSION then
    return false, profile_schema.CANCEL_REASON.UNSUPPORTED_SCHEMA_VERSION
  end
  if not is_integer_number(record.revision) or record.revision < 1 then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if type(record.lease) ~= "table" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not is_integer_number(record.lease.epoch) or record.lease.epoch < 1 then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not is_finite_number(record.lease.expiresAtSeconds) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if record.lease.ownerId ~= nil and not is_non_empty_string(record.lease.ownerId) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not is_non_negative_integer(record.testProgress) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if type(record.processedOps) ~= "table" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end

  if record.schemaVersion == profile_schema.SCHEMA_VERSION
    and (not valid_rank(record.historyRank) or record.historyRank.revision > record.revision
      or not valid_activity(record.activity)) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  local stats = record.statistics
  if stats ~= nil and (type(stats) ~= "table" or not valid_stats(stats.entry) or not valid_stats(stats.history)
    or (record.lease.entryId ~= nil and not is_non_empty_string(record.lease.entryId))) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end

  if record.schemaVersion == profile_schema.LEGACY_SCHEMA_VERSION then
    if record.wallet ~= nil then
      if type(record.wallet) ~= "table" then
        return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
      end
      if record.wallet.diamondBalance ~= nil and not is_non_negative_integer(record.wallet.diamondBalance) then
        return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
      end
      if record.wallet.beriBalance ~= nil and not is_non_negative_integer(record.wallet.beriBalance) then
        return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
      end
    end
    if record.entitlements ~= nil and type(record.entitlements) ~= "table" then
      return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
    end
    for _, field in ipairs({ "growth", "equipment", "reconciliation", "deathHistory" }) do
      if record[field] ~= nil and type(record[field]) ~= "table" then
        return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
      end
    end
    if record.pendingDeath ~= nil and type(record.pendingDeath) ~= "table" then
      return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
    end
    if record.reviveCounts ~= nil and not validate_revive_counts(record.reviveCounts) then
      return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
    end
    if record.revivalSpawn ~= nil and not validate_revival_spawn(record.revivalSpawn) then
      return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
    end
    return true, nil
  end

  if not validate_growth_fields(record.growth) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if type(record.wallet) ~= "table"
    or not is_non_negative_integer(record.wallet.diamondBalance)
    or not is_non_negative_integer(record.wallet.beriBalance) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not validate_equipment(record.equipment) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not validate_death_history(record.deathHistory) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not validate_reconciliation(record.reconciliation) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if record.pendingDeath ~= nil and not validate_pending_death(record.pendingDeath) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if record.reviveCounts ~= nil and not validate_revive_counts(record.reviveCounts) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if record.revivalSpawn ~= nil and not validate_revival_spawn(record.revivalSpawn) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if type(record.entitlements) ~= "table" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  local entitlements = record.entitlements
  if type(entitlements.autoAimOwned) ~= "boolean"
    or type(entitlements.autoAimEnabled) ~= "boolean"
    or not valid_shop_records(entitlements)
    or type(entitlements.creditedCounts) ~= "table"
    or type(entitlements.deliveryEvidence) ~= "table"
    or not is_dense_sequence(entitlements.pendingVerifications)
    or not is_dense_sequence(entitlements.revocationRecords)
    or type(entitlements.pendingReconcile) ~= "boolean" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  for key, value in pairs(entitlements.creditedCounts) do
    if is_product_count_key(key) and not is_non_negative_integer(tonumber(value)) then
      return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
    end
  end
  return true, nil
end

local function ensure_table_field(container, field)
  if container[field] == nil then
    container[field] = {}
  end
end

local function fill_missing(record, field, defaults)
  local value = record[field]
  if value == nil then
    record[field] = defaults
    return
  end
  for key, item in pairs(defaults) do
    if value[key] == nil then value[key] = item end
  end
end

-- DataStore 可能以浮点数返回整数。只在整数字段通过校验后转换，保留时间戳与未知字段。
local function normalize_indices(values)
  for index, id in ipairs(values) do values[index] = math.floor(id) end
end

local function normalize_growth(value)
  value.level = math.floor(value.level)
  value.xpQuarters = math.floor(value.xpQuarters)
  normalize_indices(value.skills)
  normalize_indices(value.choices)
end

-- SE 可把整数回读为浮点数，并将非连续档位键读成字符串。进入只接受整数的活动规则前恢复表示。
local function normalize_activity(state)
  local sign, share, invite, fan = state.signIn, state.dailyShare, state.invite, state.fanClub
  sign.claimedDays = math.floor(sign.claimedDays)
  sign.lastClaimDayIndex = math.tointeger(sign.lastClaimDayIndex)
  local totals = state.grantedTotals
  if type(totals) == "table" then
    totals.diamonds = math.tointeger(totals.diamonds)
    totals.beri = math.tointeger(totals.beri)
  end
  invite.totalGrantedDiamonds = math.tointeger(invite.totalGrantedDiamonds)
  fan.totalGrantedBeri = math.tointeger(fan.totalGrantedBeri)
  share.claimedCount = math.floor(share.claimedCount)
  invite.highestObservedCount = math.floor(invite.highestObservedCount)
  fan.claimedHighestLevel = math.floor(fan.claimedHighestLevel)
  fan.highestObservedLevel = math.floor(fan.highestObservedLevel)
  local claimed = invite.claimedThresholds
  -- SE 回读会丢失稀疏数字键。最高邀新人数与已达各档奖励在同一次主档变换中提交。
  for _, tier in ipairs(activity_catalog.list_invite_tiers()) do
    local key = tostring(tier.threshold)
    if tier.threshold <= invite.highestObservedCount or claimed[key] == true then
      claimed[tier.threshold], claimed[key] = true, nil
    end
  end
end

function profile_schema.upgrade_profile(record)
  if type(record) ~= "table" then
    return nil, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  local draft = profile_schema.deep_copy(record, true)
  normalize_stored_sequences(draft)
  local valid, reason = profile_schema.validate_profile(draft)
  if not valid then
    local compatible = schema_compat.migrate_profile(record)
    if not compatible.ok or type(compatible.profile) ~= "table" then
      if compatible.reason == schema_compat.REASONS.UNSUPPORTED_SCHEMA_VERSION then
        return nil, profile_schema.CANCEL_REASON.UNSUPPORTED_SCHEMA_VERSION
      end
      return nil, reason or compatible.reason
    end
    draft = profile_schema.deep_copy(compatible.profile, true)
    normalize_stored_sequences(draft)
  end

  if draft.schemaVersion == profile_schema.LEGACY_SCHEMA_VERSION then
    fill_missing(draft, "wallet", profile_schema.default_wallet())
    local progress = draft.growth
    if progress and type(progress.skills) == "table" and #progress.skills > 0 and progress.choices == nil then
      progress.choices = {}
    end
    fill_missing(draft, "growth", growth_rules.new())
    fill_missing(draft, "equipment", equipment_rules.new())
    fill_missing(draft, "reconciliation", profile_schema.default_reconciliation())
    ensure_table_field(draft, "deathHistory")
    fill_missing(draft, "reviveCounts", profile_schema.default_revive_counts())
    fill_missing(draft, "entitlements", default_entitlements())
    if draft.pendingDeath and draft.pendingDeath.status == nil then
      draft.pendingDeath.status = "pending"
    end
    draft.schemaVersion = 2
    local upgraded, invalidReason = profile_schema.validate_profile(draft)
    if not upgraded then return nil, invalidReason end
  end
  fill_missing(draft, "reviveCounts", profile_schema.default_revive_counts())
  draft.reviveCounts.revive_now = math.floor(tonumber(draft.reviveCounts.revive_now) or 0)
  draft.reviveCounts.revive_safe = math.floor(tonumber(draft.reviveCounts.revive_safe) or 0)
  if draft.revivalSpawn and draft.revivalSpawn.shieldDurationSeconds == nil then
    draft.revivalSpawn.shieldDurationSeconds = 5
  end
  ensure_table_field(draft.entitlements, "packs")
  ensure_table_field(draft.entitlements, "skins")
  for _, skin in pairs(draft.entitlements.skins) do skin.paid = math.floor(skin.paid) end
  normalize_growth(draft.growth)
  draft.testProgress = math.floor(draft.testProgress)
  draft.wallet.diamondBalance = math.floor(draft.wallet.diamondBalance)
  draft.wallet.beriBalance = math.floor(draft.wallet.beriBalance)
  local counts = draft.entitlements.creditedCounts
  for key, value in pairs(counts) do
    if is_product_count_key(key) then counts[key] = math.floor(tonumber(value)) end
  end
  draft.equipment.ammoId = math.floor(draft.equipment.ammoId)
  normalize_indices(draft.equipment.owned)
  if draft.pendingDeath then
    normalize_growth(draft.pendingDeath)
    if draft.pendingDeath.growthSnapshot then normalize_growth(draft.pendingDeath.growthSnapshot) end
    ensure_table_field(draft.pendingDeath, "postDeathRewards")
    ensure_table_field(draft.pendingDeath, "pauseReasons")
    if draft.pendingDeath.hitOrder then draft.pendingDeath.hitOrder = math.floor(draft.pendingDeath.hitOrder) end
    for _, reward in ipairs(draft.pendingDeath.postDeathRewards) do
      reward.xpQuarters = math.floor(reward.xpQuarters)
      if reward.beri then reward.beri = math.floor(reward.beri) end
      if reward.hitOrder then reward.hitOrder = math.floor(reward.hitOrder) end
    end
  end
  for _, death in ipairs(draft.deathHistory) do
    if death.beforePenalty then
      death.beforePenalty.level = math.floor(death.beforePenalty.level)
      death.beforePenalty.xpQuarters = math.floor(death.beforePenalty.xpQuarters)
    end
    if death.hitOrder then death.hitOrder = math.floor(death.hitOrder) end
  end
  for _, field in ipairs({ "incomingKills", "outgoingDeaths" }) do
    for _, entry in ipairs(draft.reconciliation[field] or {}) do
      for _, key in ipairs({
        "hitOrder", "xpQuarters", "beri", "victimEpoch", "killerEpoch",
        "victimLevel", "victimStreak", "frozenBounty",
      }) do
        if type(entry[key]) == "number" then entry[key] = math.floor(entry[key]) end
      end
    end
  end
  if not draft.statistics then settlement.restore_statistics(draft, profile_schema.make_event_op_id) end
  if draft.schemaVersion == 2 then
    draft.schemaVersion = profile_schema.SCHEMA_VERSION
    draft.activity = new_activity()
    draft.historyRank = new_rank()
    profile_schema.update_history(draft)
  else
    normalize_activity(draft.activity)
  end
  local finalValid, finalReason = profile_schema.validate_profile(draft)
  if not finalValid then return nil, finalReason end
  return draft, nil
end

function profile_schema.clone_profile(record)
  if record == nil then
    return nil
  end
  return profile_schema.deep_copy(record)
end

function profile_schema.get_credited_count(record, businessId)
  if type(record) ~= "table" or not is_non_empty_string(businessId) then
    return 0
  end
  local entitlements = type(record.entitlements) == "table" and record.entitlements or nil
  if not entitlements then
    return 0
  end
  local credited = type(entitlements.creditedCounts) == "table" and entitlements.creditedCounts or {}
  local explicitTotal = tonumber(credited[businessId]) or 0
  local versionPrefix = businessId .. ":"
  local sumByVersion = 0
  for key, value in pairs(credited) do
    if type(key) == "string"
      and key:sub(1, #versionPrefix) == versionPrefix
      and type(value) == "number"
      and value > 0 then
      sumByVersion = sumByVersion + value
    end
  end
  local total = math.max(explicitTotal, sumByVersion)
  if businessId == "auto_aim" and entitlements.autoAimOwned == true and total < 1 then
    return 1
  end
  return total
end

function profile_schema.to_session_profile_data(record)
  if type(record) ~= "table" then
    return nil
  end
  local result = {
    confirmedProgress = record.testProgress,
    growth = profile_schema.deep_copy(record.growth),
    wallet = profile_schema.deep_copy(record.wallet),
    equipment = profile_schema.deep_copy(record.equipment),
    entitlements = {
      autoAimOwned = record.entitlements.autoAimOwned,
      autoAimEnabled = record.entitlements.autoAimEnabled,
      diamondBalance = record.wallet.diamondBalance,
    },
    pendingDeath = profile_schema.deep_copy(record.pendingDeath),
  }
  if type(record.pendingDeath) == "table" then
    local rc = record.reviveCounts or profile_schema.default_revive_counts()
    result.reviveCounts = {
      revive_now = math.floor(tonumber(rc.revive_now) or 0),
      revive_safe = math.floor(tonumber(rc.revive_safe) or 0),
    }
  end
  if record.revivalSpawn ~= nil then
    result.revivalSpawn = profile_schema.deep_copy(record.revivalSpawn)
  end
  return result
end

return profile_schema
