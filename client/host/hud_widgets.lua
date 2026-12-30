local layout = require("client.rules.hud_layout")

local widgets = {}
---@class HudWidgets
local Methods = {}
Methods.__index = Methods

-- 实机验证通过的方案 Y 控件素材真源（禁止再将 11018 圆形用于任何非正方形按钮/横条）
widgets.IMAGE_RECT = "official://image/11017"
widgets.IMAGE_ROUND_RECT = "official://image/11082"
widgets.IMAGE_CIRCLE = "official://image/11018"
widgets.IMAGE_PLAQUE = "official://image/10104"
widgets.IMAGE_BOOKMARK_GOLD = "official://image/16346"
widgets.IMAGE_FADE_STRIP = "official://image/15009"
widgets.IMAGE_CURRENCY_BAR = "official://image/16167"
widgets.IMAGE_STRIPE_GOLD = "official://image/10045"
widgets.IMAGE_STATUS_STRIP = "official://image/11099"
widgets.IMAGE_AURA = "official://image/11064"
widgets.IMAGE_RING_GLOW = "official://image/16442"
widgets.IMAGE_CD_RING = "official://image/30013"
widgets.IMAGE_CROWN = "official://image/11000"
widgets.IMAGE_COIN = "official://image/16883"
widgets.IMAGE_DIAMOND = "official://image/16621"
widgets.IMAGE_AUTO_AIM = "official://image/10008"
widgets.IMAGE_RAM_ICON = "official://image/14180"
widgets.IMAGE_REPAIR_ICON = "official://image/14118"
widgets.IMAGE_SPRINT_ICON = "official://image/14050"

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

---计算 11082 安全像素九宫格边距，防止边距之和达到或超过控件最小边。
---@param width number
---@param height number
---@param baseMargin number|nil
---@return any|nil
function widgets.nine_slice(width, height, baseMargin)
    if not Vector4 or type(Vector4.New) ~= "function" then
        return nil
    end
    local minEdge = math.min(math.abs(width or 0), math.abs(height or 0))
    local margin = math.max(1, math.min(baseMargin or 18, math.floor(minEdge * 0.4)))
    return Vector4.New(margin, margin, margin, margin)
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
    props.Anchor = props.Anchor or Vector2.New(0, 1)
    props.Position = props.Position or Vector2.New(x * scale, parent.Size.y - y * scale)
    props.Size = props.Size or Vector2.New(width * scale, height * scale)
    props.TouchEnabled = props.TouchEnabled == true
    props.Visible = props.Visible ~= false
    if kind == "EUIImage" and not props.Image then props.Image = widgets.IMAGE_RECT end
    return assert(self.hud.world:CreateUnit(kind, props), name)
end

function Methods:label(parent, name, x, y, width, height, text, size, color, opts)
    opts = opts or {}
    local hAlign = opts.align or (Enums and Enums.EUITextHorizontalAlignment and Enums.EUITextHorizontalAlignment.Center)
    local vAlign = Enums and Enums.EUITextVerticalAlignment and Enums.EUITextVerticalAlignment.Center
    local outlineEnabled = opts.outline ~= false
    local props = {
        Text = text,
        FontSize = layout.scaled_font(size, self.scale),
        TextColor = color or self.colors.TXT_PRIMARY,
        TextHorizontalAlignment = hAlign,
        TextVerticalAlignment = vAlign,
        OutlineEnabled = outlineEnabled,
        OutlineColor = opts.outlineColor or self.colors.OUTLINE_DARK,
        OutlineWidth = opts.outlineWidth or 2,
    }
    return self:node(parent, "EUITextLabel", name, x, y, width, height, props)
end

---通用圆角矩形按钮：统一使用 11082 + 安全像素九宫格（彻底告别 11018 拉伸非正方形按钮）。
function Methods:button(parent, name, x, y, width, height, text, click, opts)
    opts = opts or {}
    local image = opts.image or widgets.IMAGE_ROUND_RECT
    local scaledW, scaledH = width * self.scale, height * self.scale
    local props = {
        NormalImage = image, PressImage = opts.pressImage or image, DisableImage = opts.disableImage or image,
        ButtonText = text or "",
        ButtonTextFontSize = layout.scaled_font(opts.fontSize or 22, self.scale),
        ButtonTextColor = opts.textColor or self.colors.TXT_DARK,
        ButtonDisableColor = opts.disableColor or self.colors.TXT_SECONDARY,
        ButtonNormalColor = opts.normalColor or self.hud.colors.cyan,
        ButtonPressColor = opts.pressColor or self.colors.ACCENT_BLUE,
        TouchEnabled = true, SwallowTouchEnabled = true, Disabled = false,
    }
    if opts.nineSlice ~= false and image == widgets.IMAGE_ROUND_RECT then
        local stretch = widgets.nine_slice(scaledW, scaledH, opts.sliceMargin or 18)
        if stretch then
            props.StretchArea = stretch
            props.StretchAreaPercentEnabled = false
        end
    end
    local button = self:node(parent, "EUIButton", name, x, y, width, height, props)
    button.Anchor = Vector2.New(0.5, 0.5)
    button.Position = Vector2.New((x + width / 2) * self.scale, parent.Size.y - (y + height / 2) * self.scale)
    if click then
        self.hud:_listen(button.OnTouchBegan, function() self.hud:_interrupt_input() end)
        self.hud:_listen(button.OnClicked, click)
    end
    return button
end

function Methods:button_rect(parent, rect, container, text, click, opts)
    return self:button(parent, rect.name, (rect.x - container.x) / self.scale, (rect.y - container.y) / self.scale,
        rect.width / self.scale, rect.height / self.scale, text, click, opts)
end

---方案 Y 古铜切角牌匾按钮（10104 原比例零拉伸，左嵌 1:1 图标 + 右侧粗描边文字）。
function Methods:plaque_button(parent, rect, container, text, iconUri, tintHex, click)
    local x = (rect.x - container.x) / self.scale
    local y = (rect.y - container.y) / self.scale
    local w, h = rect.width / self.scale, rect.height / self.scale
    local tint = tintHex and widgets.color(tintHex) or self.colors.NAME_NORMAL
    local button = self:button(parent, rect.name, x, y, w, h, "", click, {
        image = widgets.IMAGE_PLAQUE,
        normalColor = tint,
        pressColor = self.colors.ACCENT_GOLD,
        textColor = self.colors.TXT_PRIMARY,
        nineSlice = false,
    })
    if iconUri then
        local iconSize = math.floor(h * 0.55)
        self:node(button, "EUIImage", "img_" .. rect.name,
            w * 0.19 - iconSize * 0.5, (h - iconSize) * 0.5, iconSize, iconSize, {
                Image = iconUri, Color = self.colors.NAME_NORMAL,
            })
    end
    local textX = iconUri and (w * 0.34) or 0
    local textW = iconUri and (w * 0.64) or w
    self:label(button, "label_" .. rect.name, textX, 0, textW, h, text, layout.FONT_BASE.ENTRY_LABEL,
        self.colors.TXT_PRIMARY, { outlineWidth = 3 })
    return button
end

---#129 2A 去双层套圈正圆按钮：按钮本体保持纯白以阻断 SE EUIButton 级联乘黑子节点，底层独立圆环承载边框色。
function Methods:circle_button(parent, rect, container, click, opts)
    opts = opts or {}
    local w = rect.width / self.scale
    local h = rect.height / self.scale
    local size = math.min(w, h)
    local x = (rect.x - container.x) / self.scale + (w - size) * 0.5
    local y = (rect.y - container.y) / self.scale + (h - size) * 0.5
    local pureWhite = self.colors.NAME_NORMAL
    local button = self:button(parent, rect.name, x, y, size, size, "", click, {
        image = widgets.IMAGE_CIRCLE,
        normalColor = pureWhite,
        pressColor = self.colors.CREAM_HIGHLIGHT,
        disableColor = Color.New(242, 242, 242, 255),
        textColor = opts.textColor or self.colors.TXT_PRIMARY,
        nineSlice = false,
    })
    local ringBg = self:node(button, "EUIImage", "img_" .. rect.name .. "_ring", -1, -1, size + 2, size + 2, {
        Image = widgets.IMAGE_CIRCLE,
        Color = opts.normalColor or self.colors.BORDER_WOOD_DARK,
    })
    return button, ringBg
end

function Methods:list(parent, name, x, y, width, height, scroll)
    return self:node(parent, "EUIListView", name, x, y, width, height, {
        ScrollDirection = Enums.EUIScrollDirection.Vertical, ItemsMargin = 0,
        BackgroundImage = widgets.IMAGE_RECT, BackgroundOpacity = 0,
        ClippingEnabled = true, ScrollEnabled = scroll, TouchEnabled = scroll,
    })
end

function Methods:cooldown(button, name, ratio)
    local w, h = button.Size.x / self.scale, button.Size.y / self.scale
    local size = math.min(w, h) * (ratio or 0.96)
    return self:node(button, "EUIProgressTimer", name, (w - size) / 2, (h - size) / 2, size, size, {
        Image = widgets.IMAGE_CD_RING, Percent = 0, Color = self.hud.colors.ringMask, Visible = false,
    })
end

function widgets.update_cooldown(ring, remaining, total)
    ring.Visible = remaining > 0.02
    ring.Percent = math.min(100, remaining / math.max(1, total) * 100)
end

function Methods:modal(parent, name, width, height)
    local x = (parent.Size.x / self.scale - width) / 2
    local y = (parent.Size.y / self.scale - height) / 2
    local stretch = widgets.nine_slice(width * self.scale, height * self.scale, 18)
    local props = {
        Image = widgets.IMAGE_ROUND_RECT,
        Color = self.colors.BG_PANEL, LocalZOrder = 101, TouchEnabled = true, SwallowTouchEnabled = true,
        Visible = false,
    }
    if stretch then
        props.StretchArea = stretch
        props.StretchAreaPercentEnabled = false
    end
    return self:node(parent, "EUIImage", name, x, y, width, height, props)
end

return widgets
