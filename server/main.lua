-- 服务端正常入口：自动启动 M0 同步、唯一入场出船与账号主档持久化运行时。
local constants = require("common.m0.constants")
local runtime = require("server.host.runtime")
local datastore_bridge = require("server.host.datastore_bridge")

local profileBridge = datastore_bridge.new()
local instance = runtime.start(datastore_bridge.create_runtime_hooks(profileBridge))
profileBridge:bind_to_close(instance)

return {
  side = constants.SIDES.SERVER,
  banner = instance.banner,
  runtime = instance,
  profileBridge = profileBridge,
  profileStore = profileBridge.store,
}
