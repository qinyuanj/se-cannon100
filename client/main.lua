-- 客户端正常入口：自动启动 M0 同步、船体外观挂接与权威操控输入采集运行时。
local constants = require("common.m0.constants")
local runtime = require("client.host.runtime")
local ship_presentation = require("client.host.ship_presentation")

local shipPresentation = ship_presentation.create()
local instance = runtime.start(shipPresentation.hooks)

return {
  side = constants.SIDES.CLIENT,
  banner = instance.banner,
  runtime = instance,
  shipPresentation = shipPresentation,
}
