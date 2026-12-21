-- 测试支撑层：只提供环境事实与最少落盘助手，不承载断言；纯 Lua/lfs，不依赖 tools.seam。
local lfs = require("lfs")

local M = {}

local BACKSLASH = string.char(92)

function M.normalize(path)
  if path == nil then return nil end
  return (tostring(path):gsub(BACKSLASH, "/"))
end

function M.exists(path)
  if path == nil then return false end
  return lfs.attributes(tostring(path)) ~= nil
end

local function is_dir(path)
  return lfs.attributes(tostring(path), "mode") == "directory"
end

-- 仓库根：从 cwd 向上找到同时含 .busted 与 AGENTS.md 的目录。
function M.repo_root()
  if M._root then return M._root end
  local dir = M.normalize(lfs.currentdir())
  while dir and dir ~= "" do
    if M.exists(dir .. "/.busted") and M.exists(dir .. "/AGENTS.md") then
      M._root = dir
      return dir
    end
    local parent = dir:match("^(.*)/[^/]+$")
    if not parent or parent == dir then break end
    dir = parent
  end
  M._root = M.normalize(lfs.currentdir())
  return M._root
end

local temp_counter = 0

-- 进程标记：分片并跑时不同进程不能算出同一个临时目录名（先建的会被另一个进程删掉）。
local PROCESS_TOKEN = os.getenv("SE_TEST_PROCESS")
  or string.format("%d", math.floor(os.clock() * 1000 + 0.5))

-- 在仓库 tmp/ 下建一个唯一临时目录并返回其正斜杠路径；调用方用例结束负责 rmrf。
function M.temp_dir()
  local base = M.repo_root() .. "/tmp"
  M.mkdirp(base)
  for _ = 1, 1000 do
    temp_counter = temp_counter + 1
    local dir = string.format("%s/fs-fixture-%d-%s-%d", base, os.time(), PROCESS_TOKEN, temp_counter)
    if lfs.mkdir(dir) then return dir end
  end
  error(string.format("fs_fixture.temp_dir: 无法在 %s 下创建临时目录", base), 0)
end

function M.slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local body = f:read("a")
  f:close()
  return body
end

function M.mkdirp(path)
  path = M.normalize(path)
  if path == "" or is_dir(path) then return end
  if path:match("^%a:/?$") then return end
  local parent = path:match("^(.*)/[^/]*$")
  if parent and parent ~= "" and parent ~= path then M.mkdirp(parent) end
  lfs.mkdir(path)
end

function M.write_file(path, body)
  path = M.normalize(path)
  local dir = path:match("^(.*)/[^/]*$")
  if dir then M.mkdirp(dir) end
  local f = assert(io.open(path, "wb"), path .. " 建不出来")
  f:write(body)
  f:close()
end

local function rmrf(path)
  local mode = lfs.symlinkattributes(path, "mode")
  if mode == nil then return end
  if mode == "directory" then
    local names = {}
    local ok, iter, state, ctrl = pcall(lfs.dir, path)
    if ok then
      for name in iter, state, ctrl do
        if name ~= "." and name ~= ".." then names[#names + 1] = name end
      end
    end
    for _, name in ipairs(names) do rmrf(path .. "/" .. name) end
    lfs.rmdir(path)
  else
    os.remove(path)
  end
end

function M.rmrf(path)
  if path == nil then return end
  rmrf(M.normalize(path))
end

-- 目录一级条目名，按名排序；目录不存在返回空表。
function M.list_dir(dir)
  local out = {}
  if not is_dir(dir) then return out end
  local ok, iter, state, ctrl = pcall(lfs.dir, dir)
  if not ok then return out end
  for name in iter, state, ctrl do
    if name ~= "." and name ~= ".." then out[#out + 1] = name end
  end
  table.sort(out)
  return out
end

return M
