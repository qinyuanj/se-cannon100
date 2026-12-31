-- M4-B1 发布版本清单唯一真源（L1 共享领域层，纯 Lua，零引擎依赖）。
-- 不变式：七类版本号只在此登记或从既有单一真源/真实内容指纹计算；双端启动横幅与握手共用同一清单和指纹。
local constants = require("common.core.constants")
local migrated_manifest = require("common.assets.migrated_manifest")
local official_catalog = require("common.assets.official_catalog")
local schema_compat = require("common.domain.schema_compat")
local default_growth_rules = require("common.domain.growth")
local default_equipment_rules = require("common.domain.equipment")
local default_ship_stats = require("common.domain.ship_stats")
local default_weapons = require("common.domain.weapons")
local default_bounty_rules = require("common.domain.bounty_rules")
local default_commerce_catalog = require("common.domain.commerce_catalog")
local default_commerce_bindings = require("common.domain.commerce_bindings")
local default_rewards = require("common.domain.rewards")
local default_activity_catalog = require("common.domain.activity_catalog")
local default_ballistics = require("common.domain.ballistics")
local default_scene_config = require("common.domain.scene_config")
local default_sea_map = require("common.domain.sea_map")
local default_route_config = require("common.domain.route_config")
local default_harbor_geometry = require("common.domain.harbor_geometry")
local default_history_rank_schema = require("common.domain.history_rank_schema")
local default_repair_ledger = require("common.domain.repair_ledger")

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

-- M3 五岛四港实测固定地图标识；其余版本类由真实内容或单一真源计算，不维护第二份臆造标签。
release_manifest.MAP_ID = "6b2a3110ee61587710523611"

release_manifest.REASONS = {
  INVALID_HANDSHAKE = "invalid_handshake",
  MISSING_RELEASE_HANDSHAKE = "missing_release_handshake",
  RELEASE_MISMATCH = "release_mismatch",
}

local VALID_SIDES = {
  [constants.SIDES.CLIENT] = true,
  [constants.SIDES.SERVER] = true,
}

local VERSION_KIND_TYPES = {
  map = "string",
  preset = "string",
  build = "string",
  protocol = "integer",
  design = "string",
  profileSchema = "integer",
  catalog = "string",
}

local FNV_OFFSET_BASIS = 2166136261
local FNV_PRIME = 16777619
local FNV_MASK = 0xFFFFFFFF
local MULTI_LEVEL_PROBE_QUARTERS = 20000
local MULTI_LEVEL_FRACTION_NUMERATOR = 10
local QUARTER_EDGE_PROBES = { 500, 600, 650, 700 }
local QUARTER_EDGE_LEVELS = { 2, 5, 10, 20 }
local QUARTER_EDGE_FRACTION_PROBES = {
  { numerator = 1, denominator = 1, quarters = 600 },
  { numerator = 13, denominator = 12, quarters = 650 },
}
local AMMO_SKIN_SAMPLE_LEVELS = { 1, 2, 16, 32 }
local REWARD_BUCKET_SAMPLE_ROLLS = { 1, 20, 25, 35, 40, 50, 60, 70, 75, 80, 85, 90, 97, 100 }

local string_byte = string.byte
local string_format = string.format
local math_type = math.type
local math_huge = math.huge
local table_sort = table.sort

local function fnv1a(text, seed)
  local hash = seed or FNV_OFFSET_BASIS
  for index = 1, #text do
    hash = ((hash ~ string_byte(text, index)) * FNV_PRIME) & FNV_MASK
  end
  return hash
end

local function fnv1a_byte(hash, byteValue)
  return ((hash ~ byteValue) * FNV_PRIME) & FNV_MASK
end

local function compare_canonical_keys(a, b)
  local typeA, typeB = type(a), type(b)
  if typeA ~= typeB then
    return typeA < typeB
  end
  if typeA == "number" or typeA == "string" then
    return a < b
  end
  return tostring(a) < tostring(b)
end

local function normalize_source_text(text)
  return (tostring(text or ""):gsub("\r\n", "\n"):gsub("\r", "\n"))
end

function release_manifest.digest_source_text(text)
  return string_format("%08x", fnv1a(normalize_source_text(text)))
end

-- 三份策划表与编辑器场景/实机回执只能离线读取；生产 Lua 不触碰 io，登记已提交内容的确定性摘要，
-- 由离线测试重算比对。场景回执仅冻结 visualLayer.reopen 聚合基线（133 预设/17 根/2730 对象），不伪造逐预设明细。
release_manifest.SOURCE_DOCUMENT_VERSIONS = {
  ["docs/game-spec.md"] = "ff7ca099",
  ["docs/monetization.md"] = "7f298ae1",
  ["docs/assets-and-map.md"] = "3c61048a",
  ["docs/m3-scene-receipt.json"] = "ff6d1965",
}

release_manifest.SCENE_RECEIPT_BASELINE = {
  source = "docs/m3-scene-receipt.json",
  prefabs = 133,
  roots = 17,
  objects = 2730,
  islands = 5,
  harbors = 4,
}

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
    table_sort(keys, compare_canonical_keys)
    local parts = {}
    for index = 1, #keys do
      local key = keys[index]
      parts[#parts + 1] = type(key) .. ":" .. tostring(key) .. "=" .. canonical_value(value[key])
    end
    return "{" .. table.concat(parts, ";") .. "}"
  end
  if valueType == "string" then
    return string_format("%q", value)
  end
  if valueType == "number" then
    if value ~= value then
      return "nan"
    end
    if value == math_huge then
      return "inf"
    end
    if value == -math_huge then
      return "-inf"
    end
    if math_type(value) == "integer" then
      return string_format("%d", value)
    end
    return string_format("%.17g", value)
  end
  if valueType == "boolean" or valueType == "nil" then
    return tostring(value)
  end
  return "<" .. valueType .. ">"
end

-- 流式规范化 FNV-1a：避免为整棵设计快照分配数 MB 临时拼接字符串，且保持与 canonical_value 逐字节同源。
local function hash_canonical(value, seed)
  local hash = seed or FNV_OFFSET_BASIS
  local valueType = type(value)
  if valueType == "table" then
    hash = fnv1a_byte(hash, 123) -- '{'
    local seqLen = #value
    local keyCount = 0
    local isSequence = true
    for key in pairs(value) do
      keyCount = keyCount + 1
      if isSequence and (type(key) ~= "number" or math_type(key) ~= "integer" or key < 1 or key > seqLen) then
        isSequence = false
      end
    end
    if isSequence and keyCount == seqLen then
      for index = 1, seqLen do
        if index > 1 then
          hash = fnv1a_byte(hash, 59) -- ';'
        end
        hash = fnv1a("number:" .. tostring(index) .. "=", hash)
        hash = hash_canonical(value[index], hash)
      end
    else
      local keys = {}
      for key in pairs(value) do
        keys[#keys + 1] = key
      end
      table_sort(keys, compare_canonical_keys)
      for index = 1, #keys do
        if index > 1 then
          hash = fnv1a_byte(hash, 59) -- ';'
        end
        local key = keys[index]
        hash = fnv1a(type(key) .. ":" .. tostring(key) .. "=", hash)
        hash = hash_canonical(value[key], hash)
      end
    end
    return fnv1a_byte(hash, 125) -- '}'
  end
  if valueType == "string" then
    return fnv1a(string_format("%q", value), hash)
  end
  if valueType == "number" then
    if value ~= value then
      return fnv1a("nan", hash)
    end
    if value == math_huge then
      return fnv1a("inf", hash)
    end
    if value == -math_huge then
      return fnv1a("-inf", hash)
    end
    if math_type(value) == "integer" then
      return fnv1a(string_format("%d", value), hash)
    end
    return fnv1a(string_format("%.17g", value), hash)
  end
  if valueType == "boolean" or valueType == "nil" then
    return fnv1a(tostring(value), hash)
  end
  return fnv1a("<" .. valueType .. ">", hash)
end

-- 七类版本号只接受固定标量，不递归比较任意表结构。
local function scalar_text(value)
  local valueType = type(value)
  if valueType == "string" then
    return "s:" .. string_format("%q", value)
  end
  if valueType == "number" then
    if math_type(value) == "integer" then
      return "n:" .. string_format("%d", value)
    end
    return "n:" .. string_format("%.17g", value)
  end
  if valueType == "boolean" then
    return "b:" .. tostring(value)
  end
  if value == nil then
    return "nil"
  end
  return valueType .. ":" .. tostring(value)
end

local function is_valid_version_value(kind, value)
  local expected = VERSION_KIND_TYPES[kind]
  if expected == "string" then
    return type(value) == "string" and #value > 0
  end
  if expected == "integer" then
    return type(value) == "number" and math_type(value) == "integer" and value >= 1
  end
  return false
end

-- 运行时迁移清单条目内容与 docs/m3-scene-receipt.json 的 visualLayer.reopen（见 docs/assets-and-map.md）
-- 固定的编辑器场景预设聚合基线（133 预设/17 根/2730 对象）及三份策划表来源摘要一并纳入 preset；
-- 回执只登记聚合基线，不伪造逐预设明细。
function release_manifest.compute_preset_version(manifest)
  local source = type(manifest) == "table" and manifest or migrated_manifest.get_manifest()
  local entries = type(source.entries) == "table" and source.entries or {}
  local ordered = {}
  for index = 1, #entries do
    ordered[index] = entries[index]
  end
  table_sort(ordered, function(a, b)
    local keyA = type(a) == "table" and tostring(a.key or "") or ""
    local keyB = type(b) == "table" and tostring(b.key or "") or ""
    if keyA ~= keyB then
      return keyA < keyB
    end
    return canonical_value(a) < canonical_value(b)
  end)
  local schemaVersion = source.schemaVersion or migrated_manifest.SCHEMA_VERSION
  local canonical = tostring(schemaVersion) .. "|" .. tostring(#ordered) .. "|" .. canonical_value(ordered)
    .. "|" .. canonical_value(release_manifest.SOURCE_DOCUMENT_VERSIONS)
    .. "|" .. canonical_value(release_manifest.SCENE_RECEIPT_BASELINE)
  return tostring(schemaVersion) .. ":" .. string_format("%08x", fnv1a(canonical))
end

local function snapshot_public_module(module)
  local snapshot = {}
  for key, value in pairs(module) do
    if type(value) ~= "function" then
      snapshot[key] = copy_value(value)
    end
  end
  return snapshot
end

function release_manifest.collect_design_snapshot(sources)
  local src = type(sources) == "table" and sources or {}
  local growth_rules = src.growth or default_growth_rules
  local equipment_rules = src.equipment or default_equipment_rules
  local ship_stats = src.ship_stats or default_ship_stats
  local weapons = src.weapons or default_weapons
  local bounty_rules = src.bounty_rules or default_bounty_rules
  local commerce_catalog = src.commerce_catalog or default_commerce_catalog
  local commerce_bindings = src.commerce_bindings or default_commerce_bindings
  local rewards = src.rewards or default_rewards
  local activity_catalog = src.activity_catalog or default_activity_catalog
  local ballistics = src.ballistics or default_ballistics
  local scene_config = src.scene_config or default_scene_config
  local sea_map = src.sea_map or default_sea_map
  local route_config = src.route_config or default_route_config
  local harbor_geometry = src.harbor_geometry or default_harbor_geometry
  local history_rank_schema = src.history_rank_schema or default_history_rank_schema
  local repair_ledger = src.repair_ledger or default_repair_ledger
  local snapshot = {
    growth = {},
    equipment = {},
    ship_stats = {},
    weapons = {},
    bounty_rules = { public = {}, streaks = {} },
    commerce_catalog = { items = {} },
    commerce_bindings = copy_value(commerce_bindings),
    rewards = {},
    activity_catalog = snapshot_public_module(activity_catalog),
    growth_behavior = {},
    ballistics_behavior = {},
    scene = {},
    sea_map = {},
    route = {},
    harbor_geometry = {},
    history_rank_behavior = {},
    repair_ledger_behavior = {},
    growth_public = snapshot_public_module(growth_rules),
    equipment_public = snapshot_public_module(equipment_rules),
    ship_stats_public = snapshot_public_module(ship_stats),
    weapons_public = snapshot_public_module(weapons),
    rewards_public = snapshot_public_module(rewards),
    ballistics_public = snapshot_public_module(ballistics),
    scene_config_public = snapshot_public_module(scene_config),
    sea_map_public = snapshot_public_module(sea_map),
    route_config_public = snapshot_public_module(route_config),
    harbor_geometry_public = snapshot_public_module(harbor_geometry),
    history_rank_schema = snapshot_public_module(history_rank_schema),
    repair_ledger = snapshot_public_module(repair_ledger),
    source_documents = copy_value(release_manifest.SOURCE_DOCUMENT_VERSIONS),
    scene_receipt_baseline = copy_value(release_manifest.SCENE_RECEIPT_BASELINE),
  }

  for level = 1, growth_rules.MAX_LEVEL do
    snapshot.growth[#snapshot.growth + 1] = {
      kind = "level",
      level = level,
      info = growth_rules.level_info(level),
      reviveDelaySeconds = growth_rules.revive_delay_seconds(level),
    }
  end
  for id = 1, growth_rules.SKILL_COUNT do
    snapshot.growth[#snapshot.growth + 1] = {
      kind = "skill",
      id = id,
      info = growth_rules.skill_info(id),
    }
  end
  for tier = 1, 7 do
    local hullSkills = {}
    for index = 1, tier - 1 do
      hullSkills[#hullSkills + 1] = 26 + index
    end
    for level = 1, growth_rules.MAX_LEVEL do
      snapshot.growth[#snapshot.growth + 1] = {
        kind = "hullTier",
        tier = tier,
        level = level,
        value = growth_rules.hull_tier(hullSkills, level),
      }
    end
  end

  for id = 1, 28 do
    snapshot.equipment[#snapshot.equipment + 1] = {
      id = id,
      info = equipment_rules.item_info(id),
      isGear = equipment_rules.is_gear(id),
    }
  end

  for tier = 1, 7 do
    for streak = 0, 20 do
      snapshot.ship_stats[#snapshot.ship_stats + 1] = {
        kind = "hull",
        tier = tier,
        streak = streak,
        value = ship_stats.hull(tier, streak),
      }
    end
    snapshot.ship_stats[#snapshot.ship_stats + 1] = {
      kind = "counts",
      tier = tier,
      columns = ship_stats.gun_columns(tier),
      cannonCount = ship_stats.cannon_count(tier),
      torpedoCount = ship_stats.torpedo_count(tier),
    }
  end
  for skin = 1, 10 do
    snapshot.ship_stats[#snapshot.ship_stats + 1] = {
      kind = "skin",
      skin = skin,
      value = ship_stats.skin_modifiers(skin),
    }
  end
  local allSkills = {}
  for id = 1, growth_rules.SKILL_COUNT do
    allSkills[#allSkills + 1] = id
  end
  local allOwned = {}
  for id = 1, 24 do
    allOwned[#allOwned + 1] = id
  end
  for level = 1, growth_rules.MAX_LEVEL do
    snapshot.ship_stats[#snapshot.ship_stats + 1] = {
      kind = "resolveBare",
      level = level,
      value = ship_stats.resolve({ level = level, skinKey = 1 }),
    }
    snapshot.ship_stats[#snapshot.ship_stats + 1] = {
      kind = "resolveFull",
      level = level,
      value = ship_stats.resolve({
        level = level,
        skills = allSkills,
        equipment = { owned = allOwned, ammoId = 1 },
        skinKey = 10,
        streak = 10,
      }),
    }
  end
  -- 全 32 级已由 resolveBare/resolveFull 覆盖；弹药×皮肤组合在代表等级交叉采样，避免 32×5×10 冗余展开。
  for _, level in ipairs(AMMO_SKIN_SAMPLE_LEVELS) do
    for ammoId = 1, 5 do
      for skin = 1, 10 do
        snapshot.ship_stats[#snapshot.ship_stats + 1] = {
          kind = "resolveAmmoSkin",
          level = level,
          ammoId = ammoId,
          skin = skin,
          value = ship_stats.resolve({
            level = level,
            skills = allSkills,
            equipment = { owned = allOwned, ammoId = ammoId },
            skinKey = skin,
            streak = 10,
          }),
        }
      end
    end
  end

  for ammoId = 1, 5 do
    local directDamage = {}
    for cannonId = 14, 19 do
      for skin = 1, 10 do
        directDamage[#directDamage + 1] = {
          cannonId = cannonId,
          skin = skin,
          value = weapons.direct_damage(cannonId, ammoId, skin),
        }
      end
    end
    local cannonSamples = {}
    for cannonId = 14, 19 do
      for _, tier in ipairs({ 1, 7 }) do
        for _, skin in ipairs({ 1, 10 }) do
          cannonSamples[#cannonSamples + 1] = {
            cannonId = cannonId,
            tier = tier,
            skin = skin,
            value = weapons.snapshot({
              cannonId = cannonId,
              ammoId = ammoId,
              torpedoId = 24,
              cannonCount = ship_stats.cannon_count(tier),
              torpedoCount = ship_stats.torpedo_count(tier),
              level = 32,
              learned = allSkills,
              hullTier = tier,
              skinKey = skin,
            }, "cannon", 0),
          }
        end
      end
    end
    snapshot.weapons[#snapshot.weapons + 1] = {
      kind = "ammo",
      ammoId = ammoId,
      known = weapons.is_cannon_ammo(ammoId),
      directDamage = directDamage,
      snapshots = cannonSamples,
    }
  end
  for _, weapon in ipairs({ "cannon", "torpedo" }) do
    for tier = 1, 7 do
      for skin = 1, 10 do
        for _, level in ipairs({ 1, 10, 32 }) do
          local shot = weapons.snapshot({
            cannonId = 19,
            ammoId = 5,
            torpedoId = 24,
            cannonCount = ship_stats.cannon_count(tier),
            torpedoCount = ship_stats.torpedo_count(tier),
            level = level,
            learned = allSkills,
            hullTier = tier,
            skinKey = skin,
          }, weapon, 0)
          snapshot.weapons[#snapshot.weapons + 1] = {
            kind = "snapshot",
            weapon = weapon,
            tier = tier,
            skin = skin,
            level = level,
            value = shot,
          }
        end
      end
    end
    local reloadSkills = weapon == "cannon" and { 19, 20, 21, 22 } or { 6, 7, 8, 9 }
    for rank = 0, 4 do
      local learned = {}
      for index = 1, rank do
        learned[#learned + 1] = reloadSkills[index]
      end
      for level = 1, growth_rules.MAX_LEVEL do
        snapshot.weapons[#snapshot.weapons + 1] = {
          kind = "cooldown",
          weapon = weapon,
          rank = rank,
          level = level,
          value = weapons.cooldown(weapon, level, learned),
        }
      end
    end
  end
  for rank = 0, 4 do
    local learned = {}
    for index = 1, rank do
      learned[#learned + 1] = ({ 2, 3, 4, 5 })[index]
    end
    snapshot.weapons[#snapshot.weapons + 1] = {
      kind = "torpedoSpeedRank",
      rank = rank,
      value = weapons.snapshot({
        torpedoId = 24,
        torpedoCount = 1,
        level = 32,
        learned = learned,
        hullTier = 5,
        skinKey = 1,
      }, "torpedo", 0),
    }
  end
  for torpedoId = 20, 24 do
    for _, tier in ipairs({ 1, 7 }) do
      for _, skin in ipairs({ 1, 10 }) do
        for _, level in ipairs({ 1, 32 }) do
          snapshot.weapons[#snapshot.weapons + 1] = {
            kind = "torpedoCoverage",
            torpedoId = torpedoId,
            tier = tier,
            skin = skin,
            level = level,
            value = weapons.snapshot({
              cannonId = 19,
              ammoId = 5,
              torpedoId = torpedoId,
              cannonCount = ship_stats.cannon_count(tier),
              torpedoCount = ship_stats.torpedo_count(tier),
              level = level,
              learned = allSkills,
              hullTier = tier,
              skinKey = skin,
            }, "torpedo", 0),
          }
        end
      end
    end
  end
  for skin = 1, 10 do
    snapshot.weapons[#snapshot.weapons + 1] = {
      kind = "ignite",
      skin = skin,
      value = weapons.ignite_tick_damage(skin),
    }
  end

  for key, value in pairs(bounty_rules) do
    if type(value) ~= "function" then
      snapshot.bounty_rules.public[key] = copy_value(value)
    end
  end
  for streak = 0, 20 do
    snapshot.bounty_rules.streaks[#snapshot.bounty_rules.streaks + 1] = {
      kind = "streak",
      streak = streak,
      multiplier = bounty_rules.bounty_multiplier(streak),
      presentation = bounty_rules.streak_presentation(streak),
    }
  end
  for level = 1, growth_rules.MAX_LEVEL do
    for streak = 0, 20 do
      snapshot.bounty_rules.streaks[#snapshot.bounty_rules.streaks + 1] = {
        kind = "currentBounty",
        level = level,
        streak = streak,
        value = bounty_rules.current_bounty(level, streak),
      }
    end
  end

  snapshot.commerce_catalog.orderedBusinessIds = copy_value(commerce_catalog.ORDERED_BUSINESS_IDS)
  snapshot.commerce_catalog.environmentBindings = copy_value(commerce_catalog.ENVIRONMENT_BINDINGS)
  snapshot.commerce_catalog.public = snapshot_public_module(commerce_catalog)
  for _, businessId in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
    snapshot.commerce_catalog.items[#snapshot.commerce_catalog.items + 1] = {
      businessId = businessId,
      item = commerce_catalog.get_default_item(businessId),
    }
  end
  snapshot.commerce_catalog.studioCatalog = commerce_catalog.build_environment_catalog("studio_test")
  snapshot.commerce_catalog.productionCatalog = commerce_catalog.build_environment_catalog("production")
  snapshot.commerce_catalog.serverCatalog = commerce_catalog.build_environment_catalog("server_test")
  snapshot.commerce_catalog.environmentCatalogs = {}
  local environments = {}
  for environment in pairs(commerce_catalog.ENVIRONMENT_BINDINGS) do
    environments[#environments + 1] = tostring(environment)
  end
  table_sort(environments)
  for _, environment in ipairs(environments) do
    snapshot.commerce_catalog.environmentCatalogs[environment] =
      commerce_catalog.build_environment_catalog(environment)
  end

  -- 1 级全扫 1..100 捕获任意概率权重改动，2..MAX_LEVEL 沿全部奖励档位边界采样覆盖等级成长。
  for _, pool in ipairs({ "chest", "bottle" }) do
    for roll = 1, 100 do
      snapshot.rewards[#snapshot.rewards + 1] = {
        pool = pool,
        level = 1,
        roll = roll,
        value = rewards.resolve(pool, roll, 1),
      }
    end
    for level = 2, growth_rules.MAX_LEVEL do
      for _, roll in ipairs(REWARD_BUCKET_SAMPLE_ROLLS) do
        snapshot.rewards[#snapshot.rewards + 1] = {
          pool = pool,
          level = level,
          roll = roll,
          value = rewards.resolve(pool, roll, level),
        }
      end
    end
  end

  local function fixed_rng(index, maximum)
    local span = maximum - index + 1
    if span <= 1 then
      return index
    end
    return index + ((index * 13 + 5) % span)
  end
  local representativeSkills = { 1, 10, 23, 19, 20, 27, 28 }
  for _, level in ipairs({ 2, 5, 10, 20, 32 }) do
    local skills = {}
    for index = 1, math.min(#representativeSkills, level - 1) do
      skills[index] = representativeSkills[index]
    end
    local value = { level = level, xpQuarters = 37 * level, skills = skills, choices = {} }
    local penalty = growth_rules.apply_death_penalty(value, fixed_rng)
    local replayState, replayDelta = growth_rules.replay_penalty_xp(value, 25 * level, nil)
    local granted = growth_rules.grant_xp(value, 73 * level, fixed_rng)
    local fraction = growth_rules.grant_xp_fraction(value, 1, 2, fixed_rng)
    snapshot.growth_behavior[#snapshot.growth_behavior + 1] = {
      level = level,
      input = copy_value(value),
      penalty = penalty,
      replay = {
        state = replayState,
        delta = replayDelta,
      },
      grantXp = granted,
      grantXpFraction = fraction,
    }
  end
  for _, level in ipairs({ 2, 5, 10, 20 }) do
    local value = { level = level, xpQuarters = 0, skills = {}, choices = {} }
    local replayState, replayDelta = growth_rules.replay_penalty_xp(
      value, MULTI_LEVEL_PROBE_QUARTERS, nil
    )
    snapshot.growth_behavior[#snapshot.growth_behavior + 1] = {
      kind = "multiLevel",
      level = level,
      input = copy_value(value),
      grantXp = growth_rules.grant_xp(value, MULTI_LEVEL_PROBE_QUARTERS, fixed_rng),
      grantXpFraction = growth_rules.grant_xp_fraction(
        value, MULTI_LEVEL_FRACTION_NUMERATOR, 1, fixed_rng
      ),
      replay = {
        state = replayState,
        delta = replayDelta,
      },
    }
  end
  for _, level in ipairs(QUARTER_EDGE_LEVELS) do
    for _, quarters in ipairs(QUARTER_EDGE_PROBES) do
      local value = { level = level, xpQuarters = 0, skills = {}, choices = {} }
      local replayState, replayDelta = growth_rules.replay_penalty_xp(value, quarters, nil)
      snapshot.growth_behavior[#snapshot.growth_behavior + 1] = {
        kind = "quarterEdge",
        level = level,
        quarters = quarters,
        input = copy_value(value),
        grantXp = growth_rules.grant_xp(value, quarters, fixed_rng),
        replay = {
          state = replayState,
          delta = replayDelta,
        },
      }
    end
  end
  for _, probe in ipairs(QUARTER_EDGE_FRACTION_PROBES) do
    local value = { level = 2, xpQuarters = 0, skills = {}, choices = {} }
    snapshot.growth_behavior[#snapshot.growth_behavior + 1] = {
      kind = "quarterEdgeFraction",
      level = 2,
      numerator = probe.numerator,
      denominator = probe.denominator,
      quarters = probe.quarters,
      input = copy_value(value),
      grantXpFraction = growth_rules.grant_xp_fraction(
        value, probe.numerator, probe.denominator, fixed_rng
      ),
    }
  end
  for _, skills in ipairs({ {}, { 1 }, { 1, 10, 23 }, { 1, 10, 23, 19, 20, 27 } }) do
    snapshot.growth_behavior[#snapshot.growth_behavior + 1] = {
      kind = "deal",
      skills = copy_value(skills),
      choices = growth_rules.deal({ skills = copy_value(skills), choices = {} }, fixed_rng),
    }
  end

  local probeSalvoCannon = {
    kind = "salvo", id = "probe-cannon", voyageId = "probe-voyage", firedAt = 100,
    weapon = "cannon", ammo = "standard", side = "left", hullTier = 4, scale = 1,
    shipPosition = { x = 0, y = 0, z = 0 }, shipHeadingDeg = 30,
    origin = { x = 1, y = 2, z = 3 }, target = { x = 40, y = 2, z = -20 },
    duration = 2, inFlight = { 1, 2, 3 }, radius = 2,
  }
  local probeSalvoTorpedo = copy_value(probeSalvoCannon)
  probeSalvoTorpedo.id, probeSalvoTorpedo.weapon = "probe-torpedo", "torpedo"
  probeSalvoTorpedo.inFlight = { 1, 2 }
  for _, fraction in ipairs({ 0, 0.25, 0.5, 0.75, 1 }) do
    snapshot.ballistics_behavior[#snapshot.ballistics_behavior + 1] = {
      kind = "arc", fraction = fraction, value = ballistics.cannon_arc(fraction),
    }
  end
  for _, salvo in ipairs({ probeSalvoCannon, probeSalvoTorpedo }) do
    for index = 1, #salvo.inFlight do
      local ox, oy, oz = ballistics.projectile_offset(salvo, index)
      snapshot.ballistics_behavior[#snapshot.ballistics_behavior + 1] = {
        kind = "offset", salvo = salvo.id, index = index, x = ox, y = oy, z = oz,
      }
      for _, now in ipairs({ 100, 101, 102 }) do
        snapshot.ballistics_behavior[#snapshot.ballistics_behavior + 1] = {
          kind = "sample", salvo = salvo.id, index = index, now = now,
          value = ballistics.sample(salvo, index, now),
        }
      end
    end
  end

  local scene = scene_config.get_scene()
  snapshot.scene[#snapshot.scene + 1] = scene
  local formalScene = sea_map.get_scene()
  snapshot.sea_map = {
    scene = formalScene,
    routes = sea_map.get_routes(formalScene),
  }
  local defaultRoute = route_config.get_default_route()
  local routeValid, routeReason = route_config.validate_route(defaultRoute)
  snapshot.route = {
    defaultRoute = defaultRoute,
    approach = route_config.get_approach(),
    valid = routeValid,
    reason = routeReason,
  }
  local harbor = type(formalScene) == "table" and formalScene.harbor or nil
  if type(harbor) == "table" and type(harbor.center) == "table" then
    local center = harbor.center
    local probes = {
      { x = center.x, y = 0, z = center.z },
      { x = center.x + 60, y = 0, z = center.z },
      { x = center.x, y = 0, z = center.z + 60 },
    }
    for index, point in ipairs(probes) do
      snapshot.harbor_geometry[#snapshot.harbor_geometry + 1] = {
        kind = "in_harbor", index = index, value = harbor_geometry.in_harbor(harbor, point),
      }
    end
    for index = 1, #probes - 1 do
      local lo, hi = harbor_geometry.harbor_interval(harbor, probes[index], probes[index + 1])
      snapshot.harbor_geometry[#snapshot.harbor_geometry + 1] = {
        kind = "interval", index = index, lo = lo, hi = hi,
      }
    end
  end

  local rankStats = history_rank_schema.new_history_stats({
    revision = 7, totalKills = 5, totalDeaths = 2, maxBounty = 40, totalBounty = 100,
  })
  local rankSteps = {
    observe = history_rank_schema.observe_bounty(rankStats, 75),
    killBounty = history_rank_schema.record_kill_bounty(rankStats, 25, "kill"),
    kill = history_rank_schema.record_kill(rankStats, 1),
    death = history_rank_schema.record_death(rankStats, 1),
  }
  snapshot.history_rank_behavior = {
    steps = rankSteps,
    stats = history_rank_schema.clone_history_stats(rankStats),
    boards = history_rank_schema.extract_board_values(rankStats),
    archiveValues = {
      [history_rank_schema.BOARD_IDS.MAX_BOUNTY] = history_rank_schema.encode_board_value(
        history_rank_schema.BOARD_IDS.MAX_BOUNTY,
        75
      ),
      [history_rank_schema.BOARD_IDS.NET_KILLS] = history_rank_schema.encode_board_value(
        history_rank_schema.BOARD_IDS.NET_KILLS,
        2
      ),
      [history_rank_schema.BOARD_IDS.TOTAL_BOUNTY] = history_rank_schema.encode_board_value(
        history_rank_schema.BOARD_IDS.TOTAL_BOUNTY,
        125
      ),
    },
    rankRows = history_rank_schema.normalize_embed_rank_rows(
      history_rank_schema.BOARD_IDS.NET_KILLS,
      {
        {
          rank_key = "probe-account",
          ranking = 1,
          score = history_rank_schema.encode_board_value(history_rank_schema.BOARD_IDS.NET_KILLS, 2),
        },
      },
      100
    ),
  }

  local statuses = {}
  for _, status in pairs(repair_ledger.STATUS or {}) do
    statuses[#statuses + 1] = status
  end
  table_sort(statuses)
  for _, from in ipairs(statuses) do
    for _, to in ipairs(statuses) do
      snapshot.repair_ledger_behavior[#snapshot.repair_ledger_behavior + 1] = {
        from = from, to = to, allowed = repair_ledger.can_transition(from, to) == true,
      }
    end
  end
  snapshot.repair_ledger_behavior.compensationId = repair_ledger.make_compensation_op_id("probe-1")

  return snapshot
end

-- design 指纹覆盖运行时规则与商品发放目录/绑定内容；catalog 版本仍独立取 official_catalog.CATALOG_VERSION，
-- 两者口径不同，不混用官方目录版本号冒称商品发放规则指纹。
function release_manifest.compute_design_version(snapshot)
  local data = snapshot ~= nil and snapshot or release_manifest.collect_design_snapshot()
  return "content:" .. string_format("%08x", hash_canonical(data, FNV_OFFSET_BASIS))
end

-- 惰性缓存默认版本，避免测试隔离 require 阶段为不读取清单的用例支付全量快照计算。
local cachedPresetVersion = nil
local cachedDesignVersion = nil

function release_manifest.get_versions()
  if cachedPresetVersion == nil then
    cachedPresetVersion = release_manifest.compute_preset_version()
  end
  if cachedDesignVersion == nil then
    cachedDesignVersion = release_manifest.compute_design_version()
  end
  return {
    map = release_manifest.MAP_ID,
    preset = cachedPresetVersion,
    build = constants.BUILD_TAG,
    protocol = constants.PROTOCOL_VERSION,
    design = cachedDesignVersion,
    profileSchema = schema_compat.CURRENT_SCHEMA_VERSION,
    catalog = official_catalog.CATALOG_VERSION,
  }
end

function release_manifest.fingerprint(versions)
  local values = versions ~= nil and versions or release_manifest.get_versions()
  assert(type(values) == "table", "versions must be a table")
  local parts = { "schema=" .. tostring(release_manifest.SCHEMA_VERSION) }
  for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
    parts[#parts + 1] = kind .. "=" .. scalar_text(values[kind])
  end
  return string_format("%08x", fnv1a(table.concat(parts, ";")))
end

function release_manifest.build_handshake(side, versions)
  assert(type(side) == "string" and VALID_SIDES[side] == true, "side must be client or server")
  local values = versions ~= nil and copy_value(versions) or release_manifest.get_versions()
  return {
    schemaVersion = release_manifest.SCHEMA_VERSION,
    side = side,
    versions = values,
    fingerprint = release_manifest.fingerprint(values),
  }
end

local function extract_handshake(source, missingReason)
  if type(source) ~= "table" then
    return nil, missingReason, {
      { kind = "releaseHandshake", localValue = "handshake", peerValue = source },
    }
  end
  local handshake = source
  if source.releaseHandshake ~= nil then
    if type(source.releaseHandshake) ~= "table" then
      return nil, release_manifest.REASONS.INVALID_HANDSHAKE, {
        { kind = "releaseHandshake", localValue = "table", peerValue = type(source.releaseHandshake) },
      }
    end
    handshake = source.releaseHandshake
  elseif source.versions == nil and source.schemaVersion == nil and source.fingerprint == nil then
    return nil, missingReason, {
      { kind = "releaseHandshake", localValue = "handshake", peerValue = nil },
    }
  end
  return handshake, nil, nil
end

local function validate_handshake_shape(handshake, localSide, requireComplete)
  local mismatches = {}
  if handshake.schemaVersion ~= release_manifest.SCHEMA_VERSION then
    mismatches[#mismatches + 1] = {
      kind = "schemaVersion",
      localValue = release_manifest.SCHEMA_VERSION,
      peerValue = handshake.schemaVersion,
    }
  end
  if type(handshake.side) ~= "string" or VALID_SIDES[handshake.side] ~= true then
    mismatches[#mismatches + 1] = {
      kind = "side",
      localValue = localSide or "client|server",
      peerValue = handshake.side,
    }
  elseif localSide ~= nil and handshake.side == localSide then
    mismatches[#mismatches + 1] = {
      kind = "side",
      localValue = localSide,
      peerValue = handshake.side,
      detail = "same_side",
    }
  end
  if type(handshake.versions) ~= "table" then
    mismatches[#mismatches + 1] = {
      kind = "versions",
      localValue = "table",
      peerValue = type(handshake.versions),
    }
    return mismatches, false
  end
  for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
    local value = handshake.versions[kind]
    if value == nil then
      mismatches[#mismatches + 1] = {
        kind = kind,
        localValue = requireComplete and VERSION_KIND_TYPES[kind] or nil,
        peerValue = nil,
        detail = "missing",
      }
    elseif not is_valid_version_value(kind, value) then
      mismatches[#mismatches + 1] = {
        kind = kind,
        localValue = VERSION_KIND_TYPES[kind],
        peerValue = type(value),
        detail = "invalid_type",
      }
    end
  end
  if type(handshake.fingerprint) ~= "string" or #handshake.fingerprint == 0 then
    mismatches[#mismatches + 1] = {
      kind = "fingerprint",
      localValue = "non-empty string",
      peerValue = handshake.fingerprint,
    }
  end
  return mismatches, true
end

function release_manifest.verify(localHandshake, peer)
  local localRaw, localMissingReason, localMissingMismatches = extract_handshake(
    localHandshake, release_manifest.REASONS.INVALID_HANDSHAKE
  )
  if not localRaw then
    return {
      ok = false,
      reason = release_manifest.REASONS.INVALID_HANDSHAKE,
      mismatches = localMissingMismatches or {},
      detail = localMissingReason,
    }
  end
  local localShapeMismatches, localHasVersions = validate_handshake_shape(localRaw, nil, true)
  if localHasVersions then
    local expectedLocalFingerprint = release_manifest.fingerprint(localRaw.versions)
    if type(localRaw.fingerprint) == "string" and #localRaw.fingerprint > 0
      and localRaw.fingerprint ~= expectedLocalFingerprint then
      localShapeMismatches[#localShapeMismatches + 1] = {
        kind = "fingerprint",
        localValue = expectedLocalFingerprint,
        peerValue = localRaw.fingerprint,
      }
    end
  end
  if #localShapeMismatches > 0 then
    return {
      ok = false,
      reason = release_manifest.REASONS.INVALID_HANDSHAKE,
      mismatches = localShapeMismatches,
    }
  end

  local peerRaw, peerReason, peerMissingMismatches = extract_handshake(
    peer, release_manifest.REASONS.MISSING_RELEASE_HANDSHAKE
  )
  if not peerRaw then
    return {
      ok = false,
      reason = peerReason,
      fingerprint = localRaw.fingerprint,
      peerFingerprint = nil,
      mismatches = peerMissingMismatches or {},
    }
  end

  local shapeMismatches, peerHasVersions = validate_handshake_shape(peerRaw, localRaw.side, false)
  local formatInvalid = false
  for _, mismatch in ipairs(shapeMismatches) do
    if mismatch.detail ~= "missing" then
      formatInvalid = true
      break
    end
  end
  if formatInvalid then
    return {
      ok = false,
      reason = release_manifest.REASONS.INVALID_HANDSHAKE,
      fingerprint = localRaw.fingerprint,
      peerFingerprint = peerRaw.fingerprint,
      mismatches = shapeMismatches,
    }
  end

  local mismatches = {}
  for _, mismatch in ipairs(shapeMismatches) do
    mismatches[#mismatches + 1] = mismatch
  end
  for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
    local localValue = localRaw.versions[kind]
    local peerValue = peerRaw.versions[kind]
    if peerValue ~= nil and is_valid_version_value(kind, peerValue)
      and (type(localValue) ~= type(peerValue) or localValue ~= peerValue) then
      mismatches[#mismatches + 1] = {
        kind = kind,
        localValue = localValue,
        peerValue = peerValue,
      }
    end
  end

  if peerHasVersions and #mismatches == 0 then
    local expectedPeerFingerprint = release_manifest.fingerprint(peerRaw.versions)
    if peerRaw.fingerprint ~= expectedPeerFingerprint then
      mismatches[#mismatches + 1] = {
        kind = "fingerprint",
        localValue = expectedPeerFingerprint,
        peerValue = peerRaw.fingerprint,
      }
    end
  end

  local ok = #mismatches == 0
  return {
    ok = ok,
    reason = (not ok) and release_manifest.REASONS.RELEASE_MISMATCH or nil,
    fingerprint = localRaw.fingerprint,
    peerFingerprint = peerRaw.fingerprint,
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

local function opposite_side(side)
  if side == constants.SIDES.CLIENT then
    return constants.SIDES.SERVER
  end
  if side == constants.SIDES.SERVER then
    return constants.SIDES.CLIENT
  end
  return nil
end

function release_manifest.verify_banner_fields(banner)
  if type(banner) ~= "table" then
    return {
      ok = false,
      reason = release_manifest.REASONS.INVALID_HANDSHAKE,
      mismatches = { { kind = "banner", localValue = "table", peerValue = type(banner) } },
    }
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
  if type(banner.side) ~= "string" or VALID_SIDES[banner.side] ~= true then
    mismatches[#mismatches + 1] = {
      kind = "side", localValue = "client|server", peerValue = banner.side,
    }
  end
  if type(banner.releaseManifest) ~= "table" then
    mismatches[#mismatches + 1] = {
      kind = "releaseManifest", localValue = "table", peerValue = type(banner.releaseManifest),
    }
  else
    for _, kind in ipairs(release_manifest.ORDERED_KINDS) do
      local actual = banner.releaseManifest[kind]
      local expected = versions[kind]
      if type(actual) ~= type(expected) or actual ~= expected then
        mismatches[#mismatches + 1] = {
          kind = "releaseManifest",
          field = kind,
          localValue = expected,
          peerValue = actual,
        }
      end
    end
  end

  local verdictOk = false
  if type(banner.releaseHandshake) ~= "table" then
    mismatches[#mismatches + 1] = {
      kind = "releaseHandshake", localValue = "table", peerValue = type(banner.releaseHandshake),
    }
  else
    local localSide = opposite_side(banner.side)
    if localSide == nil then
      mismatches[#mismatches + 1] = {
        kind = "releaseHandshake", localValue = "valid banner side", peerValue = banner.side,
      }
    else
      local localHandshake = release_manifest.build_handshake(localSide)
      local verdict = release_manifest.verify(localHandshake, banner.releaseHandshake)
      verdictOk = verdict.ok == true
      for _, mismatch in ipairs(verdict.mismatches or {}) do
        mismatches[#mismatches + 1] = mismatch
      end
      if not verdictOk and #(verdict.mismatches or {}) == 0 then
        mismatches[#mismatches + 1] = {
          kind = "releaseHandshake",
          localValue = "ok",
          peerValue = verdict.reason,
        }
      end
    end
  end

  local expectedFingerprint = release_manifest.fingerprint(versions)
  if banner.releaseFingerprint ~= expectedFingerprint then
    mismatches[#mismatches + 1] = {
      kind = "releaseFingerprint",
      localValue = expectedFingerprint,
      peerValue = banner.releaseFingerprint,
    }
  end
  if type(banner.releaseHandshake) == "table" and banner.releaseHandshake.fingerprint ~= expectedFingerprint then
    local alreadyRecorded = false
    for _, mismatch in ipairs(mismatches) do
      if mismatch.kind == "fingerprint" or mismatch.kind == "releaseFingerprint" then
        alreadyRecorded = true
        break
      end
    end
    if not alreadyRecorded then
      mismatches[#mismatches + 1] = {
        kind = "releaseFingerprint",
        localValue = expectedFingerprint,
        peerValue = banner.releaseHandshake.fingerprint,
      }
    end
  end

  local ok = #mismatches == 0 and verdictOk
  return {
    ok = ok,
    reason = (not ok) and release_manifest.REASONS.INVALID_HANDSHAKE or nil,
    mismatches = mismatches,
  }
end

return release_manifest
