local signal = require("tests.support.ordered_signal")

local function make_client_env()
  local function node_factory(kind, props)
    local node = {}
    for key, value in pairs(props or {}) do node[key] = value end
    node.Kind = kind
    node.Visible = props.Visible ~= false
    node.OnTouchBegan = signal()
    node.OnClicked = signal()
    node.RemoveFromParent = function(self) self.Parent = nil end
    node.Destroy = function(self) self.Visible = false self.Parent = nil end
    node.HitTest = function() return true end
    return node
  end
  local screenRoot = node_factory("EUILayout", { Name = "root", Size = { x = 1920, y = 1080 } })
  local services = {
    RunService = {
      Heartbeat = signal(),
      IsStudio = function() return true end,
      IsClient = function() return true end,
      IsServer = function() return false end,
    },
    Players = { LocalPlayer = { PlayerGui = { EuiManager = { GetRootNode = function() return screenRoot end } } } },
    World = { GetServerTime = function() return 100 end },
    UserInputService = {
      ConvertUIToScreenPosition = function(_, point) return { x = point.x, y = 1080 - point.y } end,
    },
  }
  local env = setmetatable({
    game = {
      GetService = function(_, name) return services[name] end,
      CreateUnit = function(_, kind, props) return node_factory(kind, props) end,
    },
    Vector2 = { New = function(x, y) return { x = x, y = y } end },
    Color = { New = function(...) return { ... } end },
    Enums = {
      EUITextHorizontalAlignment = { Left = 0, Center = 1 },
      EUITextVerticalAlignment = { Center = 1 },
    },
    print = function() end,
  }, { __index = _G })
  env.require = function(name)
    if name:match("^client%.host%.") then
      return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
    end
    return require(name)
  end

  local shop_panel = env.require("client.host.shop_panel")
  local panel = shop_panel.create()
  local snapshot = {
    entryId = "entry-1", voyageId = "v1",
    combat = {
      hp = 500, ammoId = 1, ownedAmmo = { 1 },
      growth = { balance = 300, level = 1 }, cooldowns = {},
    },
  }
  local runtime = {
    elapsedSeconds = 0,
    syncState = { currentSnapshot = snapshot },
    sent = {},
  }
  local baseHooks = {
    onWeaponReceipt = function() end,
  }
  local hooks = shop_panel.compose_runtime_hooks(panel, baseHooks)
  runtime.hooks = hooks
  function runtime:send_ship_action(intent)
    self.sent[#self.sent + 1] = intent
    return { operationId = "cli:op:" .. tostring(#self.sent), action = intent.action }, nil
  end

  hooks.onSnapshotApplied(runtime, snapshot)
  local clientMain = { shopPanel = panel, runtime = runtime, hooks = hooks }
  env.require = function(name)
    if name == "client.main" then return clientMain end
    if name:match("^client%.host%.") then
      return assert(loadfile(name:gsub("%.", "/") .. ".lua", "t", env))()
    end
    return require(name)
  end
  return env, clientMain, services.RunService, snapshot
end

describe("M1 配件商店探针脚本", function()
  it("客户端探针重复注入只读回，记录商店意图与回执并提供像素点按位置，stop 还原钩子", function()
    local env, clientMain, run, snapshot = make_client_env()
    local loadProbe = function() return assert(loadfile("tools/e2e/m1_shop_probe.lua", "t", env))() end
    local first = loadProbe()
    assert.matches("^M1_SHOP ", first)
    assert.matches("balance=300", first, 1, true)
    assert.matches("open=false", first, 1, true)

    local probe = clientMain.shopProbe
    assert.is_not_nil(probe)
    local opened = probe.open()
    assert.matches("open=true", opened, 1, true)
    local positions = probe.positions()
    assert.matches("buy2_px=", positions, 1, true)
    assert.matches("switch2_px=", positions, 1, true)
    assert.matches("close_px=", positions, 1, true)

    clientMain.runtime:send_ship_action({ action = "shop", open = true })
    clientMain.runtime.hooks.onWeaponReceipt(clientMain.runtime, {
      action = "purchase_ammo", accepted = true, ammoId = 2, operationId = "cli:op:1",
    })
    snapshot.combat.growth.balance = 200
    snapshot.combat.ownedAmmo = { 1, 2 }
    clientMain.runtime.hooks.onSnapshotApplied(clientMain.runtime, snapshot)
    run.Heartbeat:Fire(0.03)
    local after = probe.read()
    assert.matches("intentCount=", after, 1, true)
    assert.matches("receiptCount=1", after, 1, true)
    assert.matches("owned=1,2", after, 1, true)
    assert.matches("confirmed=2@cli:op:1", after, 1, true)

    local second = loadProbe()
    assert.are.equal(after, second)
    assert.are.equal(probe, clientMain.shopProbe)

    local originalSend = probe.originalSend
    assert.is_function(probe.originalSend)
    probe.stop()
    assert.is_nil(clientMain.shopProbe)
    assert.are.equal(originalSend, clientMain.runtime.send_ship_action)
  end)

  it("服务端探针只读输出会话余额、弹种与主档钱包/装备", function()
    local run = {
      IsStudio = function() return true end,
      IsClient = function() return false end,
      IsServer = function() return true end,
    }
    local serverMain = {
      banner = { runId = "srv-test" },
      runtime = {
        banner = { runId = "srv-test" },
        registry = {
          sessionsByAccount = {
            alpha = {
              accountKey = "alpha", actorKind = "player", entryId = "e1", voyageId = "v1",
              combat = {
                hp = 500, ammoId = 2, ownedAmmo = { 1, 2 },
                growth = { balance = 200 }, cooldowns = { cannon = 0 },
              },
            },
            bot1 = {
              accountKey = "bot1", actorKind = "local_bot",
              combat = { hp = 500, ammoId = 1 },
            },
          },
        },
      },
      profileStore = {
        get_active_lease = function(_, account)
          if account ~= "alpha" then return nil end
          return {
            profile = {
              wallet = { beriBalance = 200 },
              equipment = { ammoId = 2, owned = { 1, 2, 6, 14, 20 } },
              processedOps = { a = true, b = true },
            },
          }
        end,
      },
    }
    local env = setmetatable({
      game = { GetService = function() return run end },
      print = function() end,
    }, { __index = _G })
    env.require = function(name)
      if name == "server.main" then return serverMain end
      return require(name)
    end
    local text = assert(loadfile("tools/e2e/m1_shop_probe.lua", "t", env))()
    assert.matches("^M1_SHOP_SERVER ", text)
    assert.matches("players=1", text, 1, true)
    assert.matches("balance=200", text, 1, true)
    assert.matches("ammo=2", text, 1, true)
    assert.matches("dbBalance=200", text, 1, true)
    assert.matches("equipAmmo=2", text, 1, true)
    assert.matches("ops=2", text, 1, true)
  end)
end)
