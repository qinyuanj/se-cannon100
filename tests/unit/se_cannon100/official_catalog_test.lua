local fs = require("tests.support.fs_fixture")
local official_catalog = require("common.assets.official_catalog")

local ROOT = fs.repo_root()
local CSV_INDEX_REL_PATH = "/tests/fixtures/se_cannon100/official_catalog_csv_index.csv"
local CSV_SOURCE_REL_DIR = "/.teamai/docs/eggy-se/assets"

-- 独立对照 #53 的 30 份回执和 #74 两张活动图的发布回执。
local VERIFIED_ICON_URIS = {
  icon_skill_28 = "custom://0h956LeFk6ujISitN",
  icon_skill_29 = "custom://0h956cPuNoLx0Bti2",
  icon_skill_30 = "custom://0h956cukmW36o5uMM",
  icon_skill_31 = "custom://0h956d830Cd4Q7CuJ",
  icon_skill_32 = "custom://0h956dkkBVNUEJKwj",
  icon_accessory_03 = "custom://0h956eH2XvysX804N",
  icon_accessory_06 = "custom://0h956eqpc6aoOviS0",
  icon_accessory_07 = "custom://0h956fHU5NtpSIjcS",
  icon_accessory_08 = "custom://0h956ftZzSUhx7dpJ",
  icon_accessory_09 = "custom://0h956gbXM1ek9SCvq",
  icon_accessory_15 = "custom://0h956h53MRmziBczN",
  icon_accessory_16 = "custom://0h956hhrRYUd80zQR",
  icon_accessory_17 = "custom://0h956hpMbKsok5N7p",
  icon_accessory_18 = "custom://0h956iU6CngPPlPLZ",
  icon_accessory_19 = "custom://0h956isojAn6UXG0o",
  icon_accessory_24 = "custom://0h956jjPuvny2W3P5",
  icon_accessory_25 = "custom://0h956kEZRb3OHNIiW",
  icon_accessory_26 = "custom://0h956lCH7QG6ukYti",
  icon_accessory_27 = "custom://0h956ls7wn0kAziRG",
  icon_accessory_28 = "custom://0h956mMAOexUm4LcZ",
  icon_goods_skin_01 = "custom://0h956nAm9zHdEFzSd",
  icon_goods_skin_02 = "custom://0h956oHz0S4wm7sys",
  icon_goods_skin_03 = "custom://0h956pEBcpOx3ahN4",
  icon_goods_skin_04 = "custom://0h956q9cus7xR52jb",
  icon_goods_skin_05 = "custom://0h956qIpjYYgDaO1U",
  icon_goods_skin_06 = "custom://0h956r6VmyDihVlXc",
  icon_goods_skin_07 = "custom://0h956rZXe0S1pkAwe",
  icon_goods_skin_08 = "custom://0h956s5Ec4d47x192",
  icon_goods_skin_09 = "custom://0h956sNPkSAGwgDyK",
  icon_goods_skin_10 = "custom://0h956tCPko9vv4nr2",
  icon_activity_sign_in_7d = "custom://0h9AalMwL2n83WTWP",
  icon_activity_subscribe = "custom://0h9Aaq21hUdU0a8ti",
}

local function load_official_asset_index()
  local body = assert(fs.slurp(ROOT .. "/data/OfficialAsset.lua"), "缺少 data/OfficialAsset.lua")
  local active = {}
  local dupComment = {}
  for line in body:gmatch("[^\n]+") do
    local isDup = line:match("^%s*%-%-%[") ~= nil
    local stripped = isDup and line:gsub("^%s*%-%-", "") or line
    local name, uri = stripped:match('^%s*%["([^"]+)"%]%s*=%s*"([^"]+)"')
    if name and uri then
      if isDup then
        dupComment[uri] = name
      else
        active[uri] = name
      end
    end
  end
  return active, dupComment
end

local function load_compact_csv_index()
  local body = assert(fs.slurp(ROOT .. CSV_INDEX_REL_PATH), "缺少可跟踪 CSV 交叉索引: " .. CSV_INDEX_REL_PATH)
  local rows = {}
  local lineNo = 0
  for line in body:gmatch("[^\r\n]+") do
    lineNo = lineNo + 1
    if lineNo == 1 then
      assert(line == "file;id;name", "可跟踪 CSV 交叉索引表头不符: " .. line)
    else
      local fileName, id, name = line:match("^([^;]+);([^;]+);([^;]+)$")
      assert(fileName and id and name, "可跟踪 CSV 交叉索引行格式不符: " .. lineNo)
      rows[fileName] = rows[fileName] or {}
      assert(rows[fileName][id] == nil, "可跟踪 CSV 交叉索引重复: " .. fileName .. ":" .. id)
      rows[fileName][id] = name
    end
  end
  return rows
end

local function load_csv_index(fileName)
  local body = assert(fs.slurp(ROOT .. CSV_SOURCE_REL_DIR .. "/" .. fileName), "本地源 CSV 无法读取: " .. fileName)
  local rows = {}
  local lineNo = 0
  for line in body:gmatch("[^\n]+") do
    lineNo = lineNo + 1
    if lineNo > 1 and #line > 0 then
      local id, name = line:match("^([^;]+);([^;]+)")
      if id and name then
        rows[id] = name
      end
    end
  end
  return rows
end

local function cross_check_local_source(csvIndex)
  for fileName, indexRows in pairs(csvIndex) do
    if fs.exists(ROOT .. CSV_SOURCE_REL_DIR .. "/" .. fileName) then
      local sourceRows = load_csv_index(fileName)
      for id, indexName in pairs(indexRows) do
        assert.are.equal(
          indexName,
          sourceRows[id],
          "本地源 CSV 与可跟踪 CSV 交叉索引不符: " .. fileName .. ":" .. id
        )
      end
    end
  end
end

describe("common.assets.official_catalog", function()
  it("自定义图片清单逐键匹配 32 份发布回执", function()
    local images = require("common.assets.custom_image_manifest")
    assert.are.same(VERIFIED_ICON_URIS, images)
  end)

  it("自定义图片来源拒绝官方图、临时图、空标识、文件路径和未登记的图片别名", function()
    local icon = official_catalog.get_entry("icon_skill_27")
    icon.source = official_catalog.SOURCES.CUSTOM_IMAGE
    local catalog = { version = official_catalog.CATALOG_VERSION, entries = { icon } }
    for _, uri in ipairs({
      icon.assetUri,
      "custmp://preview",
      "custom://",
      "icons/27.png",
      "custom://exampleImage28",
    }) do
      icon.assetUri = uri
      local ok, code = official_catalog.validate_catalog(catalog)
      assert.is_false(ok, uri)
      assert.are.equal("invalid_asset_uri", code, uri)
    end
  end)

  it("图片按业务键取本图已登记别名，临时资源与异类 URI 回退到目录", function()
    local key = "icon_skill_28"
    local image = "custom://exampleImage28"
    assert.are.equal(image, official_catalog.icon_uri(key, { [key] = image }))
    for _, invalid in ipairs({ "custmp://example", "official://mesh/1", "custom://", "icons/28.png" }) do
      assert.are.equal(VERIFIED_ICON_URIS[key], official_catalog.icon_uri(key, { [key] = invalid }))
    end
    assert.are.equal("official://image/14118", official_catalog.icon_uri("icon_skill_10"))
  end)

  it("升阶技能、配件、皮肤和活动的正式图片逐键匹配上传回执", function()
    local keys = {}
    for key in pairs(VERIFIED_ICON_URIS) do
      keys[#keys + 1] = key
    end
    table.sort(keys)
    assert.are.equal(32, #keys)

    local seen = {}
    for _, key in ipairs(keys) do
      local entry = official_catalog.get_entry(key)
      assert.is_not_nil(entry, key)
      assert.are.equal(VERIFIED_ICON_URIS[key], entry.assetUri, key)
      assert.are.equal(VERIFIED_ICON_URIS[key], official_catalog.icon_uri(key), key)
      assert.are.equal(official_catalog.STATUSES.SELECTED, entry.status)
      assert.are.equal(official_catalog.SOURCES.CUSTOM_IMAGE, entry.source)
      assert.are.equal(official_catalog.ASSET_TYPES.IMAGE, entry.assetType)
      assert.matches("^custom://[%w_-]+$", entry.assetUri)
      assert.is_nil(entry.temporaryFallbackUri)
      assert.is_nil(seen[entry.assetUri], key)
      seen[entry.assetUri] = true
    end
    for _, entry in ipairs(official_catalog.get_catalog().entries) do
      if entry.source == official_catalog.SOURCES.CUSTOM_IMAGE then
        assert.are.equal(VERIFIED_ICON_URIS[entry.key], entry.assetUri, entry.key)
      end
    end
  end)

  it("自定义图片拒绝互换 URI 或冒用其他类型", function()
    local icon = official_catalog.get_entry("icon_skill_28")
    local catalog = { version = official_catalog.CATALOG_VERSION, entries = { icon } }
    icon.assetType = official_catalog.ASSET_TYPES.MESH
    assert.is_false(official_catalog.validate_catalog(catalog))
    icon.assetType = official_catalog.ASSET_TYPES.IMAGE
    icon.assetUri = official_catalog.icon_uri("icon_skill_29")
    assert.is_false(official_catalog.validate_catalog(catalog))
  end)

  it("默认官方表现选配清单通过严格校验且返回独立深拷贝", function()
    local cat1 = official_catalog.get_catalog()
    local ok, errCode, detail = official_catalog.validate_catalog(cat1)
    assert.is_true(ok, tostring(errCode) .. ": " .. tostring(detail))
    assert.is_string(cat1.version)
    assert.are.equal(118, #cat1.entries)

    local originalKey = cat1.entries[1].key
    cat1.entries[1].key = "mutated_key"
    cat1.entries[1].assetUri = "official://mesh/999999999"

    local cat2 = official_catalog.get_catalog()
    assert.are.equal(originalKey, cat2.entries[1].key)
    assert.are_not.equal("official://mesh/999999999", cat2.entries[1].assetUri)
  end)

  it("validate_catalog 拒绝重复键、非法 URI、类型错配及不合规缺口记录", function()
    local base = official_catalog.get_catalog()

    local dup = official_catalog.get_catalog()
    dup.entries[2].key = dup.entries[1].key
    local okDup, codeDup = official_catalog.validate_catalog(dup)
    assert.is_false(okDup)
    assert.are.equal("duplicate_key", codeDup)

    local badCat = official_catalog.get_catalog()
    badCat.entries[1].category = "unknown_category"
    local okCat, codeCat = official_catalog.validate_catalog(badCat)
    assert.is_false(okCat)
    assert.are.equal("invalid_category", codeCat)

    local mismatchUri = official_catalog.get_catalog()
    mismatchUri.entries[1].assetType = "mesh"
    mismatchUri.entries[1].assetUri = "official://image/56715"
    local okUri, codeUri = official_catalog.validate_catalog(mismatchUri)
    assert.is_false(okUri)
    assert.are.equal("invalid_asset_uri", codeUri)

    local guessedUri = official_catalog.get_catalog()
    guessedUri.entries[1].assetUri = "custom://guessed_chest"
    local okGuess, codeGuess = official_catalog.validate_catalog(guessedUri)
    assert.is_false(okGuess)
    assert.are.equal("invalid_asset_uri", codeGuess)

    local gapWithUri = {
      version = base.version,
      entries = {
        {
          key = "gap_bad_uri",
          category = official_catalog.CATEGORIES.UI_ICON_GOODS,
          displayName = "非法缺口",
          status = official_catalog.STATUSES.GAP,
          assetType = official_catalog.ASSET_TYPES.IMAGE,
          assetUri = "official://image/12007",
          source = official_catalog.SOURCES.PENDING_ART_GAP,
          gapReason = "测试",
          latestMilestone = official_catalog.MILESTONES.M3,
        },
      },
    }
    local okGapUri, codeGapUri = official_catalog.validate_catalog(gapWithUri)
    assert.is_false(okGapUri)
    assert.are.equal("gap_must_not_have_asset_uri", codeGapUri)

    local gapLateMilestone = {
      version = base.version,
      entries = {
        {
          key = "gap_late_m4",
          category = official_catalog.CATEGORIES.UI_ICON_GOODS,
          displayName = "超期缺口",
          status = official_catalog.STATUSES.GAP,
          assetType = official_catalog.ASSET_TYPES.IMAGE,
          source = official_catalog.SOURCES.PENDING_ART_GAP,
          gapReason = "测试超期里程碑",
          latestMilestone = "M4",
        },
      },
    }
    local okLate, codeLate = official_catalog.validate_catalog(gapLateMilestone)
    assert.is_false(okLate)
    assert.are.equal("invalid_latest_milestone", codeLate)

    local gapNoReason = {
      version = base.version,
      entries = {
        {
          key = "gap_no_reason",
          category = official_catalog.CATEGORIES.UI_ICON_ACTIVITY,
          displayName = "无原因缺口",
          status = official_catalog.STATUSES.GAP,
          assetType = official_catalog.ASSET_TYPES.IMAGE,
          source = official_catalog.SOURCES.PENDING_ART_GAP,
          gapReason = "",
          latestMilestone = official_catalog.MILESTONES.M3,
        },
      },
    }
    local okNoReason, codeNoReason = official_catalog.validate_catalog(gapNoReason)
    assert.is_false(okNoReason)
    assert.are.equal("missing_gap_reason", codeNoReason)
  end)

  it("覆盖全部四类业务清单并提供确定性分类、单条与缺口查询", function()
    local c = official_catalog.CATEGORIES

    local sceneProps = official_catalog.list_by_category(c.SCENE_PROP)
    assert.are.equal(5, #sceneProps)
    assert.is_not_nil(official_catalog.get_entry("scene_island_chest"))
    assert.is_not_nil(official_catalog.get_entry("scene_drift_bottle"))
    assert.is_not_nil(official_catalog.get_entry("scene_harbor_forcefield_gate"))
    local chestBeacon = official_catalog.get_entry("scene_chest_beacon")
    assert.is_not_nil(chestBeacon)
    assert.are.equal(official_catalog.STATUSES.SELECTED, chestBeacon.status)
    assert.are.equal(official_catalog.ASSET_TYPES.MESH, chestBeacon.assetType)
    assert.are.equal("official://mesh/54531", chestBeacon.assetUri)
    assert.are.equal("淡黄色竖向光柱", chestBeacon.officialName)
    local bottleRing = official_catalog.get_entry("scene_bottle_ring")
    assert.is_not_nil(bottleRing)
    assert.are.equal(official_catalog.STATUSES.SELECTED, bottleRing.status)
    assert.are.equal(official_catalog.ASSET_TYPES.MESH, bottleRing.assetType)
    assert.are.equal("official://mesh/59269", bottleRing.assetUri)
    assert.are.equal("ugc_圆环", bottleRing.officialName)
    assert.are.same({ file = "model.csv", id = "59269", name = "ugc_圆环" }, bottleRing.csvRef)

    assert.are.equal(11, #official_catalog.list_by_category(c.COMBAT_VFX))
    for _, key in ipairs({
      "vfx_muzzle_flash",
      "vfx_hit_explosion",
      "vfx_water_splash",
      "vfx_torpedo_trail",
      "vfx_ship_wake",
      "vfx_damage_control_heal",
      "vfx_shield",
      "vfx_shield_ripple",
      "vfx_rain",
      "vfx_burn_dot",
      "vfx_chain_slow",
    }) do
      local item = official_catalog.get_entry(key)
      assert.is_not_nil(item, "缺少战斗特效: " .. key)
      assert.are.equal(official_catalog.STATUSES.SELECTED, item.status)
    end

    assert.are.equal(5, #official_catalog.list_by_category(c.COMBAT_SFX))
    for _, key in ipairs({
      "sfx_cannon_fire",
      "sfx_cannon_hit",
      "sfx_ship_sink",
      "sfx_level_up",
      "sfx_shop_purchase",
    }) do
      local item = official_catalog.get_entry(key)
      assert.is_not_nil(item, "缺少战斗/界面音效: " .. key)
      assert.are.equal(official_catalog.STATUSES.SELECTED, item.status)
    end

    assert.are.equal(32, #official_catalog.list_by_category(c.UI_ICON_SKILL))
    for id = 1, 32 do
      local key = string.format("icon_skill_%02d", id)
      assert.is_not_nil(official_catalog.get_entry(key), "缺少技能图标: " .. key)
    end

    assert.are.equal(28, #official_catalog.list_by_category(c.UI_ICON_ACCESSORY))
    for id = 1, 28 do
      local key = string.format("icon_accessory_%02d", id)
      assert.is_not_nil(official_catalog.get_entry(key), "缺少配件图标: " .. key)
    end

    local goodsIds = {
      "berry_50", "berry_200", "berry_600", "berry_2000",
      "diamond_100", "diamond_200", "diamond_500", "diamond_1500", "diamond_3000",
      "starter_pack", "ship_pack", "auto_aim", "revive_now", "revive_safe",
      "skin_01", "skin_02", "skin_03", "skin_04", "skin_05",
      "skin_06", "skin_07", "skin_08", "skin_09", "skin_10",
    }
    assert.are.equal(24, #official_catalog.list_by_category(c.UI_ICON_GOODS))
    for _, businessId in ipairs(goodsIds) do
      local item = official_catalog.get_entry("icon_goods_" .. businessId)
      assert.is_not_nil(item, "缺少商品图标: " .. businessId)
    end

    for i = 1, 10 do
      local skinItem = official_catalog.get_entry(string.format("icon_goods_skin_%02d", i))
      assert.are.equal(official_catalog.STATUSES.SELECTED, skinItem.status)
      assert.are.equal("hull_migration_preview_capture", skinItem.productionPath)
    end

    assert.are.equal(6, #official_catalog.list_by_category(c.UI_ICON_LEADERBOARD_TITLE))
    for _, key in ipairs({
      "icon_title_pirate_king",
      "icon_title_bounty_reaper",
      "icon_title_sea_dominator",
      "icon_title_seven_seas_overlord",
      "icon_title_godlike",
      "icon_title_terminator",
    }) do
      assert.is_not_nil(official_catalog.get_entry(key), "缺少榜单/称号图标: " .. key)
    end

    assert.are.equal(7, #official_catalog.list_by_category(c.UI_ICON_ACTIVITY))
    for _, key in ipairs({
      "icon_activity_sign_in_7d",
      "icon_activity_daily_share",
      "icon_activity_like",
      "icon_activity_favorite",
      "icon_activity_subscribe",
      "icon_activity_invite",
      "icon_activity_fan_club",
    }) do
      assert.is_not_nil(official_catalog.get_entry(key), "缺少活动图标: " .. key)
    end

    local summary = official_catalog.get_summary()
    local allGaps = official_catalog.list_gaps()
    local m1Gaps = official_catalog.list_gaps("M1")
    local m2Gaps = official_catalog.list_gaps("M2")
    local m3Gaps = official_catalog.list_gaps("M3")

    assert.are.equal(118, summary.total)
    assert.are.equal(118, summary.selected)
    assert.are.equal(0, summary.gap)
    assert.are.same({ M1 = 0, M2 = 0, M3 = 0 }, summary.gapsByMilestone)
    assert.are.same({ total = 7, selected = 7, gap = 0 }, summary.byCategory[c.UI_ICON_ACTIVITY])
    assert.are.equal(summary.gap, #allGaps)
    assert.are.equal(summary.gapsByMilestone.M1, #m1Gaps)
    assert.are.equal(summary.gapsByMilestone.M1 + summary.gapsByMilestone.M2, #m2Gaps)
    assert.are.equal(summary.gap, #m3Gaps)
    assert.are.same({}, official_catalog.list_gaps("INVALID"))
    assert.are.same({}, official_catalog.list_by_category("nonexistent"))
    assert.is_nil(official_catalog.get_entry("nonexistent_key"))

    local chest = official_catalog.get_entry("scene_island_chest")
    chest.displayName = "被修改"
    assert.are.equal("海岛宝箱", official_catalog.get_entry("scene_island_chest").displayName)
  end)

  it("所有已选配官方 URI、临时占位 URI 与 CSV 交叉引用均真实存在于仓库真源中", function()
    local activeOA, dupOA = load_official_asset_index()
    local csvIndex = load_compact_csv_index()
    local referenced = {}

    local cat = official_catalog.get_catalog()
    for _, entry in ipairs(cat.entries) do
      if entry.status == official_catalog.STATUSES.SELECTED then
        if entry.source == official_catalog.SOURCES.OFFICIAL_ASSET_LUA then
          local realName = activeOA[entry.assetUri]
          assert.is_not_nil(realName, entry.key .. " 的 URI 不在 OfficialAsset.lua 活跃条目中: " .. entry.assetUri)
          assert.are.equal(entry.officialName, realName, entry.key .. " 的官方名与 OfficialAsset.lua 不符")
        elseif entry.source == official_catalog.SOURCES.OFFICIAL_ASSET_LUA_DUP_COMMENT then
          local realName = dupOA[entry.assetUri]
          assert.is_not_nil(
            realName,
            entry.key .. " 的 URI 不在 OfficialAsset.lua DUP 注释段中: " .. entry.assetUri
          )
          assert.are.equal(entry.officialName, realName, entry.key .. " 的官方名与 DUP 注释段不符")
        end

        if entry.csvRef then
          local ref = entry.csvRef
          local indexRows = csvIndex[ref.file]
          local indexName = indexRows and indexRows[ref.id]
          assert.are.equal(
            ref.name,
            indexName,
            entry.key .. " 的 csvRef 与可跟踪 CSV 交叉索引不符: " .. ref.file .. ":" .. ref.id
          )
          referenced[ref.file] = referenced[ref.file] or {}
          referenced[ref.file][ref.id] = true
        end

        if entry.candidates then
          for _, candUri in ipairs(entry.candidates) do
            if not candUri:match("^official://preset/") then
              assert.is_true(
                activeOA[candUri] ~= nil or dupOA[candUri] ~= nil,
                entry.key .. " 的候选 URI 不存在于 OfficialAsset.lua: " .. candUri
              )
            end
          end
        end
      elseif entry.status == official_catalog.STATUSES.GAP and entry.temporaryFallbackUri then
        assert.is_true(
          activeOA[entry.temporaryFallbackUri] ~= nil or dupOA[entry.temporaryFallbackUri] ~= nil,
          entry.key .. " 的临时占位 URI 不存在于 OfficialAsset.lua: " .. entry.temporaryFallbackUri
        )
      end
    end

    for fileName, rows in pairs(csvIndex) do
      for id in pairs(rows) do
        assert.is_true(
          referenced[fileName] ~= nil and referenced[fileName][id] == true,
          "可跟踪 CSV 交叉索引包含未被选中条目引用的记录: " .. fileName .. ":" .. id
        )
      end
    end

    cross_check_local_source(csvIndex)
  end)
end)
