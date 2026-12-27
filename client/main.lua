local constants = require("common.m0.constants")
local runtime = require("client.host.runtime")
local ship_presentation = require("client.host.ship_presentation")
local shop_panel = require("client.host.shop_panel")
local combat_hud = require("client.host.combat_hud")

local shipPresentation = ship_presentation.create()
local shopPanel = shop_panel.create()
local combatHud = combat_hud.new({ shipPresentation = shipPresentation })
local combatHooks = combat_hud.compose_runtime_hooks(combatHud, shipPresentation.hooks)
local instance = runtime.start(shop_panel.compose_runtime_hooks(shopPanel, combatHooks))

return {
  side = constants.SIDES.CLIENT,
  banner = instance.banner,
  runtime = instance,
  shipPresentation = shipPresentation,
  shopPanel = shopPanel,
  combatHud = combatHud,
}
