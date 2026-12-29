local layout = require("client.rules.hud_layout")

local widgets = {}
---@class HudWidgets
local Methods = {}
Methods.__index = Methods

function widgets.remove(node)
    node.Visible = false
    node:RemoveFromParent()
    -- 部分宿主会在移出节点树时直接释放底层节点。
    pcall(function() node:Destroy() end)
end

function widgets.color(hex, alpha)
    return Color.New(tonumber(hex:sub(2, 3), 16), tonumber(hex:sub(4, 5), 16),
        tonumber(hex:sub(6, 7), 16), alpha or 255)
end

function widgets.Init(hud, screen)
    local geometry = layout.compute_layout(screen.x, screen.y)
    local colors = {}
    for name, value in pairs(layout.STYLE) do
        if type(value) == "string" then colors[name] = widgets.color(value) end
    end
    return setmetatable({
        hud = hud, geometry = geometry, scale = geometry.screen.scale, colors = colors,
    }, Methods)
end

-- #71 的矩形为屏幕左上角像素坐标，面板内控件用等比缩放前的局部坐标。
function Methods:rect(parent, kind, rect, container, props)
    local x = rect.x - (container and container.x or 0)
    local y = rect.y - (container and container.y or 0)
    return self:node(parent, kind, rect.name, x / self.scale, y / self.scale,
        rect.width / self.scale, rect.height / self.scale, props)
end

function Methods:node(parent, kind, name, x, y, width, height, props)
    local scale = self.scale
    props = props or {}
    props.Name, props.Parent = name, parent
    props.Anchor = Vector2.New(0, 1)
    props.Position = Vector2.New(x * scale, parent.Size.y - y * scale)
    props.Size = Vector2.New(width * scale, height * scale)
    props.TouchEnabled = props.TouchEnabled == true
    props.Visible = props.Visible ~= false
    if kind == "EUIImage" and not props.Image then props.Image = "official://image/11017" end
    return assert(self.hud.world:CreateUnit(kind, props), name)
end

function Methods:label(parent, name, x, y, width, height, text, size, color)
    return self:node(parent, "EUITextLabel", name, x, y, width, height, {
        Text = text, FontSize = math.floor(size * self.scale + 0.5),
        TextColor = color or self.colors.TXT_PRIMARY,
        TextHorizontalAlignment = Enums.EUITextHorizontalAlignment.Center,
        TextVerticalAlignment = Enums.EUITextVerticalAlignment.Center,
    })
end

function Methods:button(parent, name, x, y, width, height, text, click)
    local image = "official://image/11018"
    local button = self:node(parent, "EUIButton", name, x, y, width, height, {
        NormalImage = image, PressImage = image, DisableImage = image,
        ButtonText = text, ButtonTextFontSize = math.floor(21 * self.scale + 0.5),
        ButtonTextColor = self.colors.BG_SEA_DEEP, ButtonDisableColor = self.colors.TXT_SECONDARY,
        ButtonNormalColor = self.hud.colors.cyan, ButtonPressColor = self.colors.ACCENT_BLUE,
        TouchEnabled = true, SwallowTouchEnabled = true, Disabled = false,
    })
    button.Anchor = Vector2.New(0.5, 0.5)
    button.Position = Vector2.New((x + width / 2) * self.scale, parent.Size.y - (y + height / 2) * self.scale)
    if click then
        self.hud:_listen(button.OnTouchBegan, function() self.hud:_interrupt_input() end)
        self.hud:_listen(button.OnClicked, click)
    end
    return button
end

function Methods:button_rect(parent, rect, container, text, click)
    return self:button(parent, rect.name, (rect.x - container.x) / self.scale, (rect.y - container.y) / self.scale,
        rect.width / self.scale, rect.height / self.scale, text, click)
end

function Methods:list(parent, name, x, y, width, height, scroll)
    return self:node(parent, "EUIListView", name, x, y, width, height, {
        ScrollDirection = Enums.EUIScrollDirection.Vertical, ItemsMargin = 0,
        BackgroundImage = "official://image/11017", BackgroundOpacity = 0,
        ClippingEnabled = true, ScrollEnabled = scroll, TouchEnabled = scroll,
    })
end

function Methods:cooldown(button, name)
    local w, h = button.Size.x / self.scale, button.Size.y / self.scale
    local size = math.min(w, h)
    return self:node(button, "EUIProgressTimer", name, (w - size) / 2, (h - size) / 2, size, size, {
        Image = "official://image/30013", Percent = 0, Color = self.hud.colors.ringMask, Visible = false,
    })
end

function widgets.update_cooldown(ring, remaining, total)
    ring.Visible = remaining > 0.02
    ring.Percent = math.min(100, remaining / math.max(1, total) * 100)
end

function Methods:modal(parent, name, width, height)
    local x = (parent.Size.x / self.scale - width) / 2
    local y = (parent.Size.y / self.scale - height) / 2
    return self:node(parent, "EUIImage", name, x, y, width, height, {
        Color = self.colors.BG_PANEL, LocalZOrder = 101, TouchEnabled = true, SwallowTouchEnabled = true,
        Visible = false,
    })
end

return widgets
