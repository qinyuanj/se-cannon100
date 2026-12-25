-- 服务端正常入口：自动启动 M0 同步与唯一入场出船运行时。
local constants = require("common.m0.constants")
local runtime = require("server.host.runtime")

local instance = runtime.start()

return {
  side = constants.SIDES.SERVER,
  banner = instance.banner,
  runtime = instance,
}
