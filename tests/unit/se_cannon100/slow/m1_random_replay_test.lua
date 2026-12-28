local constants = require("common.core.constants")
local profile_schema = require("server.rules.profile_schema")
local profile_store = require("server.rules.profile_store")
local growth_ledger = require("server.rules.growth_ledger")
local datastore_fixture = require("tests.support.datastore_fixture")
local M = { DEFAULT_SEED = 20261228, DEFAULT_CASES = 24 }
local DATASTORE_NAME, TEST_SCOPE, ACCOUNT_KEY = "se_cannon100_random_replay", "random_replay_scope", "random_account"
local ISOLATION = { mapId = "random_replay_map", environment = "studio_test",
  dataStoreName = DATASTORE_NAME, testScope = TEST_SCOPE, testAccountAlias = "random_replay" }
local TOKENS = { "reward:r1:100:60", "reward:r2:400:300", "reward:r3:800:900", "reward:r1:0:60", "reward:r1:200:100", "reenter" }
local function equal(left, right)
  if type(left) ~= type(right) then return false end; if type(left) ~= "table" then return left == right end
  for key, value in pairs(left) do if not equal(value, right[key]) then return false end end
  for key in pairs(right) do if left[key] == nil then return false end end
  return true
end
local function pick(state, count)
  state.value = (state.value * 1103515245 + 12345) & 0x7fffffff
  return state.value % count + 1
end
local function fail(signature, detail) return false, { signature = signature, detail = detail } end
local function first_index(minimum) return minimum end
local function open_plot(backend, plot, now)
  local store = profile_store.new({ storage = backend:open_handle(DATASTORE_NAME, TEST_SCOPE, "writer:" .. plot), isolation = ISOLATION, leaseTtlSeconds = 600 })
  local acquired = store:acquire_entry({ accountKey = ACCOUNT_KEY, actorKind = constants.ACTOR_KINDS.PLAYER,
    entryId = "entry:" .. plot, ownerId = "owner:" .. plot, testAccountAlias = "random_replay" }, now)
  return store, acquired end
local function execute_action(ctx, token)
  local kind, id, xp, beri = token:match("^([^:]+):?([^:]*):?([^:]*):?(.*)$")
  if kind ~= "reward" then error("未知动作: " .. tostring(token)) end
  return ctx.ledger:credit_reward({ accountKey = ACCOUNT_KEY, entryId = ctx.entryId, eventType = "chest_reward",
    businessId = id, xpQuarters = tonumber(xp), beri = tonumber(beri) }, ctx.now)
end
local function reenter(ctx, backend)
  local old = profile_schema.deep_copy(ctx.store:get_active_lease(ACCOUNT_KEY).profile)
  local released = ctx.store:release_entry({ accountKey = ACCOUNT_KEY, entryId = ctx.entryId }, ctx.now)
  if not released.ok then return "reentry:release", released.reason end
  ctx.plot = ctx.plot + 1
  local store, rejoined = open_plot(backend, ctx.plot, ctx.now)
  if not rejoined.ok or rejoined.createdNew then return "reentry:acquire", rejoined.reason end
  local after = profile_schema.deep_copy(rejoined.profile)
  old.lease, old.revision, after.lease, after.revision = nil, nil, nil, nil
  if not equal(old, after) then return "reentry:state_changed" end
  ctx.store, ctx.entryId, ctx.ledger = store, "entry:" .. ctx.plot, growth_ledger.new({ profileStore = store, maxLevel = 32, rng = first_index })
end
local function run_sequence(tokens)
  local backend, ctx = datastore_fixture.new(), { now = 1000, plot = 1 }
  local store, acquired = open_plot(backend, 1, ctx.now)
  if not acquired.ok or not acquired.createdNew then return fail("setup:acquire", acquired.reason) end
  ctx.store, ctx.entryId, ctx.ledger = store, "entry:1", growth_ledger.new({ profileStore = store, maxLevel = 32, rng = first_index })
  local picked = ctx.ledger:choose_skill({ accountKey = ACCOUNT_KEY, entryId = ctx.entryId,
    businessId = "bootstrap:choice", choiceNumber = 1, skillId = 10 }, ctx.now)
  if not picked.ok then return fail("setup:choice", picked.reason) end
  ctx.now = ctx.now + 1
  for _, token in ipairs(tokens) do
    local lease = ctx.store:get_active_lease(ACCOUNT_KEY)
    if not lease then return fail("lease:missing", token) end
    if token == "reenter" then
      local signature, detail = reenter(ctx, backend)
      if signature then return fail(signature, token .. (detail and (" -> " .. detail) or "")) end
    else
      local called, result = pcall(execute_action, ctx, token)
      if not called then return fail("exception", token .. " -> " .. tostring(result)) end
      local nextLease = ctx.store:get_active_lease(ACCOUNT_KEY)
      if not nextLease then return fail("lease:lost", token) end
      local after, raw = nextLease.profile, backend:peek_raw(DATASTORE_NAME, TEST_SCOPE, nextLease.storageKey)
      if not equal(after, raw) then return fail("persistence:mismatch", token) end
      local before, changed, opId = lease.profile, not equal(lease.profile, after), result.opId
      if opId and before.processedOps[opId] and (not result.ok or not result.idempotentReplay or result.mutated or changed)
        then return fail("duplicate_op:" .. opId, token .. " -> " .. tostring(result.reason)) end
      if result.idempotentReplay and (changed or result.mutated) then return fail("replay_changed:" .. tostring(opId), token) end
      if (result.mutated == true) ~= changed or (result.mutated and after.revision ~= before.revision + 1)
        then return fail("mutation_contract:" .. tostring(opId), token) end
      local receipt = result.result or result.opResult
      if result.mutated and receipt and after.wallet.beriBalance - before.wallet.beriBalance ~= receipt.beriDelta
        then return fail("reward_delta:" .. tostring(opId), token) end
    end
    ctx.now = ctx.now + 1
  end
  return true
end
local function shrink(tokens, signature)
  for index = 1, #tokens do
    local candidate = {}
    for keep = 1, #tokens do if keep ~= index then candidate[#candidate + 1] = tokens[keep] end end
    local ok, failure = run_sequence(candidate)
    if not ok and failure.signature == signature then return shrink(candidate, signature) end
  end
  return tokens
end
local function evaluate(tokens, cfg, caseIndex)
  local ok, failure = run_sequence(tokens)
  if ok then return { ok = true, seed = cfg.seed or M.DEFAULT_SEED, cases = 1, steps = #tokens } end
  return { ok = false, seed = cfg.seed or M.DEFAULT_SEED, case = caseIndex,
    signature = failure.signature, detail = failure.detail,
    original = profile_schema.deep_copy(tokens), shrunk = shrink(tokens, failure.signature) }
end
function M.run(options)
  local cfg = type(options) == "table" and options or {}
  if cfg.sequence then
    local tokens = {}; for token in cfg.sequence:gmatch("[^,]+") do tokens[#tokens + 1] = token end
    return evaluate(tokens, cfg, 1)
  end
  local seed, cases = cfg.seed or M.DEFAULT_SEED, cfg.cases or M.DEFAULT_CASES
  local rng, steps = { value = seed & 0x7fffffff }, 0
  for caseIndex = 1, cases do
    local tokens = { "reward:r1:100:60", "reenter", "reward:r1:800:900" }
    for index = 4, 15 + pick(rng, 6) do tokens[index] = TOKENS[pick(rng, #TOKENS)] end
    local report = evaluate(tokens, cfg, caseIndex)
    if not report.ok then return report end
    steps = steps + #tokens
  end
  return { ok = true, seed = seed, cases = cases, steps = steps }
end
function M.format(report)
  if report.ok then return string.format("随机回归通过 seed=%s cases=%d steps=%d",
    tostring(report.seed or M.DEFAULT_SEED), report.cases, report.steps) end
  return table.concat({ string.format("随机回归失败 seed=%s case=%s signature=%s",
    tostring(report.seed), tostring(report.case), report.signature),
    "原序列=" .. table.concat(report.original, ","),
    "缩小序列=" .. table.concat(report.shrunk, ","), "详情=" .. tostring(report.detail) }, "\n")
end
local function cli(argv)
  local opts = {}
  for _, flag in ipairs(argv) do
    if flag == "--help" or flag == "-h" then
      print("用法: lua tests/unit/se_cannon100/slow/m1_random_replay_test.lua [--seed=N] [--cases=N] [--sequence=a,b,...]")
      return 0 end
    local key, value = flag:match("^%-%-(%w+)=(.+)$")
    assert(key and (key == "seed" or key == "cases" or key == "sequence"), "未知参数: " .. flag)
    opts[key] = key == "sequence" and value or assert(tonumber(value), "需要整数: " .. flag)
  end
  local report = M.run(opts)
  print(M.format(report))
  return report.ok and 0 or 1
end
if describe then
  describe("M1 第三层随机回归与 shrink", function()
    it("固定种子默认可重现，真实成长发奖交错业务号重放与重进并缩小子序列", function()
      local report = M.run()
      assert(report.ok, M.format(report))
    end)
  end)
else
  local ok, code = pcall(cli, arg or {})
  if not ok then error(code, 0) end
  os.exit(code)
end
return M
