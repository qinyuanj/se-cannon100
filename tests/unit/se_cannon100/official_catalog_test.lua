local fs = require("tests.support.fs_fixture")
local official_catalog = require("common.assets.official_catalog")

local ROOT = fs.repo_root()
local CSV_INDEX_REL_PATH = "/tests/fixtures/se_cannon100/official_catalog_csv_index.csv"
local CSV_SOURCE_REL_DIR = "/.teamai/docs/eggy-se/assets"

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
  local body = assert(fs.slurp(ROOT .. CSV_SOURCE_REL_DIR .. "/" .. fileName), "缺少本地源 CSV: " .. fileName)
  local rows = {}
  local lineNo = 0
  for line in body:gmatch("[^\r\n]+") do
    lineNo = lineNo + 1
    if lineNo == 1 then
      local header = line:gsub("^\239\187\191", "")
      assert(header:match("^编号;名称") ~= nil, "本地源 CSV 表头不符: " .. fileName)
    else
      local id, name = line:match("^([^;]+);([^;]+)")
      assert(id and name, "本地源 CSV 行格式不符: " .. fileName .. ":" .. lineNo)
      assert(rows[id] == nil, "本地源 CSV 编号重复: " .. fileName .. ":" .. id)
      rows[id] = name
    end
  end
  return rows
end

describe("common.assets.official_catalog", function()
  it("默认官方表现选配清单通过严格校验且返回独立深拷贝", function()
    local cat1 = official_catalog.get_catalog()
    local ok, errCode, detail = official_catalog.validate_catalog(cat1)
    assert.is_true(ok, tostring(errCode) .. ": " .. tostring(detail))
    assert.is_string(cat1.version)
    assert.are.equal(113, #cat1.entries)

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

    -- 1. 场景功能物件（3）
    local sceneProps = official_catalog.list_by_category(c.SCENE_PROP)
    assert.are.equal(3, #sceneProps)
    assert.is_not_nil(official_catalog.get_entry("scene_island_chest"))
    assert.is_not_nil(official_catalog.get_entry("scene_drift_bottle"))
    assert.is_not_nil(official_catalog.get_entry("scene_harbor_forcefield_gate"))

    -- 2. 核心战斗特效（8）与音效（5）
    assert.are.equal(8, #official_catalog.list_by_category(c.COMBAT_VFX))
    for _, key in ipairs({
      "vfx_muzzle_flash",
      "vfx_hit_explosion",
      "vfx_water_splash",
      "vfx_torpedo_trail",
      "vfx_ship_wake",
      "vfx_damage_control_heal",
      "vfx_shield",
      "vfx_burn_dot",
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

    -- 3. 32 项技能（1～32）与 28 件配件（1～28）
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

    -- 4. 24 项商业化商品（精确业务编号）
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

    -- 10 款战舰皮肤预览图显式归入待补缺口（由船体迁移截图生成）
    for i = 1, 10 do
      local skinItem = official_catalog.get_entry(string.format("icon_goods_skin_%02d", i))
      assert.are.equal(official_catalog.STATUSES.GAP, skinItem.status)
      assert.are.equal("hull_migration_preview_capture", skinItem.productionPath)
    end

    -- 5. 五榜与称号（6 项）及免费活动（7 项）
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

    -- 缺口与统计接口校验
    local summary = official_catalog.get_summary()
    local allGaps = official_catalog.list_gaps()
    local m1Gaps = official_catalog.list_gaps("M1")
    local m2Gaps = official_catalog.list_gaps("M2")
    local m3Gaps = official_catalog.list_gaps("M3")

    assert.are.equal(113, summary.total)
    assert.are.equal(81, summary.selected)
    assert.are.equal(32, summary.gap)
    assert.are.equal(summary.gap, #allGaps)
    assert.are.equal(summary.gapsByMilestone.M1, #m1Gaps)
    assert.are.equal(summary.gapsByMilestone.M1 + summary.gapsByMilestone.M2, #m2Gaps)
    assert.are.equal(summary.gap, #m3Gaps)
    assert.are.same({}, official_catalog.list_gaps("INVALID"))
    assert.are.same({}, official_catalog.list_by_category("nonexistent"))
    assert.is_nil(official_catalog.get_entry("nonexistent_key"))

    -- 单条查询独立深拷贝
    local chest = official_catalog.get_entry("scene_island_chest")
    chest.displayName = "被修改"
    assert.are.equal("海岛宝箱", official_catalog.get_entry("scene_island_chest").displayName)
  end)

  it("所有已选配官方 URI、临时占位 URI 与 CSV 交叉引用均真实存在于仓库真源中", function()
    local activeOA, dupOA = load_official_asset_index()
    local csvIndex = load_compact_csv_index()
    local usedIndexRows = {}
    local hasTeamai = fs.exists(ROOT .. "/.teamai")
    local useLocalSource = fs.exists(ROOT .. CSV_SOURCE_REL_DIR)
    assert.is_false(hasTeamai and not useLocalSource, "检测到 .teamai 但缺少本地源 CSV 目录")

    local csvCache = {}
    local function get_csv(fileName)
      if not csvCache[fileName] then
        csvCache[fileName] = load_csv_index(fileName)
      end
      return csvCache[fileName]
    end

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
          assert.is_not_nil(
            indexName,
            entry.key .. " 的 csvRef 编号不存在于可跟踪 CSV 交叉索引 " .. ref.file .. ": " .. ref.id
          )
          assert.are.equal(ref.name, indexName, entry.key .. " 的 csvRef 名称与可跟踪 CSV 交叉索引不符")
          usedIndexRows[ref.file] = usedIndexRows[ref.file] or {}
          usedIndexRows[ref.file][ref.id] = true

          if useLocalSource then
            local csvRows = get_csv(ref.file)
            local csvName = csvRows[ref.id]
            assert.is_not_nil(
              csvName,
              entry.key .. " 的 csvRef 编号不存在于本地源 CSV " .. ref.file .. ": " .. ref.id
            )
            assert.are.equal(indexName, csvName, "可跟踪 CSV 交叉索引与本地源名称不符: " .. ref.file .. ":" .. ref.id)
            assert.are.equal(ref.name, csvName, entry.key .. " 的 csvRef 名称与本地源 CSV 不符")
          end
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
          usedIndexRows[fileName] ~= nil and usedIndexRows[fileName][id] == true,
          "可跟踪 CSV 交叉索引包含未被选中条目引用的记录: " .. fileName .. ":" .. id
        )
      end
    end
  end)
end)
