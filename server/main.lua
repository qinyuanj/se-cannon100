-- 服务端正常入口：自动启动 M0 同步、唯一入场出船与简化船体权威操控运行时。
local constants = require("common.m0.constants")
local runtime = require("server.host.runtime")
local ship_body = require("server.host.ship_body")

local shipBody = ship_body.create()
local instance = runtime.start(shipBody.hooks)

return {
  side = constants.SIDES.SERVER,
  banner = instance.banner,
  runtime = instance,
  shipBody = shipBody,
}
