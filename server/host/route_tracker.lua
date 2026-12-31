-- 服务端绕「海岛2」测试航线薄装配层：衔接 ship_body 步进回调、datastore_bridge 串行记账与交付检查表日志输出。
local route_config = require("common.domain.route_config")
local constants = require("common.core.constants")
local host_utils = require("server.host.host_utils")
local island_route = require("server.rules.island_route")
local session_registry = require("server.rules.session_registry")

local route_tracker = {}
local TrackerMethods = {}
TrackerMethods.__index = TrackerMethods

local safe_call = host_utils.safe_call
local read_server_now = host_utils.server_now

function route_tracker.new(options)
  local opts = type(options) == "table" and options or {}
  local world = game:GetService("World")
  local tracker = {
    world = world,
    profileBridge = opts.profileBridge,
    state = island_route.new({ route = opts.route }),
    lastAuditLog = nil,
  }
  return setmetatable(tracker, TrackerMethods)
end

function TrackerMethods:get_route()
  return route_config.clone_route(self.state.route)
end

function TrackerMethods:get_progress(accountKey)
  return island_route.get_progress(self.state, accountKey)
end

function TrackerMethods:get_last_audit_log()
  return self.lastAuditLog
end

function TrackerMethods:handle_session_cleanup(cleanup)
  if type(cleanup) ~= "table" or not cleanup.accountKey then
    return false
  end
  if cleanup.actorKind == constants.ACTOR_KINDS.PRODUCTION_AI then
    return false
  end
  return island_route.clear_account(self.state, cleanup.accountKey)
end

function TrackerMethods:handle_after_step(stepResult, runtimeInstance)
  local sessions = runtimeInstance and runtimeInstance.registry
    and runtimeInstance.registry.sessionsByAccount or nil
  if sessions and type(stepResult) == "table" and type(stepResult.ships) == "table" then
    local filtered = {
      ships = {},
      pickups = stepResult.pickups,
      claims = stepResult.claims,
      sunk = stepResult.sunk,
    }
    for index = 1, #stepResult.ships do
      local ship = stepResult.ships[index]
      local session = ship and sessions[ship.accountKey]
      if not session or session.actorKind ~= constants.ACTOR_KINDS.PRODUCTION_AI then
        filtered.ships[#filtered.ships + 1] = ship
      end
    end
    stepResult = filtered
  end
  local nowSeconds = read_server_now(self.world)
  local observed = island_route.observe_step_result(self.state, stepResult, nowSeconds)
  if #observed.completions == 0 then
    return observed
  end

  local bridge = self.profileBridge
  if not bridge or type(bridge.submit_test_progress) ~= "function" then
    return observed
  end

  local banner = runtimeInstance and runtimeInstance.banner or nil
  local playSessionId = banner and banner.playSessionId or "unknown"
  local runId = banner and banner.runId or "unknown"

  for index = 1, #observed.completions do
    local completion = observed.completions[index]
    local activeLease = bridge.store and bridge.store:get_active_lease(completion.accountKey) or nil
    local alias = activeLease and activeLease.isolation and activeLease.isolation.testAccountAlias
      or (bridge.isolation and bridge.isolation.testAccountAlias)
      or "unknown"
    local recoverySource = activeLease and activeLease.recoverySource or nil

    bridge:submit_test_progress(runtimeInstance, {
      accountKey = completion.accountKey,
      entryId = completion.entryId,
      opId = completion.opId,
      opType = completion.opType,
      delta = completion.delta,
      metadata = completion.metadata,
    }, function(result, validContext)
      local latestSession = (validContext and runtimeInstance and runtimeInstance.registry)
        and session_registry.get_session(runtimeInstance.registry, completion.accountKey)
        or nil
      local auditLog = island_route.build_audit_log(completion, result, {
        entryId = completion.entryId,
        playSessionId = playSessionId,
        runId = runId,
        testAccountAlias = alias,
        recoverySource = recoverySource,
        snapshotVersion = latestSession and latestSession.snapshotVersion or nil,
      }, read_server_now(self.world))
      self.lastAuditLog = auditLog
      print(island_route.format_audit_log(auditLog))
    end)
  end

  return observed
end

function TrackerMethods:compose_hooks(baseHooks)
  local composed = host_utils.shallow_copy_hooks(baseHooks)
  local origCleanup = composed.onSessionCleanup
  composed.onSessionCleanup = function(runtimeInstance, cleanup, player)
    safe_call(origCleanup, runtimeInstance, cleanup, player)
    self:handle_session_cleanup(cleanup)
  end
  return composed
end

return route_tracker
