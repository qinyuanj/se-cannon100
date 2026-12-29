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
local cannon = assert(root:FindFirstChild("btn_fireCannon", true) or root:FindFirstChild("btn_火炮", true))
local torpedo = assert(root:FindFirstChild("btn_fireTorpedo", true) or root:FindFirstChild("btn_鱼雷", true))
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
local hud = main.combatHud
if hud then
  centers = table.concat({
    centers, coordinates("sprint", assert(root:FindFirstChild("btn_sprint", true))),
    coordinates("grape", assert(root:FindFirstChild("btn_ammoSlot_2", true))),
    coordinates("solid", assert(root:FindFirstChild("btn_ammoSlot_1", true))),
  }, " ")
end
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
  if aim.target then
    return string.format("aimMode=%s target=%.3f,%.3f,%.3f", aim.aimMode, aim.target.x, aim.target.y, aim.target.z)
  end
  return string.format("aimMode=%s dir=%.4f,%.4f rangeFraction=%.4f",
    aim.aimMode, aim.direction.x, aim.direction.z, aim.rangeFraction)
end

local motion, lastIntent
local function describe_motion()
  if not motion then return "frames=0" end
  return string.format("seq=%d..%d frames=%d joystick=%d wasd=%d moving=%d meters=%.3f from=%.3f,%.3f to=%.3f,%.3f"
    .. " leftFrames=%d rightFrames=%d",
    motion.firstSeq, motion.seq, motion.frames, motion.joystick, motion.wasd, motion.moving, motion.meters,
    motion.startX, motion.startZ, motion.x, motion.z, motion.leftFrames, motion.rightFrames)
end

local function describe_hud()
  if not hud then return "hud=false" end
  local view = hud:get_debug_snapshot()
  local effects = view.vfx
  local slots = {}
  for i, slot in ipairs(view.slots) do
    slots[i] = tostring(slot.ammoId) .. (slot.selected and "*" or slot.locked and "-" or "+")
  end
  return table.concat({
    "hud=" .. tostring(view.uiBuilt), "slots=" .. table.concat(slots, ","),
    "hp=" .. tostring(view.hp), "maxHp=" .. tostring(view.maxHp),
    "inHarbor=" .. tostring(view.inHarbor),
    "preview=" .. tostring(view.preview and view.preview.side or "none"),
    "cannonCd=" .. tostring(view.cannonCooldown), "torpedoCd=" .. tostring(view.torpedoCooldown),
    "sprintCd=" .. tostring(view.sprintCooldown), "sprintActive=" .. tostring(view.sprintActive),
    "shipActions=" .. tostring(view.shipActionRequests), "lastReason=" .. tostring(view.lastReason),
    "toast=" .. (hud.toastNode and hud.toastNode.Visible and hud.toastLabel.Text:gsub("%s+", "_") or "none"),
    "bars=" .. tostring(effects.nearbyHpBars), "bullets=" .. tostring(effects.activeProjectileCount),
    "launched=" .. tostring(effects.stats.spawnedProjectiles), "removed=" .. tostring(effects.stats.removedProjectiles),
    "floats=" .. tostring(effects.activeFloatCount), "effects=" .. tostring(effects.activeEffectCount),
  }, " ")
end

local function read()
  local aim = presentation.weaponPreview:now()
  return string.format("%s %s active=%s began=%d moved=%d ended=%d intents=%d cancelEnds=%d %s %s %s %s",
    prefix, centers, aim and aim.weapon or "none", counts.began, counts.moved, counts.ended, counts.intents,
    counts.cancelEnds, describe_aim(aim), describe_motion(), lastIntent or "lastWeapon=none", describe_hud())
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
      frames = 0, joystick = 0, wasd = 0, moving = 0, meters = 0, leftFrames = 0, rightFrames = 0,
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
  local preview = hud and hud.currentPreview
  if preview and hud.reticleNode.Visible and hud.reticleLabel.Visible then
    local marker, target = hud.reticleNode.Position, preview.surfaceTarget
    local errorXZ = (marker.x - target.x) ^ 2 + (marker.z - target.z) ^ 2
    if errorXZ < 0.002 ^ 2 then
      local text = hud.reticleLabel.Text
      if preview.side == "left" and text:find("左舷", 1, true) then motion.leftFrames = motion.leftFrames + 1 end
      if preview.side == "right" and text:find("右舷", 1, true) then motion.rightFrames = motion.rightFrames + 1 end
    end
  end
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
  lastIntent = string.format("operationId=%s reason=%s lastWeapon=%s lastMode=%s",
    tostring(event.operationId), tostring(event.reason), intent.weapon, intent.aimMode)
  if intent.target then
    lastIntent = lastIntent .. string.format(" lastTarget=%.3f,%.3f,%.3f", intent.target.x, intent.target.y, intent.target.z)
  else
    lastIntent = lastIntent .. string.format(" lastDir=%.4f,%.4f lastFraction=%.4f",
      intent.direction.x, intent.direction.z, intent.rangeFraction)
  end
  log("INTENT", "n=" .. counts.intents .. " " .. lastIntent)
end)

local cameraService = game:GetService("CameraService")
local world = game:GetService("World")
local camera, previousYaw
local rendered = { cannon = 0, counter = 0, torpedo = 0, maxError = 0, splitDamage = false, torpedoDamage = false }
local sampled = {}

local function mesh_error(item)
  if not item or item.root.Parent ~= world then return end
  local mesh = item.root:FindFirstChildWhichIsA("WorldUnit", true)
  if not mesh or not mesh.ModelVisible or mesh.CanCollide or mesh.CanQuery then return end
  local actual = mesh:GetPivot().Position
  local _, visible = cameraService:WorldToViewportPoint(actual)
  if not visible then return end
  local p = item.position
  return (actual - Vector3.New(p.x, p.y, p.z)).Magnitude
end

local function face_north()
  camera = cameraService.LiveCamera
  previousYaw = previousYaw or camera.Yaw
  camera.Yaw = 0
  listen(run.Heartbeat, function()
    local first
    for _, item in ipairs(hud.vfx.floats) do
      local label = item.label
      if item.targetId ~= state.boundVoyageId and item.node.Visible and label.Visible then
        if label.Text == "-40" then
          if first and math.abs(label.Position.x - first.Position.x) >= (label.Size.x + first.Size.x) / 2 then
            rendered.splitDamage = true
          end
          first = label
        elseif label.Text == "-100" then
          rendered.torpedoDamage = true
        end
      end
    end
    for key, item in pairs(hud.vfx.projectiles) do
      local delta = mesh_error(item)
      if delta then
        rendered.maxError = math.max(rendered.maxError, delta)
        if not sampled[key] then
          sampled[key] = true
          local group = item.salvo.voyageId == state.boundVoyageId and item.salvo.weapon or "counter"
          rendered[group] = rendered[group] + 1
        end
      end
    end
  end)
  return tostring(previousYaw)
end

local function duel_view()
  local own = presentation:get_bound_ship_unit()
  local _, ownVisible = cameraService:WorldToViewportPoint(own:GetPivot().Position)
  for id, visual in pairs(hud.vfx.shipVisuals) do
    if id ~= state.boundVoyageId and visual.hull and visual.barNode and visual.hpLabel then
      local point, visible = cameraService:WorldToViewportPoint(visual.hull:GetPivot().Position)
      local _, barVisible = cameraService:WorldToViewportPoint(visual.barNode.Position)
      local model = visual.handle and visual.handle.rootUnit
      return string.format("M1_VIEW bot=%s self=%s hull=%s bar=%s model=%s hp=%s px=%.0f,%.0f yaw=%.1f"
        .. " cannon=%d counter=%d torpedo=%d maxError=%.6f texts=%d splitDamage=%s torpedoDamage=%s",
        id, tostring(ownVisible), tostring(visible), tostring(barVisible),
        tostring(model and model.Parent == visual.hull and not visual.hull.ModelVisible),
        visual.hpLabel.Text:gsub("%s+", ""), point.x, point.y, cameraService.LiveCamera.Yaw,
        rendered.cannon, rendered.counter, rendered.torpedo, rendered.maxError, hud.vfx.stats.damageTexts,
        tostring(rendered.splitDamage), tostring(rendered.torpedoDamage))
    end
  end
  return "M1_VIEW bot=none"
end

local function late_salvo()
  local stats = require("common.domain.ship_stats").resolve({})
  local now = (main.gmClock and main.gmClock.now() or world:GetServerTime())
  local pose = { position = presentation:get_bound_ship_unit():GetPivot().Position, headingDeg = 0, voyageId = "late" }
  local shot = require("common.domain.ballistics").project(stats, pose,
    { weapon = "cannon", aimMode = "tap" }, now - 0.5, "late")
  local original = shot.salvo.inFlight
  shot.salvo.inFlight = { 2, 3 }
  local flashes = hud.vfx.stats.muzzleFlashes
  local actions = hud:play_salvo(shot.salvo, now)
  assert(#actions == 2 and hud.vfx.stats.muzzleFlashes == flashes and #hud.vfx.floats == 0, "迟到重播了旧反馈")
  assert(not hud.vfx.projectiles["late:1"], "已命中的首发重新出现")
  for i, action in ipairs(actions) do
    assert(action.type == "spawn_projectile" and action.index == i + 1
      and math.abs(action.progress - 0.4) < 1e-5, "补现弹序或进度不符")
    local delta = mesh_error(hud.vfx.projectiles["late:" .. action.index])
    assert(delta and delta < 0.002, "补现弹体未正确挂接")
  end
  shot.salvo.inFlight = original
  local stale = hud:play_salvo(shot.salvo, now)
  assert(#stale == 0 and not hud.vfx.projectiles["late:1"], "旧回执重新生成已结束弹")
  return "M1_LATE progress=0.4 indices=2,3 muzzle=0 floats=0 stale=0"
end

local function stop()
  if previousYaw then camera.Yaw = previousYaw end
  local report = read()
  for _, connection in ipairs(connections) do connection:Disconnect() end
  releases:dispose()
  previews:dispose()
  main.weaponProbe = nil
  print("RESULT " .. report)
  return report
end

listen(panel.Destroying, stop)
main.weaponProbe = { read = read, stop = stop, face_north = face_north, duel_view = duel_view, late_salvo = late_salvo }
print("BEGIN " .. read())
local current = presentation.weaponPreview:now()
if current then record_aim(current) end
return read()
