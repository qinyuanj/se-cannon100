-- 原型 #117 试玩态服务端受控驱动探针（走正式 pickups / area_sync 零协议改动链路，绝不改源码）
local run = game:GetService("RunService")
assert(run:IsStudio() and run:IsServer(), "仅限 SE Studio 试玩服务端")
local main = require("server.main")
if main.proto117Server then
  return main.proto117Server.status()
end

local world = game:GetService("World")
local runtime = main.runtime
local pickups = require("server.rules.pickups")

local state = {
  testBottleIds = {},
  seq = 0,
}

local function now()
  return world:GetServerTime()
end

local function find_player_session()
  for _, actor in pairs(runtime.registry.sessionsByAccount) do
    if actor.actorKind == "player" then
      return actor
    end
  end
  return nil
end

local function find_ne_chest_site()
  assert(runtime.pickups and runtime.pickups.sites, "missing runtime.pickups.sites")
  for _, site in ipairs(runtime.pickups.sites) do
    if math.abs(site.position.x - 150) < 1.5 and math.abs(site.position.z - 150) < 1.5 then
      return site
    end
  end
  error("northeast island chest site (150, 150) not found")
end

local probe = {}

function probe.status()
  local player = find_player_session()
  local site = find_ne_chest_site()
  local areaBottles, areaChests = 0, 0
  for _, obj in pairs(runtime.areaState.objects) do
    if obj.kind == "pickup" and obj.item == "bottle" then areaBottles = areaBottles + 1 end
    if obj.kind == "pickup" and obj.item == "chest" then areaChests = areaChests + 1 end
  end
  local line = string.format(
    "P117_SERVER|player=%s|neChest=%s|neActive=%s|neBatch=%d|areaChests=%d|areaBottles=%d|testBottles=%d",
    player and tostring(player.voyageId) or "none",
    site.object.id, tostring(site.active), site.batch, areaChests, areaBottles, #state.testBottleIds
  )
  print(line)
  return line
end

function probe.move_player(x, z, headingDeg)
  local player = assert(find_player_session(), "player session not ready")
  headingDeg = headingDeg or 0
  local targetPos = { x = x, y = 0, z = z }
  -- 先更新 shipBody 内部控制器状态，防止下一物理步拉回旧坐标
  if main.shipBody and main.shipBody.controller and main.shipBody.controller.shipsByAccount then
    local ship = main.shipBody.controller.shipsByAccount[player.accountKey]
    if ship then
      ship.headingDeg = headingDeg
      ship.isMoving = false
    end
  end
  if main.shipBody and main.shipBody.hooks and main.shipBody.hooks.onShipRelocated then
    main.shipBody.hooks.onShipRelocated(runtime, player, targetPos)
  end
  if runtime.update_ship_pose then
    runtime:update_ship_pose(player.accountKey, targetPos, headingDeg)
  else
    player.shipPosition = targetPos
    player.shipHeadingDeg = headingDeg
  end
  local line = string.format("P117_MOVE|x=%.2f|z=%.2f|heading=%.1f", x, z, headingDeg)
  print(line)
  return line
end

function probe.break_ne_chest()
  local site = find_ne_chest_site()
  if not site.active then
    local line = "P117_CHEST_BREAK|already_inactive|id=" .. site.object.id
    print(line)
    return line
  end
  local oldId = site.object.id
  local oldBatch = site.batch
  local t = now()
  assert(pickups.claim_chest(runtime.pickups, site.object, t), "claim_chest failed")
  runtime:remove_area_object(oldId)
  local line = string.format("P117_CHEST_BREAK|oldId=%s|oldBatch=%d|active=%s|respawnAt=%.2f",
    oldId, oldBatch, tostring(site.active), site.respawnAt or 0)
  print(line)
  return line
end

function probe.respawn_ne_chest()
  local site = find_ne_chest_site()
  local t = now()
  pickups.respawn_chest(runtime.pickups, site, t)
  runtime:publish_area_object(site.object)
  local line = string.format("P117_CHEST_RESPAWN|newId=%s|newBatch=%d|active=%s",
    site.object.id, site.batch, tostring(site.active))
  print(line)
  return line
end

function probe.clear_all_bottles()
  -- 清除自然刷新的瓶子与全部测试瓶，建立 0 瓶纯净基线
  local removed = 0
  local ids = {}
  for id, obj in pairs(runtime.areaState.objects) do
    if obj.kind == "pickup" and obj.item == "bottle" then
      ids[#ids + 1] = id
    end
  end
  for _, id in ipairs(ids) do
    runtime:remove_area_object(id)
    if runtime.pickups and runtime.pickups.bottles[id] then
      pickups.claim_bottle(runtime.pickups, runtime.pickups.bottles[id].object, now())
    end
    removed = removed + 1
  end
  state.testBottleIds = {}
  -- 推迟自然刷瓶计时器避免干扰基线窗
  if runtime.pickups then
    runtime.pickups.nextBottleAt = now() + 3600
  end
  local line = string.format("P117_BOTTLES_CLEARED|removed=%d", removed)
  print(line)
  return line
end

function probe.spawn_single_bottle(x, z)
  state.seq = state.seq + 1
  local id = string.format("p117:bottle:%d", state.seq)
  local obj = {
    kind = "pickup",
    id = id,
    item = "bottle",
    batch = state.seq,
    position = { x = x, y = 0, z = z },
  }
  runtime:publish_area_object(obj)
  state.testBottleIds[#state.testBottleIds + 1] = id
  local line = string.format("P117_BOTTLE_ONE|id=%s|x=%.2f|z=%.2f", id, x, z)
  print(line)
  return line
end

function probe.remove_bottle(id)
  runtime:remove_area_object(id)
  for i = #state.testBottleIds, 1, -1 do
    if state.testBottleIds[i] == id then
      table.remove(state.testBottleIds, i)
    end
  end
  local line = string.format("P117_BOTTLE_REMOVED|id=%s|remaining=%d", id, #state.testBottleIds)
  print(line)
  return line
end

-- 在玩家船 (cx, cz) 正北前方 16~86 m 扇区（全部 < 100 m AOI）投放 count 只漂流瓶
function probe.spawn_stress_bottles(cx, cz, count)
  count = count or 50
  probe.clear_all_bottles()
  local placed = 0
  -- 5 排 × 10 列弧形扇区：半径 18..82 m，角度 -42°..+42°（全部落在玩家正前方视锥且 < 100m AOI）
  local rows = 5
  local cols = math.ceil(count / rows)
  for r = 1, rows do
    local dist = 18 + (r - 1) * 16 -- 18, 34, 50, 66, 82 m
    for c = 1, cols do
      if placed >= count then break end
      local frac = (cols > 1) and ((c - 1) / (cols - 1) - 0.5) or 0
      local angleRad = math.rad(frac * 84) -- -42° .. +42°
      local x = cx + math.sin(angleRad) * dist
      local z = cz + math.cos(angleRad) * dist
      state.seq = state.seq + 1
      local id = string.format("p117:stress:%d", state.seq)
      runtime:publish_area_object({
        kind = "pickup",
        id = id,
        item = "bottle",
        batch = state.seq,
        position = { x = x, y = 0, z = z },
      })
      state.testBottleIds[#state.testBottleIds + 1] = id
      placed = placed + 1
    end
  end
  local line = string.format("P117_STRESS_SPAWNED|count=%d|cx=%.1f|cz=%.1f", placed, cx, cz)
  print(line)
  return line
end

function probe.uninstall()
  probe.clear_all_bottles()
  local site = find_ne_chest_site()
  if not site.active then
    probe.respawn_ne_chest()
  end
  if runtime.pickups then
    runtime.pickups.nextBottleAt = now() + pickups.BOTTLE_INTERVAL_SECONDS
  end
  main.proto117Server = nil
  print("P117_SERVER_UNINSTALLED")
  return "uninstalled"
end

main.proto117Server = probe
return probe.status()

