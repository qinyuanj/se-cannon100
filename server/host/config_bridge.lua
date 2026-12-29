-- M4-B1 ConfigService 薄桥接层：读取引擎服务并委托 config_snapshot_guard 做冻结快照、刷新与试玩覆盖。
local config_snapshot_guard = require("server.rules.config_snapshot_guard")

local config_bridge = {}

config_bridge.SNAPSHOT_SOURCE = config_snapshot_guard.SNAPSHOT_SOURCE
config_bridge.REASONS = config_snapshot_guard.REASONS

config_bridge.DEFAULT_SCHEMA = {
  configVersion = { type = "integer", required = true, min = 1, default = 1 },
  cannonReloadSeconds = { type = "number", required = true, min = 0.5, max = 10.0, default = 2.0 },
  bountyMultiplier = { type = "number", required = true, min = 0.5, max = 5.0, default = 1.0 },
  reviveBaseSeconds = { type = "integer", required = true, min = 5, max = 60, default = 10 },
  enableNewHarborBanner = { type = "boolean", required = false, default = false },
}

local BridgeMethods = {}
BridgeMethods.__index = BridgeMethods

local function resolve_service(name)
  local ok, service = pcall(function()
    return game:GetService(name)
  end)
  if ok then
    return service
  end
  return nil
end

local function resolve_is_studio()
  local runService = resolve_service("RunService")
  if runService ~= nil and type(runService.IsStudio) == "function" then
    local ok, value = pcall(function()
      return runService:IsStudio()
    end)
    return ok and value == true
  end
  return false
end

function config_bridge.new(config)
  local cfg = type(config) == "table" and config or {}
  local configService = cfg.configService
  if configService == nil then
    configService = resolve_service("ConfigService")
  end
  local isStudio = cfg.isStudio
  if isStudio == nil then
    isStudio = resolve_is_studio()
  end
  isStudio = isStudio == true

  local state = {
    configService = configService,
    isStudio = isStudio,
    schema = cfg.schema or config_bridge.DEFAULT_SCHEMA,
    loadCount = 0,
    refreshCount = 0,
    lastLoad = nil,
    lastRefresh = nil,
  }
  state.guard = config_snapshot_guard.new({
    configService = configService,
    schema = state.schema,
    defaults = cfg.defaults,
    isStudio = isStudio,
    autoRefreshOnUpdate = cfg.autoRefreshOnUpdate ~= false,
    onSnapshotChanged = cfg.onSnapshotChanged,
    compatibilityValidator = cfg.compatibilityValidator,
  })
  return setmetatable(state, BridgeMethods)
end

function BridgeMethods:load(nowSeconds)
  self.loadCount = self.loadCount + 1
  self.lastLoad = self.guard:load(nowSeconds)
  return self.lastLoad
end

function BridgeMethods:refresh(nowSeconds)
  self.refreshCount = self.refreshCount + 1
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

function BridgeMethods:set_testing_value(key, value, nowSeconds)
  return self.guard:set_testing_value(key, value, nowSeconds)
end

function BridgeMethods:clear_testing_value(key, nowSeconds)
  return self.guard:clear_testing_value(key, nowSeconds)
end

function BridgeMethods:clear_all_testing_values(nowSeconds)
  return self.guard:clear_all_testing_values(nowSeconds)
end

function BridgeMethods:dispose()
  self.guard:dispose()
end

return config_bridge
