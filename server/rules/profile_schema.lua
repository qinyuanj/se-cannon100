-- 服务端账号主档结构、M0 兼容升级、五项存储隔离元数据与按键隔离规则（纯 Lua，零引擎依赖）。
-- 不变式：所有公开构造/拷贝/升级函数均返回深拷贝；升级只补缺失字段并保留未知字段，绝不静默覆盖旧档。
local constants = require("common.m0.constants")

local profile_schema = {
  LEGACY_SCHEMA_VERSION = 1,
  SCHEMA_VERSION = 2,

  -- SE DataStore 集合名与作用域长度与字符约束（见 EggyAPI Enums.DataStoreErrorCode）。
  MAX_DATASTORE_IDENTIFIER_LENGTH = 50,

  DEFAULT_DATASTORE_NAME = "se_cannon100_m0_profiles",
  DEFAULT_TEST_SCOPE = "m0_test",
  DEFAULT_ENVIRONMENT = "studio_test",
  DEFAULT_MAP_ID = "m0_map",
  DEFAULT_TEST_ACCOUNT_ALIAS = "test_default",

  DEFAULT_LEASE_TTL_SECONDS = 30,
  DEFAULT_LEASE_RENEW_INTERVAL_SECONDS = 10,
  DEFAULT_LEASE_WAIT_RETRY_SECONDS = 1,
  DEFAULT_MAX_CONFLICT_RETRIES = 5,
  DEFAULT_SHUTDOWN_WAIT_TIMEOUT_SECONDS = 30,

  MAX_LEVEL = 32,
  QUARTERS_PER_XP = 4,
  MAX_SAFE_INTEGER = 9007199254740991,

  DEFAULT_GROWTH_LEVEL = 1,
  DEFAULT_XP_QUARTERS = 0,
  DEFAULT_GROWTH_CHOICES = { 1, 10, 23 },
  DEFAULT_EQUIPMENT_OWNED = { 1, 6, 14, 20 },
  DEFAULT_AMMO_ID = 1,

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

function profile_schema.deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[profile_schema.deep_copy(key)] = profile_schema.deep_copy(item)
  end
  return copy
end

function profile_schema.default_growth()
  return {
    level = profile_schema.DEFAULT_GROWTH_LEVEL,
    xpQuarters = profile_schema.DEFAULT_XP_QUARTERS,
    skills = {},
    choices = profile_schema.deep_copy(profile_schema.DEFAULT_GROWTH_CHOICES),
  }
end

function profile_schema.default_wallet()
  return {
    diamondBalance = 0,
    beriBalance = 0,
  }
end

function profile_schema.default_equipment()
  return {
    owned = profile_schema.deep_copy(profile_schema.DEFAULT_EQUIPMENT_OWNED),
    ammoId = profile_schema.DEFAULT_AMMO_ID,
  }
end

function profile_schema.default_reconciliation()
  return {
    incomingKills = {},
    outgoingDeaths = {},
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
    growth = profile_schema.default_growth(),
    wallet = profile_schema.default_wallet(),
    equipment = profile_schema.default_equipment(),
    deathHistory = {},
    reconciliation = profile_schema.default_reconciliation(),
    entitlements = {
      autoAimOwned = false,
      autoAimEnabled = false,
      creditedCounts = {},
      deliveryEvidence = {},
      pendingVerifications = {},
      revocationRecords = {},
      pendingReconcile = false,
    },
  }
end

local function validate_growth_fields(growth)
  return type(growth) == "table"
    and is_positive_integer(growth.level)
    and growth.level <= profile_schema.MAX_LEVEL
    and is_non_negative_integer(growth.xpQuarters)
    and is_unique_positive_integer_sequence(growth.skills)
    and is_unique_positive_integer_sequence(growth.choices)
end

local function validate_post_death_rewards(rewards)
  return is_dense_sequence(rewards, function(entry)
    return type(entry) == "table"
      and is_non_negative_integer(entry.xpQuarters)
      and (entry.businessId == nil or is_non_empty_string(entry.businessId))
      and (entry.eventType == nil or is_non_empty_string(entry.eventType))
  end)
end

local function validate_pending_death(pending)
  return type(pending) == "table"
    and is_non_empty_string(pending.deathId)
    and pending.status == "pending"
    and is_positive_integer(pending.level)
    and pending.level <= profile_schema.MAX_LEVEL
    and is_non_negative_integer(pending.xpQuarters)
    and is_unique_positive_integer_sequence(pending.skills)
    and is_unique_positive_integer_sequence(pending.choices)
    and (pending.growthSnapshot == nil or validate_growth_fields(pending.growthSnapshot))
    and validate_post_death_rewards(pending.postDeathRewards or {})
    and (pending.reviveAtSeconds == nil or is_finite_number(pending.reviveAtSeconds))
    and (pending.frozenAtSeconds == nil or is_finite_number(pending.frozenAtSeconds))
    and (pending.hitOrder == nil or is_non_negative_integer(pending.hitOrder))
end

local function validate_death_history(history)
  return is_dense_sequence(history, function(entry)
    return type(entry) == "table"
      and is_non_empty_string(entry.deathId)
      and (entry.settlementMode == nil or is_non_empty_string(entry.settlementMode))
  end)
end

local function validate_reconciliation_records(records)
  return is_dense_sequence(records, function(entry)
    return type(entry) == "table"
      and is_non_empty_string(entry.deathId)
      and (entry.status == nil or is_non_empty_string(entry.status))
      and (entry.hitOrder == nil or is_non_negative_integer(entry.hitOrder))
      and (entry.xpQuarters == nil or is_non_negative_integer(entry.xpQuarters))
      and (entry.beri == nil or is_non_negative_integer(entry.beri))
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
    and is_integer_number(equipment.ammoId)
    and equipment.ammoId >= 1
    and equipment.ammoId <= 5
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
  if not is_finite_number(record.testProgress) or record.testProgress < 0 then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if type(record.processedOps) ~= "table" then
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
  if type(record.entitlements) ~= "table" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  local entitlements = record.entitlements
  if type(entitlements.autoAimOwned) ~= "boolean"
    or type(entitlements.autoAimEnabled) ~= "boolean"
    or type(entitlements.creditedCounts) ~= "table"
    or type(entitlements.deliveryEvidence) ~= "table"
    or type(entitlements.pendingVerifications) ~= "table"
    or type(entitlements.revocationRecords) ~= "table"
    or type(entitlements.pendingReconcile) ~= "boolean" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  return true, nil
end

local function ensure_table_field(container, field)
  if container[field] == nil then
    container[field] = {}
  end
end

function profile_schema.upgrade_profile(record)
  local valid, reason = profile_schema.validate_profile(record)
  if not valid then
    return nil, reason
  end

  local draft = profile_schema.deep_copy(record)
  if type(draft.wallet) ~= "table" then
    draft.wallet = {}
  end
  if draft.wallet.diamondBalance == nil then
    draft.wallet.diamondBalance = 0
  end
  if draft.wallet.beriBalance == nil then
    draft.wallet.beriBalance = 0
  end

  if type(draft.entitlements) ~= "table" then
    draft.entitlements = {}
  end
  draft.entitlements.autoAimOwned = draft.entitlements.autoAimOwned == true
  draft.entitlements.autoAimEnabled = draft.entitlements.autoAimEnabled == true
  ensure_table_field(draft.entitlements, "creditedCounts")
  ensure_table_field(draft.entitlements, "deliveryEvidence")
  ensure_table_field(draft.entitlements, "pendingVerifications")
  ensure_table_field(draft.entitlements, "revocationRecords")
  draft.entitlements.pendingReconcile = draft.entitlements.pendingReconcile == true

  if draft.growth == nil then
    draft.growth = profile_schema.default_growth()
  else
    if draft.growth.level == nil then
      draft.growth.level = profile_schema.DEFAULT_GROWTH_LEVEL
    end
    if draft.growth.xpQuarters == nil then
      draft.growth.xpQuarters = profile_schema.DEFAULT_XP_QUARTERS
    end
    ensure_table_field(draft.growth, "skills")
    if draft.growth.choices == nil then
      draft.growth.choices = profile_schema.deep_copy(profile_schema.DEFAULT_GROWTH_CHOICES)
    end
  end

  if draft.equipment == nil then
    draft.equipment = profile_schema.default_equipment()
  else
    if draft.equipment.owned == nil then
      draft.equipment.owned = profile_schema.deep_copy(profile_schema.DEFAULT_EQUIPMENT_OWNED)
    end
    if draft.equipment.ammoId == nil then
      draft.equipment.ammoId = profile_schema.DEFAULT_AMMO_ID
    end
  end

  if draft.deathHistory == nil then
    draft.deathHistory = {}
  end
  if draft.reconciliation == nil then
    draft.reconciliation = profile_schema.default_reconciliation()
  else
    ensure_table_field(draft.reconciliation, "incomingKills")
    ensure_table_field(draft.reconciliation, "outgoingDeaths")
  end
  if draft.pendingDeath ~= nil then
    if draft.pendingDeath.status == nil then
      draft.pendingDeath.status = "pending"
    end
    ensure_table_field(draft.pendingDeath, "postDeathRewards")
  end

  draft.schemaVersion = profile_schema.SCHEMA_VERSION
  local upgraded, invalidReason = profile_schema.validate_profile(draft)
  if not upgraded then
    return nil, invalidReason
  end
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
  -- 进入此处的主档已由 upgrade_profile 规范化并校验，不再复制第二套默认值或重复校验。
  -- 只传 session 需要的跨次资产、成长、装配、待结算阵亡和 M0 权益；对账线索由主线程按需读取。
  return {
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
end

return profile_schema
