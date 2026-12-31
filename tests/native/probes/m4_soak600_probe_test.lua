-- tools/e2e/m4_soak600_probe.lua 的离线航线与集结回归：使用真实 sea_map、ship_control 与 ram 规则。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local growth = require("common.domain.growth")
local shipStats = require("common.domain.ship_stats")
local ballistics = require("common.domain.ballistics")
local seaMap = require("common.domain.sea_map")
local geometry = require("server.rules.combat_geometry")
local ram = require("server.rules.ram")
local shipControl = require("server.rules.ship_control")
local seaObstaclesModule = require("server.rules.sea_obstacles")
local battle = require("server.rules.battle")
local area = require("server.rules.area_sync")
local pickups = require("server.rules.pickups")
local soakWindow = require("server.rules.soak_window")

local HARBOR_IDS = { "harbor_north", "harbor_south", "harbor_west", "harbor_east" }
local DT = 0.1

local function fullGrowth()
  local first = function() return 1 end
  local xp = growth.level_info(growth.MAX_LEVEL).totalXp
  local value = assert(growth.grant_xp(growth.new(), xp * 4, first).growth)
  while growth.pending_count(value) > 0 do
    value = assert(growth.choose(value, value.choices[1], first).growth)
  end
  assert(growth.hull_tier(value.skills, value.level) == 7)
  return value
end

local function centerIsland(scene)
  for _, island in ipairs(scene.islands or {}) do
    if island.key == "center" or (island.center.x == 0 and island.center.z == 0) then
      return island
    end
  end
  error("center_island_missing")
end

local function freshBattle(options)
  options = options or {}
  local settings = {
    scene = options.scene or seaMap.get_scene(),
    sweep = options.sweep or function() return nil end,
  }
  if options.pickups ~= false then
    settings.pickups = options.pickups or {
      idPrefix = options.idPrefix or "probe:1",
      random = function(low) return low end,
    }
  end
  return battle.new(settings), area.new(1000)
end

local function makeBattleSession(accountKey, pose, growthData, options)
  options = options or {}
  local stats = shipStats.resolve({
    growth = growthData,
    ammoId = options.ammoId or 1,
    skinKey = options.skinKey,
  })
  return {
    accountKey = accountKey,
    entryId = "entry:" .. accountKey,
    voyageId = "voyage:" .. accountKey,
    runId = "run:test",
    state = constants.SESSION_STATE.ACTIVE,
    recoveryStatus = constants.RECOVERY_STATUS.READY,
    combat = {
      cooldowns = {},
      hp = options.hp or stats.maxHp,
      maxHp = stats.maxHp,
      ownedAmmo = { 1, 2, 3, 4, 5 },
      ammoId = options.ammoId or 1,
      growth = growthData,
      skin = stats.skinKey,
      hullTier = stats.hullTier,
      streak = 0,
      death = options.death,
      shieldUntil = options.shieldUntil,
      sealedUntil = options.sealedUntil,
    },
    shipPosition = { x = pose.position.x, y = pose.position.y or 0, z = pose.position.z },
    shipHeadingDeg = pose.headingDeg or 0,
  }
end

local function stepBattle(state, sessions, field, now)
  local frame = battle.advance(state, sessions, field, now)
  for _, impact in ipairs(frame.impacts or {}) do
    area.finish_shot(field, impact.shot.salvo.id, impact.index, impact)
    if impact.kind == "chest" and field.objects[impact.target.id] == impact.target then
      area.remove(field, impact.target.id)
    end
  end
  return frame
end

local function centerChestSite(state)
  for _, site in ipairs(state.pickups.sites) do
    if math.abs(site.position.x) <= 1 and math.abs(site.position.z) <= 1 then
      return site
    end
  end
  error("center_chest_site_missing")
end

local function laneDistanceToPoint(anchor, target, point)
  local dx, dz = target.x - anchor.x, target.z - anchor.z
  local length = math.sqrt(dx * dx + dz * dz)
  return math.abs(dx * (anchor.z - point.z) - dz * (anchor.x - point.x)) / length
end

local function minLaneTreeGap(anchor, target, island)
  local best = math.huge
  for _, tree in ipairs(island.trees or {}) do
    local gap = laneDistanceToPoint(anchor, target, tree)
    if gap < best then best = gap end
  end
  return best
end

local function treeSweep(treeX, treeZ, trunkRadius)
  return function(from, to, shotRadius)
    local dx, dz = to.x - from.x, to.z - from.z
    local lengthSquared = dx * dx + dz * dz
    local ratio = 0
    if lengthSquared > 1e-12 then
      ratio = ((treeX - from.x) * dx + (treeZ - from.z) * dz) / lengthSquared
      ratio = math.max(0, math.min(1, ratio))
    end
    local nearestX, nearestZ = from.x + dx * ratio, from.z + dz * ratio
    local gap = math.sqrt((nearestX - treeX) ^ 2 + (nearestZ - treeZ) ^ 2)
    if gap <= trunkRadius + shotRadius then
      return ratio, "tree_trunk_7"
    end
    return nil
  end
end

local function loadProbe()
  local main = {
    profileBridge = {
      isolation = { testScope = "m1_contest_loadm4probe" },
      loadStats = { writing = 0 },
      saveCompletionListeners = {},
      store = {
        list_unresolved_saves = function() return {} end,
        pending_acquire_count = function() return 0 end,
        list_pending_save_tasks = function() return {} end,
      },
    },
    runtime = {
      banner = { runId = "test-run" },
      registry = {
        get_occupied_capacity = function() return 0 end,
        get_total_capacity = function() return 111 end,
      },
      areaState = { objects = {} },
    },
    profileStore = {},
    shipBody = { list_ship_poses = function() return {} end },
  }
  local game = {
    GetService = function(_, name)
      if name == "RunService" then
        return { IsStudio = function() return true end, IsServer = function() return true end }
      end
      if name == "World" then
        return { GetServerTime = function() return 0 end }
      end
      if name == "ProfileService" then
        return { ProfileBegin = function() end, ProfileEnd = function() return 0 end }
      end
      error("unexpected_service:" .. tostring(name))
    end,
  }
  local env = setmetatable({
    game = game,
    print = function() end,
    require = function(name)
      if name == "server.main" then return main end
      return require(name)
    end,
  }, { __index = _G })
  assert(loadfile("tools/e2e/m4_soak600_probe.lua", "t", env))()
  local probe = assert(main.m4Soak600Probe)
  return assert(probe._plan, "探针需导出离线规划入口 probe._plan")
end

local function makeFleet(planner)
  local scene = seaMap.get_scene()
  local obstacles = seaObstaclesModule.build(scene)
  local controller = shipControl.new({ seaBounds = scene.sea })
  local layout = assert(planner.new_layout())
  local harborById = {}
  for _, harbor in ipairs(scene.harbors) do harborById[harbor.id] = harbor end
  local fleet = { boats = {}, byKey = {}, controller = controller, scene = scene, obstacles = obstacles, now = 0 }
  local seq = {}
  local function submit(key, fields, at)
    local ship = assert(controller.shipsByAccount[key], "missing_ship:" .. key)
    seq[key] = (seq[key] or 0) + 1
    local payload = protocol.build_control_input({
      entryId = ship.entryId, voyageId = ship.voyageId, inputSeq = seq[key],
      dirX = fields.dirX or 0, dirZ = fields.dirZ or 0, throttle = fields.throttle or 0,
      isStop = fields.isStop == true,
    })
    local sender = { accountKey = key, actorKind = constants.ACTOR_KINDS.LOCAL_BOT }
    local result = shipControl.submit_input(controller, sender, payload, at)
    return { accepted = result.accepted == true, reason = result.reason }
  end
  fleet.runner = {
    submit_turn = function(_, key, dirX, dirZ, throttle)
      return submit(key, { dirX = dirX, dirZ = dirZ, throttle = throttle }, fleet.now)
    end,
    submit_stop = function(_, key)
      return submit(key, { isStop = true }, fleet.now)
    end,
  }
  function fleet:spawnPosition(harborId, index)
    local harbor = harborById[harborId]
    local angle = index * 0.9
    return {
      x = harbor.center.x + math.sin(angle) * 14,
      y = 0,
      z = harbor.center.z + math.cos(angle) * 14,
    }
  end
  function fleet:register(boat, harborId, at)
    boat.life = (boat.life or 0) + 1
    return shipControl.register_ship(controller, {
      accountKey = boat.key, entryId = boat.key .. ":entry:" .. boat.life,
      voyageId = boat.key .. ":voyage:" .. boat.life,
      position = self:spawnPosition(harborId, boat.index), headingDeg = 0,
    }, at)
  end
  function fleet:acquire(boat, harborId, at)
    assert(planner.acquire(layout, boat, harborId), "acquire_failed:" .. harborId .. ":" .. boat.key)
    planner.ensure_route(boat, boat.position or self:spawnPosition(harborId, boat.index), at, fleet.phase or 1)
  end
  function fleet:spawn(index, harborId, at)
    local boat = {
      key = string.format("bot_%03d", index), index = index, arrived = false, wp = 1, refresh = at,
      lane = index - 1,
    }
    self:register(boat, harborId, at)
    boat.position = self.controller.shipsByAccount[boat.key].position
    self:acquire(boat, harborId, at)
    self.boats[#self.boats + 1] = boat
    self.byKey[boat.key] = boat
    return boat
  end
  function fleet:kill(boat, at)
    if boat.dead then return end
    boat.dead, boat.arrived, boat.meleeRow, boat.meleeMoving = true, false, false, false
    planner.release(boat)
    shipControl.unregister_ship(self.controller, boat.key)
    self.pending = self.pending or {}
    self.pending[#self.pending + 1] = { boat = boat, due = at + 3 }
  end
  function fleet:respawnPending(at)
    local pending = self.pending or {}
    local index = 1
    while index <= #pending do
      local item = pending[index]
      if item.due <= at then
        table.remove(pending, index)
        local boat = item.boat
        self.respawnSeq = (self.respawnSeq or 0) + 1
        local harborId = HARBOR_IDS[(self.respawnSeq % #HARBOR_IDS) + 1]
        self:register(boat, harborId, at)
        boat.dead, boat.arrived, boat.wp, boat.refresh = false, false, 1, at
        boat.targetKey, boat.routes, boat.meleeRow, boat.meleeMoving = nil, nil, false, false
        boat.position = self.controller.shipsByAccount[boat.key].position
        self:acquire(boat, harborId, at)
      else
        index = index + 1
      end
    end
  end
  function fleet:step(dt, onTick)
    self.now = self.now + dt
    for _, boat in ipairs(self.boats) do
      if not boat.dead then
        local ship = self.controller.shipsByAccount[boat.key]
        assert(ship, "ship_missing:" .. boat.key)
        planner.step_boat(boat, ship.position, self.now, self.runner, self.byKey)
      end
    end
    shipControl.step(self.controller, dt, self.now)
    self:respawnPending(self.now)
    if onTick then onTick(self) end
  end
  return fleet
end

local function foreignHarborPosition(scene, position)
  return geometry.in_harbor(scene, position)
end

local function scanRamContacts(fleet)
  local contacts = {}
  local ships = shipControl.list_ships(fleet.controller)
  for first = 1, #ships - 1 do
    local a = ships[first]
    local poseA = { position = a.position, headingDeg = a.headingDeg }
    for second = first + 1, #ships do
      local b = ships[second]
      local poseB = { position = b.position, headingDeg = b.headingDeg }
      local dx, dz = b.position.x - a.position.x, b.position.z - a.position.z
      local limit = ram.CLEAR_RADIUS
      if dx * dx + dz * dz <= limit * limit
        and not foreignHarborPosition(fleet.scene, a.position)
        and not foreignHarborPosition(fleet.scene, b.position)
        and (ram.in_bow_cone(poseA, poseB) or ram.in_bow_cone(poseB, poseA)) then
        contacts[#contacts + 1] = string.format("t=%.2f %s(%.1f,%.1f)->%s(%.1f,%.1f) d=%.2f",
          fleet.now, a.accountKey, a.position.x, a.position.z, b.accountKey, b.position.x, b.position.z,
          math.sqrt(dx * dx + dz * dz))
      end
    end
  end
  return contacts
end

describe("tools/e2e/m4_soak600_probe", function()
  it("四港两门外泊位池共 136 个 12m 槽位，均在海界内且避开岛屿与港界", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local obstacles = seaObstaclesModule.build(scene)
    local layout = planner.new_layout()
    local all = {}
    for _, harborId in ipairs(HARBOR_IDS) do
      local state = assert(layout[harborId])
      assert.are.equal(planner.LOTS_PER_GATE * 2, #state.free)
      local used = {}
      for _, slot in ipairs(state.free) do
        assert.is_nil(used[slot.key])
        used[slot.key] = true
        assert.are.equal(harborId, slot.harborId)
        assert.is_true(slot.park.x > scene.sea.minX and slot.park.x < scene.sea.maxX)
        assert.is_true(slot.park.z > scene.sea.minZ and slot.park.z < scene.sea.maxZ)
        assert.is_false(seaObstaclesModule.in_any_island(obstacles, slot.park, 3.0))
        assert.is_false(seaObstaclesModule.in_any_harbor(obstacles, slot.park, 0.0))
        for _, lane in ipairs({ slot.laneEntry, slot.laneSlot }) do
          assert.is_true(lane.x > scene.sea.minX and lane.x < scene.sea.maxX)
          assert.is_true(lane.z > scene.sea.minZ and lane.z < scene.sea.maxZ)
          assert.is_false(seaObstaclesModule.in_any_island(obstacles, lane, 3.0))
        end
        all[#all + 1] = slot
      end
    end
    assert.are.equal(136, #all)
    local minGap = math.huge
    for first = 1, #all - 1 do
      for second = first + 1, #all do
        local a, b = all[first].park, all[second].park
        local gap = math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
        if gap < minGap then minGap = gap end
      end
    end
    assert.is_true(minGap >= planner.PARK_SPACING - 1e-6, "park_spacing:" .. tostring(minGap))
  end)

  it("100 船严格单船放行集结零撞击，随后 90 秒复活返航与北港外列内移均无撞击", function()
    local planner = loadProbe()
    local fleet = makeFleet(planner)
    fleet.phase = 1
    local spawned = 0
    local contacts = {}
    local function recordContacts(self)
      for _, item in ipairs(scanRamContacts(self)) do
        if #contacts < 8 then contacts[#contacts + 1] = item end
      end
    end
    local function spawnWaves()
      local inHarbor = 0
      for _, boat in ipairs(fleet.boats) do
        local ship = fleet.controller.shipsByAccount[boat.key]
        if not boat.dead and ship and geometry.in_harbor(fleet.scene, ship.position) then
          inHarbor = inHarbor + 1
        end
      end
      local targets = { 8, 32, 64, 100 }
      local target = 100
      for _, value in ipairs(targets) do
        if spawned < value then target = value break end
      end
      local quota = math.min(6, target - spawned, math.max(0, 12 - inHarbor))
      for _ = 1, quota do
        spawned = spawned + 1
        fleet:spawn(spawned, HARBOR_IDS[(spawned % #HARBOR_IDS) + 1], fleet.now)
      end
    end
    local deadline = 480
    local maxSameGateMoving = 0
    while fleet.now < deadline do
      spawnWaves()
      fleet:step(DT, function(self)
        recordContacts(self)
        local movingByGate = {}
        for _, boat in ipairs(self.boats) do
          local ship = self.controller.shipsByAccount[boat.key]
          if not boat.dead and ship and not boat.arrived
            and not geometry.in_harbor(self.scene, ship.position) and boat.harborId and boat.gateIndex then
            local key = boat.harborId .. ":" .. boat.gateIndex
            movingByGate[key] = (movingByGate[key] or 0) + 1
            if movingByGate[key] > maxSameGateMoving then maxSameGateMoving = movingByGate[key] end
          end
        end
      end)
      if spawned == 100 then
        local arrived = 0
        for _, boat in ipairs(fleet.boats) do
          if boat.arrived then arrived = arrived + 1 end
        end
        if arrived == 100 then break end
      end
    end
    local formed = 0
    for _, boat in ipairs(fleet.boats) do
      if boat.arrived then formed = formed + 1 end
    end
    assert.are.same({}, contacts)
    assert.are.equal(100, spawned)
    assert.are.equal(100, formed)
    assert.are.equal(1, maxSameGateMoving)
    local formedAt = fleet.now
    assert.is_true(formedAt < 360, "forming_too_slow:" .. tostring(formedAt))

    local killCursor = 0
    local nextKill = fleet.now + 1
    local function stress(duration)
      local endAt = fleet.now + duration
      while fleet.now < endAt do
        if fleet.now >= nextKill then
          nextKill = nextKill + 1
          for _ = 1, #fleet.boats do
            killCursor = (killCursor + 1) % #fleet.boats
            local boat = fleet.boats[killCursor + 1]
            local ship = fleet.controller.shipsByAccount[boat.key]
            if not boat.dead and boat.arrived and ship
              and not geometry.in_harbor(fleet.scene, ship.position) then
              fleet:kill(boat, fleet.now)
              break
            end
          end
        end
        fleet:step(DT, recordContacts)
      end
    end
    stress(90)
    assert.are.same({}, contacts)

    fleet.phase = 2
    local marked = planner.mark_melee_row(fleet.boats, function(boat) return not boat.dead end)
    assert.are.equal(15, marked)
    for _, boat in ipairs(fleet.boats) do
      if boat.meleeRow then
        local ship = fleet.controller.shipsByAccount[boat.key]
        assert(ship, "melee_ship_missing:" .. boat.key)
        planner.ensure_route(boat, ship.position, fleet.now, 2)
      end
    end
    stress(60)
    assert.are.same({}, contacts)
    local inRow = 0
    for _, boat in ipairs(fleet.boats) do
      if boat.meleeRow and boat.arrived and boat.park and boat.park.z > 0 then
        local ship = fleet.controller.shipsByAccount[boat.key]
        if ship and math.abs(ship.position.z - planner.MELEE_ROW_Z) <= 1.5 then
          inRow = inRow + 1
        end
      end
    end
    assert.is_true(inRow >= 10, "melee_row_arrivals:" .. tostring(inRow))
  end)

  it("满阶船按真实炮口反推三个基准射位：甲乙方位畅通且遮挡点弹道穿第七棵树", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local island = centerIsland(scene)
    local target = { x = island.chest.x, y = island.chest.y, z = island.chest.z }
    local ship = shipStats.resolve({ growth = fullGrowth() })
    local cases = {
      { key = "southwest", anchor = { x = -15, z = -15 }, heading = 0, clear = true },
      { key = "southeast", anchor = { x = 15, z = -15 }, heading = 0, clear = true },
      { key = "tree", anchor = { x = -10, z = -20 }, heading = 0, clear = false },
    }
    for _, item in ipairs(cases) do
      local anchor = item.anchor
      local laneGap = minLaneTreeGap(anchor, target, island)
      if item.clear then
        assert.is_true(laneGap > 2.0, item.key .. ":lane_gap=" .. tostring(laneGap))
      else
        assert.is_true(laneGap < 0.05, item.key .. ":lane_gap=" .. tostring(laneGap))
      end
      local pose = assert(planner.chest_firing_pose(ship, anchor, target, item.heading, 100))
      assert.are.equal(item.heading, pose.headingDeg)
      assert.is_true(math.abs(pose.origin.x - anchor.x) < 1e-6, item.key .. ":origin_x")
      assert.is_true(math.abs(pose.origin.z - anchor.z) < 1e-6, item.key .. ":origin_z")
      assert.is_true(pose.origin.y > 0.3 and pose.origin.y < 0.35, item.key .. ":origin_y")
      assert.is_true(pose.requestedDistance <= pose.range, item.key .. ":range")
      local anchorRadius = math.sqrt(anchor.x * anchor.x + anchor.z * anchor.z)
      local centerRadius = math.sqrt(pose.position.x * pose.position.x + pose.position.z * pose.position.z)
      assert.is_true(centerRadius > anchorRadius + 1.5, item.key .. ":ship_outward")
      local preview = assert(ballistics.project(ship, {
        position = pose.position, headingDeg = pose.headingDeg,
      }, { weapon = "cannon", aimMode = "drag", target = target }, 100))
      assert.is_true(math.abs(preview.salvo.origin.x - anchor.x) < 1e-6, item.key .. ":preview_x")
      assert.is_true(math.abs(preview.salvo.origin.z - anchor.z) < 1e-6, item.key .. ":preview_z")
      assert.is_true(preview.requestedDistance <= preview.range, item.key .. ":preview_range")
    end
  end)

  it("同刻双船真实火炮争抢同批次宝箱：批次归属由第二候选翻盘，单射对照归另一船", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local island = centerIsland(scene)
    local target = { x = island.chest.x, y = island.chest.y, z = island.chest.z }
    local growthData = fullGrowth()
    local ship = shipStats.resolve({ growth = growthData })
    local slots = assert(planner.CHEST_CONTEST_SLOTS, "missing_CHEST_CONTEST_SLOTS")
    local southwest = assert(planner.chest_firing_pose(ship, { x = slots[1].x, z = slots[1].z }, target, 0, 0))
    local southeast = assert(planner.chest_firing_pose(ship, { x = slots[2].x, z = slots[2].z }, target, 0, 0))
    local function runContest(entries)
      local state, field = freshBattle({ scene = scene })
      local sessions = {}
      for _, entry in ipairs(entries) do
        sessions[#sessions + 1] = makeBattleSession(entry.key, entry.pose, growthData)
      end
      stepBattle(state, sessions, field, 0)
      pickups.set_roll(state.pickups, "chest", 1)
      local site = centerChestSite(state)
      local shots = {}
      for _, session in ipairs(sessions) do
        local result = battle.fire(state, session, {
          weapon = "cannon", aimMode = "drag", target = target,
        }, 0)
        assert.is_true(result.accepted, tostring(result.reason))
        assert.is_true(area.publish(field, result.salvo, result.shot))
        shots[#shots + 1] = {
          accountKey = session.accountKey,
          chestId = site.object.id,
          chestBatch = site.batch,
          impactAt = result.salvo.firedAt + result.salvo.duration,
          firedAt = result.salvo.firedAt,
          duration = result.salvo.duration,
        }
      end
      local frame = stepBattle(state, sessions, field, 3)
      return frame, shots, state, site
    end
    local bothFrame, bothShots, bothState = runContest({
      { key = "alpha", pose = southwest },
      { key = "beta", pose = southeast },
    })
    assert.are.equal(1, #bothFrame.pickups)
    assert.are.equal("alpha", bothFrame.pickups[1].session.accountKey)
    assert.are.same({ "alpha", "beta" }, planner.same_batch_contestants(bothShots, bothFrame.pickups[1], 0.05))
    assert.is_false(bothState.pickups.sites[1].active)
    local lateShots = {}
    for _, shot in ipairs(bothShots) do
      local copy = {}
      for key, value in pairs(shot) do copy[key] = value end
      copy.impactAt = copy.impactAt + 1
      lateShots[#lateShots + 1] = copy
    end
    assert.are.same({}, planner.same_batch_contestants(lateShots, bothFrame.pickups[1], 0.05))
    local controlFrame, controlShots = runContest({ { key = "beta", pose = southeast } })
    assert.are.equal(1, #controlFrame.pickups)
    assert.are.equal("beta", controlFrame.pickups[1].session.accountKey)
    assert.are.same({ "beta" }, planner.same_batch_contestants(controlShots, controlFrame.pickups[1], 0.05))
  end)

  it("争抢射位沿甲乙射线：炮口在射程内且双船间距超出主炮自动瞄准粗筛", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local island = centerIsland(scene)
    local target = { x = island.chest.x, y = island.chest.y, z = island.chest.z }
    local ship = shipStats.resolve({ growth = fullGrowth() })
    local slots = assert(planner.CHEST_CONTEST_SLOTS, "missing_CHEST_CONTEST_SLOTS")
    assert.are.equal(2, #slots)
    local poses = {}
    for index, slot in ipairs(slots) do
      local anchor = { x = slot.x, z = slot.z }
      local laneGap = minLaneTreeGap(anchor, target, island)
      assert.is_true(laneGap > 2.0, "contest_lane_gap=" .. tostring(laneGap))
      local pose = assert(planner.chest_firing_pose(ship, anchor, target, 0, 0))
      local preview = assert(ballistics.project(ship, {
        position = pose.position, headingDeg = pose.headingDeg,
      }, { weapon = "cannon", aimMode = "drag", target = target }, 0))
      assert.is_true(preview.requestedDistance <= preview.range - 1.0,
        string.format("contest_range=%.3f/%.3f", preview.requestedDistance, preview.range))
      poses[index] = pose
    end
    local dx = poses[1].position.x - poses[2].position.x
    local dz = poses[1].position.z - poses[2].position.z
    local separation = math.sqrt(dx * dx + dz * dz)
    local reference = assert(ballistics.project(ship, {
      position = poses[1].position, headingDeg = 0,
    }, { weapon = "cannon", aimMode = "tap" }, 0))
    local ox = reference.salvo.origin.x - poses[1].position.x
    local oz = reference.salvo.origin.z - poses[1].position.z
    local coarseLimit = reference.range + math.sqrt(ox * ox + oz * oz)
    assert.is_true(separation > coarseLimit + 0.5,
      string.format("contest_separation=%.3f coarse=%.3f", separation, coarseLimit))
  end)

  it("真实弹道命中港门与树干：拦截不产宝箱，港外射入港内命中 gate，遮挡弹道命中 terrain", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local island = centerIsland(scene)
    local growthData = fullGrowth()
    local ship = shipStats.resolve({ growth = growthData })
    local target = { x = island.chest.x, y = island.chest.y, z = island.chest.z }
    local occludedPose = assert(planner.chest_firing_pose(ship, { x = -10, z = -20 }, target, 0, 0))
    local treeState, treeField = freshBattle({
      scene = scene,
      sweep = treeSweep(-3, -6, 0.5),
    })
    local treeSession = makeBattleSession("tree", occludedPose, growthData)
    stepBattle(treeState, { treeSession }, treeField, 0)
    pickups.set_roll(treeState.pickups, "chest", 1)
    local treeFire = battle.fire(treeState, treeSession, {
      weapon = "cannon", aimMode = "drag", target = target,
    }, 0)
    assert.is_true(treeFire.accepted, tostring(treeFire.reason))
    assert.is_true(area.publish(treeField, treeFire.salvo, treeFire.shot))
    local treeFrame = stepBattle(treeState, { treeSession }, treeField, 3)
    assert.are.equal(0, #treeFrame.pickups)
    local terrainImpact
    for _, impact in ipairs(treeFrame.impacts) do
      if impact.kind == "terrain" then terrainImpact = impact end
    end
    assert.is_not_nil(terrainImpact)
    assert.are.equal("tree_trunk_7", terrainImpact.obstacle)
    local progress = planner.impact_progress(terrainImpact)
    assert.is_true(progress > 0.5 and progress < 0.9, "tree_progress=" .. tostring(progress))
    assert.is_true(treeState.pickups.sites[1].active)
    assert.is_not_nil(treeField.objects[centerChestSite(treeState).object.id])

    local southHarbor, gate
    for _, harbor in ipairs(scene.harbors) do
      if harbor.id == "harbor_south" then southHarbor = harbor end
    end
    for _, item in ipairs(southHarbor.gates) do
      if item.name == "harbor_south_gate_1" then gate = item end
    end
    local gateX, gateZ = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    local ox, oz = gateX - southHarbor.center.x, gateZ - southHarbor.center.z
    local length = math.sqrt(ox * ox + oz * oz)
    ox, oz = ox / length, oz / length
    local descriptor = { name = gate.name, x = gateX, z = gateZ, ox = ox, oz = oz }
    local gatePose = assert(planner.gate_probe_pose(ship, southHarbor, descriptor, 0))
    assert.is_false(geometry.in_harbor(scene, gatePose.position))
    assert.is_true(geometry.in_harbor(scene, gatePose.target))
    local contactT, contactName = geometry.gate_contact(southHarbor, gatePose.origin, gatePose.target)
    assert.is_not_nil(contactT)
    assert.are.equal(gate.name, contactName)
    assert.is_true(gatePose.requestedDistance <= gatePose.range)
    assert.is_true(math.abs(gatePose.stand.x - (gateX + ox * 12)) < 1e-6)
    assert.is_true(math.abs(gatePose.stand.z - (gateZ + oz * 12)) < 1e-6)
    local gateState, gateField = freshBattle({ scene = scene })
    local gateSession = makeBattleSession("gate", gatePose, growthData)
    stepBattle(gateState, { gateSession }, gateField, 0)
    pickups.set_roll(gateState.pickups, "chest", 1)
    local gateFire = battle.fire(gateState, gateSession, {
      weapon = "cannon", aimMode = "drag", target = gatePose.target,
    }, 0)
    assert.is_true(gateFire.accepted, tostring(gateFire.reason))
    assert.is_true(area.publish(gateField, gateFire.salvo, gateFire.shot))
    local gateFrame = stepBattle(gateState, { gateSession }, gateField, 3)
    assert.are.equal(0, #gateFrame.pickups)
    local gateImpact
    for _, impact in ipairs(gateFrame.impacts) do
      if impact.kind == "gate" then gateImpact = impact end
    end
    assert.is_not_nil(gateImpact)
    assert.are.equal(gate.name, gateImpact.obstacle)
  end)

  it("猎手只选真实炮口射程内最低血可伤害目标，并排除自身、港内、护盾与击沉", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local growthData = fullGrowth()
    local ship = shipStats.resolve({ growth = growthData })
    local pose = { position = { x = 0, y = 0, z = -145 }, headingDeg = 90 }
    local function candidate(accountKey, x, z, hp, options)
      options = options or {}
      return {
        accountKey = accountKey,
        shipPosition = { x = x, y = 0, z = z },
        shipHeadingDeg = 0,
        combat = {
          hp = hp, maxHp = 5400, cooldowns = {}, death = options.death,
          shieldUntil = options.shieldUntil, growth = growthData,
        },
      }
    end
    local candidates = {
      candidate("self", 3, -146, 50),
      candidate("low", 8, -145, 120),
      candidate("mid", 12, -147, 400),
      candidate("shielded", 6, -144, 40, { shieldUntil = 50 }),
      candidate("sunk", 5, -143, 10, { death = { id = "death-1" } }),
      candidate("harbor", 0, -166, 20),
      candidate("far", 44, -145, 15),
    }
    local target = planner.hunt_target(scene, ship, pose, candidates, "self", 10)
    assert.is_not_nil(target)
    assert.are.equal("low", target.accountKey)
    assert.are.equal(scene.sea.y, target.position.y)
    local withoutLow = {}
    for _, item in ipairs(candidates) do
      if item.accountKey ~= "low" then withoutLow[#withoutLow + 1] = item end
    end
    local nextTarget = planner.hunt_target(scene, ship, pose, withoutLow, "self", 10)
    assert.is_not_nil(nextTarget)
    assert.are.equal("mid", nextTarget.accountKey)
    local excluded = {}
    for _, item in ipairs(candidates) do
      if item.accountKey ~= "low" and item.accountKey ~= "mid" then
        excluded[#excluded + 1] = item
      end
    end
    assert.is_nil(planner.hunt_target(scene, ship, pose, excluded, "self", 10))
  end)

  it("窗口守卫要求 100 船同时出港，回港/复活不打断，活跃席位离场后从 0 重计 600 秒", function()
    local ids = {}
    for index = 1, 100 do ids[index] = string.format("bot_%03d", index) end
    local timer = soakWindow.new({ requiredBotCount = 100 })
    for _, id in ipairs(ids) do assert.is_true(timer:register_bot(id, 0).ok) end
    for index = 1, 99 do timer:set_bot_harbor_state(ids[index], true, 0) end
    local waiting = timer:evaluate(0)
    assert.are.equal(soakWindow.STATES.WAITING_ASSEMBLY, waiting.state)
    assert.are.equal(0, waiting.attemptCount)
    timer:set_bot_harbor_state(ids[100], true, 0)
    local running = timer:evaluate(0)
    assert.are.equal(soakWindow.STATES.RUNNING, running.state)
    assert.are.equal(1, running.attemptCount)
    assert.are.equal(0, running.windowStartSeconds)
    assert.are.equal(100, #running.activeRosterIds)
    for segment = 1, 60 do
      local at = (segment - 1) * 10 + 1
      if segment == 1 then
        for _, id in ipairs(ids) do
          timer:record_fire({ botId = id, accepted = true }, at)
        end
      end
      timer:record_fire({ botId = ids[1], accepted = true }, at)
      timer:record_hit({
        attackerBotId = ids[1], targetBotId = ids[2], targetKind = "ship",
      }, at)
      if segment == 11 then
        assert.is_false(timer:set_bot_harbor_state(ids[1], false, at + 0.2).interrupted)
        timer:set_bot_harbor_state(ids[1], true, at + 1)
      elseif segment == 18 then
        assert.is_false(timer:set_bot_harbor_state(ids[2], false, at + 0.2).interrupted)
        timer:set_bot_harbor_state(ids[2], true, at + 2)
      end
      local mid = timer:evaluate(at + 2)
      assert.are.equal(soakWindow.STATES.RUNNING, mid.state)
      assert.are.equal(0, mid.interruptionCount)
      assert.are.equal(1, mid.attemptCount)
    end
    assert.are.equal(soakWindow.STATES.RUNNING, timer:evaluate(599.9).state)
    local passed = timer:evaluate(600)
    assert.are.equal(soakWindow.STATES.COMPLETED_PASS, passed.state)
    assert.are.equal(0, #passed.missingFireSegments)
    assert.are.equal(0, #passed.missingHitSegments)
    assert.are.equal(0, #passed.inactiveBotIds)

    local restartedTimer = soakWindow.new({ requiredBotCount = 100 })
    for _, id in ipairs(ids) do
      restartedTimer:register_bot(id, 0)
      restartedTimer:set_bot_harbor_state(id, true, 0)
    end
    local removed = restartedTimer:remove_bot(ids[3], 200, "left")
    assert.is_true(removed.interrupted)
    assert.are.equal(soakWindow.STATES.WAITING_ASSEMBLY, removed.state)
    assert.is_nil(removed.windowStartSeconds)
    assert.are.equal(1, removed.interruptionCount)
    restartedTimer:register_bot(ids[3], 201)
    restartedTimer:set_bot_harbor_state(ids[3], true, 201)
    local restarted = restartedTimer:evaluate(201)
    assert.are.equal(soakWindow.STATES.RUNNING, restarted.state)
    assert.are.equal(2, restarted.attemptCount)
    assert.are.equal(201, restarted.windowStartSeconds)
    for segment = 1, 30 do
      local at = 201 + (segment - 1) * 10 + 1
      if segment == 1 then
        for _, id in ipairs(ids) do
          restartedTimer:record_fire({ botId = id, accepted = true }, at)
        end
      end
      restartedTimer:record_fire({ botId = ids[1], accepted = true }, at)
      restartedTimer:record_hit({
        attackerBotId = ids[1], targetBotId = ids[2], targetKind = "ship",
      }, at)
    end
    assert.are.equal(soakWindow.STATES.RUNNING, restartedTimer:evaluate(501).state)
    for segment = 31, 60 do
      local at = 201 + (segment - 1) * 10 + 1
      restartedTimer:record_fire({ botId = ids[1], accepted = true }, at)
      restartedTimer:record_hit({
        attackerBotId = ids[1], targetBotId = ids[2], targetKind = "ship",
      }, at)
    end
    assert.are.equal(soakWindow.STATES.COMPLETED_PASS, restartedTimer:evaluate(801).state)
  end)

  it("复活成功证据只认真实受理回执", function()
    local planner = loadProbe()
    assert.is_true(planner.revive_accepted({ action = "receipt", message = { accepted = true } }))
    assert.is_true(planner.revive_accepted({ action = "replay", message = { accepted = true } }))
    assert.is_true(planner.revive_accepted({ accepted = true }))
    assert.is_false(planner.revive_accepted({ action = "receipt", message = { accepted = false } }))
    assert.is_false(planner.revive_accepted({ action = "rejected", reason = "dead" }))
    assert.is_false(planner.revive_accepted(nil))
  end)

  it("待定复活回执在重生替换 session 后仍可从提交时 session 取回", function()
    local planner = loadProbe()
    local receipt = { accepted = true, deathId = "death-1", operationId = "op-1" }
    local origin = { weaponReceipts = { ["op-1"] = receipt } }
    local current = { weaponReceipts = {} }
    assert.are.equal(receipt, planner.pending_revive_receipt(current, origin, "op-1"))
    assert.are.equal(receipt, planner.pending_revive_receipt({ weaponReceipts = { ["op-1"] = false } }, origin, "op-1"))
    assert.is_false(planner.pending_revive_receipt({ weaponReceipts = { ["op-2"] = false } }, origin, "op-2"))
    assert.is_false(planner.pending_revive_receipt({}, { weaponReceipts = { ["op-3"] = false } }, "op-3"))
    assert.is_nil(planner.pending_revive_receipt({}, {}, "missing"))
  end)

  it("真实操船按炮口反推射位抵达停稳，十杀进港到中心后经门道出港", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local island = centerIsland(scene)
    local target = { x = island.chest.x, y = island.chest.y, z = island.chest.z }
    local ship = shipStats.resolve({ growth = fullGrowth() })
    local pose = assert(planner.chest_firing_pose(ship, { x = -10, z = -20 }, target, 0, 0))
    local fleet = makeFleet(planner)
    local southHarbor
    for _, harbor in ipairs(scene.harbors) do
      if harbor.id == "harbor_south" then southHarbor = harbor end
    end
    local boat = fleet:spawn(1, "harbor_south", 0)
    local deadline = fleet.now + 200
    while not boat.arrived and fleet.now < deadline do fleet:step(DT) end
    assert.is_true(boat.arrived)
    local current = fleet.controller.shipsByAccount[boat.key].position
    assert.is_false(geometry.in_harbor(scene, current))

    boat.firingPose = { id = "tree", pose = pose, lead = 40, tolerance = 0.4 }
    boat.targetKey, boat.routes, boat.arrived = nil, nil, false
    planner.ensure_route(boat, current, fleet.now, 1)
    deadline = fleet.now + 80
    while not boat.arrived and fleet.now < deadline do fleet:step(DT) end
    assert.is_true(boat.arrived)
    current = fleet.controller.shipsByAccount[boat.key].position
    local dx, dz = current.x - pose.position.x, current.z - pose.position.z
    assert.is_true(math.sqrt(dx * dx + dz * dz) <= 0.4 + 1e-6)

    boat.firingPose = nil
    boat.targetKey, boat.routes, boat.arrived = nil, nil, false
    boat.godlikeTransit = "in"
    planner.ensure_route(boat, current, fleet.now, 1)
    deadline = fleet.now + 120
    while not boat.arrived and fleet.now < deadline do fleet:step(DT) end
    assert.is_true(boat.arrived)
    current = fleet.controller.shipsByAccount[boat.key].position
    assert.is_true(geometry.in_harbor(scene, current))
    assert.is_true(math.sqrt((current.x - southHarbor.center.x) ^ 2
      + (current.z - southHarbor.center.z) ^ 2) <= 1.5 + 1e-6)

    boat.godlikeTransit = "out"
    boat.targetKey, boat.routes, boat.arrived = nil, nil, false
    planner.ensure_route(boat, current, fleet.now, 1)
    deadline = fleet.now + 120
    while not boat.arrived and fleet.now < deadline do fleet:step(DT) end
    assert.is_true(boat.arrived)
    current = fleet.controller.shipsByAccount[boat.key].position
    assert.is_false(geometry.in_harbor(scene, current))
    local park = boat.park
    assert.is_true(math.sqrt((current.x - park.x) ^ 2 + (current.z - park.z) ^ 2) <= 1.5 + 1e-6)
  end)

  it("港门试射按真实射位距离选船：南港近门泊位优先于西港远端", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local southHarbor
    for _, harbor in ipairs(scene.harbors) do
      if harbor.id == "harbor_south" then southHarbor = harbor end
    end
    assert.is_not_nil(southHarbor)
    local gate
    for _, item in ipairs(southHarbor.gates) do
      if item.name == "harbor_south_gate_1" then gate = item end
    end
    assert.is_not_nil(gate)
    local gx, gz = (gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2
    local ox, oz = gx - southHarbor.center.x, gz - southHarbor.center.z
    local length = math.sqrt(ox * ox + oz * oz)
    ox, oz = ox / length, oz / length
    local descriptor = { name = gate.name, x = gx, z = gz, ox = ox, oz = oz }
    local nearScore = planner.gate_scenario_score({ x = -54, z = -132 }, descriptor)
    local farScore = planner.gate_scenario_score({ x = -132, z = 6 }, descriptor)
    assert.is_true(nearScore < 40, "near_gate_score=" .. tostring(nearScore))
    assert.is_true(farScore > nearScore + 100, "far_gate_score=" .. tostring(farScore))
    assert.are.equal(1000, planner.gate_scenario_score({ x = 0, z = 0 }, nil))
  end)

  it("十杀对局射位在安静海域且炮击可达，受击船在港内经闸门驶出、外海直达对局点", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local ace, victim = planner.GODLIKE_DUEL_ACE, planner.GODLIKE_DUEL_VICTIM
    assert.is_not_nil(ace)
    assert.is_not_nil(victim)
    assert.is_false(geometry.in_harbor(scene, { x = ace.x, y = 0, z = ace.z }))
    assert.is_false(geometry.in_harbor(scene, { x = victim.x, y = 0, z = victim.z }))
    local dx, dz = ace.x - victim.x, ace.z - victim.z
    local gap = math.sqrt(dx * dx + dz * dz)
    assert.is_true(gap >= 8 and gap <= 20, "duel_gap=" .. tostring(gap))
    local layout = planner.new_layout()
    local nearest = math.huge
    for _, harborId in ipairs(HARBOR_IDS) do
      for _, slot in ipairs(layout[harborId].free) do
        local ddx, ddz = slot.park.x - victim.x, slot.park.z - victim.z
        nearest = math.min(nearest, math.sqrt(ddx * ddx + ddz * ddz))
      end
    end
    assert.is_true(nearest > 60, "duel_park_distance=" .. tostring(nearest))
    local ship = shipStats.resolve({ growth = fullGrowth() })
    local preview = assert(ballistics.project(ship, {
      position = { x = ace.x, y = 0, z = ace.z }, headingDeg = 0,
    }, { weapon = "cannon", aimMode = "drag", target = { x = victim.x, y = 0, z = victim.z } }, 0))
    assert.is_true(preview.requestedDistance <= preview.range, "duel_preview_range")

    local fleet = makeFleet(planner)
    local boat = fleet:spawn(1, "harbor_east", 0)
    boat.duelRole = "victim"
    local current = fleet.controller.shipsByAccount[boat.key].position
    boat.targetKey, boat.routes, boat.arrived = nil, nil, false
    planner.ensure_route(boat, current, fleet.now, 1)
    assert.are.equal(3, #boat.routes)
    assert.are.equal(victim.x, boat.routes[3].x)
    assert.are.equal(victim.z, boat.routes[3].z)
    local deadline = fleet.now + 120
    while geometry.in_harbor(scene, fleet.controller.shipsByAccount[boat.key].position)
      and fleet.now < deadline do
      fleet:step(DT)
    end
    assert.is_false(geometry.in_harbor(scene, fleet.controller.shipsByAccount[boat.key].position))
    local outside = fleet.controller.shipsByAccount[boat.key].position
    boat.targetKey, boat.routes, boat.arrived = nil, nil, false
    planner.ensure_route(boat, outside, fleet.now, 1)
    assert.are.equal(1, #boat.routes)
    assert.are.equal(victim.x, boat.routes[1].x)
    assert.are.equal(victim.z, boat.routes[1].z)
    boat.godlikeTransit = "in"
    boat.targetKey, boat.routes, boat.arrived = nil, nil, false
    planner.ensure_route(boat, outside, fleet.now, 1)
    assert.are.equal(6, #boat.routes)
    assert.are.equal(boat.slot.park.x, boat.routes[1].x)
    assert.are.equal(boat.slot.park.z, boat.routes[1].z)
  end)

  it("十杀对局取东港北侧同门泊位，去程与复活出港航线均不穿越港界", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local harbor
    for _, item in ipairs(scene.harbors) do
      if item.id == "harbor_east" then harbor = item end
    end
    assert.is_not_nil(harbor)
    local slots = {}
    local layout = planner.new_layout()
    for _, slot in ipairs(layout.harbor_east.free) do
      if slot.gateIndex == 1 and slot.park.z > 0 then slots[#slots + 1] = slot end
    end
    table.sort(slots, function(first, second)
      local firstZ, secondZ = math.abs(first.park.z), math.abs(second.park.z)
      if firstZ ~= secondZ then return firstZ < secondZ end
      return tostring(first.key) < tostring(second.key)
    end)
    assert.is_true(#slots >= 2)
    local aceSlot, victimSlot = slots[1], slots[2]
    assert.are.equal(6, aceSlot.park.z)
    assert.are.equal(18, victimSlot.park.z)
    local function boundaryGap(x, z)
      local best = math.huge
      for index = 1, #harbor.boundary do
        local a = harbor.boundary[index]
        local b = harbor.boundary[index % #harbor.boundary + 1]
        local gap = math.sqrt(seaMap.point_segment_distance_squared(x, z, a.x, a.z, b.x, b.z))
        if gap < best then best = gap end
      end
      return best
    end
    local function assertClear(name, from, to)
      for step = 0, 200 do
        local ratio = step / 200
        local x = from.x + (to.x - from.x) * ratio
        local z = from.z + (to.z - from.z) * ratio
        assert.is_false(geometry.in_harbor(scene, { x = x, y = 0, z = z }),
          name .. "_inside@" .. tostring(ratio))
        assert.is_true(boundaryGap(x, z) >= 4,
          name .. "_clearance@" .. tostring(boundaryGap(x, z)))
      end
    end
    local aceTarget, victimTarget = planner.GODLIKE_DUEL_ACE, planner.GODLIKE_DUEL_VICTIM
    assert.are.equal(1, #planner.duel_route(aceSlot, aceTarget))
    assert.are.equal(1, #planner.duel_route(victimSlot, victimTarget))
    assertClear("ace_park", aceSlot.park, aceTarget)
    assertClear("victim_park", victimSlot.park, victimTarget)
    assertClear("ace_exit", aceSlot.gateExit, aceTarget)
    assertClear("victim_exit", victimSlot.gateExit, victimTarget)
    local southSlot = { gateIndex = 2, gateExit = { x = 161.0147, z = -26.4853 } }
    local southRoutes = planner.duel_route(southSlot, victimTarget)
    assert.are.equal(3, #southRoutes)
    local from = southSlot.gateExit
    for _, point in ipairs(southRoutes) do
      assertClear("south_detour", from, point)
      from = point
    end
  end)

  it("十杀对局仅在双方到达远海射位后开打，并隔离东港其它攻击者", function()
    local planner = loadProbe()
    local ace = { key = "bot_ace", targetKey = "duel:ace", harborId = "harbor_east" }
    local victim = { key = "bot_victim", targetKey = "duel:victim", harborId = "harbor_east" }
    local aceTarget, victimTarget = planner.GODLIKE_DUEL_ACE, planner.GODLIKE_DUEL_VICTIM
    assert.is_false(planner.duel_stations_ready(ace, victim, { x = 0, z = 0 }, { x = 0, z = 0 }))
    assert.is_true(planner.duel_stations_ready(ace, victim,
      { x = aceTarget.x - 2.5, z = aceTarget.z }, { x = victimTarget.x, z = victimTarget.z + 3.5 }))
    victim.dead = true
    assert.is_false(planner.duel_stations_ready(ace, victim, aceTarget, victimTarget))
    victim.dead = nil
    victim.targetKey = "park:harbor_east:1:02"
    assert.is_false(planner.duel_stations_ready(ace, victim, aceTarget, victimTarget))
    local boats = {
      ace, victim,
      { key = "bot_001", harborId = "harbor_east" },
      { key = "bot_002", harborId = "harbor_west" },
      { key = "bot_r01", harborId = "harbor_east", reserve = true },
      { key = "bot_003", harborId = "harbor_east" },
    }
    local isolated = planner.duel_isolation_accounts(boats, ace.key, victim.key)
    assert.are.equal(2, #isolated)
    assert.are.equal("bot_001", isolated[1])
    assert.are.equal("bot_003", isolated[2])
  end)

  it("十杀对局复活在任意港口均从当前港内侧闸门出港并直达射位", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local obstacles = seaObstaclesModule.build(scene)
    local layout = planner.new_layout()
    local slot
    for _, candidate in ipairs(layout.harbor_east.free) do
      if candidate.gateIndex == 1 and candidate.park.z == 6 then slot = candidate break end
    end
    assert.is_not_nil(slot)
    local target = planner.GODLIKE_DUEL_VICTIM
    for _, harborId in ipairs(HARBOR_IDS) do
      local routes = planner.duel_depart_route(slot, harborId, target)
      assert.is_true(#routes >= 3)
      assert.are.equal(target.x, routes[#routes].x)
      assert.are.equal(target.z, routes[#routes].z)
      local exitPt = routes[2]
      assert.is_false(geometry.in_harbor(scene, { x = exitPt.x, y = 0, z = exitPt.z }),
        harborId .. "_exit_inside")
      local from = exitPt
      for index = 3, #routes do
        local to = routes[index]
        for step = 0, 200 do
          local ratio = step / 200
          local x = from.x + (to.x - from.x) * ratio
          local z = from.z + (to.z - from.z) * ratio
          assert.is_false(geometry.in_harbor(scene, { x = x, y = 0, z = z }),
            harborId .. "_crosses_harbor@" .. tostring(ratio))
          assert.is_false(seaObstaclesModule.in_any_island(obstacles, { x = x, z = z }, 3.0),
            harborId .. "_crosses_island@" .. tostring(ratio))
        end
        from = to
      end
    end
    local boat = {
      key = "bot_victim", duelRole = "victim", slot = slot, harborId = slot.harborId,
      gateIndex = slot.gateIndex, park = slot.park, targetKey = nil, routes = nil, wp = 1,
      arrived = false, refresh = 0, route = slot.layout.gateHolders,
    }
    planner.ensure_route(boat, { x = 0, y = 0, z = 187.5 }, 0, 1)
    assert.is_true(boat.meleeMoving)
    assert.is_true(#boat.routes >= 3)
    assert.are_not.equal(slot.gate.x, boat.routes[1].x)
    assert.are_not.equal(slot.gate.z, boat.routes[1].z)
  end)

  it("定向十杀补充：17 名角色射位站得住、火力链覆盖且不误伤旁观者", function()
    local planner = loadProbe()
    local targeted = planner.targeted
    local scene = seaMap.get_scene()
    local obstacles = seaObstaclesModule.build(scene)
    local roles = targeted.roles()
    assert.are.equal(17, #roles)
    assert.are.equal(17, targeted.ROBOT_TOTAL)
    assert.are.equal(1, targeted.AIM_COUNT)
    local counts = {}
    for _, item in ipairs(roles) do
      counts[item.role] = (counts[item.role] or 0) + 1
      local at = { x = item.station.x, y = 0, z = item.station.z }
      assert.is_false(geometry.in_harbor(scene, at), "role_in_harbor:" .. item.role)
      assert.is_false(seaObstaclesModule.in_any_island(obstacles, at, 3.0), "role_in_island:" .. item.role)
    end
    assert.are.equal(1, counts.ace)
    assert.are.equal(1, counts.victim)
    assert.are.equal(9, counts.prey_ace)
    assert.are.equal(5, counts.prey_victim)
    assert.are.equal(1, counts.helper_victim)
    local covered = {}
    for index = 3, 17 do
      local shooter = roles[index]
      local targetIndex = shooter.shooterTarget
      assert.is_true(targetIndex >= 2 and targetIndex <= 16, "shooter_target_out_of_range")
      assert.is_nil(covered[targetIndex], "duplicate_shooter_target:" .. tostring(targetIndex))
      covered[targetIndex] = true
      local target = roles[targetIndex]
      local dx, dz = target.station.x - shooter.station.x, target.station.z - shooter.station.z
      local distance = math.sqrt(dx * dx + dz * dz)
      assert.is_true(distance <= 24, "shooter_distance:" .. tostring(distance))
      assert.is_true(targeted.should_soften_fire(5410))
      assert.is_false(targeted.should_soften_fire(720))
    end
    for targetIndex = 2, 16 do
      assert.is_true(covered[targetIndex], "uncovered_target:" .. tostring(targetIndex))
    end
    local aceStation = roles[1].station
    assert.is_true(targeted.should_soften_fire(720.5))
    assert.is_false(targeted.should_soften_fire(720))
    local final = targeted.VICTIM_FINAL_STATION
    local finalGap = math.sqrt((final.x - aceStation.x) ^ 2 + (final.z - aceStation.z) ^ 2)
    assert.is_true(finalGap >= 14 and finalGap <= 24, "victim_final_gap:" .. tostring(finalGap))
    assert.is_false(seaObstaclesModule.in_any_island(obstacles, final, 3.0))
    local retreat = targeted.HELPER_RETREAT
    local retreatGap = math.sqrt((retreat.x - aceStation.x) ^ 2 + (retreat.z - aceStation.z) ^ 2)
    assert.is_true(retreatGap > 60, "helper_retreat_in_autoaim_range:" .. tostring(retreatGap))
    assert.is_false(geometry.in_harbor(scene, { x = retreat.x, y = 0, z = retreat.z }))
    local ship = shipStats.resolve({ growth = fullGrowth() })
    for index = 3, 17 do
      local shooter = roles[index]
      local target = roles[shooter.shooterTarget]
      local preview = assert(ballistics.project(ship, {
        position = { x = shooter.station.x, y = 0, z = shooter.station.z }, headingDeg = 0,
      }, { weapon = "cannon", aimMode = "drag", target = { x = target.station.x, y = 0, z = target.station.z } }, 0))
      assert.is_true(preview.requestedDistance <= preview.range, "shooter_out_of_range:" .. tostring(index))
    end
    local fianlPreview = assert(ballistics.project(ship, {
      position = { x = aceStation.x, y = 0, z = aceStation.z }, headingDeg = 0,
    }, { weapon = "cannon", aimMode = "drag", target = { x = final.x, y = 0, z = final.z } }, 0))
    assert.is_true(fianlPreview.requestedDistance <= fianlPreview.range)
    assert.are.equal("victim_kills", targeted.next_stage("soften", { allSoftened = true }))
    assert.are.equal("soften", targeted.next_stage("soften", { allSoftened = false }))
    assert.are.equal("ace_kills", targeted.next_stage("victim_kills", { victimKills = 5 }))
    assert.are.equal("victim_kills", targeted.next_stage("victim_kills", { victimKills = 4 }))
    assert.are.equal("transit", targeted.next_stage("ace_kills", { aceStreak = 10 }))
    assert.are.equal("ace_kills", targeted.next_stage("ace_kills", { aceStreak = 9 }))
    assert.are.equal("done", targeted.next_stage("transit", { transitDone = true }))
  end)

  it("定向十杀补充：东港泊位到各角色射位的直达/南侧绕行不穿港界和岛屿", function()
    local planner = loadProbe()
    local scene = seaMap.get_scene()
    local obstacles = seaObstaclesModule.build(scene)
    local layout = planner.new_layout()
    local roles = planner.targeted.roles()
    for index = 1, 17 do
      local slot = layout.harbor_east.free[index]
      local target = roles[index].station
      local routes = planner.duel_route(slot, target)
      assert.is_true(#routes >= 1)
      local from = slot.park
      for _, point in ipairs(routes) do
        for step = 0, 200 do
          local ratio = step / 200
          local sample = { x = from.x + (point.x - from.x) * ratio, z = from.z + (point.z - from.z) * ratio }
          assert.is_false(geometry.in_harbor(scene, { x = sample.x, y = 0, z = sample.z }),
            "targeted_route_crosses_harbor:" .. tostring(index) .. "@" .. tostring(ratio))
          assert.is_false(seaObstaclesModule.in_any_island(obstacles, sample, 3.0),
            "targeted_route_crosses_island:" .. tostring(index) .. "@" .. tostring(ratio))
        end
        from = point
      end
    end
  end)

  it("定向十杀补充：四港混合泊位错峰进近零接触并按时到达射位", function()
    local planner = loadProbe()
    local targeted = planner.targeted
    local scene = seaMap.get_scene()
    local stats = shipStats.resolve({ growth = fullGrowth() })
    local radius = constants.SHIP_COLLISION_RADIUS * (stats.scale or 1)
    local roles = targeted.roles()
    local layout = planner.new_layout()
    local boats, byKey = {}, {}
    local order = targeted.launch_order()
    local launched = {}
    assert.are.equal(17, #order)
    assert.are.equal(225, targeted.TARGET_CENTER.x)
    assert.are.equal(60, targeted.TARGET_CENTER.z)
    assert.is_true(targeted.TARGET_STAGING_HEADWAY > 0)
    for launchIndex, boatIndex in ipairs(order) do
      assert.is_nil(launched[boatIndex])
      launched[boatIndex] = true
      local delay = targeted.launch_delay(boatIndex)
      assert.is_near((launchIndex - 1) * targeted.TARGET_STAGING_HEADWAY, delay, 1e-9)
      if launchIndex > 1 then
        assert.is_true(delay > targeted.launch_delay(order[launchIndex - 1]))
      end
    end
    -- 实机 START 日志中的四港混合泊位分布与停车偏差。
    local observed = {
      { 1, "harbor_west", "harbor_west:1:01", -133.3, 6.4 },
      { 2, "harbor_east", "harbor_east:1:01", 133.3, 6.4 },
      { 3, "harbor_north", "harbor_north:1:01", -6.4, 133.3 },
      { 4, "harbor_south", "harbor_south:1:01", -6.4, -133.4 },
      { 5, "harbor_west", "harbor_west:2:01", -133.4, -6.4 },
      { 6, "harbor_east", "harbor_east:2:01", 133.4, -6.4 },
      { 7, "harbor_north", "harbor_north:2:01", 6.4, 133.4 },
      { 8, "harbor_south", "harbor_south:2:01", 6.4, -133.4 },
      { 9, "harbor_west", "harbor_west:1:02", -133.3, 18.3 },
      { 10, "harbor_east", "harbor_east:1:02", 133.4, 18.3 },
      { 11, "harbor_north", "harbor_north:1:02", -18.3, 133.3 },
      { 12, "harbor_south", "harbor_south:1:02", -18.3, -133.3 },
      { 13, "harbor_east", "harbor_east:2:02", 133.3, -18.3 },
      { 14, "harbor_north", "harbor_north:2:02", 18.3, 133.3 },
      { 15, "harbor_west", "harbor_west:2:02", -133.3, -18.3 },
      { 16, "harbor_east", "harbor_east:1:03", 133.4, 29.7 },
      { 17, "harbor_west", "harbor_west:1:03", -133.4, 29.8 },
    }
    local shore = {}
    for _, island in ipairs(scene.islands or {}) do
      shore[#shore + 1] = {
        kind = "circle", id = island.id, x = island.center.x, z = island.center.z,
        radius = island.radius or seaObstaclesModule.DEFAULT_ISLAND_RADIUS,
      }
    end
    for _, item in ipairs(scene.harbors or {}) do
      local minX, maxX, minZ, maxZ = math.huge, -math.huge, math.huge, -math.huge
      for _, point in ipairs(item.boundary) do
        minX, maxX = math.min(minX, point.x), math.max(maxX, point.x)
        minZ, maxZ = math.min(minZ, point.z), math.max(maxZ, point.z)
      end
      shore[#shore + 1] = { kind = "aabb", id = item.id, minX = minX, maxX = maxX, minZ = minZ, maxZ = maxZ }
    end
    local controller = shipControl.new({ seaBounds = scene.sea, shoreObstacles = shore })
    for _, item in ipairs(observed) do
      local index, harborId, slotKey, x, z = item[1], item[2], item[3], item[4], item[5]
      local boat = { key = "staging_" .. index, index = index, arrived = false, wp = 1, refresh = 0 }
      local slot = assert(planner.acquire(layout, boat, harborId))
      assert.are.equal(slotKey, slot.key)
      assert.are.equal(harborId, boat.harborId)
      boat.targetedStation = roles[index].station
      boats[index], byKey[boat.key] = boat, boat
      shipControl.register_ship(controller, {
        accountKey = boat.key, entryId = "entry:" .. index, voyageId = "voyage:" .. index,
        position = { x = x, y = 0, z = z }, radius = radius, baseSpeed = stats.speed,
      }, 0)
      boat.inputSeq = 0
    end
    local simNow, dt, readyAt = 0, 0.05, nil
    local function submit(boat, args)
      boat.inputSeq = boat.inputSeq + 1
      local ship = controller.shipsByAccount[boat.key]
      local payload = protocol.build_control_input({
        entryId = ship.entryId, voyageId = ship.voyageId, inputSeq = boat.inputSeq,
        dirX = args.dirX or 0, dirZ = args.dirZ or 0, throttle = args.throttle or 0,
        isStop = args.isStop == true,
      })
      local result = shipControl.submit_input(controller,
        { accountKey = boat.key, actorKind = constants.ACTOR_KINDS.LOCAL_BOT }, payload, simNow)
      return { accepted = result.accepted == true, reason = result.reason }
    end
    local runner = {
      submit_turn = function(_, key, dx, dz, throttle)
        return submit(byKey[key], { dirX = dx, dirZ = dz, throttle = throttle })
      end,
      submit_stop = function(_, key) return submit(byKey[key], { isStop = true }) end,
    }
    local function step_boat(boat, at)
      if boat.stationArrived then return true end
      local position = controller.shipsByAccount[boat.key].position
      if not boat.launched then
        if at + 1e-6 < targeted.launch_delay(boat.index) then return false end
        boat.routes = targeted.staging_routes(boat.harborId, position, boat.targetedStation, boat.index)
        assert.is_true(#boat.routes >= 2, "targeted_staging_routes_missing:" .. tostring(boat.index))
        boat.wp, boat.arrived, boat.meleeMoving = 1, false, true
        boat.targetKey = "staging:" .. tostring(boat.index)
        boat.arriveTolerance, boat.waypointTolerance = 1.5, 4.0
        boat.refresh = at
        boat.launched, boat.launchedAt = true, at
      end
      planner.step_boat(boat, position, at, runner, byKey)
      if boat.arrived then boat.stationArrived = true end
      return boat.stationArrived == true
    end
    while simNow < 150 and not readyAt do
      local done = true
      for _, boat in ipairs(boats) do
        if not step_boat(boat, simNow) then done = false end
      end
      if done then readyAt = simNow end
      local result = shipControl.step(controller, dt, simNow)
      for _, snapshot in ipairs(result.ships) do
        assert.is_false(snapshot.collidedShip, string.format("targeted_staging_ship_contact@%.2f %s %.1f,%.1f",
          simNow, tostring(snapshot.accountKey), snapshot.position.x, snapshot.position.z))
        assert.is_false(snapshot.collidedShore,
          "targeted_staging_shore_contact@" .. tostring(snapshot.accountKey) .. "@" .. tostring(simNow))
      end
      for first = 1, 16 do
        local a = controller.shipsByAccount[boats[first].key].position
        for second = first + 1, 17 do
          local b = controller.shipsByAccount[boats[second].key].position
          local gap = math.sqrt((a.x - b.x) ^ 2 + (a.z - b.z) ^ 2)
          assert.is_true(gap >= radius * 2 + 0.25,
            string.format("targeted_staging_clearance:%d-%.1f,%.1f %d-%.1f,%.1f@%.2f=%.3f",
              first, a.x, a.z, second, b.x, b.z, simNow, gap))
        end
      end
      simNow = simNow + dt
    end
    assert.is_not_nil(readyAt, "targeted_staging_timeout")
    assert.is_true(readyAt <= 120, "targeted_staging_slow:" .. tostring(readyAt))
    for index = 1, 17 do
      assert.is_true(boats[index].launchedAt + 1e-6 >= targeted.launch_delay(index),
        "targeted_staging_early:" .. tostring(index))
      assert.is_true(boats[index].stationArrived == true, "targeted_staging_pending:" .. tostring(index))
    end
  end)
end)
