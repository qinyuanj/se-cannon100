local equipment = require("common.domain.equipment")
local weapons = require("common.domain.weapons")
local combat_view = require("client.rules.combat_view")

local ammo_shop = {}

ammo_shop.ORDER = { table.unpack(combat_view.AMMO_ORDER) }
while equipment.item_info(#ammo_shop.ORDER + 1) do
  ammo_shop.ORDER[#ammo_shop.ORDER + 1] = #ammo_shop.ORDER + 1
end
ammo_shop.DEFAULT_AMMO_ID = combat_view.DEFAULT_AMMO_ID
ammo_shop.PENDING_TIMEOUT_SECONDS = 6

local categoryNames = {
  ammo = "弹药", sail = "船帆", armor = "装甲", cannon = "火炮", torpedo = "鱼雷", ram = "撞角",
}
ammo_shop.CATEGORIES = {}
ammo_shop.NAMES = {}
ammo_shop.PRICES = {}
for _, id in ipairs(ammo_shop.ORDER) do
  local info = equipment.item_info(id)
  local group = ammo_shop.CATEGORIES[#ammo_shop.CATEGORIES]
  if not group or group.key ~= info.category then
    group = { key = info.category, name = categoryNames[info.category], ids = {} }
    ammo_shop.CATEGORIES[#ammo_shop.CATEGORIES + 1] = group
  end
  group.ids[#group.ids + 1] = id
  ammo_shop.PRICES[id] = info.price
  ammo_shop.NAMES[id] = combat_view.accessory(id)
end

local REASON_TEXTS = {
  insufficient_beri = "余额不足",
  insufficient_balance = "余额不足",
  insufficient_coins = "余额不足",
  insufficient_gold = "余额不足",
  already_owned = "已持有",
  ammo_already_owned = "已持有",
  ammo_locked = "未持有弹种",
  ammo_not_owned = "未持有弹种",
  locked_ammo = "未持有弹种",
  invalid_ammo = "该弹种暂未开放",
  invalid_item = "配件不可用",
  hull_tier_required = "舰体阶数不足",
  skill_required = "需撞击技能",
  ammo_unavailable = "该弹种暂未开放",
  not_available = "暂未开放",
  sync_not_ready = "核对中，请稍候",
  purchase_pending = "购买核对中，请稍候",
  select_pending = "切弹核对中，请稍候",
  ship_action_unavailable = "操作通道未接入",
  send_failed = "请求发送失败，请重试",
  weapon_timeout = "操作超时，请重试",
  timeout = "操作超时，请重试",
  session_not_active = "战斗会话未激活",
  stale_entry = "入场已失效，请重进后再试",
  stale_connection = "连接已更新，请重试",
  weapon_unhandled = "服务端暂未开放该操作",
  ammo_already_equipped = "当前已装配该弹种",
}

local function finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function is_owned(state, itemId)
  return state.ownedSet[itemId] == true or equipment.is_owned(state.gear.owned, itemId)
end

local function purchase_price(state, itemId)
  local price = ammo_shop.PRICES[itemId] or math.huge
  if not equipment.is_gear(itemId) or not state.hasSnapshot then return price end
  local quote = equipment.quote(state.gear, itemId, state.growth, state.balance)
  return quote.cost or price, quote
end

local function copy_owned_set(ownedAmmo)
  local set = {}
  if type(ownedAmmo) == "table" then
    for _, id in ipairs(ownedAmmo) do
      if type(id) == "number" then
        set[id] = true
      end
    end
  end
  return set
end

local function copy_set(set)
  local copied = {}
  for id, value in pairs(set or {}) do
    copied[id] = value == true
  end
  return copied
end

local function sorted_keys(set)
  local list = {}
  for id, value in pairs(set) do
    if value == true then
      list[#list + 1] = id
    end
  end
  table.sort(list)
  return list
end

local function reason_label(reason)
  if REASON_TEXTS[reason] then
    return REASON_TEXTS[reason]
  end
  if type(reason) == "string" and #reason > 0 then
    return reason
  end
  return "操作失败"
end

local function is_dead_combat(combat, snapshot)
  local death = combat.death or snapshot.death
  return death ~= nil or combat.hp == 0
end

local function clear_transient(state)
  state.pendingPurchase = nil
  state.pendingSelect = nil
  state.awaitingOwned = {}
  state.attempts = {}
  state.latestAttemptSeq = { purchase = {}, select = {} }
  state.notice = nil
  state.lastConfirmedPurchase = nil
end

function ammo_shop.new(opts)
  return {
    customImages = opts and opts.customImages or nil,
    open = false,
    deathShopNotified = false,
    hasSnapshot = false,
    entryId = nil,
    snapshotVersion = 0,
    balance = nil,
    ownedSet = { [1] = true },
    gear = equipment.new(),
    growth = {},
    ammoId = ammo_shop.DEFAULT_AMMO_ID,
    dead = false,
    deathId = nil,
    reviveAt = nil,
    cooldownUntil = 0,
    pendingPurchase = nil,
    pendingSelect = nil,
    awaitingOwned = {},
    attempts = {},
    latestAttemptSeq = { purchase = {}, select = {} },
    seq = 0,
    notice = nil,
    lastConfirmedPurchase = nil,
    lastReceipt = nil,
  }
end

function ammo_shop.apply_snapshot(state, snapshot, now)
  if type(snapshot) ~= "table" or type(snapshot.combat) ~= "table" then
    return { action = "ignored", reason = "no_combat" }
  end
  local combat = snapshot.combat
  local reentered = false
  if type(snapshot.entryId) == "string" and snapshot.entryId ~= ""
    and state.entryId ~= nil and state.entryId ~= snapshot.entryId then
    reentered = true
    clear_transient(state)
  end
  if type(snapshot.entryId) == "string" and snapshot.entryId ~= "" then
    state.entryId = snapshot.entryId
  end

  state.hasSnapshot = true
  state.gear = combat.equipment or equipment.new()
  state.growth = combat.growth or {}
  state.skin = combat.skin
  state.snapshotVersion = finite_number(snapshot.snapshotVersion) and snapshot.snapshotVersion
    or state.snapshotVersion
  if type(combat.growth) == "table" and finite_number(combat.growth.balance) then
    state.balance = math.floor(combat.growth.balance)
    local notice = state.notice
    if notice and notice.reason == "insufficient_beri"
      and state.balance >= purchase_price(state, notice.ammoId) then
      state.notice = nil
    end
  end
  if type(combat.ownedAmmo) == "table" then
    state.ownedSet = copy_owned_set(combat.ownedAmmo)
  end
  state.ammoId = finite_number(combat.ammoId) and combat.ammoId or ammo_shop.DEFAULT_AMMO_ID
  state.dead = is_dead_combat(combat, snapshot)
  local death = combat.death or snapshot.death
  state.deathId = type(death) == "table" and death.id or nil
  state.reviveAt = type(death) == "table" and death.reviveAt or nil
  state.cooldownUntil = (type(combat.cooldowns) == "table" and finite_number(combat.cooldowns.cannon))
    and combat.cooldowns.cannon or 0

  if state.pendingPurchase and is_owned(state, state.pendingPurchase.ammoId) then
    state.pendingPurchase = nil
  end
  if state.pendingSelect and state.ammoId == state.pendingSelect.ammoId then
    state.pendingSelect = nil
  end
  for ammoId, startedAt in pairs(state.awaitingOwned) do
    if is_owned(state, ammoId) or (now and now - startedAt >= ammo_shop.PENDING_TIMEOUT_SECONDS) then
      state.awaitingOwned[ammoId] = nil
    end
  end
  return { action = "applied", reentered = reentered }
end

local function pending_for(state, kind)
  if kind == "purchase" then return state.pendingPurchase end
  return state.pendingSelect
end

local function clear_pending_for(state, kind, ammoId, operationId)
  local pending = pending_for(state, kind)
  if not pending then
    return false
  end
  local sameAmmo = ammoId == nil or pending.ammoId == ammoId
  local sameOp = operationId == nil or pending.operationId == nil or pending.operationId == operationId
  if not sameAmmo or not sameOp then
    return false
  end
  if kind == "purchase" then
    state.pendingPurchase = nil
  else
    state.pendingSelect = nil
  end
  return true
end

function ammo_shop.bind_operation(state, kind, ammoId, operationId)
  if operationId == nil then
    return
  end
  local pending = pending_for(state, kind)
  local seq = pending and pending.ammoId == ammoId and pending.seq or (state.seq + 1)
  if seq > state.seq then
    state.seq = seq
  end
  if pending and pending.ammoId == ammoId then
    pending.operationId = operationId
  end
  state.attempts[operationId] = {
    kind = kind,
    ammoId = ammoId,
    seq = seq,
    state = "pending",
  }
  if not state.latestAttemptSeq[kind] then
    state.latestAttemptSeq[kind] = {}
  end
  state.latestAttemptSeq[kind][ammoId] = math.max(state.latestAttemptSeq[kind][ammoId] or 0, seq)
end

function ammo_shop.fail_pending_send(state, kind, ammoId, reason, now)
  clear_pending_for(state, kind, ammoId, nil)
  state.notice = {
    text = reason_label(reason),
    reason = reason,
    ammoId = ammoId,
    action = kind == "purchase" and "purchase_ammo" or "select_ammo",
    at = now,
  }
end

function ammo_shop.request_purchase(state, ammoId, now)
  if not equipment.item_info(ammoId) then
    local reason = "invalid_ammo"
    state.notice = { text = reason_label(reason), reason = reason, ammoId = ammoId, action = "purchase_ammo", at = now }
    return { action = "blocked", reason = reason, ammoId = ammoId }
  end
  if not state.hasSnapshot then
    local reason = "sync_not_ready"
    state.notice = { text = reason_label(reason), reason = reason, ammoId = ammoId, action = "purchase_ammo", at = now }
    return { action = "blocked", reason = reason, ammoId = ammoId }
  end
  if is_owned(state, ammoId) then
    local reason = "already_owned"
    state.notice = { text = reason_label(reason), reason = reason, ammoId = ammoId, action = "purchase_ammo", at = now }
    return { action = "blocked", reason = reason, ammoId = ammoId }
  end
  if state.pendingPurchase or state.awaitingOwned[ammoId] then
    local reason = "purchase_pending"
    return { action = "blocked", reason = reason, ammoId = ammoId }
  end
  local _, quote = purchase_price(state, ammoId)
  if quote and not quote.ok and quote.reason ~= "insufficient_balance" then
    return { action = "blocked", reason = quote.reason, ammoId = ammoId }
  end

  state.seq = state.seq + 1
  state.pendingPurchase = { ammoId = ammoId, startedAt = now or 0, seq = state.seq }
  state.notice = nil
  return {
    action = "send_ship_action",
    kind = "purchase",
    ammoId = ammoId,
    intent = equipment.is_gear(ammoId) and { action = "purchase_equipment", itemId = ammoId }
      or { action = "purchase_ammo", ammoId = ammoId },
  }
end

function ammo_shop.request_select(state, ammoId, now)
  if not weapons.is_cannon_ammo(ammoId) then
    local reason = "invalid_ammo"
    state.notice = { text = reason_label(reason), reason = reason, ammoId = ammoId, action = "select_ammo", at = now }
    return { action = "blocked", reason = reason, ammoId = ammoId }
  end
  if not state.hasSnapshot then
    local reason = "sync_not_ready"
    state.notice = { text = reason_label(reason), reason = reason, ammoId = ammoId, action = "select_ammo", at = now }
    return { action = "blocked", reason = reason, ammoId = ammoId }
  end
  if not state.ownedSet[ammoId] then
    local reason = "ammo_locked"
    state.notice = { text = "未持有该弹种", reason = reason, ammoId = ammoId, action = "select_ammo", at = now }
    return { action = "blocked", reason = reason, ammoId = ammoId }
  end
  if state.ammoId == ammoId then
    return { action = "noop", reason = "already_selected", ammoId = ammoId }
  end
  if state.pendingSelect then
    return { action = "blocked", reason = "select_pending", ammoId = ammoId }
  end

  state.seq = state.seq + 1
  state.pendingSelect = { ammoId = ammoId, startedAt = now or 0, seq = state.seq }
  state.notice = nil
  return {
    action = "send_ship_action",
    kind = "select",
    ammoId = ammoId,
    intent = { action = "select_ammo", ammoId = ammoId },
  }
end

local function classify_receipt(state, msg, kind)
  local pending = pending_for(state, kind)
  local attempt = msg.operationId ~= nil and state.attempts[msg.operationId] or nil

  if attempt and attempt.state == "done" then
    return "duplicate", attempt
  end
  if attempt then
    local latest = state.latestAttemptSeq[kind] and state.latestAttemptSeq[kind][attempt.ammoId] or 0
    if latest > attempt.seq then
      return "late", attempt
    end
    if pending and pending.operationId ~= nil and msg.operationId ~= pending.operationId
      and pending.seq > attempt.seq then
      return "late", attempt
    end
    return "apply", attempt
  end

  if msg.operationId ~= nil and pending and pending.operationId ~= nil
    and pending.operationId ~= msg.operationId then
    if msg.accepted == true and kind == "purchase" then
      return "apply", nil
    end
    return "late", nil
  end
  return "apply", nil
end

function ammo_shop.apply_receipt(state, msg, now)
  if type(msg) ~= "table" then
    return { action = "unhandled" }
  end
  local action = msg.action
  if action == "shop" then
    return { action = "shop_receipt", accepted = msg.accepted == true, reason = msg.reason }
  end
  if action ~= "purchase_ammo" and action ~= "purchase_equipment" and action ~= "select_ammo" then
    return { action = "unhandled" }
  end

  if type(msg.entryId) == "string" and state.entryId ~= nil and msg.entryId ~= state.entryId then
    state.lastReceipt = {
      action = action, accepted = msg.accepted == true, reason = msg.reason,
      operationId = msg.operationId, ammoId = msg.ammoId, status = "ignored_entry", at = now,
    }
    return { action = "ignored_entry" }
  end

  local kind = action == "select_ammo" and "select" or "purchase"
  local attempt = msg.operationId ~= nil and state.attempts[msg.operationId] or nil
  local ammoId = finite_number(msg.ammoId) and msg.ammoId or (attempt and attempt.ammoId)
  if ammoId == nil and kind == "purchase" and state.pendingPurchase then
    ammoId = state.pendingPurchase.ammoId
  end
  if ammoId == nil and kind == "select" and state.pendingSelect then
    ammoId = state.pendingSelect.ammoId
  end

  local verdict = classify_receipt(state, msg, kind)
  state.lastReceipt = {
    action = action,
    accepted = msg.accepted == true,
    reason = msg.reason,
    operationId = msg.operationId,
    ammoId = ammoId,
    status = verdict == "apply" and "applied" or ("ignored_" .. verdict),
    at = now,
  }
  if verdict ~= "apply" then
    return { action = "ignored", reason = verdict }
  end

  if ammoId ~= nil and kind == "purchase" then
    local key = ammoId
    state.latestAttemptSeq.purchase[key] = math.max(state.latestAttemptSeq.purchase[key] or 0, attempt and attempt.seq or state.seq)
  end
  if attempt then
    attempt.state = "done"
  end
  clear_pending_for(state, kind, ammoId, msg.operationId)

  local ammoName = ammo_shop.NAMES[ammoId] or tostring(ammoId or "")
  if msg.accepted == true then
    if kind == "purchase" then
      state.lastConfirmedPurchase = {
        ammoId = ammoId,
        operationId = msg.operationId,
        snapshotVersion = msg.snapshotVersion,
        at = now,
      }
      if ammoId and not is_owned(state, ammoId) then
        state.awaitingOwned[ammoId] = now or 0
      end
      state.notice = {
        text = "购买成功：" .. ammoName,
        reason = nil,
        ammoId = ammoId,
        action = action,
        at = now,
      }
    else
      state.notice = {
        text = "已切换：" .. ammoName,
        reason = nil,
        ammoId = ammoId,
        action = action,
        at = now,
      }
    end
  else
    local label = reason_label(msg.reason)
    if action == "select_ammo" and msg.reason ~= "ammo_already_equipped" then
      label = "切弹失败：" .. label
    end
    state.notice = {
      text = label,
      reason = msg.reason,
      ammoId = ammoId,
      action = action,
      at = now,
    }
  end
  return { action = "applied", accepted = msg.accepted == true, ammoId = ammoId }
end

function ammo_shop.handle_timeout(state, operationId, now)
  local matched = false
  for _, kind in ipairs({ "purchase", "select" }) do
    local pending = pending_for(state, kind)
    if pending and operationId ~= nil and pending.operationId == operationId then
      clear_pending_for(state, kind, pending.ammoId, operationId)
      state.notice = {
        text = reason_label("weapon_timeout"),
        reason = "weapon_timeout",
        ammoId = pending.ammoId,
        action = kind == "purchase" and "purchase_ammo" or "select_ammo",
        at = now,
      }
      matched = true
    end
  end
  local attempt = operationId ~= nil and state.attempts[operationId] or nil
  if attempt then
    attempt.state = "done"
  end
  return matched
end

function ammo_shop.tick(state, now)
  if type(now) ~= "number" then
    return
  end
  for _, kind in ipairs({ "purchase", "select" }) do
    local pending = pending_for(state, kind)
    if pending and now - pending.startedAt >= ammo_shop.PENDING_TIMEOUT_SECONDS then
      clear_pending_for(state, kind, pending.ammoId, nil)
      state.notice = {
        text = reason_label("weapon_timeout"),
        reason = "weapon_timeout",
        ammoId = pending.ammoId,
        action = kind == "purchase" and "purchase_ammo" or "select_ammo",
        at = now,
      }
    end
  end
  for ammoId, startedAt in pairs(state.awaitingOwned) do
    if is_owned(state, ammoId) or now - startedAt >= ammo_shop.PENDING_TIMEOUT_SECONDS then
      state.awaitingOwned[ammoId] = nil
    end
  end
end

local function attributes(info, active, skin)
  if info.category == "ammo" then
    local shot = weapons.snapshot({ cannonId = active.cannonId, ammoId = info.id, skinKey = skin }, "cannon", 0)
    return string.format("直伤%d  半径%g", shot.damage, shot.radius)
  elseif info.category == "sail" then
    return string.format("航速+%d", info.sailSpeedIncrease)
  elseif info.category == "armor" then
    return string.format("生命+%d", info.hp)
  elseif info.category == "cannon" then
    local shot = weapons.snapshot({ cannonId = info.id }, "cannon", 0)
    return string.format("射程%d  弹速%d", shot.range, shot.speed)
  elseif info.category == "torpedo" then
    return string.format("基础伤害%d  速度%d", info.damage, info.speed)
  end
  return string.format("撞击%d%%  自损%d%%", info.damagePercent, info.selfDamagePercent)
end

local function requirement_label(info)
  if info.minHullTier then return string.format("需%d阶舰体", info.minHullTier) end
  return REASON_TEXTS.skill_required
end

local function item_detail(info, quote, disabled, active, skin)
  local detail = { attributes(info, active, skin) }
  if disabled then
    detail[#detail + 1] = requirement_label(info)
  end
  if quote and quote.added and #quote.added > 1 then
    local missing = {}
    for index = 1, #quote.added - 1 do
      missing[index] = ammo_shop.NAMES[quote.added[index]]
    end
    detail[#detail + 1] = "补齐" .. table.concat(missing, "、")
  end
  return table.concat(detail, " · ")
end

local function project_item(state, ammoId, active)
  local price, quote = purchase_price(state, ammoId)
  local owned = is_owned(state, ammoId)
  local info = equipment.item_info(ammoId)
  local gear = equipment.is_gear(ammoId)
  local disabled = equipment.is_owned(active.disabled, ammoId)
  local available = owned or not gear
  local requirement
  if quote then
    available = owned or quote.ok or quote.reason == "insufficient_balance"
    if quote.reason == "hull_tier_required" or quote.reason == "skill_required" then
      requirement = requirement_label(info)
    end
  end
  local selected = owned and state.ammoId == ammoId
  local buyPending = state.pendingPurchase ~= nil and state.pendingPurchase.ammoId == ammoId
  local selectPending = state.pendingSelect ~= nil and state.pendingSelect.ammoId == ammoId
  local syncingOwned = state.awaitingOwned[ammoId] ~= nil and not owned
  local itemPending = buyPending or selectPending or syncingOwned
  local insufficient = (not owned) and available and not itemPending
    and finite_number(state.balance) and state.balance < price

  local status, statusLabel
  if not state.hasSnapshot or itemPending then
    status, statusLabel = "checking", "核对中"
  elseif requirement then
    status, statusLabel = "locked", requirement
  elseif disabled then
    status, statusLabel = "disabled", "已停用"
  elseif gear and owned then
    if info.category == "sail" or active[info.category .. "Id"] == ammoId then
      status, statusLabel = "active", "已生效"
    else
      status, statusLabel = "replaced", "已替换"
    end
  elseif not available then
    status, statusLabel = "unavailable", "未开放"
  elseif selected then
    status, statusLabel = "selected", "当前装配"
  elseif owned then
    status, statusLabel = "owned", "已持有"
  elseif insufficient then
    status, statusLabel = "insufficient", "余额不足"
  else
    status, statusLabel = "available", "可购买"
  end

  local buyLabel = "购买"
  if requirement then
    buyLabel = "未解锁"
  elseif not available then
    buyLabel = "未开放"
  elseif owned then
    buyLabel = "已持有"
  end
  local switchLabel = selected and "已装配" or (selectPending and "切换中" or "切弹")

  local _, icon = combat_view.accessory(ammoId, state.customImages)
  return {
    ammoId = ammoId,
    name = ammo_shop.NAMES[ammoId],
    icon = icon,
    detail = item_detail(info, quote, disabled, active, state.skin),
    price = price,
    available = available,
    owned = owned,
    selected = selected,
    status = status,
    statusLabel = statusLabel,
    insufficient = insufficient,
    affordable = finite_number(state.balance) and state.balance >= price,
    pending = itemPending,
    canBuy = state.hasSnapshot and available and not owned and not state.pendingPurchase and not syncingOwned,
    canSwitch = not gear and state.hasSnapshot and owned and not selected and not state.pendingSelect,
    gear = gear,
    buyLabel = buyLabel,
    switchLabel = switchLabel,
  }
end

function ammo_shop.project(state, _now, serverNow, order)
  local items = {}
  local active = equipment.effective(state.gear, state.growth.skills, state.growth.level)
  for index, ammoId in ipairs(order or ammo_shop.ORDER) do
    items[index] = project_item(state, ammoId, active)
  end
  local balanceText = state.balance ~= nil and tostring(state.balance) or "核对中"
  local headerText = string.format("配件商店 | 万贝里：%s", balanceText)
  local detail = (state.notice and state.notice.text)
    or (not state.hasSnapshot and "同步核对中" or "就绪")
  local statusText = string.format("当前：%s | %s", ammo_shop.NAMES[state.ammoId] or "霰弹", detail)

  local reviveRemaining = nil
  if state.dead and finite_number(state.reviveAt) and finite_number(serverNow) then
    reviveRemaining = math.max(1, state.reviveAt - serverNow)
  end
  local cooldownRemaining = nil
  if finite_number(serverNow) and state.cooldownUntil > 0 then
    cooldownRemaining = math.max(0, state.cooldownUntil - serverNow)
  end
  local hintText
  if state.dead then
    if reviveRemaining then
      hintText = reviveRemaining > 1 and string.format("距回港 %.1f 秒，购物时倒计时会停在最后 1 秒", reviveRemaining)
        or "复活倒计时暂停，关店 1 秒后回港"
    else
      hintText = "购物时倒计时会停在最后 1 秒"
    end
  elseif cooldownRemaining and cooldownRemaining > 0.05 then
    hintText = string.format("战斗中仍可受击 | 共享装填剩余 %.1f 秒", cooldownRemaining)
  else
    hintText = "开店期间仍可受击，切弹沿用当前装填进度"
  end

  local notice = nil
  if state.notice then
    notice = {
      text = state.notice.text,
      reason = state.notice.reason,
      ammoId = state.notice.ammoId,
      action = state.notice.action,
      at = state.notice.at,
    }
  end
  local lastConfirmed = nil
  if state.lastConfirmedPurchase then
    lastConfirmed = {
      ammoId = state.lastConfirmedPurchase.ammoId,
      operationId = state.lastConfirmedPurchase.operationId,
      snapshotVersion = state.lastConfirmedPurchase.snapshotVersion,
      at = state.lastConfirmedPurchase.at,
    }
  end
  return {
    open = state.open == true,
    hasSnapshot = state.hasSnapshot,
    entryId = state.entryId,
    balance = state.balance,
    ownedAmmo = sorted_keys(state.ownedSet),
    ownedSet = copy_set(state.ownedSet),
    ammoId = state.ammoId,
    ammoName = ammo_shop.NAMES[state.ammoId],
    dead = state.dead,
    deathId = state.deathId,
    reviveAt = state.reviveAt,
    reviveRemaining = reviveRemaining,
    cooldownUntil = state.cooldownUntil,
    cooldownRemaining = cooldownRemaining,
    items = items,
    headerText = headerText,
    statusText = statusText,
    hintText = hintText,
    notice = notice,
    pendingPurchase = state.pendingPurchase and {
      ammoId = state.pendingPurchase.ammoId,
      operationId = state.pendingPurchase.operationId,
    } or nil,
    pendingSelect = state.pendingSelect and {
      ammoId = state.pendingSelect.ammoId,
      operationId = state.pendingSelect.operationId,
    } or nil,
    lastConfirmedPurchase = lastConfirmed,
    lastReceipt = state.lastReceipt,
  }
end

return ammo_shop
