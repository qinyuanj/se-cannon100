local activity = require("client.rules.activity_panel_view")
local currency = require("common.core.currency_format")
local catalog = require("common.assets.official_catalog")
local set_enabled = require("client.host.set_button_enabled")

local activity_panel = {}
local Methods = {}
Methods.__index = Methods

local function icon(ui, parent, item, x, y)
    local available, assets = pcall(require, "data.CustomAsset")
    local uri = catalog.icon_uri(item.iconKey, available and assets.image or nil)
    return ui:node(parent, "EUIImage", "img_task_" .. item.id, x, y, 46, 46, { Image = uri })
end

local function day_text(day, ready, pending)
    if not ready then return "同步中" end
    if pending and day.status == "claimable" then return "领取中" end
    return day.statusLabel
end

local function render_days(self, signIn, ready, pending)
    self.claimDay = ready and not pending and signIn.nextDay or nil
    for i, day in ipairs(signIn.days) do
        local button = self.days[i]
        local available = i == self.claimDay
        button.ButtonText = day_text(day, ready, pending)
        button.ButtonNormalColor = available and self.ui.colors.ACCENT_BLUE or self.ui.colors.BORDER_STEEL
        set_enabled(button, available)
    end
end

local function render_tasks(self, model)
    self.share.ButtonText = model.dailyShare.statusLabel
    for i, task in ipairs(model.permanentTasks) do
        self.tasks[i].Text = task.statusLabel .. "  ·  " .. task.rewardText
    end
end

local function render_rewards(self, model)
    local invite, fan = model.invite, model.fanClub
    self.inviteNotice.Visible = not invite.shareStatsReady
    self.inviteNotice.Text = invite.syncNotice or ""
    for i, tier in ipairs(invite.tiers) do
        self.invites[i].Text = tier.statusLabel
    end
    self.fan.Text = string.format("粉丝团 %d 级   已领至 %d 级   待补 %s",
        fan.level, fan.claimedHighestLevel, fan.claimableBeriText)
    self.fanNotice.Visible = fan.hasPendingVerification
    self.fanNotice.Text = fan.pendingNotice or ""
    local goal = model.skinGoal
    self.goal.Text = goal.canAfford and "钻石已够购买入门皮肤"
        or "距入门皮肤还差 " .. currency.format_diamond(goal.shortfallDiamonds)
end

function Methods:render(model, pending, reason)
    local ready = model ~= nil
    model = model or activity.build()
    self.badge.Visible = ready and model.claimableCount > 0
    self.badge.Text = tostring(model.claimableCount)
    self.notice.Text = reason and "活动同步失败，请刷新重试" or (ready and "" or "正在同步活动")
    render_days(self, model.signIn, ready, pending)
    render_tasks(self, model)
    render_rewards(self, model)
end

function activity_panel.Init(ui, parent, badge, request, close)
    local root = ui:modal(parent, "panel_activityModal", 1360, 820)
    local self = setmetatable({ root = root, ui = ui, badge = badge, days = {}, tasks = {}, invites = {} }, Methods)
    local model = activity.build()
    ui:label(root, "label_activityTitle", 40, 22, 180, 48, "免费活动", 32, ui.colors.ACCENT_GOLD)
    self.notice = ui:label(root, "label_activityNotice", 240, 22, 780, 48, "", 21, ui.colors.TXT_SECONDARY)
    ui:button(root, "btn_activityRefresh", 1040, 22, 130, 48, "刷新", function() request("refresh") end)
    ui:button(root, "btn_activityClose", 1190, 22, 130, 48, "关闭", close)

    local sign = ui:node(root, "EUILayout", "panel_signIn7d", 40, 86, 1280, 170)
    icon(ui, sign, model.signIn, 0, 0)
    ui:label(sign, "label_signInTitle", 50, 0, 360, 46,
        "七日签到   共 " .. currency.format_diamond(model.signIn.totalDiamonds), 23)
    for i, day in ipairs(model.signIn.days) do
        local x = (i - 1) * 184
        ui:label(sign, "label_signInDay_" .. i, x, 54, 166, 36, "第" .. i .. "天", 21)
        ui:label(sign, "label_signInReward_" .. i, x, 90, 166, 30, day.rewardText, 19, ui.colors.ACCENT_GOLD)
        self.days[i] = ui:button(sign, day.nodeName, x, 122, 166, 46, "", function()
            if self.claimDay == i then request("sign_in") end
        end)
    end
    local share = model.dailyShare
    icon(ui, root, share, 44, 282)
    ui:label(root, "label_dailyShare", 96, 282, 230, 46, share.label, 22)
    self.share = ui:button(root, share.nodeName, 40, 340, 294, 52, "", function()
        self.notice.Text = "从地图菜单分享，完成后自动到账"
    end)
    for i, task in ipairs(model.permanentTasks) do
        local card = ui:node(root, "EUIImage", task.nodeName, 366 + (i - 1) * 322, 278, 306, 120,
            { Color = ui.colors.BG_CARD, TouchEnabled = task.id == "like" })
        icon(ui, card, task, 14, 10)
        ui:label(card, "label_task_" .. task.id, 66, 10, 226, 46, task.label, 22)
        self.tasks[i] = ui:label(card, "label_" .. task.id .. "Status", 0, 65, 306, 44, "", 19, ui.colors.ACCENT_GOLD)
        if task.id == "like" then
            ui.hud:_listen(card.OnClicked, function()
                game:GetService("SocialService"):ShowMapLikePanel(game:GetService("Players").LocalPlayer)
            end)
        end
    end

    local invite = ui:node(root, "EUILayout", "panel_inviteSection", 40, 424, 1280, 176)
    icon(ui, invite, model.invite, 0, 0)
    ui:label(invite, "label_inviteTitle", 50, 0, 240, 46, model.invite.label, 22)
    self.inviteNotice = ui:label(invite, "label_inviteSyncNotice", 320, 0, 940, 46, "", 20, ui.colors.ACCENT_ORANGE)
    for i, tier in ipairs(model.invite.tiers) do
        local card = ui:node(invite, "EUIImage", tier.nodeName, (i - 1) * 260, 58, 240, 100, { Color = ui.colors.BG_CARD })
        ui:label(card, "label_inviteGoal_" .. i, 0, 4, 240, 44, tier.threshold .. "人  ·  " .. tier.rewardText, 20)
        self.invites[i] = ui:label(card, "label_inviteStatus_" .. i, 0, 50, 240, 40, "", 19, ui.colors.ACCENT_GOLD)
    end
    local fan = ui:node(root, "EUILayout", model.fanClub.nodeName, 40, 622, 1280, 68)
    icon(ui, fan, model.fanClub, 0, 10)
    self.fan = ui:label(fan, "label_fanClub", 54, 0, 570, 68, "", 19)
    self.fanNotice = ui:label(fan, "label_fanClubPendingNotice", 626, 0, 654, 68, "", 18, ui.colors.ACCENT_ORANGE)
    self.goal = ui:label(root, "label_skinGoalHint", 40, 716, 1280, 62, "", 25, ui.colors.ACCENT_GOLD)
    self:render()
    return self
end

return activity_panel
