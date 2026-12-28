-- 导出真实 Lua 入口对同一操作号的单步响应，供 TLC 拼接重发、重连与迟到回调。
local combat = require("common.protocol.combat_protocol")
local protocol = require("common.protocol.protocol")
local registry = require("server.rules.session_registry")
local control = require("server.rules.ship_control")

local sender = { accountKey = "alpha", actorKind = "player" }
local intent = { weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1 }
local operation = "client:op:1"

local function receipt_state(session)
  local receipt = session.weaponReceipts[operation]
  if receipt == nil then return "empty" end
  return receipt and "done" or "pending"
end

local function weapon(session)
  return assert(combat.build_weapon_intent(session.entryId, session.voyageId, operation, intent, session.connectionEpoch))
end

local function finish(state, payload)
  return registry.finish_intent(state, sender, payload, {
    accepted = false, reason = "in_harbor",
  })
end

local function prepare(slot)
  local state = registry.new({ runId = "sea", spawnPoints = { { capacity = 1 } } })
  registry.register_player(state, sender, 0)
  registry.register_player(state, { accountKey = sender.accountKey, connectionId = "current" }, 1)
  local session = state.sessionsByAccount.alpha
  local message = weapon(session)
  if slot ~= "empty" then registry.begin_intent(state, sender, message) end
  if slot == "done" then finish(state, message) end
  assert(receipt_state(session) == slot)
  return state, session
end

local function steer(session, message)
  local ships = control.new()
  control.register_ship(ships, session, 0)
  local stop = protocol.build_control_input({
    entryId = session.entryId, voyageId = session.voyageId, connectionEpoch = session.connectionEpoch,
    inputSeq = 1, isStop = true,
  })
  assert(control.submit_input(ships, sender, stop, 0).accepted)
  local input = protocol.build_control_input({
    entryId = message.entryId, voyageId = message.voyageId, connectionEpoch = message.connectionEpoch,
    inputSeq = 2, dirX = 1, throttle = 1,
  })
  local result = control.submit_input(ships, sender, input, 1)
  return result.reason or result.action, ships.shipsByAccount.alpha.isMoving
end

local function step(state, session, source, event)
  if event == "reconnect" then
    registry.mark_disconnected(state, sender.accountKey, 2)
    local joined = registry.register_player(state, sender, 3)
    return joined.action, false
  end
  local message = weapon(session)
  if source == "entry" then message.entryId = "previous-entry" end
  if source == "entry" or source == "voyage" then message.voyageId = "previous-voyage" end
  if source == "connection" then message.connectionEpoch = session.connectionEpoch - 1 end
  if event == "steer" then return steer(session, message) end

  local version = session.snapshotVersion
  local result
  if event == "begin" then
    result = registry.begin_intent(state, sender, message)
  else
    result = finish(state, message)
  end
  if not result then return "started", session.snapshotVersion ~= version end
  return result.reason or result.action, session.snapshotVersion ~= version
end

local rows = {}
for _, slot in ipairs({ "empty", "pending", "done" }) do
  for _, source in ipairs({ "current", "entry", "voyage", "connection" }) do
    for _, event in ipairs({ "begin", "finish", "steer", "reconnect" }) do
      if event ~= "reconnect" or source == "current" then
        local state, session = prepare(slot)
        local response, effect = step(state, session, source, event)
        rows[#rows + 1] = string.format(
          "[slot |-> %q, source |-> %q, event |-> %q, response |-> %q, after |-> %q, effect |-> %s]",
          slot, source, event, response, receipt_state(session), effect and "TRUE" or "FALSE")
      end
    end
  end
end
print("---- MODULE LuaEntry ----")
print("Transitions == {\n" .. table.concat(rows, ",\n") .. "\n}")
print("====")
