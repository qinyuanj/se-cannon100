-- 架构守卫核心入口：编译 levels.edn + policy.json，对合成图或真实仓库执行全量架构检查。
local json = require("dkjson")
local levels = require("tools.arch_policy.levels")
local scan = require("tools.arch_policy.scan")
local cycles = require("tools.arch_policy.cycles")
local uml_policy_guard = require("tools.arch_policy.uml_policy_guard")

local M = {}

M.DEFAULT_POLICY_REL = "tools/arch_policy/policy.json"
M.DEFAULT_LEVELS_REL = "tools/arch_policy/levels.edn"
M.DEFAULT_POLICY_EDN_REL = "policy.edn"

M.REQUIRED_FORBIDDEN_RULE_IDS = {
  "R1_no_cross_realm",
  "R2_spoke_facade_only",
  "R3_data_client_host_only",
  "R4_thin_composition_root",
  "R5_substrate_isolation",
  "R6_no_tools_or_editor_api",
}

local function read_file(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local body = f:read("a") or ""
  f:close()
  return body
end

local function normalize_path(p)
  return (tostring(p or ""):gsub("\\", "/"):gsub("/+$", ""))
end

local function is_string_array(value)
  if type(value) ~= "table" then return false end
  for i = 1, #value do
    if type(value[i]) ~= "string" or value[i] == "" then
      return false
    end
  end
  return true
end

local function to_set(list)
  local set = {}
  for _, item in ipairs(list or {}) do set[item] = true end
  return set
end

local function normalize_clauses(rule)
  local clauses = {}
  if type(rule.pairs) == "table" then
    for _, pair in ipairs(rule.pairs) do
      if type(pair) ~= "table"
        or not is_string_array(pair.from_prefixes) or #pair.from_prefixes == 0
        or not is_string_array(pair.to_prefixes) or #pair.to_prefixes == 0 then
        return nil
      end
      if pair.except_to_exact ~= nil and not is_string_array(pair.except_to_exact) then
        return nil
      end
      clauses[#clauses + 1] = {
        from_prefixes = pair.from_prefixes,
        to_prefixes = pair.to_prefixes,
        except_to_exact = to_set(pair.except_to_exact),
      }
    end
  elseif type(rule.from_prefixes) == "table" or type(rule.to_prefixes) == "table" then
    if not is_string_array(rule.from_prefixes) or #rule.from_prefixes == 0
      or not is_string_array(rule.to_prefixes) or #rule.to_prefixes == 0 then
      return nil
    end
    if rule.except_to_exact ~= nil and not is_string_array(rule.except_to_exact) then
      return nil
    end
    clauses[#clauses + 1] = {
      from_prefixes = rule.from_prefixes,
      to_prefixes = rule.to_prefixes,
      except_to_exact = to_set(rule.except_to_exact),
    }
  end
  if #clauses == 0 then return nil end
  return clauses
end

--- 编译内存中的 policy 表与 levels.edn 文本，执行严格双向完备校验。
-- 成功返回 compiled 对象，失败返回 (nil, err_message)。
function M.compile(policy_tbl, levels_text, opts)
  opts = opts or {}
  local levels_source = opts.levels_source or M.DEFAULT_LEVELS_REL
  if type(policy_tbl) ~= "table" then
    return nil, "invalid arch policy: root must be a JSON object"
  end
  if policy_tbl.layer ~= nil or policy_tbl.rank ~= nil or policy_tbl.levels ~= nil then
    return nil, "invalid arch policy: layer/rank/levels must live exclusively in " .. M.DEFAULT_LEVELS_REL
  end

  local level_groups, level_lines, level_err = levels.read(levels_text, levels_source)
  if not level_groups then
    return nil, level_err
  end

  if type(policy_tbl.sources) ~= "table" or #policy_tbl.sources == 0 then
    return nil, "invalid arch policy: sources must be a non-empty array"
  end
  for i, src in ipairs(policy_tbl.sources) do
    if type(src) ~= "table" or type(src.root) ~= "string" or src.root == ""
      or type(src.prefix) ~= "string" or src.prefix == "" then
      return nil, "invalid arch policy: invalid source entry #" .. tostring(i)
    end
    if src.exclude ~= nil and not is_string_array(src.exclude) then
      return nil, "invalid arch policy: source #" .. tostring(i) .. " exclude must be a string array"
    end
  end

  if policy_tbl.exclude ~= nil and not is_string_array(policy_tbl.exclude) then
    return nil, "invalid arch policy: exclude must be a string array"
  end
  if policy_tbl.foreign ~= nil and not is_string_array(policy_tbl.foreign) then
    return nil, "invalid arch policy: foreign must be a string array"
  end
  if type(policy_tbl.out) ~= "string" or policy_tbl.out == "" then
    return nil, "invalid arch policy: out must be a non-empty string"
  end
  if type(policy_tbl.hierarchical) ~= "boolean" then
    return nil, "invalid arch policy: hierarchical must be a boolean"
  end
  if type(policy_tbl.groups) ~= "table" or #policy_tbl.groups == 0 then
    return nil, "invalid arch policy: groups must be a non-empty array"
  end

  local groups_by_name = {}
  local prefix_owner = {}
  for i, g in ipairs(policy_tbl.groups) do
    if type(g) ~= "table" then
      return nil, "invalid arch policy: group #" .. tostring(i) .. " must be an object"
    end
    if g.layer ~= nil or g.rank ~= nil then
      return nil, "invalid arch policy: group '" .. tostring(g.name)
        .. "' must not declare numeric layer/rank; levels.edn is the single source of truth"
    end
    if type(g.name) ~= "string" or g.name == "" then
      return nil, "invalid arch policy: group #" .. tostring(i) .. " missing name"
    end
    if groups_by_name[g.name] then
      return nil, "invalid arch policy: duplicate group " .. g.name
    end
    local kind = g.kind or "internal"
    if kind ~= "internal" and kind ~= "foreign_anchor" then
      return nil, "invalid arch policy: group '" .. g.name .. "' has unsupported kind " .. tostring(kind)
    end
    if not is_string_array(g.prefixes) or #g.prefixes == 0 then
      return nil, "invalid arch policy: group '" .. g.name .. "' must declare non-empty prefixes"
    end
    for _, pfx in ipairs(g.prefixes) do
      if prefix_owner[pfx] then
        return nil, string.format("invalid arch policy: duplicate prefix '%s' in groups '%s' and '%s'",
          pfx, prefix_owner[pfx], g.name)
      end
      prefix_owner[pfx] = g.name
    end
    groups_by_name[g.name] = {
      name = g.name,
      kind = kind,
      prefixes = g.prefixes,
      rank = nil,
    }
  end

  -- 双向完备校验：levels.edn 中的每个组都必须在 policy.json 中声明，且反之亦然。
  local seen_in_levels = {}
  for rank, group_names in ipairs(level_groups) do
    for _, name in ipairs(group_names) do
      local g = groups_by_name[name]
      if not g then
        return nil, string.format("%s (line %d): unknown group :%s not declared in policy.json",
          levels_source, level_lines[name] or 1, name)
      end
      g.rank = rank
      seen_in_levels[name] = true
    end
  end
  for _, g in ipairs(policy_tbl.groups) do
    if not seen_in_levels[g.name] then
      return nil, string.format("invalid arch policy: group '%s' is missing from %s", g.name, levels_source)
    end
  end

  local prefix_matchers = {}
  for _, g in ipairs(policy_tbl.groups) do
    local entry = groups_by_name[g.name]
    for _, pfx in ipairs(entry.prefixes) do
      prefix_matchers[#prefix_matchers + 1] = {
        prefix = pfx,
        group = entry,
      }
    end
  end
  table.sort(prefix_matchers, function(a, b)
    if #a.prefix ~= #b.prefix then return #a.prefix > #b.prefix end
    return a.prefix < b.prefix
  end)

  if type(policy_tbl.forbidden_rules) ~= "table" then
    return nil, "invalid arch policy: forbidden_rules must be an array"
  end
  local compiled_rules = {}
  local seen_rule_ids = {}
  for i, rule in ipairs(policy_tbl.forbidden_rules) do
    if type(rule) ~= "table" or type(rule.id) ~= "string" or rule.id == "" then
      return nil, "invalid arch policy: forbidden_rules #" .. tostring(i) .. " missing id"
    end
    if seen_rule_ids[rule.id] then
      return nil, "invalid arch policy: duplicate forbidden rule id " .. rule.id
    end
    if type(rule.reason) ~= "string" or rule.reason == "" then
      return nil, "invalid arch policy: forbidden rule '" .. rule.id .. "' missing reason"
    end
    local clauses = normalize_clauses(rule)
    if not clauses then
      return nil, "invalid arch policy: forbidden rule '" .. rule.id .. "' has invalid prefixes/pairs"
    end
    seen_rule_ids[rule.id] = true
    compiled_rules[#compiled_rules + 1] = {
      id = rule.id,
      reason = rule.reason,
      clauses = clauses,
    }
  end

  if not opts.skip_required_rules then
    for _, req_id in ipairs(M.REQUIRED_FORBIDDEN_RULE_IDS) do
      if not seen_rule_ids[req_id] then
        return nil, "invalid arch policy: missing required forbidden rule " .. req_id
      end
    end
  end

  local cycle_allowlist = policy_tbl.cycle_allowlist or {}
  local edge_allowlist = policy_tbl.edge_allowlist or {}
  if type(cycle_allowlist) ~= "table" then
    return nil, "invalid arch policy: cycle_allowlist must be an array"
  end
  if type(edge_allowlist) ~= "table" then
    return nil, "invalid arch policy: edge_allowlist must be an array"
  end

  return {
    sources = policy_tbl.sources,
    exclude = policy_tbl.exclude or {},
    foreign = policy_tbl.foreign or {},
    out = policy_tbl.out,
    hierarchical = policy_tbl.hierarchical,
    level_groups = level_groups,
    groups = groups_by_name,
    prefix_matchers = prefix_matchers,
    forbidden_rules = compiled_rules,
    forbidden_rule_ids = seen_rule_ids,
    engine_global_forbidden_prefixes = policy_tbl.engine_global_forbidden_prefixes
      or { "common", "client.rules", "server.rules" },
    engine_globals = policy_tbl.engine_globals or scan.SE_ENGINE_GLOBALS,
    sandbox_forbidden_prefixes = policy_tbl.sandbox_forbidden_prefixes
      or { "client", "common", "server" },
    sandbox_globals = policy_tbl.sandbox_globals or scan.SANDBOX_LIBS,
    cycle_allowlist = cycle_allowlist,
    edge_allowlist = edge_allowlist,
  }
end

--- 从仓库根目录加载并编译 tools/arch_policy/policy.json 与 levels.edn。
function M.load(root, opts)
  opts = opts or {}
  local base = normalize_path(root or ".")
  local policy_path = opts.policy_path or (base .. "/" .. M.DEFAULT_POLICY_REL)
  local levels_path = opts.levels_path or (base .. "/" .. M.DEFAULT_LEVELS_REL)

  local policy_raw, p_err = read_file(policy_path)
  if not policy_raw then
    return nil, "cannot read arch policy " .. policy_path .. ": " .. tostring(p_err)
  end
  local policy_tbl, _, decode_err = json.decode(policy_raw)
  if not policy_tbl then
    return nil, "cannot decode arch policy " .. policy_path .. ": " .. tostring(decode_err)
  end

  local levels_raw, l_err = read_file(levels_path)
  if not levels_raw then
    return nil, "cannot read arch levels " .. levels_path .. ": " .. tostring(l_err)
  end

  return M.compile(policy_tbl, levels_raw, {
    levels_source = levels_path,
    skip_required_rules = opts.skip_required_rules,
  })
end

local function matches_any_prefix(id, prefixes)
  for _, pfx in ipairs(prefixes or {}) do
    if scan.matches_prefix(id, pfx) then
      return true
    end
  end
  return false
end

--- 返回模块命中的内部分组（仅 kind == "internal"）；未命中返回 nil。
function M.classify_module(compiled, module_id)
  for _, matcher in ipairs(compiled.prefix_matchers or {}) do
    if matcher.group.kind == "internal" and scan.matches_prefix(module_id, matcher.prefix) then
      return matcher.group
    end
  end
  return nil
end

--- 返回模块或外部锚点命中的分组（含 internal 与 foreign_anchor）；未命中返回 nil。
function M.classify_any(compiled, id)
  for _, matcher in ipairs(compiled.prefix_matchers or {}) do
    if scan.matches_prefix(id, matcher.prefix) then
      return matcher.group
    end
  end
  return nil
end

local function same_string_set(a, b)
  if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then return false end
  local set = {}
  for _, v in ipairs(a) do set[v] = true end
  for _, v in ipairs(b) do
    if not set[v] then return false end
  end
  return true
end

local function match_edge_allowlist(allowlist, used_map, from, to, rule_id)
  for idx, entry in ipairs(allowlist or {}) do
    if entry.from == from and entry.to == to
      and (entry.rule == nil or entry.rule == rule_id) then
      used_map[idx] = true
      return entry
    end
  end
  return nil
end

local function match_cycle_allowlist(allowlist, used_map, view, nodes)
  for idx, entry in ipairs(allowlist or {}) do
    if entry.view == view and same_string_set(nodes, entry.nodes) then
      used_map[idx] = true
      return entry
    end
  end
  return nil
end

local function dedup_and_sort_edges(lists)
  local out, seen = {}, {}
  for _, list in ipairs(lists) do
    for _, e in ipairs(list or {}) do
      if type(e) == "table" and type(e.from) == "string" and type(e.to) == "string" and e.from ~= e.to then
        local key = e.from .. "\0" .. e.to
        if not seen[key] then
          seen[key] = true
          out[#out + 1] = { from = e.from, to = e.to }
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if a.from ~= b.from then return a.from < b.from end
    return a.to < b.to
  end)
  return out
end

--- 对内存合成图或真实扫描图执行全量架构检查。
-- graph = { modules = {...}, internal_edges = {...}, foreign_edges = {...}, raw_foreign_edges = {...}, dynamic_requires = {...} }
function M.check_graph(compiled, graph)
  assert(type(compiled) == "table", "compiled policy must be a table")
  assert(type(graph) == "table", "graph must be a table")

  local sorted_modules, known = {}, {}
  for _, id in ipairs(graph.modules or {}) do
    if not known[id] then
      known[id] = true
      sorted_modules[#sorted_modules + 1] = id
    end
  end
  table.sort(sorted_modules)

  local all_violations = {}
  local used_edge_allow = {}
  local used_cycle_allow = {}

  -- 1. 未分类模块检查
  for _, mod in ipairs(sorted_modules) do
    if M.classify_module(compiled, mod) == nil then
      all_violations[#all_violations + 1] = {
        kind = "unclassified_module",
        module = mod,
        message = "未分类模块（不属于任何声明的内部层组）: " .. mod,
      }
    end
  end

  -- 2. 动态 require fail-closed 检查
  for _, dyn in ipairs(graph.dynamic_requires or {}) do
    all_violations[#all_violations + 1] = {
      kind = "dynamic_require",
      file = dyn.file,
      module = dyn.module,
      line = dyn.line,
      expr = dyn.expr,
      message = string.format("禁止未解析的动态 require: %s:%s (%s)",
        tostring(dyn.file or dyn.module or "<unknown>"),
        tostring(dyn.line or "?"),
        tostring(dyn.expr or "")),
    }
  end

  -- 3. 显式禁向依赖与反向跨层边检查（同时覆盖内部边与外部边）
  local internal_edges = dedup_and_sort_edges({ graph.internal_edges or graph.edges or {} })
  local check_edges = dedup_and_sort_edges({
    internal_edges,
    graph.raw_foreign_edges or {},
    graph.foreign_edges or {},
  })

  for _, edge in ipairs(check_edges) do
    for _, rule in ipairs(compiled.forbidden_rules or {}) do
      local matched = false
      for _, clause in ipairs(rule.clauses) do
        if matches_any_prefix(edge.from, clause.from_prefixes)
          and matches_any_prefix(edge.to, clause.to_prefixes)
          and not clause.except_to_exact[edge.to] then
          matched = true
          break
        end
      end
      if matched then
        local waiver = match_edge_allowlist(compiled.edge_allowlist, used_edge_allow, edge.from, edge.to, rule.id)
        all_violations[#all_violations + 1] = {
          kind = "forbidden_dependency",
          rule = rule.id,
          reason = rule.reason,
          from = edge.from,
          to = edge.to,
          waived = waiver ~= nil,
          message = string.format("禁向依赖 [%s]: %s -> %s（%s）", rule.id, edge.from, edge.to, rule.reason),
        }
      end
    end

    local from_group = M.classify_any(compiled, edge.from)
    local to_group = M.classify_any(compiled, edge.to)
    if from_group and to_group and from_group.rank < to_group.rank then
      local waiver = match_edge_allowlist(compiled.edge_allowlist, used_edge_allow, edge.from, edge.to, "layer_violation")
      all_violations[#all_violations + 1] = {
        kind = "layer_violation",
        from = edge.from,
        to = edge.to,
        from_group = from_group.name,
        to_group = to_group.name,
        from_rank = from_group.rank,
        to_rank = to_group.rank,
        waived = waiver ~= nil,
        message = string.format("反向跨层依赖: %s (%s, L%d) -> %s (%s, L%d)",
          edge.from, from_group.name, from_group.rank, edge.to, to_group.name, to_group.rank),
      }
    end
  end

  -- 4. 全父命名空间视图投影环检测（仅在内部模块图上执行）
  local detected_cycles = cycles.detect_all(sorted_modules, internal_edges)
  for _, cyc in ipairs(detected_cycles) do
    local waiver = match_cycle_allowlist(compiled.cycle_allowlist, used_cycle_allow, cyc.view, cyc.nodes)
    all_violations[#all_violations + 1] = {
      kind = "projection_cycle",
      view = cyc.view,
      cycle = cyc.cycle,
      nodes = cyc.nodes,
      paths = cyc.paths,
      feedback_edges = cyc.feedback_edges,
      causal_edges = cyc.causal_edges,
      waived = waiver ~= nil,
      message = string.format("视图 [%s] 存在投影环: %s", cyc.view, cyc.cycle),
    }
  end

  -- 5. 过期豁免条目检查（stale_allowlist）
  for idx, entry in ipairs(compiled.edge_allowlist or {}) do
    if not used_edge_allow[idx] then
      all_violations[#all_violations + 1] = {
        kind = "stale_allowlist",
        allowlist = "edge_allowlist",
        entry = entry,
        message = string.format("过期的 edge_allowlist 豁免项 #%d: %s -> %s",
          idx, tostring(entry.from), tostring(entry.to)),
      }
    end
  end
  for idx, entry in ipairs(compiled.cycle_allowlist or {}) do
    if not used_cycle_allow[idx] then
      all_violations[#all_violations + 1] = {
        kind = "stale_allowlist",
        allowlist = "cycle_allowlist",
        entry = entry,
        message = string.format("过期的 cycle_allowlist 豁免项 #%d: view=%s",
          idx, tostring(entry.view)),
      }
    end
  end

  local failing, counts = {}, {}
  for _, v in ipairs(all_violations) do
    if v.waived ~= true then
      failing[#failing + 1] = v
      counts[v.kind] = (counts[v.kind] or 0) + 1
    end
  end

  return {
    ok = (#failing == 0),
    violations = failing,
    all_violations = all_violations,
    counts = counts,
  }
end

--- 扫描真实仓库并执行 check_graph + policy.edn 防漂移 + 沙箱与引擎全局泄露检查。
function M.check_repo(root, opts)
  opts = opts or {}
  local base = normalize_path(root or ".")
  local compiled = opts.compiled
  if not compiled then
    local err
    compiled, err = M.load(base, opts)
    if not compiled then
      return {
        ok = false,
        violations = { { kind = "invalid_policy", message = err } },
        all_violations = { { kind = "invalid_policy", message = err } },
        counts = { invalid_policy = 1 },
      }
    end
  end

  local scanned = scan.scan_project({
    root = base,
    sources = compiled.sources,
    exclude = compiled.exclude,
    foreign_prefixes = compiled.foreign,
  })
  local res = M.check_graph(compiled, scanned)

  local function append_violation(v)
    res.all_violations[#res.all_violations + 1] = v
    res.violations[#res.violations + 1] = v
    res.counts[v.kind] = (res.counts[v.kind] or 0) + 1
  end

  -- 校验 policy.edn 防漂移
  local policy_edn_path = opts.policy_edn_path or (base .. "/" .. M.DEFAULT_POLICY_EDN_REL)
  local actual_edn, read_err = read_file(policy_edn_path)
  local policy_edn_check
  if not actual_edn then
    policy_edn_check = {
      ok = false,
      diffs = { { field = "<file>", message = "缺少 policy.edn: " .. tostring(read_err) } },
    }
  else
    policy_edn_check = uml_policy_guard.check_policy_edn(compiled, actual_edn)
  end
  if not policy_edn_check.ok then
    for _, diff in ipairs(policy_edn_check.diffs or {}) do
      append_violation({
        kind = "policy_edn_drift",
        field = diff.field,
        message = "policy.edn 漂移 [" .. tostring(diff.field) .. "]: " .. tostring(diff.message),
      })
    end
  end

  -- 校验三端沙箱裁剪库与纯层引擎全局泄露
  for _, mod in ipairs(scanned.modules) do
    local body = scanned.module_sources[mod] or ""
    local file = scanned.module_files[mod] or mod
    if matches_any_prefix(mod, compiled.sandbox_forbidden_prefixes) then
      for _, hit in ipairs(scan.scan_sandbox_globals(body, compiled.sandbox_globals)) do
        append_violation({
          kind = "sandbox_global_leak",
          module = mod,
          file = file,
          symbol = hit.name,
          line = hit.line,
          message = string.format("禁止调用沙箱裁剪库 %s: %s:%d", hit.name, file, hit.line),
        })
      end
    end
    if matches_any_prefix(mod, compiled.engine_global_forbidden_prefixes) then
      for _, hit in ipairs(scan.scan_engine_globals(body, compiled.engine_globals)) do
        append_violation({
          kind = "engine_global_leak",
          module = mod,
          file = file,
          symbol = hit.name,
          line = hit.line,
          message = string.format("纯层禁止引用引擎全局 %s: %s:%d", hit.name, file, hit.line),
        })
      end
    end
  end

  res.ok = (#res.violations == 0)
  res.graph = scanned
  res.policy_edn_check = policy_edn_check
  return res
end

M.project_policy_edn = uml_policy_guard.project_policy_edn
M.check_policy_edn = uml_policy_guard.check_policy_edn

return M
