local seam = require("tools.seam")
local signal = require("tests.support.ordered_signal")
local json = require("dkjson")

local function verify(...)
  return seam.capture({ argv = { "pwsh", "-NoProfile", "-File", "tools/e2e/m3_verify.ps1", ... } })
end

describe("M3 集中验收预检", function()
  it("默认离线列出 16 道门和 20 条经最近门心、门外折点至近岛水面的航线", function()
    local code, output = verify()
    assert.equal(0, code, output)
    local plan = assert(json.decode(output))
    assert.equal("plan", plan.phase)
    assert.is_false(plan.all_passed)
    assert.equal(16, #plan.gates)
    assert.equal(20, #plan.routes)
    local exits = { 3, 4, 3, 4, 3, 1, 1, 2, 1, 2, 2, 2, 2, 3, 3, 1, 1, 1, 4, 4 }
    for index, route in ipairs(plan.routes) do
      local direction = route.id:match("^(%a+)_to_")
      assert.equal("harbor_" .. direction .. "_gate_" .. exits[index], route.gate, route.id)
    end
    local points = plan.routes[1].points
    assert.same({ x = 0, z = 187.5 }, points[1])
    assert.same({ x = 18, z = 169.5 }, points[2])
    assert.near(26.485281, points[3].x, 1e-5)
    assert.near(161.014719, points[3].z, 1e-5)
    assert.near(36, math.sqrt(points[4].x ^ 2 + points[4].z ^ 2), 1e-5)
  end)
end)

local fs = require("tests.support.fs_fixture")
local fixture = require("tests.support.ship_probe_fixture")
local scene = require("common.domain.sea_map").get_scene()
local scope = "m1_contest_m3sample"

local function server()
  local roots, lines, casts = {}, {}, {}
  for _, harbor in ipairs(scene.harbors) do
    local root = { center = harbor.center, FindFirstChild = function(self, name) return self[name] end }
    for _, gate in ipairs(harbor.gates) do root[gate.name] = {} end
    roots[harbor.id] = root
  end
  for _, island in ipairs(scene.islands) do roots[island.name] = {} end
  local physics = {}
  function physics:Spherecast(start, radius, delta, params)
    assert.near(2.861786, radius, 1e-5)
    casts[#casts + 1] = { start = start, delta = delta }
    local center = params.FilterDescendantsInstances[1].center
    if self.returnBlocked and center and (start.x - center.x) * delta.x + (start.z - center.z) * delta.z < 0 then
      return {}
    end
    if self.sideBlocked and center then
      local cross = (start.x - center.x) * delta.z - (start.z - center.z) * delta.x
      if math.abs(cross) > 0.01 then return {} end
    end
    if self.blocked or (delta.x == 0 and delta.z == 27) then return {} end
  end
  local services = {
    RunService = { IsStudio = function() return true end, IsServer = function() return true end },
    PhysicsService = physics,
    World = { FindFirstChild = function(_, name) return roots[name] end },
  }
  local registry = require("server.rules.session_registry").new({
    runId = "srv-one", scene = scene, spawnPoints = { { id = "spawn", capacity = 1 } },
  })
  registry.sessionsByAccount.pc = {
    actorKind = "player", state = "active", recoveryStatus = "ready", entryId = "entry1", voyageId = "boat1",
  }
  local main = {
    profileBridge = { isolation = { testScope = scope, environment = "studio_test" } },
    profileStore = { persistent = true },
    runtime = {
      banner = { runId = "srv-one", side = "server", buildTag = "sample", protocolVersion = 6 },
      registry = registry,
    },
  }
  local env = setmetatable({
    game = { GetService = function(_, name) return services[name] end },
    print = function(line) lines[#lines + 1] = line end,
    Vector3 = { New = fixture.vector },
    RaycastParams = { New = function() return {} end },
    Enums = { RaycastFilterType = { Include = "Include" } },
    require = function(name)
      if name == "server.main" then return main end
      return require(name)
    end,
  }, { __index = _G })
  return env, lines, casts, main, physics
end

local function client(ticket)
  -- 每个预设保留一个子件以覆盖装卸，完整子件数由原有装配用例核对。
  local mock = fixture.make_game({ modelDelta = -math.huge })
  local heartbeat = signal()
  local assets = mock.game:GetService("AssetService")
  assets.AssetLoaded = signal()
  assets.AssetFetchFailed = signal()
  function assets:PreloadAsync(uris, callback)
    self.requested = uris
    self.callback = callback
    local images = require("common.assets.custom_image_manifest")
    for index, uri in ipairs(uris) do
      if index == self.missing then
        callback(uri, "failed")
      else
        -- 已缓存的皮肤图只收到预加载成功回调，其他图也会触发加载信号。
        if uri ~= images.icon_goods_skin_01 then self.AssetLoaded:emit(uri, {}) end
        callback(uri, "success")
      end
    end
  end
  local run = mock.game:GetService("RunService")
  run.IsClient = function() return true end
  run.Heartbeat = heartbeat
  local create = mock.game.CreateUnit
  function mock.game:CreateUnit(class, props)
    local value = create(self, class, props)
    if props.Parent == mock.world then
      value.AncestryChanged = signal()
      local destroy = value.Destroy
      value.Destroy = function(unit)
        destroy(unit)
        unit.AncestryChanged:emit(unit, nil)
      end
    end
    return value
  end
  local camera = { TrackingUnit = mock.world }
  local get = mock.game.GetService
  function mock.game:GetService(name)
    if name == "CameraService" then return { LiveCamera = camera } end
    return get(self, name)
  end
  local main = { m3Verify = { ticket = ticket }, runtime = {
    banner = { runId = "cli-one", side = "client", buildTag = "sample", protocolVersion = 6 },
    syncState = { recoveryStatus = "ready",
      currentSnapshot = { entryId = "entry1", voyageId = "boat1", controllable = true } },
  } }
  main.combatHud = { uiBuilt = true, rootNode = { Name = "panel_m3HudRoot", Visible = true } }
  main.shipPresentation = { state = { boundVoyageId = "boat1" } }
  mock.floor = { ModelVisible = false }
  function mock.world:FindFirstChild(name)
    if name == "大地板" then return mock.floor end
    for _, child in ipairs(self:GetChildren()) do
      if child.Name == name then return child end
    end
  end
  local lines = {}
  local env = setmetatable({
    game = mock.game,
    print = function(line) lines[#lines + 1] = line end,
    Vector3 = { New = fixture.vector },
    CFrame = { New = fixture.cframe, FromEulerAnglesYXZ = function(_, yaw) return fixture.cframe(0, 0, 0, yaw) end },
  }, { __index = _G })
  local presentation = assert(loadfile("client/host/ship_presentation.lua", "t", env))()
  env.require = function(name)
    if name == "client.main" then return main end
    if name == "client.host.ship_presentation" then return presentation end
    if name == "data.CustomAsset" then error("Studio 客户端禁止导入 data.CustomAsset") end
    return require(name)
  end
  return env, lines, heartbeat, mock, main
end

describe("M3 仅离线准备的注入文件", function()
  local dir, ticket
  setup(function()
    dir = fs.temp_dir()
    local code, output = verify("-Prepare", "-TestScope", scope, "-OutDir", dir)
    assert.equal(0, code, output)
    ticket = assert(loadfile(dir .. "/server.lua", "t", server()))()
  end)
  teardown(function() fs.rmrf(dir) end)

  it("正常服务端入口逐段球扫，每门中线双向、两条相向侧道和四港岩岸都有回执", function()
    local env, lines, casts = server()
    assert(loadfile(dir .. "/server.lua", "t", env))()
    assert.matches("BEGIN .*run=srv%-one", lines[1])
    assert.matches("RESULT .*status=PASS", lines[#lines])
    assert.equal(4 + 20 * 3 + 16 * 4, #casts)
    assert.matches("id=harbor_north_gate_1 out=clear in=clear left=clear right=clear", lines[3])
    assert.near(-casts[4].delta.z, casts[5].delta.z, 1e-5)
    assert.equal(20 + 16 + 3, #lines)
  end)

  it("中线仅返港遇阻也须失败", function()
    local env, lines, _, _, physics = server()
    physics.returnBlocked = true
    assert.has_error(assert(loadfile(dir .. "/server.lua", "t", env)))
    assert.matches("RESULT .*status=FAIL", lines[#lines])
  end)

  it("拒绝默认档和未就绪的玩家，门道受阻立即停测并留下失败终态", function()
    local env, lines, casts, main, physics = server()
    local probe = assert(loadfile(dir .. "/server.lua", "t", env))
    main.profileBridge.isolation.testScope = "m0_test"
    assert.has_error(probe)
    assert.matches("RESULT .*status=FAIL", lines[#lines])
    main.profileBridge.isolation.testScope = scope
    main.runtime.registry.sessionsByAccount.pc.recoveryStatus = "syncing"
    assert.has_error(probe)
    assert.equal(0, #casts)
    main.runtime.registry.sessionsByAccount.pc.recoveryStatus = "ready"
    physics.blocked = true
    assert.has_error(probe)
    assert.equal(2, #casts)
    assert.matches("RESULT .*status=FAIL", lines[#lines])
  end)

  it("拒绝运行时仍用旧单港、缺四港路由或隔离档回落到内存的场次", function()
    local env, lines, casts, main = server()
    local probe = assert(loadfile(dir .. "/server.lua", "t", env))
    local registry = main.runtime.registry
    registry.scene = require("common.domain.scene_config").get_scene()
    assert.has_error(probe)
    registry.scene = scene
    main.profileStore.persistent = false
    assert.has_error(probe)
    main.profileStore.persistent = true
    registry.router = nil
    assert.has_error(probe)
    assert.equal(0, #casts)
    assert.matches("RESULT .*status=FAIL", lines[#lines])
  end)

  it("客户端仅消费同轮服务端就绪回执一次，拒绝错船、默认入口和并发重复注入", function()
    local env, lines, heartbeat, mock, main = client()
    local probe = assert(loadfile(dir .. "/client.lua", "t", env))
    assert.has_error(probe)
    assert.matches("^M3_READY parent=%x+ entry=entry1 voyage=boat1$", ticket)
    main.m3Verify.ticket = ticket:gsub("boat1", "boat2")
    assert.has_error(probe)
    assert.is_nil(mock.game:GetService("AssetService").requested)
    main.m3Verify.ticket = ticket
    assert.equal("RUNNING", probe())
    assert.has_error(probe)
    assert.equal(1, heartbeat:listener_count())
    main.m3Verify.stop()
    assert.equal("FAIL", main.m3Verify.status)
    assert.is_nil(main.m3Verify.stop)
    assert.equal(0, heartbeat:listener_count())
    assert.equal(0, mock.game:GetService("AssetService").AssetLoaded:listener_count())
    assert.matches("RESULT .*status=FAIL", lines[#lines])
  end)

  it("首屏要求真实出船绑定和 M3 主屏，中央大地板可见或缺失都留失败回执", function()
    for _, change in ipairs({
      function(_, main) main.combatHud.rootNode.Visible = false end,
      function(_, main) main.shipPresentation.state.boundVoyageId = "other" end,
      function(mock) mock.floor = nil end,
      function(mock) mock.floor.ModelVisible = true end,
    }) do
      local env, lines, heartbeat, mock, main = client(ticket)
      change(mock, main)
      assert.has_error(assert(loadfile(dir .. "/client.lua", "t", env)))
      assert.matches("RESULT .*status=FAIL", lines[#lines])
      assert.is_nil(mock.game:GetService("AssetService").requested)
      assert.equal(0, heartbeat:listener_count())
    end
  end)

  it("客户端按真实 M2 装配入口逐批切换 154 个状态并回收", function()
    local env, lines, heartbeat, mock, main = client(ticket)
    assert(loadfile(dir .. "/client.lua", "t", env))()
    -- 后台实机每例可耗时数秒，持续完成新外观时不应触发整组超时。
    for _ = 1, 154 do heartbeat:emit(3) end
    assert.matches("BEGIN .*run=cli%-one", lines[1])
    assert.matches("id=first_screen hud=panel_m3HudRoot floor_visible=false$", lines[3])
    assert.equal("PASS", main.m3Verify.status)
    assert.is_nil(main.m3Verify.stop)
    assert.matches("RESULT .*status=PASS", lines[#lines])
    local states = {}
    for _, line in ipairs(lines) do
      local id = line:match(" id=(t%d_%S+)")
      if id then states[id] = true end
    end
    for tier = 1, 7 do
      for index = 0, 10 do
        local skin = index == 0 and "base" or ("skin_%02d"):format(index)
        for _, size in ipairs({ "normal", "tenkill" }) do
          assert.is_true(states[("t%d_%s_%s"):format(tier, skin, size)])
        end
      end
    end
    local assets = mock.game:GetService("AssetService")
    assert.equal(32, #assets.requested)
    local seen = {}
    for _, uri in ipairs(assets.requested) do
      assert.matches("^custom://.+", uri)
      assert.is_nil(seen[uri])
      seen[uri] = true
    end
    assert.equal(0, assets.AssetLoaded:listener_count())
    assert.equal(0, assets.AssetFetchFailed:listener_count())
    assert.equal(154, #mock.hulls)
    assert.equal(0, #mock.world:GetChildren())
    assert.equal(0, heartbeat:listener_count())
  end)

  it("指定第 145 至 146 项时只装配七阶十杀皮肤 01 和 02，仍加载全部 32 张图", function()
    local batch = dir .. "/batch"
    local code, output = verify("-Prepare", "-TestScope", scope, "-OutDir", batch, "-HullFrom", "145", "-HullTo", "146")
    assert.equal(0, code, output)
    local batchTicket = assert(loadfile(batch .. "/server.lua", "t", server()))()
    local env, lines, heartbeat, mock, main = client(batchTicket)
    assert(loadfile(batch .. "/client.lua", "t", env))()
    heartbeat:emit(3)
    heartbeat:emit(3)
    assert.equal("PASS", main.m3Verify.status)
    assert.equal(2, #mock.hulls)
    assert.matches("id=t7_skin_01_tenkill$", lines[#lines - 2])
    assert.matches("id=t7_skin_02_tenkill$", lines[#lines - 1])
    assert.equal(32, #mock.game:GetService("AssetService").requested)
  end)

  it("双船侧道保守球扫受阻时逐门记风险，保留中线和后续实船交会复核", function()
    local env, lines, casts, _, physics = server()
    physics.sideBlocked = true
    assert(loadfile(dir .. "/server.lua", "t", env))()
    assert.matches("id=harbor_north_gate_1 out=clear in=clear left=hit right=hit", lines[3])
    assert.matches("id=harbor_east_gate_4 out=clear in=clear left=hit right=hit", lines[18])
    assert.equal(128, #casts)
  end)

  it("客户端缺一张图时超时失败，迟到回执不再写入，监听和船体归零", function()
    local env, lines, heartbeat, mock, main = client(ticket)
    local assets = mock.game:GetService("AssetService")
    assets.missing = 1
    assert(loadfile(dir .. "/client.lua", "t", env))()
    heartbeat:emit(0.25)
    assert.equal(1, #mock.hulls)
    for _ = 2, 154 do heartbeat:emit(0.25) end
    assert.equal(154, #mock.hulls)
    assert.equal("RUNNING", main.m3Verify.status)
    assert.has_error(function() heartbeat:emit(121) end)
    assert.matches("RESULT .*status=FAIL", lines[#lines])
    local before = #lines
    assets.AssetLoaded:emit(assets.requested[1], {})
    assets.callback(assets.requested[1], "success")
    heartbeat:emit(0.25)
    assert.equal(before, #lines)
    assert.equal(0, heartbeat:listener_count())
    assert.equal(0, assets.AssetLoaded:listener_count())
    assert.equal(0, assets.AssetFetchFailed:listener_count())
    assert.equal(0, #mock.world:GetChildren())
  end)

  it("按本轮双端日志复核逐件清单，漏一例、串运行号或截断终态均拒绝", function()
    local env, serverLog = server()
    assert(loadfile(dir .. "/server.lua", "t", env))()
    local view, clientLog, heartbeat = client(ticket)
    assert(loadfile(dir .. "/client.lua", "t", view))()
    for _ = 1, 160 do heartbeat:emit(0.25) end
    -- 同 M2 实机 Studio.log，print 的字符串带双引号，截断的末行不能作为成功回执。
    local function studio(side, lines)
      local prefix = '[01:00:00.000] [info/' .. side .. '] "'
      return prefix .. table.concat(lines, '"\n' .. prefix) .. '"'
    end
    local sceneView = require("tests.support.combat_scene").start(1280, 720)
    local uiLog = {}
    sceneView.env.print = function(line) uiLog[#uiLog + 1] = line end
    local summary = assert(loadfile("client/test/ui/m3_ui_playtest.lua", "t", sceneView.env))()
    assert.matches("passed=16 failed=0$", summary)
    sceneView.runtime:stop()
    local probes = studio("server", serverLog) .. "\n" .. studio("client", clientLog)
    local log = probes .. "\n" .. studio("client", uiLog)
    local function review(content)
      fs.write_file(dir .. "/play.log", content)
      return verify("-VerifyOnly", "-OutDir", dir)
    end
    local code, output = review(log)
    assert.equal(0, code, output)
    local result = assert(json.decode(output))
    assert.is_true(result.preflight_passed)
    assert.is_false(result.all_passed)
    assert.not_equal(0, review(probes))
    assert.not_equal(0, review(log:gsub("passed=16 failed=0", "passed=15 failed=1")))
    assert.not_equal(0, review(log:gsub("七日签到", "五个入口")))
    assert.not_equal(0, review(log:gsub("七日签到", "六日签到")))
    assert.not_equal(0, review(log:gsub("m3_hud", "other")))
    assert.not_equal(0, review(log:gsub("floor_visible=false", "floor_visible=true")))
    assert.not_equal(0, review(log:gsub('[^\n]+id=t7_skin_10_tenkill"\n', "")))
    assert.not_equal(0, review(log:gsub("run=cli%-one", "run=cli-old", 1)))
    assert.not_equal(0, review(log:gsub('status=PASS"\n', 'status=PASS\n', 1)))
    assert.not_equal(0, review(log:match("^(.*)\n")))
  end)

  it("客户端中途换船即停止，即使单个监听断开异常也回收其余监听", function()
    local env, lines, heartbeat, mock, main = client(ticket)
    local assets = mock.game:GetService("AssetService")
    local connect = assets.AssetLoaded.Connect
    function assets.AssetLoaded:Connect(callback)
      local connection = connect(self, callback)
      local disconnect = connection.Disconnect
      connection.Disconnect = function()
        disconnect()
        error("disconnect_failed")
      end
      return connection
    end
    assert(loadfile(dir .. "/client.lua", "t", env))()
    heartbeat:emit(0.25)
    main.runtime.syncState.currentSnapshot = { entryId = "entry1", voyageId = "boat2" }
    assert.has_error(function() heartbeat:emit(0.25) end)
    assert.equal(0, heartbeat:listener_count())
    assert.equal(0, assets.AssetFetchFailed:listener_count())
    assert.matches("RESULT .*status=FAIL", lines[#lines])
  end)
end)
