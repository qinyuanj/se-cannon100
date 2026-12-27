local make_scene = require("tests.support.weapon_fixture")
local ship = require("tests.support.ship_probe_fixture")
local vec = ship.vector

describe("出船后的武器控件", function()
  it("面板只收起四个右侧动作键，每次销毁按当次原值恢复并移除监听", function()
    local enabled = { true, true, false, true, true, true }
    local scene = make_scene(nil, enabled)
    local function listeners(count)
      assert.are.equal(count, scene.input.InputBegan:listener_count())
      assert.are.equal(count, scene.input.InputChanged:listener_count())
      assert.are.equal(count, scene.input.InputEnded:listener_count())
      assert.are.equal(count, scene.input.WindowFocusReleased:listener_count())
    end
    assert.are.same({ true, false, false, false, false, true }, enabled)
    listeners(1)
    local old = scene.nodes["btn_火炮"]
    old:Destroy()
    assert.are.same({ true, true, false, true, true, true }, enabled)
    assert.are.equal(0, old.OnTouchEnded:listener_count())
    listeners(0)
    enabled[3], enabled[5] = true, false
    scene:tick(0.03)
    assert.are.same({ true, false, false, false, false, true }, enabled)
    listeners(1)
    scene.nodes["panel_武器"]:Destroy()
    assert.are.same({ true, true, true, true, false, true }, enabled)
    listeners(0)
    scene:tick(0.03)
    scene.hooks.onSnapshotApplied(scene.runtime, { entryId = "entry", voyageId = "first", controllable = false })
    assert.are.same({ true, true, true, true, false, true }, enabled)
    listeners(0)
    scene:bind("next")
    listeners(1)
    scene.presentation:stop()
    assert.are.same({ true, true, true, true, false, true }, enabled)
    listeners(0)
    for _, write in ipairs(scene.coreWrites) do
      assert.is_true(write[1] >= 2 and write[1] <= 5)
    end
  end)

  it("面板未建成时保留全部原生操作，重试成功后才收起并在角色移除时恢复", function()
    local enabled = { true, true, true, true, true, false }
    local scene = make_scene("btn_鱼雷", enabled)
    assert.are.same({}, scene.coreWrites)
    scene:tick(0.03)
    assert.are.same({ true, false, false, false, false, false }, enabled)
    scene.hooks.onCharacterRemoving(scene.runtime)
    assert.are.same({ true, true, true, true, true, false }, enabled)
  end)

  it("本人快照更新保留同代次手势，同船切换连接后原触点松手无效", function()
    local scene = make_scene()
    local old = scene.nodes["btn_火炮"]
    local start = { TouchID = 7, BeganPosition = old.Position }
    local finish = { TouchID = 7, EndedPosition = old.Position }
    old.OnTouchBegan:Fire(start)
    local snap = { entryId = "entry", voyageId = "first", controllable = true, connectionEpoch = 1 }
    scene.hooks.onSnapshotApplied(scene.runtime, snap)
    assert.is_not_nil(scene.presentation.weaponPreview:now())
    snap.connectionEpoch = 2
    scene.hooks.onSnapshotApplied(scene.runtime, snap)
    assert.is_nil(scene.presentation.weaponPreview:now())
    scene:tick(0.03)
    local current = scene.nodes["btn_火炮"]
    current.OnTouchBegan:Fire(start)
    old.OnTouchEnded:Fire(finish)
    assert.are.equal(0, #scene.shots)
    current.OnTouchEnded:Fire(finish)
    assert.are.equal(1, #scene.shots)
  end)

  it("持续推摇杆时松开火炮只交一次意图，随后松摇杆立即停船", function()
    local scene = make_scene()
    scene.input.stick = vec(0, 1)
    scene:tick(0.03)
    local button = assert(scene.nodes["btn_火炮"])
    local preview = scene.presentation.weaponPreview
    button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = button.Position })
    assert.is_true(scene.nodes["btn_取消瞄准"].Visible)
    assert.are.equal("tap", preview:now().aimMode)
    assert.are.equal(0, #scene.shots)
    scene:tick(0.16)
    local target = vec(button.Position.x + 42, button.Position.y)
    button.OnTouchMoved:Fire({ TouchID = 0, MovedPosition = target })
    assert.are.equal("drag", preview:now().aimMode)
    assert.are.equal(1, preview:now().direction.x)
    local before = preview:now()
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = target })
    button.OnClicked:Fire()
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = target })
    assert.is_nil(preview:now())
    assert.is_false(scene.nodes["btn_取消瞄准"].Visible)
    assert.are.same({ before }, scene.shots)
    assert.are.equal(2, #scene.controls)
    assert.are.equal(1, scene.controls[2].dirZ)
    scene.input.stick = vec(0, 0)
    scene:tick(0.03)
    assert.is_true(scene.controls[3].isStop)
    assert.are.equal(3, scene.controls[3].inputSeq)
  end)

  it("先松摇杆，独立鼠标按下再松开不打断触点 7 的拖动", function()
    local scene = make_scene()
    local button = scene.nodes["btn_火炮"]
    local target = vec(button.Position.x + 42, button.Position.y)
    scene.input.stick = vec(0, 1)
    scene:tick(0.03)
    button.OnTouchBegan:Fire({ TouchID = 7, BeganPosition = button.Position })
    button.OnTouchMoved:Fire({ TouchID = 7, MovedPosition = target })
    scene.input.mouseDown = true
    scene:tick(0.03)
    scene.input.mouseDown = false
    scene.input.stick = vec(0, 0)
    scene:tick(0.03)
    assert.is_true(scene.controls[#scene.controls].isStop)
    assert.is_not_nil(scene.presentation.weaponPreview:now())
    assert.are.equal("drag", scene.presentation.weaponPreview:now().aimMode)
    button.OnTouchEnded:Fire({ TouchID = 7, EndedPosition = target })
    assert.are.equal(1, #scene.shots)
    assert.are.equal("drag", scene.shots[1].aimMode)
  end)

  it("触摸开始时鼠标已按下，其他输入的取消和丢键仍不影响原触点", function()
    local scene = make_scene()
    local button = scene.nodes["btn_火炮"]
    local input = scene.input
    input.mouseDown = true
    input.lastType = scene.env.Enums.UserInputType.Touch
    button.OnTouchBegan:Fire({ TouchID = 3, BeganPosition = button.Position })
    for _, source in ipairs({ 1, 6, 7 }) do
      input.InputChanged:Fire({ UserInputState = 3, UserInputType = source })
      assert.is_not_nil(scene.presentation.weaponPreview:now())
    end
    input.mouseDown = false
    scene:tick(0.03)
    button.OnTouchEnded:Fire({ TouchID = 3, EndedPosition = button.Position })
    assert.are.equal(1, #scene.shots)
  end)

  it("先松摇杆后鱼雷仍在瞄准，拖入取消区可见提示且松手不提交", function()
    local scene = make_scene()
    local button = scene.nodes["btn_鱼雷"]
    local cancel = scene.nodes["btn_取消瞄准"]
    local preview = scene.presentation.weaponPreview
    scene.input.stick = vec(1, 0)
    scene:tick(0.03)
    button.OnTouchBegan:Fire({ TouchID = 3, BeganPosition = button.Position })
    scene.input.stick = vec(0, 0)
    scene:tick(0.03)
    assert.is_true(scene.controls[2].isStop)
    button.OnTouchEnded:Fire({ TouchID = 9, EndedPosition = button.Position })
    assert.are.equal("torpedo", preview:now().weapon)
    button.OnTouchMoved:Fire({ TouchID = 3, MovedPosition = cancel.Position })
    assert.is_true(preview:now().cancelled)
    assert.are.equal("松手取消", cancel.ButtonText)
    button.OnTouchEnded:Fire({ TouchID = 3, EndedPosition = cancel.Position })
    assert.is_nil(preview:now())
    assert.is_false(cancel.Visible)
    assert.are.equal(0, #scene.shots)
    button.OnTouchBegan:Fire({ TouchID = 3, BeganPosition = button.Position })
    button.OnTouchEnded:Fire({ TouchID = 3, EndedPosition = cancel.Position })
    assert.are.equal(0, #scene.shots)
  end)

  it("切换出船、角色移除、失去操控和停用时断开旧控件，同号触点可重新点按", function()
    local scene = make_scene()
    local preview = scene.presentation.weaponPreview
    local function press()
      local button = scene.nodes["btn_鱼雷"]
      button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = button.Position })
      assert.is_truthy(preview:now())
      return button
    end
    local function release(button)
      button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = button.Position })
    end

    local old = press()
    scene:bind("second")
    assert.is_nil(preview:now())
    local nextButton = press()
    release(old)
    assert.are.equal(0, #scene.shots)
    scene.hooks.onCharacterRemoving(scene.runtime)
    scene:tick(0.03)
    assert.is_nil(preview:now())
    assert.is_nil(scene.nodes["panel_武器"])
    scene:bind("second")
    local fresh = press()
    release(nextButton)
    release(fresh)
    assert.are.equal(1, #scene.shots)
    press()
    scene.hooks.onSnapshotApplied(scene.runtime, { entryId = "entry", voyageId = "second", controllable = false })
    assert.is_nil(preview:now())
    release(fresh)
    scene:bind("third")
    local last = press()
    scene.presentation:stop()
    assert.is_nil(preview:now())
    release(last)
    assert.are.equal(1, #scene.shots)
  end)

  it("控件被宿主销毁时立即收起预览，恢复后旧监听不再提交", function()
    local scene = make_scene()
    local old = scene.nodes["btn_火炮"]
    local start = { TouchID = 0, BeganPosition = old.Position }
    local finish = { TouchID = 0, EndedPosition = old.Position }
    old.OnTouchBegan:Fire(start)
    old:Destroy()
    assert.is_nil(scene.presentation.weaponPreview:now())
    scene:tick(0.03)
    local current = scene.nodes["btn_火炮"]
    assert.are_not.equal(old, current)
    old.OnTouchBegan:Fire(start)
    old.OnTouchEnded:Fire(finish)
    current.OnTouchBegan:Fire(start)
    current.OnTouchEnded:Fire(finish)
    assert.are.equal(1, #scene.shots)
    current.OnTouchBegan:Fire(start)
    scene.nodes["panel_武器"]:Destroy()
    assert.is_nil(scene.presentation.weaponPreview:now())
    scene:tick(0.03)
    current.OnTouchEnded:Fire(finish)
    assert.are.equal(1, #scene.shots)
  end)

  it("窗口失焦立即清空瞄准，旧松手无效，同号触点首次重新点按只提交一次", function()
    local scene = make_scene()
    local button = scene.nodes["btn_火炮"]
    local start = { TouchID = 0, BeganPosition = button.Position }
    local finish = { TouchID = 0, EndedPosition = button.Position }
    button.OnTouchBegan:Fire(start)
    assert.are.equal("cannon", scene.presentation.weaponPreview:now().weapon)
    scene.input.WindowFocusReleased:Fire()
    assert.is_nil(scene.presentation.weaponPreview:now())
    assert.is_false(scene.nodes["btn_取消瞄准"].Visible)
    button.OnTouchEnded:Fire(finish)
    assert.are.equal(0, #scene.shots)
    button.OnTouchBegan:Fire(start)
    button.OnTouchEnded:Fire(finish)
    assert.are.equal(1, #scene.shots)
    assert.are.equal("tap", scene.shots[1].aimMode)
  end)

  it("窗口失焦后漏掉旧抬起，同号触点重按并右拖，松手只提交一次", function()
    local scene = make_scene()
    local button = scene.nodes["btn_火炮"]
    local preview = scene.presentation.weaponPreview
    local center = button.Position
    local left = vec(center.x - 42, center.y)
    button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = center })
    assert.are.equal("tap", preview:now().aimMode)
    scene.input.WindowFocusReleased:Fire()

    button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = left })
    button.OnTouchMoved:Fire({ TouchID = 0, MovedPosition = center })
    local aim = preview:now()
    assert.are.equal("drag", aim.aimMode)
    assert.are.same({ x = 1, z = 0 }, aim.direction)
    assert.are.equal(0, #scene.shots)
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = center })
    assert.are.same({ aim }, scene.shots)
  end)

  it("读取失焦信号返回 nil 或抛错时仍可用 Esc 取消，再次点按正常提交", function()
    for _, focusMode in ipairs({ "missing", "throws" }) do
      local scene = make_scene(nil, nil, focusMode)
      local button = scene.nodes["btn_鱼雷"]
      local start = { TouchID = 0, BeganPosition = button.Position }
      local finish = { TouchID = 0, EndedPosition = button.Position }
      button.OnTouchBegan:Fire(start)
      assert.are.equal("torpedo", scene.presentation.weaponPreview:now().weapon)
      scene.input.InputBegan:Fire({ KeyCode = scene.env.Enums.KeyCode.Escape })
      assert.is_nil(scene.presentation.weaponPreview:now())
      button.OnTouchEnded:Fire(finish)
      assert.are.equal(0, #scene.shots)
      button.OnTouchBegan:Fire(start)
      button.OnTouchEnded:Fire(finish)
      assert.are.equal(1, #scene.shots)
    end
  end)

  it("引擎取消、Esc、PC 按键状态丢失和心跳中断都撤销瞄准，正常松手仍可发射", function()
    local scene = make_scene()
    local button = scene.nodes["btn_火炮"]
    local function press()
      button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = button.Position })
      assert.is_truthy(scene.presentation.weaponPreview:now())
    end
    local function check_cancel()
      assert.is_nil(scene.presentation.weaponPreview:now())
      button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = button.Position })
      assert.are.equal(0, #scene.shots)
    end
    press()
    scene.input.InputEnded:Fire({ UserInputState = 3 })
    check_cancel()
    press()
    scene.input.InputBegan:Fire({ KeyCode = 27 })
    check_cancel()
    scene.input.mouseDown = true
    scene.input.lastType = scene.env.Enums.UserInputType.MouseButton1
    press()
    scene.input.InputChanged:Fire({ UserInputState = 3, UserInputType = 7 })
    assert.is_not_nil(scene.presentation.weaponPreview:now())
    scene.input.InputEnded:Fire({ UserInputState = 3, UserInputType = 1 })
    check_cancel()
    press()
    scene:tick(0.04)
    scene.input.mouseDown = false
    scene:tick(0.04)
    check_cancel()
    press()
    scene:tick(0.7)
    check_cancel()
    press()
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = button.Position })
    assert.are.equal(1, #scene.shots)
  end)

  it("按住时跟随镜头转向刷新预览，稳定帧保持预览，松手与预览一致", function()
    local scene = make_scene()
    local button = scene.nodes["btn_火炮"]
    local point = vec(button.Position.x, button.Position.y + 75)
    button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = button.Position })
    button.OnTouchMoved:Fire({ TouchID = 0, MovedPosition = point })
    local preview = scene.presentation.weaponPreview
    assert.are.equal(1, preview:now().direction.z)
    scene.camera.CFrame = ship.cframe(0, 0, 0, math.pi / 2)
    scene:tick(0.03)
    local rotated = preview:now()
    assert.near(1, rotated.direction.x, 1e-6)
    scene:tick(0.03)
    assert.are.equal(rotated, preview:now())
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = point })
    assert.are.same(rotated, scene.shots[1])
  end)

  it("商店截获点击、武器拖到商店和其他弹窗接管时都不开火", function()
    local scene = make_scene()
    local button = scene.nodes["btn_火炮"]
    local shop = scene.nodes.m0_sample_shop_panel
    local target = vec(shop.Position.x + 15, shop.Position.y - 15)
    local start = { TouchID = 0, BeganPosition = button.Position }
    local finish = { TouchID = 0, EndedPosition = button.Position }
    button.OnTouchBegan:Fire(start)
    scene.nodes.m0_reconcile_btn.OnTouchBegan:Fire({ TouchID = 2, BeganPosition = target })
    assert.is_nil(scene.presentation.weaponPreview:now())
    button.OnTouchEnded:Fire(finish)
    button.OnTouchBegan:Fire(start)
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = target })
    button.OnTouchBegan:Fire(start)
    scene.hooks.onInputInterrupted(scene.runtime)
    button.OnTouchEnded:Fire(finish)
    assert.are.equal(0, #scene.shots)
    button.OnTouchBegan:Fire(start)
    button.OnTouchEnded:Fire(finish)
    assert.are.equal(1, #scene.shots)
  end)

  it("有效释放携带 runtime 分配的操作编号供表现层观察，取消和重复抬起不计数", function()
    local scene = make_scene()
    local observed = {}
    local handle = scene.presentation.weaponReleased:subscribe(function(event)
      observed[#observed + 1] = event
    end)
    local button = scene.nodes["btn_火炮"]
    local start = { TouchID = 0, BeganPosition = button.Position }
    local finish = { TouchID = 0, EndedPosition = button.Position }
    button.OnTouchBegan:Fire(start)
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = scene.nodes["btn_取消瞄准"].Position })
    button.OnTouchBegan:Fire(start)
    button.OnTouchEnded:Fire(finish)
    button.OnTouchEnded:Fire(finish)
    assert.are.same({ { intent = scene.shots[1], operationId = "cli:op:1" } }, observed)
    handle:dispose()
  end)

  it("控件创建中断时回收半成品，下一帧恢复且不打断航行", function()
    local scene = make_scene("btn_鱼雷")
    assert.is_nil(scene.nodes["panel_武器"])
    scene.input.stick = vec(1, 0)
    scene:tick(0.03)
    assert.are.equal(1, scene.controls[1].dirX)
    local button = scene.nodes["btn_鱼雷"]
    button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = button.Position })
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = button.Position })
    assert.are.equal(1, #scene.shots)
  end)

  it("商店只派发点击时也收起已按住的火炮", function()
    local scene = make_scene()
    local cannon = scene.nodes["btn_火炮"]
    cannon.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = cannon.Position })
    scene.nodes.m0_reconcile_btn.OnClicked:Fire()
    cannon.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = cannon.Position })
    assert.are.equal(0, #scene.shots)
  end)
end)
