local json = require("dkjson")
local fs = require("tests.support.fs_fixture")
local official_catalog = require("common.assets.official_catalog")

-- b19d773 的历史缺口样例，保留 #64 交付前的业务键和占位 URI。
local historicalCatalog = { version = "2026-12-25.v1", gaps = {} }

local function add_gap(category, suffix, fallbackId)
  local key = "icon_" .. category .. "_" .. suffix
  table.insert(historicalCatalog.gaps, {
    key = key,
    displayName = key,
    category = "ui_icon_" .. category,
    temporaryFallbackUri = "official://image/" .. fallbackId,
    productionPath = category == "goods" and "hull_migration_preview_capture" or "custom_2d_art_upload",
  })
end

add_gap("skill", "28", 12007)
add_gap("skill", "29", 12007)
add_gap("skill", "30", 14116)
add_gap("skill", "31", 12007)
add_gap("skill", "32", 12007)
add_gap("accessory", "03", 12002)
for id = 6, 9 do
  add_gap("accessory", string.format("%02d", id), 12007)
end
for id = 15, 17 do
  add_gap("accessory", tostring(id), 14009)
end
add_gap("accessory", "18", 14116)
add_gap("accessory", "19", 14116)
add_gap("accessory", "24", 14127)
add_gap("accessory", "25", 14015)
add_gap("accessory", "26", 14015)
add_gap("accessory", "27", 15482)
add_gap("accessory", "28", 14180)
for id = 1, 10 do
  add_gap("goods", string.format("skin_%02d", id), 12007)
end
add_gap("activity", "sign_in_7d", 31004)
add_gap("activity", "subscribe", 11041)

-- 构造最小合法 PNG 字节流，便于离线单测校验头解析、透明度与体积边界。
local function build_png_bytes(width, height, opts)
  opts = opts or {}
  local bitDepth = opts.bitDepth or 8
  local colorType = opts.colorType ~= nil and opts.colorType or 6
  local payloadLen = opts.payloadBytes or 1200

  local function chunk(chunkType, data)
    return string.pack(">I4", #data) .. chunkType .. data .. string.pack(">I4", 0)
  end

  local ihdr = string.pack(">I4I4BBBBB", width, height, bitDepth, colorType, 0, 0, 0)
  local parts = {
    "\137PNG\r\n\26\n",
    chunk("IHDR", ihdr),
  }
  if opts.withTrns then
    parts[#parts + 1] = chunk("tRNS", "\0")
  end
  parts[#parts + 1] = chunk("IDAT", string.rep("\0", payloadLen))
  if not opts.omitIend then
    parts[#parts + 1] = chunk("IEND", "")
  end
  return table.concat(parts)
end

describe("M3 美术缺口校验工具 (tools/art_gap_audit)", function()
  local audit_mod

  before_each(function()
    audit_mod = require("tools.art_gap_audit")
  end)

  describe("PNG 二进制头解析 (parse_png_header)", function()
    it("正确解析 512x512 RGBA 透明 PNG", function()
      local bytes = build_png_bytes(512, 512, { colorType = 6, bitDepth = 8 })
      local info = audit_mod.parse_png_header(bytes)

      assert.is_true(info.ok)
      assert.are.equal(512, info.width)
      assert.are.equal(512, info.height)
      assert.are.equal(8, info.bitDepth)
      assert.are.equal(6, info.colorType)
      assert.is_true(info.hasAlpha)
    end)

    it("正确区分无透明通道 RGB、灰度带透明与带 tRNS 调色板 PNG", function()
      local rgbInfo = audit_mod.parse_png_header(build_png_bytes(512, 512, { colorType = 2 }))
      assert.is_true(rgbInfo.ok)
      assert.is_false(rgbInfo.hasAlpha)

      local grayAlphaInfo = audit_mod.parse_png_header(build_png_bytes(512, 512, { colorType = 4 }))
      assert.is_true(grayAlphaInfo.ok)
      assert.are.equal(4, grayAlphaInfo.colorType)
      assert.is_true(grayAlphaInfo.hasAlpha)

      local palOpaque = audit_mod.parse_png_header(build_png_bytes(512, 512, { colorType = 3 }))
      assert.is_true(palOpaque.ok)
      assert.is_false(palOpaque.hasAlpha)

      local palAlpha = audit_mod.parse_png_header(build_png_bytes(512, 512, { colorType = 3, withTrns = true }))
      assert.is_true(palAlpha.ok)
      assert.is_true(palAlpha.hasAlpha)
    end)

    it("拒绝非 PNG 数据、缺失 IEND 以及 chunk 长度越界截断的损坏文件", function()
      local badSig = audit_mod.parse_png_header("not a png file at all")
      assert.is_false(badSig.ok)
      assert.are.equal("invalid_png_signature", badSig.reason)

      local truncated = audit_mod.parse_png_header(build_png_bytes(512, 512, { omitIend = true }))
      assert.is_false(truncated.ok)
      assert.are.equal("missing_iend_chunk", truncated.reason)

      -- 构造 IHDR 完整但 IDAT 声明 9999 字节却仅剩数个字节的截断块
      local validHead = build_png_bytes(512, 512, { payloadBytes = 16 }):sub(1, 33)
      local truncatedChunkBytes = validHead .. string.pack(">I4", 9999) .. "IDAT" .. "\0\0\0\0"
      local chunkErr = audit_mod.parse_png_header(truncatedChunkBytes)
      assert.is_false(chunkErr.ok)
      assert.are.equal("truncated_png_chunk", chunkErr.reason)
    end)
  end)

  it("历史样例包含 32 项缺口（22 定制 2D + 10 皮肤预览）", function()
    assert.are.equal(32, #historicalCatalog.gaps)
  end)

  describe("缺口盘点 (audit)", function()
    local tempRoot

    -- 在合成临时目录下写出完整的 32 项合法 PNG 夹具（10 皮肤默认按子目录存放）。
    local function populate_full_fixture(rootDir, opts)
      opts = opts or {}
      local gaps = historicalCatalog.gaps
      local iconPng = build_png_bytes(512, 512, { colorType = 6, payloadBytes = 1500 })
      local skinPng = build_png_bytes(512, 512, { colorType = opts.skinColorType or 6, payloadBytes = 2000 })

      for _, entry in ipairs(gaps) do
        if entry.productionPath == "hull_migration_preview_capture" then
          local skinKey = assert(entry.key:match("^icon_goods_(skin_%d%d)$"))
          local relPath
          if opts.skinLayout == "flat" then
            relPath = string.format("shop/%s_shop_card_512x512.png", skinKey)
          else
            relPath = string.format("shop/%s/%s_shop_card_512x512.png", skinKey, skinKey)
          end
          fs.write_file(rootDir .. "/" .. relPath, skinPng)
        else
          local relPath = string.format("icons_2d/%s_512x512.png", entry.key)
          fs.write_file(rootDir .. "/" .. relPath, iconPng)
        end
      end
    end

    before_each(function()
      tempRoot = fs.temp_dir()
    end)

    after_each(function()
      fs.rmrf(tempRoot)
      tempRoot = nil
    end)

    it("CLI 默认盘点零缺口，已发布的两张活动图再交付时报告多余文件", function()
      local path = tempRoot .. "/receipt.json"
      local args = { "--preview-dir", tempRoot, "--receipt", path, "--quiet" }
      assert.are.equal(0, audit_mod.main(args))
      local receipt = assert(json.decode(assert(fs.slurp(path))))
      assert.are.equal(official_catalog.CATALOG_VERSION, receipt.catalogVersion)
      assert.is_true(receipt.ok)
      assert.are.equal(0, receipt.summary.expectedTotal)
      assert.are.equal(0, receipt.summary.passedCustom2d)
      assert.are.equal(0, receipt.summary.expectedSkinPreview)
      assert.are.same({}, receipt.items)

      local files = {
        "icons_2d/icon_activity_sign_in_7d_512x512.png",
        "icons_2d/icon_activity_subscribe_512x512.png",
      }
      for _, file in ipairs(files) do
        fs.write_file(tempRoot .. "/" .. file, build_png_bytes(512, 512))
      end
      assert.are.equal(1, audit_mod.main(args))
      local extra = assert(json.decode(assert(fs.slurp(path))))
      assert.are.same(files, extra.unexpectedFiles)
    end)

    it("32/32 合法夹具全部通过并输出严格一一对应的无本机路径回执", function()
      populate_full_fixture(tempRoot)

      local receipt = audit_mod.audit({ previewDir = tempRoot, catalog = historicalCatalog })

      assert.is_true(receipt.ok)
      assert.are.equal("m3-art-gap-audit.v1", receipt.schemaVersion)
      assert.are.equal(historicalCatalog.version, receipt.catalogVersion)
      assert.are.same({
        expectedTotal = 32,
        expectedCustom2d = 22,
        expectedSkinPreview = 10,
        passedTotal = 32,
        failedTotal = 0,
        passedCustom2d = 22,
        passedSkinPreview = 10,
        unexpectedIconCount = 0,
      }, receipt.summary)
      assert.are.equal(32, #receipt.items)
      assert.are.same({}, receipt.failures)
      assert.are.same({}, receipt.unexpectedFiles)

      local byKey = {}
      for _, item in ipairs(receipt.items) do
        byKey[item.key] = item
        assert.is_true(item.ok)
        assert.is_true(item.exists)
        assert.are.equal(512, item.width)
        assert.are.equal(512, item.height)
        assert.matches("^[0-9a-f]+$", item.sha256)
        assert.are.equal(64, #item.sha256)
        assert.is_nil(item.relativePath:find(tempRoot, 1, true))
      end

      assert.are.equal("icons_2d/icon_skill_28_512x512.png", byKey.icon_skill_28.relativePath)
      assert.are.equal("icons_2d", byKey.icon_skill_28.resolvedLayout)
      assert.are.equal("shop/skin_01/skin_01_shop_card_512x512.png", byKey.icon_goods_skin_01.relativePath)
      assert.are.equal("shop_subdir", byKey.icon_goods_skin_01.resolvedLayout)
    end)

    it("兼容平铺皮肤路径并在双路径并存时优先采用子目录路径", function()
      populate_full_fixture(tempRoot, { skinLayout = "flat", skinColorType = 2 })
      local flatReceipt = audit_mod.audit({ previewDir = tempRoot, catalog = historicalCatalog })
      assert.is_true(flatReceipt.ok)

      local skin01Flat
      for _, item in ipairs(flatReceipt.items) do
        if item.key == "icon_goods_skin_01" then
          skin01Flat = item
        end
      end
      assert.are.equal("shop/skin_01_shop_card_512x512.png", skin01Flat.relativePath)
      assert.are.equal("shop_flat", skin01Flat.resolvedLayout)

      -- 同时写入子目录版本，验证优先解析子目录版本。
      fs.write_file(
        tempRoot .. "/shop/skin_01/skin_01_shop_card_512x512.png",
        build_png_bytes(512, 512, { colorType = 6, payloadBytes = 2500 })
      )
      local mixedReceipt = audit_mod.audit({ previewDir = tempRoot, catalog = historicalCatalog })
      assert.is_true(mixedReceipt.ok)
      local skin01Mixed
      for _, item in ipairs(mixedReceipt.items) do
        if item.key == "icon_goods_skin_01" then
          skin01Mixed = item
        end
      end
      assert.are.equal("shop/skin_01/skin_01_shop_card_512x512.png", skin01Mixed.relativePath)
      assert.are.equal("shop_subdir", skin01Mixed.resolvedLayout)
    end)

    it("精确拦截缺失、分辨率不符、定制图标缺透明通道、体积异常、损坏与多余文件", function()
      populate_full_fixture(tempRoot)

      -- 1) 删除一项定制图标 -> missing_file
      os.remove(tempRoot .. "/icons_2d/icon_skill_28_512x512.png")
      -- 2) 尺寸不符 -> invalid_dimensions
      fs.write_file(
        tempRoot .. "/icons_2d/icon_accessory_03_512x512.png",
        build_png_bytes(256, 256, { colorType = 6, payloadBytes = 1500 })
      )
      -- 3) 定制图标无透明通道 -> missing_alpha_channel
      fs.write_file(
        tempRoot .. "/icons_2d/icon_accessory_24_512x512.png",
        build_png_bytes(512, 512, { colorType = 2, payloadBytes = 1500 })
      )
      -- 4) 文件体积过小 -> file_too_small
      fs.write_file(
        tempRoot .. "/icons_2d/icon_activity_sign_in_7d_512x512.png",
        build_png_bytes(512, 512, { colorType = 6, payloadBytes = 10 })
      )
      -- 5) 非 PNG 损坏文件 -> invalid_png_signature
      fs.write_file(
        tempRoot .. "/shop/skin_07/skin_07_shop_card_512x512.png",
        string.rep("CORRUPT", 300)
      )
      -- 6) icons_2d 与 shop 下多余未登记文件 -> unexpectedFiles
      fs.write_file(
        tempRoot .. "/icons_2d/icon_rogue_extra_512x512.png",
        build_png_bytes(512, 512, { colorType = 6, payloadBytes = 1500 })
      )
      fs.write_file(
        tempRoot .. "/shop/skin_01/rogue_shop_extra.png",
        build_png_bytes(512, 512, { colorType = 6, payloadBytes = 1500 })
      )
      fs.write_file(
        tempRoot .. "/shop/rogue_root.png",
        build_png_bytes(512, 512, { colorType = 6, payloadBytes = 1500 })
      )

      local receipt = audit_mod.audit({ previewDir = tempRoot, catalog = historicalCatalog })

      assert.is_false(receipt.ok)
      assert.are.equal(27, receipt.summary.passedTotal)
      assert.are.equal(5, receipt.summary.failedTotal)
      assert.are.equal(3, receipt.summary.unexpectedIconCount)
      assert.are.same({
        "icons_2d/icon_rogue_extra_512x512.png",
        "shop/rogue_root.png",
        "shop/skin_01/rogue_shop_extra.png",
      }, receipt.unexpectedFiles)

      local errorsByKey = {}
      for _, fail in ipairs(receipt.failures) do
        errorsByKey[fail.key] = fail.errors
      end
      assert.are.same({ "missing_file" }, errorsByKey.icon_skill_28)
      assert.are.same({ "invalid_dimensions" }, errorsByKey.icon_accessory_03)
      assert.are.same({ "missing_alpha_channel" }, errorsByKey.icon_accessory_24)
      assert.are.same({ "file_too_small" }, errorsByKey.icon_activity_sign_in_7d)
      assert.are.same({ "invalid_png_signature" }, errorsByKey.icon_goods_skin_07)
    end)

    it("体积超过上限时报告 file_too_large", function()
      populate_full_fixture(tempRoot)
      fs.write_file(
        tempRoot .. "/icons_2d/icon_accessory_19_512x512.png",
        build_png_bytes(512, 512, { colorType = 6, payloadBytes = 4096 })
      )

      local receipt = audit_mod.audit({ previewDir = tempRoot, catalog = historicalCatalog, maxBytes = 3000 })
      assert.is_false(receipt.ok)
      assert.are.equal(1, receipt.summary.failedTotal)
      assert.are.same({ "file_too_large" }, receipt.failures[1].errors)
      assert.are.equal("icon_accessory_19", receipt.failures[1].key)
    end)

    it("生成单页离线 HTML 审图板并完整覆盖 32 项成图与占位 URI 对照", function()
      populate_full_fixture(tempRoot)
      local receipt = audit_mod.audit({ previewDir = tempRoot, catalog = historicalCatalog })
      assert.are.equal(32, #receipt.items)

      local html = audit_mod.render_review_board_html(receipt)
      assert.is_truthy(html:find("<!doctype html>", 1, true))
      assert.is_truthy(html:find(":root", 1, true))
      assert.is_nil(html:find("https://", 1, true))
      assert.is_nil(html:find("http://", 1, true))

      for _, item in ipairs(receipt.items) do
        assert.is_truthy(html:find(item.key, 1, true), "缺少业务键：" .. item.key)
        assert.is_truthy(html:find(item.relativePath, 1, true), "缺少相对路径：" .. item.relativePath)
        assert.is_truthy(
          html:find(item.temporaryFallbackUri, 1, true),
          "缺少占位 URI：" .. item.temporaryFallbackUri
        )
      end

      -- 动态计数渲染：传入不同 summary 时，筛选按钮与标题计数须随之动态变化而非硬编码 32/22/10
      local dynamicHtml = audit_mod.render_review_board_html({
        schemaVersion = audit_mod.SCHEMA_VERSION,
        catalogVersion = official_catalog.CATALOG_VERSION,
        ok = true,
        summary = {
          expectedTotal = 5,
          expectedCustom2d = 3,
          expectedSkinPreview = 2,
          passedTotal = 5,
          failedTotal = 0,
          passedCustom2d = 3,
          passedSkinPreview = 2,
          unexpectedIconCount = 0,
        },
        items = {},
        unexpectedFiles = {},
        failures = {},
      })
      assert.is_truthy(dynamicHtml:find("全部 (5)", 1, true))
      assert.is_truthy(dynamicHtml:find("定制 2D 图标 (3)", 1, true))
      assert.is_truthy(dynamicHtml:find("皮肤预览 (2)", 1, true))
      assert.is_nil(dynamicHtml:find("全部 (32)", 1, true))
      assert.is_nil(dynamicHtml:find("定制 2D 图标 (22)", 1, true))
      assert.is_nil(dynamicHtml:find("皮肤预览 (10)", 1, true))
    end)

    it("CLI 入口按通过/失败/参数错误返回 0/1/2 并落盘 JSON 回执与审图板", function()
      populate_full_fixture(tempRoot)
      local receiptPath = tempRoot .. "/out/receipt.json"
      local htmlPath = tempRoot .. "/out/board.html"

      local okCode = audit_mod.main({
        "--preview-dir", tempRoot,
        "--receipt", receiptPath,
        "--html", htmlPath,
        "--quiet",
      }, historicalCatalog)
      assert.are.equal(0, okCode)

      local decoded = assert(json.decode(assert(fs.slurp(receiptPath))))
      assert.is_true(decoded.ok)
      assert.are.equal(32, decoded.summary.passedTotal)
      assert.are.equal(22, decoded.summary.passedCustom2d)
      assert.are.equal(10, decoded.summary.passedSkinPreview)

      local htmlBody = assert(fs.slurp(htmlPath))
      assert.is_truthy(htmlBody:find("icon_skill_28", 1, true))
      assert.is_truthy(htmlBody:find("shop/skin_10/skin_10_shop_card_512x512.png", 1, true))

      -- 移除一项后应返回退出码 1，且仍落盘失败回执。
      os.remove(tempRoot .. "/icons_2d/icon_activity_subscribe_512x512.png")
      local failCode = audit_mod.main({
        "--preview-dir", tempRoot,
        "--receipt", receiptPath,
        "--quiet",
      }, historicalCatalog)
      assert.are.equal(1, failCode)
      local failedDecoded = assert(json.decode(assert(fs.slurp(receiptPath))))
      assert.is_false(failedDecoded.ok)
      assert.are.equal(31, failedDecoded.summary.passedTotal)
      assert.are.equal(1, failedDecoded.summary.failedTotal)

      local badArgCode = audit_mod.main({ "--unknown-flag", "--quiet" })
      assert.are.equal(2, badArgCode)
    end)
  end)
end)
