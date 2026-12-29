local local_bot = require("server.rules.local_bot")
local session_registry = require("server.rules.session_registry")
local fixture = require("tests.support.bot_runner_fixture")
local start_bus = fixture.start_bus
local PLAYER_KEY = fixture.playerKey

local function parse_status(line)
  assert.are.equal("string", type(line))
  assert.is_nil(line:find("\n", 1, true))
  local fields = {}
  for key, value in line:gmatch("([%w_]+)=([^%s]+)") do
    fields[key] = value
  end
  return fields
end

describe("tools/e2e/m1_duel_probe", function()
  it("Studio 服务端注入后自动注册第二角色，可读、航行、还击、重放、清理并重跑", function()
    local bus = start_bus()
    bus:register_player()
    local main = {
      runtime = bus.runtime,
      shipBody = bus.shipBody,
      profileBridge = bus.profileBridge,
      routeTracker = bus.routeTracker,
    }
    local sentinel = function()
      return { ok = true, isSimulated = true }
    end
    main.commodityBridge = {
      botPlatformProvider = sentinel,
    }
    function main.commodityBridge:set_bot_platform_provider(provider)
      self.botPlatformProvider = provider
    end
    local env = setmetatable({
      game = bus.gameObject,
      print = function() end,
      require = function(name)
        if name == "server.main" then
          return main
        end
        if name == "server.host.bot_runner" then
          return bus.modules.bot_runner
        end
        return require(name)
      end,
    }, { __index = _G })
    local chunk = assert(loadfile("tools/e2e/m1_duel_probe.lua", "t", env))
    local originalStep = bus.runtime.hooks.onSimulationStep
    local originalFinishShot = bus.runtime.finish_shot

    local injected = parse_status(chunk())
    assert.are.equal("server", injected.side)
    assert.are.equal("active", injected.probe)
    assert.are.equal("entering", injected.botPhase)
    assert.are.equal("bot_duel_1", injected.bot)
    assert.are.equal("false", injected.duelReady)
    assert.are.equal("none", injected.lastOp)
    assert.are.equal("none", injected.lastAccepted)
    assert.are.equal("none", injected.lastSalvo)
    assert.are.equal("false", injected.cleaned)
    assert.is_not_nil(main.duelProbe)
    assert.are_not.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    assert.are.equal(originalFinishShot, bus.runtime.finish_shot)
    assert.are.equal(sentinel, main.commodityBridge.botPlatformProvider)

    bus:flush_tasks()
    local sailing = parse_status(main.duelProbe.read())
    assert.are.equal("sailing", sailing.botPhase)
    assert.are.equal("false", sailing.duelReady)
    assert.are.equal("500", sailing.botHp)
    assert.are.equal("500", sailing.playerHp)

    local requested = parse_status(main.duelProbe.sail())
    assert.are.equal("sailing", requested.script)
    assert.are.equal("running", requested.sailing)
    assert.are.equal("none", requested.error)

    local ready
    for _ = 1, 2000 do
      bus:frame(1 / 30)
      ready = parse_status(main.duelProbe.read())
      if ready.duelReady == "true" then
        break
      end
    end
    assert.are.equal("true", ready.duelReady)
    assert.are.equal("arrived", ready.script)
    assert.are.equal("arrived", ready.phase)
    assert.is_true(math.abs(tonumber(ready.gap) - 30.65) <= 0.05)
    assert.is_true(math.abs(tonumber(ready.lateral)) <= 0.05)
    assert.is_true(math.abs(tonumber(ready.headingErr)) <= 0.05)
    assert.are.equal("false", ready.moving)
    assert.are.equal("false", ready.cleaned)

    local fired = parse_status(main.duelProbe.fire("cannon"))
    assert.are.equal("receipt", fired.lastAction)
    assert.are.equal("true", fired.lastAccepted)
    assert.are.equal("cannon", fired.lastWeapon)
    assert.are_not.equal("none", fired.lastOp)
    assert.are_not.equal("none", fired.lastSalvo)
    assert.are.equal("3", fired.lastShots)
    assert.are.equal("1", fired.fires)
    local opId, salvoId = fired.lastOp, fired.lastSalvo

    local replayed = parse_status(main.duelProbe.replay())
    assert.are.equal("replay", replayed.lastAction)
    assert.are.equal("true", replayed.lastAccepted)
    assert.are.equal(opId, replayed.lastOp)
    assert.are.equal(salvoId, replayed.lastSalvo)
    assert.are.equal("1", replayed.replays)
    assert.are.equal("3", replayed.lastShots)

    local afterHit
    for _ = 1, 40 do
      bus:frame(1 / 30)
      afterHit = parse_status(main.duelProbe.read())
    end
    assert.are.equal("420", afterHit.playerHp)
    assert.are.equal("500", afterHit.botHp)

    local stopping = parse_status(main.duelProbe.stop())
    assert.are.equal("true", stopping.stopped)
    assert.are.equal("false", stopping.cleaned)
    assert.are.equal("true", stopping.pending)
    assert.are.equal("stopping", stopping.phase)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)

    bus:flush_tasks()
    local cleaned = parse_status(main.duelProbe.read())
    assert.are.equal("stopped", cleaned.phase)
    assert.are.equal("true", cleaned.cleaned)
    assert.are.equal("false", cleaned.pending)
    assert.are.equal("true", cleaned.ok)
    assert.are.equal("false", cleaned.duelReady)
    assert.are.equal("none", cleaned.error)
    assert.are.equal(sentinel, main.commodityBridge.botPlatformProvider)
    assert.are.equal(originalFinishShot, bus.runtime.finish_shot)
    assert.is_not_nil(session_registry.get_session(bus.runtime.registry, PLAYER_KEY))

    local rerun = parse_status(chunk())
    assert.are_not.equal("stopped", rerun.phase)
    assert.are.equal("entering", rerun.botPhase)
    bus:flush_tasks()
    local rerunSailing = parse_status(main.duelProbe.read())
    assert.are.equal("sailing", rerunSailing.botPhase)
    assert.are.equal("false", rerunSailing.cleaned)
    local rerunStopped = parse_status(main.duelProbe.stop())
    assert.are.equal("true", rerunStopped.stopped)
    bus:flush_tasks()
    local rerunCleaned = parse_status(main.duelProbe.read())
    assert.are.equal("true", rerunCleaned.cleaned)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
  end)
end)

describe("tools/e2e/m1_autonomous_probe", function()
  it("Studio 服务端注入后沿主线之后推进、可读自主状态、停战恢复交战、清理并重跑", function()
    local bus = start_bus()
    bus:register_player()
    local sentinel = function()
      return { ok = true, isSimulated = true }
    end
    local providerCalls = 0
    local main = {
      runtime = bus.runtime,
      shipBody = bus.shipBody,
      profileBridge = bus.profileBridge,
      routeTracker = bus.routeTracker,
      commodityBridge = {
        botPlatformProvider = sentinel,
      },
    }
    function main.commodityBridge:set_bot_platform_provider(provider)
      providerCalls = providerCalls + 1
      self.botPlatformProvider = provider
    end
    local env = setmetatable({
      game = bus.gameObject,
      print = function() end,
      require = function(name)
        if name == "server.main" then
          return main
        end
        if name == "server.host.bot_runner" then
          return bus.modules.bot_runner
        end
        return require(name)
      end,
    }, { __index = _G })
    local chunk = assert(loadfile("tools/e2e/m1_autonomous_probe.lua", "t", env))
    local originalStep = bus.runtime.hooks.onSimulationStep

    local injectedLine = chunk()
    assert.is_not_nil(injectedLine:match("^M1_AUTO "))
    local injected = parse_status(injectedLine)
    assert.are.equal("server", injected.side)
    assert.are.equal("active", injected.probe)
    assert.are.equal("entering", injected.botPhase)
    assert.are.equal("bot_auto_1", injected.bot)
    assert.are.equal("false", injected.cleaned)
    assert.are.equal("true", injected.ok)
    assert.is_not_nil(main.autonomousProbe)
    assert.are_not.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    assert.are.equal(sentinel, main.commodityBridge.botPlatformProvider)
    assert.are.equal(0, providerCalls)

    bus:flush_tasks()
    bus:frame(1 / 30)
    local running = parse_status(main.autonomousProbe.read())
    assert.are.equal("sailing", running.botPhase)
    assert.are.equal("active", running.probe)
    assert.are.equal("10", running.firstSkill)
    assert.are.equal("chosen", running.firstChoice)
    assert.are.equal("departing", running.decision)
    assert.are.equal("turn", running.action)
    assert.is_true(tonumber(running.decisions) >= 1)
    assert.is_true(tonumber(running.turns) >= 1)
    assert.are.equal("true", running.ok)
    local berthX = tonumber(running.x)
    local berthZ = tonumber(running.z)

    for _ = 1, 30 do
      bus:frame(1 / 30)
    end
    running = parse_status(main.autonomousProbe.read())
    local dx = tonumber(running.x) - berthX
    local dz = tonumber(running.z) - berthZ
    assert.is_true(math.sqrt(dx * dx + dz * dz) > 0.5)
    assert.is_true(tonumber(running.turns) > 1)
    assert.are.equal("departing", running.decision)

    local passive = parse_status(main.autonomousProbe.passive())
    assert.are.equal("true", passive.ok)
    bus:frame(1 / 30)
    passive = parse_status(main.autonomousProbe.read())
    assert.are.equal("true", passive.ok)
    assert.are.equal("none", passive.target)
    local engaged = parse_status(main.autonomousProbe.engage(45))
    assert.are.equal("true", engaged.ok)

    local stopping = parse_status(main.autonomousProbe.stop())
    assert.are.equal("true", stopping.stopped)
    assert.are.equal("true", stopping.pending)
    assert.are.equal("false", stopping.cleaned)
    assert.are.equal("stopping", stopping.phase)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    bus:flush_tasks()
    local cleaned = parse_status(main.autonomousProbe.read())
    assert.are.equal("stopped", cleaned.phase)
    assert.are.equal("true", cleaned.cleaned)
    assert.are.equal("true", cleaned.ok)
    assert.are.equal("false", cleaned.pending)
    assert.are.equal("true", cleaned.residualClean)
    assert.are.equal("false", cleaned.residualSession)
    assert.are.equal("false", cleaned.residualShip)
    assert.are.equal("false", cleaned.residualLease)
    assert.are.equal("false", cleaned.residualRoute)
    assert.are.equal("0", cleaned.residualMessages)
    assert.are.equal("false", cleaned.residualBerth)
    assert.is_not_nil(session_registry.get_session(bus.runtime.registry, PLAYER_KEY))
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    assert.are.equal(sentinel, main.commodityBridge.botPlatformProvider)
    assert.are.equal(0, providerCalls)

    local rerun = parse_status(chunk())
    assert.are_not.equal("stopped", rerun.phase)
    assert.are.equal("entering", rerun.botPhase)
    assert.are.equal("false", rerun.cleaned)
    bus:flush_tasks()
    bus:frame(1 / 30)
    local rerunRunning = parse_status(main.autonomousProbe.read())
    assert.are.equal("sailing", rerunRunning.botPhase)
    assert.are.equal("10", rerunRunning.firstSkill)
    assert.are.equal("departing", rerunRunning.decision)
    local rerunStopped = parse_status(main.autonomousProbe.stop())
    assert.are.equal("true", rerunStopped.stopped)
    bus:flush_tasks()
    local rerunCleaned = parse_status(main.autonomousProbe.read())
    assert.are.equal("true", rerunCleaned.cleaned)
    assert.are.equal("true", rerunCleaned.ok)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
  end)

  it("隔离档主入口自动模式已拉起 auto_1 时探针直接接管，停用后不被自动拉起且可独立重跑", function()
    local bus = start_bus()
    bus:register_player()
    local mainRunner = bus:new_runner(nil, { autoAutonomous = true })
    local unhook = bus:hook_runner_after(mainRunner)
    bus:frame(1 / 30)
    bus:flush_tasks()
    bus:frame(1 / 30)
    assert.is_true(mainRunner.autoAutonomous)
    local running = mainRunner:get_autonomous_status("auto_1")
    assert.is_true(running.ok)
    assert.are.equal(10, running.firstSkill)
    assert.are.equal("departing", running.phase)

    local main = {
      runtime = bus.runtime,
      shipBody = bus.shipBody,
      profileBridge = bus.profileBridge,
      routeTracker = bus.routeTracker,
      botRunner = mainRunner,
    }
    local env = setmetatable({
      game = bus.gameObject,
      print = function() end,
      require = function(name)
        if name == "server.main" then
          return main
        end
        if name == "server.host.bot_runner" then
          return bus.modules.bot_runner
        end
        return require(name)
      end,
    }, { __index = _G })
    local chunk = assert(loadfile("tools/e2e/m1_autonomous_probe.lua", "t", env))
    local originalStep = bus.runtime.hooks.onSimulationStep

    local injected = parse_status(chunk())
    assert.are.equal("active", injected.probe)
    assert.are.equal("sailing", injected.botPhase)
    assert.are.equal("10", injected.firstSkill)
    assert.are.equal("departing", injected.decision)
    assert.is_nil(mainRunner.error)
    assert.are.equal(mainRunner, main.botRunner)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)

    for _ = 1, 30 do
      bus:frame(1 / 30)
    end
    local advanced = parse_status(main.autonomousProbe.read())
    assert.are.equal("departing", advanced.decision)
    assert.is_true(tonumber(advanced.turns) > tonumber(injected.turns))
    local passive = parse_status(main.autonomousProbe.passive())
    assert.are.equal("true", passive.ok)
    local engaged = parse_status(main.autonomousProbe.engage(60))
    assert.are.equal("true", engaged.ok)

    local stopping = parse_status(main.autonomousProbe.stop())
    assert.are.equal("true", stopping.stopped)
    assert.is_false(mainRunner.autoAutonomous)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    bus:flush_tasks()
    local cleaned = parse_status(main.autonomousProbe.read())
    assert.are.equal("stopped", cleaned.phase)
    assert.are.equal("true", cleaned.cleaned)
    assert.are.equal("true", cleaned.residualClean)
    for _ = 1, 10 do
      bus:frame(1 / 30)
    end
    local held = mainRunner:get_bot_status("auto_1")
    assert.are.equal(local_bot.PHASES.DESTROYED, held.bot.phase)
    assert.is_true(held.residual.isClean)
    assert.is_nil(session_registry.get_session(bus.runtime.registry, "bot_auto_1"))

    local rerun = parse_status(chunk())
    assert.are_not.equal("stopped", rerun.phase)
    assert.are.equal("entering", rerun.botPhase)
    bus:flush_tasks()
    bus:frame(1 / 30)
    local rerunRunning = parse_status(main.autonomousProbe.read())
    assert.are.equal("sailing", rerunRunning.botPhase)
    assert.are.equal("10", rerunRunning.firstSkill)
    assert.are.equal("departing", rerunRunning.decision)
    local rerunStopped = parse_status(main.autonomousProbe.stop())
    assert.are.equal("true", rerunStopped.stopped)
    bus:flush_tasks()
    local rerunCleaned = parse_status(main.autonomousProbe.read())
    assert.are.equal("true", rerunCleaned.cleaned)
    assert.are.equal("true", rerunCleaned.ok)
    assert.are.equal(originalStep, bus.runtime.hooks.onSimulationStep)
    unhook()
  end)
end)
