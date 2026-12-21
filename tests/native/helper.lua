-- Busted 共享初始化：把仓库根加入 package.path，使从仓库任意目录启动都能 require tools.* 与 tests.*。
local lfs = require("lfs")

local function normalize(path)
  return (tostring(path):gsub(string.char(92), "/"))
end

local function exists(path)
  return lfs.attributes(path) ~= nil
end

local dir = normalize(lfs.currentdir())
local root
while dir and dir ~= "" do
  if exists(dir .. "/.busted") and exists(dir .. "/AGENTS.md") then
    root = dir
    break
  end
  local parent = dir:match("^(.*)/[^/]+$")
  if not parent or parent == dir then break end
  dir = parent
end
root = root or normalize(lfs.currentdir())

package.path = table.concat({
  root .. "/?.lua",
  root .. "/?/init.lua",
  package.path,
}, ";")

return function()
  return true
end
