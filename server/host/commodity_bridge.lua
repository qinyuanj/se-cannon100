-- 服务端商品目录与平台回调薄装配层（仅宿主胶水，不含模拟发货后门）。
-- 不变式：全服仅注册一次 GoodsPurchaseCompleted 与 CommodityObtain；
-- 回调与客户端上报只触发服务端查询核对；真实玩家严格走 CommodityService，机器人模拟返回值仅限 LOCAL_BOT。
local catalog = require("common.m0.catalog")
local constants = require("common.m0.constants")
local protocol = require("common.m0.protocol")
local host_utils = require("server.host.host_utils")
local session_registry = require("server.rules.session_registry")
local catalog_validator = require("server.rules.catalog_validator")
local entitlement_ledger = require("server.rules.entitlement_ledger")
local diamond_ledger = require("server.rules.diamond_ledger")

local commodity_bridge = {}
local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local safe_call = host_utils.safe_call
local server_now = host_utils.server_now
local disconnect_list = host_utils.disconnect_list

function commodity_bridge.new(profileBridge, config)
  assert(type(profileBridge) == "table" and type(profileBridge.store) == "table", "profileBridge with store required")
  local cfg = type(config) == "table" and config or {}
  local world = game:GetService("World")
  local runService = game:GetService("RunService")
  local okSvc, commodityService = pcall(function()
    return game:GetService("CommodityService")
  end)

  local isStudio = runService and runService.IsStudio and runService:IsStudio() == true
  local environment = cfg.environment
    or (profileBridge.isolation and profileBridge.isolation.environment)
    or (isStudio and "studio_test" or "server_test")

  local envCatalog = catalog.build_environment_catalog(environment, cfg.catalogBindings)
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
  if type(cfg.handlers) ~= "table" or cfg.handlers[catalog.BUSINESS_IDS.DIAMOND_100] == nil then
    ledger:register_reconcile_handler(
      catalog.BUSINESS_IDS.DIAMOND_100,
      diamondLedger:create_reconcile_handler()
    )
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

function BridgeMethods:_enqueue_reconcile(
  runtimeInstance, player, accountKey, entryId, businessId, trigger, isBringInto, expectedConnectionEpoch
)
  local store = self.profileBridge.store
  local guard = store:create_async_guard(accountKey, entryId)
  local session = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
  local actorKind = session and session.actorKind or constants.ACTOR_KINDS.PLAYER

  store:enqueue_account_task(accountKey, entryId, nil, function()
    local targetIds = businessId and { businessId } or catalog.ORDERED_BUSINESS_IDS
    local latestSessionProfile = nil
    local queryPlayer = runtimeInstance and runtimeInstance.playersByAccount
      and runtimeInstance.playersByAccount[accountKey] or player

    for _, bizId in ipairs(targetIds) do
      local item = catalog.find_by_business_id(self.envCatalog, bizId)
      if item and catalog.is_binding_ready_for_runtime(item) then
        local queryRes = self:_query_platform_commodity(queryPlayer, accountKey, actorKind, item)
        local recRes = self.ledger:reconcile_business_item({
          accountKey = accountKey,
          entryId = entryId,
          businessId = bizId,
          trigger = trigger,
          isBringInto = isBringInto,
          platformQuery = queryRes,
          nowSeconds = self:_now(),
        })
        if recRes.sessionProfileData ~= nil then
          latestSessionProfile = recRes.sessionProfileData
        end
      end
    end

    local validGuard = store:verify_async_guard(guard, accountKey, entryId)
    local currentSession = runtimeInstance and session_registry.get_session(runtimeInstance.registry, accountKey) or nil
    if validGuard and currentSession and currentSession.entryId == entryId
      and (expectedConnectionEpoch == nil or currentSession.connectionEpoch == expectedConnectionEpoch) then
      if latestSessionProfile then
        session_registry.update_progress_and_entitlements(
          runtimeInstance.registry,
          accountKey,
          latestSessionProfile.confirmedProgress,
          latestSessionProfile.entitlements
        )
        runtimeInstance:send_snapshot(accountKey)
      end
      self:push_shop_state(runtimeInstance, accountKey, entryId, currentSession.recoveryStatus, false)
    end
  end)

  self.profileBridge:_pump_account_queue(accountKey)
end

function BridgeMethods:reconcile_on_entry(runtimeInstance, player, session)
  if not runtimeInstance or not session then
    return
  end
  local accountKey = session.accountKey
  local entryId = session.entryId
  local actorKind = session.actorKind or constants.ACTOR_KINDS.PLAYER
  local store = self.profileBridge.store
  local guard = store:create_async_guard(accountKey, entryId)

  store:enqueue_account_task(accountKey, entryId, nil, function()
    local queryByBusinessId = {}
    local queryPlayer = runtimeInstance and runtimeInstance.playersByAccount
      and runtimeInstance.playersByAccount[accountKey] or player
    for _, businessId in ipairs(catalog.ORDERED_BUSINESS_IDS) do
      local item = catalog.find_by_business_id(self.envCatalog, businessId)
      if item and catalog.is_binding_ready_for_runtime(item) then
        queryByBusinessId[businessId] = self:_query_platform_commodity(queryPlayer, accountKey, actorKind, item)
      end
    end

    local res = self.ledger:reconcile_on_entry({
      accountKey = accountKey,
      entryId = entryId,
      queryByBusinessId = queryByBusinessId,
      nowSeconds = self:_now(),
    })

    local validGuard = store:verify_async_guard(guard, accountKey, entryId)
    local currentSession = session_registry.get_session(runtimeInstance.registry, accountKey)
    if validGuard and currentSession and currentSession.entryId == entryId then
      if res.sessionProfileData then
        session_registry.update_progress_and_entitlements(
          runtimeInstance.registry,
          accountKey,
          res.sessionProfileData.confirmedProgress,
          res.sessionProfileData.entitlements
        )
        runtimeInstance:send_snapshot(accountKey)
      end
      self:push_shop_state(runtimeInstance, accountKey, entryId, currentSession.recoveryStatus, false)
    end
  end)

  self.profileBridge:_pump_account_queue(accountKey)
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
          if rec.action == "trigger_reconcile" and rec.businessId and entryId then
            self:_enqueue_reconcile(
              runtimeInstance,
              player,
              accountKey,
              entryId,
              rec.businessId,
              "GoodsPurchaseCompleted",
              nil
            )
          end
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
          if rec.action == "trigger_reconcile" and rec.businessId and entryId then
            self:_enqueue_reconcile(
              runtimeInstance,
              consumePlayer,
              accountKey,
              entryId,
              rec.businessId,
              "CommodityObtain",
              isBringInto == true
            )
          end
        end
      )
    end
  end)
end

function BridgeMethods:handle_client_message(runtimeInstance, sender, payload, player)
  if type(payload) ~= "table" then
    return false
  end
  local msgType = payload.type
  local accountKey = sender.accountKey
  local actorKind = sender.actorKind

  if msgType == constants.MESSAGE_TYPES.SHOP_OPEN_PANEL_REQUEST then
    local okMsg = protocol.validate_shop_open_panel_request(payload, accountKey, actorKind)
    if not okMsg then
      return true
    end
    local session = session_registry.get_session(runtimeInstance.registry, accountKey)
    if not session or session.entryId ~= payload.entryId
      or session.connectionEpoch ~= payload.connectionEpoch
      or session.state ~= constants.SESSION_STATE.ACTIVE then
      return true
    end
    local runtimeGoods = self:read_runtime_goods()
    local check = self.ledger:validate_open_panel({
      accountKey = accountKey,
      entryId = session.entryId,
      businessId = payload.businessId,
      runtimeGoods = runtimeGoods,
      recovering = session.recoveryStatus ~= constants.RECOVERY_STATUS.READY,
      options = self.validatorOptions,
    })
    runtimeInstance:send_message(accountKey, protocol.build_shop_open_panel_result({
      entryId = session.entryId,
      connectionEpoch = session.connectionEpoch,
      businessId = payload.businessId,
      allowed = check.allowed == true,
      rawId = check.rawId,
      showTimeSeconds = check.showTimeSeconds,
      reason = check.reason,
    }))
    return true
  end

  if msgType == constants.MESSAGE_TYPES.SHOP_RECONCILE_REQUEST then
    local okMsg = protocol.validate_shop_reconcile_request(payload, accountKey, actorKind)
    if not okMsg then
      return true
    end
    local session = session_registry.get_session(runtimeInstance.registry, accountKey)
    if not session or session.entryId ~= payload.entryId
      or session.connectionEpoch ~= payload.connectionEpoch
      or session.state ~= constants.SESSION_STATE.ACTIVE then
      return true
    end
    local entryId = session.entryId
    local rec = self.ledger:record_client_report({
      accountKey = accountKey,
      entryId = entryId,
      businessId = payload.businessId,
      trigger = payload.trigger,
      nowSeconds = self:_now(),
    })
    if rec.action == "trigger_reconcile" and entryId then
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

  if msgType == constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST then
    local okMsg = protocol.validate_auto_aim_toggle_request(payload, accountKey, actorKind)
    if not okMsg then
      return true
    end
    local session = session_registry.get_session(runtimeInstance.registry, accountKey)
    if not session or session.entryId ~= payload.entryId
      or session.connectionEpoch ~= payload.connectionEpoch
      or session.state ~= constants.SESSION_STATE.ACTIVE then
      return true
    end
    local store = self.profileBridge.store
    local entryId = session.entryId
    local expectedEpoch = session.connectionEpoch
    local guard = store:create_async_guard(accountKey, entryId)
    store:enqueue_account_task(accountKey, entryId, payload.operationId, function()
      local pendingSession = session_registry.get_session(runtimeInstance.registry, accountKey)
      if not pendingSession or pendingSession.entryId ~= entryId
        or pendingSession.connectionEpoch ~= expectedEpoch
        or pendingSession.state ~= constants.SESSION_STATE.ACTIVE then
        return nil
      end
      local res = self.ledger:set_auto_aim_enabled({
        accountKey = accountKey,
        entryId = entryId,
        enabled = payload.enabled == true,
        opId = payload.operationId,
        nowSeconds = self:_now(),
      })
      local validGuard = store:verify_async_guard(guard, accountKey, entryId)
      local latestSession = session_registry.get_session(runtimeInstance.registry, accountKey)
      if validGuard and latestSession and latestSession.entryId == entryId
        and latestSession.connectionEpoch == expectedEpoch then
        if res.ok and res.sessionProfileData then
          session_registry.update_progress_and_entitlements(
            runtimeInstance.registry,
            accountKey,
            res.sessionProfileData.confirmedProgress,
            res.sessionProfileData.entitlements
          )
          runtimeInstance:send_snapshot(accountKey)
        end
        self:push_shop_state(runtimeInstance, accountKey, entryId, latestSession.recoveryStatus, false)
      end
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
