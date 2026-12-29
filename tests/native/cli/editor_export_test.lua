local dkjson = require("dkjson")
local fs = require("tests.support.fs_fixture")
local interpreter = require("tests.support.interpreter")
local seam = require("tools.seam")

local HOST = "D:/host"
local TARGET = HOST .. "/data/ModelPrefab.lua"
local HEADER = "-- 由 tools/export_model_prefabs.lua 从本图 PrefabService 导出。\n"
local ORIGINAL = HEADER .. "return {\n  [\"old\"] = \"map://preset/old\",\n}\n"

local function run_cli(args, env)
  local argv = { interpreter.path(), fs.repo_root() .. "/tools/cli.lua" }
  for _, arg in ipairs(args) do argv[#argv + 1] = arg end
  return seam.capture({ argv = argv, cwd = fs.repo_root(), tmp_dir = fs.repo_root() .. "/tmp", env = env })
end

local function json_response(value, code, stderr)
  return {
    code = code or 0,
    stdout = dkjson.encode(value),
    stderr = stderr or "",
  }
end

local function idle_status()
  return {
    map_id = "map-1",
    is_se_mode = true,
    edit_mode = true,
    in_game_runtime = false,
    editor_state = "idle",
  }
end

local function exec_reply(result)
  return {
    success = true,
    execution_mode = "sync_eval",
    result = result,
    result_truncated = false,
  }
end

local function fixture(opts)
  opts = opts or {}
  local files = {
    [HOST .. "/eggy.json"] = opts.config or dkjson.encode({
      isSEMap = true,
      projectID = "map-1",
      projectName = "cannon",
    }),
    [TARGET] = ORIGINAL,
  }
  if opts.previous ~= nil then files[TARGET] = opts.previous end
  local replies = opts.replies or {
    json_response(idle_status()),
    json_response(exec_reply("map://preset/z zeta|map://preset/a alpha")),
  }
  local writes, calls = {}, {}
  local ctx = {
    workspace = {
      resolve = function()
        if opts.workspace == false then return nil, "未设置宿主" end
        return HOST
      end,
    },
    seam = {
      strip_utf8_bom = seam.strip_utf8_bom,
      read_file = function(path) return files[path] end,
      lexists = function(path) return files[path] ~= nil end,
      write_file = function(path, body)
        writes[#writes + 1] = { path = path, body = body }
        if opts.write_fails then return nil, "写入失败" end
        files[path] = body
        return true
      end,
      editor_cli = function()
        if opts.cli == false then return nil, "找不到 editor-cli" end
        return "editor-cli"
      end,
      capture_split = function(spec)
        calls[#calls + 1] = spec.argv
        assert.is_true(#replies > 0, "意外的 editor-cli 调用")
        local reply = table.remove(replies, 1)
        return reply.code, reply.stdout, reply.stderr
      end,
    },
  }

  local stdout, stderr = {}, {}
  local out = {
    write = function(text) stdout[#stdout + 1] = text end,
    print = function(text) stdout[#stdout + 1] = text .. "\n" end,
    err = function(text) stderr[#stderr + 1] = text .. "\n" end,
  }

  return {
    calls = calls,
    writes = writes,
    files = files,
    stdout = function() return table.concat(stdout) end,
    stderr = function() return table.concat(stderr) end,
    run = function(apply)
      return require("tools.export_model_prefabs").run({ apply = apply == true }, ctx, out)
    end,
  }
end

local function assert_failure(opts, code, message)
  local f = fixture(opts)
  assert.are.equal(code, f.run(opts.apply), f.stderr())
  assert.are.equal(opts.previous or ORIGINAL, f.files[TARGET])
  if opts.write_fails then
    assert.are.equal(1, #f.writes)
  else
    assert.are.same({}, f.writes)
  end
  if message then assert.matches(message, f.stderr()) end
  return f
end

describe("editor export-model-prefabs CLI", function()
  it("帮助退出 0 并列出导出动作，未知参数退出 2", function()
    local code, out = run_cli({ "editor", "export-model-prefabs", "--help" })
    assert.are.equal(0, code, out)
    assert.matches("export%-model%-prefabs", out)
    assert.matches("%-%-apply", out)

    code, out = run_cli({ "editor", "export-model-prefabs", "--unknown" })
    assert.are.equal(2, code, out)
    assert.matches("未知参数", out)
  end)

  it("原有 editor 帮助仍包含 open、status、stop", function()
    local code, out = run_cli({ "editor", "open", "--help" })
    assert.are.equal(0, code, out)
    for _, action in ipairs({ "open", "status", "stop" }) do
      assert.matches(action, out)
    end
  end)

  it("真实入口默认不写宿主，--apply 才写入临时映射", function()
    local tmp = fs.temp_dir()
    local ok, err = pcall(function()
      fs.write_file(tmp .. "/eggy.json", dkjson.encode({
        isSEMap = true, projectID = "map-1", projectName = "cannon",
      }))
      local fake_cli = tmp .. "/fake_editor_cli.lua"
      fs.write_file(fake_cli, [==[
assert(arg[1] == "--editor-instance" and arg[2] == "cannon" and arg[3] == "--json")
if arg[4] == "status" then
  print([[{"map_id":"map-1","is_se_mode":true,"edit_mode":true,"in_game_runtime":false,"editor_state":"idle"}]])
elseif arg[4] == "exec" then
  print([[{"success":true,"execution_mode":"sync_eval","result":"map://preset/z zeta|map://preset/a alpha","result_truncated":false}]])
else
  error("unexpected command")
end
]==])
      local cli = tmp .. "/editor-cli.cmd"
      fs.write_file(cli, "@echo off\r\n\"" .. interpreter.path() .. "\" \"" .. fake_cli .. "\" %*\r\n")
      local env = { EGGY_WORKSPACE = tmp, EGGITOR_CLI = cli }
      local target = tmp .. "/data/ModelPrefab.lua"

      local code, out = run_cli({ "editor", "export-model-prefabs" }, env)
      assert.are.equal(0, code, out)
      assert.matches("%[\"alpha\"%] = \"map://preset/a\"", out)
      assert.is_false(fs.exists(target))

      code, out = run_cli({ "editor", "export-model-prefabs", "--apply" }, env)
      assert.are.equal(0, code, out)
      assert.are.equal(HEADER, fs.slurp(target):sub(1, #HEADER))
      assert.matches("%[\"zeta\"%] = \"map://preset/z\"", fs.slurp(target))
    end)
    fs.rmrf(tmp)
    assert.is_true(ok, tostring(err))
  end)
end)

describe("模型预设导出", function()
  it("默认预览输出完整排序映射且不写文件", function()
    local f = fixture()
    assert.are.equal(0, f.run(false), f.stderr())
    local expected = HEADER .. "return {\n"
      .. "  [\"alpha\"] = \"map://preset/a\",\n"
      .. "  [\"zeta\"] = \"map://preset/z\",\n"
      .. "}\n"
    assert.are.equal(expected, f.stdout())
    assert.are.equal(ORIGINAL, f.files[TARGET])
    assert.are.same({}, f.writes)
    assert.are.equal("cannon", f.calls[1][3])
    assert.are.equal("status", f.calls[1][5])
    assert.are.equal("exec", f.calls[2][5])
  end)

  it("--apply 保留原始文件头并替换本工具生成的映射", function()
    local f = fixture({ apply = true })
    assert.are.equal(0, f.run(true), f.stderr())
    assert.are.equal(1, #f.writes)
    assert.are.equal(TARGET, f.writes[1].path)
    assert.are.equal(HEADER, f.files[TARGET]:sub(1, #HEADER))
    assert.matches("%[\"alpha\"%] = \"map://preset/a\"", f.files[TARGET])
    assert.matches("已导出 2 个模型预设", f.stdout())
  end)

  it("内容未变时不重写", function()
    local body = HEADER .. "return {\n"
      .. "  [\"alpha\"] = \"map://preset/a\",\n"
      .. "  [\"zeta\"] = \"map://preset/z\",\n"
      .. "}\n"
    local f = fixture({ previous = body })
    assert.are.equal(0, f.run(true), f.stderr())
    assert.are.same({}, f.writes)
    assert.matches("未变", f.stdout())
  end)

  it("缺宿主是用法错误，缺 editor-cli 是外部工具不可用", function()
    assert_failure({ workspace = false }, 2, "未设置宿主")
    assert_failure({ cli = false }, 3, "找不到 editor%-cli")
  end)

  it("项目绑定或空闲编辑态不符时失败且不继续导出", function()
    local not_se = fixture({ config = dkjson.encode({
      isSEMap = false, projectID = "map-1", projectName = "cannon",
    }) })
    assert.are.equal(1, not_se.run(true))
    assert.are.same({}, not_se.writes)

    local wrong_map = idle_status()
    wrong_map.map_id = "other"
    local f = assert_failure({ replies = { json_response(wrong_map) } }, 1, "空闲编辑态")
    assert.are.equal(1, #f.calls)

    local running = idle_status()
    running.in_game_runtime = true
    assert_failure({ replies = { json_response(running) } }, 1, "空闲编辑态")
  end)

  it("CLI 失败、空结果、截断结果均不破坏已有映射", function()
    assert_failure({ replies = {
      json_response(idle_status()),
      { code = 7, stdout = "", stderr = "exec failed" },
    } }, 1, "editor%-cli 执行失败")
    assert_failure({ replies = {
      json_response(idle_status()), json_response(exec_reply("")),
    } }, 1, "未获取到模型预设")
    local truncated = exec_reply("map://preset/a alpha")
    truncated.result_truncated = true
    assert_failure({ replies = {
      json_response(idle_status()), json_response(truncated),
    } }, 1, "截断")
  end)

  it("重名、分隔符和控制字符均拒绝整批结果", function()
    assert_failure({ replies = {
      json_response(idle_status()),
      json_response(exec_reply("map://preset/a same|map://preset/b same")),
    } }, 1, "重名")
    assert_failure({ replies = {
      json_response(idle_status()),
      json_response(exec_reply("map://preset/a bad|name")),
    } }, 1)
    assert_failure({ replies = {
      json_response(idle_status()),
      json_response(exec_reply("map://preset/a bad\nname")),
    } }, 1, "控制字符")
  end)

  it("非本工具生成的已有文件和写入失败均返回业务错误", function()
    assert_failure({ apply = true, previous = "return { custom = true }\n" }, 1, "并非本工具生成")
    assert_failure({ apply = true, write_fails = true }, 1, "写入失败")
  end)
end)
