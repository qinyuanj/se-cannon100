local signal = require("tests.support.ordered_signal")

local function vec(x, y)
  return { x = x, y = y }
end

local function screen_pos(node)
  local parent = node.Parent
  if not parent or not parent.Kind or not parent.Kind:match("^EUI") then
    return node.Position
  end
  local parentPos = screen_pos(parent)
  local parentAnchor = parent.Anchor or vec(0, 0)
  return vec(
    parentPos.x - parent.Size.x * parentAnchor.x + node.Position.x,
    parentPos.y - parent.Size.y * parentAnchor.y + node.Position.y
  )
end

local function make_scene(images)
  local serverNow = 100
  local function make_node(kind, props)
    local node = {}
    for key, value in pairs(props or {}) do
      node[key] = value
    end
    node.Kind = kind
    node._children = {}
    node._destroyed = false
    node.Anchor = node.Anchor or vec(0.5, 0.5)
    node.Position = node.Position or vec(0, 0)
    node.Visible = node.Visible ~= false
    node.OnTouchBegan = signal()
    node.OnTouchEnded = signal()
    node.OnClicked = signal()
    node.Destroying = signal()

    local methods = {}
    function methods.HitTest(target, point)
      if target._destroyed or target.Visible == false then
        return false
      end
      local pos = screen_pos(target)
      local left = pos.x - target.Size.x * target.Anchor.x
      local bottom = pos.y - target.Size.y * target.Anchor.y
      return point.x >= left and point.x <= left + target.Size.x
        and point.y >= bottom and point.y <= bottom + target.Size.y
    end
    function methods.RemoveFromParent(target)
      target.Parent = nil
    end
    function methods.Destroy(target)
      if target._destroyed then
        return
      end
      target._destroyed = true
      target.Destroying:Fire()
      target.Visible = false
      target.Parent = nil
    end
    function methods.FindFirstChild(target, name, recursive)
      for _, child in ipairs(target._children) do
        if not child._destroyed and child.Name == name then
          return child
        end
      end
      if recursive then
        for _, child in ipairs(target._children) do
          if not child._destroyed then
            local found = child:FindFirstChild(name, true)
            if found then
              return found
            end
          end
        end
      end
      return nil
    end
    setmetatable(node, {
      __index = methods,
      __newindex = function(target, key, value)
        if key == "Parent" then
          local old = rawget(target, "Parent")
          if old and old._children then
            for index, child in ipairs(old._children) do
              if child == target then
                table.remove(old._children, index)
                break
              end
            end
          end
          rawset(target, key, value)
          if value and value._children then
            value._children[#value._children + 1] = target
          end
        else
          rawset(target, key, value)
        end
      end,
    })
    if props and props.Parent then
      node.Parent = nil
      node.Parent = props.Parent
    end
    return node
  end

  local screen = make_node("EUILayout", {
    Name = "EuiRoot", Size = vec(1920, 1080), Anchor = vec(0, 0), Position = vec(0, 0), Visible = true,
  })
  local manager = { GetRootNode = function() return screen end }
  local services = {
    Players = { LocalPlayer = { PlayerGui = { EuiManager = manager } } },
    World = { GetServerTime = function() return serverNow end, CreateUnit = function(_, ...) return make_node(...) end },
    UserInputService = {
      ConvertUIToScreenPosition = function(_, point)
        return vec(point.x / 2, (1080 - point.y) / 2)
      end,
    },
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name)
        if services[name] == nil then
          error("缺少服务 " .. name)
        end
        return services[name]
      end,
      CreateUnit = function(_, kind, props) return make_node(kind, props) end,
    },
    Vector2 = { New = vec },
    Color = { New = function(r, g, b, a) return { r, g, b, a } end },
    Enums = {
      EUITextHorizontalAlignment = { Left = 0, Center = 1 },
      EUITextVerticalAlignment = { Center = 1 },
    },
  }, { __index = _G })
  env.require = function(name)
    if images and name == "data.CustomAsset" then return { image = images } end
    local withImages = images and (name == "client.rules.ammo_shop" or name == "client.rules.combat_view")
    if name:match("^client%.host%.") or withImages then
      return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
    end
    return require(name)
  end

  local shop_panel = env.require("client.host.shop_panel")
  local panel = shop_panel.create()
  local base = { interrupted = 0, baseReceipts = {} }
  base.onInputInterrupted = function() base.interrupted = base.interrupted + 1 end
  base.onWeaponReceipt = function(_, msg) base.baseReceipts[#base.baseReceipts + 1] = msg end
  base.isWeaponInputBlocked = function() return false end
  local hooks = shop_panel.compose_runtime_hooks(panel, base)
  env.require("client.host.revival_panel").attach(panel, hooks)

  local runtime = {
    banner = { runId = "run-test" },
    elapsedSeconds = 0,
    syncState = { currentSnapshot = nil, operationSeq = 0, runId = "scene" },
    sentActions = {},
    weaponIntents = {},
    nextOp = 0,
    blockNextSend = false,
  }
  function runtime:send_ship_action(intent)
    self.sentActions[#self.sentActions + 1] = intent
    if self.blockNextSend then
      self.blockNextSend = false
      return nil, "session_not_active"
    end
    self.nextOp = self.nextOp + 1
    return { operationId = "op-" .. tostring(self.nextOp), action = intent.action }, nil
  end
  function runtime:send_weapon_intent(intent)
    self.weaponIntents[#self.weaponIntents + 1] = intent
    return { operationId = "w-" .. tostring(#self.weaponIntents) }
  end
  hooks.onHeartbeat(runtime, 0.03, 0.03)
  hooks.onHeartbeat(runtime, 0.03, 0.06)

  local function apply_snapshot(patch)
    patch = patch or {}
    local combat = {
      hp = 500, maxHp = 500, ammoId = 1, ownedAmmo = { 1 },
      cooldowns = {}, growth = { balance = 300, level = 1, experience = 0, skills = {}, choices = {} },
    }
    if patch.balance ~= nil then combat.growth.balance = patch.balance end
    for _, field in ipairs({ "hp", "ammoId", "ownedAmmo", "death", "cooldowns" }) do
      if patch[field] ~= nil then combat[field] = patch[field] end
    end
    if type(patch.combat) == "table" then
      for field, val in pairs(patch.combat) do combat[field] = val end
    end
    if type(patch.growth) == "table" then
      for field, val in pairs(patch.growth) do combat.growth[field] = val end
    end
    local snapshot = {
      entryId = patch.entryId or "entry-1",
      recoveryStatus = "ready",
      connectionEpoch = patch.connectionEpoch,
      voyageId = "voyage-1",
      controllable = true,
      snapshotVersion = patch.snapshotVersion or 1,
      combat = combat,
    }
    runtime.syncState.currentSnapshot = snapshot
    hooks.onSnapshotApplied(runtime, snapshot)
    return snapshot
  end

  return {
    panel = panel, hooks = hooks, runtime = runtime, base = base,
    screen = screen, set_server_now = function(value) serverNow = value end,
    apply_snapshot = apply_snapshot,
  }
end

describe("M1 配件商店 EUI 面板", function()
  local function purchase_scene(route, rawId)
    local s = make_scene()
    local protocol = require("common.m0.protocol")
    local requests, shown = {}, {}
    local function node(name) return assert(s.screen:FindFirstChild(name, true), name) end
    function s.runtime:send_message(msg)
      assert.is_true(self.sentActions[#self.sentActions].open)
      requests[#requests + 1] = msg
    end
    s.panel.commodityService = {
      ShowGoodsPurchasePanel = function(_, _, raw, seconds) shown[#shown + 1] = { raw, seconds } end,
    }
    local function reply(req, allowed)
      s.hooks.onCustomMessage(s.runtime, protocol.build_shop_open_panel_result({
        entryId = req.entryId, connectionEpoch = req.connectionEpoch, businessId = req.businessId,
        operationId = req.operationId, deathId = req.deathId, allowed = allowed, rawId = rawId,
      }))
    end
    s.apply_snapshot({ hp = 0, death = { id = "d1", reviveAt = 101, reviveNow = 0, reviveSafe = 0 } })
    s.hooks.onCustomMessage(s.runtime, protocol.build_shop_state_sync({
      entryId = "entry-1", connectionEpoch = 1, snapshotVersion = 1, recoveryStatus = "ready",
      items = { { businessId = route, rawId = rawId, catalogValid = true, canOpenPanel = true } },
    }))
    s.hooks.onHeartbeat(s.runtime, 0, 0)
    return s, node, requests, shown, reply
  end

  it("零次复活先暂停再核价，同次入场取消和跨阵亡的迟到批准都不开窗", function()
    local s, node, requests, shown, reply = purchase_scene("revive_safe", "safe")
    assert.is_true(node("revive_safe").TouchEnabled)
    node("revive_safe").OnClicked:Fire()
    assert.are.equal("d1", requests[1].deathId)
    assert.are.equal("revive_safe", requests[1].businessId)
    assert.is_false(node("revive_safe").TouchEnabled)
    node("revival_shop").OnClicked:Fire()
    assert.is_false(s.runtime.sentActions[2].open)
    node("revive_safe").OnClicked:Fire()
    reply(requests[1], true)
    assert.are.equal(0, #shown)
    reply(requests[2], true)
    reply(requests[2], true)
    assert.are.same({ { "safe", 0 } }, shown)
    node("revival_shop").OnClicked:Fire()
    assert.is_false(s.runtime.sentActions[4].open)
    node("revive_safe").OnClicked:Fire()
    s.apply_snapshot({ snapshotVersion = 2, hp = 0, death = { id = "d2", reviveAt = 120 } })
    reply(requests[3], true)
    assert.are.equal(1, #shown)
    assert.is_false(s.panel:is_purchase_panel_open())
  end)

  it("复活核价超时或拒开恢复回港，批准前到账改用余次，关店无回执重发", function()
    local s, node, requests, shown, reply = purchase_scene("revive_now", "now")
    node("revive_now").OnClicked:Fire()
    s.set_server_now(112)
    s.runtime.elapsedSeconds = 12
    s.hooks.onHeartbeat(s.runtime, 12, 12)
    assert.is_false(s.runtime.sentActions[2].open)
    reply(requests[1], true)
    assert.are.equal(0, #shown)
    node("revive_now").OnClicked:Fire()
    reply(requests[2], false)
    assert.is_false(s.runtime.sentActions[4].open)
    s.hooks.onWeaponTimeout(s.runtime, "op-4")
    s.hooks.onHeartbeat(s.runtime, 0, 12)
    assert.are.same({ action = "shop", open = false }, s.runtime.sentActions[5])
    node("revive_now").OnClicked:Fire()
    s.apply_snapshot({
      snapshotVersion = 2, hp = 0, death = { id = "d1", reviveAt = 101, reviveNow = 1, paused = true },
    })
    reply(requests[3], true)
    assert.are.equal(0, #shown)
    assert.matches("已到账", node("revive_now_detail").Text)
    assert.matches("1 秒", node("revival_timer").Text)
    node("revive_now").OnClicked:Fire()
    assert.are.same({ action = "revive", route = "revive_now", deathId = "d1" }, s.runtime.sentActions[8])
  end)

  it("关店通知在换连接前丢失，重连读到同次阵亡仍暂停就补关店", function()
    local s = make_scene()
    s.apply_snapshot({ hp = 0, connectionEpoch = 1, death = { id = "d", reviveAt = 101 } })
    s.panel:open_ammo_shop()
    s.panel:close_ammo_shop()
    s.apply_snapshot({
      hp = 0, connectionEpoch = 2, snapshotVersion = 2,
      death = { id = "d", reviveAt = 101, paused = true },
    })
    s.hooks.onHeartbeat(s.runtime, 1, 1)
    assert.are.same({
      { action = "shop", open = true }, { action = "shop", open = false }, { action = "shop", open = false },
    }, s.runtime.sentActions)
  end)

  it("阵亡面板并列显示三路代价和成长损失，有余次直接用，缺绑定仍可普通复活和购物", function()
    local s = make_scene()
    local function node(name) return assert(s.screen:FindFirstChild(name, true), name) end
    s.apply_snapshot({
      hp = 0, death = { id = "d", reviveAt = 150, reviveNow = 2, reviveSafe = 0 },
      growth = { level = 8, experience = 75, skills = { 10, 19, 27, 20, 21, 22, 28 } },
    })
    assert.matches("普通复活.*免费.*50 秒", node("revival_timer").Text)
    s.set_server_now(115)
    s.hooks.onHeartbeat(s.runtime, 15, 15)
    assert.matches("剩 35 秒.*共 50 秒", node("revival_timer").Text)
    assert.matches("普通与立即.*降至 7 级.*清空本级经验.*失去", node("revival_penalty").Text)
    assert.matches("免惩罚.*保留.*待选", node("revival_hint").Text)
    assert.matches("立即复活.*使用 1 次", node("revive_now").ButtonText)
    assert.matches("100乐园币.*剩 2 次", node("revive_now_detail").Text)
    assert.matches("5金豆.*剩 0 次", node("revive_safe_detail").Text)
    assert.is_false(node("revive_safe").TouchEnabled)
    node("revival_shop").OnClicked:Fire()
    assert.is_true(s.panel:is_ammo_shop_open())
    assert.is_false(node("revival_root").Visible)
    s.panel:close_ammo_shop()
    s.hooks.onHeartbeat(s.runtime, 0.1, 0.1)
    assert.is_true(node("revival_root").Visible)
    node("revive_now").OnClicked:Fire()
    assert.are.same({ action = "revive", route = "revive_now", deathId = "d" }, s.runtime.sentActions[3])
    assert.is_false(node("revive_now").TouchEnabled)
    s.apply_snapshot({
      hp = 0, death = { id = "d", reviveAt = 150, reviveNow = 2 }, connectionEpoch = 2,
      growth = { level = 8, experience = 75, skills = { 10, 19, 27, 20, 21, 22, 28 } },
    })
    assert.is_true(node("revive_now").TouchEnabled)
  end)

  it("新客户端从本人快照确定入场，迟到的陌生旧入场不能顶掉本局商店", function()
    local s = make_scene()
    local protocol = require("common.m0.protocol")
    local function deliver(entryId, epoch, version, diamonds)
      local payload = protocol.build_shop_state_sync({
        entryId = entryId, connectionEpoch = epoch, snapshotVersion = version,
        recoveryStatus = "ready", diamondBalance = diamonds,
      })
      assert.is_true(s.hooks.onCustomMessage(s.runtime, payload))
    end

    s.apply_snapshot({ entryId = "new" })
    deliver("new", 1, 3, 100)
    deliver("old", 3, 10, 900)
    local view = s.panel.viewState
    assert.are.equal("new", view.entryId)
    assert.are.equal(1, view.connectionEpoch)
    assert.are.equal(100, view.diamondBalance)
    deliver("new", 1, 4, 200)
    assert.are.equal(200, view.diamondBalance)

    s.apply_snapshot({ entryId = "next" })
    deliver("next", 1, 1, 50)
    assert.are.equal("next", view.entryId)
    assert.are.equal(50, view.diamondBalance)
  end)

  it("M2 商城阵亡与航行共用图标和双价，礼包只自动弹一次，关窗后仍可购买", function()
    local s = make_scene({ icon_goods_skin_01 = "custom://ship1", icon_goods_skin_02 = "custmp://preview" })
    local sent = {}
    s.runtime.syncState.operationSeq, s.runtime.syncState.runId = 0, "market"
    function s.runtime:send_message(msg) sent[#sent + 1] = msg end
    local function node(name)
      return assert(s.screen:FindFirstChild("market_" .. name, true), name)
    end
    local function click(name)
      assert.is_true(node(name).TouchEnabled, name)
      node(name).OnClicked:Fire()
    end
    local function sync(version)
      s.hooks.onCustomMessage(s.runtime, require("common.m0.protocol").build_shop_state_sync({
        entryId = "entry-1", connectionEpoch = 1, snapshotVersion = version,
        recoveryStatus = "ready", diamondBalance = 6800,
        items = {
          { businessId = "skin_01", rawId = "skin", canOpenPanel = true, catalogValid = true, permanentLimit = 1 },
          { businessId = "starter_pack", rawId = "first", canOpenPanel = true, catalogValid = true, offer = true },
          { businessId = "ship_pack", rawId = "pack", canOpenPanel = true, catalogValid = true, offer = true },
        },
      }))
    end
    s.apply_snapshot({})
    sync(1)
    assert.is_true(node("pack").Visible)
    assert.are.equal("starter_pack", sent[1].businessId)
    click("pack_close")
    sync(2)
    assert.is_false(node("pack").Visible)
    click("ships")
    assert.are.equal("ship_pack", sent[2].businessId)
    assert.are.equal("show_pack", sent[2].action)
    click("pack_close")
    assert.are.equal("custom://ship1", node("icon_1").Image)
    assert.are.equal("custom://0h956oHz0S4wm7sys", node("icon_2").Image)
    assert.are.equal("6800钻石", node("local_1").ButtonText)
    assert.are.equal("198金豆", node("pay_1").ButtonText)
    assert.is_true(node("local_2").TouchEnabled)
    assert.is_false(node("pay_2").TouchEnabled)
    assert.matches("^可购买", node("status_2").Text)
    click("local_1")
    assert.are.equal("buy_skin", sent[3].action)
    assert.are.equal("skin_01", sent[3].businessId)
    s.apply_snapshot({ snapshotVersion = 2, hp = 0, death = { id = "d", reviveAt = 130 } })
    sync(3)
    assert.is_true(s.runtime.sentActions[1].open)
    click("next")
    assert.are.equal("custom://0h956tCPko9vv4nr2", node("icon_5").Image)
    assert.are.equal("9800钻石", node("local_1").ButtonText)
    click("gold")
    click("pay_3")
    assert.are.equal("starter_pack", sent[4].businessId)
    assert.are.equal("shop_open_panel_request", sent[4].type)
    click("ships")
    assert.is_false(node("pack").Visible)
    click("close")
    assert.is_false(s.runtime.sentActions[2].open)
    assert.are.equal(2, #s.runtime.sentActions)
  end)

  it("保留 M0 商店节点与入口，对外开关接口控制同一配件商店面板", function()
    local s = make_scene()
    s.apply_snapshot({})
    assert.is_not_nil(s.screen:FindFirstChild("m0_sample_shop_panel", true))
    assert.is_true(s.screen:FindFirstChild("m0_sample_shop_panel", true).Visible)
    local ammoRoot = s.screen:FindFirstChild("m1_ammo_shop_panel", true)
    assert.is_not_nil(ammoRoot)
    assert.is_false(ammoRoot.Visible)
    assert.are.equal(s.screen, ammoRoot.Parent)
    local entryBtn = s.screen:FindFirstChild("m1_ammo_shop_entry_btn", true)
    assert.is_not_nil(entryBtn)
    assert.are.equal(s.screen, entryBtn.Parent)
    assert.is_true(entryBtn.Visible)
    assert.is_false(s.panel:is_ammo_shop_open())
    assert.is_false(s.panel:get_ammo_shop_positions().buy_2.visible)

    local function overlaps(a, b)
      local ap, bp = screen_pos(a), screen_pos(b)
      local al, ab = ap.x - a.Size.x * a.Anchor.x, ap.y - a.Size.y * a.Anchor.y
      local bl, bb = bp.x - b.Size.x * b.Anchor.x, bp.y - b.Size.y * b.Anchor.y
      return al < bl + b.Size.x and bl < al + a.Size.x and ab < bb + b.Size.y and bb < ab + a.Size.y
    end
    local m0Root = s.screen:FindFirstChild("m0_sample_shop_panel", true)
    assert.is_false(overlaps(entryBtn, m0Root))
    assert.is_false(overlaps(entryBtn, ammoRoot))
    assert.is_false(overlaps(ammoRoot, m0Root))

    entryBtn.OnClicked:Fire()
    assert.is_true(s.panel:is_ammo_shop_open())
    assert.is_true(s.panel:get_ammo_shop_positions().buy_2.visible)
    entryBtn.OnClicked:Fire()
    assert.is_false(s.panel:is_ammo_shop_open())

    assert.is_true(s.panel:open_ammo_shop())
    assert.is_true(s.panel:is_ammo_shop_open())
    assert.is_true(ammoRoot.Visible)
    assert.is_true(s.panel:close_ammo_shop())
    assert.is_false(s.panel:is_ammo_shop_open())
    assert.is_false(ammoRoot.Visible)

    s.panel:open_ammo_shop()
    s.hooks.onStop(s.runtime)
    assert.is_false(s.panel:is_ammo_shop_open())
    assert.is_nil(s.screen:FindFirstChild("m1_ammo_shop_panel", true))
  end)

  it("战斗打开后受击阵亡保持同一入口并补发 shop open=true，关闭时补发 open=false", function()
    local s = make_scene()
    s.apply_snapshot({ balance = 300 })
    s.panel:open_ammo_shop()
    assert.are.equal(0, #s.runtime.sentActions)

    s.apply_snapshot({
      snapshotVersion = 2,
      combat = {
        hp = 0,
        death = { id = "d-1", reviveAt = 130 },
      },
    })
    s.set_server_now(120)
    s.panel:open_ammo_shop()
    assert.is_true(s.panel:is_ammo_shop_open())
    assert.are.equal(1, #s.runtime.sentActions)
    assert.are.same({ action = "shop", open = true }, s.runtime.sentActions[1])

    s.apply_snapshot({
      snapshotVersion = 3,
      combat = {
        hp = 0,
        death = { id = "d-1", reviveAt = 130 },
      },
    })
    assert.are.equal(1, #s.runtime.sentActions)
    local view = s.panel:get_ammo_shop_state()
    assert.is_true(view.dead)
    assert.matches("最后 1 秒", view.hintText, 1, true)
    assert.is_true(s.panel.ammoShopWidgets.root.LocalZOrder > 10)

    s.panel:close_ammo_shop()
    assert.is_false(s.panel:is_ammo_shop_open())
    assert.are.equal(2, #s.runtime.sentActions)
    assert.are.same({ action = "shop", open = false }, s.runtime.sentActions[2])

    s.panel:open_ammo_shop()
    assert.are.equal(3, #s.runtime.sentActions)
    assert.are.same({ action = "shop", open = true }, s.runtime.sentActions[3])
    s.apply_snapshot({ snapshotVersion = 4, combat = { hp = 500, death = nil } })
    assert.are.equal(4, #s.runtime.sentActions)
    assert.are.same({ action = "shop", open = false }, s.runtime.sentActions[4])
  end)

  it("系统购买窗与配件商店重叠时只在最后关闭的一层恢复倒计时", function()
    local s = make_scene()
    local catalog = require("common.m0.catalog")
    local business = catalog.BUSINESS_IDS.AUTO_AIM
    local show = require("common.m0.protocol").build_shop_open_panel_result({
      entryId = "entry-1", businessId = business, rawId = "panel", allowed = true,
    })
    s.apply_snapshot({})
    s.panel.commodityService = { ShowGoodsPurchasePanel = function() end }
    s.panel:handle_server_message(s.runtime, show)
    assert.are.equal(0, #s.runtime.sentActions)
    s.apply_snapshot({ snapshotVersion = 2, hp = 0, death = { id = "d", reviveAt = 120 } })
    assert.are.same({ { action = "shop", open = true } }, s.runtime.sentActions)
    s.panel:open_ammo_shop()
    s.panel:notify_panel_cancelled(business)
    assert.are.equal(1, #s.runtime.sentActions)
    s.panel:close_ammo_shop()
    assert.are.same({ action = "shop", open = false }, s.runtime.sentActions[2])

    s.panel:handle_server_message(s.runtime, show)
    assert.are.same({ action = "shop", open = true }, s.runtime.sentActions[3])
    s.panel:notify_panel_cancelled(catalog.BUSINESS_IDS.DIAMOND_100)
    assert.are.equal(3, #s.runtime.sentActions)
    s.panel:notify_panel_cancelled(business)
    assert.are.same({ action = "shop", open = false }, s.runtime.sentActions[4])

    s.panel.commodityService = nil
    s.panel:handle_server_message(s.runtime, show)
    assert.are.equal(4, #s.runtime.sentActions)
    assert.is_false(s.panel:is_purchase_panel_open())
  end)

  it("限时购买窗到期自动返回，航行中恢复操作后阵亡不会误停", function()
    local s = make_scene()
    s.apply_snapshot({})
    local show = require("common.m0.protocol").build_shop_open_panel_result({
      entryId = "entry-1", businessId = require("common.m0.catalog").BUSINESS_IDS.AUTO_AIM,
      rawId = "panel", allowed = true, showTimeSeconds = 5,
    })
    s.panel.commodityService = { ShowGoodsPurchasePanel = function() end }
    s.panel:handle_server_message(s.runtime, show)
    s.hooks.onPlayInput(s.runtime)
    s.apply_snapshot({ snapshotVersion = 2, hp = 0, death = { id = "d", reviveAt = 120 } })
    assert.are.equal(0, #s.runtime.sentActions)
    s.panel:handle_server_message(s.runtime, show)
    assert.is_true(s.runtime.sentActions[1].open)
    s.runtime.elapsedSeconds = 5
    s.hooks.onHeartbeat(s.runtime, 5, 5)
    assert.is_false(s.runtime.sentActions[2].open)
    assert.is_false(s.panel:is_purchase_panel_open())
  end)

  it("死亡后从复活入口打开同一商店会发送 open=true，重进自动收起", function()
    local s = make_scene()
    s.apply_snapshot({
      combat = { hp = 0, death = { id = "d-2", reviveAt = 160 } },
    })
    assert.is_false(s.panel:is_ammo_shop_open())
    s.panel:open_ammo_shop()
    assert.is_true(s.panel:is_ammo_shop_open())
    assert.are.equal(1, #s.runtime.sentActions)
    assert.are.same({ action = "shop", open = true }, s.runtime.sentActions[1])

    s.apply_snapshot({ entryId = "entry-2", combat = { hp = 500, death = nil } })
    assert.is_false(s.panel:is_ammo_shop_open())
  end)

  it("阵亡时通过六个分类按钮浏览全部配件，按业务编号显示图标和发起购买", function()
    local s = make_scene({ icon_accessory_03 = "custom://exampleChain", icon_accessory_02 = "custmp://solid" })
    s.apply_snapshot({
      hp = 0, death = { id = "dead", reviveAt = 110 },
      growth = { level = 3, skills = { 10, 19, 1 }, balance = 13300 },
      combat = { equipment = { owned = { 6, 14, 20 } } },
    })
    s.panel:open_ammo_shop()
    for _, category in ipairs({
      { "ammo", 1, 5 }, { "sail", 6, 9 }, { "armor", 10, 13 },
      { "cannon", 14, 19 }, { "torpedo", 20, 24 }, { "ram", 25, 28 },
    }) do
      local tab = s.screen:FindFirstChild("ammo_shop_tab_" .. category[1], true)
      tab.OnClicked:Fire()
      local positions = s.panel:get_ammo_shop_positions()
      for id = 1, 28 do
        local visible = id >= category[2] and id <= category[3]
        local button = positions["buy_" .. id]
        assert.are.equal(visible, button.visible)
        if visible then
          assert.is_true(s.hooks.isWeaponInputBlocked(vec(button.uiX, button.uiY)))
          local icon = s.screen:FindFirstChild("ammo_shop_icon_" .. id, true)
          assert.is_false(icon.TouchEnabled)
          assert.is_truthy(icon.Image)
        end
      end
    end
    assert.are.equal("official://image/14155", s.screen:FindFirstChild("ammo_shop_icon_2", true).Image)
    assert.are.equal("custom://exampleChain", s.screen:FindFirstChild("ammo_shop_icon_3", true).Image)
    s.screen:FindFirstChild("ammo_shop_buy_28", true).OnClicked:Fire()
    assert.are.same({ action = "shop", open = true }, s.runtime.sentActions[1])
    assert.are.same({ action = "purchase_equipment", itemId = 28 }, s.runtime.sentActions[2])
  end)

  it("按快照展示前桅购买、停用与恢复，火炮直购显示缺失前置的差价", function()
    local s = make_scene()
    local owned = { 6, 14, 20 }
    local function refresh(level, skills, balance)
      s.apply_snapshot({
        growth = { level = level, skills = skills, balance = balance },
        combat = { equipment = { owned = owned } },
      })
    end
    refresh(2, { 10, 19 }, 320)
    s.panel:open_ammo_shop()
    assert.are.equal("custom://0h956eH2XvysX804N", s.screen:FindFirstChild("ammo_shop_icon_3", true).Image)
    s.screen:FindFirstChild("ammo_shop_tab_cannon", true).OnClicked:Fire()
    local items = s.panel.ammoShopWidgets.items
    assert.are.equal("48磅炮  8070万贝里", items[19].label.Text)
    assert.matches("补齐12磅炮、18磅炮、24磅炮、32磅炮", items[19].detailLabel.Text, 1, true)
    s.screen:FindFirstChild("ammo_shop_tab_sail", true).OnClicked:Fire()
    assert.are.equal("次桅横帆  4300万贝里", items[9].label.Text)
    assert.matches("补齐前桅横帆、后桅三角帆", items[9].detailLabel.Text, 1, true)
    assert.are.equal("需6阶舰体", items[9].statusLabel.Text)
    assert.is_true(items[7].buyButton.Disabled)
    assert.are.equal("需2阶舰体", items[7].statusLabel.Text)
    refresh(3, { 10, 19, 27 }, 320)
    assert.are.equal("前桅横帆  300万贝里", items[7].label.Text)
    assert.is_false(items[7].buyButton.Disabled)
    items[7].buyButton.OnClicked:Fire()
    assert.are.same({ action = "purchase_equipment", itemId = 7 }, s.runtime.sentActions[1])
    assert.are.equal("核对中", items[7].statusLabel.Text)
    s.hooks.onWeaponReceipt(s.runtime, {
      action = "purchase_equipment", accepted = true, operationId = "op-1", snapshotVersion = 2,
    })
    owned = { 6, 7, 14, 20 }
    refresh(3, { 10, 19, 27 }, 20)
    assert.are.equal("已生效", items[7].statusLabel.Text)
    assert.matches("购买成功", s.panel.ammoShopWidgets.statusLabel.Text, 1, true)
    s.panel:close_ammo_shop()
    refresh(2, { 10, 19 }, 20)
    s.panel:open_ammo_shop()
    assert.is_nil(s.panel.ammoShopWidgets.statusLabel.Text:find("购买成功", 1, true))
    assert.are.equal("已停用", items[7].statusLabel.Text)
    assert.matches("需2阶舰体", items[7].detailLabel.Text, 1, true)
    assert.are.equal("已持有", items[7].buyButton.ButtonText)
    assert.is_true(items[7].buyButton.Disabled)
    owned = { 6, 7, 14, 15, 16, 20 }
    refresh(3, { 10, 19, 27 }, 7800)
    assert.are.equal("已生效", items[7].statusLabel.Text)
    s.screen:FindFirstChild("ammo_shop_tab_cannon", true).OnClicked:Fire()
    assert.are.equal("48磅炮  7800万贝里", items[19].label.Text)
    assert.matches("补齐24磅炮、32磅炮", items[19].detailLabel.Text, 1, true)
    assert.are.equal("已替换", items[15].statusLabel.Text)
    assert.are.equal("已生效", items[16].statusLabel.Text)
    items[19].buyButton.OnClicked:Fire()
    assert.are.same({ action = "purchase_equipment", itemId = 19 }, s.runtime.sentActions[2])
  end)

  it("按 2/1/3/4/5 渲染余额不足、购买核对、到账、手动切弹与重进恢复", function()
    local s = make_scene()
    s.apply_snapshot({ balance = 99 })
    s.panel:open_ammo_shop()
    local w = s.panel.ammoShopWidgets
    assert.are.equal("实心弹  100万贝里", w.items[2].label.Text)
    assert.are.equal("霰弹  0万贝里", w.items[1].label.Text)
    assert.are.equal("余额不足", w.items[2].statusLabel.Text)
    assert.is_false(w.items[2].buyButton.Disabled)
    assert.is_true(w.items[2].switchButton.Disabled)
    assert.is_false(w.items[3].buyButton.Disabled)
    assert.are.equal("余额不足", w.items[3].statusLabel.Text)
    assert.are.equal("当前装配", w.items[1].statusLabel.Text)
    assert.matches("99", w.headerLabel.Text, 1, true)

    w.items[2].buyButton.OnClicked:Fire()
    assert.are.equal(1, #s.runtime.sentActions)
    assert.are.same({ action = "purchase_ammo", ammoId = 2 }, s.runtime.sentActions[1])
    assert.is_true(w.items[2].buyButton.Disabled)
    assert.is_false(w.items[2].buyButton.TouchEnabled)
    assert.are.equal("核对中", w.items[2].statusLabel.Text)

    s.hooks.onWeaponReceipt(s.runtime, {
      action = "purchase_ammo", accepted = false, reason = "insufficient_beri", operationId = "op-1",
    })
    assert.is_false(w.items[2].buyButton.Disabled)
    assert.is_true(w.items[2].buyButton.TouchEnabled)
    assert.are.equal("余额不足", s.panel.ammoShopState.notice.text)
    assert.are.equal("余额不足", w.items[2].statusLabel.Text)
    assert.are.equal(1, #s.base.baseReceipts)

    s.apply_snapshot({ balance = 300, snapshotVersion = 2 })
    assert.are.equal("可购买", w.items[2].statusLabel.Text)
    assert.is_nil(w.statusLabel.Text:find("余额不足", 1, true))
    w.items[2].buyButton.OnClicked:Fire()
    assert.are.equal(2, #s.runtime.sentActions)
    s.hooks.onWeaponReceipt(s.runtime, {
      action = "purchase_ammo", accepted = true, ammoId = 2, operationId = "op-2", snapshotVersion = 3,
    })
    assert.are.equal(2, s.panel:get_confirmed_purchase().ammoId)
    assert.is_nil(s.panel:get_ammo_shop_state().ownedSet[2])
    assert.are.equal("核对中", w.items[2].statusLabel.Text)

    s.apply_snapshot({
      balance = 200, ownedAmmo = { 1, 2 }, ammoId = 1, snapshotVersion = 3,
    })
    assert.is_true(w.items[2].buyButton.Disabled)
    assert.are.equal("已持有", w.items[2].buyButton.ButtonText)
    assert.are.equal("已持有", w.items[2].statusLabel.Text)
    assert.is_false(w.items[2].switchButton.Disabled)
    assert.is_true(w.items[2].switchButton.TouchEnabled)
    assert.matches("200", w.headerLabel.Text, 1, true)

    w.items[2].switchButton.OnClicked:Fire()
    assert.are.same({ action = "select_ammo", ammoId = 2 }, s.runtime.sentActions[#s.runtime.sentActions])
    assert.is_true(w.items[2].switchButton.Disabled)
    s.hooks.onWeaponReceipt(s.runtime, {
      action = "select_ammo", accepted = true, ammoId = 2, operationId = "op-3",
    })
    s.apply_snapshot({
      balance = 200, ownedAmmo = { 1, 2 }, ammoId = 2, snapshotVersion = 4,
    })
    assert.are.equal("当前装配", w.items[2].statusLabel.Text)
    assert.are.equal(1, w.statusLabel.Text:find("当前：实心弹", 1, true))

    s.apply_snapshot({
      entryId = "entry-9", balance = 88, ownedAmmo = { 1 }, ammoId = 1, snapshotVersion = 5,
    })
    assert.are.equal(88, s.panel:get_ammo_shop_state().balance)
    assert.are.equal("余额不足", w.items[2].statusLabel.Text)
    assert.is_nil(s.panel:get_confirmed_purchase())
  end)

  it("处理迟到回复、超时与发送被阻，恢复后仍可继续交易", function()
    local s = make_scene()
    s.apply_snapshot({ balance = 500 })
    s.panel:open_ammo_shop()
    local w = s.panel.ammoShopWidgets

    s.runtime.blockNextSend = true
    local blocked = s.panel:request_purchase_ammo(2)
    assert.is_false(blocked.sent)
    assert.is_nil(s.panel.ammoShopState.pendingPurchase)
    assert.are.equal("战斗会话未激活", s.panel.ammoShopState.notice.text)

    assert.is_true(s.panel:request_purchase_ammo(2).sent)
    s.hooks.onWeaponTimeout(s.runtime, "op-1")
    assert.is_nil(s.panel.ammoShopState.pendingPurchase)
    assert.are.equal("操作超时，请重试", s.panel.ammoShopState.notice.text)

    assert.is_true(s.panel:request_purchase_ammo(2).sent)
    local currentOp = s.panel.ammoShopState.pendingPurchase.operationId
    s.hooks.onWeaponReceipt(s.runtime, {
      action = "purchase_ammo", accepted = false, reason = "insufficient_beri", operationId = "op-1",
    })
    assert.are.equal(currentOp, s.panel.ammoShopState.pendingPurchase.operationId)
    assert.are.equal("核对中", w.items[2].statusLabel.Text)

    s.hooks.onWeaponReceipt(s.runtime, {
      action = "purchase_ammo", accepted = true, ammoId = 2, operationId = currentOp,
    })
    s.apply_snapshot({ balance = 400, ownedAmmo = { 1, 2 } })
    s.hooks.onWeaponReceipt(s.runtime, {
      action = "purchase_ammo", accepted = false, reason = "already_owned", operationId = "op-1",
    })
    assert.are.equal("购买成功：实心弹", s.panel.ammoShopState.notice.text)
  end)

  it("商店命中区域与按钮触摸不穿透为武器开火，关闭后恢复区域", function()
    local s = make_scene()
    s.apply_snapshot({ balance = 300 })
    s.panel:open_ammo_shop()
    local positions = s.panel:get_ammo_shop_positions()
    local buyPos = positions.buy_2
    assert.is_not_nil(buyPos)
    assert.is_true(buyPos.visible)
    assert.is_true(type(buyPos.px) == "number" and type(buyPos.py) == "number")
    assert.is_true(s.hooks.isWeaponInputBlocked({ x = buyPos.uiX, y = buyPos.uiY }))

    local beforeInterrupt = s.base.interrupted
    s.panel.ammoShopWidgets.items[2].buyButton.OnTouchBegan:Fire({ TouchID = 1 })
    s.panel.ammoShopWidgets.items[2].buyButton.OnClicked:Fire()
    assert.is_true(s.base.interrupted > beforeInterrupt)
    assert.are.equal(0, #s.runtime.weaponIntents)

    s.panel.ammoShopWidgets.closeButton.OnClicked:Fire()
    assert.is_false(s.panel:is_ammo_shop_open())
    assert.is_false(s.hooks.isWeaponInputBlocked({ x = buyPos.uiX, y = buyPos.uiY }))
    assert.are.equal(0, #s.runtime.weaponIntents)
  end)
end)
