local weapon_gesture = require("client.rules.weapon_gesture")

describe("武器瞄准与松手发射", function()
  local start = { x = 500, y = 200 }
  local view = {
    shipForward = { x = 0, z = 2 },
    cameraForward = { x = 1, z = 0 },
    cameraRight = { x = 0, z = 1 },
  }

  it("触点 0 点按火炮，沿松手时的船头满程发射一次", function()
    local gesture = weapon_gesture.new(100)
    gesture:begin("cannon", 0, start)
    assert.are.same({
      weapon = "cannon", aimMode = "tap", direction = { x = 0, z = 1 }, rangeFraction = 1,
    }, gesture:release("cannon", 0, { x = 501, y = 201 }, false, view))
    assert.is_nil(gesture:release("cannon", 0, start, false, view))
  end)

  it("拖动鱼雷按当前镜头换算斜向近射，松手取最终落指位置并封顶", function()
    local gesture = weapon_gesture.new(100)
    gesture:begin("torpedo", 4, start)
    gesture:move("torpedo", 4, { x = 494, y = 208 }, false)
    local preview = gesture:preview(view)
    assert.are.equal("drag", preview.aimMode)
    assert.are.equal("torpedo", preview.weapon)
    assert.near(0.8, preview.direction.x, 1e-6)
    assert.near(-0.6, preview.direction.z, 1e-6)
    assert.near(0.1, preview.rangeFraction, 1e-6)

    local rotated = { cameraForward = { x = 0, z = -1 } }
    assert.are.same({
      weapon = "torpedo", aimMode = "drag", direction = { x = 0, z = 1 }, rangeFraction = 1,
    }, gesture:release("torpedo", 4, { x = 500, y = 30 }, false, rotated))
    assert.is_nil(gesture:preview(view))
  end)

  it("在取消区松手撤销，离开后可继续瞄准，无移动事件也按结束位置判定", function()
    local gesture = weapon_gesture.new(100)
    local target = { x = 500, y = 205 }
    gesture:begin("cannon", 0, start)
    gesture:move("cannon", 0, target, true)
    assert.are.same({ weapon = "cannon", cancelled = true }, gesture:preview(view))
    gesture:move("cannon", 0, target, false)
    assert.are.equal(0.05, gesture:preview(view).rangeFraction)
    assert.is_nil(gesture:release("cannon", 0, target, true, view))
    assert.is_nil(gesture:preview(view))
    assert.is_nil(gesture:release("cannon", 0, target, false, view))

    gesture:begin("torpedo", 0, start)
    assert.is_nil(gesture:release("torpedo", 0, target, true, view))
    gesture:begin("cannon", 0, start)
    assert.are.equal("drag", gesture:release("cannon", 0, target, false, view).aimMode)
  end)

  it("只认第一个武器触点，另一手乱序抬起、跨控件与重放均不改预览", function()
    local gesture = weapon_gesture.new(100)
    local point = { x = 480, y = 200 }
    gesture:begin("torpedo", 3, start)
    gesture:move("torpedo", 3, point, false)
    gesture:begin("cannon", 7, point)
    gesture:begin("torpedo", 3, point)
    gesture:move("torpedo", 7, start, true)
    assert.is_nil(gesture:release("torpedo", 7, start, false, view))
    assert.is_nil(gesture:release("cannon", 3, start, false, view))
    local expected = {
      weapon = "torpedo", aimMode = "drag", direction = { x = 0, z = -1 }, rangeFraction = 0.2,
    }
    assert.are.same(expected, gesture:preview(view))
    assert.are.same(expected, gesture:release("torpedo", 3, point, false, view))
    assert.is_nil(gesture:release("cannon", 7, start, false, view))
  end)

  it("中断清除瞄准，旧抬起无效，复用同一触点也只响应新操作", function()
    local gesture = weapon_gesture.new(100)
    gesture:begin("torpedo", 0, start)
    gesture:cancel()
    assert.is_nil(gesture:preview(view))
    assert.is_nil(gesture:release("torpedo", 0, start, false, view))
    gesture:begin("cannon", 0, start)
    assert.are.equal("tap", gesture:release("cannon", 0, start, false, view).aimMode)
  end)

  it("缺少有效触点、位置或船头时收起手势，避免向协议发送无效方向", function()
    local gesture = weapon_gesture.new(100)
    assert.is_false(gesture:begin("cannon", nil, start))
    assert.is_false(gesture:begin("shop", 0, start))
    assert.is_false(gesture:begin("cannon", 0, { x = math.huge, y = 0 }))
    gesture:begin("torpedo", 0, start)
    assert.is_nil(gesture:release("torpedo", 0, nil, false, view))
    assert.is_nil(gesture:preview(view))
    gesture:begin("cannon", 0, start)
    assert.is_nil(gesture:release("cannon", 0, start, false, { shipForward = { x = 0, z = 0 } }))
    gesture:begin("cannon", 0, start)
    local parallel = { cameraForward = { x = 0, z = 1 }, cameraRight = { x = 0, z = 1 } }
    assert.is_nil(gesture:release("cannon", 0, { x = 550, y = 150 }, false, parallel))
    assert.is_nil(gesture:preview(view))
  end)
end)
