-- 服务端 L4 启动上下文：一次探测 RunService Studio 三态与 World 时间，组合根只传递同一份上下文。
local boot_context = {}

local BootContextMethods = {}
BootContextMethods.__index = BootContextMethods

local fallbackGuidSeq = 0
local trustedIdentities = setmetatable({}, { __mode = "k" })

local function safe_get_service(gameObject, name)
  if type(gameObject) ~= "table" and type(gameObject) ~= "userdata" then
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

local function probe_host_identity(runService)
  if runService == nil or type(runService.IsStudio) ~= "function" then
    return nil, "unknown", "host_identity_unknown"
  end
  local ok, value = pcall(function()
    return runService:IsStudio()
  end)
  if not ok or type(value) ~= "boolean" then
    return nil, "unknown", "host_identity_unknown"
  end
  if value then
    return true, "studio", nil
  end
  return false, "server", nil
end

local function read_server_time(world)
  if world == nil or type(world.GetServerTime) ~= "function" then
    return nil
  end
  local ok, value = pcall(function()
    return world:GetServerTime()
  end)
  if ok and type(value) == "number" and value == value
    and value ~= math.huge and value ~= -math.huge then
    return value
  end
  return nil
end

function boot_context.probe(gameObject)
  local target = gameObject
  if target == nil then
    target = game
  end
  local runService = safe_get_service(target, "RunService")
  local world = safe_get_service(target, "World")
  local isStudio, hostIdentity, hostReason = probe_host_identity(runService)
  local initialServerTime = read_server_time(world)
  local placeId = nil
  local jobId = nil
  if target ~= nil then
    local okPlace, placeValue = pcall(function() return target.PlaceId end)
    if okPlace then placeId = placeValue end
    local okJob, jobValue = pcall(function() return target.JobId end)
    if okJob then jobId = jobValue end
  end
  local context = {
    _isBootContext = true,
    gameObject = target,
    runService = runService,
    world = world,
    isStudio = isStudio,
    hostIdentity = hostIdentity,
    hostReason = hostReason,
    initialServerTime = initialServerTime or 0,
    placeId = placeId,
    jobId = jobId,
    services = {},
  }
  trustedIdentities[context] = {
    isStudio = isStudio,
    hostIdentity = hostIdentity,
    hostReason = hostReason,
  }
  return setmetatable(context, BootContextMethods)
end

function boot_context.trusted_identity(context)
  if type(context) ~= "table" then
    return nil
  end
  local identity = trustedIdentities[context]
  if identity == nil then
    return nil
  end
  return {
    isStudio = identity.isStudio,
    hostIdentity = identity.hostIdentity,
    hostReason = identity.hostReason,
  }
end

function boot_context.resolve(context, gameObject)
  if type(context) == "table" and trustedIdentities[context] ~= nil then
    return context
  end
  if gameObject ~= nil then
    return boot_context.probe(gameObject)
  end
  if type(context) == "table" then
    return boot_context.probe(context)
  end
  return boot_context.probe(nil)
end

function BootContextMethods:get_service(name)
  if name == "RunService" then
    return self.runService
  end
  if name == "World" then
    return self.world
  end
  if self.services[name] ~= nil then
    return self.services[name]
  end
  local service = safe_get_service(self.gameObject, name)
  if service ~= nil then
    self.services[name] = service
  end
  return service
end

function BootContextMethods:now_seconds()
  local value = read_server_time(self.world)
  if value ~= nil then
    return value
  end
  return self.initialServerTime or 0
end

function BootContextMethods:generate_guid()
  if self.gameObject ~= nil and type(self.gameObject.GenerateGUID) == "function" then
    local ok, value = pcall(function()
      return self.gameObject:GenerateGUID()
    end)
    if ok and type(value) == "string" and #value > 0 then
      return value
    end
  end
  fallbackGuidSeq = fallbackGuidSeq + 1
  return string.format("se-guid-%08d", fallbackGuidSeq)
end

function BootContextMethods:job_id()
  return self.jobId
end

function BootContextMethods:place_id()
  return self.placeId
end

return boot_context
