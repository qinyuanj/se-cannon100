-- 服务端账号主档结构、五项存储隔离元数据与按键隔离规则（纯 Lua，零引擎依赖）。
-- 不变式：所有公开构造/拷贝函数均返回深拷贝，避免外部引用意外修改持久化主档。
local constants = require("common.m0.constants")

local profile_schema = {
  SCHEMA_VERSION = 1,

  -- SE DataStore 集合名与作用域长度与字符约束（见 EggyAPI Enums.DataStoreErrorCode）。
  MAX_DATASTORE_IDENTIFIER_LENGTH = 50,

  DEFAULT_DATASTORE_NAME = "se_cannon100_m0_profiles",
  DEFAULT_TEST_SCOPE = "m0_test",
  DEFAULT_ENVIRONMENT = "studio_test",
  DEFAULT_MAP_ID = "m0_map",
  DEFAULT_TEST_ACCOUNT_ALIAS = "test_default",

  DEFAULT_LEASE_TTL_SECONDS = 60,
  DEFAULT_LEASE_RENEW_INTERVAL_SECONDS = 20,
  DEFAULT_LEASE_WAIT_RETRY_SECONDS = 1,
  DEFAULT_MAX_CONFLICT_RETRIES = 5,
  DEFAULT_SHUTDOWN_WAIT_TIMEOUT_SECONDS = 30,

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

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

function profile_schema.deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for k, v in pairs(value) do
    copy[profile_schema.deep_copy(k)] = profile_schema.deep_copy(v)
  end
  return copy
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
    wallet = {
      diamondBalance = 0,
    },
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

function profile_schema.validate_profile(record)
  if type(record) ~= "table" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not is_finite_number(record.schemaVersion) or record.schemaVersion < 1 then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if record.schemaVersion > profile_schema.SCHEMA_VERSION then
    return false, profile_schema.CANCEL_REASON.UNSUPPORTED_SCHEMA_VERSION
  end
  if not is_finite_number(record.revision) or record.revision < 1 then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if type(record.lease) ~= "table" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not is_finite_number(record.lease.epoch) or record.lease.epoch < 1 then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not is_finite_number(record.lease.expiresAtSeconds) then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if not is_finite_number(record.testProgress) or record.testProgress < 0 then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  if type(record.processedOps) ~= "table" then
    return false, profile_schema.CANCEL_REASON.INVALID_PROFILE
  end
  return true, nil
end

function profile_schema.upgrade_profile(record)
  local ok, reason = profile_schema.validate_profile(record)
  if not ok then
    return nil, reason
  end
  local draft = profile_schema.deep_copy(record)
  if type(draft.wallet) ~= "table" then
    draft.wallet = {}
  end
  if not is_finite_number(draft.wallet.diamondBalance) or draft.wallet.diamondBalance < 0 then
    draft.wallet.diamondBalance = 0
  end
  if type(draft.entitlements) ~= "table" then
    draft.entitlements = {}
  end
  draft.entitlements.autoAimOwned = draft.entitlements.autoAimOwned == true
  draft.entitlements.autoAimEnabled = draft.entitlements.autoAimEnabled == true
  if type(draft.entitlements.creditedCounts) ~= "table" then
    draft.entitlements.creditedCounts = {}
  end
  if type(draft.entitlements.deliveryEvidence) ~= "table" then
    draft.entitlements.deliveryEvidence = {}
  end
  if type(draft.entitlements.pendingVerifications) ~= "table" then
    draft.entitlements.pendingVerifications = {}
  end
  if type(draft.entitlements.revocationRecords) ~= "table" then
    draft.entitlements.revocationRecords = {}
  end
  draft.entitlements.pendingReconcile = draft.entitlements.pendingReconcile == true
  draft.schemaVersion = profile_schema.SCHEMA_VERSION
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
  local wallet = type(record.wallet) == "table" and record.wallet or {}
  local entitlements = type(record.entitlements) == "table" and record.entitlements or {}
  return {
    confirmedProgress = record.testProgress or 0,
    entitlements = {
      autoAimOwned = entitlements.autoAimOwned == true,
      autoAimEnabled = entitlements.autoAimEnabled == true,
      diamondBalance = wallet.diamondBalance or 0,
    },
  }
end

return profile_schema
