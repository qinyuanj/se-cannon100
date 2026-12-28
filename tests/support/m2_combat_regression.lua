-- 满阶百舰首轮确定性回归场景。只经战斗规则公共入口驱动，供当前实现与冻结基线产出同一份逐发摘录。
local area = require("server.rules.area_sync")
local battle = require("server.rules.battle")
local scene = require("common.domain.scene_config").get_scene()

local M = {}

local FULL_GROWTH = {
  level = 32,
  experience = 0,
  balance = 0,
  skills = { 23, 24, 25, 26, 27, 28, 29, 30, 31, 32 },
  choices = {},
}

local function copy(value)
  if type(value) ~= "table" then return value end
  local result = {}
  for key, item in pairs(value) do result[key] = copy(item) end
  return result
end

local function session(accountKey, x, z, headingDeg, hp)
  return {
    accountKey = accountKey,
    entryId = "entry-" .. accountKey,
    voyageId = "voyage-" .. accountKey,
    runId = "regression",
    combat = {
      cooldowns = {},
      hp = hp,
      maxHp = hp,
      ownedAmmo = { 1, 2, 3, 4, 5 },
      ammoId = 1,
      growth = copy(FULL_GROWTH),
      skin = "skin_01",
      hullTier = 7,
    },
    shipPosition = { x = x, y = 0, z = z },
    shipHeadingDeg = headingDeg,
  }
end

local function fnv1a(text)
  local hash = 0xcbf29ce484222325
  for index = 1, #text do
    hash = (hash ~ text:byte(index)) * 0x100000001b3
  end
  return string.format("%016x", hash)
end

-- 用 IEEE 754 原始字节固定浮点位形，不依赖各平台 printf 十六进制浮点格式。
local function bits(value)
  local packed = string.pack("<d", value)
  local bytes = {}
  for index = 1, #packed do
    bytes[index] = string.format("%02x", packed:byte(index))
  end
  return table.concat(bytes)
end

local function target_id(event)
  if event.target then
    return event.target.voyageId or event.target.id or "-"
  end
  return event.obstacle or "-"
end

function M.run()
  local sessions = {}
  for index = 0, 49 do
    local suffix = string.format("%02d", index)
    local z = -245 + index * 10
    sessions[#sessions + 1] = session("alpha-" .. suffix, -240, z, 90, 500)
    sessions[#sessions + 1] = session("bravo-" .. suffix, -218, z, 270, 500)
  end
  local state = battle.new({ scene = scene, sweep = function() return nil end })
  local field = area.new(1000)
  local initial = battle.advance(state, sessions, field, 0)
  assert(#initial.impacts == 0 and #initial.sunk == 0)

  local accepted, firedShots = 0, 0
  for index = 1, #sessions do
    local shooter = sessions[index]
    local target = sessions[index % 2 == 1 and index + 1 or index - 1]
    for _, weapon in ipairs({ "cannon", "torpedo" }) do
      local result = battle.fire(state, shooter, {
        weapon = weapon,
        aimMode = "drag",
        target = { x = target.shipPosition.x, y = 0, z = target.shipPosition.z },
      }, 0.1)
      assert(result.accepted, weapon .. ": " .. tostring(result.reason))
      assert(area.publish(field, result.salvo, result.shot))
      accepted = accepted + 1
      firedShots = firedShots + #result.salvo.inFlight
    end
  end

  local frame = battle.advance(state, sessions, field, 3)
  local ledger = {}
  local function record(line)
    ledger[#ledger + 1] = line
  end
  local kinds, hitEvents, victimHits = {}, 0, 0
  for _, event in ipairs(frame.impacts) do
    kinds[event.kind] = (kinds[event.kind] or 0) + 1
    if #event.victims > 0 then hitEvents = hitEvents + 1 end
    victimHits = victimHits + #event.victims
    record(string.format(
      "impact|%s|%d|%s|%s|%s|%s|%s|%s|%s",
      event.shot.salvo.id, event.index, bits(event.time), bits(event.ratio), event.kind, target_id(event),
      bits(event.position.x), bits(event.position.y), bits(event.position.z)
    ))
    for _, victim in ipairs(event.victims) do
      record(string.format(
        "victim|%s|%s|%s", victim.targetVoyageId, tostring(victim.hp), tostring(victim.deathId or "-")
      ))
    end
  end
  for _, death in ipairs(frame.sunk) do
    record(string.format(
      "sunk|%s|%s|%s|%s|%s|%s|%s|%s",
      death.victim.voyageId, tostring(death.attacker), tostring(death.attackerEntryId),
      tostring(death.attackerVoyageId), tostring(death.salvoId), tostring(death.shotIndex),
      tostring(death.cause), bits(death.time)
    ))
  end

  local recovered, recoverFailures = 0, 0
  for _, event in ipairs(frame.impacts) do
    local ok, hit = area.finish_shot(field, event.shot.salvo.id, event.index, event)
    if ok then
      recovered = recovered + 1
      local hp = hit and hit.hp or "-"
      local deathId = hit and (hit.deathId or "-") or "-"
      record(string.format("recover|%s|%d|%s|%s", event.shot.salvo.id, event.index, tostring(hp), deathId))
    else
      recoverFailures = recoverFailures + 1
    end
  end
  local remainingShots, remainingObjects = 0, 0
  for _ in pairs(field.shotsBySalvo) do remainingShots = remainingShots + 1 end
  for _ in pairs(field.objects) do remainingObjects = remainingObjects + 1 end
  local alive = 0
  for _, ship in ipairs(sessions) do
    if ship.combat.hp > 0 then alive = alive + 1 end
  end
  battle.advance(state, sessions, field, 3.1)
  local cachedLayouts = 0
  for _ in pairs(state.layouts or {}) do cachedLayouts = cachedLayouts + 1 end

  return {
    accepted = accepted,
    firedShots = firedShots,
    impacts = #frame.impacts,
    kinds = kinds,
    hitEvents = hitEvents,
    victimHits = victimHits,
    sunk = #frame.sunk,
    recovered = recovered,
    recoverFailures = recoverFailures,
    remainingShots = remainingShots,
    remainingObjects = remainingObjects,
    alive = alive,
    cachedLayouts = cachedLayouts,
    outcomeHash = fnv1a(table.concat(ledger, "\n")),
    ledgerLines = #ledger,
  }
end

return M
