local combat_view = require("client.rules.combat_view")
local salvo_replay = require("client.rules.salvo_replay")
local ballistics = require("common.domain.ballistics")
local scene_config = require("common.domain.scene_config")
local migrated_manifest = require("common.assets.migrated_manifest")

local function make_salvo(id, inFlight, firedAt)
  return {
    kind = "salvo", id = id or "salvo:1", voyageId = "voyage:1",
    firedAt = firedAt or 5, duration = 1.25, weapon = "cannon",
    ammo = "grape", side = "right", hullTier = 1, scale = 1, shipHeadingDeg = 0,
    origin = { x = 10, y = 0.4, z = 20 }, target = { x = 10, y = 0, z = 45 },
    inFlight = inFlight or { 1, 2, 3 }, radius = 3,
  }
end

local function action_types(actions)
  local result = {}
  for _, action in ipairs(actions) do
    result[#result + 1] = action.type .. ":" .. tostring(action.index or action.type)
  end
  return result
end

describe("战斗 HUD 纯视图与预览", function()
  it("五弹位按 2,1,3,4,5 排列，默认霰弹 1 在第二格，缺省已购仅 1", function()
    local view = combat_view.build({ combat = { hp = 450, maxHp = 500 } }, 10)
    assert.are.equal(2, view.slots[1].ammoId)
    assert.are.equal(1, view.slots[2].ammoId)
    assert.are.equal(3, view.slots[3].ammoId)
    assert.are.equal(4, view.slots[4].ammoId)
    assert.are.equal(5, view.slots[5].ammoId)
    assert.is_true(view.slots[1].locked)
    assert.is_true(view.slots[2].selected)
    assert.is_false(view.slots[2].locked)
    assert.are.equal(0.9, view.hpRatio)

    local custom = combat_view.build({ combat = { ownedAmmo = { 1, 2, 4 }, ammoId = 4 } }, 10)
    assert.is_false(custom.slots[1].locked)
    assert.is_false(custom.slots[2].locked)
    assert.is_true(custom.slots[3].locked)
    assert.is_true(custom.slots[4].selected)
    assert.is_false(custom.slots[5].owned)
  end)

  it("冷却与港内状态不拦截发射，锁定弹位返回 ammo_locked", function()
    local snapshot = {
      combat = { ownedAmmo = { 1 }, ammoId = 2, cooldowns = { cannon = 20 }, sealedUntil = 16 },
      shipPosition = scene_config.get_scene().harbor.center,
    }
    local view = combat_view.build(snapshot, 12, {}, scene_config.get_scene())
    assert.is_true(view.inHarbor)
    assert.is_true(view.sealed)
    assert.are.equal(8, view.cannonCooldown)
    local ok, reason = combat_view.can_use_weapon("cannon", snapshot)
    assert.is_false(ok)
    assert.are.equal("ammo_locked", reason)

    snapshot.combat.ownedAmmo = { 1, 2 }
    assert.is_true(combat_view.can_use_weapon("cannon", snapshot))
    assert.is_true(combat_view.can_use_weapon("torpedo", snapshot))
    assert.are.equal("弹位未解锁", combat_view.reason_text("ammo_locked", nil, 12))
    assert.are.equal("冲刺冷却中 5.0 秒", combat_view.reason_text("cooldown", 17, 12, "sprint"))
  end)

  it("sprintUntil 与 cooldowns.sprint 均以服务时钟判定生效与冷却", function()
    local snapshot = { combat = { cooldowns = { sprint = 40 }, sprintUntil = 15 } }
    local view = combat_view.build(snapshot, 10)
    assert.is_true(view.sprintActive)
    assert.are.equal(5, view.sprintRemaining)
    assert.are.equal(30, view.sprintCooldown)
    local later = combat_view.build(snapshot, 16)
    assert.is_false(later.sprintActive)
    assert.are.equal(24, later.sprintCooldown)
  end)

  it("高阶玩家重进后火炮与鱼雷装填圈使用整条技能链", function()
    local view = combat_view.build({ combat = {
      growth = { level = 9, skills = { 10, 19, 20, 21, 22, 6, 7, 8, 9 } },
    } }, 10)
    assert.are.equal(2, view.cannonTotal)
    assert.are.equal(6, view.torpedoTotal)
  end)

  it("左右拖动选对应舷侧挂点，落点贴合海平面，intent.target 保留岛面高度且不篡改 ammo", function()
    local pose = { position = { x = 50, y = 0, z = 50 }, headingDeg = 0 }
    local right = combat_view.project_aim(pose, {
      weapon = "cannon", aimMode = "drag", direction = { x = 1, z = 0 }, rangeFraction = 1,
    }, { ammoId = 1 }, 10, 0)
    assert.is_not_nil(right)
    assert.are.equal("right", right.salvo.side)
    assert.is_true(right.origin.x > 50)
    assert.are.equal(0, right.surfaceTarget.y)
    assert.are.equal("grape", right.salvo.ammo)

    local left = combat_view.project_aim(pose, {
      weapon = "cannon", aimMode = "drag", direction = { x = -1, z = 0 }, rangeFraction = 0.5,
    }, { ammoId = 2 }, 10, 0)
    assert.are.equal("left", left.salvo.side)
    assert.is_true(left.origin.x < 50)
    assert.are.equal("solid", left.salvo.ammo)

    local chest = combat_view.project_aim({ position = { x = 150, y = 0, z = 140 }, headingDeg = 0 }, {
      weapon = "cannon", aimMode = "tap", target = { x = 150, y = 1.2, z = 150 },
    }, { ammoId = 1 }, 10, 0)
    assert.are.equal(150, chest.target.x)
    assert.are.equal(1.2, chest.target.y)
    assert.are.equal(1.2, chest.surfaceTarget.y)
  end)
end)

describe("齐射回放状态机", function()
  it("船体表现放大后，普通船与皮肤船的离膛火光和炮列间距对齐放大后的挂点", function()
    local manifest = migrated_manifest
    local visual = migrated_manifest.SHIP_VISUAL_SCALE
    local spacing = 0.547
    local base = manifest.get_entry("ship_lv1").calibration.muzzleOffset

    local replay = salvo_replay.new()
    local actions = replay:observe_salvo(make_salvo("scaled-base", { 1, 2, 3 }, 5), 5, false, nil)
    local muzzle
    for _, action in ipairs(actions) do
      if action.type == "muzzle" then muzzle = action end
    end
    assert.is_not_nil(muzzle)
    assert.is_near(10 + base.x * (visual - 1), muzzle.position.x, 1e-9)
    assert.is_near(0.4 + base.y * (visual - 1), muzzle.position.y, 1e-9)
    assert.is_near(20 + spacing * (visual - 1), muzzle.position.z, 1e-9)
    local first, second
    for _, action in ipairs(actions) do
      if action.type == "spawn_projectile" and action.index == 1 then first = action.position end
      if action.type == "spawn_projectile" and action.index == 2 then second = action.position end
    end
    assert.is_near(muzzle.position.z, first.z, 1e-9)
    assert.is_near(spacing * visual, first.z - second.z, 1e-9)

    local skin = manifest.get_entry("skin_01").calibration.muzzleOffset
    local skinReplay = salvo_replay.new()
    local skinActions = skinReplay:observe_salvo(make_salvo("scaled-skin", { 1 }, 5), 5, false, "skin_01")
    local skinMuzzle
    for _, action in ipairs(skinActions) do
      if action.type == "muzzle" then skinMuzzle = action end
    end
    assert.is_not_nil(skinMuzzle)
    assert.is_near(10 + (math.abs(skin.x) * visual - base.x), skinMuzzle.position.x, 1e-9)
    assert.is_near(0.4 + (skin.y * visual - base.y), skinMuzzle.position.y, 1e-9)
    assert.is_near(20 + (skin.z * visual - base.z) + spacing * (visual - 1), skinMuzzle.position.z, 1e-9)
  end)

  it("简化回退保持权威炮口与炮列间距，不叠乘船体基础倍率", function()
    local replay = salvo_replay.new()
    local salvo = make_salvo("simplified", { 1, 2, 3 }, 5)
    local actions = replay:observe_salvo(salvo, 5, false, { forceSimplified = true })
    local muzzle, first, second
    for _, action in ipairs(actions) do
      if action.type == "muzzle" then muzzle = action end
      if action.type == "spawn_projectile" and action.index == 1 then first = action.position end
      if action.type == "spawn_projectile" and action.index == 2 then second = action.position end
    end
    assert.is_near(10, muzzle.position.x, 1e-9)
    assert.is_near(0.4, muzzle.position.y, 1e-9)
    assert.is_near(20, muzzle.position.z, 1e-9)
    assert.is_near(20, first.z, 1e-9)
    assert.is_near(0.547, first.z - second.z, 1e-9)
    local skinned = make_salvo("simplified-skin", { 1, 2 }, 5)
    local skinActions = replay:observe_salvo(skinned, 5, false, { skin = "skin_01", forceSimplified = true })
    local skinMuzzle
    for _, action in ipairs(skinActions) do
      if action.type == "muzzle" then skinMuzzle = action end
    end
    assert.is_near(10, skinMuzzle.position.x, 1e-9)
    assert.is_near(0.4, skinMuzzle.position.y, 1e-9)
    assert.is_near(20, skinMuzzle.position.z, 1e-9)
  end)

  it("刷新来源船外观会同步已在途齐射的炮口与炮列倍率", function()
    local replay = salvo_replay.new()
    local salvo = make_salvo("live", { 1, 2 }, 5)
    replay:reconcile_area({ [salvo.id] = salvo }, 5, { ["voyage:1"] = { forceSimplified = false } })
    local live = replay.entries.live.salvo
    local visual = migrated_manifest.SHIP_VISUAL_SCALE
    assert.is_near(visual, live.muzzleVisualScale, 1e-9)
    assert.is_not_nil(live.launchShift)

    replay:refresh_ship_appearance("voyage:1", { forceSimplified = true })
    assert.is_near(1, live.muzzleVisualScale, 1e-9)
    assert.is_nil(live.launchShift)

    replay:refresh_ship_appearance("voyage:1", { skin = "skin_01", forceSimplified = false })
    assert.is_near(visual, live.muzzleVisualScale, 1e-9)
    assert.is_not_nil(live.launchShift)
  end)

  it("0.5 秒后进入视野只按原序号补现 inFlight，约在 40% 位置且无炮口火光", function()
    local replay = salvo_replay.new()
    local salvo = make_salvo("late", { 2, 3 }, 5)
    local actions = replay:reconcile_area({ [salvo.id] = salvo }, 5.5)
    local spawned = {}
    for _, action in ipairs(actions) do
      assert.are_not.equal("muzzle", action.type)
      if action.type == "spawn_projectile" then
        spawned[#spawned + 1] = action
        assert.is_near(0.4, action.progress, 1e-6)
        local expected = ballistics.sample(salvo, action.index, 5.5)
        assert.is_near(expected.x, action.position.x, 1e-6)
        assert.is_near(expected.z, action.position.z, 1e-6)
      end
    end
    assert.are.equal(2, #spawned)
    assert.are.equal(2, spawned[1].index)
    assert.are.equal(3, spawned[2].index)
    assert.are.equal(2, replay:count_active())
  end)

  it("部分终止与命中不补发已结束弹，重复命中不再产生爆炸与伤害事件", function()
    local replay = salvo_replay.new()
    local salvo = make_salvo("s", { 1, 2, 3 }, 5)
    replay:reconcile_area({ [salvo.id] = salvo }, 5.05)

    local partial = make_salvo("s", { 2, 3 }, 5)
    local removed = replay:reconcile_area({ [partial.id] = partial }, 5.2)
    assert.are.same({ "remove_projectile:1" }, action_types(removed))

    local hit = { salvoId = "s", shotIndex = 1, position = { x = 10, y = 1, z = 30 }, targetVoyageId = "enemy", hp = 420 }
    local first, firstDuplicate = replay:impact(hit, 5.3)
    assert.are.same({ "impact:impact", "damage_feedback:damage_feedback" }, action_types(first))
    assert.is_false(firstDuplicate)
    local duplicateActions, duplicate = replay:impact(hit, 5.31)
    assert.are.equal(0, #duplicateActions)
    assert.is_true(duplicate)

    local otherTarget, otherDuplicate = replay:impact(
      { salvoId = "s", shotIndex = 1, position = hit.position, targetVoyageId = "splash", hp = 300 },
      5.32
    )
    assert.are.same({ "damage_feedback:damage_feedback" }, action_types(otherTarget))
    assert.is_false(otherDuplicate)

    -- 即便旧包又带原 inFlight，已结束序号也不会复活。
    local stale = replay:reconcile_area({ [salvo.id] = make_salvo("s", { 1, 2, 3 }, 5) }, 5.4)
    assert.are.same({}, action_types(stale))
    local staleOnly = replay:reconcile_area({ [salvo.id] = make_salvo("s", { 1, 3 }, 5) }, 5.5)
    assert.are.same({ "remove_projectile:2" }, action_types(staleOnly))
    assert.are.equal(1, replay:count_active())
  end)

  it("高密度交火挤出命中缓存后，重复区域包仍只保留未终止弹，原地更新和到期各移除一次", function()
    local replay = salvo_replay.new()
    local salvo = make_salvo("busy")
    local objects = { busy = salvo }
    replay:reconcile_area(objects, 5)
    replay:impact({ salvoId = "busy", shotIndex = 2 }, 5.1)
    for index = 1, 4096 do
      replay:impact({ salvoId = "other" .. index, shotIndex = 1 }, 5.2)
    end
    assert.are.same({}, replay:reconcile_area(objects, 5.3))
    assert.are.equal(2, replay:count_active())
    salvo.inFlight[1] = 3
    salvo.inFlight[2], salvo.inFlight[3] = nil, nil
    assert.are.same({ "remove_projectile:1" }, action_types(replay:reconcile_area(objects, 5.4)))
    assert.are.same({ "remove_projectile:3" }, action_types(replay:reconcile_area(objects, 6.25)))
    assert.are.same({}, replay:tick(6.25))
    assert.are.equal(0, replay:count_active())
  end)

  it("先见在飞 2、3 后，晚到的个人旧回执不复活已结束的 1", function()
    local replay = salvo_replay.new()
    local area = make_salvo("late-receipt", { 2, 3 }, 5)
    local first = replay:reconcile_area({ [area.id] = area }, 5.5)
    assert.are.same({ "spawn_projectile:2", "spawn_projectile:3" }, action_types(first))

    local receipt = replay:observe_salvo(make_salvo("late-receipt", { 1, 2, 3 }, 5), 5.6, false)
    assert.are.same({}, action_types(receipt))
    assert.are.equal(2, replay:count_active())
  end)

  it("首个区域包只剩首弹时，旧回执不能补回高序号弹", function()
    local replay = salvo_replay.new()
    local partial = make_salvo("only-first", { 1 }, 5)
    replay:reconcile_area({ [partial.id] = partial }, 5.5)
    local actions = replay:observe_salvo(make_salvo("only-first", { 1, 2, 3 }, 5), 5.6, false)
    assert.are.same({}, actions)
    assert.are.equal(1, replay:count_active())
  end)

  it("同一阵亡只播一次沉船，清场后可以重新播放", function()
    local replay = salvo_replay.new()
    local hit = {
      salvoId = "sunk", shotIndex = 1, position = { x = 0, y = 0, z = 10 },
      targetVoyageId = "enemy", deathId = "enemy:death", hp = 0,
    }
    local first = replay:impact(hit, 5)
    assert.are.same({ "impact:impact", "damage_feedback:damage_feedback", "sink:sink" }, action_types(first))
    assert.are.same({}, (replay:impact(hit, 5.1)))
    hit.shotIndex = 2
    local second = replay:impact(hit, 5.2)
    assert.are.same({ "impact:impact", "damage_feedback:damage_feedback" }, action_types(second))
    replay:reset()
    assert.are.same(action_types(first), action_types(replay:impact(hit, 6)))
  end)

  it("命中、爆炸与伤害反馈缓存过期后可重新处理", function()
    local replay = salvo_replay.new()
    local hit = {
      salvoId = "expired", shotIndex = 1, position = { x = 10, y = 1, z = 30 },
      targetVoyageId = "enemy", hp = 420,
    }
    local first, firstDuplicate = replay:impact(hit, 5.3)
    assert.are.same({ "impact:impact", "damage_feedback:damage_feedback" }, action_types(first))
    assert.is_false(firstDuplicate)

    replay:tick(35.31)
    local again, againDuplicate = replay:impact(hit, 35.4)
    assert.are.same({ "impact:impact", "damage_feedback:damage_feedback" }, action_types(again))
    assert.is_false(againDuplicate)
  end)

  it("去重缓存有界，超过上限后淘汰最旧记录并保留最新记录", function()
    local replay = salvo_replay.new()
    local function hit(index)
      return {
        salvoId = "bounded", shotIndex = index,
        position = { x = index, y = 0, z = 0 }, targetVoyageId = "enemy", hp = 1,
      }
    end
    for index = 1, 4097 do
      replay:impact(hit(index), 10)
    end

    local oldest, oldestDuplicate = replay:impact(hit(1), 10.1)
    assert.are.same({ "impact:impact", "damage_feedback:damage_feedback" }, action_types(oldest))
    assert.is_false(oldestDuplicate)
    local newest, newestDuplicate = replay:impact(hit(4097), 10.2)
    assert.are.same({}, action_types(newest))
    assert.is_true(newestDuplicate)
  end)

  it("新发射火光一轮一次，出视距清理后未到期重入可恢复但不重播火光", function()
    local replay = salvo_replay.new()
    local salvo = make_salvo("reenter", { 1, 2, 3 }, 5)
    local fresh = replay:reconcile_area({ [salvo.id] = salvo }, 5.05)
    assert.is_true(#fresh >= 4) -- muzzle + 3 发弹体
    local leftView = replay:reconcile_area({}, 5.4)
    assert.are.equal(3, #leftView)
    assert.are.equal(0, replay:count_active())

    local back = replay:reconcile_area({ [salvo.id] = make_salvo("reenter", { 3 }, 5) }, 5.6)
    assert.are.same({ "spawn_projectile:3" }, action_types(back))
    local after = replay:tick(6.26)
    assert.are.same({ "remove_projectile:3" }, action_types(after))
    assert.are.equal(0, replay:count_active())
  end)

  it("暂存并重建活动弹体时保留已处理命中缓存，只补回仍在飞弹且不重播火光", function()
    local replay = salvo_replay.new()
    local salvo = make_salvo("suspend", { 1, 2, 3 }, 5)
    local fresh = replay:reconcile_area({ [salvo.id] = salvo }, 5.05)
    assert.are.same(
      { "muzzle:muzzle", "spawn_projectile:1", "spawn_projectile:2", "spawn_projectile:3" },
      action_types(fresh)
    )
    local hit = { salvoId = "suspend", shotIndex = 1, targetVoyageId = "enemy", hp = 420,
      position = { x = 10, y = 1, z = 30 } }
    local removed, duplicate = replay:impact(hit, 5.1)
    assert.are.same({ "remove_projectile:1", "impact:impact", "damage_feedback:damage_feedback" }, action_types(removed))
    assert.is_false(duplicate)

    replay:clear_active()
    assert.are.equal(0, replay:count_active())
    local remaining = make_salvo("suspend", { 2, 3 }, 5)
    local rebuilt = replay:reconcile_area({ [salvo.id] = remaining }, 5.3)
    assert.are.same({ "spawn_projectile:2", "spawn_projectile:3" }, action_types(rebuilt))
    local delayedReceipt = replay:observe_salvo(make_salvo("suspend", { 1, 2, 3 }, 5), 5.31, false)
    assert.are.same({}, action_types(delayedReceipt))
    assert.are.equal(2, replay:count_active())
    local duplicateActions, duplicated = replay:impact(hit, 5.32)
    assert.are.same({}, action_types(duplicateActions))
    assert.is_true(duplicated)
  end)
end)
