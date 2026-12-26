local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")

local SOURCE_FILES = {
  "AGENTS.md",
  "tests/native/helper.lua",
  "tools/cli.lua",
  "tools/exit_code.lua",
  "tools/seam.lua",
  "tools/test.lua",
  "tools/test_snapshot.lua",
}

local function git(args, cwd)
  local exe = seam.which("git") or "git"
  local argv = { exe }
  for _, arg in ipairs(args) do argv[#argv + 1] = arg end
  local code, output = seam.capture({ argv = argv, cwd = cwd, tmp_dir = cwd .. "/tmp" })
  assert.are.equal(0, code, "git " .. table.concat(args, " ") .. " 失败: " .. output)
  return output
end

local function copy_source(root, relative)
  local body = fs.slurp(fs.repo_root() .. "/" .. relative)
  assert.is_string(body, "无法读取夹具源文件 " .. relative)
  fs.write_file(root .. "/" .. relative, body)
end

local function make_repo(root)
  git({ "init", "-q", "--template=", "." }, root)
  git({ "config", "--local", "core.hooksPath", "fixture-hooks" }, root)

  for _, relative in ipairs(SOURCE_FILES) do copy_source(root, relative) end
  fs.write_file(root .. "/.busted", [[
return {
  _all = {
    pattern = "_test",
    recursive = false,
    helper = "tests/native/helper.lua",
    ["auto-insulate"] = true,
    output = "plainTerminal",
  },
  fast = { ROOT = { "tests/native" } },
  full = { ROOT = { "tests/native", "tests/native/slow" } },
}
]])
  fs.write_file(root .. "/.gitignore", "ignored.lua\n")
  fs.write_file(root .. "/fixture_marker.lua", 'return "index"\n')
  fs.write_file(root .. "/tests/native/index_test.lua", [[
describe("index snapshot", function()
  it("staged filter target", function()
    assert.are.equal("index", require("fixture_marker"))
    assert.is_nil(package.searchpath("untracked", package.path))
    assert.is_nil(package.searchpath("ignored", package.path))
    assert.is_nil(os.execute("git rev-parse --show-toplevel >NUL 2>&1"))
    assert.is_nil(os.getenv("LUA_INIT"))
    assert.is_nil(io.open("ignored.lua", "rb"))
    assert.is_nil(io.open("untracked.lua", "rb"))
    assert.is_nil(io.open("tests/native/untracked_test.lua", "rb"))
  end)

  it("filtered out worktree failure", function()
    error("worktree test leaked into index snapshot")
  end)
end)
]])
  fs.write_file(root .. "/tests/native/slow/index_slow_test.lua", [[
describe("index snapshot slow lane", function()
  it("staged filter target", function()
    assert.are.equal("index", require("fixture_marker"))
  end)

  it("filtered out worktree failure", function()
    error("worktree slow test leaked into index snapshot")
  end)
end)
]])
  git({ "add", "--", ".busted", ".gitignore", "AGENTS.md", "fixture_marker.lua", "tests", "tools" }, root)

  fs.write_file(root .. "/fixture_marker.lua", 'return "worktree"\n')
  fs.write_file(root .. "/tests/native/index_test.lua", 'error("worktree content leaked")\n')
  fs.write_file(root .. "/tests/native/untracked_test.lua", 'error("untracked test leaked")\n')
  fs.write_file(root .. "/untracked.lua", 'error("untracked file leaked")\n')
  fs.write_file(root .. "/ignored.lua", 'error("ignored file leaked")\n')
  return root
end

local function run_cli(root, args, env)
  local argv = { interpreter.path(), root .. "/tools/cli.lua", "test" }
  for _, arg in ipairs(args) do argv[#argv + 1] = arg end
  return seam.capture({
    argv = argv,
    cwd = root,
    tmp_dir = root .. "/tmp",
    env = env,
  })
end

local function assert_temp_clean(root)
  assert.are.same({}, fs.list_dir(root .. "/tmp"))
end

describe("test --tracked-only 真实索引隔离", function()
  local roots = {}

  local function new_root()
    local root = fs.temp_dir()
    roots[#roots + 1] = root
    return root
  end

  after_each(function()
    for _, root in ipairs(roots) do
      -- Git for Windows 创建的松散对象带只读位，os.remove 无法直接清理。
      if package.config:sub(1, 1) == "\\" and fs.exists(root .. "/.git/objects") then
        local code, output = seam.capture({
          argv = {
            "powershell.exe", "-NoProfile", "-NonInteractive", "-Command",
            "Get-ChildItem -LiteralPath .git/objects -Recurse -File -Force -ErrorAction Stop"
              .. " | ForEach-Object { $_.IsReadOnly = $false }",
          },
          cwd = root,
          tmp_dir = root .. "/tmp",
        })
        assert.are.equal(0, code, output)
      end
      fs.rmrf(root)
      assert.is_false(fs.exists(root), root)
    end
    roots = {}
  end)

  it("fast/full 与 compact、参数透传只运行暂存内容并清理", function()
    local root = make_repo(new_root())
    local env = { LUA_PATH = root .. "/?.lua;" .. root .. "/?/init.lua;" .. (os.getenv("LUA_PATH") or ";") }

    local code, output = run_cli(root, { "fast", "--tracked-only", "--compact", "--", "--filter=staged filter target" }, env)
    assert.are.equal(0, code, output)
    assert.matches("1 successes / 0 failures / 0 errors", output)
    assert_temp_clean(root)

    code, output = run_cli(root, { "full", "--tracked-only", "--compact", "--", "--filter=staged filter target" }, env)
    assert.are.equal(0, code, output)
    assert.matches("2 successes / 0 failures / 0 errors", output)
    assert_temp_clean(root)
    assert.are.equal('return "worktree"\n', fs.slurp(root .. "/fixture_marker.lua"))
    assert.is_true(fs.exists(root .. "/tests/native/untracked_test.lua"))
  end)

  it("索引测试失败保留退出码 1、完整详情并清理", function()
    local root = make_repo(new_root())
    fs.write_file(root .. "/tests/native/index_test.lua", [[
describe("staged failure", function()
  it("fails from index", function()
    error("expected staged failure")
  end)
end)
]])
    git({ "add", "--", "tests/native/index_test.lua" }, root)

    local code, output = run_cli(root, { "fast", "--tracked-only", "--compact" })
    assert.are.equal(1, code, output)
    assert.is_truthy(output:find("expected staged failure", 1, true), output)
    assert_temp_clean(root)
  end)

  it("索引导出失败退出 1、报告 git 错误并清理", function()
    local root = new_root()
    for _, relative in ipairs(SOURCE_FILES) do copy_source(root, relative) end
    git({ "init", "-q", "--template=", "." }, root)
    git({ "config", "--local", "core.bare", "true" }, root)

    local code, output = run_cli(root, { "fast", "--tracked-only", "--compact" })
    assert.are.equal(1, code, output)
    assert.is_truthy(output:find("git checkout-index 导出失败", 1, true), output)
    assert_temp_clean(root)
  end)
end)
