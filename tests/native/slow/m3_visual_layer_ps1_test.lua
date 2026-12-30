local json = require("dkjson")
local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")

-- 归属 L3 Transport：通过单次 pwsh 驱动批量验收 m3_visual_layer.ps1 守卫与 Verify 逻辑。
describe("M3 视觉层脚本离线编排", function()
  it("m3_visual_layer.ps1 强制 -Apply/-AllowDelete 守卫、透传 -EditorInstance 且 Verify 必比 fogState", function()
    local dir = fs.temp_dir()
    local ok, err = pcall(function()
      local workspace = dir .. "/workspace"
      fs.mkdirp(workspace)
      fs.write_file(workspace .. "/eggy.json", '{"projectID":"test-map"}')
      local fake = dir .. "/fake_cli.lua"
      fs.write_file(fake, [=[
local args = { ... }
local logPath = os.getenv("VL_FAKE_LOG")
local fogState = os.getenv("VL_FAKE_FOG") or "fog_count=1~sea_atmospheric_fog|enabled=true|density=6|start=150|end=480"
local cmd, file, instance
for i = 1, #args do
  if args[i] == "--file" then file = args[i + 1] end
  if args[i] == "--editor-instance" then instance = args[i + 1] end
  if args[i] == "status" or args[i] == "map" or args[i] == "exec" then cmd = args[i] end
end
local function log_line(line)
  if not logPath then return end
  local f = assert(io.open(logPath, "a"))
  f:write(line, "\n")
  f:close()
end
if cmd == "status" then
  log_line("status:" .. tostring(instance))
  print('{"success":true,"map_id":"test-map","map_name":"\\u767e\\u4eba\\u6d77\\u6218\\u5927\\u4e71\\u6597","is_se_mode":true,"edit_mode":true,"in_game_runtime":false,"editor_state":"idle"}')
  os.exit(0)
elseif cmd == "map" then
  print('{"success":true,"dirty":false}')
  os.exit(0)
end
local h = assert(io.open(file, "rb"))
local body = h:read("*a")
h:close()
if body:find("fog_count=", 1, true) then
  log_line("fog:" .. tostring(instance))
  print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. fogState .. '"}')
  os.exit(0)
end
if body:find("local run = (function()", 1, true) then
  local m1mode = body:match('return run%(editor,.-, "([^"]+)", %[%[')
  log_line("m1:" .. tostring(m1mode) .. ":" .. tostring(instance))
  if m1mode == "roots" then
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"Folder|sea_visual_layer"}')
  elseif m1mode == "prefabs" then
    local p = {}
    for i = 1, 92 do p[i] = "map://p" .. i .. "|p" .. i end
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. table.concat(p, "~") .. '"}')
  elseif m1mode == "poses" then
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"island|0,0,0"}')
  elseif m1mode and m1mode:match("^objects%d+$") then
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"1~Folder|sea_visual_layer"}')
  else
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"check_ok"}')
  end
  os.exit(0)
end
if body:find("scene.check(", 1, true) or body:find("scene.inspect(", 1, true) then
  local m3mode = body:match('local requireStatic = "([^"]+)"')
  log_line("m3:" .. tostring(m3mode) .. ":" .. tostring(instance))
  if m3mode == "Sites" then
    local s = {}
    for i = 1, 7 do s[i] = "s" .. i .. "|owned" end
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"' .. table.concat(s, "~") .. '"}')
  else
    print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"m3_ok"}')
  end
  os.exit(0)
end
local mode = body:match('MaterialParam%.New, plan, "([^"]+)",')
log_line("visual:" .. tostring(mode) .. ":" .. tostring(instance))
print('{"success":true,"execution_mode":"sync_eval","result_truncated":false,"result":"mode=' .. tostring(mode) .. '|ok=true"}')
]=])
      local cli = dir .. "/editor.cmd"
      fs.write_file(cli, '@echo off\r\nlua "' .. fake .. '" %*\r\n')
      local out = dir .. "/out"
      local log = dir .. "/calls.log"
      local resultsPath = dir .. "/results.json"
      local runner = dir .. "/runner.ps1"
      fs.write_file(runner, [=[
param([string]$OutDir, [string]$CliPath, [string]$Workspace, [string]$LogPath, [string]$ResultsPath)
$ErrorActionPreference = 'Stop'
$env:EGGY_WORKSPACE = $Workspace
$env:VL_FAKE_LOG = $LogPath

function Invoke-Case([string]$Id, [hashtable]$Params, [string]$Fog) {
  if (Test-Path -LiteralPath $LogPath) { Remove-Item -LiteralPath $LogPath -Force }
  $env:VL_FAKE_FOG = $Fog
  $ok = $true
  $outText = ''
  $errText = ''
  try {
    $outText = (@(& 'tools/e2e/m3_visual_layer.ps1' @Params 2>&1) | ForEach-Object { "$_" }) -join "`n"
  } catch {
    $ok = $false
    $errText = $_.Exception.Message
  }
  $logText = if (Test-Path -LiteralPath $LogPath) { Get-Content -Raw -LiteralPath $LogPath } else { '' }
  return [pscustomobject]@{ id = $Id; ok = $ok; output = $outText; error = $errText; log = $logText }
}

$base = @{ OutDir = $OutDir; CliPath = $CliPath }
$results = @(
  (Invoke-Case 'default_plan' ($base.Clone()) $null),
  (Invoke-Case 'apply_without_flag' ($base + @{ Action = 'Apply' }) $null),
  (Invoke-Case 'rollback_without_apply' ($base + @{ Rollback = $true; AllowDelete = $true }) $null),
  (Invoke-Case 'rollback_without_allow_delete' ($base + @{ Action = 'Rollback'; Apply = $true }) $null),
  (Invoke-Case 'snapshot' ($base + @{ Action = 'Snapshot'; EditorInstance = '19858' }) $null),
  (Invoke-Case 'verify_ok' ($base + @{ Action = 'Verify'; EditorInstance = '19858' }) $null),
  (Invoke-Case 'verify_fail' ($base + @{ Action = 'Verify'; EditorInstance = '19858' }) 'fog_count=0')
)
$results | ConvertTo-Json -Depth 6 | Set-Content -LiteralPath $ResultsPath -Encoding utf8NoBOM
]=])
      local code, output = seam.capture({
        argv = {
          "pwsh", "-NoProfile", "-File", runner,
          "-OutDir", out, "-CliPath", cli, "-Workspace", workspace, "-LogPath", log, "-ResultsPath", resultsPath,
        },
        cwd = fs.repo_root(),
      })
      assert.are.equal(0, code, output)
      local decoded = assert(json.decode(assert(fs.slurp(resultsPath))))
      local byId = {}
      for _, row in ipairs(decoded) do byId[row.id] = row end

      -- 1) 缺省 Plan 零写入
      assert.is_true(byId.default_plan.ok, byId.default_plan.error)
      assert.matches("visual:Plan:", byId.default_plan.log or "", 1, true)

      -- 2) -Action Apply 省略 -Apply 强制退化为只读 Plan
      assert.is_true(byId.apply_without_flag.ok, byId.apply_without_flag.error)
      assert.matches("visual:Plan:", byId.apply_without_flag.log or "", 1, true)
      assert.is_nil((byId.apply_without_flag.log or ""):find("visual:Apply:", 1, true))

      -- 3) -Rollback -AllowDelete 省略 -Apply 退化为只读 RollbackPlan 绝不写入
      assert.is_true(byId.rollback_without_apply.ok, byId.rollback_without_apply.error)
      assert.matches("visual:RollbackPlan:", byId.rollback_without_apply.log or "", 1, true)
      assert.is_nil((byId.rollback_without_apply.log or ""):find("visual:Rollback:", 1, true))

      -- 4) -Action Rollback -Apply 缺 -AllowDelete 被拒绝
      assert.is_false(byId.rollback_without_allow_delete.ok)
      assert.matches("AllowDelete", byId.rollback_without_allow_delete.error or "", 1, true)

      -- 5) Snapshot + Verify 透传自定义 -EditorInstance，且 fogState 漂移导致 Verify 失败
      assert.is_true(byId.snapshot.ok, byId.snapshot.error)
      assert.matches("m1:check:19858", byId.snapshot.log or "", 1, true)
      assert.matches("m3:Check:19858", byId.snapshot.log or "", 1, true)

      assert.is_true(byId.verify_ok.ok, byId.verify_ok.error)
      assert.matches("fogState=0", byId.verify_ok.output or "", 1, true)

      assert.is_false(byId.verify_fail.ok)
      assert.matches("fogState", byId.verify_fail.error or "", 1, true)
    end)
    fs.rmrf(dir)
    assert.is_true(ok, tostring(err))
  end)
end)
