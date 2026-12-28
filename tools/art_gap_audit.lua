-- M3 美术缺口自动化校验与审图板生成工具。
-- 不变式：仅作为离线校验工具运行，严禁触发云端上传或宿主编辑器操作；回执 JSON 仅输出相对路径，不含本机绝对路径。
local loaded_as = ...
local lfs = require("lfs")

local BACKSLASH = string.char(92)

local function normalize_path(path)
  return (tostring(path):gsub(BACKSLASH, "/"):gsub("/+$", ""))
end

local function detect_repo_root()
  local script = (arg and arg[0] or "tools/art_gap_audit.lua"):gsub(BACKSLASH, "/")
  local dir = script:match("^(.*)/[^/]*$") or "."
  local root
  if dir == "." then
    root = ".."
  else
    root = dir:match("^(.*)/[^/]*$") or "."
    if root == "" then
      root = "/"
    end
  end
  local absolute = root:match("^%a:/") ~= nil or root:sub(1, 2) == "//" or root:sub(1, 1) == "/"
  if not absolute then
    local cwd = lfs.currentdir()
    if cwd then
      cwd = cwd:gsub(BACKSLASH, "/")
      root = root == "." and cwd or (cwd .. "/" .. root)
    end
  end
  return normalize_path(root)
end

if loaded_as ~= "tools.art_gap_audit" then
  local root = detect_repo_root()
  package.path = root .. "/?.lua;" .. root .. "/?/init.lua;" .. package.path
end

local json = require("dkjson")
local official_catalog = require("common.assets.official_catalog")
local sha256 = require("tools.sha256")

local M = {}

M.SCHEMA_VERSION = "m3-art-gap-audit.v1"
M.EXPECTED_WIDTH_PX = 512
M.EXPECTED_HEIGHT_PX = 512
M.MIN_FILE_BYTES = 1024
M.MAX_FILE_BYTES = 2 * 1024 * 1024

M.PRODUCTION_PATHS = {
  CUSTOM_2D = "custom_2d_art_upload",
  SKIN_PREVIEW = "hull_migration_preview_capture",
}

local PNG_SIGNATURE = "\137PNG\r\n\26\n"
local IHDR_DATA_BYTES = 13

local CATEGORY_LABELS = {
  ui_icon_skill = "舰体升阶技能图标",
  ui_icon_accessory = "配件定制图标",
  ui_icon_goods = "战舰皮肤商店预览",
  ui_icon_activity = "免费活动图标",
}

local PATH_LABELS = {
  custom_2d_art_upload = "定制 2D 图标",
  hull_migration_preview_capture = "皮肤预览成图",
}

local function mkdirp(path)
  path = normalize_path(path)
  if path == "" or lfs.attributes(path, "mode") == "directory" then
    return
  end
  if path:match("^%a:/?$") then
    return
  end
  local parent = path:match("^(.*)/[^/]*$")
  if parent and parent ~= "" and parent ~= path then
    mkdirp(parent)
  end
  lfs.mkdir(path)
end

local function write_text_file(path, content)
  local norm = normalize_path(path)
  local dir = norm:match("^(.*)/[^/]*$")
  if dir and dir ~= "" then
    mkdirp(dir)
  end
  local f = assert(io.open(norm, "wb"), "无法写入文件: " .. norm)
  f:write(content)
  f:close()
end

local function escape_html(value)
  local text = tostring(value or "")
  text = text:gsub("&", "&amp;")
  text = text:gsub("<", "&lt;")
  text = text:gsub(">", "&gt;")
  text = text:gsub('"', "&quot;")
  text = text:gsub("'", "&#39;")
  return text
end

local function format_bytes(bytes)
  if type(bytes) ~= "number" then
    return "-"
  end
  if bytes >= 1024 then
    return string.format("%.1f KB (%d B)", bytes / 1024, bytes)
  end
  return string.format("%d B", bytes)
end

local function file_exists(path)
  return lfs.attributes(path, "mode") == "file"
end

local function read_binary_file(path)
  local f = io.open(path, "rb")
  if not f then
    return nil
  end
  local body = f:read("a")
  f:close()
  return body
end

local function list_dir_files(dirPath)
  local out = {}
  if lfs.attributes(dirPath, "mode") ~= "directory" then
    return out
  end
  local ok, iter, state, ctrl = pcall(lfs.dir, dirPath)
  if not ok then
    return out
  end
  for name in iter, state, ctrl do
    if name ~= "." and name ~= ".." then
      if lfs.attributes(dirPath .. "/" .. name, "mode") == "file" then
        out[#out + 1] = name
      end
    end
  end
  table.sort(out)
  return out
end

local function list_dir_files_recursive(dirPath, relPrefix, out)
  out = out or {}
  if lfs.attributes(dirPath, "mode") ~= "directory" then
    return out
  end
  local ok, iter, state, ctrl = pcall(lfs.dir, dirPath)
  if not ok then
    return out
  end
  local names = {}
  for name in iter, state, ctrl do
    if name ~= "." and name ~= ".." then
      names[#names + 1] = name
    end
  end
  table.sort(names)
  for _, name in ipairs(names) do
    local fullPath = dirPath .. "/" .. name
    local relPath = relPrefix and (relPrefix .. "/" .. name) or name
    local mode = lfs.attributes(fullPath, "mode")
    if mode == "file" then
      out[#out + 1] = relPath
    elseif mode == "directory" then
      list_dir_files_recursive(fullPath, relPath, out)
    end
  end
  return out
end

--- 解析 PNG 二进制头、颜色通道透明能力及 IEND 完整性。
---@param bytes string
---@return table
function M.parse_png_header(bytes)
  if type(bytes) ~= "string" or #bytes < 8 or bytes:sub(1, 8) ~= PNG_SIGNATURE then
    return { ok = false, reason = "invalid_png_signature" }
  end
  if #bytes < 33 then
    return { ok = false, reason = "truncated_png_header" }
  end

  local ihdrLen = string.unpack(">I4", bytes, 9)
  local ihdrType = bytes:sub(13, 16)
  if ihdrType ~= "IHDR" or ihdrLen ~= IHDR_DATA_BYTES then
    return { ok = false, reason = "invalid_ihdr_chunk" }
  end

  local width, height, bitDepth, colorType = string.unpack(">I4I4BB", bytes, 17)
  if width == 0 or height == 0 then
    return { ok = false, reason = "invalid_png_dimensions" }
  end

  local hasTrns = false
  local hasIend = false
  local offset = 9
  local totalLen = #bytes

  while offset + 11 <= totalLen do
    local chunkLen = string.unpack(">I4", bytes, offset)
    local chunkType = bytes:sub(offset + 4, offset + 7)
    local nextOffset = offset + 12 + chunkLen
    if nextOffset - 1 > totalLen then
      return { ok = false, reason = "truncated_png_chunk" }
    end
    if chunkType == "tRNS" then
      hasTrns = true
    elseif chunkType == "IEND" then
      hasIend = true
      break
    end
    offset = nextOffset
  end

  if not hasIend then
    return { ok = false, reason = "missing_iend_chunk" }
  end

  local hasAlpha = colorType == 4 or colorType == 6 or (colorType == 3 and hasTrns)
  return {
    ok = true,
    width = width,
    height = height,
    bitDepth = bitDepth,
    colorType = colorType,
    hasAlpha = hasAlpha,
  }
end

local function resolve_gap_file(previewDir, entry)
  if entry.productionPath == M.PRODUCTION_PATHS.SKIN_PREVIEW then
    local skinKey = entry.key:match("^icon_goods_(skin_%d%d)$")
    if not skinKey then
      return nil, nil, nil
    end
    local subdirRel = string.format("shop/%s/%s_shop_card_512x512.png", skinKey, skinKey)
    local flatRel = string.format("shop/%s_shop_card_512x512.png", skinKey)
    local heroRel = string.format("shop/%s/%s_shop_hero_1024x1024.png", skinKey, skinKey)
    local heroExists = file_exists(previewDir .. "/" .. heroRel)
    if file_exists(previewDir .. "/" .. subdirRel) then
      return subdirRel, "shop_subdir", heroExists and heroRel or nil
    end
    if file_exists(previewDir .. "/" .. flatRel) then
      return flatRel, "shop_flat", heroExists and heroRel or nil
    end
    return subdirRel, nil, heroExists and heroRel or nil
  end

  local iconRel = string.format("icons_2d/%s_512x512.png", entry.key)
  if file_exists(previewDir .. "/" .. iconRel) then
    return iconRel, "icons_2d", nil
  end
  return iconRel, nil, nil
end

--- 盘点缺口文件及其 PNG 规格和一一映射。可通过 opts.catalog 传入同一版本的清单快照。
---@param opts table
---@return table
function M.audit(opts)
  assert(type(opts) == "table" and type(opts.previewDir) == "string" and #opts.previewDir > 0,
    "audit 需要非空的 opts.previewDir")

  local previewDir = normalize_path(opts.previewDir)
  local expectedWidth = opts.expectedWidth or M.EXPECTED_WIDTH_PX
  local expectedHeight = opts.expectedHeight or M.EXPECTED_HEIGHT_PX
  local minBytes = opts.minBytes or M.MIN_FILE_BYTES
  local maxBytes = opts.maxBytes or M.MAX_FILE_BYTES

  local catalog = opts.catalog or {
    version = official_catalog.CATALOG_VERSION,
    gaps = official_catalog.list_gaps(),
  }
  local gaps = catalog.gaps
  local expectedIconNames = {}
  local expectedShopPaths = {}
  local items = {}
  local failures = {}

  local summary = {
    expectedTotal = #gaps,
    expectedCustom2d = 0,
    expectedSkinPreview = 0,
    passedTotal = 0,
    failedTotal = 0,
    passedCustom2d = 0,
    passedSkinPreview = 0,
    unexpectedIconCount = 0,
  }

  for _, entry in ipairs(gaps) do
    local isSkin = entry.productionPath == M.PRODUCTION_PATHS.SKIN_PREVIEW
    if isSkin then
      summary.expectedSkinPreview = summary.expectedSkinPreview + 1
      local skinKey = entry.key:match("^icon_goods_(skin_%d%d)$")
      if skinKey then
        expectedShopPaths[string.format("shop/%s/%s_shop_card_512x512.png", skinKey, skinKey)] = true
        expectedShopPaths[string.format("shop/%s/%s_shop_hero_1024x1024.png", skinKey, skinKey)] = true
        expectedShopPaths[string.format("shop/%s_shop_card_512x512.png", skinKey)] = true
        expectedShopPaths[string.format("shop/%s_shop_hero_1024x1024.png", skinKey)] = true
      end
    else
      summary.expectedCustom2d = summary.expectedCustom2d + 1
      expectedIconNames[entry.key .. "_512x512.png"] = true
    end

    local relPath, resolvedLayout, heroRel = resolve_gap_file(previewDir, entry)
    local absPath = relPath and (previewDir .. "/" .. relPath) or nil
    local exists = absPath ~= nil and file_exists(absPath)
    local errors = {}

    local item = {
      key = entry.key,
      displayName = entry.displayName,
      category = entry.category,
      productionPath = entry.productionPath,
      latestMilestone = entry.latestMilestone,
      temporaryFallbackUri = entry.temporaryFallbackUri,
      gapReason = entry.gapReason,
      relativePath = relPath,
      resolvedLayout = resolvedLayout,
      heroRelativePath = heroRel,
      exists = exists,
      ok = false,
      errors = errors,
    }

    if not exists then
      errors[#errors + 1] = "missing_file"
    else
      local bytes = read_binary_file(absPath)
      if not bytes then
        errors[#errors + 1] = "unreadable_file"
      else
        local fileBytes = #bytes
        item.fileBytes = fileBytes
        item.sha256 = sha256.hex(bytes)

        if fileBytes < minBytes then
          errors[#errors + 1] = "file_too_small"
        elseif fileBytes > maxBytes then
          errors[#errors + 1] = "file_too_large"
        end

        local png = M.parse_png_header(bytes)
        if not png.ok then
          errors[#errors + 1] = png.reason
        else
          item.width = png.width
          item.height = png.height
          item.bitDepth = png.bitDepth
          item.colorType = png.colorType
          item.hasAlpha = png.hasAlpha

          if png.width ~= expectedWidth or png.height ~= expectedHeight then
            errors[#errors + 1] = "invalid_dimensions"
          end
          if not isSkin and not png.hasAlpha then
            errors[#errors + 1] = "missing_alpha_channel"
          end
        end
      end
    end

    item.ok = (#errors == 0)
    if item.ok then
      summary.passedTotal = summary.passedTotal + 1
      if isSkin then
        summary.passedSkinPreview = summary.passedSkinPreview + 1
      else
        summary.passedCustom2d = summary.passedCustom2d + 1
      end
    else
      summary.failedTotal = summary.failedTotal + 1
      failures[#failures + 1] = {
        key = entry.key,
        relativePath = relPath,
        errors = errors,
      }
    end

    items[#items + 1] = item
  end

  local unexpectedFiles = {}
  for _, fileName in ipairs(list_dir_files(previewDir .. "/icons_2d")) do
    if not expectedIconNames[fileName] then
      unexpectedFiles[#unexpectedFiles + 1] = "icons_2d/" .. fileName
    end
  end
  for _, relShopPath in ipairs(list_dir_files_recursive(previewDir .. "/shop", "shop")) do
    if not expectedShopPaths[relShopPath] then
      unexpectedFiles[#unexpectedFiles + 1] = relShopPath
    end
  end
  table.sort(unexpectedFiles)
  summary.unexpectedIconCount = #unexpectedFiles

  return {
    schemaVersion = M.SCHEMA_VERSION,
    catalogVersion = catalog.version,
    ok = (summary.failedTotal == 0 and summary.unexpectedIconCount == 0),
    summary = summary,
    items = items,
    unexpectedFiles = unexpectedFiles,
    failures = failures,
  }
end

local function build_item_card_html(item)
  local statusClass = item.ok and "pass" or "fail"
  local statusText = item.ok and "校验通过" or ("异常: " .. table.concat(item.errors or {}, ", "))
  local pathLabel = PATH_LABELS[item.productionPath] or item.productionPath
  local categoryLabel = CATEGORY_LABELS[item.category] or item.category
  local dimsText = (item.width and item.height) and (tostring(item.width) .. " × " .. tostring(item.height)) or "未知"
  local alphaText = item.hasAlpha and "支持透明通道" or "无透明通道"
  local shaShort = item.sha256 and item.sha256:sub(1, 12) or "-"
  local fallbackUri = item.temporaryFallbackUri or "无"
  local relPath = item.relativePath or ""
  local previewHtml
  if item.exists and relPath ~= "" then
    previewHtml = string.format(
      '<img src="%s" alt="%s" loading="lazy" data-lightbox-title="%s">',
      escape_html(relPath),
      escape_html(item.displayName),
      escape_html(item.key .. " · " .. item.displayName)
    )
  else
    previewHtml = '<div class="missing-box">文件缺失</div>'
  end

  local lines = {
    string.format(
      '<article class="card %s" data-path="%s" data-category="%s" data-status="%s" data-search="%s">',
      statusClass,
      escape_html(item.productionPath),
      escape_html(item.category),
      statusClass,
      escape_html(string.lower(item.key .. " " .. item.displayName .. " " .. fallbackUri))
    ),
    '  <div class="card-head">',
    string.format('    <div><span class="pill path">%s</span> <span class="pill milestone">%s</span></div>',
      escape_html(pathLabel), escape_html(item.latestMilestone or "-")),
    string.format('    <span class="pill %s">%s</span>', statusClass, escape_html(statusText)),
    '  </div>',
    string.format('  <h3 class="card-title">%s</h3>', escape_html(item.displayName)),
    string.format('  <p class="card-key"><code>%s</code> · %s</p>', escape_html(item.key), escape_html(categoryLabel)),
    '  <div class="preview-pair">',
    '    <figure class="preview-box main-art">',
    '      <div class="stage">' .. previewHtml .. '</div>',
    '      <figcaption>本地成图（512×512 PNG）</figcaption>',
    '    </figure>',
    '    <div class="placeholder-box">',
    '      <div class="placeholder-tag">开发期临时占位对照</div>',
    string.format('      <div class="placeholder-uri"><code>%s</code></div>', escape_html(fallbackUri)),
    string.format('      <p class="gap-reason">%s</p>', escape_html(item.gapReason or "")),
    '    </div>',
    '  </div>',
    '  <dl class="meta-grid">',
    string.format('    <div><dt>分辨率</dt><dd>%s</dd></div>', escape_html(dimsText)),
    string.format('    <div><dt>透明通道</dt><dd>%s</dd></div>', escape_html(alphaText)),
    string.format('    <div><dt>文件体积</dt><dd>%s</dd></div>', escape_html(format_bytes(item.fileBytes))),
    string.format('    <div><dt>SHA-256</dt><dd><code>%s</code></dd></div>', escape_html(shaShort)),
    '  </dl>',
    string.format('  <p class="rel-path"><code>%s</code></p>', escape_html(relPath)),
    '</article>',
  }
  return table.concat(lines, "\n")
end

--- 根据盘点回执渲染单页自包含离线 HTML 审图板（无外部依赖，使用 :root 设计变量）。
---@param receipt table
---@return string
function M.render_review_board_html(receipt)
  local summary = receipt.summary or {}
  local statusBadgeClass = receipt.ok and "ok" or "fail"
  local statusBadgeText = receipt.ok and "全部通过 · 待维护者签收" or "存在异常 · 请排查失败项"
  local cards = {}
  for _, item in ipairs(receipt.items or {}) do
    cards[#cards + 1] = build_item_card_html(item)
  end

  local unexpectedBanner = ""
  if receipt.unexpectedFiles and #receipt.unexpectedFiles > 0 then
    local escaped = {}
    for _, path in ipairs(receipt.unexpectedFiles) do
      escaped[#escaped + 1] = "<code>" .. escape_html(path) .. "</code>"
    end
    unexpectedBanner = '<div class="alert-banner">发现未在 official_catalog 登记的多余文件：'
      .. table.concat(escaped, "、") .. "</div>\n"
  end

  local expectedTotal = summary.expectedTotal or #(receipt.items or {})
  local expectedCustom2d = summary.expectedCustom2d or 0
  local expectedSkinPreview = summary.expectedSkinPreview or 0

  local parts = {
    '<!doctype html>',
    '<html lang="zh-CN">',
    '<head>',
    '<meta charset="utf-8">',
    '<meta name="viewport" content="width=device-width,initial-scale=1">',
    string.format('<title>M3 美术缺口全量审图板（%d 项）</title>', expectedTotal),
    '<style>',
    ':root {',
    '  --bg: #eef4f5;',
    '  --surface: #ffffff;',
    '  --surface-soft: #f5f9fa;',
    '  --ink: #102d3b;',
    '  --muted: #56707d;',
    '  --line: #d0dfe4;',
    '  --accent: #0a6b78;',
    '  --accent-soft: #e2f3f5;',
    '  --ok: #17694b;',
    '  --ok-bg: #e7f6ee;',
    '  --fail: #a62b21;',
    '  --fail-bg: #ffefed;',
    '  --warn: #8c5308;',
    '  --warn-bg: #fff4df;',
    '  --radius: 14px;',
    '  --shadow: 0 10px 26px rgba(16, 45, 59, 0.08);',
    '  --font-sans: "Noto Sans SC", "Microsoft YaHei UI", "PingFang SC", "Segoe UI", sans-serif;',
    '  --font-mono: "IBM Plex Mono", Consolas, "Courier New", monospace;',
    '}',
    '* { box-sizing: border-box; }',
    'body { margin: 0; background: var(--bg); color: var(--ink); font: 14px/1.55 var(--font-sans); }',
    'code { font-family: var(--font-mono); font-size: 0.88em; word-break: break-all; }',
    '.page { width: min(1600px, 94%); margin: 0 auto; padding: 24px 0 60px; }',
    '.hero { display: grid; grid-template-columns: minmax(0, 1.4fr) minmax(280px, 0.6fr); gap: 18px; margin-bottom: 20px; }',
    '.hero-copy { padding: 22px 24px; border-radius: var(--radius); background: linear-gradient(135deg, #0b3c4b, #14717a); color: #f6fcfc; box-shadow: var(--shadow); }',
    '.hero-copy h1 { margin: 0 0 8px; font-size: clamp(22px, 2.6vw, 34px); }',
    '.hero-copy p { margin: 6px 0 0; color: #d6eff0; }',
    '.hero-status { padding: 20px 22px; border-radius: var(--radius); background: var(--surface); border: 1px solid var(--line); box-shadow: var(--shadow); display: flex; flex-direction: column; gap: 10px; justify-content: center; }',
    '.badge { display: inline-flex; align-items: center; padding: 4px 12px; border-radius: 999px; font-weight: 700; font-size: 13px; width: fit-content; }',
    '.badge.ok { background: var(--ok-bg); color: var(--ok); }',
    '.badge.fail { background: var(--fail-bg); color: var(--fail); }',
    '.stat-line { font-size: 13.5px; color: var(--muted); }',
    '.stat-line strong { color: var(--ink); }',
    '.toolbar { position: sticky; top: 0; z-index: 10; display: flex; flex-wrap: wrap; gap: 10px; align-items: center; justify-content: space-between; padding: 12px 14px; margin-bottom: 18px; border-radius: var(--radius); background: rgba(255,255,255,0.95); border: 1px solid var(--line); box-shadow: var(--shadow); }',
    '.btn-group { display: flex; flex-wrap: wrap; gap: 6px; align-items: center; }',
    '.btn { border: 1px solid var(--line); background: var(--surface); color: var(--ink); border-radius: 999px; padding: 6px 12px; cursor: pointer; font: inherit; font-weight: 600; font-size: 13px; }',
    '.btn.active, .btn:hover { background: var(--accent); color: #fff; border-color: var(--accent); }',
    '.search-input { padding: 6px 12px; border-radius: 999px; border: 1px solid var(--line); font: inherit; min-width: 210px; }',
    '.alert-banner { padding: 12px 16px; border-radius: var(--radius); background: var(--fail-bg); color: var(--fail); border: 1px solid #e6a8a2; margin-bottom: 16px; font-weight: 600; }',
    '.grid { display: grid; grid-template-columns: repeat(auto-fill, minmax(360px, 1fr)); gap: 16px; }',
    '.card { background: var(--surface); border: 1px solid var(--line); border-radius: var(--radius); padding: 14px; box-shadow: var(--shadow); display: flex; flex-direction: column; gap: 10px; }',
    '.card.fail { border-color: #df8c84; }',
    '.card-head { display: flex; justify-content: space-between; align-items: center; gap: 8px; }',
    '.card-title { margin: 0; font-size: 17px; }',
    '.card-key { margin: -4px 0 0; color: var(--muted); font-size: 12.5px; }',
    '.pill { display: inline-block; padding: 2px 8px; border-radius: 999px; font-size: 11.5px; font-weight: 700; }',
    '.pill.path { background: var(--accent-soft); color: var(--accent); }',
    '.pill.milestone { background: var(--warn-bg); color: var(--warn); }',
    '.pill.pass { background: var(--ok-bg); color: var(--ok); }',
    '.pill.fail { background: var(--fail-bg); color: var(--fail); }',
    '.preview-pair { display: grid; grid-template-columns: 168px minmax(0, 1fr); gap: 12px; align-items: stretch; }',
    '.preview-box { margin: 0; display: flex; flex-direction: column; gap: 6px; }',
    '.preview-box figcaption { font-size: 11.5px; color: var(--muted); text-align: center; }',
    '.stage { width: 168px; height: 168px; border-radius: 12px; border: 1px solid var(--line); display: flex; align-items: center; justify-content: center; overflow: hidden; cursor: zoom-in; background-image: linear-gradient(45deg, #dbe5e8 25%, transparent 25%), linear-gradient(-45deg, #dbe5e8 25%, transparent 25%), linear-gradient(45deg, transparent 75%, #dbe5e8 75%), linear-gradient(-45deg, transparent 75%, #dbe5e8 75%); background-size: 18px 18px; background-position: 0 0, 0 9px, 9px -9px, -9px 0; background-color: #f6fafb; }',
    'body[data-stage="dark"] .stage { background: #102a3a; }',
    'body[data-stage="light"] .stage { background: #ffffff; }',
    '.stage img { width: 100%; height: 100%; object-fit: contain; display: block; }',
    '.missing-box { color: var(--fail); font-weight: 700; }',
    '.placeholder-box { background: var(--surface-soft); border: 1px dashed var(--line); border-radius: 12px; padding: 10px 12px; display: flex; flex-direction: column; gap: 6px; }',
    '.placeholder-tag { font-size: 11.5px; font-weight: 700; color: var(--muted); }',
    '.placeholder-uri { color: var(--accent); font-weight: 600; }',
    '.gap-reason { margin: 0; font-size: 12px; color: var(--muted); }',
    '.meta-grid { margin: 0; display: grid; grid-template-columns: repeat(2, minmax(0, 1fr)); gap: 6px 10px; font-size: 12px; background: var(--surface-soft); border-radius: 10px; padding: 8px 10px; }',
    '.meta-grid dt { color: var(--muted); font-size: 11px; }',
    '.meta-grid dd { margin: 0; font-weight: 600; }',
    '.rel-path { margin: 0; font-size: 11.5px; color: var(--muted); }',
    '.lightbox { position: fixed; inset: 0; background: rgba(10, 24, 34, 0.82); display: none; align-items: center; justify-content: center; z-index: 50; padding: 24px; }',
    '.lightbox.open { display: flex; }',
    '.lightbox-card { background: var(--surface); border-radius: var(--radius); padding: 16px; max-width: 600px; width: 100%; text-align: center; }',
    '.lightbox-card img { width: min(512px, 100%); height: auto; margin: 0 auto; border-radius: 10px; background: #102a3a; }',
    '@media (max-width: 820px) { .hero { grid-template-columns: 1fr; } .preview-pair { grid-template-columns: 1fr; } .stage { width: 100%; height: 220px; } }',
    '</style>',
    '</head>',
    '<body data-stage="checker">',
    '<div class="page">',
    '  <header class="hero">',
    '    <div class="hero-copy">',
    string.format('      <h1>M3 全量美术缺口审图板（%d 项）</h1>', expectedTotal),
    string.format(
      '      <p>汇总 %d 项定制 2D 图标（512×512 透明底 PNG）与 %d 款战舰皮肤商店预览图，对照 <code>common/assets/official_catalog.lua</code> 临时占位 URI 供维护者离线签收。</p>',
      expectedCustom2d,
      expectedSkinPreview
    ),
    '      <p>离线验收边界：本审图板仅读取本地预览目录，不触发云端上传，不写入宿主编辑器。</p>',
    '    </div>',
    '    <aside class="hero-status">',
    string.format('      <span class="badge %s">%s</span>', statusBadgeClass, statusBadgeText),
    string.format('      <div class="stat-line">总计通过：<strong>%d / %d</strong>（失败 %d）</div>',
      summary.passedTotal or 0, expectedTotal, summary.failedTotal or 0),
    string.format('      <div class="stat-line">定制 2D 图标：<strong>%d / %d</strong> · 皮肤预览：<strong>%d / %d</strong></div>',
      summary.passedCustom2d or 0, expectedCustom2d,
      summary.passedSkinPreview or 0, expectedSkinPreview),
    string.format('      <div class="stat-line">目录版本：<code>%s</code> · 协议：<code>%s</code></div>',
      escape_html(receipt.catalogVersion or "-"), escape_html(receipt.schemaVersion or "-")),
    '    </aside>',
    '  </header>',
    unexpectedBanner .. '  <section class="toolbar">',
    '    <div class="btn-group" id="pathFilters">',
    string.format('      <button class="btn active" data-filter="all">全部 (%d)</button>', expectedTotal),
    string.format('      <button class="btn" data-filter="custom_2d_art_upload">定制 2D 图标 (%d)</button>', expectedCustom2d),
    string.format('      <button class="btn" data-filter="hull_migration_preview_capture">皮肤预览 (%d)</button>', expectedSkinPreview),
    '      <button class="btn" data-filter="fail">仅看异常</button>',
    '    </div>',
    '    <div class="btn-group" id="stageSwitch">',
    '      <button class="btn active" data-stage="checker">透明棋盘底</button>',
    '      <button class="btn" data-stage="dark">深海暗底</button>',
    '      <button class="btn" data-stage="light">纯白亮底</button>',
    '      <input id="searchBox" class="search-input" type="search" placeholder="筛选键名 / 中文名 / 占位 URI">',
    '    </div>',
    '  </section>',
    '  <main class="grid" id="cardGrid">',
    table.concat(cards, "\n"),
    '  </main>',
    '</div>',
    '<div class="lightbox" id="lightbox"><div class="lightbox-card"><p id="lightboxTitle"></p><img id="lightboxImg" alt=""></div></div>',
    '<script>',
    '(function(){',
    '  var filter = "all";',
    '  var cards = Array.prototype.slice.call(document.querySelectorAll(".card"));',
    '  var search = document.getElementById("searchBox");',
    '  function apply() {',
    '    var q = (search.value || "").trim().toLowerCase();',
    '    cards.forEach(function(c){',
    '      var matchFilter = filter === "all" || (filter === "fail" ? c.dataset.status === "fail" : c.dataset.path === filter);',
    '      var matchQuery = !q || c.dataset.search.indexOf(q) !== -1;',
    '      c.style.display = (matchFilter && matchQuery) ? "" : "none";',
    '    });',
    '  }',
    '  document.getElementById("pathFilters").addEventListener("click", function(e){',
    '    var b = e.target.closest("button[data-filter]");',
    '    if (!b) return;',
    '    filter = b.dataset.filter;',
    '    this.querySelectorAll("button").forEach(function(x){ x.classList.toggle("active", x === b); });',
    '    apply();',
    '  });',
    '  document.getElementById("stageSwitch").addEventListener("click", function(e){',
    '    var b = e.target.closest("button[data-stage]");',
    '    if (!b) return;',
    '    document.body.dataset.stage = b.dataset.stage;',
    '    this.querySelectorAll("button[data-stage]").forEach(function(x){ x.classList.toggle("active", x === b); });',
    '  });',
    '  search.addEventListener("input", apply);',
    '  var lb = document.getElementById("lightbox");',
    '  var lbImg = document.getElementById("lightboxImg");',
    '  var lbTitle = document.getElementById("lightboxTitle");',
    '  document.getElementById("cardGrid").addEventListener("click", function(e){',
    '    var img = e.target.closest("img[data-lightbox-title]");',
    '    if (!img) return;',
    '    lbImg.src = img.getAttribute("src");',
    '    lbTitle.textContent = img.dataset.lightboxTitle;',
    '    lb.classList.add("open");',
    '  });',
    '  lb.addEventListener("click", function(){ lb.classList.remove("open"); });',
    '})();',
    '</script>',
    '</body>',
    '</html>',
    '',
  }
  return table.concat(parts, "\n")
end

--- 将回执以格式化 JSON 落盘（UTF-8 LF）。
---@param path string
---@param receipt table
function M.write_receipt_json(path, receipt)
  local encoded = assert(json.encode(receipt, { indent = true }), "回执 JSON 序列化失败")
  write_text_file(path, encoded .. "\n")
end

--- 将单页审图板 HTML 落盘（UTF-8 LF）。
---@param path string
---@param receipt table
function M.write_review_board_html(path, receipt)
  write_text_file(path, M.render_review_board_html(receipt))
end

local function usage_text()
  return table.concat({
    "用法: lua tools/art_gap_audit.lua [选项]",
    "",
    "选项：",
    "  --preview-dir <目录>   预览素材根目录（默认 <repo_root>/tmp/asset-previews）",
    "  --receipt <路径>       将机器回执 JSON 写入指定文件",
    "  --html <路径>          将单页审图板 HTML 写入指定文件",
    "  --json                 向 stdout 输出完整回执 JSON",
    "  --quiet                静默模式（不向 stdout 输出摘要）",
    "  --help, -h             显示帮助信息",
    "",
    "退出码：0 全部通过 / 1 存在缺口或校验失败 / 2 参数错误",
  }, "\n") .. "\n"
end

--- 独立脚本入口（由直接运行或测试调用）。
---@param args table
---@param catalog? {version: string, gaps: table[]}
---@return integer
function M.main(args, catalog)
  local previewDir = detect_repo_root() .. "/tmp/asset-previews"
  local receiptPath = nil
  local htmlPath = nil
  local printJson = false
  local quiet = false

  for i = 1, #args do
    if args[i] == "--quiet" then
      quiet = true
    end
  end

  local index = 1
  while index <= #args do
    local token = args[index]
    if token == "--help" or token == "-h" then
      if not quiet then
        io.write(usage_text())
      end
      return 0
    elseif token == "--preview-dir" then
      previewDir = args[index + 1]
      if not previewDir or previewDir == "" then
        if not quiet then
          io.stderr:write("--preview-dir 需要目录参数\n")
        end
        return 2
      end
      index = index + 2
    elseif token == "--receipt" then
      receiptPath = args[index + 1]
      if not receiptPath or receiptPath == "" then
        if not quiet then
          io.stderr:write("--receipt 需要文件路径参数\n")
        end
        return 2
      end
      index = index + 2
    elseif token == "--html" then
      htmlPath = args[index + 1]
      if not htmlPath or htmlPath == "" then
        if not quiet then
          io.stderr:write("--html 需要文件路径参数\n")
        end
        return 2
      end
      index = index + 2
    elseif token == "--json" then
      printJson = true
      index = index + 1
    elseif token == "--quiet" then
      index = index + 1
    else
      if not quiet then
        io.stderr:write("未知参数: " .. tostring(token) .. "\n\n" .. usage_text())
      end
      return 2
    end
  end

  local receipt = M.audit({ previewDir = previewDir, catalog = catalog })
  if receiptPath then
    M.write_receipt_json(receiptPath, receipt)
  end
  if htmlPath then
    M.write_review_board_html(htmlPath, receipt)
  end

  if not quiet then
    if printJson then
      io.write(assert(json.encode(receipt, { indent = true })) .. "\n")
    else
      local s = receipt.summary
      io.write(string.format(
        "[art-gap-audit] %s: %d/%d 通过 (定制2D %d/%d, 皮肤预览 %d/%d, 多余文件 %d)\n",
        receipt.ok and "PASS" or "FAIL",
        s.passedTotal,
        s.expectedTotal,
        s.passedCustom2d,
        s.expectedCustom2d,
        s.passedSkinPreview,
        s.expectedSkinPreview,
        s.unexpectedIconCount
      ))
      for _, fail in ipairs(receipt.failures) do
        io.write(string.format("  - %s: %s\n", fail.key, table.concat(fail.errors, ", ")))
      end
      for _, extra in ipairs(receipt.unexpectedFiles) do
        io.write(string.format("  - unexpected: %s\n", extra))
      end
    end
  end

  return receipt.ok and 0 or 1
end

if loaded_as ~= "tools.art_gap_audit" then
  local cliArgs = {}
  if type(arg) == "table" then
    for i = 1, #arg do
      cliArgs[i] = arg[i]
    end
  end
  os.exit(M.main(cliArgs))
end

return M
