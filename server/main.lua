local constants = require("common.core.constants")
local scene = require("common.domain.sea_map").get_scene()
local runtime = require("server.host.runtime")
local ship_body = require("server.host.ship_body")
local projectile_cast = require("server.host.projectile_cast")
local datastore_bridge = require("server.host.datastore_bridge")
local progression = require("server.host.progression")
local history_rank_bridge = require("server.host.history_rank_bridge")
local social_bridge = require("server.host.social_bridge")
local route_tracker = require("server.host.route_tracker")
local commodity_bridge = require("server.host.commodity_bridge")
local bot_runner = require("server.host.bot_runner")

local LOCAL_BOT_TEST_ENABLED = false
-- 测试开关打开时默认跑自主机器人；需要旧 A8 演练时改为 "drill"。
local LOCAL_BOT_AUTO_MODE = "autonomous"

local shipBody = ship_body.create({ seaBounds = scene.sea })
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
local sweep, nearTerrain = projectile_cast.new(scene)
composedHooks.combat = {
  scene = scene, sweep = sweep, nearTerrain = nearTerrain,
  pickups = { idPrefix = game:GenerateGUID() },
}
composedHooks.progression = progression.new(profileBridge)
composedHooks.history = history_rank_bridge.new(profileBridge)
composedHooks.social = social_bridge.new(profileBridge)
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
  autoDrill = LOCAL_BOT_TEST_ENABLED and LOCAL_BOT_AUTO_MODE == "drill",
  autoAutonomous = LOCAL_BOT_TEST_ENABLED and LOCAL_BOT_AUTO_MODE == "autonomous",
})

return {
  side = constants.SIDES.SERVER,
  banner = instance.banner,
  runtime = instance,
  shipBody = shipBody,
  profileBridge = profileBridge,
  profileStore = profileBridge.store,
  progression = composedHooks.progression,
  routeTracker = routeTracker,
  commodityBridge = commodityBridge,
  entitlementLedger = commodityBridge.ledger,
  diamondLedger = commodityBridge.diamondLedger,
  botRunner = botRunner,
}
