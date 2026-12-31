local constants = require("common.core.constants")
local scene = require("common.domain.sea_map").get_scene()
local boot_context = require("server.host.boot_context")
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
local config_bridge = require("server.host.config_bridge")
local telemetry_bridge = require("server.host.telemetry_bridge")
local shutdown_bridge = require("server.host.shutdown_bridge")

local CONFIG_SCHEMA = {
  syncRetryIntervalSeconds = {
    type = "number",
    required = false,
    min = 0.05,
    max = 60,
    default = constants.SYNC_RETRY_INTERVAL_SECONDS,
  },
  ai_fill_enabled = {
    type = "boolean",
    required = false,
    default = true,
  },
  ai_target_population = {
    type = "integer",
    required = false,
    min = 0,
    max = constants.AI_POPULATION.MAX,
    default = constants.AI_POPULATION.DEFAULT_TARGET,
  },
}

-- 单一关测开关：默认与正式发布为 production，Studio 显式切到 test 且在隔离作用域才开放测试入口。
local TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE
-- 关测开关打开时默认跑自主机器人；需要旧 A8 演练时改为 "drill"。
local LOCAL_BOT_AUTO_MODE = "autonomous"

local bootContext = boot_context.probe(game)
local storageScope = runtime.resolve_storage_scope({
  mode = TEST_GATE_MODE,
  isStudio = bootContext.isStudio,
  hostIdentity = bootContext.hostIdentity,
})
local testGates = runtime.resolve_test_gates({
  mode = TEST_GATE_MODE,
  isStudio = bootContext.isStudio,
  hostIdentity = bootContext.hostIdentity,
  storageScope = storageScope,
})

local shipBody = ship_body.create({ seaBounds = scene.sea })
local profileBridge = datastore_bridge.new({
  bootContext = bootContext,
  storageScope = storageScope,
})
local routeTracker = route_tracker.new({
  profileBridge = profileBridge,
})
local commodityBridge = commodity_bridge.new(profileBridge, { bootContext = bootContext })
local baseHooks = datastore_bridge.create_runtime_hooks(
  profileBridge,
  routeTracker:compose_hooks(shipBody.hooks)
)
local botRunner = nil
local composedHooks = commodity_bridge.compose_runtime_hooks(commodityBridge, baseHooks)
local sweep, nearTerrain = projectile_cast.new(scene)
composedHooks.combat = {
  scene = scene, sweep = sweep, nearTerrain = nearTerrain,
  pickups = { idPrefix = bootContext:generate_guid() },
}
local progressionService = progression.new(profileBridge)
composedHooks.progression = progressionService
composedHooks.history = history_rank_bridge.new(profileBridge, { game = bootContext.gameObject })
composedHooks.social = social_bridge.new(profileBridge)
composedHooks.bootContext = bootContext
composedHooks.storageScope = storageScope
composedHooks.testGates = testGates
composedHooks.requireReleaseHandshake = true
local origOnSimulationStep = composedHooks.onSimulationStep
composedHooks.onSimulationStep = function(runtimeInstance, deltaTimeSim)
  if type(origOnSimulationStep) == "function" then
    origOnSimulationStep(runtimeInstance, deltaTimeSim)
  end
  if botRunner and botRunner.enabled then
    botRunner:step(deltaTimeSim)
  end
end

local configBridgeRef = nil
composedHooks.getConfigValue = function(key, fallback)
  if configBridgeRef ~= nil then
    return configBridgeRef:get_value(key, fallback)
  end
  return fallback
end
local configBridge = config_bridge.new({
  game = bootContext.gameObject,
  schema = CONFIG_SCHEMA,
  testGates = testGates,
  isStudio = bootContext.isStudio,
})
configBridgeRef = configBridge
composedHooks.configGuard = configBridge
configBridge:load(bootContext:now_seconds())
local telemetryBridge = telemetry_bridge.new({
  game = bootContext.gameObject,
  buildTag = constants.BUILD_TAG,
  scene = "place:" .. tostring(bootContext:place_id() or "m0_map"),
})
telemetry_bridge.install_runtime_hooks(telemetryBridge, composedHooks)
local instance = runtime.start(composedHooks, bootContext)
telemetryBridge:set_run_id(instance.banner.runId)
shipBody:set_on_after_step(function(stepResult, runtimeInstance)
  routeTracker:handle_after_step(stepResult, runtimeInstance)
end)
local shutdownBridge = shutdown_bridge.new({
  game = bootContext.gameObject,
  bootContext = bootContext,
  runtime = instance,
  profileBridge = profileBridge,
  runId = instance.banner.runId,
})
local shutdownAttach = shutdownBridge:attach()
local startupHealth = shutdownBridge:get_startup_health()
shutdown_bridge.install_lifecycle(composedHooks, {
  telemetryBridge = telemetryBridge,
  configBridge = configBridge,
  shutdownBridge = shutdownBridge,
})
botRunner = bot_runner.new({
  runtime = instance,
  shipBody = shipBody,
  profileBridge = profileBridge,
  routeTracker = routeTracker,
  commodityBridge = commodityBridge,
  bootContext = bootContext,
}, {
  isStudio = bootContext.isStudio == true,
  testEnabled = testGates.localBotEnabled,
  autoDrill = testGates.localBotEnabled and LOCAL_BOT_AUTO_MODE == "drill",
  autoAutonomous = testGates.localBotEnabled and LOCAL_BOT_AUTO_MODE == "autonomous",
})

return {
  side = constants.SIDES.SERVER,
  banner = instance.banner,
  runtime = instance,
  releaseHandshake = instance.releaseHandshake,
  releaseGate = instance.releaseGate,
  testGates = instance.testGates,
  storageScope = storageScope,
  configBridge = configBridge,
  telemetryBridge = telemetryBridge,
  shutdownBridge = shutdownBridge,
  shutdownAttach = shutdownAttach,
  startupHealth = startupHealth,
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
