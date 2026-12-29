-- 只读已按 play_session 和双端运行号核验过的同机 Studio 日志。
-- 服务端世界时刻仅用作边界编号，帧和边界的时间都取自日志毫秒戳。
local STEADY_TOLERANCE_SECONDS = 0.0005

-- 稳态起点后每个窗口都有结束标记，只有 on 窗进入帧率回执。按原序校验，避免跨窗合并掩盖停顿。
local function covers_windows(spans, boundaries, start, windows, steadySeconds)
  if not start or not windows or not steadySeconds then return false end
  local index, total = 1, 0
  while spans[index] and spans[index].phase ~= "autoAim" do index = index + 1 end
  for row in (windows .. ","):gmatch("([^,]*),") do
    local seconds, mode = row:match("^(%d+%.%d+):%d+:%d+:%d+:(%a+)$")
    local first, last = boundaries[start], boundaries[start + 1]
    if not last or last <= first or string.format("%.3f", last - first) ~= seconds then return false end
    if mode == "on" then
      local span = spans[index]
      if not span or span.phase ~= "autoAim" or span.startAt ~= first or span.endAt ~= last then return false end
      total = total + (last - first)
      index = index + 1
    elseif mode ~= "off" then
      return false
    end
    start = start + 1
  end
  return start == #boundaries and index > #spans and total > 0
    and math.abs(total - steadySeconds) <= STEADY_TOLERANCE_SECONDS
end

local function from_log(lines, bounds, expectedFrames, windows, steadySeconds)
  local clock = dofile("tools/e2e/m2_load_client.lua")
  local markers, count = {}, 0
  local boundaries, steadyStart = {}, nil
  for line in lines do
    local hour, minute, second, ms, side, kind, value =
      line:match('^%[(%d%d):(%d%d):(%d%d)%.(%d%d%d)%] %[info/(%a+)%] "M2_(%u+) ([%d%.eE+%-]+)"%s*$')
    local at = hour and (hour * 3600 + minute * 60 + second + ms / 1000)
    if kind == "FRAME" and side == "client" then
      count = count + 1
      if tonumber(value) ~= count then return nil, "missing_frames" end
      clock.observe(at, true)
    elseif kind == "BOUND" and side == "server" then
      local id = tonumber(value)
      if not id or markers[id] then return nil, "invalid_bounds" end
      markers[id] = at
      boundaries[#boundaries + 1] = id
      clock.observe(at, false)
    elseif line:find('[info/server] "M2_LOAD STEADY ', 1, true) then
      if steadyStart or #boundaries == 0 then return nil, "invalid_bounds" end
      steadyStart = #boundaries
    end
  end
  if count ~= expectedFrames then return nil, "missing_frames" end
  local source = clock.spans(bounds)
  if #source == 0 then return nil, "missing_bounds" end
  if steadyStart or windows or source[#source].phase == "autoAim" then
    if not covers_windows(source, boundaries, steadyStart, windows, steadySeconds) then
      return nil, "window_mismatch"
    end
  end
  local spans = {}
  for _, span in ipairs(source) do
    local first, last = markers[span.startAt], markers[span.endAt]
    if not first or not last then return nil, "missing_bounds" end
    if last <= first then return nil, "clock_reversed" end
    spans[#spans + 1] = string.format("%s:%.3f:%.3f", span.phase, first, last)
  end
  return clock.report(table.concat(spans, ","))
end

if ... == "tools.e2e.m2_studio_frames" then return from_log end
local path, bounds, total, windows, steadySeconds = ...
local result, reason = from_log(io.lines(path), bounds, tonumber(total), windows, tonumber(steadySeconds))
print("M2_LOG " .. (result or "error=" .. reason))
