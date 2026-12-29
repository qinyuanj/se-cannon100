-- 战斗 HUD 与客户端负载探针测试共用的客户端场景夹具。
local scene = require("tests.support.combat_scene")

local M = {}

function M.make_scene()
  local s = scene.create()
  local env, world, worldRoot, screen, state = s.env, s.world, s.world, s.screen, s.state
  local input, hull, island, sceneGui = s.input, s.hull, s.island, s.sceneGui
  local presentation = env.require("client.host.ship_presentation")
  local shipPresentation = presentation.create({ appearanceAdapter = presentation.create_simplified_hull_adapter() })
  local shop_panel = env.require("client.host.shop_panel")
  local combat_hud = env.require("client.host.combat_hud")
  local shopPanel = shop_panel.create()
  local combatHud = combat_hud.new({
    world = world, sceneGui = sceneGui, shipPresentation = shipPresentation,
  })

  local snapshot = {
    entryId = "entry", voyageId = "v1", connectionEpoch = 1, controllable = true,
    shipPosition = { x = 50, y = 0, z = 50 }, shipHeadingDeg = 0,
    combat = { hp = 500, maxHp = 500, ammoId = 1, ownedAmmo = { 1 }, cooldowns = {}, sprintUntil = 0 },
  }
  local runtime = {
    banner = { runId = "test-run" }, elapsedSeconds = 0,
    syncState = { currentSnapshot = snapshot, characterId = "char-1" },
    send_weapon_intent = function(_, intent)
      state.shots[#state.shots + 1] = intent
      return { operationId = "op:" .. tostring(#state.shots) }
    end,
    send_control_input = function(_, message) state.controls[#state.controls + 1] = message end,
    send_ship_action = function(_, action)
      state.shipActions[#state.shipActions + 1] = action
      return { operationId = "ship-op:" .. tostring(#state.shipActions) }
    end,
  }
  local hooks = shop_panel.compose_runtime_hooks(
    shopPanel, combat_hud.compose_runtime_hooks(combatHud, shipPresentation.hooks)
  )
  runtime.hooks = hooks

  local character = {}
  local function tick(seconds)
    state.serverNow = state.serverNow + (seconds or 0)
    runtime.elapsedSeconds = runtime.elapsedSeconds + (seconds or 0)
    hooks.onHeartbeat(runtime, seconds or 0, runtime.elapsedSeconds)
  end
  local function apply_combat(patch, topPatch)
    local combat = {}
    for key, value in pairs(snapshot.combat) do combat[key] = value end
    for key, value in pairs(patch or {}) do combat[key] = value end
    snapshot.combat = combat
    for key, value in pairs(topPatch or {}) do snapshot[key] = value end
    runtime.syncState.currentSnapshot = snapshot
    hooks.onSnapshotApplied(runtime, snapshot)
  end
  local function bind()
    runtime.syncState.currentSnapshot = snapshot
    hooks.onSnapshotApplied(runtime, snapshot)
    hooks.onBindPresentation(runtime, snapshot, character)
    tick(0.05)
  end
  bind()

  return {
    env = env, world = world, worldRoot = worldRoot, screen = screen, state = state, input = input,
    hull = hull, island = island, shipPresentation = shipPresentation, shopPanel = shopPanel,
    combatHud = combatHud, hooks = hooks, runtime = runtime, snapshot = snapshot,
    tick = tick, apply_combat = apply_combat, character = character,
  }
end

function M.damage_labels(state)
  local labels = {}
  for _, node in ipairs(state.sceneNodes) do
    if not node._destroyed and node.Name:match("^float_damage") then
      labels[#labels + 1] = node:FindFirstChild("label_伤害飘字")
    end
  end
  return labels
end

function M.make_area_salvo(id, firedAt, inFlight)
  return {
    kind = "salvo", id = id, voyageId = "v1", firedAt = firedAt, duration = 1.25,
    weapon = "cannon", ammo = "grape", side = "right", hullTier = 1, scale = 1, shipHeadingDeg = 0,
    origin = { x = 51.1, y = 0.4, z = 50.547 }, target = { x = 51.1, y = 0, z = 75.547 },
    inFlight = inFlight or { 1, 2, 3 }, radius = 3,
  }
end

function M.hit_ship(s, ship, salvoId, hp)
  ship.hp = hp
  s.hooks.onAreaChanged(s.runtime, { [ship.id] = ship }, {
    salvoId = salvoId, shotIndex = 1, targetVoyageId = ship.id, position = ship.position, hp = hp,
  }, true, true)
  s.tick(0)
end

return M
