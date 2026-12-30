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

function ship_appearance_resolver.resolve_deck_offset(source)
  local deck = type(source) == "table" and source.deckOffset or nil
  if is_valid_vec3(deck) then
    return { x = deck.x, y = deck.y, z = deck.z }
  end
  return { x = 0, y = migrated_manifest.DEFAULT_DECK_OFFSET_Y_METERS, z = 0 }
end

function ship_appearance_resolver.resolve(options)
  local opts = type(options) == "table" and options or {}
  local requestedKey = type(opts.shipKey) == "string" and #opts.shipKey > 0
    and opts.shipKey
    or migrated_manifest.DEFAULT_SHIP_KEY

  local resolved
  if opts.forceSimplified == true then
    resolved = migrated_manifest.resolve_simplified_ship_appearance(requestedKey, {
      fallbackShipKey = opts.fallbackShipKey,
      tenKillScaled = opts.tenKillScaled == true,
      reason = opts.simplifiedReason or "preset_unavailable",
    })
  else
    resolved = migrated_manifest.resolve_ship_appearance(requestedKey, {
      manifest = opts.manifest,
      fallbackShipKey = opts.fallbackShipKey,
      tenKillScaled = opts.tenKillScaled == true,
    })
  end

  local cal = resolved.calibration
  local preset = resolved.mode == migrated_manifest.APPEARANCE_MODES.PRESET
  return {
    mode = resolved.mode,
    adapterKind = preset and ship_appearance_resolver.ADAPTER_KINDS.PRESET
      or ship_appearance_resolver.ADAPTER_KINDS.SIMPLIFIED_HULL,
    adapterId = preset and ("ship_preset:" .. resolved.resolvedKey) or ship_appearance_resolver.DEFAULT_ADAPTER_ID,
    requestedKey = resolved.requestedKey,
    resolvedKey = resolved.resolvedKey,
    fallbackFrom = resolved.fallbackFrom,
    fallbackReason = resolved.fallbackReason or resolved.reason,
    presetUri = resolved.presetUri,
    prefabId = resolved.prefabId,
    localOffset = {
      x = cal.localOffset.x,
      y = cal.localOffset.y + cal.waterlineOffsetY,
      z = cal.localOffset.z,
    },
    localYawDeg = cal.forwardYawDeg,
    scale = cal.uniformScale,
    deckOffset = cal.deckOffset,
    muzzleOffset = cal.muzzleOffset,
    tenKillScaled = resolved.tenKillScaled,
    scaleMultiplier = resolved.scaleMultiplier,
  }
end

return ship_appearance_resolver
