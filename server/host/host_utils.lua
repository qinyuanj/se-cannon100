-- 服务端引擎装配层公共辅助：统一安全回调、断连、时间读取、玩家列表兼容排序与 RemoteEvent 挂载。
local host_utils = {}

function host_utils.safe_call(fn, ...)
  if type(fn) == "function" then
    return fn(...)
  end
  return nil
end

function host_utils.disconnect_list(connections)
  if type(connections) ~= "table" then
    return
  end
  for index = #connections, 1, -1 do
    local conn = connections[index]
    if conn and conn.Disconnect then
      conn:Disconnect()
    end
    connections[index] = nil
  end
end

function host_utils.server_now(world, fallbackSeconds)
  if world and world.GetServerTime then
    local ok, now = pcall(world.GetServerTime, world)
    if ok and type(now) == "number" and (fallbackSeconds == nil or now > 0) then
      return now
    end
  end
  return fallbackSeconds or 0
end

function host_utils.shallow_copy_hooks(hooks)
  local copied = {}
  if type(hooks) == "table" then
    for key, value in pairs(hooks) do
      copied[key] = value
    end
  end
  return copied
end

local function append_unique_player(list, seen, candidate)
  local kind = type(candidate)
  if kind ~= "Player" and kind ~= "table" and kind ~= "userdata" then
    return
  end
  local userId = candidate.UserId
  if userId == nil then
    return
  end
  local key = tostring(userId)
  if not seen[key] then
    seen[key] = true
    list[#list + 1] = {
      sortKey = key,
      player = candidate,
    }
  end
end

-- 兼容 Players:GetPlayers() 返回 table 或迭代器函数（见 EggyAPI.lua），并按 UserId 字典序稳定排序。
function host_utils.iter_players_sorted(playersService)
  local ordered = {}
  if not playersService or type(playersService.GetPlayers) ~= "function" then
    return ordered
  end
  local ok, first, iterState, iterInit = pcall(playersService.GetPlayers, playersService)
  if not ok or first == nil then
    return ordered
  end

  local entries = {}
  local seen = {}
  if type(first) == "table" then
    for _, player in pairs(first) do
      append_unique_player(entries, seen, player)
    end
  elseif type(first) == "function" then
    for keyOrPlayer, maybePlayer in first, iterState, iterInit do
      if maybePlayer ~= nil then
        append_unique_player(entries, seen, maybePlayer)
      else
        append_unique_player(entries, seen, keyOrPlayer)
      end
    end
  end

  table.sort(entries, function(a, b)
    return a.sortKey < b.sortKey
  end)

  for index = 1, #entries do
    ordered[index] = entries[index].player
  end
  return ordered
end

-- 服务端 RemoteEvent 挂入 ReplicatedStorage 共享容器（见 EggyAPI.lua），环境缺失容器时回退 RemoteEvent.New。
function host_utils.resolve_server_remote_event(eventName)
  local okSvc, replicatedStorage = pcall(function()
    return game:GetService("ReplicatedStorage")
  end)
  if okSvc and replicatedStorage then
    if type(replicatedStorage.FindFirstChild) == "function" then
      local existing = replicatedStorage:FindFirstChild(eventName)
      if existing then
        return existing
      end
    end
    local created = game:CreateUnit("RemoteEvent", {
      Name = eventName,
      Parent = replicatedStorage,
    })
    if created then
      return created
    end
  end
  if type(RemoteEvent) == "table" and type(RemoteEvent.New) == "function" then
    return RemoteEvent.New(eventName)
  end
  return nil
end

return host_utils
