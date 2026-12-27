-- 正常入口出船后用客户端 exec --file 注入。再次注入查询同轮计数，调用
-- require("client.main").weaponProbe.stop() 结束记录并撤销探针监听。
local run = game:GetService("RunService")
if not run:IsStudio() or not run:IsClient() then return "M1_A3 unavailable" end
local main = require("client.main")
if main.weaponProbe then return main.weaponProbe.read() end

local input = game:GetService("UserInputService")
local manager = game:GetService("Players").LocalPlayer.PlayerGui.EuiManager
local root = manager:GetRootNode()
local presentation = main.shipPresentation
local state = presentation.state
local panel = assert(root:FindFirstChild("panel_武器", true), "请等本次出船可操控后再注入")
local cannon = assert(root:FindFirstChild("btn_火炮", true))
local torpedo = assert(root:FindFirstChild("btn_鱼雷", true))
local cancel = assert(root:FindFirstChild("btn_取消瞄准", true))
local prefix = string.format("M1_A3 run=%s entry=%s voyage=%s",
  main.runtime.banner.runId, state.boundEntryId, state.boundVoyageId)

local function coordinates(name, node)
  local ui = node:GetWorldPosition()
  local screen = input:ConvertUIToScreenPosition(ui)
  return string.format("%s_ui=%.1f,%.1f %s_px=%.0f,%.0f", name, ui.x, ui.y, name, screen.x, screen.y)
end

local centers = table.concat({
  coordinates("cannon", cannon), coordinates("torpedo", torpedo), coordinates("cancel", cancel),
}, " ")
local counts = { began = 0, moved = 0, ended = 0, intents = 0, cancelEnds = 0 }
local connections = {}
local function listen(signal, fn)
  connections[#connections + 1] = signal:Connect(fn)
end

local function log(kind, fields)
  print(string.format("%s time=%.3f %s %s", prefix, main.runtime.elapsedSeconds, kind, fields))
end

local function describe_aim(aim)
  if not aim then return "aimMode=none" end
  if aim.cancelled then return "aimMode=cancel" end
  return string.format("aimMode=%s dir=%.4f,%.4f rangeFraction=%.4f",
    aim.aimMode, aim.direction.x, aim.direction.z, aim.rangeFraction)
end

local motion, lastIntent
local function describe_motion()
  if not motion then return "frames=0" end
  return string.format("seq=%d..%d frames=%d joystick=%d wasd=%d moving=%d meters=%.3f from=%.3f,%.3f to=%.3f,%.3f",
    motion.firstSeq, motion.seq, motion.frames, motion.joystick, motion.wasd, motion.moving, motion.meters,
    motion.startX, motion.startZ, motion.x, motion.z)
end

local function read()
  local aim = presentation.weaponPreview:now()
  return string.format("%s %s active=%s began=%d moved=%d ended=%d intents=%d cancelEnds=%d %s %s %s",
    prefix, centers, aim and aim.weapon or "none", counts.began, counts.moved, counts.ended, counts.intents,
    counts.cancelEnds, describe_aim(aim), describe_motion(), lastIntent or "lastWeapon=none")
end

local function record_aim(aim)
  if not aim then
    if motion then motion.active = false end
    log("CLEAR", describe_motion())
    return
  end
  if not motion or not motion.active then
    local position = presentation:get_bound_ship_unit():GetPivot().Position
    motion = {
      active = true, firstSeq = state.mapper.inputSeq, seq = state.mapper.inputSeq,
      frames = 0, joystick = 0, wasd = 0, moving = 0, meters = 0,
      startX = position.x, startZ = position.z, x = position.x, z = position.z,
    }
  end
  log("PREVIEW", "weapon=" .. aim.weapon .. " " .. describe_aim(aim))
end

local previews = presentation.weaponPreview:subscribe(record_aim)
listen(input.JoystickStart, function() log("JOYSTICK", "phase=start") end)
listen(input.JoystickEnd, function() log("JOYSTICK", "phase=end") end)
listen(input.JoystickMove, function(x, y, length)
  log("JOYSTICK", string.format("phase=move x=%.3f y=%.3f length=%.3f", x, y, length))
end)

-- 只在预览存在的心跳采样。输入、已下发操船状态与船体实际位移分别计数。
listen(run.Heartbeat, function()
  if not motion or not motion.active then return end
  local position = presentation:get_bound_ship_unit():GetPivot().Position
  local dx, dz = position.x - motion.x, position.z - motion.z
  motion.meters = motion.meters + math.sqrt(dx * dx + dz * dz)
  motion.x, motion.z = position.x, position.z
  motion.frames = motion.frames + 1
  local held = input:IsKeyDown(Enums.KeyCode.W) or input:IsKeyDown(Enums.KeyCode.A)
    or input:IsKeyDown(Enums.KeyCode.S) or input:IsKeyDown(Enums.KeyCode.D)
  local length = input:GetJoystickMoveLength()
  if held then motion.wasd = motion.wasd + 1 end
  if length > state.mapper.deadzone then motion.joystick = motion.joystick + 1 end
  if state.mapper.lastSentMoving then motion.moving = motion.moving + 1 end
  if motion.seq ~= state.mapper.inputSeq then
    motion.seq = state.mapper.inputSeq
    log("CONTROL", string.format("seq=%d moving=%s joystick=%.3f wasd=%s pos=%.3f,%.3f",
      motion.seq, tostring(state.mapper.lastSentMoving), length, tostring(held), motion.x, motion.z))
  end
end)

local function observe(button, weapon)
  local function record(phase, info, point)
    counts[phase] = counts[phase] + 1
    if phase == "ended" then
      local center = cancel:GetWorldPosition()
      if math.abs(point.x - center.x) <= cancel.Size.x / 2 and math.abs(point.y - center.y) <= cancel.Size.y / 2 then
        counts.cancelEnds = counts.cancelEnds + 1
      end
    end
    local screen = input:ConvertUIToScreenPosition(point)
    log("TOUCH", string.format("weapon=%s phase=%s id=%s ui=%.1f,%.1f px=%.0f,%.0f",
      weapon, phase, tostring(info.TouchID), point.x, point.y, screen.x, screen.y))
  end
  listen(button.OnTouchBegan, function(info) record("began", info, info.BeganPosition) end)
  listen(button.OnTouchMoved, function(info) record("moved", info, info.MovedPosition) end)
  listen(button.OnTouchEnded, function(info) record("ended", info, info.EndedPosition) end)
end

observe(cannon, "cannon")
observe(torpedo, "torpedo")
for _, name in ipairs({ "m0_sample_shop_panel", "m0_retry_sync_btn", "m0_reconcile_btn",
    "m0_auto_aim_buy_btn", "m0_auto_aim_toggle_btn", "m0_diamond_100_buy_btn" }) do
  local node = root:FindFirstChild(name, true)
  if node then
    listen(node.OnTouchBegan, function(info)
      log("SHOP", "node=" .. name .. " id=" .. tostring(info.TouchID))
    end)
  end
end

local releases = presentation.weaponReleased:subscribe(function(event)
  counts.intents = counts.intents + 1
  local intent = event.intent
  lastIntent = string.format("operationId=%s reason=%s lastWeapon=%s lastMode=%s lastDir=%.4f,%.4f lastFraction=%.4f",
    tostring(event.operationId), tostring(event.reason), intent.weapon, intent.aimMode,
    intent.direction.x, intent.direction.z, intent.rangeFraction)
  log("INTENT", "n=" .. counts.intents .. " " .. lastIntent)
end)

local function stop()
  local report = read()
  for _, connection in ipairs(connections) do connection:Disconnect() end
  releases:dispose()
  previews:dispose()
  main.weaponProbe = nil
  print("RESULT " .. report)
  return report
end

listen(panel.Destroying, stop)
main.weaponProbe = { read = read, stop = stop }
print("BEGIN " .. read())
local current = presentation.weaponPreview:now()
if current then record_aim(current) end
return read()
