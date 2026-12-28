-- arch-parity 子命令：核验纯 Lua 扫描器与 uml-viewer ir 的架构图口径一致性。
--
-- 查找 uml-viewer 顺序：--uml-viewer > UML_VIEWER_BIN > PATH（Windows 兼容 uml-viewer.exe）；
-- 工具缺失返回 exit_code.UNAVAILABLE (3)，绝不返回 0 假绿。
local exit_code = require("tools.exit_code")
local seam = require("tools.seam")
local scan = require("tools.arch_policy.scan")
local uml_policy_guard = require("tools.arch_policy.uml_policy_guard")

local M = {}

M.ENV_BIN = "UML_VIEWER_BIN"
M.DEFAULT_POLICY = "policy.edn"

function M.usage()
  return table.concat({
    "用法: lua tools/cli.lua arch-parity [--uml-viewer <path>] [--policy <path>] [--root <dir>]",
    "",
    "运行 uml-viewer ir 生成临时 IR，并核验以下 4 项硬约束：",
    "  1. uml-viewer ir 退出码为 0 且 stderr 不含 Unresolved dynamic require；",
    "  2. IR 中所有非 foreign 模块均有 :level（unleveled == 0）；",
    "  3. IR 中 :violating 边数为 0，且不存在非法跨层 :inheritance 边；",
    "  4. 纯 Lua tools.arch_policy.scan 与 IR 的 (modules, internal_edges, foreign_edges) 逐项 0 diff。",
    "",
    "uml-viewer 查找顺序：--uml-viewer > 环境变量 UML_VIEWER_BIN > PATH（Windows 兼容 uml-viewer.exe）。",
    "工具缺失退出码 3；校验失败退出码 1；参数错误退出码 2。",
  }, "\n") .. "\n"
end

function M.parse(args)
  local opts = {}
  local i = 1
  local list = args or {}
  while i <= #list do
    local a = list[i]
    if a == "--help" or a == "-h" then
      opts.help = true
      i = i + 1
    elseif a == "--uml-viewer" or a == "--policy" or a == "--root" then
      local val = list[i + 1]
      if not val or val == "" or val:sub(1, 1) == "-" then
        return nil, a .. " 需要一个路径参数"
      end
      if a == "--uml-viewer" then
        opts.uml_viewer = val
      elseif a == "--policy" then
        opts.policy = val
      else
        opts.root = val
      end
      i = i + 2
    else
      return nil, "未知参数: " .. tostring(a)
    end
  end
  return opts
end

local function is_regular_file(path)
  if type(path) ~= "string" or path == "" then return false end
  return seam.exists(path) and not seam.is_dir(path)
end

--- 按 --uml-viewer > UML_VIEWER_BIN > PATH 解析 uml-viewer 可执行文件路径。
-- deps = { env = fn, exists = fn, find_on_path = fn } 供单元测试注入。
function M.resolve_uml_viewer(opts, deps)
  opts = opts or {}
  deps = deps or {}
  local env = deps.env or os.getenv
  local exists = deps.exists or is_regular_file
  local find_on_path = deps.find_on_path or function(names)
    return seam.find_on_path(names, env, exists)
  end

  if opts.uml_viewer and opts.uml_viewer ~= "" then
    local explicit = seam.normalize(opts.uml_viewer)
    if exists(explicit) then return explicit end
    return nil, "arch-parity: --uml-viewer 指定的可执行文件不存在: " .. explicit
  end

  local from_env = env(M.ENV_BIN)
  if from_env and from_env ~= "" then
    local normalized = seam.normalize(from_env)
    if exists(normalized) then return normalized end
    return nil, "arch-parity: 环境变量 " .. M.ENV_BIN .. " 指向的可执行文件不存在: " .. normalized
  end

  local candidates = find_on_path({ "uml-viewer.exe", "uml-viewer" })
  if candidates and candidates[1] then
    return candidates[1]
  end

  return nil, "arch-parity: 找不到 uml-viewer（请通过 --uml-viewer <path>、环境变量 "
    .. M.ENV_BIN .. " 或加入 PATH 提供 uml-viewer / uml-viewer.exe）"
end

local function kw_name(value)
  if type(value) ~= "string" then return nil end
  return value:sub(1, 1) == ":" and value:sub(2) or value
end

local function cmp_edge(a, b)
  if a.from ~= b.from then return a.from < b.from end
  return a.to < b.to
end

--- 解析 IR EDN 文档并提取模块、边、未分层模块、违规边与非法跨层继承边。
function M.inspect_ir(doc)
  local modules, module_set, foreign_set = {}, {}, {}
  local level_by_id, unleveled = {}, {}

  for _, cls in ipairs(doc[":classes"] or {}) do
    local id = kw_name(cls[":id"])
    if id then
      if cls[":foreign"] == true then
        foreign_set[id] = true
        if type(cls[":level"]) == "number" then
          level_by_id[id] = cls[":level"]
        end
      else
        if not module_set[id] then
          module_set[id] = true
          modules[#modules + 1] = id
        end
        if type(cls[":level"]) == "number" then
          level_by_id[id] = cls[":level"]
        else
          unleveled[#unleveled + 1] = id
        end
      end
    end
  end
  table.sort(modules)
  table.sort(unleveled)

  local internal_edges, internal_seen = {}, {}
  local foreign_edges, foreign_seen = {}, {}
  local violating_edges, illegal_inheritance = {}, {}

  for _, edge in ipairs(doc[":edges"] or {}) do
    local from = kw_name(edge[":from"])
    local to = kw_name(edge[":to"])
    local kind = kw_name(edge[":kind"] or ":dependency")
    if from and to then
      if edge[":violating"] == true then
        violating_edges[#violating_edges + 1] = { from = from, to = to, kind = kind }
      end
      if kind == "inheritance" or kind == "implements" then
        local fl, tl = level_by_id[from], level_by_id[to]
        if fl ~= nil and tl ~= nil and fl < tl then
          illegal_inheritance[#illegal_inheritance + 1] = {
            from = from,
            to = to,
            kind = kind,
            from_level = fl,
            to_level = tl,
          }
        end
      end
      local key = from .. "\0" .. to
      if module_set[from] and module_set[to] then
        if from ~= to and not internal_seen[key] then
          internal_seen[key] = true
          internal_edges[#internal_edges + 1] = { from = from, to = to }
        end
      elseif module_set[from] and foreign_set[to] then
        if not foreign_seen[key] then
          foreign_seen[key] = true
          foreign_edges[#foreign_edges + 1] = { from = from, to = to }
        end
      end
    end
  end

  table.sort(internal_edges, cmp_edge)
  table.sort(foreign_edges, cmp_edge)
  table.sort(violating_edges, cmp_edge)
  table.sort(illegal_inheritance, cmp_edge)

  return {
    modules = modules,
    internal_edges = internal_edges,
    foreign_edges = foreign_edges,
    unleveled = unleveled,
    violating_edges = violating_edges,
    illegal_inheritance = illegal_inheritance,
  }
end

local function set_diff(a_list, b_list, key_fn)
  local a_map, b_map = {}, {}
  for _, v in ipairs(a_list or {}) do a_map[key_fn(v)] = true end
  for _, v in ipairs(b_list or {}) do b_map[key_fn(v)] = true end
  local only_lua, only_ir = {}, {}
  for k in pairs(a_map) do
    if not b_map[k] then only_lua[#only_lua + 1] = k end
  end
  for k in pairs(b_map) do
    if not a_map[k] then only_ir[#only_ir + 1] = k end
  end
  table.sort(only_lua)
  table.sort(only_ir)
  return {
    only_lua = only_lua,
    only_ir = only_ir,
    total_diff = #only_lua + #only_ir,
  }
end

local function edge_key(e)
  return e.from .. " -> " .. e.to
end

local function id_key(id)
  return id
end

--- 对比纯 Lua 扫描结果与 IR 三元组集合差异。
function M.compare_triples(lua_res, ir_res)
  return {
    modules_diff = set_diff(lua_res.modules, ir_res.modules, id_key),
    internal_diff = set_diff(lua_res.internal_edges, ir_res.internal_edges, edge_key),
    foreign_diff = set_diff(lua_res.foreign_edges, ir_res.foreign_edges, edge_key),
  }
end

local function extract_scan_opts_from_policy_edn(policy_doc, root)
  local sources = {}
  local raw_sources = policy_doc[":sources"]
  if type(raw_sources) == "table" and #raw_sources > 0 then
    for _, s in ipairs(raw_sources) do
      sources[#sources + 1] = {
        root = s[":root"] or s[":src"] or policy_doc[":src"] or "src",
        prefix = s[":prefix"] or policy_doc[":prefix"],
        exclude = s[":exclude"],
      }
    end
  else
    sources[#sources + 1] = {
      root = policy_doc[":src"] or "src",
      prefix = policy_doc[":prefix"],
    }
  end

  local foreign_prefixes = {}
  for _, item in ipairs(policy_doc[":foreign"] or {}) do
    local name = kw_name(item)
    if name then foreign_prefixes[#foreign_prefixes + 1] = name end
  end

  return {
    root = root,
    sources = sources,
    top_prefix = policy_doc[":prefix"],
    exclude = policy_doc[":exclude"] or {},
    foreign_prefixes = foreign_prefixes,
  }
end

local function format_diff_lines(label, diff, out)
  if diff.total_diff == 0 then return end
  out[#out + 1] = string.format("%s 存在差异 (only_lua=%d, only_ir=%d):",
    label, #diff.only_lua, #diff.only_ir)
  for _, item in ipairs(diff.only_lua) do
    out[#out + 1] = "  [only_lua] " .. item
  end
  for _, item in ipairs(diff.only_ir) do
    out[#out + 1] = "  [only_ir]  " .. item
  end
end

function M.run(opts, env)
  local exe, exe_err = M.resolve_uml_viewer(opts)
  if not exe then
    exit_code.unavailable(exe_err)
  end

  local root_input = opts.root or (env and env.repo_root) or "."
  local root, root_err = seam.absolute(root_input)
  if not root then
    io.stderr:write("arch-parity: 无效的 --root 目录: " .. tostring(root_err) .. "\n")
    return exit_code.USAGE
  end

  local policy_input = opts.policy or (root .. "/" .. M.DEFAULT_POLICY)
  local policy_path = seam.is_absolute(policy_input)
    and seam.normalize(policy_input)
    or seam.normalize(root .. "/" .. policy_input)
  local policy_raw, p_err = seam.read_file(policy_path)
  if not policy_raw then
    io.stderr:write("arch-parity: 无法读取 policy 文件 " .. policy_path .. ": " .. tostring(p_err) .. "\n")
    return exit_code.FAILURE
  end
  local policy_doc, parse_err = uml_policy_guard.parse_edn(policy_raw)
  if not policy_doc or type(policy_doc) ~= "table" then
    io.stderr:write("arch-parity: 无法解析 policy EDN: " .. tostring(parse_err) .. "\n")
    return exit_code.FAILURE
  end

  local tmp_base = root .. "/tmp"
  seam.ensure_dir(tmp_base)
  local tmp_dir = seam.unique_dir(tmp_base, "arch-parity", "arch-parity")
  local ir_out = tmp_dir .. "/ir.edn"

  local ok, failures, stats = pcall(function()
    local code, _, stderr = seam.capture_split({
      argv = { exe, "ir", "--root", root, policy_path, ir_out },
      cwd = root,
      tmp_dir = tmp_base,
    })

    local failures = {}
    if code ~= 0 then
      failures[#failures + 1] = string.format("uml-viewer ir 失败（退出码 %s）: %s",
        tostring(code), tostring(stderr))
      return failures
    end
    if tostring(stderr):lower():find("unresolved dynamic require", 1, true) then
      failures[#failures + 1] = "uml-viewer ir stderr 含 Unresolved dynamic require:\n" .. tostring(stderr)
    end

    local ir_raw, ir_err = seam.read_file(ir_out)
    if not ir_raw then
      failures[#failures + 1] = "无法读取生成的 IR 文件: " .. tostring(ir_err)
      return failures
    end
    local ir_doc, ir_parse_err = uml_policy_guard.parse_edn(ir_raw)
    if not ir_doc or type(ir_doc) ~= "table" then
      failures[#failures + 1] = "无法解析生成的 IR EDN: " .. tostring(ir_parse_err)
      return failures
    end

    local ir_res = M.inspect_ir(ir_doc)
    if #ir_res.unleveled > 0 then
      failures[#failures + 1] = string.format("IR 中存在 %d 个未分层模块: %s",
        #ir_res.unleveled, table.concat(ir_res.unleveled, ", "))
    end
    if #ir_res.violating_edges > 0 then
      local items = {}
      for _, e in ipairs(ir_res.violating_edges) do items[#items + 1] = edge_key(e) end
      failures[#failures + 1] = string.format("IR 中存在 %d 条 :violating 边: %s",
        #ir_res.violating_edges, table.concat(items, ", "))
    end
    if #ir_res.illegal_inheritance > 0 then
      local items = {}
      for _, e in ipairs(ir_res.illegal_inheritance) do
        items[#items + 1] = string.format("%s -> %s (L%d->L%d)", e.from, e.to, e.from_level, e.to_level)
      end
      failures[#failures + 1] = string.format("IR 中存在 %d 条非法跨层 :inheritance 边: %s",
        #ir_res.illegal_inheritance, table.concat(items, ", "))
    end

    local scan_opts = extract_scan_opts_from_policy_edn(policy_doc, root)
    local lua_res = scan.scan_project(scan_opts)
    if #lua_res.dynamic_requires > 0 then
      local items = {}
      for _, d in ipairs(lua_res.dynamic_requires) do
        items[#items + 1] = string.format("%s:%d(%s)", d.file, d.line, d.expr)
      end
      failures[#failures + 1] = string.format("纯 Lua 扫描发现 %d 条动态 require: %s",
        #lua_res.dynamic_requires, table.concat(items, ", "))
    end

    local cmp = M.compare_triples(lua_res, ir_res)
    format_diff_lines("modules", cmp.modules_diff, failures)
    format_diff_lines("internal_edges", cmp.internal_diff, failures)
    format_diff_lines("foreign_edges", cmp.foreign_diff, failures)

    return failures, {
      modules = #lua_res.modules,
      internal_edges = #lua_res.internal_edges,
      foreign_edges = #lua_res.foreign_edges,
    }
  end)

  seam.remove(tmp_dir)

  if not ok then
    error(failures, 0)
  end

  if #failures > 0 then
    io.stderr:write("arch-parity: 校验失败：\n")
    for _, line in ipairs(failures) do
      io.stderr:write("  - " .. line .. "\n")
    end
    return exit_code.FAILURE
  end

  io.write(string.format("arch-parity: 校验通过（modules=%d, internal_edges=%d, foreign_edges=%d, diff=0）\n",
    stats.modules, stats.internal_edges, stats.foreign_edges))
  return exit_code.OK
end

function M.main(args, env)
  local opts, err = M.parse(args or {})
  if not opts then
    io.stderr:write("arch-parity: " .. err .. "\n\n" .. M.usage())
    return exit_code.USAGE
  end
  if opts.help then
    io.write(M.usage())
    return exit_code.OK
  end
  return exit_code.protect(M.run, opts, env)
end

return M
