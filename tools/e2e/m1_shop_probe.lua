-- 用法：exec --platform client --file tools/e2e/m1_shop_probe.lua
-- 查询点按像素坐标：local p = require("client.main").shopProbe return p.positions()
-- 结束并还原钩子：require("client.main").shopProbe.stop()
local run = game:GetService("RunService")
if not run or not run:IsStudio() or (not run:IsClient() and not run:IsServer()) then
  return "M1_SHOP unavailable"
end

local function num(value)
  if type(value) ~= "number" then
    return tostring(value)
  end
  if value % 1 == 0 then
    return string.format("%d", value)
  end
  return string.format("%.3f", value)
end

local function clean(value)
  if value == nil then
    return "none"
  end
  return tostring(value):gsub("%s+", "_")
end

local function join_list(list)
  if type(list) ~= "table" then
    return "none"
  end
  local parts = {}
  for index, value in ipairs(list) do
    parts[index] = tostring(value)
  end
  return table.concat(parts, ",")
end

if run:IsServer() then
  local main = require("server.main")
  local lines = {
    "M1_SHOP_SERVER",
    "run=" .. clean(main.banner and main.banner.runId or (main.runtime and main.runtime.banner and main.runtime.banner.runId)),
  }
  local registry = main.runtime and main.runtime.registry
  local sessions = registry and registry.sessionsByAccount or {}
  local accounts = {}
  for account in pairs(sessions) do
    accounts[#accounts + 1] = account
  end
  table.sort(accounts)
  local rows = {}
  for _, account in ipairs(accounts) do
    local session = sessions[account]
    local combat = session.combat
    if combat and session.actorKind == "player" then
      local growth = combat.growth or {}
      local cooldowns = combat.cooldowns or {}
      local row = string.format(
        "[%s entry=%s voyage=%s hp=%s dead=%s balance=%s ammo=%s owned=%s cannonCd=%s reviveAt=%s",
        account, clean(session.entryId), clean(session.voyageId), num(combat.hp),
        tostring(combat.death ~= nil or combat.hp == 0), num(growth.balance),
        num(combat.ammoId), join_list(combat.ownedAmmo), num(cooldowns.cannon),
        num(combat.death and combat.death.reviveAt)
      )
      if main.profileStore and main.profileStore.get_active_lease then
        local lease = main.profileStore:get_active_lease(account)
        local profile = lease and lease.profile
        if profile and profile.wallet and profile.equipment then
          local opCount = 0
          for _ in pairs(profile.processedOps or {}) do
            opCount = opCount + 1
          end
          local ent = profile.entitlements or {}
          local credited = (ent.creditedCounts and ent.creditedCounts.diamond_100) or 0
          row = row .. string.format(
            " dbBalance=%s equipAmmo=%s equipOwned=%s ops=%d autoAim=%s/%s diamond=%s credited=%s",
            num(profile.wallet.beriBalance), num(profile.equipment.ammoId),
            join_list(profile.equipment.owned), opCount,
            tostring(ent.autoAimOwned == true), tostring(ent.autoAimEnabled == true),
            num(profile.wallet.diamondBalance), num(credited)
          )
        end
      end
      rows[#rows + 1] = row .. "]"
    end
  end
  lines[#lines + 1] = "players=" .. #rows
  return table.concat(lines, " ") .. " " .. table.concat(rows, " ")
end

local main = require("client.main")
if main.shopProbe then
  return main.shopProbe.read()
end

local panel = main.shopPanel
local runtime = main.runtime
assert(panel and type(panel.open_ammo_shop) == "function", "shopPanel 缺少配件商店入口")

local probe = {
  startedAt = runtime.elapsedSeconds or 0,
  shopIntents = {},
  receipts = {},
  events = {},
  shopIntentCount = 0,
  receiptCount = 0,
  lastSnapSig = nil,
  originalSend = runtime.send_ship_action,
  originalReceipt = runtime.hooks and runtime.hooks.onWeaponReceipt or nil,
  originalTimeout = runtime.hooks and runtime.hooks.onWeaponTimeout or nil,
  stopped = false,
}

local function log(kind, text)
  probe.events[#probe.events + 1] = string.format("%.2f %s %s", runtime.elapsedSeconds or 0, kind, text)
  if #probe.events > 60 then
    table.remove(probe.events, 1)
  end
  print(string.format("M1_SHOP_EVT %.2f %s %s", runtime.elapsedSeconds or 0, kind, text))
end

runtime.send_ship_action = function(self, intent, ...)
  local msg, reason = probe.originalSend(self, intent, ...)
  if type(intent) == "table" and (intent.action == "purchase_ammo"
    or intent.action == "select_ammo" or intent.action == "shop") then
    if intent.action == "purchase_ammo" and msg then probe.lastPurchase = msg end
    probe.shopIntentCount = probe.shopIntentCount + 1
    local entry = {
      action = intent.action,
      ammoId = intent.ammoId,
      open = intent.open,
      operationId = type(msg) == "table" and msg.operationId or nil,
      blockedReason = msg == nil and reason or nil,
      at = runtime.elapsedSeconds or 0,
    }
    probe.shopIntents[#probe.shopIntents + 1] = entry
    if #probe.shopIntents > 40 then
      table.remove(probe.shopIntents, 1)
    end
    log("SEND", string.format("action=%s ammo=%s open=%s op=%s blocked=%s",
      tostring(intent.action), num(intent.ammoId), tostring(intent.open),
      clean(entry.operationId), clean(entry.blockedReason)))
  end
  return msg, reason
end

if runtime.hooks then
  runtime.hooks.onWeaponReceipt = function(instance, msg)
    if type(msg) == "table" and (msg.action == "purchase_ammo"
      or msg.action == "select_ammo" or msg.action == "shop") then
      probe.receiptCount = probe.receiptCount + 1
      local entry = {
        action = msg.action,
        accepted = msg.accepted,
        reason = msg.reason,
        operationId = msg.operationId,
        ammoId = msg.ammoId,
        snapshotVersion = msg.snapshotVersion,
        at = runtime.elapsedSeconds or 0,
      }
      probe.receipts[#probe.receipts + 1] = entry
      if #probe.receipts > 40 then
        table.remove(probe.receipts, 1)
      end
      log("RECEIPT", string.format("action=%s accepted=%s reason=%s op=%s ammo=%s ver=%s",
        tostring(msg.action), tostring(msg.accepted), clean(msg.reason),
        clean(msg.operationId), num(msg.ammoId), num(msg.snapshotVersion)))
    end
    if probe.originalReceipt then
      return probe.originalReceipt(instance, msg)
    end
  end
  runtime.hooks.onWeaponTimeout = function(instance, operationId)
    log("TIMEOUT", "op=" .. clean(operationId))
    if probe.originalTimeout then
      return probe.originalTimeout(instance, operationId)
    end
  end
end

local connections = {}
if run.Heartbeat then
  connections[#connections + 1] = run.Heartbeat:Connect(function()
    local snapshot = runtime.syncState and runtime.syncState.currentSnapshot
    local combat = snapshot and snapshot.combat
    if not combat then
      return
    end
    local growth = combat.growth or {}
    local sig = table.concat({
      tostring(growth.balance), tostring(combat.ammoId), join_list(combat.ownedAmmo),
      tostring(combat.death ~= nil), tostring(combat.cooldowns and combat.cooldowns.cannon),
    }, "|")
    if sig ~= probe.lastSnapSig then
      probe.lastSnapSig = sig
      log("SNAP", string.format("balance=%s ammo=%s owned=%s dead=%s cannonCd=%s",
        num(growth.balance), num(combat.ammoId), join_list(combat.ownedAmmo),
        tostring(combat.death ~= nil), num(combat.cooldowns and combat.cooldowns.cannon)))
    end
  end)
end

local function pos_field(positions, key, label)
  local entry = positions[key]
  if not entry then
    return label .. "_px=none,none"
  end
  return string.format("%s_px=%.0f,%.0f", label, entry.px, entry.py)
end

function probe.positions()
  local positions = panel:get_ammo_shop_positions()
  return table.concat({
    "M1_SHOP_POS",
    "open=" .. tostring(panel:is_ammo_shop_open()),
    pos_field(positions, "entry", "entry"),
    pos_field(positions, "buy_2", "buy2"),
    pos_field(positions, "switch_2", "switch2"),
    pos_field(positions, "buy_1", "buy1"),
    pos_field(positions, "switch_1", "switch1"),
    pos_field(positions, "buy_3", "buy3"),
    pos_field(positions, "switch_3", "switch3"),
    pos_field(positions, "close", "close"),
    pos_field(positions, "panel", "panel"),
  }, " ")
end

function probe.read()
  local view = panel:get_ammo_shop_state()
  local slotTexts = {}
  for index, item in ipairs(view.items or {}) do
    slotTexts[index] = tostring(item.ammoId) .. (item.selected and "*" or item.owned and "+" or "-")
  end
  local lastIntent = probe.shopIntents[#probe.shopIntents]
  local lastReceipt = probe.receipts[#probe.receipts]
  local confirmed = view.lastConfirmedPurchase
  local fields = {
    "M1_SHOP",
    "open=" .. tostring(view.open),
    "hasSnap=" .. tostring(view.hasSnapshot),
    "balance=" .. num(view.balance),
    "ammoId=" .. num(view.ammoId),
    "owned=" .. join_list(view.ownedAmmo),
    "dead=" .. tostring(view.dead),
    "reviveAt=" .. num(view.reviveAt),
    "cannonCd=" .. num(view.cooldownUntil),
    "slots=" .. table.concat(slotTexts, ","),
    "pendingBuy=" .. (view.pendingPurchase and (num(view.pendingPurchase.ammoId) .. "@" .. clean(view.pendingPurchase.operationId)) or "none"),
    "pendingSel=" .. (view.pendingSelect and (num(view.pendingSelect.ammoId) .. "@" .. clean(view.pendingSelect.operationId)) or "none"),
    "notice=" .. clean(view.notice and view.notice.text),
    "confirmed=" .. (confirmed and (num(confirmed.ammoId) .. "@" .. clean(confirmed.operationId)) or "none"),
    "intentCount=" .. probe.shopIntentCount,
    "receiptCount=" .. probe.receiptCount,
    "lastIntent=" .. (lastIntent and string.format("%s:%s:%s", tostring(lastIntent.action), num(lastIntent.ammoId), clean(lastIntent.operationId)) or "none"),
    "lastReceipt=" .. (lastReceipt and string.format("%s:%s:%s", tostring(lastReceipt.action), tostring(lastReceipt.accepted), clean(lastReceipt.operationId)) or "none"),
  }
  for _, item in ipairs(view.items or {}) do
    fields[#fields + 1] = string.format("item%s=%s", item.ammoId, clean(item.statusLabel))
  end
  fields[#fields + 1] = (probe.positions():gsub("^M1_SHOP_POS ", ""))
  return table.concat(fields, " ")
end

function probe.open()
  panel:open_ammo_shop()
  return probe.read()
end

function probe.close()
  panel:close_ammo_shop()
  return probe.read()
end

function probe.trace()
  return table.concat(probe.events, "\n")
end

function probe.stop()
  if probe.stopped then
    return "M1_SHOP stopped"
  end
  probe.stopped = true
  for _, conn in ipairs(connections) do
    pcall(function() conn:Disconnect() end)
  end
  if runtime.send_ship_action ~= probe.originalSend then
    runtime.send_ship_action = probe.originalSend
  end
  if runtime.hooks then
    if runtime.hooks.onWeaponReceipt then
      runtime.hooks.onWeaponReceipt = probe.originalReceipt
    end
    runtime.hooks.onWeaponTimeout = probe.originalTimeout
  end
  main.shopProbe = nil
  return probe.read()
end

main.shopProbe = probe
local initial = probe.read()
print("BEGIN " .. initial)
return initial
