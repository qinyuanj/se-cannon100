-- 客户端正常入口：自动启动 M0 同步、船体外观挂接、操控输入采集与两件样品最小商店入口。
local constants = require("common.m0.constants")
local runtime = require("client.host.runtime")
local ship_presentation = require("client.host.ship_presentation")
local shop_panel = require("client.host.shop_panel")

local shipPresentation = ship_presentation.create()
local shopPanel = shop_panel.create()
local instance = runtime.start(shop_panel.compose_runtime_hooks(shopPanel, shipPresentation.hooks))

return {
  side = constants.SIDES.CLIENT,
  banner = instance.banner,
  runtime = instance,
  shipPresentation = shipPresentation,
  shopPanel = shopPanel,
}
