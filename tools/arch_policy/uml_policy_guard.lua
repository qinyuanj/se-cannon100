-- policy.edn 投影与防漂移守卫，兼提供通用纯 Lua EDN 解析器（供 arch_parity 复用，JUD-1）。
local levels = require("tools.arch_policy.levels")

local M = {}

local function edn_string(value)
  local escaped = tostring(value or ""):gsub("\\", "\\\\"):gsub('"', '\\"')
  return '"' .. escaped .. '"'
end

local function kw_name(value)
  if type(value) ~= "string" then return nil end
  if value:sub(1, 1) == ":" then return value:sub(2) end
  return value
end

--- 纯 Lua EDN 解析器：支持 map/vector/list/set/string/keyword/number/bool/nil/注释/#_/#tag。
-- 返回 (value, nil) 或 (nil, err_message)。
function M.parse_edn(src)
  if type(src) ~= "string" then
    return nil, "EDN source must be a string"
  end
  local pos, len, line = 1, #src, 1

  local function fail(msg)
    error(string.format("EDN parse error (line %d): %s", line, msg), 0)
  end

  local function skip_ws()
    while pos <= len do
      local c = src:sub(pos, pos)
      if c == "\n" then
        line = line + 1
        pos = pos + 1
      elseif c == ";" then
        local nl = src:find("\n", pos + 1, true)
        if nl then
          line = line + 1
          pos = nl + 1
        else
          pos = len + 1
        end
      elseif c == "," or c:match("%s") then
        pos = pos + 1
      else
        break
      end
    end
  end

  local parse_value

  local function parse_string()
    pos = pos + 1
    local out = {}
    while pos <= len do
      local c = src:sub(pos, pos)
      if c == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif c == "\\" then
        pos = pos + 1
        local esc = src:sub(pos, pos)
        if esc == "n" then out[#out + 1] = "\n"
        elseif esc == "r" then out[#out + 1] = "\r"
        elseif esc == "t" then out[#out + 1] = "\t"
        elseif esc == '"' then out[#out + 1] = '"'
        elseif esc == "\\" then out[#out + 1] = "\\"
        elseif esc == "u" then
          local hex = src:sub(pos + 1, pos + 4)
          local cp = tonumber(hex, 16)
          out[#out + 1] = cp and utf8.char(cp) or ("\\u" .. hex)
          pos = pos + 4
        else
          out[#out + 1] = esc
        end
        pos = pos + 1
      else
        if c == "\n" then line = line + 1 end
        out[#out + 1] = c
        pos = pos + 1
      end
    end
    fail("unterminated string")
  end

  local function parse_seq(close_ch)
    pos = pos + 1
    local list = {}
    while true do
      skip_ws()
      if pos > len then fail("unterminated sequence expecting '" .. close_ch .. "'") end
      if src:sub(pos, pos) == close_ch then
        pos = pos + 1
        return list
      end
      list[#list + 1] = parse_value()
    end
  end

  local function parse_map()
    pos = pos + 1
    local tbl = {}
    while true do
      skip_ws()
      if pos > len then fail("unterminated map") end
      if src:sub(pos, pos) == "}" then
        pos = pos + 1
        return tbl
      end
      local k = parse_value()
      skip_ws()
      if pos > len or src:sub(pos, pos) == "}" then
        fail("odd number of forms in map")
      end
      local v = parse_value()
      tbl[k] = v
    end
  end

  local function parse_atom()
    local start = pos
    while pos <= len do
      local c = src:sub(pos, pos)
      if c:match('[%s,;{}%[%]%(%)"]') then break end
      pos = pos + 1
    end
    if pos == start then
      fail("unexpected character '" .. src:sub(pos, pos) .. "'")
    end
    local tok = src:sub(start, pos - 1)
    if tok == "true" then return true
    elseif tok == "false" then return false
    elseif tok == "nil" then return nil
    elseif tok:sub(1, 1) == ":" then return tok
    else
      local num = tonumber(tok)
      if num ~= nil then return num end
      return tok
    end
  end

  parse_value = function()
    skip_ws()
    if pos > len then fail("unexpected end of input") end
    local c = src:sub(pos, pos)
    if c == "{" then return parse_map()
    elseif c == "[" then return parse_seq("]")
    elseif c == "(" then return parse_seq(")")
    elseif c == '"' then return parse_string()
    elseif c == "#" then
      local nxt = src:sub(pos + 1, pos + 1)
      if nxt == "{" then
        pos = pos + 1
        return parse_seq("}")
      elseif nxt == "_" then
        pos = pos + 2
        parse_value()
        return parse_value()
      else
        pos = pos + 1
        parse_atom()
        return parse_value()
      end
    else
      return parse_atom()
    end
  end

  local ok, result = pcall(function()
    skip_ws()
    if pos > len then fail("empty EDN document") end
    local value = parse_value()
    skip_ws()
    if pos <= len then fail("trailing content after top-level form") end
    return value
  end)
  if not ok then
    return nil, tostring(result)
  end
  return result, nil
end

local function format_string_vector(list)
  local parts = {}
  for _, item in ipairs(list or {}) do
    parts[#parts + 1] = edn_string(item)
  end
  return "[" .. table.concat(parts, " ") .. "]"
end

local function format_keyword_vector(list)
  local parts = {}
  for _, item in ipairs(list or {}) do
    parts[#parts + 1] = ":" .. tostring(item)
  end
  return "[" .. table.concat(parts, " ") .. "]"
end

local function format_source_entry(src)
  local parts = {
    ":lang :" .. tostring(src.lang or "lua"),
    ":root " .. edn_string(src.root),
    ":prefix " .. edn_string(src.prefix),
  }
  if type(src.exclude) == "table" and #src.exclude > 0 then
    parts[#parts + 1] = ":exclude " .. format_string_vector(src.exclude)
  end
  return "{" .. table.concat(parts, " ") .. "}"
end

--- 从已编译的策略对象确定性生成规范的 policy.edn 文本（LF 换行、末尾换行、零 BOM）。
function M.project_policy_edn(compiled_policy)
  assert(type(compiled_policy) == "table", "compiled_policy must be a table")
  local sources = {}
  for _, src in ipairs(compiled_policy.sources or {}) do
    sources[#sources + 1] = format_source_entry(src)
  end
  local lines = {
    "{:sources [" .. table.concat(sources, "\n           ") .. "]",
    " :exclude " .. format_string_vector(compiled_policy.exclude or {}),
    " :foreign " .. format_keyword_vector(compiled_policy.foreign or {}),
    " :hierarchical " .. (compiled_policy.hierarchical and "true" or "false"),
    " :levels " .. levels.format_edn(compiled_policy.level_groups or {}, "         "),
    " :out " .. edn_string(compiled_policy.out or "") .. "}",
    "",
  }
  return table.concat(lines, "\n")
end

local function equal_string_array(a, b)
  if type(a) ~= "table" or type(b) ~= "table" or #a ~= #b then
    return false
  end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function normalize_keyword_array(list)
  if type(list) ~= "table" then return nil end
  local out = {}
  for i = 1, #list do
    local v = list[i]
    if type(v) ~= "string" or v:sub(1, 1) ~= ":" then
      return nil
    end
    out[i] = v:sub(2)
  end
  return out
end

local function normalize_sources(raw_sources)
  if type(raw_sources) ~= "table" then return nil end
  local out = {}
  for i = 1, #raw_sources do
    local s = raw_sources[i]
    if type(s) ~= "table" then return nil end
    local lang = kw_name(s[":lang"])
    local root = s[":root"]
    local prefix = s[":prefix"]
    local exc = s[":exclude"]
    if type(lang) ~= "string" or type(root) ~= "string" or type(prefix) ~= "string" then
      return nil
    end
    if exc ~= nil and type(exc) ~= "table" then
      return nil
    end
    out[i] = {
      lang = lang,
      root = root,
      prefix = prefix,
      exclude = exc or {},
    }
  end
  return out
end

local function compare_sources(expected, actual)
  if type(actual) ~= "table" or #expected ~= #actual then
    return false
  end
  for i = 1, #expected do
    local e, a = expected[i], actual[i]
    if (e.lang or "lua") ~= a.lang
      or e.root ~= a.root
      or e.prefix ~= a.prefix
      or not equal_string_array(e.exclude or {}, a.exclude or {}) then
      return false
    end
  end
  return true
end

local function compare_levels(expected, actual_raw)
  if type(actual_raw) ~= "table" or #expected ~= #actual_raw then
    return false
  end
  for i = 1, #expected do
    local norm = normalize_keyword_array(actual_raw[i])
    if not norm or not equal_string_array(expected[i], norm) then
      return false
    end
  end
  return true
end

--- 校验真实 policy.edn 文本是否与编译策略一致。
-- 逐字段严格比对 :sources/:exclude/:foreign/:hierarchical/:out/:levels；
-- 允许保留合法的 :proposals / :omit 字段而不误报。
function M.check_policy_edn(compiled_policy, actual_edn_text)
  local doc, err = M.parse_edn(actual_edn_text)
  if not doc or type(doc) ~= "table" then
    return {
      ok = false,
      diffs = {
        { field = "<syntax>", message = err or "policy.edn must be an EDN map" },
      },
    }
  end

  local diffs = {}

  local actual_sources = normalize_sources(doc[":sources"])
  if not actual_sources or not compare_sources(compiled_policy.sources or {}, actual_sources) then
    diffs[#diffs + 1] = {
      field = ":sources",
      message = ":sources 与 tools/arch_policy/policy.json 不一致",
    }
  end

  if not equal_string_array(compiled_policy.exclude or {}, doc[":exclude"]) then
    diffs[#diffs + 1] = {
      field = ":exclude",
      message = ":exclude 与 tools/arch_policy/policy.json 不一致",
    }
  end

  local actual_foreign = normalize_keyword_array(doc[":foreign"])
  if not actual_foreign or not equal_string_array(compiled_policy.foreign or {}, actual_foreign) then
    diffs[#diffs + 1] = {
      field = ":foreign",
      message = ":foreign 与 tools/arch_policy/policy.json 不一致",
    }
  end

  if doc[":hierarchical"] ~= (compiled_policy.hierarchical == true) then
    diffs[#diffs + 1] = {
      field = ":hierarchical",
      message = ":hierarchical 与 tools/arch_policy/policy.json 不一致",
    }
  end

  if doc[":out"] ~= compiled_policy.out then
    diffs[#diffs + 1] = {
      field = ":out",
      message = ":out 与 tools/arch_policy/policy.json 不一致",
    }
  end

  if not compare_levels(compiled_policy.level_groups or {}, doc[":levels"]) then
    diffs[#diffs + 1] = {
      field = ":levels",
      message = ":levels 与 tools/arch_policy/levels.edn 不一致",
    }
  end

  -- 检查可选的 :proposals / :omit 合法性（允许保留，但若为非集合畸形值则告警）
  if doc[":proposals"] ~= nil and type(doc[":proposals"]) ~= "table" then
    diffs[#diffs + 1] = {
      field = ":proposals",
      message = ":proposals 必须是向量或集合",
    }
  end
  if doc[":omit"] ~= nil and type(doc[":omit"]) ~= "table" then
    diffs[#diffs + 1] = {
      field = ":omit",
      message = ":omit 必须是向量或集合",
    }
  end

  return {
    ok = (#diffs == 0),
    diffs = diffs,
    parsed = doc,
  }
end

return M
