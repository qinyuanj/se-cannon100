-- test 子命令：驱动 busted 按 .busted 车道运行测试。
local seam = require("tools.seam")
local exit_code = require("tools.exit_code")

local M = {}

M.LANES = {
  { name = "fast", summary = "离线单元与 CLI 测试：tests/native 与 tests/unit/se_cannon100" },
  { name = "full", summary = "完整车道：fast 加 tests/native/slow 的临时目录 transport 测试" },
}
M.DEFAULT_LANE = "fast"

local function lane_names()
  local names = {}
  for i, lane in ipairs(M.LANES) do names[i] = lane.name end
  return table.concat(names, ", ")
end

local function is_lane(name)
  for _, lane in ipairs(M.LANES) do
    if lane.name == name then return true end
  end
  return false
end

function M.usage()
  local lines = {
    "用法: lua tools/cli.lua test [fast|full] [--compact] [-- <busted参数>...]",
    "",
    "在仓库根按 .busted 车道驱动 busted 运行测试，通过退出码 0、有失败或错误 1。缺省车道 " .. M.DEFAULT_LANE .. "。",
    "",
    "车道（与 .busted 任务同名）：",
  }
  for _, lane in ipairs(M.LANES) do
    lines[#lines + 1] = string.format("  %-6s %s", lane.name, lane.summary)
  end
  lines[#lines + 1] = ""
  lines[#lines + 1] = "--compact  紧凑输出模式：通过时只输出末行汇总统计，失败或报错时完整输出失败详情。"
  lines[#lines + 1] = "-- 之后的参数原样追加给 busted，例如: lua tools/cli.lua test fast -- --filter=<用例名>"
  lines[#lines + 1] = "退出码：0 通过；1 测试失败或配置无效；2 用法错误；3 busted 不可用。"
  return table.concat(lines, "\n") .. "\n"
end

function M.parse(args)
  local opts = {
    lane = M.DEFAULT_LANE,
    compact = false,
    rest = {},
  }
  local seen_lane = false
  local i = 1
  while i <= #args do
    local a = args[i]
    if a == "--" then
      for j = i + 1, #args do opts.rest[#opts.rest + 1] = args[j] end
      break
    elseif a == "--help" or a == "-h" then
      opts.help = true
    elseif a == "--compact" then
      opts.compact = true
    elseif a:sub(1, 1) == "-" then
      return nil, "未知参数: " .. a .. "（busted 参数写在 -- 之后）"
    elseif seen_lane then
      return nil, "只能指定一个车道（已有 " .. opts.lane .. "）: " .. a
    elseif not is_lane(a) then
      return nil, "未知车道: " .. a .. "（可用车道: " .. lane_names() .. "）"
    else
      opts.lane, seen_lane = a, true
    end
    i = i + 1
  end
  return opts
end

function M.summary_of(output)
  local last
  for line in tostring(output or ""):gmatch("[^\r\n]+") do
    local s, f, e, p = line:match("(%d+)%s+success%a*%s*/%s*(%d+)%s+failure%a*%s*/%s*(%d+)%s+error%a*%s*/%s*(%d+)%s+pending")
    if s then
      last = {
        successes = tonumber(s),
        failures = tonumber(f),
        errors = tonumber(e),
        pending = tonumber(p),
      }
    end
  end
  return last
end

local function repo_root(env)
  local root = env and env.repo_root
  if root and seam.is_absolute(root) then return root end
  return assert(seam.absolute("."))
end

local function load_config(root)
  local path = root .. "/.busted"
  local chunk, load_err = loadfile(path, "t", {})
  if not chunk then return nil, "无法加载 .busted: " .. tostring(load_err) end
  local ok, cfg = pcall(chunk)
  if not ok or type(cfg) ~= "table" then return nil, ".busted 未返回配置表" end
  return cfg
end

function M.main(args, env)
  local opts, parse_err = M.parse(args or {})
  if not opts then
    io.stderr:write("test: " .. parse_err .. "\n\n" .. M.usage())
    return exit_code.USAGE
  end
  if opts.help then
    io.stdout:write(M.usage())
    return exit_code.OK
  end

  local root = repo_root(env)
  local cfg, cfg_err = load_config(root)
  if not cfg then
    io.stderr:write("test: " .. cfg_err .. "\n")
    return exit_code.FAILURE
  end
  local task = cfg[opts.lane] or cfg.default
  if type(task) ~= "table" or type(task.ROOT) ~= "table" or #task.ROOT == 0 then
    io.stderr:write("test: .busted 的车道 " .. opts.lane .. " 没有 ROOT，无法运行\n")
    return exit_code.FAILURE
  end

  local busted = seam.which("busted")
  if not busted then
    io.stderr:write("test: 找不到 busted。按固定版本用 luarocks 安装（luarocks install busted 2.3.0-1），"
      .. "并确认 luarocks bin 目录在 PATH 中\n")
    return exit_code.UNAVAILABLE
  end

  local argv = { busted, "--run=" .. opts.lane }
  for _, a in ipairs(opts.rest) do argv[#argv + 1] = a end
  local run_token = string.format("%d-%d", os.time(), math.floor(os.clock() * 1000 + 0.5))
  local child_env = { SE_TEST_PROCESS = run_token }

  if not opts.compact then
    if seam.spawn({ argv = argv, cwd = root, env = child_env }) ~= 0 then
      return exit_code.FAILURE
    end
    return exit_code.OK
  end

  local started = os.clock()
  local code, output = seam.capture({ argv = argv, cwd = root, tmp_dir = root .. "/tmp", env = child_env })
  local sum = M.summary_of(output or "")
  local failed = code ~= 0 or not sum or sum.failures > 0 or sum.errors > 0
  if failed then
    if output and output ~= "" then
      io.stdout:write(output)
      if output:sub(-1) ~= "\n" then io.stdout:write("\n") end
    end
    if not sum then
      io.stdout:write("test: 没有输出汇总行（没跑完或超时），已计入 errors\n")
      io.stdout:write(string.format("0 successes / 0 failures / 1 errors / 0 pending : %.2f seconds\n", os.clock() - started))
    end
    return exit_code.FAILURE
  end
  if sum.successes == 0 then
    io.stdout:write("test: 这次一条用例都没有跑到（--filter 是否写错？），0 成功不等于通过\n")
  end
  io.stdout:write(string.format("%d successes / %d failures / %d errors / %d pending : %.2f seconds\n",
    sum.successes, sum.failures, sum.errors, sum.pending, os.clock() - started))
  return exit_code.OK
end

return M
