-- M0 服务端实机只读探针：经 editor-cli exec --platform server 注入，单次调用返回当前运行态快照。
-- 仅读取 server.main 暴露的运行时对象，不写入状态，不依赖跨次调用保留的全局表。
local okRun, runService = pcall(function()
  return game:GetService("RunService")
end)
local isStudio = okRun and runService ~= nil
  and type(runService.IsStudio) == "function"
  and runService:IsStudio() == true
if not isStudio then
  return "M0_SERVER ok=false err=not_studio"
end

local okMain, main = pcall(require, "server.main")
if not okMain or type(main) ~= "table" or type(main.runtime) ~= "table" then
  return "M0_SERVER ok=false err=main_unavailable"
end

local sessionRegistry = require("server.rules.session_registry")
local runtime = main.runtime
local registry = runtime.registry
local sessions = registry and sessionRegistry.list_active_sessions(registry) or {}
local poses = type(main.shipBody) == "table" and main.shipBody:list_ship_poses() or {}
local route = type(main.routeTracker) == "table" and main.routeTracker:get_route() or nil

local playerSession = nil
local activeReady = 0
for index = 1, #sessions do
  local s = sessions[index]
  if s.state == "active" and s.recoveryStatus == "ready" then
    activeReady = activeReady + 1
  end
  if s.actorKind == "player" and s.state == "active" and s.recoveryStatus == "ready"
    and playerSession == nil then
    playerSession = s
  end
end

local shipUnits = 0
local okWorld, world = pcall(function()
  return game:GetService("World")
end)
if okWorld and world then
  local okDesc, descendants = pcall(function()
    return world:GetDescendants()
  end)
  if okDesc and descendants then
    for index = 1, #descendants do
      local okName, name = pcall(function()
        return descendants[index].Name
      end)
      if okName and type(name) == "string" and name:find("m0_ship_", 1, true) then
        shipUnits = shipUnits + 1
      end
    end
  end
end

local checkpoints = route and route.checkpoints and #route.checkpoints or 0
local ok = registry ~= nil
  and #sessions > 0
  and playerSession ~= nil
  and checkpoints > 0
  and main.profileStore ~= nil
  and main.commodityBridge ~= nil
  and shipUnits == #poses

local lines = {
  string.format(
    "M0_SERVER ok=%s capacity=%d occupied=%d sessions=%d activeReady=%d routeId=%s checkpoints=%d profileStore=%s commodityBridge=%s botEnabled=%s botGate=%s shipUnits=%d shipPoses=%d",
    tostring(ok),
    tonumber(registry and registry.totalCapacity) or 0,
    tonumber(registry and registry.occupiedCapacity) or 0,
    #sessions,
    activeReady,
    tostring(route and route.routeId),
    checkpoints,
    tostring(main.profileStore ~= nil),
    tostring(main.commodityBridge ~= nil),
    tostring(main.botRunner ~= nil and main.botRunner.enabled == true),
    tostring(main.botRunner and main.botRunner.gateReason),
    shipUnits,
    #poses
  ),
}
for index = 1, #sessions do
  local s = sessions[index]
  local pos = s.shipPosition or {}
  lines[#lines + 1] = string.format(
    "M0_SERVER_SESSION index=%d account=%s actor=%s state=%s recovery=%s entry=%s voyage=%s progress=%d x=%.1f y=%.1f z=%.1f heading=%.1f",
    index,
    tostring(s.accountKey),
    tostring(s.actorKind),
    tostring(s.state),
    tostring(s.recoveryStatus),
    tostring(s.entryId),
    tostring(s.voyageId),
    tonumber(s.confirmedProgress) or 0,
    tonumber(pos.x) or 0,
    tonumber(pos.y) or 0,
    tonumber(pos.z) or 0,
    tonumber(s.shipHeadingDeg) or 0
  )
end
if playerSession then
  lines[#lines + 1] = string.format(
    "M0_SERVER_PLAYER entry=%s voyage=%s",
    tostring(playerSession.entryId),
    tostring(playerSession.voyageId)
  )
else
  lines[#lines + 1] = "M0_SERVER_PLAYER entry=nil voyage=nil"
end
return table.concat(lines, "\n")
