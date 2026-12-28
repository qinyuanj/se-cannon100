local constants = require("common.core.constants")
local harbor_geometry = require("common.domain.harbor_geometry")
local sea_map = require("common.domain.sea_map")
local harbor_router = require("server.rules.harbor_router")

local HULL = constants.SHIP_HULL_SIZE
local HULL_RADIUS = math.sqrt((HULL.x / 2) ^ 2 + (HULL.z / 2) ^ 2)
local EXPECTED_SHIP_BUFFER = 0.2
local MIN_PAIR_DISTANCE = 2 * HULL_RADIUS + EXPECTED_SHIP_BUFFER
local EXPECTED_WALL_CLEARANCE = HULL_RADIUS + 0.5
local EXPECTED_GATE_CLEARANCE = HULL_RADIUS + 2.0

local function point_segment_distance(px, pz, a, b)
  local dx, dz = b.x - a.x, b.z - a.z
  local lenSq = dx * dx + dz * dz
  if lenSq <= 1e-12 then
    return math.sqrt((px - a.x) ^ 2 + (pz - a.z) ^ 2)
  end
  local t = math.max(0, math.min(1, ((px - a.x) * dx + (pz - a.z) * dz) / lenSq))
  local cx, cz = a.x + dx * t, a.z + dz * t
  return math.sqrt((px - cx) ^ 2 + (pz - cz) ^ 2)
end

local function assert_safe_in_harbor(harbor, position, wallClearance, gateClearance)
  assert.is_true(harbor_geometry.in_harbor(harbor, position))
  local vertices = harbor.boundary
  for index = 1, #vertices do
    local a = vertices[index]
    local b = vertices[index % #vertices + 1]
    local dist = point_segment_distance(position.x, position.z, a, b)
    assert.is_true(dist >= wallClearance - 1e-9, "距离港界过近：" .. tostring(dist))
  end
  for _, gate in ipairs(harbor.gates) do
    local dist = point_segment_distance(position.x, position.z, gate.a, gate.b)
    assert.is_true(dist >= gateClearance - 1e-9, "距离门线过近：" .. tostring(dist))
  end
end

local function assert_pairwise_separated(positions, minDistance)
  for i = 1, #positions do
    for j = i + 1, #positions do
      local dx = positions[i].x - positions[j].x
      local dz = positions[i].z - positions[j].z
      local dist = math.sqrt(dx * dx + dz * dz)
      assert.is_true(dist >= minDistance - 1e-9,
        string.format("泊位 %d 与 %d 重叠：%.4f < %.4f", i, j, dist, minDistance))
    end
  end
end

describe("M3 四港均衡分流与港内多边形安全泊位", function()
  it("单港安全水域无重叠泊位容量 >= 25，全数在港内并避开岩岸与四门缓冲", function()
    local scene = sea_map.get_scene()
    for _, harbor in ipairs(scene.harbors) do
      local slots = harbor_router.compute_safe_berths(harbor)
      assert.is_true(#slots >= 25, harbor.id .. " 容量不足 25：" .. tostring(#slots))
      for _, slot in ipairs(slots) do
        assert_safe_in_harbor(harbor, slot, EXPECTED_WALL_CLEARANCE, EXPECTED_GATE_CLEARANCE)
      end
      assert_pairwise_separated(slots, MIN_PAIR_DISTANCE)
    end
  end)

  it("空港同时申请 100 艘初始舰时均衡分流为北/南/西/东各 25 艘且全部无重叠", function()
    local scene = sea_map.get_scene()
    local router = harbor_router.new(scene)

    local byDir = { north = {}, south = {}, west = {}, east = {} }
    for index = 1, 100 do
      local result = harbor_router.reserve(router, {
        accountKey = "p_" .. tostring(index),
        voyageId = "v_" .. tostring(index),
        nowSeconds = index,
      })
      assert.are.equal("reserved", result.status)
      local rec = result.reservation
      local dir = rec.harborDir
      byDir[dir][#byDir[dir] + 1] = rec.position
      local harbor = scene.harborByDir[dir]
      assert_safe_in_harbor(harbor, rec.position, EXPECTED_WALL_CLEARANCE, EXPECTED_GATE_CLEARANCE)
    end

    assert.are.equal(25, #byDir.north)
    assert.are.equal(25, #byDir.south)
    assert.are.equal(25, #byDir.west)
    assert.are.equal(25, #byDir.east)

    for _, dir in ipairs({ "north", "south", "west", "east" }) do
      assert_pairwise_separated(byDir[dir], MIN_PAIR_DISTANCE)
    end

    local loads = harbor_router.get_harbor_loads(router)
    for _, dir in ipairs({ "north", "south", "west", "east" }) do
      assert.are.equal(0, loads[dir].occupied)
      assert.are.equal(25, loads[dir].reserved)
      assert.are.equal(25, loads[dir].total)
      assert.is_true(loads[dir].capacity >= 25)
    end
  end)

  it("支持预留转占用、陈旧出船号保护、失败立即释放、港内移位避让与离港腾位", function()
    local scene = sea_map.get_scene()
    local router = harbor_router.new(scene)

    local r1 = harbor_router.reserve(router, {
      accountKey = "u1",
      voyageId = "v1",
      headingDeg = 45,
      nowSeconds = 10,
    })
    assert.are.equal("reserved", r1.status)
    assert.are.equal("north", r1.reservation.harborDir)
    assert.are.equal(45, r1.reservation.headingDeg)

    -- 同 voyageId 幂等重试不重复占两个泊位
    local dup = harbor_router.reserve(router, { accountKey = "u1", voyageId = "v1", nowSeconds = 11 })
    assert.is_true(dup.reused)
    assert.are.equal(1, harbor_router.get_harbor_loads(router).north.reserved)

    -- 陈旧 voyageId 不能确认占用或误释放
    local staleConfirm = harbor_router.confirm_spawn(router, "u1", "v_old", 12)
    assert.are.equal("ignored", staleConfirm.status)
    local staleRelease = harbor_router.release(router, "u1", "v_old")
    assert.are.equal("ignored", staleRelease.status)
    assert.are.equal(1, harbor_router.get_harbor_loads(router).north.reserved)

    -- 确认建船成功：reserved -> occupied
    local confirmed = harbor_router.confirm_spawn(router, "u1", "v1", 15)
    assert.are.equal("occupied", confirmed.status)
    assert.are.equal(15, confirmed.record.spawnedAt)
    local loads = harbor_router.get_harbor_loads(router)
    assert.are.equal(1, loads.north.occupied)
    assert.are.equal(0, loads.north.reserved)

    -- 再占南/西/东各 1 艘后，u1 驶离北港应释放北港负载，下一艘优先回到北港
    for index, key in ipairs({ "u2", "u3", "u4" }) do
      local res = harbor_router.reserve(router, { accountKey = key, voyageId = "v_" .. key, nowSeconds = 20 + index })
      assert.are.equal("reserved", res.status)
    end
    local afterFour = harbor_router.get_harbor_loads(router)
    assert.are.equal(1, afterFour.north.total)
    assert.are.equal(1, afterFour.south.total)
    assert.are.equal(1, afterFour.west.total)
    assert.are.equal(1, afterFour.east.total)

    -- u1 仍在北港内移动时继续占用北港
    local movedIn = harbor_router.update_ship_position(router, "u1", { x = 5, y = 0, z = 187.5 }, 90)
    assert.are.equal("in_harbor", movedIn.status)
    assert.are.equal(1, harbor_router.get_harbor_loads(router).north.occupied)

    -- u1 驶出北港边界后立即腾空北港负载
    local sailedOut = harbor_router.update_ship_position(router, "u1", { x = 0, y = 0, z = 140 }, 180)
    assert.are.equal("left_harbor", sailedOut.status)
    assert.are.equal(0, harbor_router.get_harbor_loads(router).north.total)

    -- 新申请应优先落入负载为 0 的北港
    local r5 = harbor_router.reserve(router, { accountKey = "u5", voyageId = "v5", nowSeconds = 30 })
    assert.are.equal("reserved", r5.status)
    assert.are.equal("north", r5.reservation.harborDir)

    -- 建船失败立即释放预留
    local failed = harbor_router.release(router, "u5", "v5")
    assert.are.equal("released", failed.status)
    assert.are.equal(0, harbor_router.get_harbor_loads(router).north.total)
    assert.is_nil(harbor_router.get_assignment(router, "u5"))
  end)

  it("单港堵塞时跳过堵塞港并在其余三港均衡轮换，解堵后自然恢复", function()
    local scene = sea_map.get_scene()
    local router = harbor_router.new(scene)
    local northSlots = harbor_router.compute_safe_berths(scene.harborByDir.north)

    -- 用外部实船堵满北港全部安全泊位
    local blockers = {}
    for index, slot in ipairs(northSlots) do
      blockers[index] = { id = "block_" .. tostring(index), position = slot, radius = HULL_RADIUS }
    end
    harbor_router.set_harbor_blockers(router, "north", blockers)

    local dirs = {}
    for index = 1, 9 do
      local res = harbor_router.reserve(router, {
        accountKey = "s_" .. tostring(index),
        voyageId = "vs_" .. tostring(index),
        nowSeconds = index,
      })
      assert.are.equal("reserved", res.status)
      dirs[index] = res.reservation.harborDir
    end
    assert.are.same({ "south", "west", "east", "south", "west", "east", "south", "west", "east" }, dirs)
    assert.are.equal(0, harbor_router.get_harbor_loads(router).north.total)

    -- 清除北港堵塞后，因北港负载 0 最小，接下来 3 艘应优先落北港直到与其他三港持平
    harbor_router.set_harbor_blockers(router, "north", {})
    for index = 10, 12 do
      local res = harbor_router.reserve(router, {
        accountKey = "s_" .. tostring(index),
        voyageId = "vs_" .. tostring(index),
        nowSeconds = index,
      })
      assert.are.equal("reserved", res.status)
      assert.are.equal("north", res.reservation.harborDir)
    end
    local loads = harbor_router.get_harbor_loads(router)
    assert.are.equal(3, loads.north.total)
    assert.are.equal(3, loads.south.total)
    assert.are.equal(3, loads.west.total)
    assert.are.equal(3, loads.east.total)
  end)

  it("四港全满时按到达顺序排队，释放空位或解堵后严格按 FIFO 出队补位", function()
    local scene = sea_map.get_scene()
    local router = harbor_router.new(scene)
    local loads = harbor_router.get_harbor_loads(router)
    local totalCapacity = loads.north.capacity + loads.south.capacity + loads.west.capacity + loads.east.capacity
    assert.is_true(totalCapacity >= 100)

    -- 填满全部四港容量
    for index = 1, totalCapacity do
      local res = harbor_router.reserve(router, {
        accountKey = "full_" .. tostring(index),
        voyageId = "vf_" .. tostring(index),
        nowSeconds = index,
      })
      assert.are.equal("reserved", res.status)
    end

    -- 后续 4 艘按到达顺序进入等待队列
    local q1 = harbor_router.reserve(router, { accountKey = "wait_1", voyageId = "vw_1", nowSeconds = 500 })
    local q2 = harbor_router.reserve(router, { accountKey = "wait_2", voyageId = "vw_2", nowSeconds = 501 })
    local q3 = harbor_router.reserve(router, { accountKey = "wait_3", voyageId = "vw_3", nowSeconds = 502 })
    local q4 = harbor_router.reserve(router, { accountKey = "wait_4", voyageId = "vw_4", nowSeconds = 503 })

    assert.are.equal("queued", q1.status)
    assert.are.equal(1, q1.queuePosition)
    assert.are.equal("queued", q2.status)
    assert.are.equal(2, q2.queuePosition)
    assert.are.equal("queued", q3.status)
    assert.are.equal(3, q3.queuePosition)
    assert.are.equal("queued", q4.status)
    assert.are.equal(4, q4.queuePosition)

    -- wait_1 结算复活更新出船号，仍保留队首顺序
    local revived = harbor_router.reserve(router, { accountKey = "wait_1", voyageId = "vw_1_revive", nowSeconds = 504 })
    assert.are.equal("queued", revived.status)
    assert.are.equal(1, revived.queuePosition)
    assert.is_true(revived.reused)

    -- wait_2 中途取消离场，队列剩余 wait_1 -> wait_3 -> wait_4
    local canceled = harbor_router.release(router, "wait_2", "vw_2")
    assert.are.equal("dequeued", canceled.status)
    local queue = harbor_router.get_wait_queue(router)
    assert.are.equal(3, #queue)
    assert.are.equal("wait_1", queue[1].accountKey)
    assert.are.equal("vw_1_revive", queue[1].voyageId)
    assert.are.equal("wait_3", queue[2].accountKey)
    assert.are.equal("wait_4", queue[3].accountKey)

    -- 释放 1 个空位：队首 wait_1 沿用新出船号自动出队获得泊位
    local rel1 = harbor_router.release(router, "full_1", "vf_1")
    assert.are.equal("released", rel1.status)
    assert.are.equal(1, #rel1.promoted)
    assert.are.equal("wait_1", rel1.promoted[1].accountKey)
    assert.are.equal("vw_1_revive", rel1.promoted[1].voyageId)
    assert.are.equal("reserved", rel1.promoted[1].status)
    assert.are.equal("wait_1", harbor_router.get_assignment(router, "wait_1").accountKey)

    -- 再释放 2 个空位：依次出队 wait_3 与 wait_4
    local rel2 = harbor_router.release(router, "full_2", "vf_2")
    assert.are.equal(1, #rel2.promoted)
    assert.are.equal("wait_3", rel2.promoted[1].accountKey)

    local rel3 = harbor_router.release(router, "full_3", "vf_3")
    assert.are.equal(1, #rel3.promoted)
    assert.are.equal("wait_4", rel3.promoted[1].accountKey)
    assert.are.equal(0, #harbor_router.get_wait_queue(router))
  end)

  it("支持港内移位避让、解堵自动按序出队及兼容 M1 单港场景扩容至 >=25 泊位", function()
    local m1Scene = require("common.domain.scene_config").get_scene()
    local singleRouter = harbor_router.new(m1Scene)
    local slots = harbor_router.compute_safe_berths(m1Scene.harbor)
    assert.is_true(#slots >= 25)

    local first = harbor_router.reserve(singleRouter, { accountKey = "m1_a", voyageId = "va", nowSeconds = 1 })
    assert.are.equal("reserved", first.status)
    harbor_router.confirm_spawn(singleRouter, "m1_a", "va", 2)

    -- 实船移动到第二个候选泊位上，新船应自动避开该实时位置
    local movedTarget = slots[2]
    harbor_router.update_ship_position(singleRouter, "m1_a", movedTarget, 30)
    local second = harbor_router.reserve(singleRouter, { accountKey = "m1_b", voyageId = "vb", nowSeconds = 3 })
    assert.are.equal("reserved", second.status)
    local dx = second.reservation.position.x - movedTarget.x
    local dz = second.reservation.position.z - movedTarget.z
    assert.is_true(math.sqrt(dx * dx + dz * dz) >= MIN_PAIR_DISTANCE - 1e-9)

    -- 用外部障碍堵满剩余泊位后，新请求入队；解堵立即按 FIFO 自动补位
    local blockers = {}
    for index = 3, #slots do
      blockers[#blockers + 1] = { id = "blk_" .. tostring(index), position = slots[index], radius = HULL_RADIUS }
    end
    harbor_router.set_harbor_blockers(singleRouter, "east", blockers)
    local q1 = harbor_router.reserve(singleRouter, { accountKey = "m1_q1", voyageId = "vq1", nowSeconds = 4 })
    local q2 = harbor_router.reserve(singleRouter, { accountKey = "m1_q2", voyageId = "vq2", nowSeconds = 5 })
    assert.are.equal("queued", q1.status)
    assert.are.equal("queued", q2.status)

    local promoted = harbor_router.set_harbor_blockers(singleRouter, "east", {})
    assert.are.equal(2, #promoted)
    assert.are.equal("m1_q1", promoted[1].accountKey)
    assert.are.equal("m1_q2", promoted[2].accountKey)
    assert.are.equal(0, #harbor_router.get_wait_queue(singleRouter))
  end)

  it("已出船在港内移离原出生泊位后释放旧泊位，且排队更新出船号时同步刷新尺寸与朝向", function()
    local m1Scene = require("common.domain.scene_config").get_scene()
    local singleRouter = harbor_router.new(m1Scene)
    local slots = harbor_router.compute_safe_berths(m1Scene.harbor)

    -- 仅保留 slots[1] 与 slots[2] 两个可用泊位，其余用障碍堵住
    local blockers = {}
    for index = 3, #slots do
      blockers[#blockers + 1] = { id = "blk_" .. tostring(index), position = slots[index], radius = HULL_RADIUS }
    end
    harbor_router.set_harbor_blockers(singleRouter, "east", blockers)

    -- s1 拿到 slots[1] 并确认出船，然后驶移至 slots[2]
    local r1 = harbor_router.reserve(singleRouter, { accountKey = "s1", voyageId = "v1", nowSeconds = 1 })
    assert.are.equal("reserved", r1.status)
    assert.are.same(slots[1], r1.reservation.position)
    harbor_router.confirm_spawn(singleRouter, "s1", "v1", 2)
    local moved = harbor_router.update_ship_position(singleRouter, "s1", slots[2], 90)
    assert.are.equal("in_harbor", moved.status)

    -- s1 已在港内移离 slots[1]，新船 s2 应当可以复用 slots[1]，而非被旧 berthPosition 锁死
    local r2 = harbor_router.reserve(singleRouter, { accountKey = "s2", voyageId = "v2", nowSeconds = 3 })
    assert.are.equal("reserved", r2.status)
    assert.are.same(slots[1], r2.reservation.position)

    -- 此时两个泊位全满，s3 入队后以新 voyageId 刷新 scale/headingDeg/hullSize
    local q3 = harbor_router.reserve(singleRouter, {
      accountKey = "s3",
      voyageId = "v3_old",
      headingDeg = 15,
      scale = 1.0,
      nowSeconds = 4,
    })
    assert.are.equal("queued", q3.status)
    local updated = harbor_router.reserve(singleRouter, {
      accountKey = "s3",
      voyageId = "v3_new",
      headingDeg = 135,
      scale = 1.145,
      hullSize = { x = 4.0, y = 2.0, z = 6.0 },
      nowSeconds = 5,
    })
    assert.are.equal("queued", updated.status)
    assert.is_true(updated.reused)
    local queueSnap = harbor_router.get_wait_queue(singleRouter)
    assert.are.equal("v3_new", queueSnap[1].voyageId)
    assert.are.equal(135, queueSnap[1].headingDeg)
    assert.is_near(1.145, queueSnap[1].scale, 1e-9)

    -- 解除障碍并释放 s2，s3 出队后应按更新后的尺寸和朝向落位
    harbor_router.set_harbor_blockers(singleRouter, "east", {})
    local s3Assign = harbor_router.get_assignment(singleRouter, "s3")
    assert.is_not_nil(s3Assign)
    assert.are.equal("v3_new", s3Assign.voyageId)
    assert.are.equal(135, s3Assign.headingDeg)
    local expectedRadius = math.sqrt((2.0 * 1.145) ^ 2 + (3.0 * 1.145) ^ 2)
    assert.is_near(expectedRadius, s3Assign.hullRadius, 1e-9)
  end)

  it("支持十杀超神缩放（scale = 1.5^(1/3)）泊位安全边界与双船防重叠约束", function()
    local bounty_rules = require("common.domain.bounty_rules")
    local scene = sea_map.get_scene()
    local router = harbor_router.new(scene)
    local godlikeScale = bounty_rules.GODLIKE_AXIS_SCALE
    local godlikeRadius = HULL_RADIUS * godlikeScale
    local godlikeWallClearance = godlikeRadius + harbor_router.SHORE_BUFFER_METERS
    local godlikeGateClearance = godlikeRadius + harbor_router.GATE_BUFFER_METERS
    local godlikeMinPair = 2 * godlikeRadius + harbor_router.SHIP_BUFFER

    local byDir = { north = {}, south = {}, west = {}, east = {} }
    for index = 1, 20 do
      local res = harbor_router.reserve(router, {
        accountKey = "god_" .. tostring(index),
        voyageId = "vg_" .. tostring(index),
        scale = godlikeScale,
        headingDeg = (index * 37) % 360,
        nowSeconds = index,
      })
      assert.are.equal("reserved", res.status)
      local rec = res.reservation
      assert.is_near(godlikeRadius, rec.hullRadius, 1e-9)
      local harbor = scene.harborByDir[rec.harborDir]
      assert_safe_in_harbor(harbor, rec.position, godlikeWallClearance, godlikeGateClearance)
      byDir[rec.harborDir][#byDir[rec.harborDir] + 1] = rec.position
    end

    for _, dir in ipairs({ "north", "south", "west", "east" }) do
      assert.are.equal(5, #byDir[dir])
      assert_pairwise_separated(byDir[dir], godlikeMinPair)
    end
  end)
end)
