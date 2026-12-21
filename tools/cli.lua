-- se-cannon 的唯一公开工具入口，仅依赖 Lua 5.4 标准库。
-- 用法：lua tools/cli.lua test full [--compact]

if _VERSION ~= "Lua 5.4" then
  io.stderr:write("tools/cli.lua 需要 Lua 5.4，当前为 " .. tostring(_VERSION) .. "\n")
  os.exit(1)
end

local M = {
  commands = {
    { name = "test", module = "tools.test", summary = "静态校验：test [full] [--compact]" },
  },
}

local loaded_as = ...
if loaded_as == "tools.cli" then
  return M
end

local function slash(path)
  return (path:gsub("\\", "/"))
end

local function is_absolute(path)
  return path:match("^%a:/") ~= nil or path:sub(1, 1) == "/"
end

local function collapse(path)
  path = slash(path)
  local drive = path:match("^%a:") or ""
  local rest = path:sub(#drive + 1)
  local absolute = rest:sub(1, 1) == "/"
  local parts = {}
  for part in rest:gmatch("[^/]+") do
    if part == ".." then
      if #parts > 0 and parts[#parts] ~= ".." then
        table.remove(parts)
      elseif not absolute then
        parts[#parts + 1] = part
      end
    elseif part ~= "." then
      parts[#parts + 1] = part
    end
  end
  return drive .. (absolute and "/" or "") .. table.concat(parts, "/")
end

local function current_directory()
  local is_windows = package.config:sub(1, 1) == "\\"
  local pipe = io.popen(is_windows and "cd" or "pwd", "r")
  if not pipe then return nil end
  local directory = pipe:read("*l")
  pipe:close()
  if not directory then return nil end
  return collapse(directory:gsub("\r$", ""))
end

local function repository_root(entry_path)
  local entry = slash(entry_path or "tools/cli.lua")
  local tools_dir = entry:match("^(.*)/[^/]*$") or "."
  local root = tools_dir:match("^(.*)/[^/]*$") or "."
  if root == "" then root = "/" end
  if not is_absolute(root) then
    local cwd = current_directory()
    if not cwd then error("无法确定当前目录") end
    root = cwd .. "/" .. root
  end
  return collapse(root)
end

local ROOT = repository_root(arg and arg[0])
package.path = ROOT .. "/?.lua;" .. ROOT .. "/?/init.lua;" .. package.path

local function usage()
  local lines = { "用法: lua tools/cli.lua <子命令> [参数...]", "", "子命令:" }
  for _, item in ipairs(M.commands) do
    lines[#lines + 1] = string.format("  %-8s %s", item.name, item.summary)
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "test full 只做静态校验，不含玩法、运行时或地图测试。"
  lines[#lines + 1] = "退出码: 0 通过；1 校验失败；2 用法或加载错误。"
  return table.concat(lines, "\n") .. "\n"
end

local name = arg[1]
if name == nil or name == "--help" or name == "-h" then
  io.write(usage())
  os.exit(0)
end

local entry
for _, item in ipairs(M.commands) do
  if item.name == name then entry = item end
end
if not entry then
  io.stderr:write("未知子命令: " .. name .. "\n\n" .. usage())
  os.exit(2)
end

local ok, module = pcall(require, entry.module)
if not ok or type(module) ~= "table" or type(module.main) ~= "function" then
  io.stderr:write("子命令加载失败: " .. name .. " (" .. entry.module .. ")\n")
  io.stderr:write((tostring(module):match("^[^\r\n]*") or "") .. "\n")
  os.exit(2)
end

local rest = {}
for index = 2, #arg do rest[#rest + 1] = arg[index] end
local ok_run, code = pcall(module.main, rest, { repo_root = ROOT, command = name })
if not ok_run then
  io.stderr:write("子命令执行失败: " .. tostring(code) .. "\n")
  os.exit(1)
end
os.exit(type(code) == "number" and code or 0)
