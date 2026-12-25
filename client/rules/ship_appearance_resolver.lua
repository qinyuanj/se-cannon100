-- 客户端船体外观选配与标定投影规则（纯 Lua，零引擎依赖）。
-- 不变式：基于 common.assets.migrated_manifest 生成确定性装配计划；未迁入或异常参数均安全回退简化船体与默认甲板站位。
local migrated_manifest = require("common.assets.migrated_manifest")

local ship_appearance_resolver = {}

ship_appearance_resolver.ADAPTER_KINDS = {
  PRESET = "preset",
  SIMPLIFIED_HULL = "simplified_hull",
}

ship_appearance_resolver.DEFAULT_ADAPTER_ID = "m0_simplified_hull"

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

local function is_valid_vec3(vec)
  return type(vec) == "table"
    and is_finite_number(vec.x)
    and is_finite_number(vec.y)
    and is_finite_number(vec.z)
end

local function clone_vec3_or_default(vec, defaultX, defaultY, defaultZ)
  if is_valid_vec3(vec) then
    return { x = vec.x, y = vec.y, z = vec.z }
  end
  return { x = defaultX, y = defaultY, z = defaultZ }
end

function ship_appearance_resolver.resolve_deck_offset(source)
  local raw = type(source) == "table" and source.deckOffset or nil
  return clone_vec3_or_default(raw, 0, migrated_manifest.DEFAULT_DECK_OFFSET_Y_METERS, 0)
end

function ship_appearance_resolver.resolve(options)
  local opts = type(options) == "table" and options or {}
  local requestedKey = type(opts.shipKey) == "string" and #opts.shipKey > 0
    and opts.shipKey
    or migrated_manifest.DEFAULT_SHIP_KEY

  local resolved = migrated_manifest.resolve_ship_appearance(requestedKey, {
    manifest = opts.manifest,
    fallbackShipKey = opts.fallbackShipKey,
    tenKillScaled = opts.tenKillScaled == true,
  })

  local cal = type(resolved.calibration) == "table" and resolved.calibration or {}
  local baseOffset = clone_vec3_or_default(cal.localOffset, 0, 0, 0)
  local waterlineY = is_finite_number(cal.waterlineOffsetY) and cal.waterlineOffsetY or 0
  local deckOffset = clone_vec3_or_default(
    cal.deckOffset,
    0,
    migrated_manifest.DEFAULT_DECK_OFFSET_Y_METERS,
    0
  )
  local muzzleOffset = clone_vec3_or_default(cal.muzzleOffset, 0, 0, 0)
  local scale = (is_finite_number(cal.uniformScale) and cal.uniformScale > 0) and cal.uniformScale or 1
  local yawDeg = is_finite_number(cal.forwardYawDeg) and cal.forwardYawDeg or 0

  if resolved.mode == migrated_manifest.APPEARANCE_MODES.PRESET then
    return {
      mode = migrated_manifest.APPEARANCE_MODES.PRESET,
      adapterKind = ship_appearance_resolver.ADAPTER_KINDS.PRESET,
      adapterId = "ship_preset:" .. resolved.resolvedKey,
      requestedKey = resolved.requestedKey,
      resolvedKey = resolved.resolvedKey,
      fallbackFrom = resolved.fallbackFrom,
      fallbackReason = resolved.fallbackReason,
      presetUri = resolved.presetUri,
      prefabId = resolved.prefabId,
      localOffset = {
        x = baseOffset.x,
        y = baseOffset.y + waterlineY,
        z = baseOffset.z,
      },
      localYawDeg = yawDeg,
      scale = scale,
      deckOffset = deckOffset,
      muzzleOffset = muzzleOffset,
      tenKillScaled = resolved.tenKillScaled == true,
      scaleMultiplier = resolved.scaleMultiplier or 1,
    }
  end

  return {
    mode = migrated_manifest.APPEARANCE_MODES.FALLBACK_SIMPLIFIED,
    adapterKind = ship_appearance_resolver.ADAPTER_KINDS.SIMPLIFIED_HULL,
    adapterId = ship_appearance_resolver.DEFAULT_ADAPTER_ID,
    requestedKey = resolved.requestedKey,
    resolvedKey = nil,
    fallbackFrom = nil,
    fallbackReason = resolved.reason,
    presetUri = nil,
    prefabId = nil,
    localOffset = { x = 0, y = 0, z = 0 },
    localYawDeg = 0,
    scale = resolved.scaleMultiplier or 1,
    deckOffset = deckOffset,
    muzzleOffset = muzzleOffset,
    tenKillScaled = resolved.tenKillScaled == true,
    scaleMultiplier = resolved.scaleMultiplier or 1,
  }
end

return ship_appearance_resolver
