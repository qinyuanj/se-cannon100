-- docs 子命令的离线契约：stub 解析与查询、get/search 只读本地缓存、参数护栏。
local docs = require("tools.docs")
local fs = require("tests.support.fs_fixture")

local CACHE = ".toolcache/se-manual"

local function capture(fn)
  local out, err = {}, {}
  local real_out, real_err = io.stdout, io.stderr
  local function writer(buf)
    return { write = function(self, ...)
      for i = 1, select("#", ...) do buf[#buf + 1] = tostring(select(i, ...)) end
      return self
    end }
  end
  rawset(io, "stdout", writer(out))
  rawset(io, "stderr", writer(err))
  local ok, result = pcall(fn)
  rawset(io, "stdout", real_out)
  rawset(io, "stderr", real_err)
  if not ok then error(result, 0) end
  return result, table.concat(out), table.concat(err)
end

local STUB_SAMPLE = table.concat({
  "---@class Foo",
  "---@field bar number 数值",
  "---@field name string 名字",
  "local Foo = {}",
  "",
  "--- 设置名字。",
  "function Foo:SetName(name) end",
  "",
  "---@enum MyEnum",
  "local MyEnum = {",
  "  A = 1,",
  "}",
}, "\n")

describe("docs 离线存根查询", function()
  it("parse_stub 提取类、字段、方法与枚举", function()
    local index = docs.parse_stub(STUB_SAMPLE)
    assert.are.same({ "Foo" }, index.class_names)
    assert.are.same({ "MyEnum" }, index.enum_names)
    assert.are.equal(2, #index.classes.Foo.fields)
    assert.are.equal(1, #index.classes.Foo.methods)
  end)

  it("query_stub 返回类、成员与枚举文本，未命中给出提示", function()
    local index = docs.parse_stub(STUB_SAMPLE)
    local ok, class_text = docs.query_stub(index, "Foo")
    assert.is_true(ok)
    assert.is_truthy(class_text:find("---@class Foo", 1, true))
    assert.is_truthy(class_text:find("SetName", 1, true))
    assert.is_truthy(class_text:find("bar", 1, true))

    local ok_method, method_text = docs.query_stub(index, "Foo.SetName")
    assert.is_true(ok_method)
    assert.is_truthy(method_text:find("function Foo:SetName(name) end", 1, true))
    local ok_field, field_text = docs.query_stub(index, "Foo.bar")
    assert.is_true(ok_field)
    assert.is_truthy(field_text:find("---@field bar", 1, true))

    local ok_enum, enum_text = docs.query_stub(index, "MyEnum")
    assert.is_true(ok_enum)
    assert.is_truthy(enum_text:find("---@enum MyEnum", 1, true))

    local ok_missing, missing = docs.query_stub(index, "NoSuchType")
    assert.is_false(ok_missing)
    assert.is_truthy(missing:find("未找到类型", 1, true))
    local ok_empty = docs.query_stub(index, "  ")
    assert.is_false(ok_empty)
    assert.is_false(docs.query_stub(index, "Foo.NoSuchMember"))
  end)

  it("docs stub 从 root/EggyAPI.lua 读取并输出; 缺文件或未命中退出 1", function()
    local root = fs.temp_dir()
    local code = capture(function() return docs.main({ "stub", "Foo" }, { repo_root = root }) end)
    assert.are.equal(1, code)
    fs.write_file(root .. "/EggyAPI.lua", STUB_SAMPLE)
    local code_ok, out = capture(function() return docs.main({ "stub", "Foo" }, { repo_root = root }) end)
    assert.are.equal(0, code_ok)
    assert.is_truthy(out:find("---@class Foo", 1, true))
    local code_miss = capture(function() return docs.main({ "stub", "NoSuchType" }, { repo_root = root }) end)
    assert.are.equal(1, code_miss)
    fs.rmrf(root)
  end)
end)

describe("docs get / search 本地缓存", function()
  local roots = {}
  local function temp_root()
    local root = fs.temp_dir()
    roots[#roots + 1] = root
    return root
  end
  after_each(function() for _, r in ipairs(roots) do fs.rmrf(r) end; roots = {} end)

  it("docs get 读取缓存并拒绝越界文档键", function()
    local root = temp_root()
    local body = "---\ntitle: 入门\n---\n# 入门\n正文\n"
    fs.write_file(root .. "/" .. CACHE .. "/lua/00-intro.txt", body)
    local code, out = capture(function() return docs.main({ "get", "lua/00-intro" }, { repo_root = root }) end)
    assert.are.equal(0, code)
    assert.are.equal(body, out)
    local code_ext = capture(function() return docs.main({ "get", "lua/00-intro.txt" }, { repo_root = root }) end)
    assert.are.equal(0, code_ext)
    for _, key in ipairs({ "../secret", "/abs", "a/../b" }) do
      local code_bad, _, err = capture(function() return docs.main({ "get", key }, { repo_root = root }) end)
      assert.are.equal(2, code_bad, key)
      assert.is_truthy(err:find("非法文档键", 1, true), err)
    end
    local code_miss = capture(function() return docs.main({ "get", "lua/99-none" }, { repo_root = root }) end)
    assert.are.equal(1, code_miss)
  end)

  it("docs search 大小写不敏感命中并输出 get 提示；空缓存退出 1", function()
    local root = temp_root()
    local code_empty = capture(function() return docs.main({ "search", "foo" }, { repo_root = root }) end)
    assert.are.equal(1, code_empty)
    fs.write_file(root .. "/" .. CACHE .. "/game_api/Foo.txt",
      "---\ntitle: Foo\nsource: https://u5-creator.s3.game.163.com/manual/se/game_api/Foo.html\n---\n# Foo\nThe Foo class is great.\n")
    local code, out = capture(function() return docs.main({ "search", "foo" }, { repo_root = root }) end)
    assert.are.equal(0, code)
    assert.is_truthy(out:find("game_api/Foo.txt", 1, true))
    assert.is_truthy(out:find("docs get game_api/Foo", 1, true))
    assert.is_truthy(out:find("The Foo class is great.", 1, true))
  end)

  it("docs 参数与帮助护栏：未知操作、缺查询、未知 sync 形态退出 2，--help 退出 0", function()
    local env = { repo_root = fs.repo_root() }
    assert.are.equal(2, capture(function() return docs.main({}, env) end))
    assert.are.equal(2, capture(function() return docs.main({ "bogus" }, env) end))
    assert.are.equal(2, capture(function() return docs.main({ "search" }, env) end))
    assert.are.equal(2, capture(function() return docs.main({ "get" }, env) end))
    assert.are.equal(2, capture(function() return docs.main({ "sync", "extra" }, env) end))
    local code, out = capture(function() return docs.main({ "--help" }, env) end)
    assert.are.equal(0, code)
    for _, word in ipairs({ "docs sync", "docs search", "docs get", "docs stub" }) do
      assert.is_truthy(out:find(word, 1, true), word)
    end
  end)
end)
