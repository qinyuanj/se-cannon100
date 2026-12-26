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
end)
