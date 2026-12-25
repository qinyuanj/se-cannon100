-- 服务端正常入口：自动启动 M0 同步、船体操控、账号主档持久化与两件样品商品运行时。
local constants = require("common.m0.constants")
local runtime = require("server.host.runtime")
local ship_body = require("server.host.ship_body")
local datastore_bridge = require("server.host.datastore_bridge")
local commodity_bridge = require("server.host.commodity_bridge")

local shipBody = ship_body.create()
local profileBridge = datastore_bridge.new()
local commodityBridge = commodity_bridge.new(profileBridge)
local baseHooks = datastore_bridge.create_runtime_hooks(profileBridge, shipBody.hooks)
local instance = runtime.start(commodity_bridge.compose_runtime_hooks(commodityBridge, baseHooks))
profileBridge:bind_to_close(instance)

return {
  side = constants.SIDES.SERVER,
  banner = instance.banner,
  runtime = instance,
  shipBody = shipBody,
  profileBridge = profileBridge,
  profileStore = profileBridge.store,
  commodityBridge = commodityBridge,
  entitlementLedger = commodityBridge.ledger,
}
