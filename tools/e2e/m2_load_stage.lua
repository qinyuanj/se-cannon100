-- 仅内嵌到 Studio 临时入口，首笔建档即写入通过正式选卡生成的成长状态。
local function full_growth()
  local growth = require("common.domain.growth")
  local function first(low) return low end
  local xp = growth.level_info(growth.MAX_LEVEL).totalXp
  local value = assert(growth.grant_xp(growth.new(), xp * 4, first).growth)
  while growth.pending_count(value) > 0 do
    value = assert(growth.choose(value, value.choices[1], first).growth)
  end
  assert(growth.hull_tier(value.skills, value.level) == 7)
  return value
end

return function(engine, bridge, full, persistent)
  local run = engine:GetService("RunService")
  assert(run:IsStudio() and run:IsServer() and bridge.isolation.testScope:match("^m1_contest_load%w+$"))
  if persistent then
    assert(bridge.store.persistent, "持久隔离档不可用")
  elseif bridge.store.persistent then
    bridge.store = require("server.rules.profile_store").new({ isolation = bridge.isolation })
  end
  local seed = full and full_growth()
  local schema = require("server.rules.profile_schema")
  local storage = bridge.store.storage
  local update = storage.update
  local stats = { writes = 0, created = 0, aimWrites = 0, returned = 0, empty = 0,
    writeErrors = 0, writing = 0, lastError = "none", releaseAttempts = 0, releaseRetries = 0, releaseFailures = 0 }
  bridge.loadStats = stats
  function storage.update(key, transform)
    stats.writes = stats.writes + 1
    local attempt = stats.writes
    stats.writing = stats.writing + 1
    local created, unlocked
    local ok, value, keyInfo = pcall(update, key, function(current, info)
      local draft = transform(current, info)
      created = current == nil and draft ~= nil
      unlocked = current and draft and not current.entitlements.autoAimOwned and draft.entitlements.autoAimOwned
      if created and seed then
        draft.growth = schema.deep_copy(seed)
        local safeRevives = 20
        draft.reviveCounts.revive_safe = safeRevives
        draft.entitlements.creditedCounts.revive_safe = safeRevives
        draft.entitlements.packs.starter_pack = { shown = true, purchased = false, granted = false }
      end
      return draft
    end)
    stats.writing = stats.writing - 1
    if not ok then
      stats.writeErrors = stats.writeErrors + 1
      stats.lastError = tostring(value):gsub("%s+", "_"):sub(1, 180)
      print("M2_LOAD_WRITE error=" .. stats.lastError .. " attempt=" .. attempt)
      error(value, 0)
    elseif value == nil then
      stats.empty = stats.empty + 1
    else
      stats.returned = stats.returned + 1
      if created then stats.created = stats.created + 1 end
      if unlocked then stats.aimWrites = stats.aimWrites + 1 end
    end
    return value, keyInfo
  end
  local released, release = {}, bridge.store.release_entry
  function bridge.store:release_entry(params, ...)
    stats.releaseAttempts = stats.releaseAttempts + 1
    if released[params.entryId] then stats.releaseRetries = stats.releaseRetries + 1 end
    released[params.entryId] = true
    local result = release(self, params, ...)
    if not result.ok then stats.releaseFailures = stats.releaseFailures + 1 end
    return result
  end
end
