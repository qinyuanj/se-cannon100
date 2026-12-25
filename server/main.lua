-- 服务端正常入口：自动启动 M0 同步、船体操控、账号主档持久化、绕岛航线、两件样品商品与 Studio 本地机器人（默认关闭）。
local constants = require("common.m0.constants")
local runtime = require("server.host.runtime")
local ship_body = require("server.host.ship_body")
local datastore_bridge = require("server.host.datastore_bridge")
local route_tracker = require("server.host.route_tracker")
local commodity_bridge = require("server.host.commodity_bridge")
local bot_runner = require("server.host.bot_runner")

local LOCAL_BOT_TEST_ENABLED = false

local shipBody = ship_body.create()
local profileBridge = datastore_bridge.new()
local routeTracker = route_tracker.new({
  profileBridge = profileBridge,
})
local commodityBridge = commodity_bridge.new(profileBridge)
local baseHooks = datastore_bridge.create_runtime_hooks(
  profileBridge,
  routeTracker:compose_hooks(shipBody.hooks)
)
local botRunner = nil
local composedHooks = commodity_bridge.compose_runtime_hooks(commodityBridge, baseHooks)
local origOnSimulationStep = composedHooks.onSimulationStep
composedHooks.onSimulationStep = function(runtimeInstance, deltaTimeSim)
  if type(origOnSimulationStep) == "function" then
    origOnSimulationStep(runtimeInstance, deltaTimeSim)
  end
  if botRunner and botRunner.enabled then
    botRunner:step(deltaTimeSim)
  end
end

local instance = runtime.start(composedHooks)
shipBody:set_on_after_step(function(stepResult, runtimeInstance)
  routeTracker:handle_after_step(stepResult, runtimeInstance)
end)
profileBridge:bind_to_close(instance)
botRunner = bot_runner.new({
  runtime = instance,
  shipBody = shipBody,
  profileBridge = profileBridge,
  routeTracker = routeTracker,
  commodityBridge = commodityBridge,
}, {
  testEnabled = LOCAL_BOT_TEST_ENABLED,
  autoDrill = LOCAL_BOT_TEST_ENABLED,
})

return {
  side = constants.SIDES.SERVER,
  banner = instance.banner,
  runtime = instance,
  shipBody = shipBody,
  profileBridge = profileBridge,
  profileStore = profileBridge.store,
  routeTracker = routeTracker,
  commodityBridge = commodityBridge,
  entitlementLedger = commodityBridge.ledger,
  diamondLedger = commodityBridge.diamondLedger,
  botRunner = botRunner,
}
