-- 模拟客户端首包、Lv1 船体和商店界面，故障由各用例在返回对象上注入。
local ship = require("tests.support.ship_probe_fixture")
local vector = ship.vector
local make_cframe = ship.cframe

local function make_part(name, pivot)
  return {
    Name = name,
    RenderMeshId = "official://mesh/58637",
    SkinId = "official://skin/58637_0",
    ModelVisible = true,
    ModelAlpha = 1,
    GetPivot = function(self)
      return self.pivot
    end,
    pivot = pivot,
  }
end

local function color(alpha)
  return { r = 255, g = 255, b = 255, a = alpha }
end

local function make_label(root, children, name, x, y, width, height, text)
  local node = {
    Name = name,
    Parent = root,
    Anchor = vector(0, 1),
    Position = vector(x, 210 - y),
    Size = vector(width, height),
    Visible = true,
    Opacity = 1,
    Text = text,
    TextColor = color(255),
  }
  children[#children + 1] = node
  return node
end

local function make_button(root, children, name, x, y, width, height, text)
  local node = {
    Name = name,
    Parent = root,
    Anchor = vector(0, 1),
    Position = vector(x, 210 - y),
    Size = vector(width, height),
    Visible = true,
    Opacity = 1,
    ButtonText = text,
    ButtonTextColor = color(255),
    ButtonNormalColor = color(255),
    ButtonDisableColor = color(255),
    Disabled = false,
  }
  children[#children + 1] = node
  return node
end

local function make_shop()
  local screenRoot = { Size = vector(1920, 1080) }
  local children = {}
  local root = {
    Name = "m0_sample_shop_panel",
    Parent = screenRoot,
    Anchor = vector(0, 1),
    Position = vector(32, 1080 - 196),
    Size = vector(560, 210),
    Visible = true,
    Opacity = 1,
    Color = color(210),
    GetChildren = function(self)
      return self.children
    end,
    children = children,
  }

  local header = make_label(root, children, "m0_shop_header", 16, 10, 528, 32, "M0 样品商店 | 进度: 3 | 钻石: 100")
  local status = make_label(root, children, "m0_recovery_status", 16, 50, 332, 40, "同步状态: 已同步")
  local retry = make_button(root, children, "m0_retry_sync_btn", 360, 52, 88, 36, "重试")
  local reconcile = make_button(root, children, "m0_reconcile_btn", 456, 52, 88, 36, "核对")
  local autoLabel = make_label(root, children, "m0_auto_aim_status", 16, 98, 256, 44, "自瞄: 未购买")
  local autoBuy = make_button(root, children, "m0_auto_aim_buy_btn", 280, 98, 120, 44, "购买")
  local autoToggle = make_button(root, children, "m0_auto_aim_toggle_btn", 408, 98, 136, 44, "自瞄: 关")
  local diamondLabel = make_label(root, children, "m0_diamond_100_status", 16, 150, 384, 44, "100钻石: 可购买 (0/10)")
  local diamondBuy = make_button(root, children, "m0_diamond_100_buy_btn", 408, 150, 136, 44, "购买")

  return {
    uiBuilt = true,
    rootNode = root,
    headerLabel = header,
    statusLabel = status,
    retryButton = retry,
    reconcileButton = reconcile,
    itemWidgets = {
      auto_aim = { label = autoLabel, buyButton = autoBuy, toggleButton = autoToggle },
      diamond_100 = { label = diamondLabel, buyButton = diamondBuy },
    },
    viewState = {
      hasShopSync = true,
      entryId = "entry-1",
      recoveryStatus = "ready",
      diamondBalance = 100,
    },
  }
end

local function make_fixture()
  local shipPivot = make_cframe(40, 2, -60, 0.7)
  local shipUnit = {
    Name = "m0_ship_voyage-1",
    ModelVisible = false,
    GetPivot = function()
      return shipPivot
    end,
  }
  local parts = {}
  for index = 1, 62 do
    local localPosition = vector(
      ((index - 1) % 5 - 2) * 0.45,
      ((index - 1) % 4) * 0.3 - 0.1,
      ((index - 1) % 7 - 3) * 0.45
    )
    if index == 1 then
      localPosition = vector(0.795, 0.16, 0.001)
    end
    parts[index] = make_part(string.format("%03d_中式龙炮炮身", index), shipPivot * make_cframe(localPosition.x, localPosition.y, localPosition.z))
  end
  local descendants = { table.unpack(parts) }
  descendants[#descendants + 1] = { Name = "PresetLink" }
  local modelRoot = {
    Name = "战舰Lv1",
    Parent = shipUnit,
    GetPivot = function()
      return shipPivot
    end,
    GetDescendants = function()
      return descendants
    end,
  }
  local presetUri = "map://preset/1a8bb20849a34b45875609a3889ef5d8"
  local adapter = { id = "ship_preset:ship_lv1", presetUri = presetUri }
  local handle = {
    adapterId = adapter.id,
    presetUri = presetUri,
    rootUnit = modelRoot,
    localPivot = make_cframe(0, 0, 0),
    voyageId = "voyage-1",
  }
  local shop = make_shop()
  local screenRoot = shop.rootNode.Parent
  local main = {
    runtime = {
      remoteEvent = {},
      syncState = {
        recoveryStatus = "ready",
        currentSnapshot = {
          entryId = "entry-1",
          voyageId = "voyage-1",
          confirmedProgress = 3,
          controllable = true,
        },
        readiness = { scene = true, character = true, network = true },
      },
    },
    shipPresentation = {
      state = {
        shipUnit = shipUnit,
        boundVoyageId = "voyage-1",
        controllable = true,
        appearanceAdapter = adapter,
        appearanceHandle = handle,
      },
    },
    shopPanel = shop,
  }
  local euiManager = {
    GetRootNode = function()
      return screenRoot
    end,
    GetDeviceResolution = function()
      return vector(1920, 1080)
    end,
  }
  local services = {
    RunService = {
      IsStudio = function()
        return true
      end,
    },
    Players = {
      LocalPlayer = { PlayerGui = { EuiManager = euiManager } },
    },
  }
  local game = {
    GetService = function(_self, name)
      return services[name]
    end,
  }
  return {
    main = main,
    game = game,
    shipUnit = shipUnit,
    shipPivot = shipPivot,
    modelRoot = modelRoot,
    parts = parts,
    shop = shop,
  }
end

return make_fixture
