local catalog = require("common.core.catalog")
local commerce_catalog = require("common.domain.commerce_catalog")
local protocol = require("common.protocol.protocol")
local shop_view = require("client.rules.shop_view")
local commodity_fixture = require("tests.support.commodity_fixture")
local datastore_fixture = require("tests.support.datastore_fixture")
local runtime_fixture = require("tests.support.combat_runtime_fixture")
local signal = require("tests.support.ordered_signal")

local ENVIRONMENT = "offline_commodity"
local originalBindings = catalog.ENVIRONMENT_BINDINGS[ENVIRONMENT]
local defaults = require("common.domain.commerce_bindings")

local function start_shop(goods, ...)
  local tasks = {}
  local platform = commodity_fixture.new({ runtimeGoods = goods })
  local service = {
    GetGoods = function() return platform:get_goods() end,
    HasCommodity = function(_, player, commodityId)
      return platform:query_account_commodity(player.UserId, commodityId, true).hasCommodity
    end,
    GetCommodityCount = function(_, player, commodityId)
      return platform:query_account_commodity(player.UserId, commodityId, true).count
    end,
    CommodityObtain = signal(),
    GoodsPurchaseCompleted = signal(),
  }
  local services = {
    Task = { Spawn = function(_, fn) tasks[#tasks + 1] = fn end },
    World = { GetServerTime = function() return 5 end },
    RunService = { IsStudio = function() return true end },
    CommodityService = service,
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      GenerateGUID = function() return "offline-owner" end,
    },
    print = function() end,
  }, { __index = _G })
  local boot_context = assert(loadfile("server/host/boot_context.lua", "t", env))()
  env.require = function(name)
    if name == "server.host.boot_context" then return boot_context end
    return require(name)
  end
  local datastore_bridge = assert(loadfile("server/host/datastore_bridge.lua", "t", env))()
  local commodity_bridge = assert(loadfile("server/host/commodity_bridge.lua", "t", env))()
  local profileBridge = datastore_bridge.new({
    storage = datastore_fixture.new():open_handle("shop", "test", "world"),
    environment = ENVIRONMENT,
  })
  local bridge = commodity_bridge.new(profileBridge, ...)
  local hooks = commodity_bridge.compose_runtime_hooks(bridge, datastore_bridge.create_runtime_hooks(profileBridge))
  local bus = runtime_fixture.start(hooks)
  function bus:drain()
    while #tasks > 0 do table.remove(tasks, 1)() end
  end
  bus:drain()
  local lease = assert(profileBridge.store:get_active_lease(bus.player.UserId))
  local state = bridge:push_shop_state(bus.server, lease.accountKey, lease.entryId)
  assert.is_true(protocol.validate_shop_state_sync(state))
  assert.are.equal(24, #state.items)
  local items = {}
  for _, item in ipairs(state.items) do
    assert.is_nil(items[item.businessId])
    items[item.businessId] = item
  end
  return items, bridge, bus, platform, service
end

describe("M3 商品桥", function()
  after_each(function()
    catalog.ENVIRONMENT_BINDINGS[ENVIRONMENT] = originalBindings
  end)

  it("编辑器草稿的 24 组双编号仅在同环境缺省生效，保留真实的单件关联", function()
    local _, bridge = start_shop({}, { environment = "studio_test" })
    assert.is_true(commerce_catalog.validate_unique_bindings(bridge.envCatalog).ok)
    for _, id in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
      local registered = assert(defaults.studio_test[id], id)
      local actual = bridge.envCatalog.items[id]
      assert.is_string(registered.rawId)
      assert.is_true(#registered.rawId > 0)
      assert.is_true(registered.commodityId > 0)
      assert.are.equal(registered.rawId, actual.rawId)
      assert.are.equal(registered.commodityId, actual.commodityId)
      assert.are.same({ { commodityId = registered.commodityId, commodityNum = 1 } }, registered.commodityInfos)
      assert.are.same(registered.commodityInfos, actual.commodityInfos)
      assert.is_nil(actual.productId)
      assert.is_true(actual.visible)
      assert.are.equal(0, actual.purchaseLimitType)
    end
    for _, environment in ipairs({ "server_test", "production" }) do
      local _, isolated = start_shop({}, { environment = environment })
      for _, id in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
        assert.is_nil(isolated.envCatalog.items[id].rawId, id)
        assert.is_nil(isolated.envCatalog.items[id].commodityId, id)
      end
    end
  end)

  it("显式传空表或局部登记表时，商品桥不补入同环境草稿", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    local partial = start_shop(goods, { environment = "studio_test", catalogBindings = { skin_01 = bindings.skin_01 } })
    assert.is_true(partial.skin_01.canOpenPanel)
    assert.is_nil(partial.berry_50.rawId)
    local empty = start_shop(goods, { environment = "studio_test", catalogBindings = {} })
    assert.is_nil(empty.skin_01.rawId)
    assert.is_false(empty.skin_01.canOpenPanel)
  end)

  it("默认构造按主档环境逐项核实 24 个业务编号与购买窗口", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    catalog.ENVIRONMENT_BINDINGS[ENVIRONMENT] = bindings
    local items, bridge = start_shop(goods)

    assert.are.equal(150, bridge.envCatalog.items.diamond_3000.listPrice)
    for _, id in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
      local target = assert(commerce_catalog.resolve_delivery_target(bridge.envCatalog, bindings[id]))
      assert.are.equal(id, target.businessId)
      local item = assert(items[id], id)
      assert.are.equal(bindings[id].rawId, item.rawId, id)
      assert.is_true(item.catalogValid, id)
      assert.is_true(item.canOpenPanel, id)
      assert.are.equal(goods[item.rawId].PurchaseLimit, item.permanentLimit, id)
    end
  end)

  it("Studio 待审核的 24 件商品可预览，商店开窗预检返回原商品号", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    for _, info in pairs(goods) do
      info.Status = catalog.GOODS_STATUS.Pending
    end
    local items, _, bus = start_shop(goods, { environment = "studio_test", catalogBindings = bindings })
    for _, id in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
      assert.is_true(items[id].canOpenPanel, id)
    end

    local view = shop_view.new()
    shop_view.apply_shop_state_sync(view, bus.received[#bus.received])
    local request = shop_view.request_open_panel(view, "berry_50", bus.client.syncState)
    assert.are.equal("send_open_panel_request", request.action)
    bus.remote:FireServer(request.message)
    local result = shop_view.handle_open_panel_result(view, bus.received[#bus.received])
    assert.are.equal("show_purchase_panel", result.action)
    assert.are.equal(bindings.berry_50.rawId, result.rawId)
  end)

  it("同环境保留旧商品与局部覆盖，缺失项和未登记环境均禁止开窗", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    catalog.ENVIRONMENT_BINDINGS[ENVIRONMENT] = commodity_fixture.build_default_bindings()
    bindings.starter_pack.commodityInfos = { { commodityId = bindings.starter_pack.commodityId, commodityNum = 1 } }
    bindings.ship_pack.commodityInfos = {}
    local items = start_shop(goods, {
      catalogBindings = {
        diamond_100 = { rawId = "" }, starter_pack = bindings.starter_pack, ship_pack = bindings.ship_pack,
      },
    })
    assert.is_true(items.auto_aim.canOpenPanel)
    assert.is_true(items.starter_pack.canOpenPanel)
    assert.is_false(items.ship_pack.canOpenPanel)
    assert.is_false(items.diamond_100.catalogValid)
    assert.is_false(items.berry_50.canOpenPanel)

    local unbound = start_shop(goods, { environment = "offline_unbound" })
    for _, id in ipairs(commerce_catalog.ORDERED_BUSINESS_IDS) do
      assert.is_nil(unbound[id].rawId, id)
      assert.is_false(unbound[id].canOpenPanel, id)
    end
  end)

  it("隔离档 24 项各核实一份，倒序逐项重查维持同一份权益与余额", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    catalog.ENVIRONMENT_BINDINGS[ENVIRONMENT] = bindings
    local _, bridge, bus, platform = start_shop(goods)
    local bot = bus.server:register_bot({ accountKey = "shop-bot", requiresRecovery = true }).session
    local ids = commerce_catalog.ORDERED_BUSINESS_IDS
    for _, id in ipairs(ids) do
      platform:set_commodity_count(bot.accountKey, bindings[id].commodityId, 1)
    end
    bridge:set_bot_platform_provider(function(accountKey, commodityId)
      return platform:query_account_commodity(accountKey, commodityId, true)
    end)
    bridge.profileBridge:start_recovery(bus.server, nil, bot)
    bus:drain()

    local function verify_grants()
      local profile = bridge.profileBridge.store:get_active_lease(bot.accountKey).profile
      assert.are.equal(3000, profile.wallet.beriBalance)
      assert.are.equal(12100, profile.wallet.diamondBalance)
      assert.is_true(profile.entitlements.autoAimOwned)
      assert.is_true(profile.entitlements.packs.starter_pack.granted)
      assert.is_true(profile.entitlements.packs.ship_pack.granted)
      assert.are.equal(1, profile.reviveCounts.revive_now)
      assert.are.equal(1, profile.reviveCounts.revive_safe)
      for _, id in ipairs(commerce_catalog.ORDERED_SKIN_IDS) do
        assert.is_true(profile.entitlements.skins[id].gold, id)
      end
      for _, id in ipairs(ids) do
        assert.are.equal(1, profile.entitlements.creditedCounts[id], id)
      end
      return profile.revision
    end

    local revision = verify_grants()
    for index = #ids, 1, -1 do
      local request = protocol.build_shop_reconcile_request({
        entryId = bot.entryId, connectionEpoch = bot.connectionEpoch, businessId = ids[index],
      })
      assert.is_true(bridge:handle_client_message(bus.server, bot, request))
    end
    bus:drain()
    local checked = {}
    for _, record in ipairs(bridge.ledger:get_audit_log()) do
      if record.isSimulated then
        checked[#checked + 1] = { record.businessId, record.commodityId }
      end
    end
    assert.are.equal(48, #checked)
    for index, id in ipairs(ids) do
      local expected = { id, bindings[id].commodityId }
      assert.are.same(expected, checked[index])
      assert.are.same(expected, checked[#checked - index + 1])
    end
    assert.are.equal(revision, verify_grants())
  end)

  it("同价商品共用商品号或道具号时双向隔离，其他商品仍可购买", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    bindings.skin_02.rawId = bindings.skin_01.rawId
    bindings.skin_07.commodityId = bindings.skin_06.commodityId
    local items, bridge = start_shop(goods, { catalogBindings = bindings })

    for _, id in ipairs({ "skin_01", "skin_02", "skin_06", "skin_07" }) do
      assert.is_false(items[id].catalogValid, id)
      assert.is_false(items[id].canOpenPanel, id)
    end
    assert.is_true(items.skin_03.canOpenPanel)
    assert.is_true(items.skin_08.canOpenPanel)
    local records = bridge.ledger:get_audit_log()
    assert.are.equal(20, #records)
    for _, record in ipairs(records) do
      assert.are_not.equal(bindings.skin_01.commodityId, record.commodityId)
      assert.are_not.equal(bindings.skin_02.commodityId, record.commodityId)
      assert.are_not.equal(bindings.skin_06.commodityId, record.commodityId)
    end
  end)

  it("同价商品的正式号与另一商品的草稿号重合时，购买通知无法唯一归属", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    bindings.revive_now.productId = bindings.diamond_100.rawId
    goods[bindings.revive_now.rawId].ProductId = bindings.diamond_100.rawId
    local items, bridge, bus, _, service = start_shop(goods, { catalogBindings = bindings })
    assert.is_false(items.revive_now.canOpenPanel)
    assert.is_false(items.diamond_100.canOpenPanel)
    assert.is_true(items.diamond_200.canOpenPanel)
    service.GoodsPurchaseCompleted:emit(bindings.diamond_100.rawId, 1, bus.player)
    bus:drain()
    local profile = bridge.profileBridge.store:get_active_lease(bus.player.UserId).profile
    assert.are.same({}, profile.entitlements.pendingVerifications)
  end)

  it("每份只能绑定自身的一件道具，同价错配不能截获另一款皮肤的持有通知", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    local wrong, right = bindings.skin_04, bindings.skin_05
    wrong.commodityInfos = { { commodityId = right.commodityId, commodityNum = 1 } }
    goods[wrong.rawId].CommodityInfos = goods[right.rawId].CommodityInfos
    local doubled = bindings.skin_07
    doubled.commodityInfos = { { commodityId = doubled.commodityId, commodityNum = 2 } }
    goods[doubled.rawId].CommodityInfos[1].CommodityNum = 2
    local items, bridge, bus, platform, service = start_shop(goods, { catalogBindings = bindings })
    assert.is_false(items.skin_04.canOpenPanel)
    assert.is_false(items.skin_07.canOpenPanel)
    assert.is_true(items.skin_05.canOpenPanel)

    platform:set_commodity_count(bus.player.UserId, right.commodityId, 1)
    service.CommodityObtain:emit(right.commodityId, 1, bus.player, false)
    bus:drain()
    local profile = bridge.profileBridge.store:get_active_lease(bus.player.UserId).profile
    assert.is_true(profile.entitlements.skins.skin_05.gold)
    assert.is_nil(profile.entitlements.skins.skin_04)
  end)

  it("玩家数量包只有当前库存，购买与携带通知重放只留一笔待核对", function()
    local bindings, goods = commodity_fixture.shop_catalog()
    catalog.ENVIRONMENT_BINDINGS[ENVIRONMENT] = bindings
    local _, bridge, bus, platform, service = start_shop(goods)
    local pack = bindings.diamond_3000
    platform:set_commodity_count(bus.player.UserId, pack.commodityId, 1)
    for _ = 1, 2 do
      service.GoodsPurchaseCompleted:emit(pack.rawId, 1, bus.player)
      service.CommodityObtain:emit(pack.commodityId, 1, bus.player, true)
      bus:drain()
    end
    local profile = bridge.profileBridge.store:get_active_lease(bus.player.UserId).profile
    assert.are.equal(0, profile.wallet.diamondBalance)
    assert.are.equal(1, #profile.entitlements.pendingVerifications)
    assert.are.equal("diamond_3000", profile.entitlements.pendingVerifications[1].businessId)
  end)
end)
