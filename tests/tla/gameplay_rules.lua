-- 用实际 Lua 计算转移参数，模型中的验收期望独立保留。
local pickups = require("server.rules.pickups")
local kills = require("server.rules.kill_settlement")
local revival = require("server.rules.revival")
local scene = require("common.domain.scene_config").get_scene()

local function boolean(value)
  return value and "TRUE" or "FALSE"
end

local function reward(streak)
  local result = kills.reward_for_victim(2, streak)
  return string.format("[bounty |-> %d, beri |-> %d, xpQ |-> %d]", result.frozenBounty, result.beri, result.xpQuarters)
end

local sea = pickups.new({ idPrefix = "test" }, scene)
local first = sea.sites[1].object
local site = assert(pickups.claim_chest(sea, first, 1))
local delay = site.respawnAt - 1
local rejected = pickups.claim_chest(sea, first, 2) == nil
pickups.respawn_chest(sea, site, site.respawnAt)
local stale = pickups.claim_chest(sea, first, 1 + delay) == nil

local shooters = { "B", "A", "B" }
print("---- MODULE LuaRules ----")
print(string.format("TieWinners == <<%q, %q>>",
  pickups.winner_by_batch(shooters, 1), pickups.winner_by_batch(shooters, 2)))
print("ChestDelay == " .. delay)
print("RejectRepeat == " .. boolean(rejected))
print("RejectPrevious == " .. boolean(stale))
print("PriorReward == " .. reward(2))
print("RejoinReward == " .. reward(0))
local paused = { reviveAtSeconds = 20, pausedAtSeconds = 18, status = "pending" }
print("HoldSeconds == " .. revival.remaining_seconds(paused, 21))
print("====")
