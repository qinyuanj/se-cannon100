local fixture = require("tests.support.scene_probe_fixture")
local make_client = require("tests.support.m0_client_fixture")
local ship = require("tests.support.ship_probe_fixture")
local manifest = require("common.assets.migrated_manifest")

describe("一岛一港服务端探针", function()
  it("从三处固定基准炮口按抛物线查询，甲乙到箱，第三条先遇 AB36", function()
    local run, _, shots = fixture()
    local result = run()
    assert.are.same({ { 135, 135 }, { 165, 135 }, { 140, 130 } }, shots)
    assert.matches("shot1=clear", result, 1, true)
    assert.matches("shot2=clear", result, 1, true)
    assert.matches("shot3=06_椰子树76_树干_3", result, 1, true)
  end)

  it("四门逐个核查中线和两条交会船道，遇到封门的岩石报出门名", function()
    local run, physics, _, sweeps = fixture()
    assert.matches("gates=4", run(), 1, true)
    for _, quadrant in ipairs({ "WN", "EN", "ES", "WS" }) do
      local offsets = sweeps[quadrant]
      assert.are.equal(3, #offsets)
      table.sort(offsets)
      assert.is_near(-2.5, offsets[1], 1e-8)
      assert.is_near(0, offsets[2], 1e-8)
      assert.is_near(2.5, offsets[3], 1e-8)
    end
    physics.blocked = "ES"
    local ok, reason = pcall(run)
    assert.is_false(ok)
    assert.matches("harbor_east_gate_3", reason, 1, true)
  end)

  it("仅东南门沿切向正偏移一条船道受阻，回执指出对应侧道", function()
    local run, physics = fixture()
    physics.blocked, physics.blockedOffset = "ES", 2.5
    local ok, reason = pcall(run)
    assert.is_false(ok)
    assert.matches("harbor_east_gate_3 偏移 2.5 被 凸岩 阻挡", reason, 1, true)
  end)

  it("八处穿冠射线必须先碰到对应树干", function()
    local run, physics = fixture()
    assert.matches("crowns=8", run(), 1, true)
    physics.solidCrown = true
    local ok, reason = pcall(run)
    assert.is_false(ok)
    assert.matches("穿冠", reason, 1, true)
  end)
end)

describe("试航客户端炮口校准", function()
  it("船体转向后右舷中炮与挂点重合，前炮与基准炮口相差一点五毫米", function()
    local client = make_client()
    assert.matches("muzzle=0.000000 front=0.001500", client.read_voyage(), 1, true)
  end)

  it("十杀尺寸下炮口校准只叠乘一次体积线性倍率", function()
    local client = make_client({ combat = { hullTier = 1, streak = 10 } })
    local front = string.format("%.6f", 0.0015 * manifest.TEN_KILL_LINEAR_SCALE)
    assert.matches("muzzle=0.000000 front=" .. front, client.read_voyage(), 1, true)
  end)

  it("右舷中炮或前炮单独偏移超过五毫米时指出具体炮位", function()
    for _, sample in ipairs({ { 23, "炮口偏离右舷中炮" }, { 37, "基准炮偏离右舷前炮" } }) do
      local client = make_client()
      local gun = client.parts[sample[1]]
      gun.pivot = gun.pivot * ship.cframe(0.006, 0, 0)
      local ok, reason = pcall(client.read_voyage)
      assert.is_false(ok)
      assert.matches(sample[2], reason, 1, true)
    end
  end)
end)
