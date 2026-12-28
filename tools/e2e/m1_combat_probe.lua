local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local side = run:IsServer() and "server" or "client"
local main = require(side .. ".main")
if main.combatProbe then return main.combatProbe.read() end

local runtime = main.runtime
local prefix = string.format("M1_COMBAT side=%s run=%s build=%s", side, runtime.banner.runId, runtime.banner.buildTag)
local TWO_HIT_DISTANCE = 30.65
local events = {}
local cleanup
local function read()
  local objects = side == "server" and runtime.areaState.objects or runtime.syncState.area.objects
  local rows = { prefix }
  for id, object in pairs(objects) do
    if object.kind == "ship" then
      rows[#rows + 1] = string.format("ship=%s hp=%s", id, object.hp)
    elseif object.kind == "salvo" then
      rows[#rows + 1] = string.format("salvo=%s inFlight=%d", id, #object.inFlight)
    end
  end
  for _, event in ipairs(events) do rows[#rows + 1] = event end
  return table.concat(rows, "\n")
end

if side == "server" then
  local accounts = runtime.registry.sessionsByAccount
  local key, player = next(accounts)
  assert(player and not next(accounts, key) and player.actorKind == "player", "需要单人 PC 试玩")
  local body = main.shipBody
  local ship = assert(body:get_ship_pose(key), "请等出船完成")
  local mark = require("common.domain.route_config").get_approach()[6]
  local dx, dz = ship.position.x - mark.x, ship.position.z - mark.z
  assert(not ship.isMoving and dx * dx + dz * dz < 16 and math.cos(math.rad(ship.headingDeg)) > 0.999,
    "请在西北门外第六个折点停船，船头朝北")
  local botKey = "bot_m1_target"
  local result = runtime:register_bot({ accountKey = botKey, displayName = "M1 靶船" })
  if result.action == "spawn_failed" then runtime:remove_bot(botKey) end
  assert(result.action == "spawned", result.reason or result.action)
  local id = result.session.voyageId
  cleanup = function()
    local bot = accounts[botKey]
    if bot and bot.voyageId == id then runtime:remove_bot(botKey) end
  end
  local ok, err = pcall(function()
    local pivot = body:get_ship_unit(key):GetPivot()
    local forward = pivot.LookVector
    local target = pivot.Position + forward * TWO_HIT_DISTANCE
    body:get_ship_unit(botKey):PivotTo(CFrame.LookAlong(target, forward * -1, Vector3.New(0, 1, 0)))
  end)
  if not ok then
    cleanup()
    error(err)
  end
  events[1] = "target=" .. id
else
  local types = require("common.core.constants").MESSAGE_TYPES
  local connection = runtime.remoteEvent.OnClientEvent:Connect(function(msg)
    if type(msg) ~= "table" then return end
    if msg.type == types.WEAPON_RECEIPT then
      local salvo = msg.salvo
      events[#events + 1] = string.format("op=%s weapon=%s accepted=%s reason=%s salvo=%s count=%d reload=%s",
        msg.operationId, msg.weapon, tostring(msg.accepted), tostring(msg.reason), salvo and salvo.id or "none",
        salvo and #salvo.inFlight or 0, tostring(salvo and msg.cooldownUntil - salvo.firedAt))
    elseif msg.type == types.SHIP_ACTION_RECEIPT then
      events[#events + 1] = string.format("op=%s action=%s accepted=%s reason=%s until=%s cooldown=%s",
        msg.operationId, msg.action, tostring(msg.accepted), tostring(msg.reason),
        tostring(msg.sprintUntil), tostring(msg.cooldownUntil))
    elseif msg.type == types.AREA_DELTA then
      for _, hit in ipairs(msg.hits or {}) do
        events[#events + 1] = string.format("salvo=%s index=%d target=%s hp=%s radius=%s x=%.4f z=%.4f",
          hit.salvoId, hit.shotIndex, tostring(hit.targetVoyageId), tostring(hit.hp), tostring(hit.radius),
          hit.position.x, hit.position.z)
      end
    end
  end)
  cleanup = function() connection:Disconnect() end
end

local function stop()
  cleanup()
  main.combatProbe = nil
  return read()
end

main.combatProbe = { read = read, stop = stop }
return read()
