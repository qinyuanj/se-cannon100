-- 架构守卫引擎全覆盖测试（编译校验、合成图负向测试、词法边界、policy.edn 投影与 arch-parity）。
local json = require("dkjson")
local fs = require("tests.support.fs_fixture")
local arch_policy = require("tools.arch_policy")
local levels = require("tools.arch_policy.levels")
local scan = require("tools.arch_policy.scan")
local cycles = require("tools.arch_policy.cycles")
local uml_policy_guard = require("tools.arch_policy.uml_policy_guard")
local arch_parity = require("tools.arch_parity")
local exit_code = require("tools.exit_code")

local ROOT = fs.repo_root()

local function deep_copy(value)
  if type(value) ~= "table" then return value end
  local out = {}
  for k, v in pairs(value) do
    out[k] = deep_copy(v)
  end
  return out
end

local function load_repo_policy_inputs()
  local policy_raw = assert(fs.slurp(ROOT .. "/tools/arch_policy/policy.json"))
  local levels_raw = assert(fs.slurp(ROOT .. "/tools/arch_policy/levels.edn"))
  local policy_tbl = assert(json.decode(policy_raw))
  return policy_tbl, levels_raw
end

local function has_violation(res, kind, predicate)
  for _, v in ipairs(res.violations or {}) do
    if v.kind == kind and (predicate == nil or predicate(v)) then
      return true, v
    end
  end
  return false, nil
end

describe("tools.arch_policy 架构守卫", function()
  local compiled

  before_each(function()
    local err
    compiled, err = arch_policy.load(ROOT)
    assert.is_truthy(compiled, tostring(err))
  end)

  describe("元守卫与真实配置完备性", function()
    it("真实 policy.json 与 levels.edn 编译通过，含 R1–R6 全部必需规则且零豁免", function()
      local policy_tbl = load_repo_policy_inputs()
      assert.are.same({}, policy_tbl.cycle_allowlist)
      assert.are.same({}, policy_tbl.edge_allowlist)

      for _, req_id in ipairs(arch_policy.REQUIRED_FORBIDDEN_RULE_IDS) do
        assert.is_true(compiled.forbidden_rule_ids[req_id], "缺少必需规则: " .. req_id)
      end

      assert.are.equal(6, #compiled.level_groups)
      assert.are.equal(1, compiled.groups["common.assets"].rank)
      assert.are.equal(1, compiled.groups["common.core"].rank)
      assert.are.equal(2, compiled.groups["common.domain"].rank)
      assert.are.equal(3, compiled.groups["common.protocol"].rank)
      assert.are.equal(4, compiled.groups["client.rules"].rank)
      assert.are.equal(4, compiled.groups["server.rules"].rank)
      assert.are.equal(5, compiled.groups["client.host"].rank)
      assert.are.equal(5, compiled.groups["server.host"].rank)
      assert.are.equal(5, compiled.groups["common.packages.spoke"].rank)
      assert.are.equal(5, compiled.groups["data"].rank)
      assert.are.equal(6, compiled.groups["client.main"].rank)
      assert.are.equal(6, compiled.groups["server.main"].rank)
    end)

    it("全正向合法合成图通过零违例", function()
      local graph = {
        modules = {
          "common.assets.official_catalog",
          "common.core.constants",
          "common.domain.ship_stats",
          "common.protocol.combat_protocol",
          "client.rules.combat_view",
          "server.rules.battle",
          "client.host.runtime",
          "server.host.runtime",
          "client.main",
          "server.main",
        },
        internal_edges = {
          { from = "common.domain.ship_stats", to = "common.core.constants" },
          { from = "common.domain.ship_stats", to = "common.assets.official_catalog" },
          { from = "common.protocol.combat_protocol", to = "common.domain.ship_stats" },
          { from = "client.rules.combat_view", to = "common.protocol.combat_protocol" },
          { from = "server.rules.battle", to = "common.protocol.combat_protocol" },
          { from = "client.host.runtime", to = "client.rules.combat_view" },
          { from = "server.host.runtime", to = "server.rules.battle" },
          { from = "client.main", to = "client.host.runtime" },
          { from = "server.main", to = "server.host.runtime" },
        },
        foreign_edges = {
          { from = "client.host.runtime", to = "common.packages.spoke.api" },
          { from = "client.host.runtime", to = "data.CustomAsset" },
        },
        dynamic_requires = {},
      }
      local res = arch_policy.check_graph(compiled, graph)
      assert.is_true(res.ok)
      assert.are.same({}, res.violations)
    end)
  end)

  describe("反向边层序违例", function()
    local reverse_cases = {
      {
        label = "common.core -> common.domain",
        modules = { "common.core.constants", "common.domain.ship_stats" },
        edge = { from = "common.core.constants", to = "common.domain.ship_stats" },
      },
      {
        label = "common.domain -> common.protocol",
        modules = { "common.domain.battle", "common.protocol.combat_protocol" },
        edge = { from = "common.domain.battle", to = "common.protocol.combat_protocol" },
      },
      {
        label = "server.rules -> server.host",
        modules = { "server.rules.battle", "server.host.runtime" },
        edge = { from = "server.rules.battle", to = "server.host.runtime" },
      },
      {
        label = "client.host -> client.main",
        modules = { "client.host.runtime", "client.main" },
        edge = { from = "client.host.runtime", to = "client.main" },
      },
    }

    for _, case in ipairs(reverse_cases) do
      it("拦截反向边: " .. case.label, function()
        local res = arch_policy.check_graph(compiled, {
          modules = case.modules,
          internal_edges = { case.edge },
        })
        assert.is_false(res.ok)
        local found = has_violation(res, "layer_violation", function(v)
          return v.from == case.edge.from and v.to == case.edge.to
        end)
        assert.is_true(found)
      end)
    end
  end)

  describe("显式禁向依赖 R1–R6", function()
    local forbidden_cases = {
      {
        label = "R1 client.rules -> server.rules",
        rule = "R1_no_cross_realm",
        modules = { "client.rules.a", "server.rules.b" },
        internal = { { from = "client.rules.a", to = "server.rules.b" } },
      },
      {
        label = "R1 client.host -> server.rules",
        rule = "R1_no_cross_realm",
        modules = { "client.host.a", "server.rules.b" },
        internal = { { from = "client.host.a", to = "server.rules.b" } },
      },
      {
        label = "R1 server.host -> client.host",
        rule = "R1_no_cross_realm",
        modules = { "server.host.a", "client.host.b" },
        internal = { { from = "server.host.a", to = "client.host.b" } },
      },
      {
        label = "R2 server.host -> common.packages.spoke.api",
        rule = "R2_spoke_facade_only",
        modules = { "server.host.a" },
        foreign = { { from = "server.host.a", to = "common.packages.spoke.api" } },
      },
      {
        label = "R2 client.host -> common.packages.spoke.core.signal",
        rule = "R2_spoke_facade_only",
        modules = { "client.host.a" },
        foreign = { { from = "client.host.a", to = "common.packages.spoke.core.signal" } },
      },
      {
        label = "R2 client.rules -> common.packages.spoke.api",
        rule = "R2_spoke_facade_only",
        modules = { "client.rules.a" },
        foreign = { { from = "client.rules.a", to = "common.packages.spoke.api" } },
      },
      {
        label = "R3 client.rules -> data.CustomAsset",
        rule = "R3_data_client_host_only",
        modules = { "client.rules.a" },
        foreign = { { from = "client.rules.a", to = "data.CustomAsset" } },
      },
      {
        label = "R3 server.host -> data.Prefab",
        rule = "R3_data_client_host_only",
        modules = { "server.host.a" },
        foreign = { { from = "server.host.a", to = "data.Prefab" } },
      },
      {
        label = "R3 client.main -> data.CustomAsset",
        rule = "R3_data_client_host_only",
        modules = { "client.main" },
        foreign = { { from = "client.main", to = "data.CustomAsset" } },
      },
      {
        label = "R4 server.main -> server.rules.battle",
        rule = "R4_thin_composition_root",
        modules = { "server.main", "server.rules.battle" },
        internal = { { from = "server.main", to = "server.rules.battle" } },
      },
      {
        label = "R4 client.main -> client.rules.combat_view",
        rule = "R4_thin_composition_root",
        modules = { "client.main", "client.rules.combat_view" },
        internal = { { from = "client.main", to = "client.rules.combat_view" } },
      },
      {
        label = "R5 common.core.constants -> common.assets.official_catalog",
        rule = "R5_substrate_isolation",
        modules = { "common.core.constants", "common.assets.official_catalog" },
        internal = { { from = "common.core.constants", to = "common.assets.official_catalog" } },
      },
      {
        label = "R5 common.assets.official_catalog -> common.core.constants",
        rule = "R5_substrate_isolation",
        modules = { "common.assets.official_catalog", "common.core.constants" },
        internal = { { from = "common.assets.official_catalog", to = "common.core.constants" } },
      },
      {
        label = "R6 common.domain.foo -> tools.cli",
        rule = "R6_no_tools_or_editor_api",
        modules = { "common.domain.foo" },
        foreign = { { from = "common.domain.foo", to = "tools.cli" } },
      },
      {
        label = "R6 client.host.foo -> EggyEditorAPI",
        rule = "R6_no_tools_or_editor_api",
        modules = { "client.host.foo" },
        foreign = { { from = "client.host.foo", to = "EggyEditorAPI" } },
      },
      {
        label = "R6 common.core.foo -> EggyAPI",
        rule = "R6_no_tools_or_editor_api",
        modules = { "common.core.foo" },
        foreign = { { from = "common.core.foo", to = "EggyAPI" } },
      },
      {
        label = "R6 server.rules.foo -> os",
        rule = "R6_no_tools_or_editor_api",
        modules = { "server.rules.foo" },
        foreign = { { from = "server.rules.foo", to = "os" } },
      },
    }

    for _, case in ipairs(forbidden_cases) do
      it("拦截 " .. case.label, function()
        local res = arch_policy.check_graph(compiled, {
          modules = case.modules,
          internal_edges = case.internal or {},
          foreign_edges = case.foreign or {},
        })
        assert.is_false(res.ok)
        local found = has_violation(res, "forbidden_dependency", function(v)
          return v.rule == case.rule
        end)
        assert.is_true(found, "期望触发规则 " .. case.rule)
      end)
    end
  end)

  describe("全父命名空间视图投影环与过期豁免", function()
    it("无文件级直接环但存在父命名空间投影环时必打红并给出因果文件边与最小反馈边", function()
      local graph = {
        modules = {
          "common.domain.a.x",
          "common.domain.a.w",
          "common.domain.b.y",
          "common.domain.b.z",
        },
        internal_edges = {
          { from = "common.domain.a.x", to = "common.domain.b.y" },
          { from = "common.domain.b.z", to = "common.domain.a.w" },
        },
      }
      local res = arch_policy.check_graph(compiled, graph)
      assert.is_false(res.ok)
      assert.is_false(has_violation(res, "projection_cycle", function(v)
        return v.view == "file_level"
      end))
      local found, cyc = has_violation(res, "projection_cycle", function(v)
        return v.view == "parent:common.domain"
      end)
      assert.is_true(found)
      assert.are.same({ "common.domain.a", "common.domain.b" }, cyc.nodes)
      assert.are.equal(2, #cyc.causal_edges)
      assert.are.equal(1, #cyc.feedback_edges)
      assert.are.equal(1, #cyc.feedback_edges[1].file_edges)

      local found_depth3 = has_violation(res, "projection_cycle", function(v)
        return v.view == "depth_3_global"
      end)
      assert.is_true(found_depth3)
    end)

    it("二级命名空间投影环（common.a.x -> common.b.y & common.b.z -> common.a.w）在 parent:common 与 depth_2_global 均被检出", function()
      local detected = cycles.detect_all(
        { "common.a.x", "common.a.w", "common.b.y", "common.b.z" },
        {
          { from = "common.a.x", to = "common.b.y" },
          { from = "common.b.z", to = "common.a.w" },
        }
      )
      local views = {}
      for _, c in ipairs(detected) do views[c.view] = c end
      assert.is_nil(views["file_level"])
      assert.is_truthy(views["parent:common"])
      assert.is_truthy(views["depth_2_global"])
      assert.are.same({ "common.a", "common.b" }, views["parent:common"].nodes)
    end)

    it("文件级直接环在 file_level 视图被检出", function()
      local res = arch_policy.check_graph(compiled, {
        modules = { "server.rules.alpha", "server.rules.beta" },
        internal_edges = {
          { from = "server.rules.alpha", to = "server.rules.beta" },
          { from = "server.rules.beta", to = "server.rules.alpha" },
        },
      })
      assert.is_false(res.ok)
      assert.is_true(has_violation(res, "projection_cycle", function(v)
        return v.view == "file_level"
      end))
    end)

    it("未命中的 cycle_allowlist 与 edge_allowlist 必触发 stale_allowlist", function()
      local policy_tbl, levels_raw = load_repo_policy_inputs()
      policy_tbl.edge_allowlist = { { from = "server.main", to = "server.rules.ghost" } }
      policy_tbl.cycle_allowlist = { { view = "file_level", nodes = { "server.rules.a", "server.rules.b" } } }
      local custom = assert(arch_policy.compile(policy_tbl, levels_raw))
      local res = arch_policy.check_graph(custom, {
        modules = { "server.main", "server.host.runtime" },
        internal_edges = { { from = "server.main", to = "server.host.runtime" } },
      })
      assert.is_false(res.ok)
      assert.is_true(has_violation(res, "stale_allowlist", function(v)
        return v.allowlist == "edge_allowlist"
      end))
      assert.is_true(has_violation(res, "stale_allowlist", function(v)
        return v.allowlist == "cycle_allowlist"
      end))
    end)
  end)

  describe("未分类模块拦截", function()
    it("拦截 common.unowned.foo、client.misc.bar 及误入内部模块的 foreign_anchor", function()
      local res = arch_policy.check_graph(compiled, {
        modules = {
          "common.unowned.foo",
          "client.misc.bar",
          "common.packages.spoke.api",
        },
        internal_edges = {},
      })
      assert.is_false(res.ok)
      assert.is_true(has_violation(res, "unclassified_module", function(v) return v.module == "common.unowned.foo" end))
      assert.is_true(has_violation(res, "unclassified_module", function(v) return v.module == "client.misc.bar" end))
      assert.is_true(has_violation(res, "unclassified_module", function(v) return v.module == "common.packages.spoke.api" end))
    end)
  end)

  describe("词法扫描边界、防绕过与全局泄露检测", function()
    it("正确解析多种 require 形式并零误报注释/字符串/成员方法调用", function()
      local src = [==[
-- require("server.from_line_comment")
--[[ require("server.from_block_comment") ]]
local fake = 'require("server.from_string")'
local fake_long = [=[require("server.from_long_string")]=]
local obj = { require = function(_, x) return x end }
obj.require("server.from_dot")
obj:require("server.from_colon")

local a = require [[common.domain.long_str]]
local b = require([=[common/domain/long_eq]=])
local ok1, c = pcall(require, "common.domain.via_pcall")
local ok2, d = xpcall(require, tostring, "common.domain.via_xpcall")
local e = require -- 注释不阻断参数
  ("common/domain/foo/init")
local mods = { "common.domain.loop_a", "common/domain/loop_b/init" }
for _, m in ipairs(mods) do
  require(m)
end
for _, m in ipairs({ "common.domain.loop_c" }) do
  pcall(require, m)
end
return a, b, ok1, c, ok2, d, e, fake, fake_long
]==]
      local scanned = scan.scan_source(src)
      assert.are.same({}, scanned.dynamic_requires)
      assert.are.same({
        "common.domain.foo",
        "common.domain.long_eq",
        "common.domain.long_str",
        "common.domain.loop_a",
        "common.domain.loop_b",
        "common.domain.loop_c",
        "common.domain.via_pcall",
        "common.domain.via_xpcall",
      }, scanned.requires)
    end)

    it("动态拼接与变量 require 必记入 dynamic_requires 并在 check_graph 打红", function()
      local src = [[
local function load_dyn(x, name)
  local a = require("common." .. x)
  local b = require(name)
  return a, b
end
return load_dyn
]]
      local scanned = scan.scan_source(src)
      assert.are.same({}, scanned.requires)
      assert.are.equal(2, #scanned.dynamic_requires)

      local res = arch_policy.check_graph(compiled, {
        modules = { "common.domain.loader" },
        internal_edges = {},
        dynamic_requires = {
          {
            file = "common/domain/loader.lua",
            module = "common.domain.loader",
            line = scanned.dynamic_requires[1].line,
            expr = scanned.dynamic_requires[1].expr,
          },
        },
      })
      assert.is_false(res.ok)
      assert.is_true(has_violation(res, "dynamic_require"))
    end)

    it("跨源扫描时将 require('common.domain.foo.init') 归一化并解析为内部边", function()
      local tmp = fs.temp_dir()
      local ok, err = pcall(function()
        fs.write_file(tmp .. "/common/domain/foo/init.lua", "return { ok = true }\n")
        fs.write_file(tmp .. "/client/rules/consumer.lua", 'return require("common.domain.foo.init")\n')
        local scanned = scan.scan_project({
          root = tmp,
          sources = {
            { root = "client", prefix = "client" },
            { root = "common", prefix = "common", exclude = { "packages" } },
          },
          exclude = { "_trigger" },
        })
        assert.are.same({ "client.rules.consumer", "common.domain.foo" }, scanned.modules)
        assert.are.same({ { from = "client.rules.consumer", to = "common.domain.foo" } }, scanned.internal_edges)
        assert.are.same({}, scanned.raw_foreign_edges)
      end)
      fs.rmrf(tmp)
      assert.is_true(ok, tostring(err))
    end)

    it("scan_sandbox_globals 与 scan_engine_globals 精准拦截裸全局且不误报字段与局部变量", function()
      local sandbox_src = [==[
-- io.open("comment")
local s = "os.clock()"
local obj = { io = { open = function() end } }
obj.io.open()
local a = io["open"]
local b = os.time()
return s, a, b
]==]
      local sandbox_hits = scan.scan_sandbox_globals(sandbox_src)
      assert.are.equal(2, #sandbox_hits)
      assert.are.equal("io", sandbox_hits[1].name)
      assert.are.equal("os", sandbox_hits[2].name)

      local engine_src = [[
local cfg = { game = 1, Color = "blue" }
local function safe(game, deps)
  local Color = deps.Color
  return game.id, Color, cfg.game
end
local leaked1 = Vector3.New(1, 2, 3)
local leaked2 = game:GetService("Workspace")
local game = game
return safe, leaked1, leaked2, game
]]
      local engine_hits = scan.scan_engine_globals(engine_src)
      local names = {}
      for _, h in ipairs(engine_hits) do names[#names + 1] = h.name end
      assert.are.same({ "Vector3", "game", "game" }, names)
    end)

    it("tokens 辅助函数保留字符串字面量标记供 repo_contracts_test 复用", function()
      local toks = scan.tokens('local x = require("common.core.a") -- comment')
      assert.are.equal("local", toks[1].value)
      assert.is_false(toks[1].string_literal)
      assert.are.equal("common.core.a", toks[6].value)
      assert.is_true(toks[6].string_literal)
    end)
  end)

  describe("policy.edn 投影与漂移校验", function()
    it("project_policy_edn 生成规范 LF/无 BOM/末尾换行文本且自检通过", function()
      local projected = uml_policy_guard.project_policy_edn(compiled)
      assert.is_nil(projected:find("\r", 1, true))
      assert.are.not_equal(string.char(239, 187, 191), projected:sub(1, 3))
      assert.are.equal("\n", projected:sub(-1))

      local check = uml_policy_guard.check_policy_edn(compiled, projected)
      assert.is_true(check.ok, json.encode(check.diffs))
    end)

    it("修改 :levels、删 :exclude、改 :foreign 均必打红；添加合法 :proposals 与 :omit 正常放行", function()
      local projected = uml_policy_guard.project_policy_edn(compiled)

      local drift_levels = projected:gsub(":common%.protocol", ":common.wrong")
      local res_levels = uml_policy_guard.check_policy_edn(compiled, drift_levels)
      assert.is_false(res_levels.ok)
      assert.are.equal(":levels", res_levels.diffs[1].field)

      local drift_exclude = projected:gsub(' :exclude %["_trigger"%]\n', "")
      local res_exclude = uml_policy_guard.check_policy_edn(compiled, drift_exclude)
      assert.is_false(res_exclude.ok)
      assert.are.equal(":exclude", res_exclude.diffs[1].field)

      local drift_foreign = projected:gsub(":data%.CustomAsset", ":data.Other")
      local res_foreign = uml_policy_guard.check_policy_edn(compiled, drift_foreign)
      assert.is_false(res_foreign.ok)
      assert.are.equal(":foreign", res_foreign.diffs[1].field)

      local with_optional = projected:gsub("}\n$",
        '\n :proposals [{:id :common.domain.future :name "Future"}]\n :omit [:common.domain.legacy]}\n')
      local res_optional = uml_policy_guard.check_policy_edn(compiled, with_optional)
      assert.is_true(res_optional.ok, json.encode(res_optional.diffs))
    end)
  end)

  describe("畸形 levels.edn 与 policy.json 编译拦截", function()
    it("拒绝 policy.json 中手工写数字 layer 或 rank", function()
      local policy_tbl, levels_raw = load_repo_policy_inputs()
      policy_tbl.groups[1].layer = 1
      local c, err = arch_policy.compile(policy_tbl, levels_raw)
      assert.is_nil(c)
      assert.matches("layer/rank", err)

      local policy_tbl2 = deep_copy(policy_tbl)
      policy_tbl2.groups[1].layer = nil
      policy_tbl2.groups[2].rank = 2
      local c2, err2 = arch_policy.compile(policy_tbl2, levels_raw)
      assert.is_nil(c2)
      assert.matches("layer/rank", err2)
    end)

    it("拒绝 levels.edn 缺层、多出未声明组、重复前缀、空层与非法语法", function()
      local policy_tbl = load_repo_policy_inputs()

      -- 缺层（缺少 server.main）
      local missing_group = [=[
{:levels [[:common.assets :common.core]
          [:common.domain]
          [:common.protocol]
          [:client.rules :server.rules]
          [:client.host :server.host :common.packages.spoke :data]
          [:client.main]]}
]=]
      local c1, err1 = arch_policy.compile(policy_tbl, missing_group)
      assert.is_nil(c1)
      assert.matches("server%.main", err1)

      -- 多出未声明组
      local extra_group = [=[
{:levels [[:common.assets :common.core]
          [:common.domain]
          [:common.protocol]
          [:client.rules :server.rules]
          [:client.host :server.host :common.packages.spoke :data]
          [:client.main :server.main :client.ghost]]}
]=]
      local c2, err2 = arch_policy.compile(policy_tbl, extra_group)
      assert.is_nil(c2)
      assert.matches("client%.ghost", err2)

      -- 重复前缀
      local dup_groups, _, dup_err = levels.read("{:levels [[:common.core] [:common.core]]}", "test.edn")
      assert.is_nil(dup_groups)
      assert.matches("duplicate", dup_err)

      -- 空层
      local empty_groups, _, empty_err = levels.read("{:levels [[] [:common.core]]}", "test.edn")
      assert.is_nil(empty_groups)
      assert.matches("must not be empty", empty_err)

      -- 非法 namespace keyword
      local ns_groups, _, ns_err = levels.read("{:levels [[:foo/bar]]}", "test.edn")
      assert.is_nil(ns_groups)
      assert.matches("namespaces are not supported", ns_err)

      -- 未知顶层键
      local bad_key, _, bad_key_err = levels.read("{:other [[:a]]}", "test.edn")
      assert.is_nil(bad_key)
      assert.matches("only the :levels", bad_key_err)
    end)

    it("拒绝 policy.json 重复前缀或静默删除必需规则", function()
      local policy_tbl, levels_raw = load_repo_policy_inputs()
      policy_tbl.groups[2].prefixes = { "common.assets" }
      local c1, err1 = arch_policy.compile(policy_tbl, levels_raw)
      assert.is_nil(c1)
      assert.matches("duplicate prefix", err1)

      local policy_tbl2 = load_repo_policy_inputs()
      local kept = {}
      for _, r in ipairs(policy_tbl2.forbidden_rules) do
        if r.id ~= "R4_thin_composition_root" then kept[#kept + 1] = r end
      end
      policy_tbl2.forbidden_rules = kept
      local c2, err2 = arch_policy.compile(policy_tbl2, levels_raw)
      assert.is_nil(c2)
      assert.matches("R4_thin_composition_root", err2)
    end)
  end)

  describe("arch-parity 子命令校验逻辑", function()
    it("解析 uml-viewer 优先级为 --uml-viewer > UML_VIEWER_BIN > PATH，缺失返回退出码 3", function()
      local existing = {
        ["C:/cli/uml-viewer.exe"] = true,
        ["C:/env/uml-viewer.exe"] = true,
        ["C:/path/uml-viewer.exe"] = true,
      }
      local deps = {
        env = function(k) return k == "UML_VIEWER_BIN" and "C:/env/uml-viewer.exe" or nil end,
        exists = function(p) return existing[p] == true end,
        find_on_path = function() return { "C:/path/uml-viewer.exe" } end,
      }

      assert.are.equal("C:/cli/uml-viewer.exe",
        arch_parity.resolve_uml_viewer({ uml_viewer = "C:/cli/uml-viewer.exe" }, deps))
      assert.are.equal("C:/env/uml-viewer.exe",
        arch_parity.resolve_uml_viewer({}, deps))

      local deps_path_only = {
        env = function() return nil end,
        exists = deps.exists,
        find_on_path = deps.find_on_path,
      }
      assert.are.equal("C:/path/uml-viewer.exe",
        arch_parity.resolve_uml_viewer({}, deps_path_only))

      local missing_code = arch_parity.main({ "--uml-viewer", "Z:/nonexistent/uml-viewer.exe" })
      assert.are.equal(exit_code.UNAVAILABLE, missing_code)
    end)

    it("inspect_ir 检出未分层模块、:violating 边与非法跨层 :inheritance 边", function()
      local ir_doc = {
        [":classes"] = {
          { [":id"] = ":common.core.a", [":level"] = 1 },
          { [":id"] = ":common.domain.b", [":level"] = 2 },
          { [":id"] = ":common.unowned.c" },
          { [":id"] = ":data.CustomAsset", [":foreign"] = true },
        },
        [":edges"] = {
          { [":from"] = ":common.core.a", [":to"] = ":common.domain.b", [":kind"] = ":dependency", [":violating"] = true },
          { [":from"] = ":common.core.a", [":to"] = ":common.domain.b", [":kind"] = ":inheritance" },
          { [":from"] = ":common.domain.b", [":to"] = ":data.CustomAsset", [":kind"] = ":dependency" },
        },
      }
      local inspected = arch_parity.inspect_ir(ir_doc)
      assert.are.same({ "common.unowned.c" }, inspected.unleveled)
      assert.are.equal(1, #inspected.violating_edges)
      assert.are.equal(1, #inspected.illegal_inheritance)
      assert.are.equal("common.core.a", inspected.illegal_inheritance[1].from)
      assert.are.equal("common.domain.b", inspected.illegal_inheritance[1].to)
      assert.are.same({ { from = "common.domain.b", to = "data.CustomAsset" } }, inspected.foreign_edges)
    end)

    it("compare_triples 精准报告 modules/internal_edges/foreign_edges 差异", function()
      local lua_res = {
        modules = { "common.core.a", "common.domain.b" },
        internal_edges = { { from = "common.domain.b", to = "common.core.a" } },
        foreign_edges = {},
      }
      local ir_res = {
        modules = { "common.core.a", "common.domain.c" },
        internal_edges = {},
        foreign_edges = { { from = "common.core.a", to = "data.CustomAsset" } },
      }
      local cmp = arch_parity.compare_triples(lua_res, ir_res)
      assert.are.same({ "common.domain.b" }, cmp.modules_diff.only_lua)
      assert.are.same({ "common.domain.c" }, cmp.modules_diff.only_ir)
      assert.are.same({ "common.domain.b -> common.core.a" }, cmp.internal_diff.only_lua)
      assert.are.same({ "common.core.a -> data.CustomAsset" }, cmp.foreign_diff.only_ir)
    end)
  end)
end)
