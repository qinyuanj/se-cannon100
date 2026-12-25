-- git-hook-init：pre-commit 的安装、幂等、旧版升级与不覆盖他人 hook。
local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")
local git_hooks = require("tools.git_hooks")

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

local function git(args, cwd)
  local exe = seam.which("git") or "git"
  local argv = { exe }
  for _, a in ipairs(args) do argv[#argv + 1] = a end
  local code, out = seam.capture({ argv = argv, cwd = cwd })
  assert.are.equal(0, code, "git " .. table.concat(args, " ") .. " 失败: " .. out)
  return out
end

describe("git_hooks pre-commit 安装契约", function()
  local roots = {}
  local function new_repo()
    local root = fs.temp_dir()
    roots[#roots + 1] = root
    local git_dir = "--git-dir=" .. root .. "/.git"
    git({ git_dir, "--work-tree=" .. root, "init", "-q", "--template=", "." }, root)
    -- 显式覆盖机器上的全局 hooksPath；任何写入只允许落在夹具内。
    git({ git_dir, "config", "--local", "core.hooksPath", "fixture-hooks" }, root)
    assert.are.equal(root .. "/fixture-hooks/pre-commit", git_hooks.hook_path(root))
    return root
  end
  after_each(function()
    for _, root in ipairs(roots) do fs.rmrf(root) end
    roots = {}
  end)

  it("HOOK_BODY 依次运行 test fast --compact 与 emmylua，并带 MANAGED_HEADER", function()
    assert.is_truthy(git_hooks.HOOK_BODY:find(git_hooks.MANAGED_HEADER, 1, true))
    local cd_pos = git_hooks.HOOK_BODY:find('cd "$repo_root" || exit 1', 1, true)
    local unset_pos = git_hooks.HOOK_BODY:find("unset GIT_DIR GIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE", 1, true)
    local test_pos = git_hooks.HOOK_BODY:find("lua tools/cli.lua test fast --compact || exit $?", 1, true)
    assert.is_truthy(cd_pos)
    assert.is_truthy(unset_pos)
    assert.is_truthy(test_pos)
    assert.is_true(cd_pos < unset_pos and unset_pos < test_pos)
    assert.is_truthy(git_hooks.HOOK_BODY:find("exec lua tools/cli.lua emmylua", 1, true))
    assert.matches("^#!/bin/sh\n", git_hooks.HOOK_BODY)
    assert.is_truthy(git_hooks.usage():find("git-hook-init", 1, true))
  end)

  it("通过 Git 解析相对 core.hooksPath，安装位置在夹具内", function()
    local root = new_repo()
    assert.are.equal(root .. "/fixture-hooks/pre-commit", git_hooks.hook_path(root))
  end)

  it("install 安装 pre-commit，重复执行幂等，旧版自家 hook 升级", function()
    local root = new_repo()
    local path, result, code = git_hooks.install(root)
    assert.are.equal("installed", result)
    assert.are.equal(0, code)
    assert.are.equal(git_hooks.HOOK_BODY, fs.slurp(path))

    local again, result_again = git_hooks.install(root)
    assert.are.equal(path, again)
    assert.are.equal("unchanged", result_again)

    fs.write_file(path, git_hooks.MANAGED_HEADER .. "\nold body\n")
    local _, result_upgraded = git_hooks.install(root)
    assert.are.equal("updated", result_upgraded)
    assert.are.equal(git_hooks.HOOK_BODY, fs.slurp(path))
  end)

  it("install 拒绝覆盖内容不同的既有 pre-commit，原文件保持不动", function()
    local root = new_repo()
    local path = assert(git_hooks.hook_path(root))
    local foreign = "#!/bin/sh\necho keep me\n"
    fs.write_file(path, foreign)
    local p, err, code = git_hooks.install(root)
    assert.is_nil(p)
    assert.is_truthy(err:find("拒绝覆盖", 1, true), tostring(err))
    assert.are.equal(1, code)
    assert.are.equal(foreign, fs.slurp(path))
  end)

  it("main --help 退出 0，未知参数退出 2，--root 安装到指定检出", function()
    local env = { repo_root = fs.repo_root() }
    local code_help, out = capture(function() return git_hooks.main({ "--help" }, env) end)
    assert.are.equal(0, code_help)
    assert.is_truthy(out:find("git-hook-init", 1, true))
    assert.are.equal(2, capture(function() return git_hooks.main({ "--bogus" }, env) end))

    local root = new_repo()
    local code = capture(function() return git_hooks.main({ "--root", root }, env) end)
    assert.are.equal(0, code)
    local path = assert(git_hooks.hook_path(root))
    assert.are.equal(git_hooks.HOOK_BODY, fs.slurp(path))
  end)
end)
