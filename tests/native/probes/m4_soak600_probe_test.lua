-- tools/e2e/m4_soak600_probe.lua 的离线航线与集结回归：使用真实 sea_map、ship_control 与 ram 规则。
local constants = require("common.core.constants")
local protocol = require("common.protocol.protocol")
local seaMap = require("common.domain.sea_map")
local geometry = require("server.rules.combat_geometry")
local ram = require("server.rules.ram")
local shipControl = require("server.rules.ship_control")
local seaObstaclesModule = require("server.rules.sea_obstacles")

local HARBOR_IDS = { "harbor_north", "harbor_south", "harbor_west", "harbor_east" }
local DT = 0.1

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
end)
