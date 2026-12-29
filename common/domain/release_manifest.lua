-- M4-B1 发布版本清单唯一真源（L1 共享领域层，纯 Lua，零引擎依赖）。
-- 不变式：七类版本号只在此登记或从既有单一真源读取；双端启动横幅与握手共用同一清单和指纹。
local constants = require("common.core.constants")
local migrated_manifest = require("common.assets.migrated_manifest")
local official_catalog = require("common.assets.official_catalog")
local schema_compat = require("common.domain.schema_compat")

local release_manifest = {}

release_manifest.SCHEMA_VERSION = 1

release_manifest.VERSION_KINDS = {
  MAP = "map",
  PRESET = "preset",
  BUILD = "build",
  PROTOCOL = "protocol",
  DESIGN = "design",
  PROFILE_SCHEMA = "profileSchema",
  CATALOG = "catalog",
}

release_manifest.ORDERED_KINDS = {
  release_manifest.VERSION_KINDS.MAP,
  release_manifest.VERSION_KINDS.PRESET,
  release_manifest.VERSION_KINDS.BUILD,
  release_manifest.VERSION_KINDS.PROTOCOL,
  release_manifest.VERSION_KINDS.DESIGN,
  release_manifest.VERSION_KINDS.PROFILE_SCHEMA,
  release_manifest.VERSION_KINDS.CATALOG,
}

-- M3 五岛四港实测固定地图标识与策划表文档基线；策划表变更时递增 design 基线标识。
release_manifest.MAP_ID = "6b2a3110ee61587710523611"
release_manifest.DESIGN_TABLE_VERSION = "m3-design-baseline-v1"

release_manifest.REASONS = {
  INVALID_HANDSHAKE = "invalid_handshake",
  MISSING_RELEASE_HANDSHAKE = "missing_release_handshake",
  RELEASE_MISMATCH = "release_mismatch",
}

local FNV_OFFSET_BASIS = 2166136261
local FNV_PRIME = 16777619
local FNV_MASK = 0xFFFFFFFF

local function fnv1a(text, seed)
  local hash = seed or FNV_OFFSET_BASIS
  for index = 1, #text do
    hash = (hash ~ string.byte(text, index)) & FNV_MASK
    hash = (hash * FNV_PRIME) & FNV_MASK
  end
  return hash
end

local function copy_value(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for key, item in pairs(value) do
    copy[copy_value(key)] = copy_value(item)
  end
  return copy
end

local function canonical_value(value)
  local valueType = type(value)
  if valueType == "table" then
    local keys = {}
    for key in pairs(value) do
      keys[#keys + 1] = key
    end
    table.sort(keys, function(a, b)
      return tostring(a) < tostring(b)
    end)
    local parts = {}
    for index = 1, #keys do
      local key = keys[index]
      parts[#parts + 1] = tostring(key) .. ":" .. canonical_value(value[key])
    end
    return "{" .. table.concat(parts, ",") .. "}"
  end
  if valueType == "string" then
    return string.format("%q", value)
  end
  return tostring(value)
end

local function compute_preset_version()
  local manifest = migrated_manifest.get_manifest()
  local entries = manifest.entries or {}
  local keys = {}
  for index = 1, #entries do
    keys[index] = tostring(entries[index].key or "")
  end
  table.sort(keys)
  local canonical = tostring(manifest.schemaVersion) .. "|" .. tostring(#keys) .. "|" .. table.concat(keys, ",")
  return tostring(manifest.schemaVersion) .. ":" .. string.format("%08x", fnv1a(canonical))
end

local PRESET_VERSION = compute_preset_version()

function release_manifest.get_versions()
  return {
    map = release_manifest.MAP_ID,
    preset = PRESET_VERSION,
    build = constants.BUILD_TAG,
    protocol = constants.PROTOCOL_VERSION,
    design = release_manifest.DESIGN_TABLE_VERSION,
    profileSchema = schema_compat.CURRENT_SCHEMA_VERSION,
    catalog = official_catalog.CATALOG_VERSION,
  }
end

function release_manifest.fingerprint(versions)
  local values = versions ~= nil and versions or release_manifest.get_versions()
  assert(type(values) == "table", "versions must be a table")
  local parts = { "schema=" .. tostring(release_manifest.SCHEMA_VERSION) }
  for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
    parts[#parts + 1] = kind .. "=" .. canonical_value(values[kind])
  end
  return string.format("%08x", fnv1a(table.concat(parts, ";")))
end

function release_manifest.build_handshake(side, versions)
  assert(type(side) == "string" and #side > 0, "side must be a non-empty string")
  local values = versions ~= nil and copy_value(versions) or release_manifest.get_versions()
  return {
    schemaVersion = release_manifest.SCHEMA_VERSION,
    side = side,
    versions = values,
    fingerprint = release_manifest.fingerprint(values),
  }
end

local function normalize_handshake(source)
  if type(source) ~= "table" then
    return nil, release_manifest.REASONS.MISSING_RELEASE_HANDSHAKE
  end
  local handshake = source
  if source.releaseHandshake ~= nil then
    if type(source.releaseHandshake) ~= "table" then
      return nil, release_manifest.REASONS.INVALID_HANDSHAKE
    end
    handshake = source.releaseHandshake
  elseif source.versions == nil then
    return nil, release_manifest.REASONS.MISSING_RELEASE_HANDSHAKE
  end
  if type(handshake.versions) ~= "table" then
    return nil, release_manifest.REASONS.INVALID_HANDSHAKE
  end
  return {
    schemaVersion = handshake.schemaVersion,
    side = handshake.side,
    versions = handshake.versions,
    fingerprint = handshake.fingerprint,
  }, nil
end

function release_manifest.verify(localHandshake, peer)
  local localNormalized, localReason = normalize_handshake(localHandshake)
  if not localNormalized then
    return {
      ok = false,
      reason = release_manifest.REASONS.INVALID_HANDSHAKE,
      mismatches = {},
      detail = localReason,
    }
  end

  local peerNormalized, peerReason = normalize_handshake(peer)
  if not peerNormalized then
    return {
      ok = false,
      reason = peerReason,
      fingerprint = localNormalized.fingerprint,
      peerFingerprint = nil,
      mismatches = {},
    }
  end

  local mismatches = {}
  for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
    local localValue = localNormalized.versions[kind]
    local peerValue = peerNormalized.versions[kind]
    if peerValue == nil then
      mismatches[#mismatches + 1] = { kind = kind, localValue = localValue, peerValue = nil }
    elseif canonical_value(localValue) ~= canonical_value(peerValue) then
      mismatches[#mismatches + 1] = { kind = kind, localValue = localValue, peerValue = peerValue }
    end
  end

  local expectedPeerFingerprint = release_manifest.fingerprint(peerNormalized.versions)
  -- 版本类已逐项不一致时由具体类目定位；仅在类目全一致时单独核对指纹自洽性。
  if #mismatches == 0 and peerNormalized.fingerprint ~= expectedPeerFingerprint then
    mismatches[#mismatches + 1] = {
      kind = "fingerprint",
      localValue = localNormalized.fingerprint,
      peerValue = peerNormalized.fingerprint,
    }
  end

  local ok = #mismatches == 0
  local reason = nil
  if not ok then
    reason = release_manifest.REASONS.RELEASE_MISMATCH
  end
  return {
    ok = ok,
    reason = reason,
    fingerprint = localNormalized.fingerprint,
    peerFingerprint = peerNormalized.fingerprint,
    mismatches = mismatches,
  }
end

function release_manifest.attach_to_banner(banner, side)
  assert(type(banner) == "table", "banner must be a table")
  local handshake = release_manifest.build_handshake(side)
  banner.releaseManifest = copy_value(handshake.versions)
  banner.releaseFingerprint = handshake.fingerprint
  banner.releaseHandshake = handshake
  return handshake
end

function release_manifest.verify_banner_fields(banner)
  if type(banner) ~= "table" then
    return { ok = false, mismatches = { { kind = "banner", localValue = nil, peerValue = nil } } }
  end
  local mismatches = {}
  local versions = release_manifest.get_versions()
  if banner.buildTag ~= versions.build then
    mismatches[#mismatches + 1] = { kind = "build", localValue = versions.build, peerValue = banner.buildTag }
  end
  if banner.protocolVersion ~= versions.protocol then
    mismatches[#mismatches + 1] = {
      kind = "protocol", localValue = versions.protocol, peerValue = banner.protocolVersion,
    }
  end
  if type(banner.releaseHandshake) ~= "table" then
    mismatches[#mismatches + 1] = { kind = "releaseHandshake", localValue = "handshake", peerValue = nil }
  else
    local verdict = release_manifest.verify(versions, banner.releaseHandshake)
    for _, mismatch in ipairs(verdict.mismatches) do
      mismatches[#mismatches + 1] = mismatch
    end
  end
  return { ok = #mismatches == 0, mismatches = mismatches }
end

return release_manifest
