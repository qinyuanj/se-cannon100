local constants = require("common.core.constants")
local release_manifest = require("common.domain.release_manifest")
local runtime = require("client.host.runtime")
local ship_presentation = require("client.host.ship_presentation")
local shop_panel = require("client.host.shop_panel")
local combat_hud = require("client.host.combat_hud")
local reward_presenter = require("client.host.reward_presenter")
local skill_panel = require("client.host.skill_panel")
local revival_panel = require("client.host.revival_panel")
local sea_fog_fallback = require("client.host.sea_fog_fallback")

local seaFog = sea_fog_fallback.ensure()
local shipPresentation = ship_presentation.create()
local rewardPresenter = reward_presenter.new({ shipPresentation = shipPresentation })
local rewardHooks = reward_presenter.compose_runtime_hooks(rewardPresenter, shipPresentation.hooks)
local shopPanel = shop_panel.create()
local combatHud = combat_hud.new({ shipPresentation = shipPresentation })
local combatHooks = combat_hud.compose_runtime_hooks(combatHud, rewardHooks)
local skillPanel = skill_panel.create()
local skillHooks = skill_panel.compose_runtime_hooks(skillPanel, combatHooks)
local hooks = shop_panel.compose_runtime_hooks(shopPanel, skillHooks)
local revivalPanel = revival_panel.attach(shopPanel, hooks)

local releaseHandshake = release_manifest.build_handshake(constants.SIDES.CLIENT)
hooks.releaseHandshake = releaseHandshake
hooks.requireReleaseHandshake = true
local instance = runtime.start(hooks)

return {
  side = constants.SIDES.CLIENT,
  banner = instance.banner,
  runtime = instance,
  releaseHandshake = instance.releaseHandshake,
  releaseGate = instance.releaseGate,
  shipPresentation = shipPresentation,
  shopPanel = shopPanel,
  combatHud = combatHud,
  rewardPresenter = rewardPresenter,
  skillPanel = skillPanel,
  revivalPanel = revivalPanel,
  seaFog = seaFog,
}
