-- 金额严格进位与交易明细格式化器（纯 Lua，零引擎依赖）。
-- 不变式：内部原值单位统一为万贝里；严格超过 10,000 才进位至上一单位（万→亿→兆），
-- 紧凑缩写（format_compact）与交易明细原值（format_exact）严格分离。
local currency_format = {}

currency_format.UNIT_KEYS = {
  WAN = "wan",
  YI = "yi",
  ZHAO = "zhao",
}

currency_format.YI_THRESHOLD_WAN = 10000
currency_format.ZHAO_THRESHOLD_WAN = 100000000

local function is_finite_number(value)
  return type(value) == "number"
    and value == value
    and value ~= math.huge
    and value ~= -math.huge
end

---@param value any
---@return integer|nil, string|nil
local function normalize_integer(value)
  if not is_finite_number(value) then
    return nil, "invalid_amount"
  end
  local whole = math.tointeger(value)
  if whole ~= nil then
    return whole, nil
  end
  local truncated = value >= 0 and math.floor(value) or math.ceil(value)
  local asInt = math.tointeger(truncated)
  if asInt == nil then
    return nil, "invalid_amount"
  end
  return asInt, nil
end

---@param absValue integer
---@return string
local function with_commas(absValue)
  local digits = string.format("%d", absValue)
  local groups = {}
  while #digits > 3 do
    groups[#groups + 1] = digits:sub(-3)
    digits = digits:sub(1, -4)
  end
  groups[#groups + 1] = digits
  local ordered = {}
  for index = #groups, 1, -1 do
    ordered[#ordered + 1] = groups[index]
  end
  return table.concat(ordered, ",")
end

---@param integerPart integer
---@param remainder integer
---@param width integer
---@param unitLabel string
---@return string
local function format_scaled(integerPart, remainder, width, unitLabel)
  local fraction = ""
  if remainder ~= 0 then
    fraction = string.format(".%0" .. tostring(width) .. "d", remainder):gsub("0+$", "")
  end
  return with_commas(integerPart) .. fraction .. " " .. unitLabel
end

---@param amountWan any
---@return string|nil, string|nil
function currency_format.resolve_unit(amountWan)
  local whole, err = normalize_integer(amountWan)
  if not whole then
    return nil, err
  end
  local absAmount = whole < 0 and -whole or whole
  if absAmount <= currency_format.YI_THRESHOLD_WAN then
    return currency_format.UNIT_KEYS.WAN, nil
  end
  if absAmount <= currency_format.ZHAO_THRESHOLD_WAN then
    return currency_format.UNIT_KEYS.YI, nil
  end
  return currency_format.UNIT_KEYS.ZHAO, nil
end

---紧凑显示：严格超过 10,000 才进位至亿贝里，严格超过 10,000 亿（100,000,000 万）才进位至兆贝里。
---@param amountWan any
---@param opts table|nil
---@return string|nil, string|nil
function currency_format.format_compact(amountWan, opts)
  local whole, err = normalize_integer(amountWan)
  if not whole then
    return nil, err
  end
  local shortUnit = type(opts) == "table" and opts.shortUnit == true
  local sign = whole < 0 and "-" or ""
  local absAmount = whole < 0 and -whole or whole
  if absAmount <= currency_format.YI_THRESHOLD_WAN then
    local suffix = shortUnit and "万" or "万贝里"
    return sign .. with_commas(absAmount) .. " " .. suffix, nil
  end
  if absAmount <= currency_format.ZHAO_THRESHOLD_WAN then
    local suffix = shortUnit and "亿" or "亿贝里"
    return sign .. format_scaled(
      absAmount // currency_format.YI_THRESHOLD_WAN,
      absAmount % currency_format.YI_THRESHOLD_WAN,
      4,
      suffix
    ), nil
  end
  local suffix = shortUnit and "兆" or "兆贝里"
  return sign .. format_scaled(
    absAmount // currency_format.ZHAO_THRESHOLD_WAN,
    absAmount % currency_format.ZHAO_THRESHOLD_WAN,
    8,
    suffix
  ), nil
end

---交易明细精确原值：始终以万贝里原值加千分位输出，不做进位缩写。
---@param amountWan any
---@return string|nil, string|nil
function currency_format.format_exact(amountWan)
  local whole, err = normalize_integer(amountWan)
  if not whole then
    return nil, err
  end
  local sign = whole < 0 and "-" or ""
  local absAmount = whole < 0 and -whole or whole
  return sign .. with_commas(absAmount) .. " 万贝里", nil
end

---同时产出紧凑缩写与明细精确原值，防止 UI 将两类展示混用。
---@param amountWan any
---@param opts table|nil
---@return table|nil, string|nil
function currency_format.format_pair(amountWan, opts)
  local whole, err = normalize_integer(amountWan)
  if not whole then
    return nil, err
  end
  local unit = currency_format.resolve_unit(whole)
  local compact = currency_format.format_compact(whole, opts)
  local exact = currency_format.format_exact(whole)
  return {
    rawWan = whole,
    unit = unit,
    compact = compact,
    exact = exact,
  }, nil
end

---格式化钻石数额（千分位）。
---@param amount any
---@return string|nil, string|nil
function currency_format.format_diamond(amount)
  local whole, err = normalize_integer(amount)
  if not whole then
    return nil, err
  end
  local sign = whole < 0 and "-" or ""
  local absAmount = whole < 0 and -whole or whole
  return sign .. with_commas(absAmount) .. " 钻石", nil
end

return currency_format
