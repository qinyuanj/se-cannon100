local make_scene = require("tests.support.weapon_fixture")
local ship = require("tests.support.ship_probe_fixture")

local function probe_session(scene)
  local main = { runtime = scene.runtime, shipPresentation = scene.presentation }
  local logs = {}
  local env = setmetatable({
    require = function(name)
      if name == "client.main" then return main end
      return require(name)
    end,
    print = function(line) logs[#logs + 1] = line end,
  }, { __index = scene.env })
  return assert(loadfile("tools/e2e/m1_weapon_probe.lua", "t", env)), main, logs
end

describe("武器手势实机探针", function()
  it("从当前控件中心换算设备坐标，重复注入可读取计数且不重复监听", function()
    local scene = make_scene()
    local run, main, logs = probe_session(scene)
    local initial = run()
    assert.matches("cannon_ui=1653.2,259.7 cannon_px=827,410", initial, 1, true)
    assert.matches("torpedo_ui=1449.7,224.6 torpedo_px=725,428", initial, 1, true)
    assert.matches("cancel_ui=1555.0,505.4 cancel_px=777,287", initial, 1, true)
    local button = scene.nodes["btn_火炮"]
    button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = button.Position })
    assert.matches("active=cannon", run(), 1, true)
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = button.Position })
    assert.matches("began=1 moved=0 ended=1 intents=1", run(), 1, true)
    assert.matches("operationId=cli:op:1", table.concat(logs, "\n"), 1, true)
    main.weaponProbe.stop()
    local count = #logs
    button.OnTouchBegan:Fire({ TouchID = 1, BeganPosition = button.Position })
    assert.are.equal(count, #logs)
  end)

  it("回读按住期间的摇杆、操船续发、实际船位与世界方向，区分松手后位移", function()
    local scene = make_scene()
    local run, _, logs = probe_session(scene)
    run()
    local button = scene.nodes["btn_鱼雷"]
    local point = ship.vector(button.Position.x + 45, button.Position.y)
    button.OnTouchBegan:Fire({ TouchID = 2, BeganPosition = button.Position })
    scene.input.stick = ship.vector(0, 1)
    scene:tick(0.04)
    button.OnTouchMoved:Fire({ TouchID = 2, MovedPosition = point })
    scene.hull.pivot = ship.cframe(0, 0, 2)
    scene:tick(0.16)
    assert.matches("aimMode=drag dir=1.0000,0.0000", run(), 1, true)
    button.OnTouchEnded:Fire({ TouchID = 2, EndedPosition = point })
    scene.hull.pivot = ship.cframe(0, 0, 9)
    scene:tick(0.16)
    local result = run()
    assert.matches("began=1 moved=1 ended=1 intents=1", result, 1, true)
    assert.matches("seq=0..2 frames=2 joystick=2 wasd=0 moving=2 meters=2.000", result, 1, true)
    assert.matches("operationId=cli:op:1", result, 1, true)
    assert.matches("INTENT n=1 operationId=cli:op:1", table.concat(logs, "\n"), 1, true)
    assert.matches("weapon=torpedo phase=moved id=2", table.concat(logs, "\n"), 1, true)
  end)

  it("保留实际摇杆事件与异地松手位置，即使没有移动回调也能核对取消时的意图增量", function()
    local scene = make_scene()
    local run, main, logs = probe_session(scene)
    run()
    scene.input.JoystickStart:Fire()
    local button = scene.nodes["btn_火炮"]
    button.OnTouchBegan:Fire({ TouchID = 0, BeganPosition = button.Position })
    scene.input.JoystickMove:Fire(0, 1, 1)
    scene.input.heldKey = 87
    scene:tick(0.04)
    scene.input.heldKey = nil
    scene.input.JoystickEnd:Fire()
    scene:tick(0.04)
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = scene.nodes["btn_取消瞄准"].Position })
    local report = run()
    assert.matches("ended=1 intents=0 cancelEnds=1", report, 1, true)
    assert.matches("frames=2 joystick=0 wasd=1 moving=1 meters=0.000", report, 1, true)
    local trace = table.concat(logs, "\n")
    assert.matches("JOYSTICK phase=move x=0.000 y=1.000 length=1.000", trace, 1, true)
    assert.matches("phase=ended id=0 ui=1555.0,505.4 px=777,287", trace, 1, true)
    scene.presentation:stop()
    assert.is_nil(main.weaponProbe)
  end)

  it("在按住中途注入也采到后续移动与商店接管，回执区分当前预览和上一发", function()
    local scene = make_scene()
    local run, _, logs = probe_session(scene)
    local button = scene.nodes["btn_火炮"]
    local start = { TouchID = 0, BeganPosition = button.Position }
    button.OnTouchBegan:Fire(start)
    run()
    scene:tick(0.04)
    assert.matches("frames=1", run(), 1, true)
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = button.Position })
    button.OnTouchBegan:Fire(start)
    scene.nodes.m0_sample_shop_panel.OnTouchBegan:Fire({ TouchID = 1 })
    button.OnTouchEnded:Fire({ TouchID = 0, EndedPosition = button.Position })
    local summary = run()
    assert.matches("active=none", summary, 1, true)
    assert.matches("intents=1", summary, 1, true)
    assert.matches("lastWeapon=cannon lastMode=tap", summary, 1, true)
    assert.matches("SHOP node=m0_sample_shop_panel id=1", table.concat(logs, "\n"), 1, true)
  end)
end)
