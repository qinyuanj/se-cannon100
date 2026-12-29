-- 活动账本只保存进度，奖励和其他收支共用主档钱包，同一次主档变换内提交。
local ledger = require("server.rules.activity_ledger")
local sources = require("common.domain.activity_catalog").PERMANENT_TASK_SOURCES

local settlement = {}

function settlement.view(profile)
  local state = ledger.new_state(profile.activity)
  state.wallet = { diamonds = profile.wallet.diamondBalance, beri = profile.wallet.beriBalance }
  return state
end

function settlement.apply(draft, input)
  local state = settlement.view(draft)
  local changed = false
  local function apply(rule, request)
    local nextState, outcome = rule(state, request)
    if outcome.mutated then
      state = nextState
      changed = true
    end
    return outcome.reason
  end

  apply(ledger.sync_permanent_task, { taskId = "like", isCompleted = input.liked or input.task == "like" })
  apply(ledger.sync_permanent_task, { taskId = "favorite", isCompleted = input.favorite or input.task == "favorite" })
  local subscribed = input.task == "subscribe"
  apply(ledger.sync_permanent_task, {
    taskId = "subscribe", isCompleted = subscribed, serverTimeSeconds = input.serverTimeSeconds,
    source = subscribed and sources.AUTHOR_SUBSCRIBE_CHANGED or sources.SYNC_QUERY,
  })
  if input.mapId then apply(ledger.record_daily_share, input) end
  apply(ledger.reconcile_invite_rewards, {
    isShareStatsReady = input.shareStatsReady, mapShareEnterCount = input.mapShareEnterCount,
  })
  apply(ledger.reconcile_fan_club, input)
  local reason
  if input.action == "sign_in" then reason = apply(ledger.claim_sign_in, input) end
  if changed then
    draft.wallet.diamondBalance, draft.wallet.beriBalance = state.wallet.diamonds, state.wallet.beri
    state.wallet = nil
    draft.activity = state
  end
  return changed, reason
end

return settlement
