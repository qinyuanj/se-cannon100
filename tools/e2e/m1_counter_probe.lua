local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 SE 试玩")
local main = require(run:IsServer() and "server.main" or "client.main")
local runtime = main.runtime
local contest = assert(main.contestProbe, "请先加载争宝探针")
if contest.counter then return "ready" end
local counter = {}
contest.counter = counter
local world = game:GetService("World")
local prefix = require("common.m0.constants").SHIP_UNIT_NAME_PREFIX

if run:IsClient() then
  local old, visual, own
  function counter.watch(voyage)
    local current = main.combatHud.vfx.shipVisuals[voyage]
    if not current then return "waiting" end
    own = runtime.syncState.currentSnapshot.voyageId == voyage
    if not own and not (current.hull and current.barNode and current.hpLabel) then return "waiting" end
    old, visual = voyage, current
    if own then contest.remember() end
    local bar = own and "not_applicable" or tostring(visual.barNode ~= nil)
    return "M1_WATCH voyage=" .. old .. " own=" .. tostring(own) .. " bar=" .. bar
  end

  function counter.cleared()
    local snapshot = runtime.syncState.currentSnapshot
    if not snapshot or not snapshot.controllable or not runtime.syncState.area.subscribed then return "waiting" end
    local bound = main.shipPresentation.state.boundVoyageId
    if bound ~= snapshot.voyageId or bound == old or runtime.syncState.area.objects[old]
      or main.combatHud.vfx.shipVisuals[old] or visual.barNode or visual.hpLabel
      or visual.hull or world:FindFirstChild(prefix .. old) then return "waiting" end
    local bar = own and "not_applicable" or tostring(visual.barNode ~= nil)
    local label = own and "not_applicable" or tostring(visual.hpLabel ~= nil)
    return "M1_CLEARED old=" .. old .. " bound=" .. bound .. " oldHull=false oldBar=" .. bar .. " oldText=" .. label
  end

  return "ready"
end

assert((main.profileBridge.isolation.testScope or ""):match("^m1_contest_%w+$"), "请使用争宝隔离档")
local registry = runtime.registry
local old, player, payload, saved

function counter.leave(voyage)
  assert(not old, "已请求离场")
  for _, actor in pairs(registry.sessionsByAccount) do
    if actor.voyageId == voyage then old = actor end
  end
  assert(old and old.combat.streak == 2 and old.combat.bounty == 105, "需要第七步的甲")
  payload = assert(contest.story.lastCannonA, "未找到甲的实弹操作")
  assert(payload.entryId == old.entryId and payload.voyageId == voyage)
  player = runtime.playersByAccount[old.accountKey]
  if player then
    runtime.on_player_removing(player)
    main.profileBridge:on_leave_save_settled(old.accountKey, old.entryId, function(result)
      saved = not result or result.ok
    end)
  else
    assert(old.actorKind == "local_bot")
    local result = contest.runner:destroy_bot(contest.botId, function(done)
      saved = done.ok and done.residual and done.residual.isClean
    end)
    assert(result.ok, result.reason)
  end
  return old.entryId
end

function counter.released()
  assert(saved ~= false, "离场保存失败")
  if not saved or main.profileStore:get_active_lease(old.accountKey) then return "waiting" end
  assert(registry.closedEntryIds[old.entryId] and not registry.sessionsByAccount[old.accountKey])
  assert(not runtime.playersByAccount[old.accountKey] and not runtime.playerConnections[old.accountKey])
  assert(not runtime.areaState.views[old.entryId] and not runtime.areaState.objects[old.voyageId])
  assert(registry.occupiedCapacity == 1 and #main.shipBody:list_ship_poses() == 1)
  if main.shipBody:get_ship_unit(old.accountKey) or world:FindFirstChild(prefix .. old.voyageId) then
    return "waiting"
  end
  return "M1_RELEASE entry=" .. old.entryId .. " voyage=" .. old.voyageId .. " occupied=1 bodies=1 lease=false"
end

function counter.join()
  assert(saved and not registry.sessionsByAccount[old.accountKey])
  if player then
    runtime.on_player_added(player)
  else
    local result = contest.runner:spawn_bot(contest.botId, { displayName = old.displayName })
    assert(result.ok, result.reason)
  end
  return old.entryId
end

function counter.restored()
  local actor = registry.sessionsByAccount[old.accountKey]
  if not actor or not actor.voyageId or not main.shipBody:get_ship_unit(old.accountKey) then return "waiting" end
  assert(actor.entryId ~= old.entryId and actor.voyageId ~= old.voyageId and registry.occupiedCapacity == 2)
  return "M1_RESTORED entry=" .. actor.entryId .. " voyage=" .. actor.voyageId
end

function counter.replay()
  local actor = assert(registry.sessionsByAccount[old.accountKey])
  local result = runtime:submit_weapon_intent(actor, payload)
  assert(result.action == "reject" and not actor.weaponReceipts[payload.operationId], result.action)
  local pose = assert(main.shipBody:get_ship_pose(old.accountKey))
  return "M1_STALE op=" .. payload.operationId .. " reason=" .. tostring(result.reason)
    .. " seq=" .. tostring(pose.lastInputSeq) .. " moving=" .. tostring(pose.isMoving)
end

return "ready"
