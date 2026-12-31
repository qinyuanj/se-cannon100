local official_catalog = require("common.assets.official_catalog")

local local_sfx = {}
local Methods = {}
Methods.__index = Methods

local DEFAULT_VOLUME = 55
local DEFAULT_DEBOUNCE = 0.15

local function resolve_sound_service(explicit)
  if explicit ~= nil then return explicit end
  local ok, service = pcall(function()
    return game:GetService("SoundService")
  end)
  return ok and service or nil
end

function local_sfx.new(options)
  options = options or {}
  return setmetatable({
    soundService = resolve_sound_service(options.soundService),
    volume = options.volume or DEFAULT_VOLUME,
    debounce = options.debounce or DEFAULT_DEBOUNCE,
    lastPlayedAt = {},
  }, Methods)
end

function Methods:play(key, now, volume)
  local entry = official_catalog.get_entry(key)
  local uri = entry and entry.assetUri or nil
  if not uri or not self.soundService then return false end
  now = type(now) == "number" and now or 0
  local last = self.lastPlayedAt[key]
  if last ~= nil and now >= last and now - last < self.debounce - 1e-9 then
    return false
  end
  local ok = pcall(function()
    self.soundService:PlayLocalSound(uri, volume or self.volume, 1)
  end)
  if not ok then return false end
  self.lastPlayedAt[key] = now
  return true
end

return local_sfx
