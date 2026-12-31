local view = require("client.rules.stats_panel_view")
local remove = require("client.host.hud_widgets").remove

local stats_panel = {}
local Methods = {}
Methods.__index = Methods

local WIDTH, HEIGHT = 1360, 820
local ROW_WIDTH, ROW_HEIGHT = 1280, 48
local REALTIME_WIDTHS = { 80, 180, 84, 100, 108, 120, 114, 240, 254 }
local HISTORY_WIDTHS = { 200, 480, 600 }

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

local function tab_label(tab)
    if tab.badgeText then return tab.label .. " · " .. tab.badgeText end
    return tab.label
end

local function render_tabs(self, model)
    local active, other = self.ui.colors.ACCENT_GOLD, self.ui.hud.colors.cyan
    local history = model.mode == "history"
    self.live.ButtonNormalColor = history and other or active
    self.history.ButtonNormalColor = history and active or other
    for i, button in ipairs(self.tabs) do
        local tab = model.tabs[i]
        button.Visible = tab ~= nil
        if tab then
            button.ButtonText = tab_label(tab)
            button.ButtonNormalColor = tab.active and active or other
        end
    end
end

local function trim_rows(rows, count)
    for index = #rows, count + 1, -1 do
        remove(rows[index].root)
        rows[index] = nil
    end
end

local function prepare_columns(self, model)
    if self.mode == model.mode then return end
    ---@type HudWidgets
    local ui = self.ui
    trim_rows(self.rows, 0)
    if self.header then
        remove(self.header)
        remove(self.pinned)
    end
    self.mode = model.mode
    self.columns = model.columns or {
        { key = "rank", label = "排名" }, { key = "displayName", label = "玩家" },
        { key = "value", label = model.effectiveTabLabel },
    }
    self.widths = model.mode == "history" and HISTORY_WIDTHS or REALTIME_WIDTHS
    self.header = ui:node(self.root, "EUILayout", "panel_statsHeader", 40, 174, ROW_WIDTH, ROW_HEIGHT)
    self.headings = cells(ui, self.header, "statsHeader", self.columns, self.widths, ui.colors.TXT_SECONDARY)
    self.pinned = ui:node(self.root, "EUILayout", "panel_statsPinnedSelf", 40, 744, ROW_WIDTH, ROW_HEIGHT)
    self.selfLabels = cells(ui, self.pinned, "statsSelf", self.columns, self.widths, ui.colors.ACCENT_GOLD)
end

local function render_rows(self, model)
    ---@type HudWidgets
    local ui = self.ui
    trim_rows(self.rows, #model.scrollRows)
    for i, row in ipairs(model.scrollRows) do
        if not self.rows[i] then
            local root = ui:node(self.list, "EUIImage", "panel_statsRow_" .. i, 0, 0, ROW_WIDTH, ROW_HEIGHT, {
                Color = i % 2 == 0 and ui.colors.BG_CARD or ui.colors.BG_PANEL,
            })
            self.rows[i] = { root = root, labels = cells(ui, root, "statsRow_" .. i, self.columns, self.widths) }
        end
        fill(self.rows[i].labels, row)
    end
    self.divider.Visible, self.pinned.Visible = model.hasSeparator, model.hasSeparator
    if model.pinnedSelfRow then fill(self.selfLabels, model.pinnedSelfRow) end
end

function Methods:render(model, notice)
    self.model = model
    render_tabs(self, model)
    local text = notice or model.displayNotice or model.fallbackNotice or ""
    if notice and model.displayNotice and notice ~= model.displayNotice then
        text = notice .. "；" .. model.displayNotice
    end
    self.notice.Text = text
    self.notice.Visible = self.notice.Text ~= ""
    prepare_columns(self, model)
    if model.mode == "history" then self.headings.value.Text = model.effectiveTabLabel end
    render_rows(self, model)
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
    self.live = ui:button(root, "btn_statsModeRealtime", 120, 24, 180, 48, "同服实时榜", function()
        self:select("realtime")
    end)
    self.history = ui:button(root, "btn_statsModeHistory", 320, 24, 180, 48, "历史榜", function()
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
