local sea_map = require("common.domain.sea_map")
local route_config = require("common.domain.route_config")
local verify = {}
local GATE_HALF_SWEEP_METERS = 12
local GODLIKE_STREAK = require("common.domain.bounty_rules").GODLIKE_STREAK
local CLIENT_IDLE_TIMEOUT_SECONDS = 120
local HULL_INTERVAL_SECONDS = 0.2

local function offset(origin, toward, meters)
  local dx, dz = toward.x - origin.x, toward.z - origin.z
  local scale = meters / math.sqrt(dx * dx + dz * dz)
  return { x = origin.x + dx * scale, z = origin.z + dz * scale }
end

-- #75 的直线航时以港心、岛心估算，实船必须先穿门心并离开礁石再转向。
local function approach(route, harbor)
  local nearest, middle, best = nil, nil, math.huge
  for _, gate in ipairs(harbor.gates) do
    local x, z = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    local distance = (x - route.to.x) ^ 2 + (z - route.to.z) ^ 2
    if distance < best then
      nearest, middle, best = gate.name, { x = x, z = z }, distance
    end
  end
  local outside = offset(middle, route.from, -GATE_HALF_SWEEP_METERS)
  return {
    id = route.id, gate = nearest,
    points = {
      { x = route.from.x, z = route.from.z }, middle, outside,
      offset(route.to, outside, route_config.ORBIT_OFFSET_METERS),
    },
  }
end

local function hull_cases()
  local states = {}
  for _, scaled in ipairs({ false, true }) do
    for tier = 1, 7 do
      for index = 0, 10 do
        local skin = index == 0 and "" or ("skin_%02d"):format(index)
        local id = ("t%d_%s_%s"):format(tier, skin == "" and "base" or skin, scaled and "tenkill" or "normal")
        states[#states + 1] = { id = id, tier = tier, skin = skin, scaled = scaled }
      end
    end
  end
  return states
end

local function image_keys()
  local names = {}
  for key in pairs(require("common.assets.custom_image_manifest")) do names[#names + 1] = key end
  table.sort(names)
  assert(#names == 32, "image_count")
  return names
end

local function routes_for(scene)
  local routes = {}
  for index, route in ipairs(scene.routes) do
    routes[index] = approach(route, scene.harborByDir[route.harborDir])
  end
  assert(#routes == 20 and #scene.gates == 16, "五岛四港航线或门缺失")
  return routes
end

function verify.plan()
  local scene = sea_map.get_scene()
  local gates = {}
  for index, gate in ipairs(scene.gates) do gates[index] = gate.name end
  return {
    phase = "plan", all_passed = false, routes = routes_for(scene), gates = gates,
    hulls = hull_cases(), images = image_keys(),
  }
end

local function sweep(registry, emit)
  -- 使用 #77 实际启动的对局。独立加载海图会把仍用旧单港的入口误判为成功。
  local scene = registry.scene
  assert(scene and #scene.islands == 5 and #scene.harbors == 4
    and registry.router and #registry.router.harbors == 4, "runtime_sea")
  local routes = routes_for(scene)
  local physics = game:GetService("PhysicsService")
  local world = game:GetService("World")
  local radius = require("common.domain.ship_stats").hull(7, GODLIKE_STREAK).radius
  local params = RaycastParams.New()
  params.FilterType = Enums.RaycastFilterType.Include
  local terrain = {}
  local function point(p) return Vector3.New(p.x, scene.sea.y, p.z) end
  for _, island in ipairs(scene.islands) do
    terrain[#terrain + 1] = assert(world:FindFirstChild(island.name), island.name)
  end
  for _, harbor in ipairs(scene.harbors) do
    local root = assert(world:FindFirstChild(harbor.id), harbor.id)
    terrain[#terrain + 1] = root
    params.FilterDescendantsInstances = { root }
    local center = point(harbor.center)
    local reef = Vector3.New(0, 0, sea_map.HARBOR_HALF_EXTENT)
    assert(physics:Spherecast(center, radius, reef, params), "reef_" .. harbor.id)
    for _, gate in ipairs(harbor.gates) do
      assert(root:FindFirstChild(gate.name), gate.name)
      local a, b = point(gate.a), point(gate.b)
      local middle, edge = (a + b) * 0.5, b - a
      local normal = middle - center
      local half = normal * (GATE_HALF_SWEEP_METERS / normal.Magnitude)
      local function lane(direction, distance)
        local start = middle - half * direction + edge * (distance / edge.Magnitude)
        return physics:Spherecast(start, radius, half * (2 * direction), params) and "hit" or "clear"
      end
      assert(lane(1, 0) == "clear", gate.name .. "_out")
      assert(lane(-1, 0) == "clear", gate.name .. "_in")
      -- #75 门洞的投影介于双受击盒和双扫球宽度之间，偏移道留给双船实过裁定。
      emit(gate.name .. " out=clear in=clear left=" .. lane(1, -radius) .. " right=" .. lane(-1, radius))
    end
  end
  params.FilterDescendantsInstances = terrain
  for _, route in ipairs(routes) do
    for index = 2, #route.points do
      local start = point(route.points[index - 1])
      local delta = point(route.points[index]) - start
      assert(not physics:Spherecast(start, radius, delta, params), route.id .. "_" .. index)
    end
    emit(route.id)
  end
end

local function player_session(main, scope)
  local isolation = main.profileBridge.isolation
  assert(scope:match("^m1_contest_m3[a-z0-9]+$") and isolation.testScope == scope
    and isolation.environment == "studio_test" and main.profileStore.persistent == true, "scope")
  local player
  for _, actor in pairs(main.runtime.registry.sessionsByAccount) do
    if actor.actorKind == "player" then
      assert(not player, "multiple_players")
      player = actor
    end
  end
  assert(player and player.state == "active" and player.recoveryStatus == "ready", "player_not_ready")
  return player
end

local function check_hull(hull, spec)
  local manifest = require("common.assets.migrated_manifest")
  local stats = require("common.domain.ship_stats")
  local base = "ship_lv" .. spec.tier
  local key = spec.skin == "" and base or spec.skin
  local from = key == base and "skin_01" or base
  local receipt = hull(spec.tier, spec.skin, spec.scaled, spec.scaled and "down" or "up",
    from, manifest.get_entry(key).prefabUri, stats.cannon_count(spec.tier), stats.torpedo_count(spec.tier), spec.id)
  assert(receipt:match("^M2_HULL ok=true case=(%S+)") == spec.id and receipt:match(" residual=0 cleanup=ok$"), receipt)
end

local function load_images(listen, log, state)
  local catalog = require("common.assets.official_catalog")
  local images = require("common.assets.custom_image_manifest")
  local assets = game:GetService("AssetService")
  local pending, uris = {}, {}
  for _, key in ipairs(image_keys()) do
    -- Studio 客户端禁止导入 data.CustomAsset，沿用主屏在该环境下的目录映射。
    local uri = catalog.icon_uri(key)
    assert(uri == images[key] and uri:match("^custom://.+") and not pending[uri], key)
    pending[uri] = key
    uris[#uris + 1] = uri
  end
  local function loaded(uri)
    if state.status == "RUNNING" and pending[uri] then
      log("CASE", "id=" .. pending[uri])
      pending[uri] = nil
    end
  end
  listen(assets.AssetLoaded, loaded)
  listen(assets.AssetFetchFailed, function(uri)
    assert(not pending[uri], pending[uri])
  end)
  -- 实机已缓存的皮肤图只回调 success。与加载信号共用同一份待验清单。
  assets:PreloadAsync(uris, function(uri, status)
    if status == "success" then loaded(uri) end
  end)
  return pending
end

local function ready_ticket(parent, current)
  return "M3_READY parent=" .. parent .. " entry=" .. current.entryId .. " voyage=" .. current.voyageId
end

local function check_client(main, run, hull, states, log, listen, finish)
  local sync = main.runtime.syncState
  local snapshot = sync.currentSnapshot
  assert(sync.recoveryStatus == "ready" and snapshot and snapshot.controllable
    and main.shipPresentation.state.boundVoyageId == snapshot.voyageId, "sync_not_ready")
  log("CASE", "id=ready entry=" .. snapshot.entryId .. " voyage=" .. snapshot.voyageId)
  -- #78 默认收起旧商店。先取真实主屏和原物属性，中央浅滩的最终显示另核游戏镜头。
  local hud = main.combatHud.rootNode
  assert(main.combatHud.uiBuilt and hud and hud.Name == "panel_m3HudRoot" and hud.Visible, "hud_not_ready")
  local floor = assert(game:GetService("World"):FindFirstChild("大地板"), "floor_missing")
  log("CASE", "id=first_screen hud=" .. hud.Name .. " floor_visible=" .. tostring(floor.ModelVisible))
  assert(floor.ModelVisible == false, "floor_visible")
  local pending = load_images(listen, log, main.m3Verify)
  local index, idleSeconds = 1, 0
  listen(run.Heartbeat, function(dt)
    idleSeconds = idleSeconds + dt
    assert(idleSeconds <= CLIENT_IDLE_TIMEOUT_SECONDS, "client_timeout")
    local current = sync.currentSnapshot
    assert(sync.recoveryStatus == "ready" and current
      and current.entryId == snapshot.entryId and current.voyageId == snapshot.voyageId, "voyage_changed")
    local spec = states[index]
    if spec and idleSeconds >= HULL_INTERVAL_SECONDS then
      check_hull(hull, spec)
      log("CASE", "id=" .. spec.id)
      index = index + 1
      idleSeconds = 0
    end
    if index > #states and not next(pending) then finish(true) end
  end)
end

function verify.start(side, scope, parent, hull, hullFrom, hullTo)
  local run = game:GetService("RunService")
  assert(run:IsStudio() and ((side == "server" and run:IsServer()) or (side == "client" and run:IsClient())), "仅限 Studio 对应端")
  local main = require(side == "server" and "server.main" or "client.main")
  local banner = main.runtime.banner
  assert(banner.side == side and type(banner.runId) == "string" and banner.runId:match("^%S+$"), "runtime_banner")
  local function log(event, detail)
    print(("[TEST][E2E] %s suite=m3_preflight parent=%s realm=%s run=%s %s"):format(
      event, parent, side, banner.runId, detail))
  end
  -- 只有服务端能读到隔离域。外层核过同局后才把服务端回执交给客户端，限本次航行消费一次。
  local state = {}
  if side == "client" then
    local snapshot = main.runtime.syncState.currentSnapshot
    state = main.m3Verify
    assert(state and not state.status and snapshot and state.ticket == ready_ticket(parent, snapshot), "client_ticket")
    state.ticket, state.parent, state.status = nil, parent, "RUNNING"
  end
  local connections, done = {}, false
  local function finish(ok)
    if done then return end
    done = true
    for _, connection in ipairs(connections) do
      if not pcall(connection.Disconnect, connection) then ok = false end
    end
    state.stop = nil
    state.status = ok and "PASS" or "FAIL"
    log("RESULT", "status=" .. state.status)
  end
  local function listen(signal, callback)
    if done then return end
    connections[#connections + 1] = signal:Connect(function(...)
      if done then return end
      local ok, reason = pcall(callback, ...)
      if not ok then
        finish(false)
        error(reason)
      end
    end)
  end
  log("BEGIN", "build=" .. banner.buildTag .. " protocol=" .. banner.protocolVersion)
  local ok, result = pcall(function()
    if side == "client" then
      state.stop = function() finish(false) end
      local states = { table.unpack(hull_cases(), hullFrom, hullTo) }
      check_client(main, run, hull, states, log, listen, finish)
      return state.status
    end
    local player = player_session(main, scope)
    log("CASE", "id=ready entry=" .. player.entryId .. " voyage=" .. player.voyageId)
    sweep(main.runtime.registry, function(id) log("CASE", "id=" .. id) end)
    finish(true)
    return ready_ticket(parent, player)
  end)
  if not ok then
    finish(false)
    error(result)
  end
  return result
end

return verify
