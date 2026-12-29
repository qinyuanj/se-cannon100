-- 服务端商品目录与平台回调薄装配层（仅宿主胶水，不含模拟发货后门）。
-- 不变式：全服仅注册一次 GoodsPurchaseCompleted 与 CommodityObtain；
-- 回调与客户端上报只触发服务端查询核对；真实玩家严格走 CommodityService，机器人模拟返回值仅限 LOCAL_BOT。
local catalog = require("common.core.catalog")
local constants = require("common.core.constants")
local commerce_catalog = require("common.domain.commerce_catalog")
local commerce_bindings = require("common.domain.commerce_bindings")
local protocol = require("common.protocol.protocol")
local host_utils = require("server.host.host_utils")
local session_registry = require("server.rules.session_registry")
local profile_schema = require("server.rules.profile_schema")
local catalog_validator = require("server.rules.catalog_validator")
local entitlement_ledger = require("server.rules.entitlement_ledger")
local diamond_ledger = require("server.rules.diamond_ledger")

local commodity_bridge = {}
local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local safe_call = host_utils.safe_call
local server_now = host_utils.server_now
local disconnect_list = host_utils.disconnect_list

local function build_runtime_catalog(environment, bindings)
  local envCatalog = commerce_catalog.build_environment_catalog(environment, bindings)
  local ambiguous = {}
  for _, conflict in ipairs(commerce_catalog.validate_unique_bindings(envCatalog).conflicts) do
    ambiguous[conflict.firstBusinessId] = true
    ambiguous[conflict.duplicateBusinessId] = true
  end

  for _, id in ipairs(envCatalog.orderedIds) do
    local item = envCatalog.items[id]
    local infos = item.commodityInfos
    if ambiguous[id] or #infos ~= 1 or infos[1].commodityId ~= item.commodityId
      or infos[1].commodityNum ~= item.quantity then
      item = commerce_catalog.get_default_item(id)
      envCatalog.items[id] = item
    end
    -- #70 的目录按分类描述礼包，主档账本沿用 M2 的礼包标记与万贝里字段。
    item.pack = item.category == commerce_catalog.CATEGORIES.GIFT_PACK or nil
    item.beriPerUnit = item.berryPerUnit
  end
  return envCatalog
end

function commodity_bridge.new(profileBridge, config)
  assert(type(profileBridge) == "table" and type(profileBridge.store) == "table", "profileBridge with store required")
  local cfg = type(config) == "table" and config or {}
  local context = cfg.bootContext or profileBridge.bootContext
  local world = cfg.world or (context and context.world) or nil
  local okSvc, commodityService = pcall(function()
    if context and type(context.get_service) == "function" then
      return context:get_service("CommodityService")
    end
    return game:GetService("CommodityService")
  end)

  local isStudio
  if cfg.isStudio ~= nil then
    isStudio = cfg.isStudio == true
  else
    isStudio = context ~= nil and context.isStudio == true
  end
  local environment = cfg.environment
    or (profileBridge.isolation and profileBridge.isolation.environment)
    or (isStudio and "studio_test" or "server_test")

  local bindings = cfg.catalogBindings or commerce_bindings[environment]
  local envCatalog = build_runtime_catalog(environment, bindings)
  local ledger = entitlement_ledger.new({
    envCatalog = envCatalog,
    profileStore = profileBridge.store,
    handlers = cfg.handlers,
  })
  local diamondLedger = diamond_ledger.new({
    envCatalog = envCatalog,
    profileStore = profileBridge.store,
    entitlementLedger = ledger,
    defaultBasis = cfg.diamondDeliveryBasis,
  })
  local quantityHandler = diamondLedger:create_reconcile_handler()
  for _, id in ipairs(envCatalog.orderedIds) do
    if envCatalog.items[id].consumptionMode == catalog.CONSUMPTION_MODES.AMOUNT
      and not (cfg.handlers and cfg.handlers[id]) then
      ledger:register_reconcile_handler(id, quantityHandler)
    end
  end

  local bridge = {
    world = world,
    isStudio = isStudio,
    commodityService = okSvc and commodityService or nil,
    profileBridge = profileBridge,
    envCatalog = envCatalog,
    ledger = ledger,
    diamondLedger = diamondLedger,
    validatorOptions = {
      allowDraftStatus = cfg.allowDraftStatus == true or isStudio,
    },
    botPlatformProvider = nil,
    callbackConnections = {},
    shopSyncSeqByAccount = {},
  }
  return setmetatable(bridge, BridgeMethods)
end

function BridgeMethods:_now()
  return server_now(self.world)
end

function BridgeMethods:set_bot_platform_provider(providerFn)
  assert(providerFn == nil or type(providerFn) == "function", "bot provider must be function or nil")
  self.botPlatformProvider = providerFn
end

function BridgeMethods:register_reconcile_handler(businessId, handlerFn)
  self.ledger:register_reconcile_handler(businessId, handlerFn)
end

function BridgeMethods:read_runtime_goods()
  if not self.commodityService or type(self.commodityService.GetGoods) ~= "function" then
    return {}, "CommodityService unavailable"
  end
  local ok, goodsOrErr = pcall(self.commodityService.GetGoods, self.commodityService)
  if not ok or type(goodsOrErr) ~= "table" then
    return {}, tostring(goodsOrErr)
  end
  return goodsOrErr, nil
end

function BridgeMethods:cross_check_editor_snapshot(editorGoodsList, editorCommodityList)
  local runtimeGoods = self:read_runtime_goods()
  return catalog_validator.cross_check_editor_snapshot({
    envCatalog = self.envCatalog,
    runtimeGoods = runtimeGoods,
    editorGoodsList = editorGoodsList,
    editorCommodityList = editorCommodityList,
    options = self.validatorOptions,
  })
end

function BridgeMethods:_query_platform_commodity(player, accountKey, actorKind, item)
  if type(item) ~= "table" or type(item.commodityId) ~= "number" then
    return {
      ok = false,
      error = "missing_commodity_id_binding",
      isSimulated = false,
    }
  end

  if actorKind == constants.ACTOR_KINDS.LOCAL_BOT then
    if type(self.botPlatformProvider) == "function" then
      local okBot, botRes = pcall(self.botPlatformProvider, accountKey, item.commodityId, item.businessId)
      if not okBot or type(botRes) ~= "table" then
        return {
          ok = false,
          error = tostring(botRes or "bot_provider_failed"),
          isSimulated = true,
          providerKind = "local_bot_mock",
        }
      end
      return {
        ok = botRes.ok ~= false,
        hasCommodity = botRes.hasCommodity == true,
        count = tonumber(botRes.count) or 0,
        countSemantics = botRes.countSemantics or "mutable_inventory",
        error = botRes.error,
        isSimulated = true,
        providerKind = "local_bot_mock",
      }
    end
    return {
      ok = false,
      hasCommodity = false,
      count = 0,
      error = "bot_platform_provider_not_configured",
      isSimulated = true,
      providerKind = "local_bot_mock_unconfigured",
    }
  end

  if not player or not self.commodityService then
    return {
      ok = false,
      error = "commodity_service_or_player_unavailable",
      isSimulated = false,
    }
  end

  local okHas, hasOrErr = pcall(self.commodityService.HasCommodity, self.commodityService, player, item.commodityId)
  if not okHas then
    return {
      ok = false,
      error = "HasCommodity:" .. tostring(hasOrErr),
      isSimulated = false,
    }
  end

  local okCount, countOrErr = pcall(
    self.commodityService.GetCommodityCount,
    self.commodityService,
    player,
    item.commodityId
  )
  if not okCount then
    return {
      ok = false,
      error = "GetCommodityCount:" .. tostring(countOrErr),
      isSimulated = false,
    }
  end

  return {
    ok = true,
    hasCommodity = hasOrErr == true,
    count = tonumber(countOrErr) or 0,
    countSemantics = "mutable_inventory",
    isSimulated = false,
  }
end

function BridgeMethods:push_shop_state(runtimeInstance, accountKey, entryId, recoveryStatus, reconciling)
  if not runtimeInstance or type(runtimeInstance.send_message) ~= "function" then
    return nil
  end
  local runtimeGoods = self:read_runtime_goods()
  local seq = (self.shopSyncSeqByAccount[accountKey] or 0) + 1
  self.shopSyncSeqByAccount[accountKey] = seq

  local payload = self.ledger:build_account_shop_state({
    accountKey = accountKey,
    entryId = entryId,
    snapshotVersion = seq,
    recoveryStatus = recoveryStatus,
    reconciling = reconciling == true,
    runtimeGoods = runtimeGoods,
    options = self.validatorOptions,
  })
  local currentSession = runtimeInstance and runtimeInstance.registry
    and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
  if currentSession then
    if currentSession.entryId ~= entryId then return nil end
    payload.connectionEpoch = currentSession.connectionEpoch
  end
  runtimeInstance:send_message(accountKey, payload)
  return payload
end

local function active_connection(runtimeInstance, accountKey, entryId, epoch)
  local current = session_registry.get_session(runtimeInstance.registry, accountKey)
  if current and current.entryId == entryId and current.connectionEpoch == epoch
    and current.state == constants.SESSION_STATE.ACTIVE then return current end
end

local function publish_profile(runtime, session, profile)
  session_registry.update_progress_and_entitlements(
    runtime.registry, session.accountKey, profile.confirmedProgress, profile.entitlements
  )
  runtime:apply_profile(session, profile)
  runtime:send_snapshot(session.accountKey)
end

function BridgeMethods:_enqueue_reconcile(
  runtimeInstance, player, accountKey, entryId, businessId, trigger, isBringInto, expectedConnectionEpoch
)
  local store = self.profileBridge.store
  local guard = store:create_async_guard(accountKey, entryId)
  local session = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
  local actorKind = session and session.actorKind or constants.ACTOR_KINDS.PLAYER

  store:enqueue_account_task(accountKey, entryId, nil, function()
    local function stale_report()
      return expectedConnectionEpoch and not active_connection(runtimeInstance, accountKey, entryId, expectedConnectionEpoch)
    end
    if stale_report() or not store:verify_async_guard(guard, accountKey, entryId) then return end
    local targetIds = businessId and { businessId } or self.envCatalog.orderedIds
    local queryPlayer = runtimeInstance.playersByAccount and runtimeInstance.playersByAccount[accountKey] or player
    local queries = {}
    for _, id in ipairs(targetIds) do
      local item = catalog.find_by_business_id(self.envCatalog, id)
      if catalog.is_binding_ready_for_runtime(item) then
        queries[id] = self:_query_platform_commodity(queryPlayer, accountKey, actorKind, item)
        if stale_report() then return end
      end
    end

    local result
    if not businessId then
      result = self.ledger:reconcile_on_entry({
        accountKey = accountKey, entryId = entryId, trigger = trigger,
        queryByBusinessId = queries, nowSeconds = self:_now(),
      })
    elseif queries[businessId] then
      result = self.ledger:reconcile_business_item({
        accountKey = accountKey, entryId = entryId, businessId = businessId,
        trigger = trigger, isBringInto = isBringInto, platformQuery = queries[businessId], nowSeconds = self:_now(),
      })
    end

    local validGuard = store:verify_async_guard(guard, accountKey, entryId)
    local currentSession = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
    if validGuard and currentSession and currentSession.entryId == entryId
      and (expectedConnectionEpoch == nil or currentSession.connectionEpoch == expectedConnectionEpoch) then
      local profile = result and result.sessionProfileData
      local countField = catalog.REVIVE_COUNT_FIELDS[businessId]
      local death = currentSession.combat and currentSession.combat.death
      if countField and death and result and result.ok and result.profile
        and death[countField] ~= result.profile.reviveCounts[businessId] then
        profile = profile_schema.to_session_profile_data(result.profile)
      end
      if profile then publish_profile(runtimeInstance, currentSession, profile) end
      self:push_shop_state(runtimeInstance, accountKey, entryId, currentSession.recoveryStatus, false)
    end
  end)

  self.profileBridge:_pump_account_queue(accountKey)
end

function BridgeMethods:reconcile_on_entry(runtimeInstance, player, session)
  if not runtimeInstance or not session then return end
  self:push_shop_state(runtimeInstance, session.accountKey, session.entryId, session.recoveryStatus, true)
  self:_enqueue_reconcile(runtimeInstance, player, session.accountKey, session.entryId, nil, "EntryReconcile")
end

local function handle_notice(bridge, runtime, player, session, rec, trigger)
  if not rec.businessId then return end
  local accountKey = tostring(player.UserId)
  local lease = bridge.profileBridge.store:get_active_lease(accountKey)
  if not session or not lease or lease.entryId ~= session.entryId or lease.expiresAtSeconds <= bridge:_now() then
    bridge.profileBridge:_spawn(function()
      bridge.profileBridge:notify_holder(accountKey, {
        businessId = rec.businessId, trigger = trigger, isBringInto = rec.isBringInto,
      })
    end)
  elseif rec.action == "trigger_reconcile" then
    bridge:_enqueue_reconcile(runtime, player, accountKey, session.entryId, rec.businessId, trigger, rec.isBringInto)
  end
end

function BridgeMethods:register_platform_callbacks(runtimeInstance)
  self.ledger:register_platform_callbacks_once(function()
    local svc = self.commodityService
    if not svc then
      print("[se-cannon100] CommodityService unavailable; platform callbacks skipped")
      return
    end

    if svc.GoodsPurchaseCompleted then
      self.callbackConnections[#self.callbackConnections + 1] = svc.GoodsPurchaseCompleted:Connect(
        function(goodsId, goodsNum, player)
          if not player then
            return
          end
          local accountKey = tostring(player.UserId)
          local session = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
          local entryId = session and session.entryId or nil
          local rec = self.ledger:record_purchase_completed({
            accountKey = accountKey,
            entryId = entryId,
            goodsId = tostring(goodsId or ""),
            goodsNum = tonumber(goodsNum) or 0,
            isSimulated = false,
            nowSeconds = self:_now(),
          })
          handle_notice(self, runtimeInstance, player, session, rec, "GoodsPurchaseCompleted")
        end
      )
    end

    if svc.CommodityObtain then
      self.callbackConnections[#self.callbackConnections + 1] = svc.CommodityObtain:Connect(
        function(commodityId, consumeNum, consumePlayer, isBringInto)
          if not consumePlayer then
            return
          end
          local accountKey = tostring(consumePlayer.UserId)
          local session = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
          local entryId = session and session.entryId or nil
          local rec = self.ledger:record_commodity_obtain({
            accountKey = accountKey,
            entryId = entryId,
            commodityId = tonumber(commodityId),
            consumeNum = tonumber(consumeNum) or 0,
            isBringInto = isBringInto == true,
            isSimulated = false,
            nowSeconds = self:_now(),
          })
          handle_notice(self, runtimeInstance, consumePlayer, session, rec, "CommodityObtain")
        end
      )
    end
  end)
end

local shopRequests = {
  [constants.MESSAGE_TYPES.SHOP_ACTION_REQUEST] = protocol.validate_shop_action_request,
  [constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_REQUEST] = protocol.validate_shop_open_panel_request,
  [constants.MESSAGE_TYPES.SHOP_RECONCILE_REQUEST] = protocol.validate_shop_reconcile_request,
  [constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST] = protocol.validate_auto_aim_toggle_request,
}

function BridgeMethods:handle_client_message(runtimeInstance, sender, payload, player)
  local msgType = type(payload) == "table" and payload.type
  local validate = shopRequests[msgType]
  if not validate then return false end
  if runtimeInstance.closing then return true end
  local accountKey = sender.accountKey
  if not validate(payload, accountKey, sender.actorKind) then return true end
  local session = active_connection(runtimeInstance, accountKey, payload.entryId, payload.connectionEpoch)
  if not session then return true end
  local entryId = session.entryId

  if msgType == constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_REQUEST then
    local runtimeGoods = self:read_runtime_goods()
    local check = self.ledger:validate_open_panel({
      accountKey = accountKey,
      entryId = session.entryId,
      deathId = payload.deathId,
      businessId = payload.businessId,
      runtimeGoods = runtimeGoods,
      recovering = session.recoveryStatus ~= constants.RECOVERY_STATUS.READY,
      options = self.validatorOptions,
    })
    runtimeInstance:send_message(accountKey, protocol.build_shop_open_panel_result({
      entryId = session.entryId,
      connectionEpoch = session.connectionEpoch,
      operationId = payload.operationId,
      deathId = payload.deathId,
      businessId = payload.businessId,
      allowed = check.allowed == true,
      rawId = check.rawId,
      showTimeSeconds = check.showTimeSeconds,
      reason = check.reason,
    }))
    return true
  end

  if msgType == constants.MESSAGE_TYPES.SHOP_RECONCILE_REQUEST then
    local rec = self.ledger:record_client_report({
      accountKey = accountKey,
      entryId = entryId,
      businessId = payload.businessId,
      trigger = payload.trigger,
      nowSeconds = self:_now(),
    })
    if rec.action == "trigger_reconcile" then
      self:_enqueue_reconcile(
        runtimeInstance,
        player,
        accountKey,
        entryId,
        payload.businessId,
        "ClientReconcileReport",
        nil,
        session.connectionEpoch
      )
    end
    return true
  end

  if msgType == constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST or msgType == constants.MESSAGE_TYPES.SHOP_ACTION_REQUEST then
    local store = self.profileBridge.store
    local expectedEpoch = session.connectionEpoch
    local guard = store:create_async_guard(accountKey, entryId)
    store:enqueue_account_task(accountKey, entryId, payload.operationId, function()
      if not store:verify_async_guard(guard, accountKey, entryId) then return end
      local shown = msgType == constants.MESSAGE_TYPES.SHOP_ACTION_REQUEST and payload.action == "show_pack"
      if not shown and not active_connection(runtimeInstance, accountKey, entryId, expectedEpoch) then return end
      local params = {
        accountKey = accountKey, entryId = entryId, nowSeconds = self:_now(),
        action = payload.action, businessId = payload.businessId, operationId = payload.operationId,
      }
      local res
      if msgType == constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST then
        params.enabled, params.opId = payload.enabled, payload.operationId
        res = self.ledger:set_auto_aim_enabled(params)
      else
        res = self.ledger:shop_action(params)
      end
      if not store:verify_async_guard(guard, accountKey, entryId) then return end
      local lease = store:get_active_lease(accountKey)
      local current = session_registry.get_session(runtimeInstance.registry, accountKey)
      if not current or current.entryId ~= entryId or lease.expiresAtSeconds <= self:_now() then return end
      if res.ok and res.sessionProfileData then
        publish_profile(runtimeInstance, current, profile_schema.to_session_profile_data(lease.profile))
      end
      if res.ok then
        safe_call(
          runtimeInstance.hooks and runtimeInstance.hooks.onConfirmedEconomy,
          runtimeInstance,
          player,
          current,
          params,
          res
        )
      end
      self:push_shop_state(runtimeInstance, accountKey, entryId, current.recoveryStatus, false)
    end)
    self.profileBridge:_pump_account_queue(accountKey)
    return true
  end

  return false
end

function BridgeMethods:stop()
  disconnect_list(self.callbackConnections)
end

function commodity_bridge.compose_runtime_hooks(bridge, baseHooks)
  local base = type(baseHooks) == "table" and baseHooks or {}
  local composed = host_utils.shallow_copy_hooks(base)

  composed.onShutdown = function(runtimeInstance)
    bridge:stop()
    safe_call(base.onShutdown, runtimeInstance)
  end

  composed.onDeliveryNotice = function(runtimeInstance, lease, businessId, trigger, isBringInto)
    local player = runtimeInstance.playersByAccount[lease.accountKey]
    if player and catalog.find_by_business_id(bridge.envCatalog, businessId) then
      bridge:_enqueue_reconcile(runtimeInstance, player, lease.accountKey, lease.entryId, businessId,
        trigger or "GoodsPurchaseCompleted", isBringInto)
    end
  end

  composed.onRegisterPlatformCallbacks = function(runtimeInstance)
    bridge:register_platform_callbacks(runtimeInstance)
    safe_call(base.onRegisterPlatformCallbacks, runtimeInstance)
  end

  composed.onPlayerJoined = function(runtimeInstance, player, session)
    safe_call(base.onPlayerJoined, runtimeInstance, player, session)
    if session then
      bridge:push_shop_state(runtimeInstance, session.accountKey, session.entryId, session.recoveryStatus, false)
    end
  end

  composed.onGrowthApplied = function(runtimeInstance, session, progress)
    local before = session.combat and session.combat.growth
    if entitlement_ledger.starter_eligible(progress) and (not before or not entitlement_ledger.starter_eligible({
      level = before.level, xpQuarters = before.experience * 4,
    })) then
      bridge:push_shop_state(runtimeInstance, session.accountKey, session.entryId, session.recoveryStatus, false)
    end
    safe_call(base.onGrowthApplied, runtimeInstance, session, progress)
  end

  composed.onDiamondBalanceChanged = function(runtimeInstance, session)
    bridge:push_shop_state(runtimeInstance, session.accountKey, session.entryId, session.recoveryStatus, false)
    safe_call(base.onDiamondBalanceChanged, runtimeInstance, session)
  end

  composed.onSyncSnapshotSent = function(runtimeInstance, accountKey, session, snapshotMsg, player)
    safe_call(base.onSyncSnapshotSent, runtimeInstance, accountKey, session, snapshotMsg, player)
    if session then
      bridge:push_shop_state(runtimeInstance, accountKey, session.entryId, session.recoveryStatus, false)
    end
  end

  composed.onRecoveryCompleted = function(runtimeInstance, player, session, acquireResult)
    safe_call(base.onRecoveryCompleted, runtimeInstance, player, session, acquireResult)
    bridge:reconcile_on_entry(runtimeInstance, player, session)
  end

  composed.onCustomMessage = function(runtimeInstance, sender, payload, player)
    if bridge:handle_client_message(runtimeInstance, sender, payload, player) then
      return true
    end
    return safe_call(base.onCustomMessage, runtimeInstance, sender, payload, player)
  end

  return composed
end

return commodity_bridge
