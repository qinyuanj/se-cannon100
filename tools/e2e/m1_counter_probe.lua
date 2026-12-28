local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local main = require(run:IsServer() and "server.main" or "client.main")
local runtime = main.runtime
local contest = assert(main.contestProbe, "请先加载争宝探针")
if contest.counter then return "ready" end
local counter = {}
contest.counter = counter
local world = game:GetService("World")
local prefix = require("common.core.constants").SHIP_UNIT_NAME_PREFIX

if run:IsClient() then
  local oldVoyage, visual, own
  function counter.watch(voyage)
    local current = main.combatHud.vfx.shipVisuals[voyage]
    local snapshot = runtime.syncState.currentSnapshot
    if not current or not snapshot then return "waiting" end
    own = snapshot.voyageId == voyage
    if not own and not (current.hull and current.barNode and current.hpLabel) then return "waiting" end
    oldVoyage, visual = voyage, current
    local bar = own and "not_applicable" or tostring(visual.barNode ~= nil)
    return "M1_WATCH voyage=" .. oldVoyage .. " own=" .. tostring(own) .. " bar=" .. bar
  end

  function counter.record_input()
    local input = assert(main.m1Helm.lastControl, "缺少本航次摇杆输入")
    assert(input.voyageId == oldVoyage and not input.isStop and input.throttle > 0)
    return string.format("M1_INPUT entry=%s voyage=%s epoch=%d seq=%d x=%.17g z=%.17g throttle=%.17g",
      input.entryId, input.voyageId, input.connectionEpoch, input.inputSeq, input.dirX, input.dirZ, input.throttle)
  end

  function counter.cleared(expectedOld)
    local target = expectedOld or oldVoyage
    local snapshot = runtime.syncState.currentSnapshot
    if not target or not snapshot or not snapshot.controllable or not runtime.syncState.area.subscribed then
      return "waiting"
    end
    local bound = main.shipPresentation.state.boundVoyageId
    if bound ~= snapshot.voyageId or bound == target or runtime.syncState.area.objects[target]
      or main.combatHud.vfx.shipVisuals[target] or world:FindFirstChild(prefix .. target) then
      return "waiting"
    end
    if visual and (visual.barNode or visual.hpLabel or visual.hull) then return "waiting" end
    local bar, text = "false", "false"
    if own and not expectedOld then
      bar, text = "not_applicable", "not_applicable"
    elseif visual then
      bar, text = tostring(visual.barNode ~= nil), tostring(visual.hpLabel ~= nil)
    end
    return "M1_CLEARED old=" .. target .. " bound=" .. bound .. " oldHull=false oldBar=" .. bar .. " oldText=" .. text
  end

  return "ready"
end

assert((main.profileBridge.isolation.testScope or ""):match("^m1_contest_%w+$"), "请使用争宝隔离档")
local session_registry = require("server.rules.session_registry")
local combat = require("common.protocol.combat_protocol")
local registry = runtime.registry
local old, weaponPayload, controlPayload, saved

local function pc_session()
  local found
  for _, actor in pairs(registry.sessionsByAccount) do
    if actor.actorKind == "player" then
      assert(not found, "只支持单人 PC")
      found = actor
    end
  end
  return assert(found, "PC 尚未入场")
end

local function pose_unchanged(a, b)
  return a and b and a.lastInputSeq == b.lastInputSeq and a.isMoving == b.isMoving
    and a.headingDeg == b.headingDeg and a.position.x == b.position.x and a.position.z == b.position.z
end

function counter.record_old()
  local actor = pc_session()
  local pose = assert(main.shipBody:get_ship_pose(actor.accountKey))
  local p = assert(contest.story and contest.story.lastCannonA, "未找到第七步真实火炮操作")
  assert(p.entryId == actor.entryId and p.voyageId == actor.voyageId, "真实火炮包不属于第七步航次")
  local receipt = actor.weaponReceipts[p.operationId]
  assert(receipt and receipt.accepted, "真实火炮包未落账")
  assert(pose.lastInputSeq > 0, "缺少已受理的真实操船序号")
  local hasTarget = p.target ~= nil
  local dir = p.direction or { x = 0, z = 0 }
  local target = p.target or { x = 0, y = 0, z = 0 }
  return table.concat({
    "M1_OLD",
    "entry=" .. actor.entryId, "voyage=" .. actor.voyageId,
    "controlSeq=" .. tostring(pose.lastInputSeq), "lastEpoch=" .. tostring(pose.lastInputEpoch),
    "op=" .. p.operationId, "weaponEntry=" .. p.entryId, "weaponVoyage=" .. p.voyageId,
    "epoch=" .. tostring(p.connectionEpoch), "weapon=" .. p.weapon, "aimMode=" .. p.aimMode,
    "hasTarget=" .. tostring(hasTarget),
    string.format("dx=%.17g dz=%.17g range=%.17g tx=%.17g ty=%.17g tz=%.17g",
      dir.x, dir.z, p.rangeFraction or 0, target.x, target.y, target.z),
  }, " ")
end

function counter.leave_bot()
  assert(not old, "已请求离场")
  local actor = assert(registry.sessionsByAccount["bot_" .. contest.botId], "机器人甲未入场")
  assert(actor.actorKind == "local_bot" and actor.voyageId, "仅允许正式离场机器人甲")
  assert(actor.combat and actor.combat.streak == 2 and actor.combat.bounty == 105, "需要第七步的机器人甲")
  weaponPayload = combat.copy(assert(contest.story and contest.story.lastCannonA, "未找到机器人甲真实火炮包"))
  assert(weaponPayload.entryId == actor.entryId and weaponPayload.voyageId == actor.voyageId
    and actor.weaponReceipts[weaponPayload.operationId], "机器人甲真实火炮包与当前航次不符")
  local turn = contest.runner:submit_turn(contest.botId, 1, 0, 0.2)
  assert(turn.accepted and turn.payload, "机器人甲真实转向包未受理")
  controlPayload = combat.copy(turn.payload)
  local pose = assert(main.shipBody:get_ship_pose(actor.accountKey))
  assert(controlPayload.entryId == actor.entryId and controlPayload.voyageId == actor.voyageId
    and pose.lastInputSeq == controlPayload.inputSeq, "真实转向包序号未写入船控")
  old = {
    accountKey = actor.accountKey, entryId = actor.entryId, voyageId = actor.voyageId,
    displayName = actor.displayName,
  }
  saved = nil
  local result = contest.runner:destroy_bot(contest.botId, function(done)
    saved = done.ok and done.residual and done.residual.isClean or false
  end)
  assert(result.ok, result.reason)
  return old.entryId
end

function counter.released()
  assert(saved ~= false, "离场保存失败")
  if not saved or main.profileStore:get_active_lease(old.accountKey) then return "waiting" end
  assert(registry.closedEntryIds[old.entryId] and not registry.sessionsByAccount[old.accountKey])
  assert(not runtime.areaState.views[old.entryId] and not runtime.areaState.objects[old.voyageId])
  assert(registry.occupiedCapacity == 1 and #main.shipBody:list_ship_poses() == 1)
  if main.shipBody:get_ship_unit(old.accountKey) or world:FindFirstChild(prefix .. old.voyageId) then
    return "waiting"
  end
  return "M1_RELEASE entry=" .. old.entryId .. " voyage=" .. old.voyageId .. " occupied=1 bodies=1 lease=false"
end

function counter.join_bot()
  assert(saved and not registry.sessionsByAccount[old.accountKey])
  local result = contest.runner:spawn_bot(contest.botId, { displayName = old.displayName })
  assert(result.ok, result.reason or "机器人甲重进失败")
  return "joined"
end

function counter.restored()
  local actor = registry.sessionsByAccount[old.accountKey]
  if not actor or not actor.voyageId or not main.shipBody:get_ship_unit(old.accountKey) then return "waiting" end
  assert(actor.entryId ~= old.entryId and actor.voyageId ~= old.voyageId and registry.occupiedCapacity == 2)
  return "M1_RESTORED entry=" .. actor.entryId .. " voyage=" .. actor.voyageId
end

local function replay(actor, input, weapon)
  local before = assert(main.shipBody:get_ship_pose(actor.accountKey))
  local ctrlResult = main.shipBody:submit_input(actor, combat.copy(input))
  local okAuth, authReason = session_registry.validate_action_authority(
    registry, { accountKey = actor.accountKey }, input.entryId, input.voyageId
  )
  local weaponResult = runtime:submit_weapon_intent(actor, combat.copy(weapon))
  local after = assert(main.shipBody:get_ship_pose(actor.accountKey))
  local reason = weaponResult.reason or (weaponResult.message and weaponResult.message.reason)
  return table.concat({
    "M1_STALE", "op=" .. weapon.operationId, "action=" .. tostring(weaponResult.action),
    "reason=" .. tostring(reason or "nil"), "controlReason=" .. tostring(ctrlResult.reason or "nil"),
    "authReason=" .. tostring(authReason or (okAuth and "ok" or "nil")),
    "controlSeq=" .. tostring(input.inputSeq), "seq=" .. tostring(after.lastInputSeq),
    "moving=" .. tostring(after.isMoving), "unchanged=" .. tostring(pose_unchanged(before, after)),
    "noReceipt=" .. tostring(actor.weaponReceipts[weapon.operationId] == nil),
  }, " ")
end

function counter.replay_bot()
  local actor = assert(registry.sessionsByAccount[old.accountKey], "机器人甲尚未重进")
  assert(actor.entryId ~= old.entryId and actor.voyageId ~= old.voyageId)
  return replay(actor, controlPayload, weaponPayload)
end

function counter.server_clean(oldVoyageId, oldEntryId)
  for _, session in pairs(registry.sessionsByAccount) do
    if session.voyageId == oldVoyageId or session.entryId == oldEntryId then return "waiting" end
  end
  local bodies, occupied = #main.shipBody:list_ship_poses(), registry.occupiedCapacity
  if bodies ~= occupied or bodies ~= 2 then return "waiting" end
  local oldArea = runtime.areaState.objects[oldVoyageId] ~= nil
  local oldView = runtime.areaState.views[oldEntryId] ~= nil
  local oldUnit = world:FindFirstChild(prefix .. oldVoyageId) ~= nil
  return table.concat({
    "M1_SERVER_CLEAN", "bodies=" .. bodies, "occupied=" .. occupied,
    "oldArea=" .. tostring(oldArea), "oldView=" .. tostring(oldView), "oldUnit=" .. tostring(oldUnit),
  }, " ")
end

function counter.replay_recorded(spec)
  local actor = pc_session()
  assert(actor.entryId ~= spec.entry and actor.voyageId ~= spec.voyage, "当前会话仍是旧入场或旧航次")
  local intent = { weapon = spec.weapon, aimMode = spec.aimMode }
  if spec.hasTarget then
    intent.target = { x = spec.tx, y = spec.ty, z = spec.tz }
  else
    intent.direction = { x = spec.dx, z = spec.dz }
    intent.rangeFraction = spec.range
  end
  local payload, buildReason = combat.build_weapon_intent(spec.entry, spec.voyage, spec.op, intent, spec.epoch)
  assert(payload, buildReason or "上一局真实武器包字段无法重建")
  local input = require("common.protocol.protocol").build_control_input({
    entryId = spec.entry, voyageId = spec.voyage, connectionEpoch = spec.inputEpoch,
    inputSeq = spec.inputSeq, dirX = spec.dirX, dirZ = spec.dirZ, throttle = spec.throttle,
  })
  return replay(actor, input, payload)
end

return "ready"
