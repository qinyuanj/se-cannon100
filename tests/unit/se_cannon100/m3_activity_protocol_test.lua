local sea = require("common.protocol.sea_protocol")
local constants = require("common.core.constants")

local snapshot = { entryId = "entry", connectionEpoch = 2 }

it("M3 活动面板经当前连接请求刷新和签到，拒绝伪造奖励或跨代请求", function()
  for _, action in ipairs({ "refresh", "sign_in" }) do
    local msg = sea.build_activity_request(snapshot, "activity:1", action)
    assert.are.same({
      type = "activity_request", protocolVersion = constants.PROTOCOL_VERSION, buildTag = constants.BUILD_TAG,
      entryId = "entry", connectionEpoch = 2, requestId = "activity:1", action = action,
    }, msg)
    assert.is_true(sea.valid_request(msg, snapshot))
    assert.is_false(sea.valid_request(msg, { entryId = "entry", connectionEpoch = 3 }))
    msg.grantedDiamonds = 100
    assert.is_false(sea.valid_request(msg, snapshot))
  end
  assert.is_false(sea.valid_request(sea.build_activity_request(snapshot, "activity:2", "invite"), snapshot))
end)

it("M3 活动快照可主动推送及回应领取，只投影展示进度和当日标记", function()
  local ledger = require("server.rules.activity_ledger")
  local activity = ledger.new_state()
  activity.signIn.claimedByDayKey.today = true
  activity.invite.claimedThresholds[3] = true
  activity.permanentTasks.pendingVerification.subscribe = { status = "pending_verification" }
  activity.fanClub.pendingVerification = { observedLevel = 4, accountKey = "private" }
  local ctx = { shareStatsReady = false, isInFanClub = true, fanClubLevel = 4, accountKey = "private" }
  local msg = sea.build_activity_sync(snapshot, nil, 1, activity, ctx, "today")
  assert.are.equal("activity_sync", msg.type)
  assert.is_true(sea.valid_message(msg, snapshot))
  assert.is_nil(msg.requestId)
  assert.is_nil(msg.state.signIn.claimedByDayKey)
  assert.is_true(msg.state.signIn.claimedToday)
  assert.is_false(msg.state.dailyShare.claimedToday)
  assert.is_true(msg.state.invite.claimedThresholds[3])
  assert.is_nil(msg.runtimeCtx.accountKey)
  assert.is_nil(msg.state.fanClub.pendingVerification.accountKey)
  local reply = sea.build_activity_sync(snapshot, "activity:2", 2, activity, ctx, "later", "save_failed")
  assert.is_true(sea.valid_message(reply, snapshot))
  assert.are.equal("activity:2", reply.requestId)
  assert.are.equal("save_failed", reply.reason)
  assert.is_false(reply.state.signIn.claimedToday)
  reply.state.wallet.diamonds = -1
  assert.is_false(sea.valid_message(reply, snapshot))
end)
