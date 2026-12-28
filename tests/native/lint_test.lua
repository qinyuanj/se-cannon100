-- 仓库 Lua 语法与 Luacheck 静态 lint：只依赖 .luacheckrc 这一份共享配置。
local lfs = require("lfs")
local luacheck = require("luacheck")
local luacheck_config = require("luacheck.config")
local fs = require("tests.support.fs_fixture")

local ROOT = fs.repo_root()
local SYNTAX_ROOTS = { "client", "common", "server", "tools", "tests", "data" }
local LINT_ROOTS = { "common", "server", "client", "tools", "tests" }

local textCache = {}

local function read_text(path)
  local cached = textCache[path]
  if cached ~= nil then return cached end
  local f, err = io.open(ROOT .. "/" .. path, "rb")
  assert(f, "无法读取文件 " .. path .. ": " .. tostring(err))
  local content = f:read("a")
  f:close()
  textCache[path] = content
  return content
end

local function walk_lua_files(root, out)
  out = out or {}
  local attr = lfs.attributes(ROOT .. "/" .. root)
  if not attr then return out end
  if attr.mode == "file" then
    if root:match("%.lua$") then out[#out + 1] = root end
    return out
  end
  if attr.mode ~= "directory" then return out end
  for entry in lfs.dir(ROOT .. "/" .. root) do
    if entry ~= "." and entry ~= ".." then
      walk_lua_files(root .. "/" .. entry, out)
    end
  end
  return out
end

local function should_lint_file(path)
  return not path:match("/packages/")
    and not path:match("^server/_trigger/")
end

local function load_luacheck_stack()
  read_text(".luacheckrc")
  local cfg, err = luacheck_config.load_config(".luacheckrc")
  assert(cfg, "加载 .luacheckrc 失败: " .. tostring(err))
  return luacheck_config.stack_configs({ cfg })
end

local function check_source_with_stack(stack, virtual_path, src)
  local opts = stack:get_options(virtual_path)
  local report = luacheck.check_strings({ src }, { opts })
  return report[1] or {}
end

local function format_issue(path, issue)
  local kind = tostring(issue.code or ""):sub(1, 1) == "0" and "E" or "W"
  return string.format("%s:%d:%d: (%s%s) %s", path, issue.line or 0, issue.column or 0,
    kind, tostring(issue.code or "???"), luacheck.get_message(issue))
end

-- 通过的源码按「Luacheck 版本 + 规则 + 路径 + 全文」留底，逐字节一致时不再重查。告警从不留底。
local CLEAN_DIR = ROOT .. "/tmp/luacheck"

local function clean_record(path)
  local rules = read_text(".luacheckrc")
  return CLEAN_DIR .. "/" .. path:gsub("/", "__"),
    table.concat({ luacheck._VERSION, rules, path, read_text(path) }, "\0")
end

local function known_clean(path)
  if os.getenv("SE_AGNESSE_FRESH") == "1" then return false end
  local file, record = clean_record(path)
  local handle = io.open(file, "rb")
  if not handle then return false end
  local saved = handle:read("a")
  handle:close()
  return saved == record
end

local function remember_clean(path)
  local file, record = clean_record(path)
  local handle = io.open(file, "wb")
  if not handle then return end
  handle:write(record)
  handle:close()
end

describe("repo Lua syntax & Luacheck static lint", function()
  it("Lua 语法契约：全仓 Lua 源码与配置文件均通过编译加载检查", function()
    local files = { ".busted", ".luacheckrc" }
    for _, root in ipairs(SYNTAX_ROOTS) do walk_lua_files(root, files) end
    table.sort(files)
    local syntaxErrors = {}
    for _, path in ipairs(files) do
      local src = read_text(path)
      local fn, err = load(src, "@" .. path, "t")
      if not fn then syntaxErrors[#syntaxErrors + 1] = tostring(err) end
    end
    assert.are.same({}, syntaxErrors, table.concat(syntaxErrors, "\n"))
  end)

  it("Luacheck 静态检查：全仓一方 Lua 文件零告警零错误（共享 .luacheckrc 单一真源）", function()
    local stack = load_luacheck_stack()
    local files = { ".busted" }
    for _, root in ipairs(LINT_ROOTS) do
      for _, path in ipairs(walk_lua_files(root)) do
        if should_lint_file(path) then files[#files + 1] = path end
      end
    end
    table.sort(files)
    assert.is_true(#files >= 10, "Luacheck 扫描文件数异常偏少: " .. tostring(#files))
    local violations = {}
    lfs.mkdir(ROOT .. "/tmp")
    lfs.mkdir(CLEAN_DIR)
    for _, path in ipairs(files) do
      if not known_clean(path) then
        local issues = check_source_with_stack(stack, path, read_text(path))
        for _, issue in ipairs(issues) do
          violations[#violations + 1] = format_issue(path, issue)
        end
        if #issues == 0 then remember_clean(path) end
      end
    end
    assert.are.same({}, violations, table.concat(violations, "\n"))
  end)

  it("Luacheck 规则负例自测：精准拦截全局污染、未使用符号、只写不读状态与未声明引擎全局", function()
    local stack = load_luacheck_stack()
    local badPureSample = table.concat({
      "local M = {}",
      "local unusedLocal = 42",
      "function M.run(usedArg, unusedArg, _ignoredArg)",
      "  local writeOnly",
      "  writeOnly = usedArg + 1",
      "  _ = usedArg",
      "  return Vector3.New(usedArg, 0, 0)",
      "end",
      "return M",
    }, "\n")
    local pureIssues = check_source_with_stack(stack, "common/probe.lua", badPureSample)
    local codes = {}
    for _, issue in ipairs(pureIssues) do codes[issue.code] = true end
    assert.is_true(codes["111"] == true, "应拦截漏写 local 导致的全局变量 _ 污染 (W111)")
    assert.is_true(codes["113"] == true, "应拦截未声明引擎全局 Vector3 的读取 (W113)")
    assert.is_true(codes["211"] == true, "应拦截未使用局部变量 (W211)")
    assert.is_true(codes["212"] == true, "应拦截非下划线前缀的未使用函数参数 (W212)")
    assert.is_true(codes["231"] == true, "应拦截只写不读局部变量 (W231)")
    local cleanSample = "local M = {}\nfunction M.run(arg)\n  return arg + 1\nend\nreturn M\n"
    assert.are.same({}, check_source_with_stack(stack, "common/clean.lua", cleanSample))
  end)
end)
