local fs = require("tests.support.fs_fixture")
local ship = require("tests.support.ship_probe_fixture")
local make_fixture = require("tests.support.m0_client_fixture")
local vector = ship.vector
local PROBE_PATH = fs.repo_root() .. "/tools/e2e/m0_client_probe.lua"

local function run_probe(fixture)
  local env = {
    game = fixture.game,
    require = function(name)
      if name == "client.main" then
        return fixture.main
      end
      return require(name)
    end,
  }
  setmetatable(env, { __index = _G })
  local chunk = assert(loadfile(PROBE_PATH, "t", env))
  return chunk()
end

local function assert_contains(result, text)
  assert.is_true(result:find(text, 1, true) ~= nil, result)
end

local function assert_failure(fixture, reason)
  local result = run_probe(fixture)
  assert_contains(result, "M0_CLIENT ok=false")
  assert_contains(result, reason)
  return result
end

describe("M0 客户端实机探针", function()
  it("真实 Lv1 预设挂接和完整商店通过，并保留既有诊断行", function()
    local result = run_probe(make_fixture())
    assert_contains(result, "M0_CLIENT ok=true")
    assert_contains(result, "shipBoundVoyage=voyage-1")
    assert_contains(result, "shopChildren=9 shopVisible=9")
    assert_contains(result, "appearance=ship_preset:ship_lv1")
    assert_contains(result, "renderParts=62/62 renderVisible=62")
    assert_contains(result, "shopValid=10/10 err=none")
    assert_contains(result, "M0_CLIENT_HEADER text=海战商店")
    assert_contains(result, "M0_CLIENT_AUTOAIM label=自瞄: 未购买")
    assert_contains(result, "M0_CLIENT_DIAMOND label=100钻石: 可购买")
  end)

  it("按根节点和子件的实际锚点换算边界", function()
    local fixture = make_fixture()
    local root = fixture.shop.rootNode
    root.Anchor = vector(0.5, 0.5)
    root.Position.x = root.Position.x + root.Size.x * 0.5
    root.Position.y = root.Position.y - root.Size.y * 0.5
    for _, child in ipairs(root.children) do
      child.Anchor = vector(0.5, 0.5)
      child.Position.x = child.Position.x + child.Size.x * 0.5
      child.Position.y = child.Position.y - child.Size.y * 0.5
    end
    assert_contains(run_probe(fixture), "M0_CLIENT ok=true")
  end)

  it("缺外观句柄和权威简化船未隐藏均明确失败", function()
    local missing = make_fixture()
    missing.main.shipPresentation.state.appearanceHandle = nil
    assert_failure(missing, "appearance_handle_missing")

    local visibleHull = make_fixture()
    visibleHull.shipUnit.ModelVisible = true
    assert_failure(visibleHull, "authoritative_hull_visible")
  end)

  it("预设未挂到权威船或根枢轴偏离均失败", function()
    local detached = make_fixture()
    detached.modelRoot.Parent = nil
    assert_failure(detached, "appearance_parent_mismatch")

    local shifted = make_fixture()
    shifted.modelRoot.GetPivot = function()
      return shifted.shipPivot * ship.cframe(3, 0, 0)
    end
    assert_failure(shifted, "appearance_pivot_mismatch")
  end)

  it("渲染子件遗留拍摄区、隐藏或透明均失败", function()
    local stray = make_fixture()
    stray.parts[1].pivot = stray.shipPivot * ship.cframe(253, 0, 256)
    assert_failure(stray, "render_part_out_of_bounds")

    local hidden = make_fixture()
    hidden.parts[2].ModelVisible = false
    assert_failure(hidden, "render_part_hidden")

    local transparent = make_fixture()
    transparent.parts[2].ModelAlpha = 0
    assert_failure(transparent, "render_part_transparent")
  end)

  it("九个子件全部可见也不能掩盖关键商店控件缺失", function()
    local fixture = make_fixture()
    fixture.shop.itemWidgets.diamond_100.buyButton = nil
    local result = assert_failure(fixture, "shop_control_missing:diamondBuy")
    assert_contains(result, "shopChildren=9 shopVisible=9")
  end)

  it("隐藏、空文字、透明和偏出面板的商店控件均失败", function()
    local hidden = make_fixture()
    hidden.shop.headerLabel.Visible = false
    assert_failure(hidden, "shop_hidden:header")

    local empty = make_fixture()
    empty.shop.retryButton.ButtonText = "  "
    assert_failure(empty, "shop_empty_text:retry")

    local transparent = make_fixture()
    transparent.shop.statusLabel.Opacity = 0
    assert_failure(transparent, "shop_transparent:status")

    local transparentText = make_fixture()
    transparentText.shop.itemWidgets.auto_aim.label.TextColor.a = 0
    assert_failure(transparentText, "shop_text_transparent:autoAimLabel")

    local outside = make_fixture()
    outside.shop.itemWidgets.auto_aim.buyButton.Position.x = 2000
    assert_failure(outside, "shop_outside:autoAimBuy")
  end)

  it("根面板脱离界面、隐藏、透明或偏出屏幕均失败", function()
    local detached = make_fixture()
    detached.shop.rootNode.Parent = nil
    assert_failure(detached, "shop_root_detached")

    local hidden = make_fixture()
    hidden.shop.rootNode.Visible = false
    assert_failure(hidden, "shop_hidden:root")

    local transparent = make_fixture()
    transparent.shop.rootNode.Color.a = 0
    assert_failure(transparent, "shop_transparent:root")

    local outside = make_fixture()
    outside.shop.rootNode.Position.x = -500
    assert_failure(outside, "shop_root_outside")
  end)

  it("九个子件全隐藏、子件缺失或航次不一致均失败", function()
    local hidden = make_fixture()
    for _, child in ipairs(hidden.shop.rootNode.children) do child.Visible = false end
    assert_contains(assert_failure(hidden, "shop_hidden:header"), "shopChildren=9 shopVisible=0")

    local missing = make_fixture()
    table.remove(missing.shop.rootNode.children)
    assert_failure(missing, "shop_children_missing")

    local stale = make_fixture()
    stale.main.shipPresentation.state.boundVoyageId = "voyage-2"
    assert_failure(stale, "ship_voyage_mismatch")
  end)

  it("拦截归一化颜色误作字节值造成的近透明文字，拒绝零尺寸按钮", function()
    local dim = make_fixture()
    dim.shop.headerLabel.TextColor.a = 1
    assert_failure(dim, "shop_text_transparent:header")
    local collapsed = make_fixture()
    collapsed.shop.retryButton.Size.x = 0
    assert_failure(collapsed, "shop_outside:retry")
  end)

  it("同步未就绪保留原诊断并增加具体失败原因", function()
    local fixture = make_fixture()
    fixture.main.runtime.syncState.recoveryStatus = "recovering"
    local result = assert_failure(fixture, "sync_not_ready")
    assert_contains(result, "syncStatus=recovering")
  end)

  it("M3 主屏接管商店入口时允许旧样品根默认收起，主屏未就绪仍报隐藏失败", function()
    local fixture = make_fixture()
    fixture.shop.rootNode.Visible = false
    fixture.shop.onShopChanged = function() end
    fixture.main.combatHud = {
      uiBuilt = true,
      rootNode = { Name = "panel_m3HudRoot", Visible = true },
    }
    assert_contains(run_probe(fixture), "M0_CLIENT ok=true")

    fixture.main.combatHud.rootNode.Visible = false
    assert_failure(fixture, "shop_hidden:root")
  end)
end)
