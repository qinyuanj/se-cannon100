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
local config_bridge = require("server.host.config_bridge")
local telemetry_bridge = require("server.host.telemetry_bridge")
local shutdown_bridge = require("server.host.shutdown_bridge")

-- 单一关测开关：默认与正式发布为 production，Studio 显式切到 test 且在隔离作用域才开放测试入口。
local TEST_GATE_MODE = runtime.DEFAULT_TEST_GATE_MODE
-- 关测开关打开时默认跑自主机器人；需要旧 A8 演练时改为 "drill"。
local LOCAL_BOT_AUTO_MODE = "autonomous"

local function read_is_studio()
  local ok, runService = pcall(function() return game:GetService("RunService") end)
  if not ok or runService == nil or type(runService.IsStudio) ~= "function" then
    return false
  end
  local okStudio, value = pcall(function() return runService:IsStudio() end)
  return okStudio and value == true
end

local function read_server_now()
  local ok, world = pcall(function() return game:GetService("World") end)
  if ok and world ~= nil and type(world.GetServerTime) == "function" then
    local okNow, value = pcall(function() return world:GetServerTime() end)
    if okNow and type(value) == "number" and value == value then
      return value
    end
  end
  return 0
end

local isStudio = read_is_studio()
local storageScope = runtime.resolve_storage_scope({ mode = TEST_GATE_MODE, isStudio = isStudio })
local testGates = runtime.resolve_test_gates({
  mode = TEST_GATE_MODE,
  isStudio = isStudio,
  environment = storageScope.environment,
  testScope = storageScope.testScope,
})

local shipBody = ship_body.create({ seaBounds = scene.sea })
local profileBridge = datastore_bridge.new({
  environment = storageScope.environment,
  testScope = storageScope.testScope,
})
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

local instance = runtime.start(composedHooks)
shipBody:set_on_after_step(function(stepResult, runtimeInstance)
  routeTracker:handle_after_step(stepResult, runtimeInstance)
end)
local configBridge = config_bridge.new({ isStudio = isStudio })
configBridge:load(read_server_now())
local telemetryBridge = telemetry_bridge.new({
  buildTag = constants.BUILD_TAG,
  runId = instance.banner.runId,
  scene = "server",
})
local shutdownBridge = shutdown_bridge.new({
  runtime = instance,
  profileBridge = profileBridge,
  runId = instance.banner.runId,
})
shutdownBridge:attach()
botRunner = bot_runner.new({
  runtime = instance,
  shipBody = shipBody,
  profileBridge = profileBridge,
  routeTracker = routeTracker,
  commodityBridge = commodityBridge,
}, {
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
