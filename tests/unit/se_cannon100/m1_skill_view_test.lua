local constants = require("common.core.constants")
local growth = require("common.domain.growth")
local ship_stats = require("common.domain.ship_stats")
local skill_view = require("client.rules.skill_view")

local function make_snapshot(options)
  options = options or {}
  local growthValue = options.growth or {
    level = 1,
    experience = 0,
    balance = 0,
    skills = {},
    choices = { 1, 10, 23 },
    pendingChoices = 1,
  }
  local level = growthValue.level
  local skills = growthValue.skills or {}
  local pendingChoices = options.pendingChoices
  if pendingChoices == nil then
    pendingChoices = math.max(0, level - #skills)
  end
  local voyageId = options.voyageId
  if voyageId == nil then
    voyageId = "voyage-1"
  elseif voyageId == false then
    voyageId = nil
  end
  return {
    entryId = options.entryId or "entry-1",
    voyageId = voyageId,
    connectionEpoch = options.connectionEpoch or 1,
    snapshotVersion = options.snapshotVersion or 1,
    recoveryStatus = options.recoveryStatus or constants.RECOVERY_STATUS.READY,
    controllable = options.controllable == true,
    combat = {
      hp = options.hp or 500,
      maxHp = options.maxHp or 500,
      cooldowns = options.cooldowns or {},
      death = options.death,
      sealedUntil = options.sealedUntil,
      growth = {
        level = level,
        experience = growthValue.experience,
        balance = growthValue.balance or 0,
        skills = skills,
        choices = growthValue.choices or {},
        pendingChoices = pendingChoices,
      },
    },
  }
end

local function apply(state, snapshot, now)
  skill_view.apply_snapshot(state, snapshot, now or 100)
  return skill_view.project(state, now or 100)
end

describe("M1 选卡视图与请求门控", function()
  it("满级补选显示实装生命和下一阶单舷炮位、鱼雷管数", function()
    local snapshot = make_snapshot({ growth = {
      level = 32, experience = 0,
      skills = { 10, 19, 27, 20, 21, 28, 22, 23, 29, 24, 25 },
      choices = { 1, 26, 30 },
    } })
    snapshot.combat.skin = "skin_09"
    local view = apply(skill_view.new(), snapshot)
    assert.are.equal("满级", view.experienceLabel)
    assert.are.equal(21, view.pendingCount)
    assert.matches("最大生命 5700", view.choices[2].description, 1, true)
    assert.matches("单舷 10 炮 · 2 管鱼雷", view.choices[3].description, 1, true)
    assert.matches("伤害 2052", view.choices[1].description, 1, true)
  end)

  it("首选以主档快照展示等级经验三项候选，即使 controllable=false 仍可提交", function()
    local state = skill_view.new()
    local view = apply(state, make_snapshot({ controllable = false }), 100)
    assert.is_true(view.ready)
    assert.is_true(view.open)
    assert.is_true(view.firstChoice)
    assert.is_true(view.locksHarbor)
    assert.is_false(view.canCollapse)
    assert.is_true(view.canChoose)
    assert.are.equal(1, view.level)
    assert.are.equal("0/100", view.experienceLabel)
    assert.are.equal(1, view.pendingCount)
    assert.are.equal("已学技能：无", view.learnedLabel)
    assert.are.same({ "无畏撞击", "损坏管制", "舰体强化 I" }, {
      view.choices[1].name, view.choices[2].name, view.choices[3].name,
    })
    assert.matches("炮 6s", view.passiveLabel, 1, true)
    assert.matches("雷 10s", view.passiveLabel, 1, true)

    local request = skill_view.request_choice(state, 2, 100)
    assert.are.equal("send_ship_action", request.action)
    assert.are.same({ action = "choose_skill", choiceNumber = 1, skillId = 10 }, request.intent)
  end)

  it("首选期间拒绝收起，海上待选可收起并保留提示，换手牌后重新展开", function()
    local state = skill_view.new()
    local first = apply(state, make_snapshot({ controllable = false }), 100)
    assert.is_false(skill_view.collapse(state, 100))
    assert.is_true(skill_view.project(state, 100).open)
    assert.is_true(first.locksHarbor)

    local levelTwo = make_snapshot({
      controllable = true,
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10 }, choices = { 1, 2, 6 }, pendingChoices = 1,
      },
      hp = 520,
      maxHp = 600,
    })
    local sea = apply(state, levelTwo, 110)
    assert.is_true(sea.open)
    assert.is_true(sea.canCollapse)
    assert.is_false(sea.firstChoice)
    assert.is_false(sea.locksHarbor)
    assert.is_true(skill_view.collapse(state, 110))
    local collapsed = skill_view.project(state, 110)
    assert.is_false(collapsed.open)
    assert.is_true(collapsed.collapsed)
    assert.are.equal("待选 1 项 · 展开选卡", collapsed.pendingPrompt)
    assert.are.equal("panel_collapsed", skill_view.request_choice(state, 1, 110).reason)
    assert.are.equal("send_ship_action", skill_view.request_repair(state, 110).action)

    local sameHand = make_snapshot({
      growth = {
        level = 2, experience = 75.25, balance = 320,
        skills = { 10 }, choices = { 1, 2, 6 }, pendingChoices = 1,
      },
      cooldowns = { repair = 160 },
      hp = 520,
      maxHp = 600,
      snapshotVersion = 2,
    })
    local stillCollapsed = apply(state, sameHand, 115)
    assert.is_false(stillCollapsed.open)
    assert.is_true(stillCollapsed.collapsed)
    assert.are.equal("75.25/150", stillCollapsed.experienceLabel)

    local newHand = make_snapshot({
      growth = {
        level = 2, experience = 75.25, balance = 320,
        skills = { 10 }, choices = { 1, 6, 19 }, pendingChoices = 1,
      },
      hp = 520,
      maxHp = 600,
      snapshotVersion = 3,
    })
    local reopened = apply(state, newHand, 120)
    assert.is_true(reopened.open)
    assert.is_false(reopened.collapsed)
    assert.are.equal(2, skill_view.request_choice(state, 3, 120).choiceNumber)
    assert.are.equal(19, skill_view.request_choice(state, 3, 120).skillId)
  end)

  it("在途请求阻止重复提交，拒绝回执解除锁定并显示原因，成功回执等待新快照", function()
    local state = skill_view.new()
    apply(state, make_snapshot(), 100)
    local request = skill_view.request_choice(state, 1, 100)
    local sent = skill_view.record_send(state, request.intent, { operationId = "op:1" }, 100)
    assert.are.equal("sent", sent.action)
    assert.are.equal("request_pending", skill_view.request_choice(state, 2, 101).reason)

    local rejected = skill_view.handle_receipt(state, {
      operationId = "op:1", accepted = false, reason = "hidden_choice",
    }, 102)
    assert.are.equal("rejected", rejected.action)
    assert.is_nil(state.pendingOperation)
    local afterReject = skill_view.project(state, 102)
    assert.are.equal("该技能不在本次候选中", afterReject.feedback.text)
    assert.is_true(afterReject.choices[1].enabled)
    assert.are.equal("send_ship_action", skill_view.request_choice(state, 1, 103).action)

    skill_view.record_send(state, request.intent, { operationId = "op:2" }, 103)
    local mismatched = skill_view.handle_receipt(state, {
      operationId = "op:other", accepted = true,
    }, 103.5)
    assert.are.equal("ignored", mismatched.action)
    assert.are.equal("operation_mismatch", mismatched.reason)
    local accepted = skill_view.handle_receipt(state, {
      operationId = "op:2", accepted = true,
    }, 104)
    assert.are.equal("accepted", accepted.action)
    assert.is_true(state.pendingOperation.accepted)
    assert.are.equal("已选择，等待同步", skill_view.project(state, 104).feedback.text)
    assert.are.equal("request_pending", skill_view.request_choice(state, 1, 105).reason)

    local chosen = make_snapshot({
      growth = { level = 1, experience = 0, balance = 0, skills = { 1 }, choices = {}, pendingChoices = 0 },
      snapshotVersion = 1,
    })
    local closed = apply(state, chosen, 106)
    assert.is_false(closed.open)
    assert.is_nil(state.pendingOperation)
    assert.is_false(closed.feedback ~= nil and closed.feedback.reason == "request_pending")
  end)

  it("请求超时会解除本地锁定并给出重试提示", function()
    local state = skill_view.new()
    apply(state, make_snapshot(), 100)
    local request = skill_view.request_choice(state, 1, 100)
    skill_view.record_send(state, request.intent, { operationId = "op:timeout" }, 100)
    local timeoutAt = 100 + skill_view.REQUEST_TIMEOUT_SECONDS
    assert.is_false(skill_view.prune(state, timeoutAt - 0.1))
    assert.is_true(skill_view.prune(state, timeoutAt))
    local view = skill_view.project(state, timeoutAt)
    assert.is_nil(state.pendingOperation)
    assert.are.equal("request_timeout", view.feedback.reason)
    assert.are.equal("send_ship_action", skill_view.request_choice(state, 1, timeoutAt + 1).action)
  end)

  it("同步层单飞回执按 operationId 对时，其他快照不误清选卡请求，新主档手牌才清", function()
    local state = skill_view.new()
    apply(state, make_snapshot(), 100)
    local request = skill_view.request_choice(state, 1, 100)
    assert.are.equal("sent", skill_view.record_send(
      state, request.intent, { operationId = "run:op:1" }, 100
    ).action)

    local unrelated = make_snapshot({
      hp = 430,
      cooldowns = { repair = 120 },
      snapshotVersion = 2,
    })
    local stillLocked = apply(state, unrelated, 101)
    assert.is_true(stillLocked.chooseLocked)
    assert.are.equal("run:op:1", state.pendingOperation.operationId)
    assert.are.equal("request_pending", skill_view.request_choice(state, 2, 101).reason)

    local mismatched = skill_view.handle_timeout(state, "run:op:other", 102)
    assert.are.equal("ignored", mismatched.action)
    assert.are.equal("operation_mismatch", mismatched.reason)
    local timedOut = skill_view.handle_timeout(state, "run:op:1", 103)
    assert.are.equal("timeout", timedOut.action)
    assert.are.equal("请求超时，请重试", skill_view.project(state, 103).feedback.text)
    assert.is_nil(state.pendingOperation)

    local acceptedRequest = skill_view.request_choice(state, 1, 104)
    skill_view.record_send(state, acceptedRequest.intent, { operationId = "run:op:2" }, 104)
    local newHand = apply(state, make_snapshot({
      growth = { level = 1, experience = 0, balance = 0, skills = { 10 }, choices = {}, pendingChoices = 0 },
      snapshotVersion = 3,
    }), 105)
    assert.is_nil(state.pendingOperation)
    assert.is_false(newHand.open)
    assert.is_false(newHand.chooseLocked)
  end)

  it("损管单飞不被掉血或无关版本快照误清，回血与冷却快照到达后才释放重试", function()
    local state = skill_view.new()
    local ready = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10, 19 }, choices = {}, pendingChoices = 0,
      },
      hp = 420,
      maxHp = 600,
    })
    apply(state, ready, 100)
    local request = skill_view.request_repair(state, 100)
    assert.are.equal("send_ship_action", request.action)
    skill_view.record_send(state, request.intent, { operationId = "run:op:repair" }, 100)
    assert.are.equal("request_pending", skill_view.request_repair(state, 100.5).reason)

    local damaged = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10, 19 }, choices = {}, pendingChoices = 0,
      },
      hp = 380,
      maxHp = 600,
      cooldowns = { ram = 130 },
      snapshotVersion = 2,
    })
    apply(state, damaged, 101)
    assert.are.equal("run:op:repair", state.pendingOperation.operationId)
    assert.are.equal("request_pending", skill_view.request_repair(state, 101).reason)

    local settled = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10, 19 }, choices = {}, pendingChoices = 0,
      },
      hp = 430,
      maxHp = 600,
      cooldowns = { repair = 160 },
      snapshotVersion = 3,
    })
    apply(state, settled, 102)
    assert.is_nil(state.pendingOperation)
    assert.are.equal("cooldown", skill_view.request_repair(state, 103).reason)
  end)

  it("等级经验保留四分之一精度，技能状态读取真实属性与 ram、repair 冷却", function()
    local state = skill_view.new()
    local snapshot = make_snapshot({
      growth = {
        level = 2, experience = 75.25, balance = 320,
        skills = { 10, 11 }, choices = {}, pendingChoices = 0,
      },
      hp = 445,
      maxHp = 600,
      cooldowns = { repair = 110, ram = 109.5 },
    })
    local view = apply(state, snapshot, 100)
    assert.are.equal("75.25/150", view.experienceLabel)
    assert.are.equal("已学技能：损坏管制 → 损管强化 I", view.learnedLabel)
    assert.is_true(view.hasRepairSkill)
    assert.is_true(view.showRepair)
    assert.is_false(view.canRepair)
    assert.are.equal("cooldown", view.repairReason)
    assert.are.equal("10s", view.repairLabel)
    assert.is_near(10, view.repairCooldownRemaining, 1e-9)
    assert.are.equal(60, view.repairCooldownTotal)
    assert.matches("15×10 / 60s", view.passiveLabel, 1, true)
    assert.are.equal("未习得", view.ramLabel)

    local later = skill_view.project(state, 111)
    assert.is_true(later.canRepair)
    assert.are.equal("就绪", later.repairLabel)
    local request = skill_view.request_repair(state, 111)
    assert.are.equal("send_ship_action", request.action)
    assert.are.same({ action = "repair" }, request.intent)

    local sealed = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 1, 10 }, choices = {}, pendingChoices = 0,
      },
      cooldowns = { repair = 0, ram = 102 },
      sealedUntil = 105,
      hp = 450,
      maxHp = 600,
      snapshotVersion = 2,
    })
    local sealedView = apply(state, sealed, 101)
    assert.are.equal("冷却 1.0s", sealedView.ramLabel)
    assert.is_false(sealedView.canRepair)
    assert.are.equal("sealed", sealedView.repairReason)
    assert.are.equal("封印中", sealedView.repairLabel)
    assert.is_true(skill_view.project(state, 106).canRepair)
    assert.are.equal("就绪", skill_view.project(state, 103).ramLabel)
  end)

  it("伤害分支和舰体强化按前置与等级生效，恢复状态、阵亡与缺失航次隐藏界面", function()
    local repairCooldown = ship_stats.resolve({
      level = 2, skills = { 10, 15 },
    }).repair
    assert.are.same({ heal = 10, ticks = 10, cooldown = 53 }, repairCooldown)
    local reinforced = ship_stats.resolve({
      level = 2, skills = { 23, 24 },
    })
    assert.are.equal(20, reinforced.reinforcement)
    assert.are.equal(720, reinforced.maxHp)
    local ram = ship_stats.resolve({ level = 2, skills = { 1, 19 } }).ram
    assert.are.same({ damage = 240, selfDamage = 180, cooldown = 2 }, ram)

    local state = skill_view.new()
    local ready = make_snapshot({ recoveryStatus = constants.RECOVERY_STATUS.FAILED })
    local failedView = apply(state, ready, 100)
    assert.is_false(failedView.ready)
    assert.is_false(failedView.open)
    assert.is_false(failedView.showRepair)
    assert.are.equal("session_not_active", skill_view.request_choice(state, 1, 100).reason)

    local readySnapshot = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 1, 10 }, choices = {}, pendingChoices = 0,
      },
    })
    skill_view.set_recovery_status(state, constants.RECOVERY_STATUS.READY)
    skill_view.apply_snapshot(state, readySnapshot, 101)
    assert.is_true(skill_view.project(state, 101).ready)

    skill_view.set_recovery_status(state, constants.RECOVERY_STATUS.TIMED_OUT)
    assert.is_false(skill_view.project(state, 102).ready)
    skill_view.set_recovery_status(state, constants.RECOVERY_STATUS.READY)
    local deadSnapshot = make_snapshot({
      hp = 0,
      death = { id = "death-1", reviveAt = 130 },
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10 }, choices = { 1, 2, 6 }, pendingChoices = 1,
      },
    })
    local deadView = apply(state, deadSnapshot, 105)
    assert.is_true(deadView.dead)
    assert.is_false(deadView.ready)
    assert.is_false(deadView.open)
    assert.is_false(deadView.showRepair)
    assert.are.equal("dead", skill_view.request_repair(state, 105).reason)

    local noVoyage = apply(state, make_snapshot({ voyageId = false }), 106)
    assert.is_false(noVoyage.ready)
    assert.is_false(noVoyage.open)

    assert.are.equal("舰体强化 I", skill_view.skill_meta(23).name)
    assert.are.equal("双桅帆船", skill_view.skill_meta(27).name)
    assert.are.equal("损管强化 I", skill_view.skill_meta(11).name)
    assert.is_nil(skill_view.skill_meta(33))
  end)

  it("切换入场、航次或运行实例清理收起、回执与本地提示状态", function()
    local state = skill_view.new()
    local first = make_snapshot({
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10 }, choices = { 1, 2, 6 }, pendingChoices = 1,
      },
    })
    apply(state, first, 100)
    assert.is_true(skill_view.collapse(state, 100))
    state.feedback = { text = "旧提示", reason = "hidden_choice", kind = "error", at = 100 }
    state.pendingOperation = { operationId = "old-op", action = "repair", sentAt = 100 }

    local reentry = make_snapshot({
      entryId = "entry-2",
      voyageId = "voyage-2",
      connectionEpoch = 2,
      growth = {
        level = 2, experience = 0, balance = 0,
        skills = { 10 }, choices = { 1, 2, 6 }, pendingChoices = 1,
      },
    })
    local view = apply(state, reentry, 120)
    assert.is_true(view.open)
    assert.is_false(view.collapsed)
    assert.is_nil(view.feedback)
    assert.is_nil(state.pendingOperation)

    skill_view.apply_snapshot(state, nil, 121)
    assert.is_nil(state.snapshot)
    assert.is_nil(state.scopeKey)
    assert.is_false(skill_view.project(state, 121).open)
    assert.are.equal("操作被拒绝", skill_view.reason_text(nil, nil))
    assert.are.equal("损管冷却中", skill_view.reason_text("cooldown", "repair"))
    assert.are.equal(32, growth.SKILL_COUNT)
  end)
end)
