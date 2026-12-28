-- 离线商品与平台回调测试夹具：仅用于 tests/ 演练模拟购买、平台回调、持有查询、查询失败与取消购买。
-- 绝不放入 server/、client/ 或 common/ 生产代码。
local catalog = require("common.core.catalog")

local commodity_fixture = {}

local function deep_copy(value)
  if type(value) ~= "table" then
    return value
  end
  local copy = {}
  for k, v in pairs(value) do
    copy[deep_copy(k)] = deep_copy(v)
  end
  return copy
end

function commodity_fixture.build_default_bindings()
  return {
    auto_aim = {
      rawId = "raw_auto_aim_001",
      productId = "prod_auto_aim_001",
      commodityId = 10001,
      commodityInfos = {
        { commodityId = 10001, commodityNum = 1 },
      },
    },
    diamond_100 = {
      rawId = "raw_diamond_100_001",
      productId = "prod_diamond_100_001",
      commodityId = 10002,
      commodityInfos = {
        { commodityId = 10002, commodityNum = 1 },
      },
    },
  }
end

function commodity_fixture.build_default_runtime_goods()
  return {
    raw_auto_aim_001 = {
      RawId = "raw_auto_aim_001",
      ProductId = "prod_auto_aim_001",
      Name = "自动瞄准",
      Price = { [catalog.CURRENCY_TYPES.GOLD] = 20 },
      CommodityInfos = { { CommodityId = 10001, CommodityNum = 1 } },
      Visible = true,
      ShowInMall = true,
      IsForSale = true,
      Status = catalog.GOODS_STATUS.Normal,
      PurchaseLimit = 1,
      BatchLimit = 1,
    },
    raw_diamond_100_001 = {
      RawId = "raw_diamond_100_001",
      ProductId = "prod_diamond_100_001",
      Name = "100 钻石",
      Price = { [catalog.CURRENCY_TYPES.GALLERY] = 100 },
      CommodityInfos = { { CommodityId = 10002, CommodityNum = 1 } },
      Visible = true,
      ShowInMall = true,
      IsForSale = true,
      Status = catalog.GOODS_STATUS.Normal,
      PurchaseLimit = 5,
      BatchLimit = 1,
    },
  }
end

function commodity_fixture.shop_catalog()
  local bindings = commodity_fixture.build_default_bindings()
  local goods = commodity_fixture.build_default_runtime_goods()
  for index, id in ipairs(catalog.ORDERED_BUSINESS_IDS) do
    if not bindings[id] then
      local item = catalog.get_default_item(id)
      local rawId = "fixture_" .. id
      local commodityId = 10000 + index
      bindings[id] = { rawId = rawId, commodityId = commodityId }
      goods[rawId] = {
        RawId = rawId, Price = { [item.currencyCode] = item.price },
        CommodityInfos = { { CommodityId = commodityId, CommodityNum = 1 } },
        Visible = true, ShowInMall = true, IsForSale = true, Status = catalog.GOODS_STATUS.Normal,
        PurchaseLimit = item.permanentLimit, BatchLimit = 1,
      }
    end
  end
  return bindings, goods
end

function commodity_fixture.new(config)
  local cfg = type(config) == "table" and config or {}
  local fixture = {
    runtimeGoods = deep_copy(cfg.runtimeGoods or commodity_fixture.build_default_runtime_goods()),
    inventoryByAccount = {},
    platformPurchaseCountsByAccount = {},
    queryFaultsByAccount = {},
    purchaseListeners = {},
    obtainListeners = {},
    panelHistory = {},
  }

  local function ensure_account(accountKey)
    if not fixture.inventoryByAccount[accountKey] then
      fixture.inventoryByAccount[accountKey] = {}
    end
    return fixture.inventoryByAccount[accountKey]
  end

  local function ensure_platform_purchases(accountKey)
    if not fixture.platformPurchaseCountsByAccount[accountKey] then
      fixture.platformPurchaseCountsByAccount[accountKey] = {}
    end
    return fixture.platformPurchaseCountsByAccount[accountKey]
  end

  local function find_goods_limit(goodsId)
    if type(goodsId) ~= "string" then
      return 0
    end
    local info = fixture.runtimeGoods[goodsId]
    if type(info) == "table" and type(info.PurchaseLimit) == "number" then
      return info.PurchaseLimit
    end
    return 0
  end

  local function pop_fault(accountKey, commodityId)
    local acct = fixture.queryFaultsByAccount[accountKey]
    if not acct then
      return nil
    end
    local key = tostring(commodityId)
    local queue = acct[key] or acct["*"]
    if not queue or #queue == 0 then
      return nil
    end
    return table.remove(queue, 1)
  end

  function fixture:get_goods()
    return deep_copy(self.runtimeGoods)
  end

  function fixture:connect_purchase_completed(fn)
    self.purchaseListeners[#self.purchaseListeners + 1] = fn
    return {
      Disconnect = function()
        for i = #self.purchaseListeners, 1, -1 do
          if self.purchaseListeners[i] == fn then
            table.remove(self.purchaseListeners, i)
          end
        end
      end,
    }
  end

  function fixture:connect_commodity_obtain(fn)
    self.obtainListeners[#self.obtainListeners + 1] = fn
    return {
      Disconnect = function()
        for i = #self.obtainListeners, 1, -1 do
          if self.obtainListeners[i] == fn then
            table.remove(self.obtainListeners, i)
          end
        end
      end,
    }
  end

  function fixture:set_commodity_count(accountKey, commodityId, count)
    local inv = ensure_account(accountKey)
    inv[commodityId] = count
  end

  function fixture:queue_query_fault(accountKey, commodityId, errMessage)
    self.queryFaultsByAccount[accountKey] = self.queryFaultsByAccount[accountKey] or {}
    local key = commodityId ~= nil and tostring(commodityId) or "*"
    self.queryFaultsByAccount[accountKey][key] = self.queryFaultsByAccount[accountKey][key] or {}
    local list = self.queryFaultsByAccount[accountKey][key]
    list[#list + 1] = errMessage or "platform_query_timeout"
  end

  function fixture:query_account_commodity(accountKey, commodityId, isSimulated)
    local fault = pop_fault(accountKey, commodityId)
    if fault then
      return {
        ok = false,
        hasCommodity = nil,
        count = nil,
        error = fault,
        isSimulated = isSimulated == true,
      }
    end
    local inv = ensure_account(accountKey)
    local count = inv[commodityId] or 0
    return {
      ok = true,
      hasCommodity = count > 0,
      count = count,
      countSemantics = "monotonic_cumulative",
      error = nil,
      isSimulated = isSimulated == true,
    }
  end

  function fixture:get_platform_purchase_count(accountKey, goodsId)
    local counts = ensure_platform_purchases(accountKey)
    return counts[goodsId] or 0
  end

  function fixture:simulate_purchase(accountKey, opts)
    assert(type(opts) == "table", "opts required")
    local commodityId = opts.commodityId
    local delta = opts.delta or 1
    local goodsId = opts.goodsId
    local goodsNum = opts.goodsNum or 1
    local isBringInto = opts.isBringInto == true
    local inv = ensure_account(accountKey)
    local countBefore = inv[commodityId] or 0

    if opts.enforcePlatformLimit == true then
      local limit = find_goods_limit(goodsId)
      local purchased = self:get_platform_purchase_count(accountKey, goodsId)
      if limit > 0 and (purchased + goodsNum) > limit then
        return {
          allowed = false,
          reason = "platform_purchase_limit_reached",
          purchasedCount = purchased,
          permanentLimit = limit,
          countBefore = countBefore,
          countAfter = countBefore,
        }
      end
      local counts = ensure_platform_purchases(accountKey)
      counts[goodsId] = purchased + goodsNum
    end

    local countAfter = countBefore
    if opts.updateInventory ~= false then
      countAfter = countBefore + delta
      inv[commodityId] = countAfter
    end

    if opts.firePurchaseCompleted ~= false then
      for _, listener in ipairs(self.purchaseListeners) do
        listener(goodsId, goodsNum, accountKey)
      end
    end
    if opts.fireCommodityObtain ~= false then
      for _, listener in ipairs(self.obtainListeners) do
        listener(commodityId, goodsNum, accountKey, isBringInto)
      end
    end
    return {
      allowed = true,
      countBefore = countBefore,
      countAfter = countAfter,
    }
  end

  function fixture:simulate_open_and_cancel_panel(accountKey, rawId)
    self.panelHistory[#self.panelHistory + 1] = {
      accountKey = accountKey,
      rawId = rawId,
      outcome = "cancelled",
    }
    -- 取消购买不改动平台库存，也不触发任何平台成交回调。
    return {
      opened = true,
      cancelled = true,
      rawId = rawId,
    }
  end

  function fixture:snapshot_inventory(accountKey)
    return deep_copy(ensure_account(accountKey))
  end

  return fixture
end

return commodity_fixture
