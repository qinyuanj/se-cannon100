-- M4-B1 ConfigService 薄桥接层：读取引擎服务并委托 config_snapshot_guard 做冻结快照、刷新与试玩覆盖。
local config_snapshot_guard = require("server.rules.config_snapshot_guard")
local profile_schema = require("server.rules.profile_schema")

local config_bridge = {}

config_bridge.SNAPSHOT_SOURCE = config_snapshot_guard.SNAPSHOT_SOURCE
config_bridge.REASONS = config_snapshot_guard.REASONS

local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local function resolve_service(gameObject, name)
  if gameObject == nil then
    return nil
  end
  local ok, service = pcall(function()
    return gameObject:GetService(name)
  end)
  if ok then
    return service
  end
  return nil
end

function config_bridge.new(config)
  local cfg = type(config) == "table" and config or {}
  assert(type(cfg.schema) == "table", "config_bridge requires explicit schema")
  local gameObject = cfg.game
  if gameObject == nil then
    gameObject = game
  end
  local configService = cfg.configService
  if configService == nil then
    configService = resolve_service(gameObject, "ConfigService")
  end
  local testGates = cfg.testGates
  if type(testGates) ~= "table" then
    testGates = profile_schema.resolve_test_gates({
      mode = cfg.mode or profile_schema.DEFAULT_TEST_GATE_MODE,
      isStudio = cfg.isStudio,
      hostIdentity = cfg.hostIdentity,
      storageScope = cfg.storageScope,
    })
  end
  local testEntriesEnabled = testGates.testEntriesEnabled == true

  local state = {
    configService = configService,
    isStudio = cfg.isStudio == true,
    testGates = testGates,
    testEntriesEnabled = testEntriesEnabled,
    schema = cfg.schema,
    disposed = false,
    loadCount = 0,
    refreshCount = 0,
    lastLoad = nil,
    lastRefresh = nil,
  }
  state.guard = config_snapshot_guard.new({
    configService = configService,
    schema = state.schema,
    defaults = cfg.defaults,
    isStudio = function()
      return state.testEntriesEnabled == true
    end,
    autoRefreshOnUpdate = cfg.autoRefreshOnUpdate ~= false,
    onSnapshotChanged = cfg.onSnapshotChanged,
    compatibilityValidator = cfg.compatibilityValidator,
  })
  return setmetatable(state, BridgeMethods)
end

function BridgeMethods:load(nowSeconds)
  self.loadCount = self.loadCount + 1
  if not self.testEntriesEnabled and self.isStudio then
    for key in pairs(self.schema) do
      pcall(function()
        self.configService:ClearTestingValue(key)
      end)
    end
  end
  self.lastLoad = self.guard:load(nowSeconds)
  return self.lastLoad
end

function BridgeMethods:refresh(nowSeconds)
  self.refreshCount = self.refreshCount + 1
  if not self.testEntriesEnabled and self.isStudio then
    for key in pairs(self.schema) do
      pcall(function()
        self.configService:ClearTestingValue(key)
      end)
    end
  end
  self.lastRefresh = self.guard:refresh(nowSeconds)
  return self.lastRefresh
end

function BridgeMethods:get_value(key, fallback)
  return self.guard:get_value(key, fallback)
end

function BridgeMethods:get_active_snapshot()
  return self.guard:get_active_snapshot()
end

function BridgeMethods:has_update_available()
  return self.guard:has_update_available()
end

function BridgeMethods:get_stats()
  return self.guard:get_stats()
end

function BridgeMethods:lock_salvo(salvoId, context, nowSeconds)
  return self.guard:lock_salvo(salvoId, context, nowSeconds)
end

function BridgeMethods:release_salvo(salvoId)
  return self.guard:release_salvo(salvoId)
end

function BridgeMethods:get_salvo_snapshot(salvoId)
  return self.guard:get_salvo_snapshot(salvoId)
end

function BridgeMethods:get_salvo_value(salvoId, key)
  return self.guard:get_salvo_value(salvoId, key)
end

function BridgeMethods:lock_death(deathId, context, nowSeconds)
  return self.guard:lock_death(deathId, context, nowSeconds)
end

function BridgeMethods:release_death(deathId)
  return self.guard:release_death(deathId)
end

function BridgeMethods:get_death_snapshot(deathId)
  return self.guard:get_death_snapshot(deathId)
end

function BridgeMethods:get_death_value(deathId, key)
  return self.guard:get_death_value(deathId, key)
end

local function gate_blocked_reason(state)
  local reason = state.testGates.reason or profile_schema.TEST_GATE_REASONS.TEST_MODE_DISABLED
  if reason == profile_schema.TEST_GATE_REASONS.NOT_STUDIO then
    return "not_in_studio"
  end
  return reason
end

function BridgeMethods:set_testing_value(key, value, nowSeconds)
  if not self.testEntriesEnabled then
    return {
      ok = false,
      applied = false,
      snapshot = self.guard:get_active_snapshot(),
      reason = gate_blocked_reason(self),
    }
  end
  return self.guard:set_testing_value(key, value, nowSeconds)
end

function BridgeMethods:clear_testing_value(key, nowSeconds)
  if not self.testEntriesEnabled then
    return {
      ok = false,
      applied = false,
      snapshot = self.guard:get_active_snapshot(),
      reason = gate_blocked_reason(self),
    }
  end
  return self.guard:clear_testing_value(key, nowSeconds)
end

function BridgeMethods:clear_all_testing_values(nowSeconds)
  if not self.testEntriesEnabled then
    return {
      ok = false,
      applied = false,
      snapshot = self.guard:get_active_snapshot(),
      reason = gate_blocked_reason(self),
    }
  end
  return self.guard:clear_all_testing_values(nowSeconds)
end

function BridgeMethods:dispose()
  if self.disposed then
    return
  end
  self.disposed = true
  self.guard:dispose()
end

return config_bridge
