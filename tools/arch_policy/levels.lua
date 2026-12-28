-- 架构层序配置的受限纯 Lua EDN reader。
-- 只接受 `{:levels [[...]]}` 或顶层二维层向量 `[[...]]`，所有层元素必须是无 namespace 的合法关键字；
-- 拒绝空层、空列表、重复前缀、非法语法与尾随内容，所有错误均带来源与行号。
local M = {}

local SEGMENT_PATTERN = "^[A-Za-z_][A-Za-z0-9_%-]*$"

local function is_valid_keyword(name)
  if name == "" or name:sub(1, 1) == "." or name:sub(-1) == "." or name:find("..", 1, true) then
    return false
  end
  for seg in name:gmatch("[^.]+") do
    if not seg:match(SEGMENT_PATTERN) then
      return false
    end
  end
  return true
end

local function parse_levels(text)
  if type(text) ~= "string" then
    error({ line = 1, message = "levels text must be a string" }, 0)
  end
  local cursor, line = 1, 1
  local length = #text

  local function fail(message, at_line)
    error({ line = at_line or line, message = message }, 0)
  end

  local function skip_space()
    while cursor <= length do
      local ch = text:sub(cursor, cursor)
      if ch == "\n" then
        line = line + 1
        cursor = cursor + 1
      elseif ch == " " or ch == "\t" or ch == "\r" or ch == "," then
        cursor = cursor + 1
      elseif ch == ";" then
        while cursor <= length and text:sub(cursor, cursor) ~= "\n" do
          cursor = cursor + 1
        end
      else
        return
      end
    end
  end

  local function expect(ch)
    skip_space()
    if text:sub(cursor, cursor) ~= ch then
      fail("expected '" .. ch .. "'")
    end
    cursor = cursor + 1
  end

  local function read_keyword()
    skip_space()
    local at_line = line
    if text:sub(cursor, cursor) ~= ":" then
      fail("expected a level keyword starting with ':'", at_line)
    end
    cursor = cursor + 1
    local first = cursor
    while cursor <= length and not text:sub(cursor, cursor):match("[%s,%[%]{}();\"]") do
      cursor = cursor + 1
    end
    local name = text:sub(first, cursor - 1)
    if name:find("/", 1, true) then
      fail("invalid level keyword :" .. name .. " (namespaces are not supported)", at_line)
    end
    if not is_valid_keyword(name) then
      fail("invalid level keyword :" .. name, at_line)
    end
    return name, at_line
  end

  local function read_groups_vector()
    expect("[")
    skip_space()
    if text:sub(cursor, cursor) == "]" then
      fail(":levels must contain at least one level group")
    end
    local groups, lines = {}, {}
    while true do
      skip_space()
      if cursor > length then
        fail("unclosed :levels vector")
      end
      if text:sub(cursor, cursor) == "]" then
        cursor = cursor + 1
        break
      end
      expect("[")
      local group = {}
      local group_line = line
      while true do
        skip_space()
        if cursor > length then
          fail("unclosed level group")
        end
        if text:sub(cursor, cursor) == "]" then
          cursor = cursor + 1
          break
        end
        local name, name_line = read_keyword()
        if lines[name] ~= nil then
          fail("duplicate level prefix :" .. name, name_line)
        end
        lines[name] = name_line
        group[#group + 1] = name
      end
      if #group == 0 then
        fail("level groups must not be empty", group_line)
      end
      groups[#groups + 1] = group
    end
    return groups, lines
  end

  skip_space()
  if cursor > length then
    fail("empty levels configuration")
  end

  local groups, lines
  local first_ch = text:sub(cursor, cursor)
  if first_ch == "{" then
    cursor = cursor + 1
    skip_space()
    if text:sub(cursor, cursor) == "}" then
      fail("missing :levels")
    end
    local seen_levels = false
    while true do
      skip_space()
      if cursor > length then
        fail("unclosed top-level map")
      end
      if text:sub(cursor, cursor) == "}" then
        cursor = cursor + 1
        break
      end
      local key, key_line = read_keyword()
      if key ~= "levels" then
        fail("only the :levels top-level key is allowed (got :" .. key .. ")", key_line)
      end
      if seen_levels then
        fail("duplicate :levels key", key_line)
      end
      seen_levels = true
      groups, lines = read_groups_vector()
    end
    if not seen_levels then
      fail("missing :levels")
    end
  elseif first_ch == "[" then
    groups, lines = read_groups_vector()
  else
    fail("expected '{' or '[' at top level")
  end

  skip_space()
  if cursor <= length then
    fail("trailing content after levels definition")
  end
  return groups, lines
end

--- 读取受限 EDN 层序配置，成功返回 (groups, lines)，失败返回 (nil, nil, err_message)。
function M.read(text, source)
  local label = tostring(source or "<levels.edn>")
  local ok, groups, lines = pcall(parse_levels, text)
  if not ok then
    local detail = type(groups) == "table" and groups or { line = 1, message = tostring(groups) }
    return nil, nil, string.format("%s (line %d): %s", label, detail.line or 1, tostring(detail.message))
  end
  return groups, lines
end

--- 将层组数组格式化为确定性的 EDN 二维关键字向量文本（供 policy.edn 投影复用）。
function M.format_edn(groups, indent)
  local pad = indent or ""
  local rendered = {}
  for _, group in ipairs(groups or {}) do
    local items = {}
    for _, name in ipairs(group) do
      items[#items + 1] = ":" .. tostring(name)
    end
    rendered[#rendered + 1] = "[" .. table.concat(items, " ") .. "]"
  end
  if #rendered == 0 then
    return "[]"
  end
  return "[" .. table.concat(rendered, "\n" .. pad .. " ") .. "]"
end

return M
