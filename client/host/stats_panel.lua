local view = require("client.rules.stats_panel_view")

local stats_panel = {}
local Methods = {}
Methods.__index = Methods

local WIDTH, HEIGHT = 1360, 820
local ROW_WIDTH, ROW_HEIGHT = 1280, 48
local REALTIME_WIDTHS = { 80, 180, 84, 100, 108, 120, 114, 240, 254 }
local HISTORY_WIDTHS = { 200, 480, 600 }

local function remove(node)
    node.Visible = false
    node:RemoveFromParent()
    pcall(function() node:Destroy() end)
end

local function cells(ui, root, name, columns, widths, color)
    local result, x = {}, 0
    for index, column in ipairs(columns) do
        local width = widths[index]
        result[column.key] = ui:label(root, "label_" .. name .. "_" .. column.key, x, 0, width, ROW_HEIGHT,
            column.label, 20, color)
        x = x + width
    end
    return result
end

local function fill(labels, row)
    for key, label in pairs(labels) do
        local value = tostring(row[key .. "Text"] or row[key])
        if label.Text ~= value then label.Text = value end
    end
end

function Methods:render(model, notice)
    ---@type HudWidgets
    local ui = self.ui
    self.model = model
    local history = model.mode == "history"
    local active, other = ui.colors.ACCENT_BLUE, ui.colors.BORDER_STEEL
    self.live.ButtonNormalColor = history and other or active
    self.history.ButtonNormalColor = history and active or other
    for i, button in ipairs(self.tabs) do
        local tab = model.tabs[i]
        button.Visible = tab ~= nil
        if tab then
            button.ButtonText = tab.label .. (tab.badgeText and " · " .. tab.badgeText or "")
            button.ButtonNormalColor = tab.active and active or other
        end
    end
    self.notice.Text = notice or model.fallbackNotice or ""
    self.notice.Visible = self.notice.Text ~= ""

    local columns = model.columns or {
        { key = "rank", label = "排名" }, { key = "playerId", label = "玩家ID" },
        { key = "value", label = model.effectiveTabLabel },
    }
    local widths = history and HISTORY_WIDTHS or REALTIME_WIDTHS
    if self.mode ~= model.mode then
        for _, row in ipairs(self.rows) do remove(row.root) end
        self.rows = {}
        if self.header then
            remove(self.header)
            remove(self.pinned)
        end
        self.header = ui:node(self.root, "EUILayout", "panel_statsHeader", 40, 174, ROW_WIDTH, ROW_HEIGHT)
        self.headings = cells(ui, self.header, "statsHeader", columns, widths, ui.colors.TXT_SECONDARY)
        self.pinned = ui:node(self.root, "EUILayout", "panel_statsPinnedSelf", 40, 744, ROW_WIDTH, ROW_HEIGHT)
        self.selfLabels = cells(ui, self.pinned, "statsSelf", columns, widths, ui.colors.ACCENT_GOLD)
        self.mode = model.mode
    end
    if history then self.headings.value.Text = model.effectiveTabLabel end
    for index = #self.rows, #model.scrollRows + 1, -1 do
        remove(self.rows[index].root)
        self.rows[index] = nil
    end
    for i, row in ipairs(model.scrollRows) do
        if not self.rows[i] then
            local root = ui:node(self.list, "EUIImage", "panel_statsRow_" .. i, 0, 0, ROW_WIDTH, ROW_HEIGHT, {
                Color = i % 2 == 0 and ui.colors.BG_CARD or ui.colors.BG_PANEL,
            })
            self.rows[i] = { root = root, labels = cells(ui, root, "statsRow_" .. i, columns, widths) }
        end
        fill(self.rows[i].labels, row)
    end
    self.divider.Visible, self.pinned.Visible = model.hasSeparator, model.hasSeparator
    if model.pinnedSelfRow then fill(self.selfLabels, model.pinnedSelfRow) end
end

function Methods:select(mode, tabId)
    local model = mode == "history" and view.build_history({ requestedTabId = tabId })
        or view.build_realtime({ tabId = tabId })
    self:render(model, "正在读取榜单")
    self.request(mode, model.requestedTabId or model.tabId)
end

function stats_panel.Init(ui, parent, request, close)
    local root = ui:modal(parent, "panel_statsModal", WIDTH, HEIGHT)
    local self = setmetatable({ ui = ui, root = root, request = request, tabs = {}, rows = {} }, Methods)
    self.live = ui:button(root, "btn_statsModeRealtime", 40, 24, 180, 48, "同服实时榜", function()
        self:select("realtime")
    end)
    self.history = ui:button(root, "btn_statsModeHistory", 240, 24, 180, 48, "历史榜", function()
        self:select("history")
    end)
    ui:button(root, "btn_statsClose", 1190, 24, 130, 48, "关闭", close)
    local tabs = ui:node(root, "EUILayout", "panel_statsTabs", 40, 88, ROW_WIDTH, 48)
    for i = 1, #view.REALTIME_TABS do
        self.tabs[i] = ui:button(tabs, "btn_statsTab_" .. i, (i - 1) * 260, 0, 240, 48, "", function()
            self:select(self.model.mode, self.model.tabs[i].id)
        end)
    end
    self.notice = ui:label(root, "label_statsFallbackNotice", 40, 142, ROW_WIDTH, 32, "", 19, ui.colors.ACCENT_GOLD)
    self.list = ui:list(root, "list_statsRows", 40, 222, ROW_WIDTH, 504, true)
    self.divider = ui:node(root, "EUIImage", "img_statsSelfDivider", 40, 735, ROW_WIDTH, 2, {
        Color = ui.colors.BORDER_GOLD,
    })
    self:render(view.build_realtime())
    return self
end

return stats_panel
