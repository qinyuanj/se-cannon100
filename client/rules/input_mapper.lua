-- 客户端操控输入映射与序号状态机（纯 Lua，零引擎依赖）。
-- 不变式：输入相对相机水平朝向换算为单位方向与限幅力度；
-- 同一入场/出船内输入序号严格递增，松手或显式停止立即下发停止指令，保持指哪转哪、松手即停。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")

local input_mapper = {}

local EPSILON = constants.SHIP_DIRECTION_EPSILON
local TIME_EPSILON = 1e-9
local DIRECTION_CHANGE_THRESHOLD = 0.01
local THROTTLE_CHANGE_THRESHOLD = 0.02

local function is_finite_number(value)
  return type(value) == "number" and value == value and value ~= math.huge and value ~= -math.huge
end

local function is_non_empty_string(value)
  return type(value) == "string" and #value > 0
end

local function clamp(value, minValue, maxValue)
  if value < minValue then
    return minValue
  end
  if value > maxValue then
    return maxValue
  end
  return value
end

local function normalize_2d(x, z)
  local nx = is_finite_number(x) and x or 0
  local nz = is_finite_number(z) and z or 0
  local len = math.sqrt(nx * nx + nz * nz)
  if len <= EPSILON then
    return 0, 0, 0
  end
  return nx / len, nz / len, len
end

local function resolve_camera_basis(rawInput)
  local fwdX, fwdZ, fwdLen = 0, -1, 1
  if type(rawInput.cameraForward) == "table" then
    local fx, fz, len = normalize_2d(rawInput.cameraForward.x, rawInput.cameraForward.z)
    if len > EPSILON then
      fwdX, fwdZ, fwdLen = fx, fz, len
    end
  elseif is_finite_number(rawInput.cameraYawDeg) then
    local rad = math.rad(rawInput.cameraYawDeg)
    fwdX = math.sin(rad)
    fwdZ = math.cos(rad)
    fwdLen = 1
  end

  if fwdLen <= EPSILON then
    fwdX, fwdZ = 0, -1
  end

  local rightX, rightZ = -fwdZ, fwdX
  if type(rawInput.cameraRight) == "table" then
    local rx, rz, rLen = normalize_2d(rawInput.cameraRight.x, rawInput.cameraRight.z)
    if rLen > EPSILON then
      rightX, rightZ = rx, rz
    end
  end

  return fwdX, fwdZ, rightX, rightZ
end

-- 航行与瞄准共用水平相机基，二者各自管理触点和操作序号。
function input_mapper.world_direction(rawInput, localRight, localForward)
  local fwdX, fwdZ, rightX, rightZ = resolve_camera_basis(rawInput)
  return normalize_2d(fwdX * localForward + rightX * localRight, fwdZ * localForward + rightZ * localRight)
end

local function extract_local_stick(rawInput, deadzone)
  if type(rawInput.joystick) == "table" then
    local jx = is_finite_number(rawInput.joystick.x) and rawInput.joystick.x or 0
    local jy = is_finite_number(rawInput.joystick.y) and rawInput.joystick.y or 0
    local nx, ny, vecLen = normalize_2d(jx, jy)
    local rawLen = is_finite_number(rawInput.joystick.length) and rawInput.joystick.length or vecLen
    local mag = clamp(rawLen, constants.SHIP_MIN_THROTTLE, constants.SHIP_MAX_THROTTLE)
    if vecLen > EPSILON and mag > deadzone then
      return nx, ny, mag, "joystick"
    end
  end

  if type(rawInput.keys) == "table" then
    local keys = rawInput.keys
    local rightAxis = (keys.right and 1 or 0) - (keys.left and 1 or 0)
    local forwardAxis = (keys.forward and 1 or 0) - (keys.backward and 1 or 0)
    local nx, ny, len = normalize_2d(rightAxis, forwardAxis)
    if len > EPSILON then
      return nx, ny, constants.SHIP_MAX_THROTTLE, "keyboard"
    end
  end

  return 0, 0, 0
end

local function next_seq(state)
  state.inputSeq = state.inputSeq + 1
  return state.inputSeq
end

function input_mapper.new(config)
  local cfg = type(config) == "table" and config or {}
  return {
    deadzone = is_finite_number(cfg.deadzone) and cfg.deadzone >= 0
      and cfg.deadzone or constants.SHIP_INPUT_DEADZONE,
    keepAliveSeconds = is_finite_number(cfg.keepAliveSeconds) and cfg.keepAliveSeconds > 0
      and cfg.keepAliveSeconds or constants.CONTROL_INPUT_KEEPALIVE_SECONDS,
    entryId = nil,
    voyageId = nil,
    connectionEpoch = nil,
    inputSeq = 0,
    lastSentMoving = false,
    lastSentDirX = 0,
    lastSentDirZ = 0,
    lastSentThrottle = 0,
    lastSentAtSeconds = nil,
  }
end

function input_mapper.set_connection_epoch(state, connectionEpoch)
  if type(connectionEpoch) == "number" and connectionEpoch >= 1 and math.type(connectionEpoch) == "integer" then
    state.connectionEpoch = connectionEpoch
  end
  return state.connectionEpoch
end

function input_mapper.bind_ship(state, entryId, voyageId, connectionEpoch)
  if not is_non_empty_string(entryId) or not is_non_empty_string(voyageId) then
    return { action = "invalid_binding" }
  end
  input_mapper.set_connection_epoch(state, connectionEpoch)
  if state.entryId == entryId and state.voyageId == voyageId then
    return { action = "kept", entryId = entryId, voyageId = voyageId, inputSeq = state.inputSeq }
  end

  state.entryId = entryId
  state.voyageId = voyageId
  state.inputSeq = 0
  state.lastSentMoving = false
  state.lastSentDirX = 0
  state.lastSentDirZ = 0
  state.lastSentThrottle = 0
  state.lastSentAtSeconds = nil
  return { action = "bound", entryId = entryId, voyageId = voyageId, inputSeq = 0 }
end

function input_mapper.unbind_ship(state)
  state.entryId = nil
  state.voyageId = nil
  state.connectionEpoch = nil
  state.inputSeq = 0
  state.lastSentMoving = false
  state.lastSentDirX = 0
  state.lastSentDirZ = 0
  state.lastSentThrottle = 0
  state.lastSentAtSeconds = nil
  return { action = "unbound" }
end

function input_mapper.submit_stop(state, nowSeconds)
  if not state.entryId or not state.voyageId then
    return { action = "blocked_not_bound" }
  end
  local now = is_finite_number(nowSeconds) and nowSeconds or 0
  local seq = next_seq(state)
  state.lastSentMoving = false
  state.lastSentDirX = 0
  state.lastSentDirZ = 0
  state.lastSentThrottle = 0
  state.lastSentAtSeconds = now
  return {
    action = "send_control_input",
    message = protocol.build_control_input({
      entryId = state.entryId,
      voyageId = state.voyageId,
      connectionEpoch = state.connectionEpoch,
      inputSeq = seq,
      dirX = 0,
      dirZ = 0,
      throttle = 0,
      isStop = true,
    }),
  }
end

function input_mapper.sample(state, rawInput, nowSeconds)
  if not state.entryId or not state.voyageId then
    return { action = "blocked_not_bound" }
  end
  local input = type(rawInput) == "table" and rawInput or {}
  local now = is_finite_number(nowSeconds) and nowSeconds or 0

  if input.forceStop == true then
    return input_mapper.submit_stop(state, now)
  end

  local localRight, localForward, throttle, inputSource = extract_local_stick(input, state.deadzone)
  -- 用操船实际采用的本地方向显示舵盘，避开相机旋转与网络节流。
  state.stickX, state.stickY = localRight * throttle, localForward * throttle
  if throttle <= 0 then
    if state.lastSentMoving then
      return input_mapper.submit_stop(state, now)
    end
    return { action = "noop" }
  end

  local dirX, dirZ, worldLen = input_mapper.world_direction(input, localRight, localForward)
  if worldLen <= EPSILON then
    if state.lastSentMoving then
      return input_mapper.submit_stop(state, now)
    end
    return { action = "noop" }
  end

  local dirChanged = not state.lastSentMoving
    or math.abs(dirX - state.lastSentDirX) >= DIRECTION_CHANGE_THRESHOLD
    or math.abs(dirZ - state.lastSentDirZ) >= DIRECTION_CHANGE_THRESHOLD
    or math.abs(throttle - state.lastSentThrottle) >= THROTTLE_CHANGE_THRESHOLD
  local keepAliveDue = state.lastSentAtSeconds == nil
    or (now - state.lastSentAtSeconds) + TIME_EPSILON >= state.keepAliveSeconds

  if not dirChanged and not keepAliveDue then
    return { action = "noop" }
  end

  local seq = next_seq(state)
  state.lastSentMoving = true
  state.lastSentDirX = dirX
  state.lastSentDirZ = dirZ
  state.lastSentThrottle = throttle
  state.lastSentAtSeconds = now

  return {
    action = "send_control_input",
    inputSource = inputSource,
    message = protocol.build_control_input({
      entryId = state.entryId,
      voyageId = state.voyageId,
      connectionEpoch = state.connectionEpoch,
      inputSeq = seq,
      dirX = dirX,
      dirZ = dirZ,
      throttle = throttle,
      isStop = false,
    }),
  }
end

return input_mapper
