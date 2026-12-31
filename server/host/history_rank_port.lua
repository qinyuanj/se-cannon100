-- 宿主 ArchiveService 自定义存档与 RankService 内嵌榜薄端口。
-- 异步任务只经 Task:Spawn 调度；Task 缺失时返回 false，绝不回退到当前帧同步调用。
local history = require("common.domain.history_rank_schema")

local history_rank_port = {}
local PortMethods = {}
PortMethods.__index = PortMethods

local function resolve_service(gameObject, name)
  if gameObject == nil then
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

local function is_not_configured(reason)
  return reason == "archive_not_configured"
end

function history_rank_port.new(config)
  local cfg = type(config) == "table" and config or {}
  local gameObject = cfg.game
  if gameObject == nil and game ~= nil then
    gameObject = game
  end
  return setmetatable({
    game = gameObject,
    archiveIds = {},
  }, PortMethods)
end

function PortMethods:_service(name)
  return resolve_service(self.game, name)
end

---@param archiveName string
---@return integer?, string?
function PortMethods:resolve_archive_id(archiveName)
  if type(archiveName) ~= "string" or archiveName == "" then
    return nil, "archive_unavailable"
  end
  local cached = self.archiveIds[archiveName]
  if cached ~= nil then
    return cached, nil
  end
  local service = self:_service("ArchiveService")
  if service == nil or type(service.GetCustomArchiveIdByName) ~= "function" then
    return nil, "archive_service_unavailable"
  end
  local ok, archiveId = pcall(function()
    return service:GetCustomArchiveIdByName(archiveName)
  end)
  if not ok then
    return nil, tostring(archiveId)
  end
  if archiveId == nil then
    return nil, "archive_not_configured"
  end
  if not history.is_valid_integer(archiveId) or archiveId < 0 then
    return nil, "archive_not_configured"
  end
  local id = math.floor(archiveId)
  self.archiveIds[archiveName] = id
  return id, nil
end

---@param playerRef any
---@param archiveName string
---@return string, any
function PortMethods:read_archive(playerRef, archiveName)
  local archiveId, reason = self:resolve_archive_id(archiveName)
  if archiveId == nil then
    return is_not_configured(reason) and "not_configured" or "unavailable", reason
  end
  local service = self:_service("ArchiveService")
  if service == nil or type(service.GetCustomArchive) ~= "function" then
    return "unavailable", "archive_service_unavailable"
  end
  local ok, value = pcall(function()
    return service:GetCustomArchive(playerRef, archiveId)
  end)
  if not ok then
    return "unavailable", tostring(value)
  end
  return "ok", value
end

---@param playerRef any
---@param archiveName string
---@param encodedValue integer
---@return string, any
function PortMethods:write_archive(playerRef, archiveName, encodedValue)
  if not history.validate_board_value(archiveName, encodedValue) then
    return "unavailable", "invalid_archive_value"
  end
  local archiveId, reason = self:resolve_archive_id(archiveName)
  if archiveId == nil then
    return is_not_configured(reason) and "not_configured" or "unavailable", reason
  end
  local service = self:_service("ArchiveService")
  if service == nil or type(service.SetCustomArchive) ~= "function" then
    return "unavailable", "archive_service_unavailable"
  end
  local ok, written = pcall(function()
    return service:SetCustomArchive(playerRef, archiveId, encodedValue)
  end)
  if not ok then
    return "unavailable", tostring(written)
  end
  if written == false then
    return "unavailable", "archive_write_rejected"
  end
  return "ok", true
end

---@param archiveName string
---@param limit integer
---@return string, any
function PortMethods:fetch_embed_rank(archiveName, limit)
  local archiveId, reason = self:resolve_archive_id(archiveName)
  if archiveId == nil then
    return is_not_configured(reason) and "not_configured" or "unavailable", reason
  end
  local service = self:_service("RankService")
  if service == nil or type(service.GetEmbedRankListAsync) ~= "function" then
    return "unavailable", "rank_service_unavailable"
  end
  local ok, rows = pcall(function()
    return service:GetEmbedRankListAsync("archive", tostring(archiveId), true)
  end)
  if not ok then
    return "unavailable", tostring(rows)
  end
  if type(rows) ~= "table" then
    return "unavailable", "invalid_rank_rows"
  end
  local size = 0
  for index in pairs(rows) do
    if type(index) ~= "number" or index < 1 or index > #rows or index ~= math.floor(index) then
      return "unavailable", "invalid_rank_rows"
    end
    size = size + 1
  end
  if size ~= #rows then
    return "unavailable", "invalid_rank_rows"
  end
  local maxRows = history.is_valid_integer(limit) and limit > 0 and math.floor(limit)
    or history.EMBED_RANK_LIMIT
  local bounded = {}
  for index = 1, math.min(#rows, maxRows) do
    bounded[index] = rows[index]
  end
  return "ok", bounded
end

---@param rankKey string
---@return string, any
function PortMethods:resolve_display_name(rankKey)
  if type(rankKey) ~= "string" or rankKey == "" then
    return "unavailable", "invalid_rank_key"
  end
  local players = self:_service("Players")
  if players == nil or type(players.GetNameFromUserIdAsync) ~= "function" then
    return "unavailable", "players_service_unavailable"
  end
  local ok, name = pcall(function()
    return players:GetNameFromUserIdAsync(rankKey)
  end)
  if not ok then
    return "unavailable", tostring(name)
  end
  if not history.is_valid_display_name(name) or name == rankKey then
    return "unavailable", "name_not_found"
  end
  return "ok", name
end

---@param accountKey string
---@return any
function PortMethods:get_player(accountKey)
  if type(accountKey) ~= "string" or accountKey == "" then
    return nil
  end
  local players = self:_service("Players")
  if players == nil or type(players.GetPlayerByUserId) ~= "function" then
    return nil
  end
  local ok, player = pcall(function()
    return players:GetPlayerByUserId(accountKey)
  end)
  if ok then
    return player
  end
  return nil
end

---仅通过 Task:Spawn 执行异步任务；失败不执行 fn，确保不会退回同步查询或写盘。
---@param fn fun()
---@return boolean
function PortMethods:spawn(fn)
  if type(fn) ~= "function" then
    return false
  end
  local taskService = self:_service("Task")
  if taskService == nil or type(taskService.Spawn) ~= "function"
    or type(taskService.Wait) ~= "function" then
    return false
  end
  local waitFailed = false
  local ok, result = pcall(function()
    return taskService:Spawn(function()
      local waited = pcall(taskService.Wait, taskService, 0)
      if not waited then
        waitFailed = true
        return
      end
      local ran, err = pcall(fn)
      if not ran then
        print("[se-cannon100] history async task failed: " .. tostring(err))
      end
    end)
  end)
  if not ok or result == false or waitFailed then
    return false
  end
  return true
end

return history_rank_port
