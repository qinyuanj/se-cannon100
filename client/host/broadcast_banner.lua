local view = require("client.rules.broadcast_banner_view")

local banner = {}
local Methods = {}
Methods.__index = Methods

function banner.Init(ui, root)
    local rect = ui.geometry.topLevel.marqueeBar
    local bar = ui:rect(root, "EUIImage", rect, nil, {
        Image = "official://image/11099", Color = ui.colors.BG_STRIP, Opacity = 0.86, Visible = false,
    })
    local label = ui:node(bar, "EUIRichTextLabel", "rtxt_marqueeBanner", 0, 0,
        rect.width / ui.scale, rect.height / ui.scale, {
            Text = "", FontSize = math.max(15, math.floor(23 * ui.scale + 0.5)), TextColor = ui.colors.TXT_PRIMARY,
            OutlineEnabled = true, OutlineColor = ui.colors.OUTLINE_DARK, OutlineWidth = 2,
            ArrangeMode = Enums.EUIArrangeMode.SingleLine, OverflowPolicy = Enums.EUIOverflowPolicy.AutoScroll,
            SingleLineMinWidth = rect.width, SingleLineMaxWidth = rect.width, EnableMaxWidth = true,
            AutoScrollSpeed = 160 * ui.scale, TextHorizontalAlignment = Enums.EUITextHorizontalAlignment.Center,
            TextVerticalAlignment = Enums.EUITextVerticalAlignment.Center,
        })
    return setmetatable({ bar = bar, label = label, queue = view.new_queue() }, Methods)
end

function Methods:reset()
    self.queue = view.new_queue()
    self.lastSeq, self.current = nil, nil
    self.bar.Visible, self.label.Text = false, ""
end

function Methods:receive(events)
    local fresh = {}
    for _, event in ipairs(events) do
        if not self.lastSeq or event.seq > self.lastSeq then
            fresh[#fresh + 1] = event
            self.lastSeq = event.seq
        end
    end
    for _, item in ipairs(view.project_server_broadcasts(fresh)) do
        table.insert(self.queue.items, item)
    end
    self:tick(0)
end

function Methods:tick(seconds)
    local item = view.step_queue(self.queue, seconds)
    if item == self.current then return end
    self.current = item
    self.bar.Visible = item ~= nil
    if not item then
        self.label.Text = ""
        return
    end
    local parts = {}
    for index, segment in ipairs(item.segments) do
        local text = segment.text:gsub("#", "＃")
        parts[index] = "#f(c:" .. segment.color:sub(2) .. ")" .. text .. "#l"
    end
    self.label.Text = table.concat(parts)
end

return banner
