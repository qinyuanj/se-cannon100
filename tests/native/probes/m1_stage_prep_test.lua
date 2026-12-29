local fs = require("tests.support.fs_fixture")
local seam = require("tools.seam")

describe("M1 暂存入口离线准备", function()
  it("默认、Join 与压测三种暂存入口均按新主入口锚点生成且可过 luac 语法检查", function()
    local root = fs.repo_root()
    local script = ([[
param([string]$Repo, [string]$Work)
$ErrorActionPreference = "Stop"
. (Join-Path $Repo "tools/e2e/m1_stage.ps1")
$repo = $Repo
foreach ($case in @(
  @{ name = "normal"; stage = "m1_contest_abc123"; join = $false; load = $false },
  @{ name = "join"; stage = "m1_contest_abc123"; join = $true; load = $false },
  @{ name = "load"; stage = "m1_contest_loadabc123"; join = $true; load = $true }
)) {
  $stageDir = Join-Path $Work $case.name
  New-Item -ItemType Directory -Path (Join-Path $stageDir "server") -Force | Out-Null
  if ($case.load) {
    Set-M1Stage -Stage $stageDir -Scope $case.stage -Join $case.join -FullTier -Persistent
  } else {
    Set-M1Stage -Stage $stageDir -Scope $case.stage -Join $case.join
  }
  & luac -p (Join-Path $stageDir "server/main.lua")
  if ($LASTEXITCODE -ne 0) { throw "生成的 server/main.lua 语法检查失败" }
}
$badRepo = Join-Path $Work "bad-repo"
New-Item -ItemType Directory -Path (Join-Path $badRepo "server") -Force | Out-Null
Set-Content -LiteralPath (Join-Path $badRepo "server/main.lua") -Value "return {}" -Encoding utf8
$repo = $badRepo
$badStage = Join-Path $Work "bad-stage"
New-Item -ItemType Directory -Path $badStage -Force | Out-Null
$failed = $false
try {
  Set-M1Stage -Stage $badStage -Scope "m1_contest_abc123" -Join $false
} catch {
  $failed = $true
}
if (-not $failed) { throw "锚点不符时未中止" }
Write-Output "OK"
]])
    local dir = fs.temp_dir()
    local ok, code, out = pcall(function()
      local path = dir .. "/stage-prep.ps1"
      fs.write_file(path, script .. "\n")
      return seam.capture({ argv = { "pwsh", "-NoProfile", "-File", path, "-Repo", root, "-Work", dir } })
    end)
    assert.is_true(ok, tostring(code))
    assert.equal(0, code, out)

    local normal = assert(fs.slurp(dir .. "/normal/server/main.lua"))
    assert.matches('assert%(game:GetService%("RunService"%)%:IsStudio%(%)%)', normal)
    assert.matches('testScope = "m1_contest_abc123"', normal)
    assert.matches("local TEST_GATE_MODE = runtime%.DEFAULT_TEST_GATE_MODE", normal)
    assert.matches('profileBridge = datastore_bridge%.new%({', normal)

    local joined = assert(fs.slurp(dir .. "/join/server/main.lua"))
    assert.matches('local TEST_GATE_MODE = "test"', joined)
    assert.matches('assert%(game:GetService%("RunService"%)%:IsStudio%(%) and TEST_GATE_MODE == "test"%)', joined)
    assert.is_nil(joined:find("admit_verified_connection", 1, true))
    assert.matches("rt:relay_client%(player%)", joined)
    assert.matches("releaseManifest%.build_handshake%(constants%.SIDES%.CLIENT%)", joined)
    assert.matches("rt:handle_client_message%(player, request%)", joined)

    local loaded = assert(fs.slurp(dir .. "/load/server/main.lua"))
    assert.matches("local prepareLoad = %(function%(%)", loaded)
    assert.matches("prepareLoad%(game, profileBridge, true, true%)", loaded)
    assert.is_false(fs.exists(dir .. "/bad-stage/server/main.lua"))
    fs.rmrf(dir)
  end)
end)
