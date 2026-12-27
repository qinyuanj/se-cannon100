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
  it("顺序固定 2/1/3/4/5，默认第 2 格霰弹且只开放前两格", function()
    assert.are.same({ 2, 1, 3, 4, 5 }, ammo_shop.ORDER)
    assert.are.same({ 2, 1, 3, 4, 5 }, shop_view.AMMO_SHOP_ORDER)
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
    for index = 3, 5 do
      assert.are.equal("unavailable", view.items[index].status)
      assert.are.equal("未开放", view.items[index].statusLabel)
      assert.is_false(view.items[index].canBuy)
      assert.is_false(view.items[index].canSwitch)
      local blocked = ammo_shop.request_purchase(state, view.items[index].ammoId, 1)
      assert.are.equal("blocked", blocked.action)
      assert.are.equal("invalid_ammo", blocked.reason)
    end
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
    assert.are.equal("invalid_ammo", ammo_shop.request_select(state, 5, 3.2).reason)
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
