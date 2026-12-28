local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local ammo_shop = require("client.rules.ammo_shop")
local shop_view = require("client.rules.shop_view")

local function snap(fields)
  fields = fields or {}
  return {
    entryId = fields.entryId or "entry-1",
    snapshotVersion = fields.snapshotVersion or 3,
    combat = {
      hp = fields.hp or 500,
      ammoId = fields.ammoId or 1,
      ownedAmmo = fields.ownedAmmo or { 1 },
      cooldowns = { cannon = fields.cannonCd or 0 },
      growth = { balance = fields.balance or 0, level = 1 },
      death = fields.death,
    },
  }
end

describe("M1 配件商店纯视图规则", function()
  it("按六类展示全部配件，五弹可购可切，默认第 2 格霰弹", function()
    local order = { 2, 1, 3, 4, 5 }
    for id = 6, 28 do order[id] = id end
    assert.are.same(order, ammo_shop.ORDER)
    assert.are.same(order, shop_view.AMMO_SHOP_ORDER)
    assert.are.same({ "实心弹", "霰弹", "链弹", "爆破弹", "燃烧弹" }, {
      ammo_shop.NAMES[2], ammo_shop.NAMES[1], ammo_shop.NAMES[3],
      ammo_shop.NAMES[4], ammo_shop.NAMES[5],
    })
    assert.are.same({ 100, 0, 200, 400, 800 }, {
      ammo_shop.PRICES[2], ammo_shop.PRICES[1], ammo_shop.PRICES[3],
      ammo_shop.PRICES[4], ammo_shop.PRICES[5],
    })

    local state = ammo_shop.new()
    local before = ammo_shop.project(state)
    assert.is_false(before.hasSnapshot)
    assert.are.equal("核对中", before.items[1].statusLabel)
    assert.is_false(before.items[1].canBuy)

    assert.is_true(ammo_shop.apply_snapshot(state, snap({ balance = 300 })).action == "applied")
    local view = ammo_shop.project(state)
    assert.are.equal(1, view.ammoId)
    assert.is_true(view.items[2].selected)
    assert.are.equal("当前装配", view.items[2].statusLabel)
    assert.are.equal("可购买", view.items[1].statusLabel)
    assert.is_true(view.items[1].canBuy)
    assert.are.equal(28, #view.items)
    for index, id in ipairs(order) do
      local item = view.items[index]
      assert.are.equal(id, item.ammoId)
      assert.is_truthy(item.icon)
    end
    for id = 3, 5 do
      assert.is_true(view.items[id].canBuy)
      assert.is_false(view.items[id].canSwitch)
      local request = ammo_shop.request_purchase(state, id, 1)
      assert.are.same({ action = "purchase_ammo", ammoId = id }, request.intent)
      ammo_shop.fail_pending_send(state, "purchase", id, "send_failed", 2)
    end
    assert.are.equal("invalid_ammo", ammo_shop.request_purchase(state, 29, 3).reason)
  end)

  it("商店展示当前炮弹直伤、各档属性与前置，未学撞击禁止直购", function()
    local state = ammo_shop.new()
    local snapshot = snap({ balance = 15000 })
    snapshot.combat.equipment = { owned = { 6, 10, 14, 15, 16, 20, 21 } }
    ammo_shop.apply_snapshot(state, snapshot, 0)
    local items = ammo_shop.project(state).items
    assert.matches("直伤112", items[1].detail, 1, true)
    assert.matches("航速+4", items[9].detail, 1, true)
    assert.matches("生命+500", items[13].detail, 1, true)
    assert.matches("射程50", items[19].detail, 1, true)
    assert.matches("伤害300", items[24].detail, 1, true)
    assert.matches("撞击80%  自损10%", items[28].detail, 1, true)
    assert.are.equal("需撞击技能", items[28].statusLabel)
    assert.are.equal("skill_required", ammo_shop.request_purchase(state, 28, 0).reason)
    assert.are.equal("hull_tier_required", ammo_shop.request_purchase(state, 9, 0).reason)
    assert.are.same({ 6450, 5200, 13300 }, { items[13].price, items[24].price, items[28].price })
    assert.are.same({ action = "purchase_equipment", itemId = 24 }, ammo_shop.request_purchase(state, 24, 0).intent)
  end)

  it("直购火炮的余额不足提示在凑齐缺失前置的总价后清除", function()
    local state = ammo_shop.new()
    local function refresh(balance, version)
      local snapshot = snap({ balance = balance, snapshotVersion = version })
      snapshot.combat.equipment = { owned = { 6, 14, 20 } }
      ammo_shop.apply_snapshot(state, snapshot, version)
      return ammo_shop.project(state).statusText
    end
    refresh(5400, 1)
    ammo_shop.request_purchase(state, 19, 1)
    ammo_shop.bind_operation(state, "purchase", 19, "buy")
    ammo_shop.apply_receipt(state, {
      action = "purchase_equipment", accepted = false, reason = "insufficient_beri", operationId = "buy",
    }, 1.5)
    assert.matches("余额不足", refresh(8069, 2), 1, true)
    assert.matches("就绪", refresh(8070, 3), 1, true)
  end)

  it("区分余额不足、持有、购买与切弹核对中，余额和持有只随快照变化", function()
    local state = ammo_shop.new()
    ammo_shop.apply_snapshot(state, snap({ balance = 99 }), 0)
    local item2 = ammo_shop.project(state).items[1]
    assert.are.equal("insufficient", item2.status)
    assert.are.equal("余额不足", item2.statusLabel)
    assert.is_true(item2.insufficient)
    assert.is_false(item2.affordable)
    assert.is_true(item2.canBuy)

    local req = ammo_shop.request_purchase(state, 2, 1)
    assert.are.equal("send_ship_action", req.action)
    assert.are.same({ action = "purchase_ammo", ammoId = 2 }, req.intent)
    ammo_shop.bind_operation(state, "purchase", 2, "op-1")
    local pendingView = ammo_shop.project(state)
    assert.are.equal("核对中", pendingView.items[1].statusLabel)
    assert.is_false(pendingView.items[1].canBuy)
    assert.are.equal("blocked", ammo_shop.request_purchase(state, 2, 1.1).action)
    assert.are.equal("purchase_pending", ammo_shop.request_purchase(state, 2, 1.1).reason)
    assert.are.equal(99, state.balance)
    assert.is_false(state.ownedSet[2] == true)

    local rejected = ammo_shop.apply_receipt(state, {
      action = "purchase_ammo", accepted = false, reason = "insufficient_beri", operationId = "op-1",
    }, 1.5)
    assert.is_true(rejected.accepted == false)
    assert.is_nil(state.pendingPurchase)
    assert.are.equal("余额不足", state.notice.text)

    ammo_shop.apply_snapshot(state, snap({ balance = 300, snapshotVersion = 4 }), 2)
    assert.are.equal("可购买", ammo_shop.project(state).items[1].statusLabel)
    local retry = ammo_shop.request_purchase(state, 2, 2.1)
    assert.are.equal("send_ship_action", retry.action)
    ammo_shop.bind_operation(state, "purchase", 2, "op-2")

    local accepted = ammo_shop.apply_receipt(state, {
      action = "purchase_ammo", accepted = true, ammoId = 2, operationId = "op-2", snapshotVersion = 5,
    }, 2.4)
    assert.is_true(accepted.accepted)
    assert.are.equal(2, state.lastConfirmedPurchase.ammoId)
    assert.is_nil(state.pendingPurchase)
    assert.is_nil(state.ownedSet[2])
    assert.are.equal(300, state.balance)
    assert.are.equal("核对中", ammo_shop.project(state).items[1].statusLabel)

    ammo_shop.apply_snapshot(state, snap({
      balance = 200, ownedAmmo = { 1, 2 }, ammoId = 1, snapshotVersion = 5,
    }), 2.6)
    local ownedItem = ammo_shop.project(state).items[1]
    assert.is_true(ownedItem.owned)
    assert.are.equal("已持有", ownedItem.statusLabel)
    assert.is_false(ownedItem.canBuy)
    assert.is_true(ownedItem.canSwitch)
    assert.is_nil(state.ownedSet[3])
    assert.are.equal("blocked", ammo_shop.request_purchase(state, 2, 2.7).action)

    local sel = ammo_shop.request_select(state, 2, 3)
    assert.are.same({ action = "select_ammo", ammoId = 2 }, sel.intent)
    ammo_shop.bind_operation(state, "select", 2, "op-3")
    assert.is_false(ammo_shop.project(state).items[1].canSwitch)
    assert.are.equal("noop", ammo_shop.request_select(state, 1, 3.1).action)
    assert.are.equal("ammo_locked", ammo_shop.request_select(state, 5, 3.2).reason)
    assert.are.equal("op-3", state.pendingSelect and state.pendingSelect.operationId)

    ammo_shop.apply_receipt(state, {
      action = "select_ammo", accepted = true, ammoId = 2, operationId = "op-3",
    }, 3.3)
    assert.is_nil(state.pendingSelect)
    ammo_shop.apply_snapshot(state, snap({
      balance = 200, ownedAmmo = { 1, 2 }, ammoId = 2, snapshotVersion = 6,
    }), 3.4)
    local selectedView = ammo_shop.project(state)
    assert.are.equal(2, selectedView.ammoId)
    assert.are.equal("当前装配", selectedView.items[1].statusLabel)
    assert.are.equal("已持有", selectedView.items[2].statusLabel)
    assert.is_true(selectedView.items[2].canSwitch)
  end)

  it("主档快照先到时仍接受对应操作的购买确认，重放仅认一次", function()
    local state = ammo_shop.new()
    ammo_shop.apply_snapshot(state, snap({ balance = 300 }), 0)
    ammo_shop.request_purchase(state, 2, 0)
    ammo_shop.bind_operation(state, "purchase", 2, "buy-2")
    ammo_shop.apply_snapshot(state, snap({ balance = 200, ownedAmmo = { 1, 2 }, snapshotVersion = 4 }), 1)
    local receipt = {
      action = "purchase_ammo", accepted = true, operationId = "buy-2", ammoId = 2, snapshotVersion = 5,
    }
    assert.are.equal("applied", ammo_shop.apply_receipt(state, receipt, 1.1).action)
    assert.are.equal("buy-2", state.lastConfirmedPurchase.operationId)
    assert.are.equal("ignored", ammo_shop.apply_receipt(state, receipt, 1.2).action)
    assert.are.equal(200, state.balance)
    assert.are.equal(1, state.ammoId)
  end)

  it("忽略迟到回复与旧入场回执，超时与未发出请求不会卡在核对中", function()
    local state = ammo_shop.new()
    ammo_shop.apply_snapshot(state, snap({ balance = 500 }), 0)

    assert.are.equal("send_ship_action", ammo_shop.request_purchase(state, 2, 0.1).action)
    ammo_shop.bind_operation(state, "purchase", 2, "op-a")
    assert.is_true(ammo_shop.handle_timeout(state, "op-a", 1))
    assert.is_nil(state.pendingPurchase)
    assert.are.equal("weapon_timeout", state.notice.reason)

    assert.are.equal("send_ship_action", ammo_shop.request_purchase(state, 2, 2).action)
    ammo_shop.bind_operation(state, "purchase", 2, "op-b")
    local late = ammo_shop.apply_receipt(state, {
      action = "purchase_ammo", accepted = false, reason = "insufficient_beri", operationId = "op-a",
    }, 2.5)
    assert.are.equal("ignored", late.action)
    assert.are.equal("op-b", state.pendingPurchase.operationId)
    assert.are.equal(2, ammo_shop.project(state).pendingPurchase.ammoId)

    assert.are.equal("ignored_entry", ammo_shop.apply_receipt(state, {
      action = "purchase_ammo", accepted = false, reason = "insufficient_beri",
      operationId = "op-b", entryId = "other-entry",
    }, 2.6).action)
    assert.is_not_nil(state.pendingPurchase)

    ammo_shop.apply_receipt(state, {
      action = "purchase_ammo", accepted = true, ammoId = 2, operationId = "op-b",
    }, 2.7)
    ammo_shop.apply_snapshot(state, snap({ balance = 400, ownedAmmo = { 1, 2 } }), 2.8)
    assert.is_true(state.ownedSet[2])

    local lateAgain = ammo_shop.apply_receipt(state, {
      action = "purchase_ammo", accepted = false, reason = "already_owned", operationId = "op-a",
    }, 3)
    assert.are.equal("ignored", lateAgain.action)
    assert.are.equal("购买成功：实心弹", state.notice.text)

    assert.are.equal("send_ship_action", ammo_shop.request_select(state, 2, 4).action)
    ammo_shop.bind_operation(state, "select", 2, "op-slow")
    ammo_shop.tick(state, 4 + ammo_shop.PENDING_TIMEOUT_SECONDS + 0.1)
    assert.is_nil(state.pendingSelect)
    assert.are.equal("weapon_timeout", state.notice.reason)

    ammo_shop.fail_pending_send(state, "purchase", 2, "session_not_active", 5)
    assert.is_nil(state.pendingPurchase)
    assert.is_not_nil(state.notice)

    ammo_shop.apply_snapshot(state, snap({
      entryId = "entry-2", balance = 77, ownedAmmo = { 1 }, ammoId = 1,
    }), 6)
    assert.are.equal("entry-2", state.entryId)
    assert.are.equal(77, state.balance)
    assert.is_nil(state.lastConfirmedPurchase)
    assert.is_nil(state.ownedSet[2])
  end)

  it("死亡快照驱动死亡视图与装填截止剩余时间", function()
    local state = ammo_shop.new()
    ammo_shop.apply_snapshot(state, snap({
      balance = 300,
      hp = 0,
      cannonCd = 126.5,
      death = { id = "death-1", reviveAt = 130 },
    }), 1)
    local view = ammo_shop.project(state, 1, 120)
    assert.is_true(view.dead)
    assert.are.equal("death-1", view.deathId)
    assert.is_near(10, view.reviveRemaining, 1e-6)
    assert.is_near(6.5, view.cooldownRemaining, 1e-6)
    assert.matches("最后 1 秒", view.hintText, 1, true)
    local paused = ammo_shop.project(state, 1, 131)
    assert.are.equal(1, paused.reviveRemaining)
    assert.matches("复活倒计时暂停", paused.hintText, 1, true)
  end)
end)

describe("M1 商店连接代次与入场隔离", function()
  local function make_items(options)
    local opts = options or {}
    local autoOwned = opts.autoAimOwned == true
    local diamondCredited = opts.diamondCredited or 0
    return {
      {
        businessId = "auto_aim",
        rawId = "raw_auto_aim_001",
        catalogValid = true,
        owned = autoOwned,
        autoAimEnabled = opts.autoAimEnabled == true,
        creditedCount = autoOwned and 1 or 0,
        permanentLimit = 1,
        pendingVerificationCount = 0,
        queryFailed = false,
        canOpenPanel = not autoOwned,
        blockReason = autoOwned and constants.REJECT_REASON.PURCHASE_LIMIT_REACHED or nil,
      },
      {
        businessId = "diamond_100",
        rawId = "raw_diamond_100_001",
        catalogValid = true,
        owned = false,
        autoAimEnabled = false,
        creditedCount = diamondCredited,
        permanentLimit = 5,
        pendingVerificationCount = 0,
        queryFailed = false,
        canOpenPanel = diamondCredited < 5,
        blockReason = diamondCredited >= 5 and constants.REJECT_REASON.PURCHASE_LIMIT_REACHED or nil,
      },
    }
  end

  local function build_sync(fields)
    return protocol.build_shop_state_sync({
      entryId = fields.entryId,
      connectionEpoch = fields.connectionEpoch,
      snapshotVersion = fields.snapshotVersion,
      recoveryStatus = fields.recoveryStatus or constants.RECOVERY_STATUS.READY,
      reconciling = fields.reconciling == true,
      pendingReconcile = fields.pendingReconcile == true,
      diamondBalance = fields.diamondBalance or 0,
      items = make_items(fields.itemsOptions),
    })
  end

  local function build_result(fields)
    return protocol.build_shop_open_panel_result({
      entryId = fields.entryId,
      connectionEpoch = fields.connectionEpoch,
      businessId = fields.businessId or "diamond_100",
      allowed = fields.allowed ~= false,
      rawId = fields.rawId or "raw_diamond_100_001",
      showTimeSeconds = 0,
      reason = fields.reason,
    })
  end

  it("跨入场按入场重置代次与版本，旧入场同步和回执不能覆盖新入场", function()
    local view = shop_view.new()
    shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-old",
      connectionEpoch = 4,
      confirmedProgress = 1,
      entitlements = { autoAimOwned = true, autoAimEnabled = true, diamondBalance = 10 },
    })
    local oldSync = shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-old",
      connectionEpoch = 4,
      snapshotVersion = 9,
      diamondBalance = 10,
      itemsOptions = { autoAimOwned = true, autoAimEnabled = true, diamondCredited = 0 },
    }))
    assert.are.equal("applied", oldSync.action)
    assert.are.equal("entry-old", view.entryId)
    assert.are.equal(4, view.connectionEpoch)

    -- 新入场 epoch 从 1 重新计数，商店版本也按新入场重新计
    local switched = shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-new",
      connectionEpoch = 1,
      snapshotVersion = 1,
      diamondBalance = 25,
      itemsOptions = { autoAimOwned = true, autoAimEnabled = false, diamondCredited = 1 },
    }))
    assert.are.equal("applied", switched.action)
    assert.are.equal("entry-new", view.entryId)
    assert.are.equal(1, view.connectionEpoch)
    assert.are.equal(1, view.lastShopSyncVersion)
    assert.are.equal(25, view.diamondBalance)
    assert.are.equal(1, shop_view.get_item_view(view, "diamond_100").creditedCount)

    -- 旧入场高代次、高版本的迟到同步包不能回退当前视图
    local lateOldSync = shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-old",
      connectionEpoch = 4,
      snapshotVersion = 12,
      diamondBalance = 999,
      itemsOptions = { autoAimOwned = false, autoAimEnabled = false, diamondCredited = 4 },
    }))
    assert.are.equal("ignored_entry", lateOldSync.action)
    assert.are.equal("entry-new", view.entryId)
    assert.are.equal(1, view.connectionEpoch)
    assert.are.equal(1, view.lastShopSyncVersion)
    assert.are.equal(25, view.diamondBalance)
    assert.are.equal(1, shop_view.get_item_view(view, "diamond_100").creditedCount)
    assert.is_true(shop_view.get_item_view(view, "auto_aim").owned)

    -- 旧入场缺代次同步包同样不能覆盖
    local lateLegacyOldSync = shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-old",
      snapshotVersion = 13,
      diamondBalance = 555,
      itemsOptions = { diamondCredited = 2 },
    }))
    assert.are.equal("ignored_entry", lateLegacyOldSync.action)
    assert.are.equal("entry-new", view.entryId)
    assert.are.equal(25, view.diamondBalance)

    -- 开窗、核对、自瞄统一使用视图当前入场的当前代次
    local laggingSync = {
      runId = "cli-run",
      operationSeq = 0,
      currentSnapshot = { entryId = "entry-old", connectionEpoch = 4 },
    }
    local open = shop_view.request_open_panel(view, "diamond_100")
    local reconcile = shop_view.request_reconcile(view, nil, "manual_refresh")
    local toggle = shop_view.request_toggle_auto_aim(view, true, laggingSync)
    assert.are.equal("send_open_panel_request", open.action)
    assert.are.equal("entry-new", open.message.entryId)
    assert.are.equal(1, open.message.connectionEpoch)
    assert.are.equal("send_reconcile_request", reconcile.action)
    assert.are.equal("entry-new", reconcile.message.entryId)
    assert.are.equal(1, reconcile.message.connectionEpoch)
    assert.are.equal("send_auto_aim_toggle", toggle.action)
    assert.are.equal("entry-new", toggle.message.entryId)
    assert.are.equal(1, toggle.message.connectionEpoch)
    assert.are.equal("cli-run:op:1", toggle.message.operationId)

    -- 旧入场开窗回执（含缺代次旧包）不能在新入场弹窗
    assert.are.equal("ignored_entry", shop_view.handle_open_panel_result(view, build_result({
      entryId = "entry-old",
      connectionEpoch = 4,
    })).action)
    assert.are.equal("ignored_entry", shop_view.handle_open_panel_result(view, build_result({
      entryId = "entry-old",
    })).action)
    assert.is_nil(view.activePanel)
  end)

  it("apply_recovery_status 忽略旧连接与已关闭入场的快照，不回滚当前视图", function()
    local view = shop_view.new()
    assert.are.equal("updated", shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-a",
      connectionEpoch = 3,
      confirmedProgress = 2,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 50 },
    }).action)
    assert.are.equal("applied", shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-a",
      connectionEpoch = 3,
      snapshotVersion = 7,
      diamondBalance = 50,
      itemsOptions = { autoAimOwned = true, diamondCredited = 2 },
    })).action)

    local staleSameEntry = shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.TIMED_OUT, {
      entryId = "entry-a",
      connectionEpoch = 2,
      confirmedProgress = 9,
      entitlements = { autoAimOwned = false, autoAimEnabled = true, diamondBalance = 1 },
    })
    assert.are.equal("ignored_stale_connection", staleSameEntry.action)
    assert.are.equal("entry-a", view.entryId)
    assert.are.equal(3, view.connectionEpoch)
    assert.are.equal(constants.RECOVERY_STATUS.READY, view.recoveryStatus)
    assert.are.equal(2, view.confirmedProgress)
    assert.are.equal(50, view.diamondBalance)
    assert.are.equal(7, view.lastShopSyncVersion)
    assert.is_true(view.rawItems.auto_aim.owned)
    assert.is_false(view.rawItems.auto_aim.autoAimEnabled)

    -- 新入场快照 epoch=1 相对旧入场 epoch=3 是合法的，并清理旧入场商品投影
    local switched = shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-b",
      connectionEpoch = 1,
      confirmedProgress = 0,
      entitlements = { autoAimOwned = false, autoAimEnabled = false, diamondBalance = 0 },
    })
    assert.are.equal("updated", switched.action)
    assert.are.equal("entry-b", view.entryId)
    assert.are.equal(1, view.connectionEpoch)
    assert.is_false(view.hasShopSync)
    assert.are.equal(0, view.lastShopSyncVersion)
    assert.are.equal(0, view.diamondBalance)
    assert.are.equal(constants.SHOP_ITEM_STATUS.RECOVERING, shop_view.get_item_view(view, "diamond_100").status)

    -- 已关闭旧入场的高代次快照不能把视图切回旧入场
    local staleOldEntry = shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.FAILED, {
      entryId = "entry-a",
      connectionEpoch = 5,
      confirmedProgress = 8,
      reason = constants.REJECT_REASON.PROTOCOL_MISMATCH,
      entitlements = { autoAimOwned = true, autoAimEnabled = true, diamondBalance = 321 },
    })
    assert.are.equal("ignored_entry", staleOldEntry.action)
    assert.are.equal("entry-b", view.entryId)
    assert.are.equal(1, view.connectionEpoch)
    assert.are.equal(constants.RECOVERY_STATUS.READY, view.recoveryStatus)
    assert.is_nil(view.lastRejectReason)
    assert.are.equal(0, view.confirmedProgress)
    assert.are.equal(0, view.diamondBalance)
    assert.is_false(shop_view.get_item_view(view, "auto_aim").owned)

    assert.are.equal("applied", shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-b",
      connectionEpoch = 1,
      snapshotVersion = 1,
      diamondBalance = 30,
      itemsOptions = { autoAimOwned = true, diamondCredited = 0 },
    })).action)
    local open = shop_view.request_open_panel(view, "diamond_100")
    assert.are.equal("entry-b", open.message.entryId)
    assert.are.equal(1, open.message.connectionEpoch)
    -- 切换后旧入场缺代次同步包也不能再覆盖
    assert.are.equal("ignored_entry", shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-a",
      snapshotVersion = 99,
      diamondBalance = 888,
      itemsOptions = { diamondCredited = 4 },
    })).action)
    assert.are.equal("entry-b", view.entryId)
    assert.are.equal(30, view.diamondBalance)
  end)

  it("开窗、核对与自瞄切换统一使用视图当前代次而非滞后的主快照", function()
    local view = shop_view.new()
    assert.are.equal("applied", shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-1",
      connectionEpoch = 2,
      snapshotVersion = 5,
      diamondBalance = 100,
      itemsOptions = { autoAimOwned = true, autoAimEnabled = true, diamondCredited = 0 },
    })).action)
    local laggingSync = {
      runId = "cli-run",
      operationSeq = 0,
      currentSnapshot = { entryId = "entry-1", connectionEpoch = 1 },
    }
    local open = shop_view.request_open_panel(view, "diamond_100")
    local reconcile = shop_view.request_reconcile(view, nil, "manual_refresh")
    local toggle = shop_view.request_toggle_auto_aim(view, false, laggingSync)
    assert.are.equal(2, open.message.connectionEpoch)
    assert.are.equal(2, reconcile.message.connectionEpoch)
    assert.are.equal(2, toggle.message.connectionEpoch)
    assert.are.equal("entry-1", toggle.message.entryId)
    assert.is_false(toggle.message.enabled)
    assert.are.equal("cli-run:op:1", toggle.message.operationId)
    local noSyncStateToggle = shop_view.request_toggle_auto_aim(view, true)
    assert.are.equal(2, noSyncStateToggle.message.connectionEpoch)
  end)

  it("明确代次服务端在 epoch>1 后拒绝缺代次旧包，旧服务端与既有兼容包保持可用", function()
    -- 旧服务端：快照仍带 connectionEpoch>1，但商店同步与开窗回执从不带代次
    local oldServerView = shop_view.new()
    shop_view.apply_recovery_status(oldServerView, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-legacy",
      connectionEpoch = 2,
      confirmedProgress = 0,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 0 },
    })
    local legacyApplied = shop_view.apply_shop_state_sync(oldServerView, build_sync({
      entryId = "entry-legacy",
      snapshotVersion = 1,
      diamondBalance = 40,
      itemsOptions = { autoAimOwned = true, diamondCredited = 0 },
    }))
    assert.are.equal("applied", legacyApplied.action)
    assert.are.equal(2, oldServerView.connectionEpoch)
    assert.are.equal(40, oldServerView.diamondBalance)
    assert.are.equal("show_purchase_panel", shop_view.handle_open_panel_result(oldServerView, build_result({
      entryId = "entry-legacy",
    })).action)
    assert.is_not_nil(oldServerView.activePanel)
    local oldServerToggle = shop_view.request_toggle_auto_aim(oldServerView, true, { runId = "legacy", operationSeq = 0 })
    assert.are.equal(2, oldServerToggle.message.connectionEpoch)

    -- 新服务端：收到带明确代次的商店包后，同一入场 epoch>1 不再接收缺代次旧包
    local view = shop_view.new()
    shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-new",
      connectionEpoch = 1,
      confirmedProgress = 0,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 50 },
    })
    assert.are.equal("applied", shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-new",
      connectionEpoch = 1,
      snapshotVersion = 1,
      diamondBalance = 50,
      itemsOptions = { autoAimOwned = true, diamondCredited = 0 },
    })).action)
    -- epoch=1 时既有无代次兼容包仍可被接受
    assert.are.equal("applied", shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-new",
      snapshotVersion = 2,
      diamondBalance = 60,
      itemsOptions = { autoAimOwned = true, diamondCredited = 0 },
    })).action)
    assert.are.equal(1, view.connectionEpoch)
    assert.are.equal(60, view.diamondBalance)

    -- 同一入场顶号到 epoch=2 后，缺代次旧同步与旧开窗回执都被拒绝
    assert.are.equal("updated", shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-new",
      connectionEpoch = 2,
      confirmedProgress = 0,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 60 },
    }).action)
    assert.are.equal(2, view.connectionEpoch)
    assert.is_nil(view.activePanel)
    local legacyAfterRelay = shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-new",
      snapshotVersion = 9,
      diamondBalance = 777,
      itemsOptions = { autoAimOwned = true, diamondCredited = 3 },
    }))
    assert.are.equal("ignored_stale_connection", legacyAfterRelay.action)
    assert.are.equal(60, view.diamondBalance)
    assert.are.equal(2, view.lastShopSyncVersion)
    assert.are.equal(0, shop_view.get_item_view(view, "diamond_100").creditedCount)
    local legacyResultAfterRelay = shop_view.handle_open_panel_result(view, build_result({
      entryId = "entry-new",
    }))
    assert.are.equal("ignored_stale_connection", legacyResultAfterRelay.action)
    assert.is_nil(view.activePanel)

    -- 带当前代次的正式商店包仍正常受理，旧代次带代次回执继续拒绝
    assert.are.equal("applied", shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-new",
      connectionEpoch = 2,
      snapshotVersion = 3,
      diamondBalance = 70,
      itemsOptions = { autoAimOwned = true, diamondCredited = 1 },
    })).action)
    assert.are.equal("show_purchase_panel", shop_view.handle_open_panel_result(view, build_result({
      entryId = "entry-new",
      connectionEpoch = 2,
    })).action)
    assert.is_not_nil(view.activePanel)
    assert.are.equal("ignored_stale_connection", shop_view.handle_open_panel_result(view, build_result({
      entryId = "entry-new",
      connectionEpoch = 1,
    })).action)
  end)

  it("带代次的开窗回执同样标识明确代次服务端", function()
    local view = shop_view.new()
    shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-result",
      connectionEpoch = 1,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 0 },
    })
    assert.are.equal("show_purchase_panel", shop_view.handle_open_panel_result(view, build_result({
      entryId = "entry-result",
      connectionEpoch = 1,
    })).action)
    local relayed = shop_view.apply_recovery_status(view, constants.RECOVERY_STATUS.READY, {
      entryId = "entry-result",
      connectionEpoch = 2,
      entitlements = { autoAimOwned = true, autoAimEnabled = false, diamondBalance = 0 },
    })
    assert.are.equal("updated", relayed.action)
    assert.are.equal(2, view.connectionEpoch)

    assert.are.equal("ignored_stale_connection", shop_view.apply_shop_state_sync(view, build_sync({
      entryId = "entry-result",
      snapshotVersion = 1,
      diamondBalance = 88,
    })).action)
    assert.are.equal(0, view.diamondBalance)
    assert.is_nil(view.activePanel)
  end)
end)
