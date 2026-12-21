-- 在仓库 tmp/ 下复制真实 CLI 和传输所需模块；源、目标、日志均只指向夹具。
local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")

local M = {}

function M.new()
  local base = fs.temp_dir()
  local fixture = { base = base, repo = base .. "/fake repo", host = base .. "/fixture host", bin = base .. "/empty bin" }
  fs.mkdirp(fixture.host)
  fs.mkdirp(fixture.bin)
  for _, name in ipairs({ "cli", "exit_code", "seam", "eggy_workspace", "deploy", "deploy_core",
    "editor_cli", "editor_finalize", "sync", "sync_plan" }) do
    local path = "/tools/" .. name .. ".lua"
    fs.write_file(fixture.repo .. path, assert(fs.slurp(fs.repo_root() .. path)))
  end
  return fixture
end

function M.run(fixture, command, args, workspace)
  local argv = { interpreter.path(), fixture.repo .. "/tools/cli.lua", command }
  for _, arg in ipairs(args or {}) do argv[#argv + 1] = arg end
  return seam.capture({
    argv = argv, cwd = fixture.repo, tmp_dir = fixture.base,
    env = {
      EGGY_WORKSPACE = workspace == nil and fixture.host or workspace,
      EGGITOR_CLI = fixture.bin .. "/missing.exe", USERPROFILE = fixture.base, HOME = fixture.base, PATH = fixture.bin,
    },
  })
end

return M
