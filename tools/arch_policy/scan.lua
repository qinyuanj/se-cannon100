-- 纯 Lua 5.4 架构依赖扫描器（仅依赖标准库 + lfs，零外部二进制依赖）。
-- 面向 se-cannon100 三端架构守卫，兼顾与 uml-viewer ir 的口径对齐、防绕过补强，
-- 并作为 repo_contracts_test.lua 的唯一词法与沙箱/引擎全局检测真源（JUD-1）。
local lfs = require("lfs")

local M = {}

M.SE_ENGINE_GLOBALS = {
  "game",
  "Vector2",
  "Vector3",
  "CFrame",
  "Color",
  "Color3",
  "Enums",
  "RemoteEvent",
  "DataStoreGetOptions",
  "DataStoreSetOptions",
  "DataStoreOptions",
  "RaycastParams",
  "OverlapParams",
}

M.SANDBOX_LIBS = {
  "os",
  "io",
  "package",
  "debug",
}

local SKIP_DIRS = {
  lua_modules = true,
  spec = true,
  tests = true,
  test = true,
  dist = true,
  build = true,
  target = true,
  out = true,
  coverage = true,
}

local function count_newlines(str)
  local n = 0
  for _ in str:gmatch("\n") do n = n + 1 end
  return n
end

local function long_bracket_end(src, pos)
  local eq = src:match("^%[(=*)%[", pos)
  if not eq then return nil end
  local close = "]" .. eq .. "]"
  local _, stop = src:find(close, pos + 2 + #eq, true)
  return stop or #src
end

local function decode_lua_string(raw)
  local chunk = load("return " .. raw, "=scan_str", "t", {})
  if not chunk then return nil end
  local ok, val = pcall(chunk)
  if ok and type(val) == "string" then return val end
  return nil
end

--- 将 Lua 源码分词为 { kind, value, line } 序列。
-- kind: "ident" | "string" | "number" | "punct"
-- 自动跳过空白、单行注释与长注释，完整解码单引号、双引号与长括号字符串。
function M.tokenize(src)
  local out = {}
  local i, len, line = 1, #src, 1
  while i <= len do
    local c = src:sub(i, i)
    if c == "\n" then
      line = line + 1
      i = i + 1
    elseif c:match("%s") then
      i = i + 1
    elseif c == "-" and src:sub(i, i + 1) == "--" then
      local stop = long_bracket_end(src, i + 2)
      if stop then
        line = line + count_newlines(src:sub(i, stop))
        i = stop + 1
      else
        local nl = src:find("\n", i + 2, true)
        i = nl or (len + 1)
      end
    elseif c == '"' or c == "'" then
      local j = i + 1
      local stop = nil
      while j <= len do
        local ch = src:sub(j, j)
        if ch == "\\" then
          if src:sub(j + 1, j + 1) == "\n" then line = line + 1 end
          j = j + 2
        elseif ch == c then
          stop = j
          break
        elseif ch == "\n" then
          break
        else
          j = j + 1
        end
      end
      if stop then
        local inner = src:sub(i + 1, stop - 1)
        local decoded = inner:find("\\", 1, true) and decode_lua_string(src:sub(i, stop)) or inner
        out[#out + 1] = { kind = "string", value = decoded or "", line = line }
        i = stop + 1
      else
        out[#out + 1] = { kind = "punct", value = c, line = line }
        i = i + 1
      end
    elseif c == "[" and src:match("^%[=*%[", i) then
      local stop = long_bracket_end(src, i)
      local raw = src:sub(i, stop)
      local decoded = decode_lua_string(raw)
      out[#out + 1] = { kind = "string", value = decoded or raw, line = line }
      line = line + count_newlines(raw)
      i = stop + 1
    elseif c:match("[%a_]") then
      local word = src:match("^[%a_][%w_]*", i)
      out[#out + 1] = { kind = "ident", value = word, line = line }
      i = i + #word
    elseif c:match("%d") or (c == "." and src:sub(i + 1, i + 1):match("%d")) then
      local num = src:match("^0[xX][%da-fA-F]+%.?[%da-fA-F]*[pP]?[%+%-]?%d*", i)
        or src:match("^%d*%.?%d+[eE][%+%-]?%d+", i)
        or src:match("^%d+%.?%d*", i)
        or src:match("^%.%d+", i)
      out[#out + 1] = { kind = "number", value = num, line = line }
      i = i + #num
    else
      local three = src:sub(i, i + 2)
      local two = src:sub(i, i + 1)
      if three == "..." then
        out[#out + 1] = { kind = "punct", value = "...", line = line }
        i = i + 3
      elseif two == ".." or two == "==" or two == "~=" or two == "<=" or two == ">=" or two == "//" or two == "::" then
        out[#out + 1] = { kind = "punct", value = two, line = line }
        i = i + 2
      else
        out[#out + 1] = { kind = "punct", value = c, line = line }
        i = i + 1
      end
    end
  end
  return out
end

--- 兼容 repo_contracts_test.lua 的分词视图（复用 M.tokenize，避免双词法器漂移）。
function M.tokens(src)
  local toks = M.tokenize(src)
  local out = {}
  for i, t in ipairs(toks) do
    out[i] = {
      value = t.value,
      string_literal = (t.kind == "string"),
      kind = t.kind,
      line = t.line,
    }
  end
  return out
end

local function is_punct(toks, idx, val)
  local t = toks[idx]
  return t ~= nil and t.kind == "punct" and t.value == val
end

local function is_ident(toks, idx, val)
  local t = toks[idx]
  if not t or t.kind ~= "ident" then return false end
  return val == nil or t.value == val
end

local function is_bare_ident(toks, idx, val)
  if not is_ident(toks, idx, val) then return false end
  return not is_punct(toks, idx - 1, ".") and not is_punct(toks, idx - 1, ":")
end

local function is_bare_call_ident(toks, idx, val)
  if not is_bare_ident(toks, idx, val) then return false end
  local prev = toks[idx - 1]
  if prev and prev.kind == "ident" and (prev.value == "local" or prev.value == "function") then
    return false
  end
  return true
end

function M.normalize_module_name(name)
  if type(name) ~= "string" or name == "" then return nil end
  local normalized = name:gsub("/", "."):gsub("%.init$", "")
  if normalized == "" then return nil end
  return normalized
end

local function parse_literal_table(toks, open_idx)
  if not is_punct(toks, open_idx, "{") then return nil end
  local items = {}
  local j = open_idx + 1
  while toks[j] and not is_punct(toks, j, "}") do
    if toks[j].kind ~= "string" then return nil end
    local norm = M.normalize_module_name(toks[j].value)
    if not norm then return nil end
    items[#items + 1] = norm
    j = j + 1
    if is_punct(toks, j, ",") or is_punct(toks, j, ";") then
      j = j + 1
    end
  end
  if not is_punct(toks, j, "}") or #items == 0 then return nil end
  return items, j
end

local function find_local_literal_table(toks, var_name, end_idx)
  for j = end_idx - 1, 1, -1 do
    if is_bare_ident(toks, j, "local")
      and is_ident(toks, j + 1, var_name)
      and is_punct(toks, j + 2, "=")
      and is_punct(toks, j + 3, "{") then
      local items = parse_literal_table(toks, j + 3)
      if items then return items end
    end
  end
  return nil
end

local BLOCK_OPENERS = { ["function"] = true, ["if"] = true, ["do"] = true, ["repeat"] = true }
local BLOCK_CLOSERS = { ["end"] = true, ["until"] = true }

local function block_is_open(toks, do_idx, target_idx)
  local depth = 1
  for j = do_idx + 1, target_idx - 1 do
    local t = toks[j]
    if t.kind == "ident" and is_bare_ident(toks, j) then
      if BLOCK_OPENERS[t.value] then
        depth = depth + 1
      elseif BLOCK_CLOSERS[t.value] then
        depth = depth - 1
        if depth == 0 then return false end
      end
    end
  end
  return true
end

local function resolve_loop_literal_modules(toks, req_idx, var_name)
  for f = req_idx - 1, 1, -1 do
    if is_bare_ident(toks, f, "for")
      and is_ident(toks, f + 1)
      and is_punct(toks, f + 2, ",")
      and is_ident(toks, f + 3, var_name)
      and is_bare_ident(toks, f + 4, "in")
      and (is_bare_ident(toks, f + 5, "ipairs") or is_bare_ident(toks, f + 5, "pairs"))
      and is_punct(toks, f + 6, "(") then
      local mods, after_expr
      if is_punct(toks, f + 7, "{") then
        local close_brace
        mods, close_brace = parse_literal_table(toks, f + 7)
        after_expr = close_brace and (close_brace + 1)
      elseif is_ident(toks, f + 7) then
        mods = find_local_literal_table(toks, toks[f + 7].value, f)
        after_expr = f + 8
      end
      if mods and after_expr
        and is_punct(toks, after_expr, ")")
        and is_bare_ident(toks, after_expr + 1, "do")
        and block_is_open(toks, after_expr + 1, req_idx) then
        return mods
      end
    end
  end
  return nil
end

local function skip_arg_expr(toks, start_idx)
  local depth = 0
  local j = start_idx
  while toks[j] do
    local t = toks[j]
    if t.kind == "punct" then
      if t.value == "(" or t.value == "{" or t.value == "[" then
        depth = depth + 1
      elseif t.value == ")" or t.value == "}" or t.value == "]" then
        if depth == 0 then return j end
        depth = depth - 1
      elseif t.value == "," and depth == 0 then
        return j
      end
    end
    j = j + 1
  end
  return j
end

local function inspect_call_arg(toks, arg_start, req_idx, req_line, add_req, add_dyn)
  local arg_end = skip_arg_expr(toks, arg_start)
  if arg_end <= arg_start then return end
  local first = toks[arg_start]
  if arg_end == arg_start + 1 then
    if first.kind == "string" then
      local norm = M.normalize_module_name(first.value)
      if norm then add_req(norm) end
      return
    elseif first.kind == "ident" then
      local mods = resolve_loop_literal_modules(toks, req_idx, first.value)
      if mods then
        for _, m in ipairs(mods) do add_req(m) end
      else
        add_dyn(req_line, first.value)
      end
      return
    end
  end
  local parts = {}
  for k = arg_start, math.min(arg_end - 1, arg_start + 7) do
    parts[#parts + 1] = toks[k].kind == "string" and string.format("%q", toks[k].value) or toks[k].value
  end
  add_dyn(req_line, table.concat(parts, " "))
end

--- 解析单个 Lua 源码字符串，返回 { requires = {...}, dynamic_requires = { { line, expr }, ... } }。
function M.scan_source(src)
  local toks = M.tokenize(src)
  local requires, req_seen = {}, {}
  local dynamics = {}
  local consumed = {}

  local function add_req(mod)
    if not req_seen[mod] then
      req_seen[mod] = true
      requires[#requires + 1] = mod
    end
  end
  local function add_dyn(line, expr)
    dynamics[#dynamics + 1] = { line = line, expr = expr }
  end

  for i = 1, #toks do
    if not consumed[i] then
      if is_bare_call_ident(toks, i, "pcall")
        and is_punct(toks, i + 1, "(")
        and is_bare_ident(toks, i + 2, "require")
        and is_punct(toks, i + 3, ",") then
        consumed[i + 2] = true
        inspect_call_arg(toks, i + 4, i + 2, toks[i + 2].line, add_req, add_dyn)
      elseif is_bare_call_ident(toks, i, "xpcall")
        and is_punct(toks, i + 1, "(")
        and is_bare_ident(toks, i + 2, "require")
        and is_punct(toks, i + 3, ",") then
        consumed[i + 2] = true
        local after_msgh = skip_arg_expr(toks, i + 4)
        if is_punct(toks, after_msgh, ",") then
          inspect_call_arg(toks, after_msgh + 1, i + 2, toks[i + 2].line, add_req, add_dyn)
        end
      elseif is_bare_call_ident(toks, i, "require") then
        local next_tok = toks[i + 1]
        if next_tok and next_tok.kind == "string" then
          local norm = M.normalize_module_name(next_tok.value)
          if norm then add_req(norm) end
        elseif is_punct(toks, i + 1, "(") then
          inspect_call_arg(toks, i + 2, i, toks[i].line, add_req, add_dyn)
        end
      end
    end
  end

  table.sort(requires)
  return {
    requires = requires,
    dynamic_requires = dynamics,
  }
end

local function to_set(list)
  local set = {}
  for _, item in ipairs(list or {}) do set[item] = true end
  return set
end

--- 检测源码中对 SE 沙箱裁剪库（os/io/package/debug）的裸全局访问（如 io.open、io["open"]）。
-- 返回 { { name = "io", line = 3 }, ... }。
function M.scan_sandbox_globals(src, sandbox_libs)
  local toks = M.tokenize(src)
  local targets = to_set(sandbox_libs or M.SANDBOX_LIBS)
  local hits = {}
  for i, tok in ipairs(toks) do
    if tok.kind == "ident"
      and targets[tok.value]
      and is_bare_ident(toks, i)
      and (is_punct(toks, i + 1, ".") or is_punct(toks, i + 1, "[")) then
      hits[#hits + 1] = { name = tok.value, line = tok.line }
    end
  end
  return hits
end

local function is_in_scopes(scopes, name)
  for k = #scopes, 1, -1 do
    if scopes[k][name] then return true end
  end
  return false
end

local function declare_local(scopes, name)
  scopes[#scopes][name] = true
end

local STATEMENT_STARTERS = {
  ["local"] = true,
  ["return"] = true,
  ["if"] = true,
  ["elseif"] = true,
  ["else"] = true,
  ["while"] = true,
  ["for"] = true,
  ["repeat"] = true,
  ["until"] = true,
  ["do"] = true,
  ["end"] = true,
  ["break"] = true,
  ["goto"] = true,
}

--- 检测源码中裸全局 SE 引擎符号引用（忽略属性访问、表字段键及已声明局部变量/形参）。
-- 返回 { { name = "Vector3", line = 12 }, ... }。
function M.scan_engine_globals(src, engine_globals)
  local toks = M.tokenize(src)
  local targets = to_set(engine_globals or M.SE_ENGINE_GLOBALS)
  local hits = {}

  local scopes = { {} }
  local bracket_stack = {}
  local pending_locals = nil
  local pending_line = nil
  local pending_brace_depth = 0
  local skip_next_do_depth = nil

  local function flush_pending_locals()
    if pending_locals then
      for _, name in ipairs(pending_locals) do
        declare_local(scopes, name)
      end
      pending_locals = nil
      pending_line = nil
    end
  end

  local i = 1
  local n = #toks
  while i <= n do
    local tok = toks[i]
    if pending_locals and #bracket_stack <= pending_brace_depth then
      if (tok.kind == "ident" and STATEMENT_STARTERS[tok.value] and is_bare_ident(toks, i))
        or (tok.kind == "punct" and tok.value == ";")
        or (tok.line > pending_line and tok.kind == "ident" and is_bare_ident(toks, i)) then
        flush_pending_locals()
      end
    end

    if tok.kind == "punct" then
      if tok.value == "{" or tok.value == "(" or tok.value == "[" then
        bracket_stack[#bracket_stack + 1] = tok.value
      elseif tok.value == "}" or tok.value == ")" or tok.value == "]" then
        if #bracket_stack > 0 then bracket_stack[#bracket_stack] = nil end
      end
      i = i + 1
    elseif tok.kind == "ident" and is_bare_ident(toks, i) then
      local val = tok.value
      if val == "local" then
        flush_pending_locals()
        if is_bare_ident(toks, i + 1, "function") and is_ident(toks, i + 2) then
          declare_local(scopes, toks[i + 2].value)
          i = i + 1
        else
          local names = {}
          local j = i + 1
          while j <= n and is_ident(toks, j) do
            names[#names + 1] = toks[j].value
            j = j + 1
            -- 跳过 Lua 5.4 <const> / <close> 属性标注
            if is_punct(toks, j, "<") and is_ident(toks, j + 1) and is_punct(toks, j + 2, ">") then
              j = j + 3
            end
            if is_punct(toks, j, ",") then
              j = j + 1
            else
              break
            end
          end
          if is_punct(toks, j, "=") then
            -- 延迟到初始化表达式结束后绑定，避免漏掉 `local game = game` 自引用
            pending_locals = names
            pending_line = toks[j].line
            pending_brace_depth = #bracket_stack
            i = j + 1
          else
            for _, name in ipairs(names) do declare_local(scopes, name) end
            i = j
          end
        end
      elseif val == "function" then
        local j = i + 1
        local is_method = false
        while j <= n and (is_ident(toks, j) or is_punct(toks, j, ".") or is_punct(toks, j, ":")) do
          if is_punct(toks, j, ":") then is_method = true end
          j = j + 1
        end
        scopes[#scopes + 1] = {}
        if is_method then declare_local(scopes, "self") end
        if is_punct(toks, j, "(") then
          j = j + 1
          while j <= n and not is_punct(toks, j, ")") do
            if is_ident(toks, j) then
              declare_local(scopes, toks[j].value)
            end
            j = j + 1
          end
          if is_punct(toks, j, ")") then j = j + 1 end
        end
        i = j
      elseif val == "for" then
        flush_pending_locals()
        scopes[#scopes + 1] = {}
        skip_next_do_depth = #bracket_stack
        local j = i + 1
        while j <= n and is_ident(toks, j) do
          declare_local(scopes, toks[j].value)
          j = j + 1
          if is_punct(toks, j, ",") then
            j = j + 1
          else
            break
          end
        end
        i = j
      elseif val == "if" or val == "repeat" then
        flush_pending_locals()
        scopes[#scopes + 1] = {}
        i = i + 1
      elseif val == "do" then
        flush_pending_locals()
        if skip_next_do_depth ~= nil and #bracket_stack == skip_next_do_depth then
          skip_next_do_depth = nil
        else
          scopes[#scopes + 1] = {}
        end
        i = i + 1
      elseif val == "end" or val == "until" then
        flush_pending_locals()
        if #scopes > 1 then scopes[#scopes] = nil end
        i = i + 1
      else
        local is_table_key = bracket_stack[#bracket_stack] == "{"
          and is_punct(toks, i + 1, "=")
          and (is_punct(toks, i - 1, "{") or is_punct(toks, i - 1, ",") or is_punct(toks, i - 1, ";"))
        if targets[val] and not is_table_key and not is_in_scopes(scopes, val) then
          hits[#hits + 1] = { name = val, line = tok.line }
        end
        i = i + 1
      end
    else
      i = i + 1
    end
  end

  return hits
end

local function merge_sets(a, b)
  local out = {}
  for k, v in pairs(a or {}) do out[k] = v end
  for k, v in pairs(b or {}) do out[k] = v end
  return out
end

local function normalize_path(p)
  return (tostring(p or ""):gsub("\\", "/"):gsub("/+$", ""))
end

local function read_file(path)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local body = f:read("a") or ""
  f:close()
  return body
end

local function accepts_relative(rel, exclude_set)
  if not rel:match("%.lua$") or rel:match("_spec%.lua$") then
    return false
  end
  local dir_part = rel:match("^(.*)/[^/]+$")
  if dir_part then
    for seg in dir_part:gmatch("[^/]+") do
      if seg:sub(1, 1) == "." or SKIP_DIRS[seg] or exclude_set[seg] then
        return false
      end
    end
  end
  return true
end

local function accepts_dir_name(name, exclude_set)
  if name:sub(1, 1) == "." or SKIP_DIRS[name] or exclude_set[name] then
    return false
  end
  return true
end

local function walk_lua_files(abs_dir, rel_prefix, exclude_set, out)
  local entries = {}
  for name in lfs.dir(abs_dir) do
    if name ~= "." and name ~= ".." then
      entries[#entries + 1] = name
    end
  end
  table.sort(entries)
  for _, name in ipairs(entries) do
    local abs_path = abs_dir .. "/" .. name
    local rel_path = rel_prefix == "" and name or (rel_prefix .. "/" .. name)
    local mode = lfs.symlinkattributes(abs_path, "mode")
    if mode == "directory" then
      if accepts_dir_name(name, exclude_set) then
        walk_lua_files(abs_path, rel_path, exclude_set, out)
      end
    elseif mode == "file" then
      if accepts_relative(rel_path, exclude_set) then
        out[#out + 1] = { abs_path = abs_path, rel_to_source = rel_path }
      end
    elseif mode == "link" then
      error("source symbolic link unsupported: " .. abs_path)
    end
  end
end

local function module_path(rel)
  local r = rel:gsub("%.lua$", "")
  if r == "init" then
    r = ""
  else
    r = r:gsub("/init$", "")
  end
  return (r:gsub("/", "."))
end

local function module_relative(rel_to_source)
  local r = rel_to_source
  for _, pfx in ipairs({ "src/lua/", "src/", "lua/" }) do
    if r:sub(1, #pfx) == pfx then
      r = r:sub(#pfx + 1)
    end
  end
  return module_path(r)
end

local function ns_join(ns_prefix, rel)
  if ns_prefix == "" then return rel end
  if rel == "" then return ns_prefix end
  return ns_prefix .. "." .. rel
end

local function id_of(ns, top_prefix)
  if top_prefix and top_prefix ~= "" then
    local pfx = top_prefix .. "."
    if ns:sub(1, #pfx) == pfx then
      return ns:sub(#pfx + 1)
    end
  end
  return ns
end

function M.matches_prefix(id, prefix)
  if type(id) ~= "string" or type(prefix) ~= "string" or prefix == "" then
    return false
  end
  return id == prefix or id:sub(1, #prefix + 1) == prefix .. "."
end

local function collapse_foreign_edges(raw_edges, prefixes)
  local collapsed, seen = {}, {}
  for _, e in ipairs(raw_edges) do
    local best = nil
    for _, pfx in ipairs(prefixes) do
      if M.matches_prefix(e.to, pfx) and (best == nil or #pfx > #best) then
        best = pfx
      end
    end
    if best and e.from ~= best then
      local key = e.from .. "\0" .. best
      if not seen[key] then
        seen[key] = true
        collapsed[#collapsed + 1] = { from = e.from, to = best }
      end
    end
  end
  table.sort(collapsed, function(a, b)
    if a.from ~= b.from then return a.from < b.from end
    return a.to < b.to
  end)
  return collapsed
end

local function sort_edges(edges)
  table.sort(edges, function(a, b)
    if a.from ~= b.from then return a.from < b.from end
    return a.to < b.to
  end)
  return edges
end

--- 扫描项目目录并输出标准三元组 + 动态 require 列表 + 模块文件路径映射。
function M.scan_project(opts)
  local project_root = normalize_path(assert(opts.root, "opts.root 必填"))
  local sources = assert(opts.sources, "opts.sources 必填")
  local global_exclude = to_set(opts.exclude)
  local top_prefix = opts.top_prefix

  local modules = {}
  local module_set = {}
  local module_files = {}
  local module_sources = {}
  local source_records = {}

  for _, src_cfg in ipairs(sources) do
    local src_rel_root = normalize_path(src_cfg.root)
    local abs_src_root = project_root .. "/" .. src_rel_root
    local ns_prefix = src_cfg.prefix or top_prefix or "app"
    local exclude_set = merge_sets(global_exclude, to_set(src_cfg.exclude))

    local files = {}
    local mode = lfs.symlinkattributes(abs_src_root, "mode")
    if mode == "directory" then
      walk_lua_files(abs_src_root, "", exclude_set, files)
    end

    local by_rel, by_ns, by_path = {}, {}, {}
    local metas = {}
    for _, f in ipairs(files) do
      local rel = module_relative(f.rel_to_source)
      local ns
      if rel == ns_prefix or rel:sub(1, #ns_prefix + 1) == ns_prefix .. "." then
        ns = rel
      else
        ns = ns_join(ns_prefix, rel)
      end
      local cid = id_of(ns, top_prefix)
      if module_set[cid] then
        error("duplicate module id: " .. cid)
      end
      module_set[cid] = true
      modules[#modules + 1] = cid

      local repo_rel = src_rel_root .. "/" .. f.rel_to_source
      module_files[cid] = repo_rel

      local p_src = module_path(f.rel_to_source)
      local p_repo = module_path(repo_rel)
      if p_src ~= "" and not by_path[p_src] then by_path[p_src] = cid end
      if p_repo ~= "" and not by_path[p_repo] then by_path[p_repo] = cid end
      if rel ~= "" and not by_rel[rel] then by_rel[rel] = cid end
      if ns ~= "" and not by_ns[ns] then by_ns[ns] = cid end

      metas[#metas + 1] = {
        abs_path = f.abs_path,
        repo_rel = repo_rel,
        cid = cid,
      }
    end
    source_records[#source_records + 1] = {
      metas = metas,
      by_rel = by_rel,
      by_ns = by_ns,
      by_path = by_path,
    }
  end

  table.sort(modules)

  local internal_edges, internal_seen = {}, {}
  local raw_foreign_edges, foreign_seen = {}, {}
  local dynamic_requires = {}

  for _, rec in ipairs(source_records) do
    local function resolve(name)
      local pkg = name:gsub("%.init$", "")
      for _, cand in ipairs({ name, pkg }) do
        local hit = rec.by_rel[cand] or rec.by_ns[cand] or rec.by_path[cand]
        if hit then return hit end
      end
      if module_set[name] then return name end
      if module_set[pkg] then return pkg end
      return nil
    end

    for _, meta in ipairs(rec.metas) do
      local body = assert(read_file(meta.abs_path))
      module_sources[meta.cid] = body
      local scanned = M.scan_source(body)
      for _, req in ipairs(scanned.requires) do
        local target = resolve(req)
        if target then
          if target ~= meta.cid then
            local key = meta.cid .. "\0" .. target
            if not internal_seen[key] then
              internal_seen[key] = true
              internal_edges[#internal_edges + 1] = { from = meta.cid, to = target }
            end
          end
        else
          local key = meta.cid .. "\0" .. req
          if not foreign_seen[key] then
            foreign_seen[key] = true
            raw_foreign_edges[#raw_foreign_edges + 1] = { from = meta.cid, to = req }
          end
        end
      end
      for _, dyn in ipairs(scanned.dynamic_requires) do
        dynamic_requires[#dynamic_requires + 1] = {
          file = meta.repo_rel,
          module = meta.cid,
          line = dyn.line,
          expr = dyn.expr,
        }
      end
    end
  end

  sort_edges(internal_edges)
  sort_edges(raw_foreign_edges)
  table.sort(dynamic_requires, function(a, b)
    if a.file ~= b.file then return a.file < b.file end
    return a.line < b.line
  end)

  local foreign_edges = opts.foreign_prefixes
    and collapse_foreign_edges(raw_foreign_edges, opts.foreign_prefixes)
    or raw_foreign_edges

  return {
    modules = modules,
    internal_edges = internal_edges,
    foreign_edges = foreign_edges,
    raw_foreign_edges = raw_foreign_edges,
    dynamic_requires = dynamic_requires,
    module_files = module_files,
    module_sources = module_sources,
  }
end

return M
