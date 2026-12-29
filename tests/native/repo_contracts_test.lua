-- 工程机械契约：检查可观察的目录、配置、运行时依赖方向、分层架构与上游镜像。
local json = require("dkjson")
local lfs = require("lfs")
local fs = require("tests.support.fs_fixture")
local sha256 = require("tools.sha256")
local arch_policy = require("tools.arch_policy")
local arch_scan = require("tools.arch_policy.scan")

local ROOT = fs.repo_root()
local REALMS = { "client", "common", "server" }
local SPOKE = "common/packages/spoke"
local BOM = string.char(239, 187, 191)

local function read(path)
  return (assert(fs.slurp(ROOT .. "/" .. path), "缺少文件：" .. path))
end

local function walk(path, files, skip)
  if skip and skip(path) then return end
  local mode = lfs.symlinkattributes(ROOT .. "/" .. path, "mode")
  if mode == "directory" then
    for _, name in ipairs(fs.list_dir(ROOT .. "/" .. path)) do
      walk(path .. "/" .. name, files, skip)
    end
  elseif mode then
    assert(mode == "file", "只允许普通文件：" .. path)
    files[#files + 1] = path
  end
end

local function generated(path)
  return path:match("/packages$") or path:match("/_trigger$") or path == "docs/uml"
end

local function text_violations(path, body, hits)
  if body:sub(1, 3) == BOM then hits[#hits + 1] = path .. "：含 UTF-8 BOM" end
  if body:find("\r", 1, true) then hits[#hits + 1] = path .. "：须使用 LF" end
  if body ~= "" and body:sub(-1) ~= "\n" then hits[#hits + 1] = path .. "：缺少末尾换行" end
end

local SANDBOX_LIBS = { os = true, io = true, package = true, debug = true }
local FORBIDDEN = { client = { server = true }, server = { client = true },
  common = { client = true, server = true, EggyAPI = true, EggyEditorAPI = true } }

-- 复用 tools.arch_policy.scan 唯一词法器，校验静态跨层依赖、pcall/xpcall 与沙箱库调用。
local function dependency_violations(path, src, hits)
  local realm = path:match("^([^/]+)/")
  local runtime = FORBIDDEN[realm]
  if runtime then
    for _, hit in ipairs(arch_scan.scan_sandbox_globals(src)) do
      hits[#hits + 1] = path .. "：禁止调用沙箱裁剪库 " .. hit.name
    end
  end
  local extracted = arch_scan.scan_source(src)
  for _, module in ipairs(extracted.requires) do
    local layer = module:match("^[^.]+")
    if (runtime and (runtime[layer] or SANDBOX_LIBS[module] or layer == "tools"))
      or (module:match("^common%.packages%.spoke%.") and module ~= "common.packages.spoke.api") then
      hits[#hits + 1] = path .. "：禁止 require " .. module
    end
  end
end

-- 玩法单测目录（tests/unit/se_cannon100/**）禁止反向耦合 tools/（含 require 与 loadfile/dofile）。
local function strip_comments(src)
  local out = src:gsub("%-%-%[(=*)%[.-%]%1%]", "")
  out = out:gsub("%-%-[^\n]*", "")
  return out
end

local function unit_test_tools_violations(path, src, hits)
  local extracted = arch_scan.scan_source(src)
  for _, module in ipairs(extracted.requires) do
    if module:match("^tools%.") or module == "tools" then
      hits[#hits + 1] = path .. "：玩法测试禁止 require " .. module
    end
  end
  local clean = strip_comments(src)
  for fn, target in clean:gmatch("([%a_][%w_]*)%s*%(?%s*[\"'](tools/[^\"']+)[\"']") do
    if fn == "loadfile" or fn == "dofile" then
      hits[#hits + 1] = path .. "：玩法测试禁止 " .. fn .. " " .. target
    end
  end
end

local function path_in_inputs(file, inputs)
  local included, excluded = false, false
  for input in inputs:gmatch("%S+") do
    local excl = input:match("^:%(exclude%)(.+)$")
    if excl then
      if file == excl or file:sub(1, #excl + 1) == excl .. "/" then excluded = true end
    elseif input == "." or file == input or file:sub(1, #input + 1) == input .. "/" then
      included = true
    end
  end
  return included and not excluded
end

describe("仓库机械契约", function()
  it("地图描述、UML 根与测试车道互相对齐", function()
    assert.are.same({ isSEMap = true }, assert(json.decode(read("eggy.json"))))
    local policy = read("policy.edn")
    for _, realm in ipairs(REALMS) do
      assert.is_truthy(policy:find(':root "' .. realm .. '"', 1, true))
    end
    assert.is_truthy(policy:find(':out "docs/uml/se-cannon100.edn"', 1, true))
    local quality = assert(json.decode(read("uml-quality.json"))).standardTools
    assert.are.same(REALMS, quality.sourceRoots)
    assert.is_truthy(table.concat(quality.mutatorOptions, " "):find("--busted-task mutate", 1, true))
    local cfg = assert(load(read(".busted"), "@.busted", "t", {}))()
    assert.is_false(cfg._all.recursive)
    assert.is_truthy(fs.exists(ROOT .. "/" .. cfg._all.helper))
    local unit = "tests/unit/se_cannon100"
    local integration = unit .. "/integration"
    local slow = unit .. "/slow"
    local native = "tests/native"
    local cli, probes, load_probes, transport = native .. "/cli", native .. "/probes", native .. "/load", native .. "/slow"
    local contracts, lint = native .. "/repo_contracts_test.lua", native .. "/lint_test.lua"
    assert.are.same({ unit, contracts, lint }, cfg.fast.ROOT)
    assert.are.same({ unit, integration, slow, contracts, lint }, cfg.game.ROOT)
    assert.are.same({ native, cli, probes, load_probes, transport }, cfg.tools.ROOT)
    assert.are.same({ native, cli, probes, unit, integration, slow }, cfg.mutate.ROOT)
    assert.are.equal("m2_offline_enumeration_test", cfg.mutate["exclude-pattern"])
    for _, lane in ipairs({ "default", "full" }) do
      assert.are.same({ native, cli, probes, load_probes, transport, unit, integration, slow }, cfg[lane].ROOT)
    end
    local emmy = assert(json.decode(read(".emmyrc.json")))
    assert.are.equal("Lua5.4", emmy.runtime.version)
    for _, ignored in ipairs({ "EggyEditorAPI.lua", "tests/**", "common/packages/**", "**/_trigger/**" }) do
      assert.is_truthy(table.concat(emmy.workspace.ignoreGlobs, "\n"):find(ignored, 1, true), ignored)
    end
  end)

  it("三端分层、单向依赖、投影环、policy.edn 与 spoke 门面零违规", function()
    local files, hits = {}, {}
    for _, realm in ipairs(REALMS) do
      local old_count = #files
      walk(realm, files, generated)
      assert.is_true(#files > old_count, "空分区：" .. realm)
    end
    walk("tools", files, generated)
    for _, path in ipairs(files) do
      if path:match("%.lua$") then dependency_violations(path, read(path), hits) end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))

    local report = arch_policy.check_repo(ROOT)
    local messages = {}
    for _, v in ipairs(report.violations or {}) do
      messages[#messages + 1] = string.format("[%s] %s", tostring(v.kind), tostring(v.message))
    end
    assert.is_true(report.ok, table.concat(messages, "\n"))
    assert.are.same({}, messages)
  end)

  it("每个测试文件恰好由一个 AgNesse 门禁页面运行，inputs 路径有效且不排除被测文件", function()
    local owners, pages, hits = {}, {}, {}
    walk("tools/agnesse/AgNesseRoot/Gates", pages)
    for _, page in ipairs(pages) do
      local body = read(page)
      local inputs = assert(body:match("| inputs | ([^|]+) |"), page .. "：缺少 inputs")
      local command = assert(body:match("| check | exit code of | ([^|]+) | 0 |"), page .. "：缺少命令")
      for input in inputs:gmatch("%S+") do
        local target = input:match("^:%(exclude%)(.+)$") or input
        if not fs.exists(ROOT .. "/" .. target) then
          hits[#hits + 1] = page .. "：inputs 路径不存在 " .. input
        end
      end
      for target in (command:match("^busted %-%-run=full (.+)$") or ""):gmatch("%S+") do
        local files = { target }
        if not target:match("%.lua$") then
          files = {}
          for _, name in ipairs(fs.list_dir(ROOT .. "/" .. target)) do
            if name:match("_test%.lua$") then files[#files + 1] = target .. "/" .. name end
          end
        end
        for _, file in ipairs(files) do
          owners[file] = (owners[file] or 0) + 1
          if not path_in_inputs(file, inputs) then
            hits[#hits + 1] = page .. "：inputs 未包含或排除了 " .. file
          end
        end
      end
    end
    local tests = {}
    walk("tests", tests)
    for _, path in ipairs(tests) do
      if path:match("_test%.lua$") and owners[path] ~= 1 then
        hits[#hits + 1] = path .. "：应归属 1 个门禁页面，实际 " .. (owners[path] or 0)
      end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))
  end)

  it("玩法测试目录（tests/unit/se_cannon100/**）禁止反向依赖 tools/", function()
    local unit_files, hits = {}, {}
    walk("tests/unit/se_cannon100", unit_files)
    assert.is_true(#unit_files > 0)
    for _, path in ipairs(unit_files) do
      if path:match("%.lua$") then unit_test_tools_violations(path, read(path), hits) end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))

    local sample_hits = {}
    unit_test_tools_violations("tests/unit/se_cannon100/sample_test.lua", [==[
-- require("tools.ignored")
-- loadfile("tools/e2e/ignored.lua")
local a = require("tools.art_gap_audit")
local b = loadfile("tools/e2e/m2_load_client.lua", "t")
return a, b
]==], sample_hits)
    assert.are.same({
      "tests/unit/se_cannon100/sample_test.lua：玩法测试禁止 require tools.art_gap_audit",
      "tests/unit/se_cannon100/sample_test.lua：玩法测试禁止 loadfile tools/e2e/m2_load_client.lua",
    }, sample_hits)
  end)
  it("静态守卫区分注释、字符串和真正的跨层依赖或沙箱库调用", function()
    local hits = {}
    local sample = [==[
-- require('server.fake')
local text = [=[require 'client.fake' io.open()]=]
--[=[ os.time() ]=]
local ok = pcall(require, 'client.pcall_leak')
return ok, require -- 行注释不改变调用
  ('server/real'), io['open'], require [[debug]]
]==]
    dependency_violations("common/sample.lua", sample, hits)
    assert.are.same({
      "common/sample.lua：禁止调用沙箱裁剪库 io",
      "common/sample.lua：禁止 require client.pcall_leak",
      "common/sample.lua：禁止 require debug",
      "common/sample.lua：禁止 require server.real",
    }, hits)
  end)

  it("受管 Lua、文档、配置使用 LF、无 BOM，非空文件以换行结尾", function()
    local files = { ".busted", ".emmyrc.json", ".gitattributes", ".gitignore", ".luacheckrc",
      "AGENTS.md", "CODING_STANDARD.md", "GLOSSARY.md", "README.md", "eggy.json", "policy.edn", "uml-quality.json" }
    if fs.exists(ROOT .. "/EggyAPI.lua") then files[#files + 1] = "EggyAPI.lua" end
    for _, dir in ipairs({ ".github", "client", "common", "server", "tools", "tests", "data", "docs" }) do
      walk(dir, files, generated)
    end
    local hits = {}
    for _, path in ipairs(files) do
      local ext = path:match("%.([^./]+)$")
      local text = { lua = true, md = true, json = true, yml = true, yaml = true, ps1 = true, txt = true, edn = true, csv = true }
      if text[ext] or path:sub(1, 1) == "." and not path:find("/", 1, true) then
        text_violations(path, read(path), hits)
      end
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))
  end)

  it("spoke 镜像的文件集合、字节数与 SHA-256 和清单一致", function()
    local manifest = assert(json.decode(read("docs/spoke_vendor_manifest.json")))
    assert.are.equal(SPOKE, manifest.package_root)
    assert.matches("^[0-9a-f]+$", manifest.upstream_commit)
    assert.are.equal(40, #manifest.upstream_commit)
    assert.are.equal(35, manifest.file_count)
    assert.are.equal(manifest.file_count, #manifest.files)
    local files, expected, hits = {}, {}, {}
    walk(SPOKE, files)
    for _, entry in ipairs(manifest.files) do
      assert.is_nil(expected[entry.path], "重复清单路径：" .. entry.path)
      expected[entry.path] = entry
    end
    assert.are.equal(manifest.file_count, #files)
    for _, path in ipairs(files) do
      local rel = path:sub(#SPOKE + 2)
      local entry = assert(expected[rel], "镜像多出文件：" .. rel)
      local body = read(path)
      text_violations(path, body, hits)
      assert.are.equal(entry.bytes, #body, rel)
      assert.are.equal(entry.sha256, sha256.hex(body), rel)
    end
    assert.are.same({}, hits, table.concat(hits, "\n"))
  end)
end)
