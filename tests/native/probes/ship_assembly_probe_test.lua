local fs = require("tests.support.fs_fixture")
local fixture = require("tests.support.ship_probe_fixture")
local PROBE_SOURCE = assert(fs.slurp(fs.repo_root() .. "/tools/e2e/ship_assembly_probe.lua"))
local ANCHOR = 'local shipKey = "ship_lv1"'

local function run_probe(shipKey, options)
  local mock = fixture.make_game(options or {})
  local env = setmetatable({
    game = mock.game,
    Vector3 = { New = fixture.vector },
    CFrame = {
      New = fixture.cframe,
      FromEulerAnglesYXZ = function(_pitch, yaw) return fixture.cframe(0, 0, 0, yaw) end,
    },
  }, { __index = _G })
  local loadPresentation = assert(loadfile(fs.repo_root() .. "/client/host/ship_presentation.lua", "t", env))
  local presentation = loadPresentation()
  env.require = function(name)
    if name == "client.host.ship_presentation" then return presentation end
    return require(name)
  end

  assert.are.equal(ANCHOR, PROBE_SOURCE:sub(1, #ANCHOR))
  local source, count = PROBE_SOURCE:gsub(ANCHOR, 'local shipKey = "' .. shipKey .. '"', 1)
  assert.are.equal(1, count)
  local chunk = assert(load(source, "@tools/e2e/ship_assembly_probe.lua", "t", env))
  return chunk(), mock
end

local function assert_cleanup(mock)
  assert.is_true(#mock.hulls >= 1)
  for _, hull in ipairs(mock.hulls) do
    assert.is_true(rawget(hull, "_destroyed") == true)
    assert.is_true(rawget(hull, "ModelVisible") == true)
    assert.are.equal(0, #hull:GetChildren())
  end
  for _, root in ipairs(mock.roots) do assert.is_true(rawget(root, "_destroyed") == true) end
  assert.are.equal(0, #mock.world:GetChildren())
end

describe("tools.e2e.ship_assembly_probe", function()
  it("Studio 守卫与普通/十杀装配成功输出", function()
    local guard, guardMock = run_probe("ship_lv1", { isStudio = false })
    assert.matches("^M0_ASSEMBLY ok=false key=ship_lv1 err=not_studio phase=guard cleanup=ok", guard)
    assert.are.equal(0, #guardMock.hulls)
    assert.are.equal(0, guardMock.load_count())
    for _, case in ipairs({
      { "ship_lv1", "^M0_ASSEMBLY ok=true key=ship_lv1 normal=62 scaled=62 directions=4 mirrored=0" },
      { "skin_01", "^M0_ASSEMBLY ok=true key=skin_01 normal=174 scaled=174 directions=4 mirrored=54" },
      { "skin_03", "^M0_ASSEMBLY ok=true key=skin_03 normal=420 scaled=420 directions=4 mirrored=64" },
    }) do
      local result, mock = run_probe(case[1], {})
      assert.matches(case[2], result)
      assert.matches("scaledMirrored=" .. result:match("mirrored=(%d+)"), result, 1, true)
      assert.matches("expected=" .. result:match("normal=(%d+)"), result, 1, true)
      assert.matches("replaced=[1-9]%d*", result)
      assert.are.equal(3, mock.load_count())
      assert_cleanup(mock)
    end
  end)
  it("可发现常规装配失真并清理", function()
    for _, case in ipairs({
      { { faulty = 4, sticky = true }, "^M0_ASSEMBLY ok=false key=ship_lv1 err=collision phase=normal:scan cleanup=ok" },
      { { modelDelta = -1 }, "^M0_ASSEMBLY ok=false key=ship_lv1 err=model_count phase=normal:scan cleanup=ok" },
      { { failReplacement = "part_0002" }, "^M0_ASSEMBLY ok=false key=ship_lv1 err=scale phase=normal:scan cleanup=ok" },
      { { failReplacement = "part_0002", failReplacementOnLoad = 3 }, "^M0_ASSEMBLY ok=false key=ship_lv1 err=scale phase=scaled:scan cleanup=ok" },
      { { faulty = 1, freeze = true }, "^M0_ASSEMBLY ok=false key=ship_lv1 err=follow phase=normal:follow:0 cleanup=ok" },
    }) do
      local result, mock = run_probe("ship_lv1", case[1])
      assert.matches(case[2], result)
      assert_cleanup(mock)
    end
  end)
  it("运行期异常仍解绑并销毁临时单位", function()
    local result, mock = run_probe("ship_lv1", { faulty = 1, throwAt = 2 })
    assert.matches("^M0_ASSEMBLY ok=false key=ship_lv1 err=runtime_error phase=normal:follow:%d+ cleanup=ok", result)
    assert.matches("simulated pivot failure", result, 1, true)
    assert_cleanup(mock)
  end)
  it("临时船体销毁失败时明确报告清理失败", function()
    local result = run_probe("ship_lv1", { failDestroy = true })
    assert.matches("^M0_ASSEMBLY ok=false key=ship_lv1 err=destroy phase=destroy cleanup=destroy:", result)
    assert.matches("simulated destroy failure", result, 1, true)
  end)
end)
