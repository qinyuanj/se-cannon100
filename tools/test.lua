-- test full：只读的语法、结构、分层和文本基线校验。
local M = {}

local REQUIRED_ANCHORS = {
  ".gitattributes",
  ".github/workflows/test.yml",
  ".gitignore",
  "AGENTS.md",
  "README.md",
  "client/main.lua",
  "common/identity.lua",
  "server/main.lua",
  "tools/cli.lua",
  "tools/test.lua",
}
local REQUIRED_LAYERS = { "client/", "common/", "server/", "tools/" }
local IGNORED_PREFIXES = { ".git/", "build/", "tmp/" }
local DEPENDENCY_RULES = {
  { prefix = "client/", layer = "client", forbidden = { "server" } },
  { prefix = "common/", layer = "common", forbidden = { "client", "server" } },
  { prefix = "server/", layer = "server", forbidden = { "client" } },
}

local function usage()
  return table.concat({
    "用法: lua tools/cli.lua test full [--compact]",
    "",
    "full        运行全量静态校验；缺省即为 full。",
    "--compact   成功时只输出单行摘要，失败时仍列出原因。",
    "",
    "仅检查语法、结构、模块依赖方向和文本格式；未包含玩法/运行时测试。",
  }, "\n") .. "\n"
end

local function parse_args(args)
  local options = { compact = false, mode = "full" }
  local mode_seen = false
  for _, value in ipairs(args) do
    if value == "--help" or value == "-h" then
      options.help = true
    elseif value == "--compact" then
      options.compact = true
    elseif value == "full" then
      if mode_seen then return nil, "重复的测试模式: " .. value end
      mode_seen = true
    else
      return nil, "未知参数: " .. value
    end
  end
  return options
end

local function quote_posix(value)
  return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function is_ignored(relative)
  for _, prefix in ipairs(IGNORED_PREFIXES) do
    if relative:sub(1, #prefix) == prefix then return true end
  end
  return false
end

local function list_lua_files(root)
  local command
  local is_windows = package.config:sub(1, 1) == "\\"
  if is_windows then
    local win_root = root:gsub("/", "\\"):gsub("\\$", "")
    command = 'dir /b /s "' .. win_root .. '\\*.lua" 2>nul'
  else
    command = "find " .. quote_posix(root) .. " -type f -name '*.lua' -print 2>/dev/null"
  end
  local pipe = io.popen(command, "r")
  if not pipe then return nil, "无法启动文件枚举" end
  local files, seen = {}, {}
  local prefix = root:gsub("/$", "") .. "/"
  for line in pipe:lines() do
    local path = line:gsub("\r$", ""):gsub("\\", "/")
    local start = path:sub(1, #prefix)
    local relative
    if start == prefix or (is_windows and start:lower() == prefix:lower()) then
      relative = path:sub(#prefix + 1)
    elseif path:sub(1, 2) == "./" then
      relative = path:sub(3)
    else
      relative = path
    end
    if relative ~= "" and not is_ignored(relative) and not seen[relative] then
      seen[relative] = true
      files[#files + 1] = relative
    end
  end
  local ok, reason, code = pipe:close()
  if not ok and code ~= 0 then
    return nil, "文件枚举失败: " .. tostring(reason) .. " (" .. tostring(code) .. ")"
  end
  table.sort(files)
  return files
end

local function read_file(path)
  local file, err = io.open(path, "rb")
  if not file then return nil, err end
  local content = file:read("a")
  file:close()
  return content
end

local function literal_requires(source)
  local modules = {}
  for module in source:gmatch("require%s*%(%s*['\"]([^'\"]+)['\"]%s*%)") do
    modules[#modules + 1] = module
  end
  for module in source:gmatch("require%s*['\"]([^'\"]+)['\"]") do
    modules[#modules + 1] = module
  end
  return modules
end

local function run(root, options)
  local failures = {}
  local function fail(stage, message)
    failures[#failures + 1] = { stage = stage, message = message }
  end

  local lua_files, list_error = list_lua_files(root)
  if not lua_files then
    fail("结构", list_error)
    lua_files = {}
  end
  if #lua_files == 0 then fail("结构", "未发现任何 .lua 文件") end

  local text_seen, text_count = {}, 0
  local function check_text(label, content)
    if text_seen[label] then return end
    text_seen[label] = true
    text_count = text_count + 1
    if content:sub(1, 3) == "\239\187\191" then
      fail("文本格式", label .. ": 含 UTF-8 BOM")
    end
    if content:find("\r", 1, true) then
      fail("文本格式", label .. ": 含 CR，须使用 LF")
    end
    if content ~= "" and content:sub(-1) ~= "\n" then
      fail("文本格式", label .. ": 缺少末尾换行")
    end
  end

  local lua_sources, syntax_ok = {}, 0
  for _, relative in ipairs(lua_files) do
    local full_path = root .. "/" .. relative
    local content = read_file(full_path)
    if not content then
      fail("Lua 语法", relative .. ": 无法读取")
    else
      lua_sources[relative] = content
      local chunk, syntax_error = loadfile(full_path, "t")
      if chunk then
        syntax_ok = syntax_ok + 1
      else
        fail("Lua 语法", tostring(syntax_error))
      end
      check_text(relative, content)
    end
  end

  local anchors_ok = 0
  for _, anchor in ipairs(REQUIRED_ANCHORS) do
    local content = read_file(root .. "/" .. anchor)
    if content then
      anchors_ok = anchors_ok + 1
      check_text(anchor, content)
    else
      fail("结构", "缺少锚点: " .. anchor)
    end
  end

  local layers_ok = 0
  for _, layer in ipairs(REQUIRED_LAYERS) do
    local present = false
    for _, relative in ipairs(lua_files) do
      if relative:sub(1, #layer) == layer then present = true; break end
    end
    if present then
      layers_ok = layers_ok + 1
    else
      fail("结构", "分区缺少 Lua 文件: " .. layer)
    end
  end

  for _, relative in ipairs(lua_files) do
    local source = lua_sources[relative]
    if source then
      for _, rule in ipairs(DEPENDENCY_RULES) do
        if relative:sub(1, #rule.prefix) == rule.prefix then
          for _, module in ipairs(literal_requires(source)) do
            local top_level = module:gsub("/", "."):match("^([^%.]+)")
            for _, denied in ipairs(rule.forbidden) do
              if top_level == denied then
                fail("分层", relative .. " 不得 require " .. module .. "（" .. rule.layer .. " 分区）")
              end
            end
          end
        end
      end
    end
  end

  if #failures > 0 then
    for _, item in ipairs(failures) do
      io.stderr:write("失败 [" .. item.stage .. "]：" .. item.message .. "\n")
    end
    io.stderr:write(string.format("test full: FAIL（%d 项失败；未含玩法/运行时测试）\n", #failures))
    return false
  end

  if not options.compact then
    io.write(string.format("[1/3] Lua 5.4 语法：%d 个文件通过\n", syntax_ok))
    io.write(string.format("[2/3] 结构基线：%d 个锚点、%d 个分区通过；字面 require 分层通过\n", anchors_ok, layers_ok))
    io.write(string.format("[3/3] 文本格式：%d 个文件无 BOM、使用 LF、末尾有换行\n", text_count))
  end
  io.write(string.format(
    "test full: PASS（Lua 文件 %d；锚点 %d；分区 %d；文本 %d；仅静态校验，未含玩法/运行时测试）\n",
    syntax_ok, anchors_ok, layers_ok, text_count
  ))
  return true
end

function M.main(args, env)
  local options, parse_error = parse_args(args or {})
  if not options then
    io.stderr:write(parse_error .. "\n\n" .. usage())
    return 2
  end
  if options.help then
    io.write(usage())
    return 0
  end
  return run(env.repo_root, options) and 0 or 1
end

return M
