local fixture = require("tests.support.scene_editor_fixture")

describe("样板布景的归属与重跑", function()
  it("已有同名且同样有 84 个子孙的 AG5，只有原始位姿的回执不能授权删除", function()
    local run, base = fixture()
    local before = run("poses")
    assert.are.equal(84, #base:GetDescendants())
    local ok = pcall(run, "rollback", before)
    assert.is_nil(base.destroyed)
    assert.is_false(ok)
    assert.are.equal(before, run("poses"))
    assert.has_error(function() run("prepare") end, "新增子树在布景前已存在")
  end)

  it("第 4 段中断后重跑，原岛和新增树干都与一次布景一致", function()
    local once = fixture()
    once("island")
    local run, base, stems, extra = fixture()
    stems:FindFirstChild("01_棕榈树33_树干_5").scale.y = 0.555495
    for _, part in ipairs({ stems:FindFirstChild("01_棕榈树33_树干_4"), extra:FindFirstChild("06_椰子树76_树干_4") }) do
      part.interrupt = true
      assert.has_error(function() run("island") end, "模拟中断")
      part.interrupt = nil
    end
    run("island")
    assert.are.equal(once("poses"), run("poses"))
    local crown = base:FindFirstChild("06_椰子树76")
    assert.are.equal(0.71552, crown:GetScale().y)
    assert.is_near(147.006, crown:GetPosition().x, 1e-5)
    crown.scale.y = 0.2304
    run("island")
    assert.are.equal(0.71552, crown:GetScale().y)
    assert.are.equal(once("objects65"), run("objects65"))
  end)

  it("回退前再核对子树的完整属性，同数量替换装饰也会被拒绝", function()
    local run, base = fixture()
    local before = run("poses")
    local rows = {}
    for _, first in ipairs({ 1, 65 }) do
      for line in run("objects" .. first):gmatch("[^~]+") do
        if line:match("^海岛2/AG5/") or line:match("^海岛2/ModelUnit|AG5|") then rows[#rows + 1] = line end
      end
    end
    assert.are.equal(85, #rows)
    local owned = table.concat(rows, "~")
    local grass = base:FindFirstChild("03_高草丛643")
    grass.Name = "外来装饰"
    assert.has_error(function() run("rollback", before, owned) end, "本批创建清单与回退子树不符")
    assert.is_nil(base.destroyed)
    grass.Name = "03_高草丛643"
    assert.are.equal("回退完成", run("rollback", before, owned))
    assert.is_true(base.destroyed)
  end)

  it("berths 幂等配置深水2.0海面、光照基线与海底浅滩，违规配置被校验拒绝", function()
    local run, _, _, _, env = fixture()
    run("berths")
    run("berths")
    assert.is_true(env.lighting.FilmicTonemapEnabled)
    assert.is_near(1.60, env.lighting.Intensity, 1e-6)
    assert.is_near(0.35, env.lighting.AmbientIntensity, 1e-6)
    assert.are.equal("official://mesh/250173", env.water:GetProperty("RenderMeshId"))
    assert.are.equal("official://skin/250173_12", env.water:GetProperty("SkinId"))
    assert.is_false(env.water:GetProperty("CastShadow"))
    assert.is_near(-1.995, env.water:GetPosition().y, 1e-6)
    assert.are.equal(1000, env.water:GetScale().x)
    assert.are.equal(4, env.water:GetScale().y)
    assert.are.equal(1000, env.water:GetScale().z)

    local skinUnit = env.water:FindFirstChild("水体材质")
    assert.is_not_nil(skinUnit)
    assert.are.equal("SkinUnit", skinUnit:GetUnitType())
    assert.are.equal("official://skin/250173_12", skinUnit:GetProperty("SkinId"))
    local mp = skinUnit:GetProperty("MaterialParam")
    assert.is_true(mp.MaterialEnableTiling)
    assert.is_near(0.44, mp.MaterialDepthScale, 1e-6)
    assert.is_near(0.42, mp.MaterialDepthContrast, 1e-6)
    assert.is_near(0.88, mp.MaterialOpacityMax, 1e-6)
    assert.is_near(0.55, mp.MaterialRippleDensity, 1e-6)
    assert.is_near(0.42, mp.MaterialReflectStrength, 1e-6)
    assert.is_near(0.48, mp.MaterialReflectScope, 1e-6)
    assert.is_near(0.85, mp.MaterialFoamWidth, 1e-6)
    assert.is_near(2.0, mp.MaterialFoamSpeed, 1e-6)
    assert.is_near(0.04, mp.MaterialFoamEmis, 1e-6)
    assert.is_near(0.65, mp.MaterialEdgeWeaken, 1e-6)
    assert.is_near(0.58, mp.MaterialEdgeWidth, 1e-6)
    assert.is_false(mp.MaterialEnableRipples)

    local m1_scene = require("tools.e2e.m1_scene")
    assert.is_table(m1_scene.WATER_CONTRACT)
    assert.are.equal(18, #m1_scene.WATER_CONTRACT.materialCheckKeys)

    local seaEnv = env.world:FindFirstChild("sea_environment")
    assert.is_not_nil(seaEnv)
    assert.are.equal(6, #seaEnv:GetChildren())
    local bed = seaEnv:FindFirstChild("seabed_deep")
    assert.is_not_nil(bed)
    assert.is_false(bed:GetProperty("CastShadow"))
    assert.are.equal(1000, bed:GetScale().x)
    assert.are.equal(0.5, bed:GetScale().y)
    assert.are.equal(1000, bed:GetScale().z)

    env.root:SetPosition(env.root:GetPosition() + { x = 150, y = 0, z = 150 })
    env.world:CreateUnit("Folder", { Name = "harbor_east" })
    env.lighting.FilmicTonemapEnabled = false
    assert.has_error(function() run("check") end, "未开启 FilmicTonemapEnabled")
    env.lighting.FilmicTonemapEnabled = true
    env.water:SetProperty("CastShadow", true)
    assert.has_error(function() run("check") end, "海面未关闭 CastShadow")
    env.water:SetProperty("CastShadow", false)
    env.water:SetProperty("RenderMeshId", "official://mesh/55119")
    assert.has_error(function() run("check") end, "海面网格非 250173 水体")
    env.water:SetProperty("RenderMeshId", "official://mesh/250173")
    mp.MaterialEnableTiling = false
    assert.has_error(function() run("check") end, "水体材质开关不符 MaterialEnableTiling=false")
    mp.MaterialEnableTiling = true
    mp.MaterialEnableRipples = true
    assert.has_error(function() run("check") end, "水体材质开关不符 MaterialEnableRipples=true")
    mp.MaterialEnableRipples = false
    for _, drift in ipairs({
      { "MaterialRippleDensity", 1.15, 0.55 },
      { "MaterialReflectScope", 0.65, 0.48 },
      { "MaterialFoamSpeed", 2.4, 2.0 },
      { "MaterialFoamEmis", 0.10, 0.04 },
      { "MaterialEdgeWeaken", 0.50, 0.65 },
      { "MaterialEdgeWidth", 0.45, 0.58 },
    }) do
      mp[drift[1]] = drift[2]
      assert.has_error(function() run("check") end, "水体材质参数不符 " .. drift[1] .. "=" .. tostring(drift[2]))
      mp[drift[1]] = drift[3]
    end
    bed:Destroy()
    assert.has_error(function() run("check") end, "海底浅滩件数量异常")

    -- 重新布齐后验证 rollback 归属清单同步覆盖 sea_environment 与水体材质
    local rbRun, rbBase, _, _, rbEnv = fixture()
    local before = rbRun("poses")
    rbRun("berths")
    local rbOwned = {}
    local offset = 1
    while true do
      local page = rbRun("objects" .. offset)
      local total, rest = page:match("^(%d+)~(.*)$")
      local count = 0
      for line in rest:gmatch("[^~]+") do
        count = count + 1
        if line:match("^海岛2/AG5/") or line:match("^海岛2/ModelUnit|AG5|")
          or line == "Folder|sea_environment" or line:match("^sea_environment/")
          or line:match("^绕岛试航水面/SkinUnit|水体材质|") then
          rbOwned[#rbOwned + 1] = line
        end
      end
      offset = offset + count
      if offset > tonumber(total) then break end
    end
    assert.are.equal("回退完成", rbRun("rollback", before, table.concat(rbOwned, "~")))
    assert.is_true(rbBase.destroyed)
    assert.is_nil(rbEnv.world:FindFirstChild("sea_environment"))
    assert.is_nil(rbEnv.water:FindFirstChild("水体材质"))
  end)
end)
