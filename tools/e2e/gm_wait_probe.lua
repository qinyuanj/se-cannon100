-- 仅限 Studio。双方跳到下一次已排定的到期事件，所有截止时间都由玩法生成。
local run = game:GetService("RunService")
assert(run:IsStudio() and (run:IsServer() or run:IsClient()), "仅限 Studio 试玩")
local main = require(run:IsServer() and "server.main" or "client.main")
if main.gmClock then return "ready" end
local world = game:GetService("World")
local clock = { offset = 0 }
local function now()
  return world:GetServerTime() + clock.offset
end

clock.now = now
if run:IsClient() then
  function clock.sync(offset)
    assert(offset >= clock.offset, "禁止回拨")
    clock.offset = offset
    return "synced"
  end
  main.combatHud._now, main.skillPanel._now, main.rewardPresenter._now = now, now, now
  main.shopPanel._get_server_now = now
  main.revivalPanel.world = { GetServerTime = now }
  main.gmClock = clock
  return "ready"
end

local scope = main.profileBridge.isolation.testScope or ""
local token = scope:match("^m1_contest_([0-9a-f]+)$") or scope:match("^m1_contest_gm([0-9a-f]+)$")
assert(token and #token == 12, "仅限独立试玩档")
local runtime, store = main.runtime, main.profileStore
local revival = require("server.rules.revival")
local pending

local function next_wait(kind, victim)
  if kind == "chest" then
    local site = runtime.pickups.sites[1]
    -- 两次续租分段之间，正式物理步可能已经按原截止刷出了下一批。
    if pending and not victim and site.active and pending.batch == site.batch - 1
      and site.activeFrom == pending.deadline then
      return pending
    end
    if victim or site.active or not site.respawnAt then return nil, "无可快进的宝箱" end
    return { deadline = site.respawnAt, target = site.respawnAt, batch = site.batch, info = "batch=" .. site.batch }
  end
  if kind ~= "revival" or not victim then return nil, "没有单船等待复活" end
  local death = victim.combat.death
  local record = store:get_active_lease(victim.accountKey).profile.pendingDeath
  if not record or record.deathId ~= death.id or death.settling then return nil, "等待冻结" end
  local deadline = record.reviveAtSeconds
  local paused = revival.is_paused(record)
  if not deadline or math.abs(deadline - death.reviveAt) > 0.001 or paused ~= (death.paused == true) then
    return nil, "等待复活时钟与主档同步"
  end
  return {
    deadline = deadline, target = deadline - revival.MIN_HOLD_SECONDS,
    info = "death=" .. death.id .. " paused=" .. tostring(paused),
  }
end

function clock.advance(kind)
  assert(main.profileBridge.isolation.testScope == scope, "试玩档已切换")
  if next(runtime.areaState.shotsBySalvo) then return "BUSY 仍有在途弹" end
  local victim
  local limit = math.huge
  for _, actor in pairs(runtime.registry.sessionsByAccount) do
    if actor.combat.death then
      if victim then return "ERROR 多船同时阵亡，保留原始结算顺序" end
      victim = actor
    else
      local ship = main.shipBody.controller.shipsByAccount[actor.accountKey]
      if not ship or ship.isMoving then return "BUSY 等待停船" end
    end
    if actor.entitlements and actor.entitlements.autoAimEnabled then return "ERROR 先关闭自瞄" end
    local lease = store:get_active_lease(actor.accountKey)
    if not lease or lease.entryId ~= actor.entryId then return "ERROR 主档租约不可用" end
    -- 留出一个续租周期，由原 Heartbeat 和物理步正常续租后再推进。
    limit = math.min(limit, lease.expiresAtSeconds - store.leaseRenewIntervalSeconds)
  end
  local current, reason = next_wait(kind, victim)
  if not current then
    if reason == "没有单船等待复活" or reason == "无可快进的宝箱" then return "ERROR " .. reason end
    return "BUSY " .. reason
  end
  if not pending then
    pending = current
    pending.started, pending.original = now(), clock.offset
  elseif pending.info ~= current.info or pending.deadline ~= current.deadline then
    return "ERROR 等待对象或截止时间变化"
  end
  local before = now()
  local step = math.min(pending.target, limit) - before
  if step > 0 then clock.offset = clock.offset + step end
  if before < pending.target and limit < pending.target then
    return string.format("GM_STEP offset=%.9f", clock.offset)
  end
  local receipt = string.format(
    "GM_WAIT run=%s scope=%s kind=%s %s deadline=%.6f started=%.6f reached=%.6f skipped=%.6f offset=%.9f",
    runtime.banner.runId, scope, kind, pending.info, pending.deadline, pending.started, now(),
    clock.offset - pending.original, clock.offset)
  pending = nil
  print(receipt)
  return receipt
end

require("server.host.host_utils").server_now = now
main.profileBridge._now, main.commodityBridge._now = now, now
main.gmClock = clock
return "ready"
