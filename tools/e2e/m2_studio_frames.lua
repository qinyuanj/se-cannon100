-- 只读已按 play_session 和双端运行号核验过的同机 Studio 日志。
-- 服务端世界时刻仅用作边界编号，帧和边界的时间都取自日志毫秒戳。
local function from_log(lines, bounds, expectedFrames)
  local clock = dofile("tools/e2e/m2_load_client.lua")
  local markers, count = {}, 0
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
      clock.observe(at, false)
    end
  end
  if count ~= expectedFrames then return nil, "missing_frames" end
  local spans = {}
  for _, span in ipairs(clock.spans(bounds)) do
    local first, last = markers[span.startAt], markers[span.endAt]
    if not first or not last then return nil, "missing_bounds" end
    if last <= first then return nil, "clock_reversed" end
    spans[#spans + 1] = string.format("%s:%.3f:%.3f", span.phase, first, last)
  end
  if #spans == 0 then return nil, "missing_bounds" end
  return clock.report(table.concat(spans, ","))
end

if ... == "tools.e2e.m2_studio_frames" then return from_log end
local path, bounds, total = ...
local result, reason = from_log(io.lines(path), bounds, tonumber(total))
print("M2_LOG " .. (result or "error=" .. reason))
