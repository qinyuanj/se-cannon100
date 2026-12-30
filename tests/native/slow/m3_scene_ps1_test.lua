local json = require("dkjson")
local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")

-- 归属 L3 Transport：通过单次 pwsh 驱动批量验收 m3_scene.ps1 编排分支，避免在 L2 频繁冷启动 PowerShell。
describe("M3 场景脚本离线编排", function()
  local function fake_cli_source()
    return [=[
local args = { ... }
local logPath, statePath, badPose = os.getenv("M3_FAKE_LOG"), os.getenv("M3_FAKE_STATE"), os.getenv("M3_FAKE_BAD_POSE")
local expanded = os.getenv("M3_FAKE_EXPANDED") == "1"
local file, command
for i = 1, #args do
  if args[i] == "--file" then file = args[i + 1] end
  if args[i] == "status" or args[i] == "map" or args[i] == "exec" then command = args[i] end
end

local function escape(value)
  return (tostring(value):gsub("\\", "\\\\"):gsub('"', '\\"'))
end

local function ok(result)
  print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. escape(result) .. '"}')
end

local function ok_raw(result_json)
  print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. result_json .. '"}')
end

local function fail(message)
  print('{"success":false,"error":{"message":"' .. escape(message) .. '"}}')
end

local function record(mode)
  if not logPath then return end
  local log = assert(io.open(logPath, "a"))
  log:write(mode, "\n")
  log:close()
end

if command == "status" then
  print('{"success":true,"map_id":"test-map","map_name":"\\u767e\\u4eba\\u6d77\\u6218\\u5927\\u4e71\\u6597","is_se_mode":true,"edit_mode":true,"in_game_runtime":false,"editor_state":"idle"}')
  os.exit(0)
elseif command == "map" then
  print('{"success":true,"dirty":false}')
  os.exit(0)
end

local handle = assert(io.open(file, "rb"))
local body = handle:read("*a")
handle:close()

local function m1_objects()
  local spilled = statePath and io.open(statePath, "rb") ~= nil
  local query = spilled and "false" or "true"
  local position = badPose == "1" and "0.100,0.000,0.000" or "0.000,0.000,0.000"
  local row = 'SpawnLocationUnit|\\u51fa\\u751f\\u70b9|' .. position
    .. '|0.00000,0.00000,0.00000,1.00000|1.00000,1.00000,1.00000|1|nil|nil|nil|'
    .. query .. '|nil|nil|nil|false'
  if not expanded then return '1~' .. row end
  local rows = { row }
  for i = 1, 7 do rows[#rows + 1] = "Folder|owned_" .. i end
  return #rows .. "~" .. table.concat(rows, "~")
end

if body:find("local run = (function()", 1, true) then
  local mode = body:match('return run%(editor,.-, "([^"]+)", %[%[')
  record("M1:" .. tostring(mode))
  if mode == "roots" then
    if expanded then
      local roots = { "root1" }
      for i = 1, 7 do roots[#roots + 1] = "owned_" .. i end
      ok(table.concat(roots, "~"))
    else
      ok("root1")
    end
  elseif mode == "prefabs" then
    local values = {}
    for i = 1, 92 do values[i] = "prefab_" .. i end
    ok(table.concat(values, "~"))
  elseif mode == "poses" then
    ok("pose")
  elseif mode and mode:match("^objects%d+$") then
    ok_raw(m1_objects())
  elseif mode == "check" then
    ok("check_ok")
  else
    fail("未知 M1 场景操作 " .. tostring(mode))
  end
  os.exit(0)
end

local rows = assert(body:find("local rows = {}", 1, true))
local runtime = body:sub(rows)
local mode = runtime:match('local requireStatic = "([^"]+)"')
local staticEnabled = runtime:match('if (true) then%s+return table%.concat%(scene%.static_optimize') ~= nil
if staticEnabled then
  local staticMode = runtime:match('scene%.static_optimize%(world, plan, "([^"]+)"%)')
  record(staticMode)
  ok("static")
elseif mode == "Check" or mode == "GeometryCheck" then
  record(mode)
  ok("revision=test")
elseif mode == "UndoPlan" or mode == "Rollback" then
  record(mode)
  if mode == "Rollback" and statePath then
    local state = assert(io.open(statePath, "wb"))
    state:write("rolled")
    state:close()
  end
  ok("shoals=+0 walls=0")
elseif mode == "Sites" then
  record("Sites")
  local values = {}
  for i = 1, 7 do values[i] = "owned_" .. i .. "|owned" end
  ok(table.concat(values, "~"))
elseif mode == "Owned" then
  record("Owned")
  local values = {}
  for i = 1, 7 do values[i] = "owned_" .. i end
  ok(table.concat(values, "~"))
else
  record(tostring(mode))
  fail("未知修订操作 " .. tostring(mode))
end
]=]
  end

  local function prefab_json()
    local values = {}
    for i = 1, 92 do values[i] = '"prefab_' .. i .. '"' end
    return table.concat(values, ",")
  end

  local function spawn_row(query, position)
    return 'SpawnLocationUnit|\\u51fa\\u751f\\u70b9|' .. position
      .. '|0.00000,0.00000,0.00000,1.00000|1.00000,1.00000,1.00000|1|nil|nil|nil|'
      .. query .. '|nil|nil|nil|false'
  end

  local function before_json(objects, revision)
    local values = {}
    for i, row in ipairs(objects) do values[i] = '"' .. row .. '"' end
    local revisionField = revision == false and ""
      or ',"revision":"0123456789abcdef0123456789abcdef"'
    return '{"projectID":"test-map","dirty":false' .. revisionField
      .. ',"roots":["root1"],"poses":["pose"],"checks":["check_ok"],"prefabs":[' .. prefab_json()
      .. '],"objects":[' .. table.concat(values, ",") .. ']}'
  end

  local function run_batch(specs)
    local dir = fs.temp_dir()
    local ok, result = pcall(function()
      local workspace = dir .. "/workspace"
      fs.mkdirp(workspace)
      fs.write_file(workspace .. "/eggy.json", '{"projectID":"test-map"}')
      local fake = dir .. "/fake_cli.lua"
      fs.write_file(fake, fake_cli_source())
      local cli = dir .. "/editor.cmd"
      fs.write_file(cli, '@echo off\r\nlua "' .. fake .. '" %*\r\n')
      local planPath = dir .. "/cases.json"
      local resultsPath = dir .. "/results.json"
      local payload = {}
      for index, spec in ipairs(specs) do
        local out = dir .. "/out_" .. index
        fs.mkdirp(out)
        fs.write_file(out .. "/Before.json", before_json(spec.objects, not (spec.env and spec.env.M3_FAKE_LEGACY == "1")))
        payload[#payload + 1] = {
          id = spec.id,
          action = spec.action,
          out = out,
          log = dir .. "/calls_" .. index .. ".log",
          state = dir .. "/state_" .. index .. ".txt",
          apply = spec.apply == true,
          allowDelete = spec.allowDelete == true,
          env = spec.env or {},
        }
      end
      fs.write_file(planPath, json.encode(payload))
      local runner = dir .. "/runner.ps1"
      fs.write_file(runner, [=[
param([string]$PlanPath, [string]$CliPath, [string]$Workspace, [string]$ResultsPath)
$ErrorActionPreference = 'Stop'
$cases = Get-Content -Raw -LiteralPath $PlanPath | ConvertFrom-Json
$results = @()
foreach ($c in $cases) {
  $env:EGGY_WORKSPACE = $Workspace
  $env:M3_FAKE_LOG = $c.log
  $env:M3_FAKE_STATE = $c.state
  $env:M3_FAKE_LEGACY = $c.env.M3_FAKE_LEGACY
  $env:M3_FAKE_EXPANDED = $c.env.M3_FAKE_EXPANDED
  $env:M3_FAKE_BAD_POSE = $c.env.M3_FAKE_BAD_POSE
  $params = @{ Action = $c.action; OutDir = $c.out; CliPath = $CliPath }
  if ($c.apply) { $params.Apply = $true }
  if ($c.allowDelete) { $params.AllowDelete = $true }
  $ok = $true
  $errText = ''
  $outText = ''
  try {
    $outText = (@(& 'tools/e2e/m3_scene.ps1' @params 2>&1) | ForEach-Object { "$_" }) -join "`n"
  } catch {
    $ok = $false
    $errText = $_.Exception.Message
  }
  $calls = if (Test-Path -LiteralPath $c.log) { @(Get-Content -LiteralPath $c.log) } else { @() }
  $results += [pscustomobject]@{
    id = $c.id
    ok = $ok
    output = $outText
    error = $errText
    calls = $calls
    hasSnapshot = (Test-Path -LiteralPath (Join-Path $c.out 'Snapshot.json'))
  }
}
$results | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ResultsPath -Encoding utf8NoBOM
]=])
      local code, output = seam.capture({
        argv = {
          "pwsh", "-NoProfile", "-File", runner,
          "-PlanPath", planPath, "-CliPath", cli, "-Workspace", workspace, "-ResultsPath", resultsPath,
        },
        cwd = fs.repo_root(),
      })
      assert.are.equal(0, code, output)
      local decoded = assert(json.decode(assert(fs.slurp(resultsPath))))
      local byId = {}
      for _, row in ipairs(decoded) do byId[row.id] = row end
      return byId
    end)
    fs.rmrf(dir)
    assert.is_true(ok, tostring(result))
    return result
  end

  local results
  setup(function()
    local row = spawn_row("true", "0.000,0.000,0.000")
    results = run_batch({
      { id = "static_visual", action = "StaticVisual", objects = { "placeholder" }, apply = true },
      { id = "static_obstacles", action = "StaticObstacles", objects = { "placeholder" }, apply = true },
      { id = "rb_static_visual", action = "RollbackStaticVisual", objects = { "placeholder" } },
      { id = "rb_static_obstacles", action = "RollbackStaticObstacles", objects = { "placeholder" } },
      { id = "legacy_check", action = "Check", objects = { "placeholder" }, env = { M3_FAKE_LEGACY = "1" } },
      { id = "normal_check", action = "Check", objects = { "placeholder" } },
      {
        id = "legacy_snapshot",
        action = "Snapshot",
        objects = { row },
        env = { M3_FAKE_LEGACY = "1", M3_FAKE_EXPANDED = "1" },
      },
      { id = "rb_ok", action = "Rollback", objects = { row }, apply = true, allowDelete = true },
      {
        id = "rb_bad_pose",
        action = "Rollback",
        objects = { row },
        apply = true,
        allowDelete = true,
        env = { M3_FAKE_BAD_POSE = "1" },
      },
    })
  end)

  it("静态写入先执行 GeometryCheck，回退预演真正走只读 CheckAll", function()
    assert.is_true(results.static_visual.ok, results.static_visual.error)
    assert.are.same({ "Sites", "GeometryCheck", "ApplyVisual", "CheckVisual", "GeometryCheck" },
      results.static_visual.calls)
    assert.is_true(results.static_obstacles.ok, results.static_obstacles.error)
    assert.are.same({ "Sites", "GeometryCheck", "ApplyObstacles", "CheckObstacles", "GeometryCheck" },
      results.static_obstacles.calls)
    assert.is_true(results.rb_static_visual.ok, results.rb_static_visual.error)
    assert.are.same({ "Sites", "CheckAll" }, results.rb_static_visual.calls)
    assert.is_true(results.rb_static_obstacles.ok, results.rb_static_obstacles.error)
    assert.are.same({ "Sites", "CheckAll" }, results.rb_static_obstacles.calls)
  end)

  it("旧一岛一港样板无修订批次时 Check 与 Snapshot 只跑几何检查", function()
    assert.is_true(results.legacy_check.ok, results.legacy_check.error)
    assert.are.same({ "Sites", "GeometryCheck" }, results.legacy_check.calls)
    assert.is_true(results.normal_check.ok, results.normal_check.error)
    assert.are.same({ "Sites", "Check" }, results.normal_check.calls)
    assert.is_true(results.legacy_snapshot.ok, results.legacy_snapshot.error)
    assert.are.same("Sites", results.legacy_snapshot.calls[1])
    assert.are.same("GeometryCheck", results.legacy_snapshot.calls[2])
    assert.is_true(results.legacy_snapshot.hasSnapshot)
  end)

  it("几何回退盘点忽略出生点 CanQuery 但继续拒绝真实位姿差异", function()
    assert.is_true(results.rb_ok.ok, results.rb_ok.error)
    assert.is_false(results.rb_bad_pose.ok)
  end)
end)
