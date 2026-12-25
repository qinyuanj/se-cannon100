-- 客户端正常入口：自动启动 M0 同步与表现挂接运行时。
local constants = require("common.m0.constants")
local runtime = require("client.host.runtime")

local instance = runtime.start()

return {
  side = constants.SIDES.CLIENT,
  banner = instance.banner,
  runtime = instance,
}
