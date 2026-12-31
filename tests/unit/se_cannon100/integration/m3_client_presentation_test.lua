local scene = require("tests.support.combat_scene")
local ballistics = require("common.domain.ballistics")
local manifest = require("common.assets.migrated_manifest")
local prefabs = require("data.ModelPrefab")

local constants = require("common.core.constants")

local function node(s, name)
  return assert(s.screen:FindFirstChild(name, true), name)
end

local function deliver(s, msg)
  msg.protocolVersion = constants.PROTOCOL_VERSION
  msg.buildTag = constants.BUILD_TAG
  msg.entryId = msg.entryId or s.snapshot.entryId
  msg.connectionEpoch = msg.connectionEpoch or s.snapshot.connectionEpoch
  s.remote.OnClientEvent:Fire(msg)
end

local function last_request(s, mode)
  for index = #s.messages, 1, -1 do
    local msg = s.messages[index]
    if msg.mode == mode or msg.action == mode then return msg end
  end
  error("缺少请求 " .. mode)
end

local function bounty(rank, id, name, amount)
  return { rank = rank, playerId = id, displayName = name, alive = amount ~= nil, currentBounty = amount }
end

local skinNames = {
  "前进梅丽号", "千里阳光号", "奥罗·杰克逊号", "莫比迪克号", "红色势力号",
  "黑珍珠号", "飞翔的荷兰人号", "安妮女王复仇号", "沉默玛丽号", "努力号",
}

local function check_mounts(s, tier, scale, mount, side, id)
  local columns = ({ 3, 4, 4, 5, 5, 6, 6 })[tier]
  local guns = ({ 3, 4, 8, 10, 10, 12, 18 })[tier]
  local tubes = tier < 5 and 1 or 2
  local torpedo = side == "bow"
  local visual = manifest.SHIP_VISUAL_SCALE
  local count = torpedo and tubes or guns
  local ship = { hullTier = tier, scale = scale, columns = columns, cannonCount = guns, torpedoCount = tubes }
  local pose = { position = s.snapshot.shipPosition, headingDeg = 0, voyageId = "v1" }
  local sign = side == "left" and -1 or 1
  local intent = { weapon = torpedo and "torpedo" or "cannon", target = { x = 50 + 20 * sign, y = 0, z = 50 } }
  local shot = assert(ballistics.project(ship, pose, intent, s.state.serverNow, id))
  s.runtime.hooks.onWeaponReceipt(s.runtime, { accepted = true, weapon = intent.weapon, salvo = shot.salvo })
  local view = s.main.combatHud:get_debug_snapshot().vfx
  assert.are.equal(count, view.activeProjectileCount)
  for i = 1, count do
    local point = assert(view.projectiles[id .. ":" .. i]).position
    local x = torpedo and (tubes + 1) / 2 - i or sign * math.abs(mount.x) * visual
    local y = torpedo and -0.5 or mount.y * visual + ((i - 1) // columns) * 0.5 * visual
    local z = torpedo and 0
      or mount.z * visual + ((columns - 1) / 2 - (i - 1) % columns) * 0.547 * visual
    assert.is_near(50 + x * scale, point.x, 1e-6, id)
    assert.is_near(y * scale, point.y, 1e-6, id)
    assert.is_near(50 + z * scale, point.z, 1e-6, id)
  end
  s:tick(0.25)
  local flying = s.main.combatHud:get_debug_snapshot().vfx.projectiles
  for i = 1, count do
    assert.are.same(ballistics.sample(shot.salvo, i, s.state.serverNow), flying[id .. ":" .. i].position)
  end
  s:tick(3)
  assert.are.equal(0, s.main.combatHud:get_debug_snapshot().vfx.activeProjectileCount)
  return count
end

describe("M3 客户端表现", function()
  it("入口按 77 组普通与十杀外观逐发对齐两舷炮和舰艏雷，离膛后回到同阶弹道", function()
    local s = scene.start()
    for _, streak in ipairs({ 9, 10 }) do
      local scale = streak == 10 and 1.5 ^ (1 / 3) or 1
      local modelScale = manifest.SHIP_VISUAL_SCALE * scale
      local groups, guns, tubes = 0, 0, 0
      for tier = 1, 7 do
        for skin = 0, 10 do
          local key = skin > 0 and string.format("skin_%02d", skin) or nil
          local name = skinNames[skin] or "战舰Lv" .. tier
          local combat = s.snapshot.combat
          combat.hullTier, combat.skin, combat.streak = tier, key, streak
          s:apply()
          local model = assert(s.hull:FindFirstChildWhichIsA("ModelUnit"))
          assert.are.equal(assert(prefabs[name]), model.SourceUri)
          assert.is_near(modelScale, model.ScaleFactor or 1, 1e-6)
          assert.are.equal(1, #s.hull:GetChildren())
          local mount = manifest.get_entry(key or "ship_lv" .. tier).calibration.muzzleOffset
          local id = table.concat({ streak, tier, skin }, "-")
          for _, side in ipairs({ "left", "right" }) do
            guns = guns + check_mounts(s, tier, scale, mount, side, id .. side)
          end
          tubes = tubes + check_mounts(s, tier, scale, mount, "bow", id .. "bow")
          groups = groups + 1
        end
      end
      assert.are.same({ 77, 1430, 110 }, { groups, guns, tubes })
    end
    s.runtime:stop()
    assert.are.equal(0, #s.hull:GetChildren())
  end)

  it("小房间前五接受阵亡与复活增量，收起后保留最新名次，旧包不能倒退", function()
    local s = scene.start()
    local request = last_request(s, "hud")
    local function sync(version, base, rows)
      deliver(s, {
        type = "stats_sync", requestId = request.requestId, mode = "hud", tabId = "bounty",
        selfPlayerId = "one", version = version, baseVersion = base, totalCount = 2, rows = rows,
      })
    end
    sync(1, nil, { bounty(1, "one", "海鸥", 12000), bounty(2, "two", "鲸", 60) })
    assert.are.equal("海鸥", node(s, "label_top5Name_1").Text)
    assert.are.equal("1.2 亿贝里", node(s, "label_top5Bounty_1").Text)
    assert.is_false(node(s, "panel_top5Row_3").Visible)
    sync(2, 1, { bounty(1, "two", "鲸", 60), bounty(2, "one", "海鸥") })
    assert.are.equal("鲸", node(s, "label_top5Name_1").Text)
    assert.are.equal("海鸥", node(s, "label_top5Name_2").Text)
    assert.are.equal("待复活", node(s, "label_top5Bounty_2").Text)
    node(s, "btn_toggleTop5").OnClicked:Fire()
    assert.is_false(node(s, "list_top5Rows").Visible)
    assert.are.equal(46, node(s, "panel_top5Bounty").Size.y)
    sync(5, 2, { bounty(1, "one", "海鸥", 200), bounty(2, "two", "鲸", 60) })
    local sent = #s.messages
    sync(5, nil, { bounty(1, "two", "鲸", 600), bounty(2, "one", "海鸥") })
    sync(5, 2, { bounty(1, "two", "鲸", 600) })
    sync(4, 2, { bounty(1, "one", "海鸥") })
    assert.are.equal(sent, #s.messages)
    node(s, "btn_toggleTop5").OnClicked:Fire()
    assert.is_true(node(s, "list_top5Rows").Visible)
    assert.are.equal(256, node(s, "panel_top5Bounty").Size.y)
    assert.are.equal("海鸥", node(s, "label_top5Name_1").Text)
    assert.are.equal("200 万贝里", node(s, "label_top5Bounty_1").Text)
    assert.are.equal("60 万贝里", node(s, "label_top5Bounty_2").Text)
    s.runtime:stop()
  end)

  it("实船跨四港和十六道门更新禁攻，单港配置仍按原边界判定", function()
    local s = scene.start()
    local cf = require("tests.support.ship_probe_fixture").cframe
    local function check(x, z, protected)
      s.hull:PivotTo(cf(x, 0, z, 0))
      s:tick(0.05)
      assert.are.equal(protected, s.main.combatHud.combatState:now().inHarbor, x .. "," .. z)
    end
    for _, center in ipairs({ { 0, 187.5 }, { 0, -187.5 }, { -187.5, 0 }, { 187.5, 0 } }) do
      check(center[1], center[2], true)
      check(50, 50, false)
    end
    local map = require("common.domain.sea_map").get_scene()
    assert.are.equal(16, #map.gates)
    for _, gate in ipairs(map.gates) do
      check((gate.a.x + gate.b.x) / 2, (gate.a.z + gate.b.z) / 2, true)
    end
    local view = require("client.rules.combat_view")
    local single = require("common.domain.scene_config").get_scene()
    assert.is_true(view.build({ shipPosition = { x = 187.5, z = 0 } }, 0, {}, single).inHarbor)
    assert.is_false(view.build({ shipPosition = { x = 0, z = 187.5 } }, 0, {}, single).inHarbor)
    s.runtime:stop()
  end)

  it("静态岛港退树后拖瞄穿过玩家和船体吸附岸面，超出高度窗口回落海面", function()
    local s = scene.start()
    s.island:Destroy()
    local player = s.services.Players.LocalPlayer
    local other = { Character = s.world:CreateUnit("EggyUnit", { Name = "对手" }) }
    function s.services.Players:GetPlayers()
      return { player, other }
    end
    local hull = s.world:CreateUnit("WorldUnit", { Name = constants.SHIP_UNIT_NAME_PREFIX .. "other" })
    local heights, readInstance = { 7, 1.2 }, false
    function s.services.PhysicsService:Raycast(origin, delta, params)
      if params.FilterType ~= s.env.Enums.RaycastFilterType.Exclude then return nil end
      local ignored = {}
      for _, unit in ipairs(params.FilterDescendantsInstances) do ignored[unit] = true end
      for _, unit in ipairs({ s.hull, hull, player.Character }) do
        if not ignored[unit] then
          return { Instance = unit, Position = s.env.Vector3.New(origin.x, 4, origin.z) }
        end
      end
      if other.Character and not ignored[other.Character] then
        return { Instance = other.Character, Position = s.env.Vector3.New(origin.x, 4, origin.z) }
      end
      local height
      for _, candidate in ipairs(heights or {}) do
        if origin.y >= candidate and origin.y + delta.y <= candidate
          and (not height or candidate > height) then
          height = candidate
        end
      end
      if not height then return nil end
      return setmetatable({ Position = s.env.Vector3.New(origin.x, height, origin.z) }, {
        __index = function(_, key)
          if key == "Instance" then
            readInstance = true
            error("静态命中不能读取实例")
          end
        end,
      })
    end
    local buttons = s.main.shipPresentation.get_weapon_buttons()
    local cannon = buttons.cannon
    local start = scene.screen_position(cannon)
    local function drag(id)
      cannon.OnTouchBegan:Fire({ TouchID = id, BeganPosition = start })
      cannon.OnTouchMoved:Fire({ TouchID = id, MovedPosition = s.env.Vector2.New(start.x + 50, start.y) })
    end
    local function target_y() return s.main.combatHud:get_debug_snapshot().preview.target.y end
    drag(1)
    assert.are.equal(1.2, target_y())
    s:tick(0.03)
    hull:Destroy()
    hull = s.world:CreateUnit("WorldUnit", { Name = constants.SHIP_UNIT_NAME_PREFIX .. "new" })
    s:tick(0.03)
    assert.are.equal(1.2, target_y())
    other.Character:Destroy()
    other.Character = s.world:CreateUnit("EggyUnit", { Name = "重生" })
    s:tick(0.03)
    assert.are.equal(1.2, target_y())
    local cancel = scene.screen_position(buttons.cancel)
    cannon.OnTouchMoved:Fire({ TouchID = 1, MovedPosition = cancel })
    cannon.OnTouchEnded:Fire({ TouchID = 1, EndedPosition = cancel })
    player.Character = {}
    drag(2)
    assert.are.equal(1.2, target_y())
    for _, sample in ipairs({ { 6, 6 }, { 6.1, 0 }, { -0.2, 0 }, { false, 0 } }) do
      heights = sample[1] and { sample[1] } or nil
      s:tick(0.03)
      assert.are.equal(sample[2], target_y())
    end
    heights = { 2.4 }
    s.services.Players.GetPlayers = function()
      local list = { player, other }
      return function(state, key)
        local index = key == "start" and 1 or key + 1
        local value = state[index]
        if not value then return nil end
        return index, value
      end, list, "start"
    end
    drag(3)
    s:tick(0.03)
    assert.are.equal(2.4, target_y(), "非空迭代器 state/key")
    player.Character = nil
    other.Character = nil
    heights = { 1.2 }
    for index, get_players in ipairs({
      function() return nil end,
      function() return {} end,
      function() return { player, other } end,
      function() return ipairs({ player, other }) end,
    }) do
      s.services.Players.GetPlayers = get_players
      drag(10 + index)
      s:tick(0.03)
      assert.are.equal(1.2, target_y(), "GetPlayers 变体 " .. index)
    end
    assert.is_false(readInstance)
    s.runtime:stop()
  end)

  it("拖瞄缺服务、RaycastParams 或 Raycast 时回落原海面落点且不抛错", function()
    local s = scene.start()
    local buttons = s.main.shipPresentation.get_weapon_buttons()
    local cannon = buttons.cannon
    local start = scene.screen_position(cannon)
    local function drag(id)
      cannon.OnTouchBegan:Fire({ TouchID = id, BeganPosition = start })
      cannon.OnTouchMoved:Fire({ TouchID = id, MovedPosition = s.env.Vector2.New(start.x + 50, start.y) })
      s:tick(0.03)
      return s.main.combatHud:get_debug_snapshot().preview.target.y
    end
    local players = s.services.Players
    local physics = s.services.PhysicsService
    s.state.groundHeight = 1.2
    for index, mutate in ipairs({
      function() s.services.Players = nil end,
      function() s.services.PhysicsService = nil end,
      function() s.env.RaycastParams = nil end,
      function() physics.Raycast = nil end,
    }) do
      s.services.Players = players
      s.services.PhysicsService = physics
      s.services.Players.GetPlayers = function() return ipairs({ players.LocalPlayer }) end
      s.env.RaycastParams = { New = function() return {} end }
      physics.Raycast = function(_, origin)
        return { Position = s.env.Vector3.New(origin.x, s.state.groundHeight, origin.z) }
      end
      mutate()
      assert.are.equal(0, drag(20 + index), "拖瞄降级 " .. index)
    end
    s.runtime:stop()
  end)

  it("#79/#129 首帧五入口采用 10104 牌匾、榜单用 16346 金书签、自瞄去套圈用 10008 且粗描边可读", function()
    local s = scene.start(1185, 889)
    for _, button in ipairs(node(s, "panel_topEntries"):GetChildren()) do
      assert.are.equal("official://image/10104", button.NormalImage, button.Name)
      local label = assert(button:FindFirstChild("label_" .. button.Name), button.Name)
      assert.is_true(label.OutlineEnabled, button.Name)
      assert.are.same({ 255, 248, 235, 255 }, label.TextColor, button.Name)
    end
    assert.are.equal("official://image/16346", node(s, "btn_toggleTop5").NormalImage)
    assert.is_true(node(s, "label_top5Title").OutlineEnabled)
    assert.are.equal("official://image/10008", node(s, "img_autoAimIcon").Image)
    assert.is_true(node(s, "label_autoAimState").OutlineEnabled)
    -- 左下自制假摇杆已停用（原生摇杆承载）
    assert.is_false(node(s, "panel_steerControl").Visible)
    assert.is_nil(s.screen:FindFirstChild("img_steerBase", true))
    s.runtime:stop()
  end)

  it("#79 统计模式避开系统日志，页签和活动按钮采用 11082 九宫格且浅底深字", function()
    local s = scene.start(1280, 720)
    node(s, "btn_entryStats").OnClicked:Fire()
    local live = node(s, "btn_statsModeRealtime")
    local history = node(s, "btn_statsModeHistory")
    assert.is_true(scene.screen_position(live).x - live.Size.x / 2 > 232)
    local gold, cyan = { 255, 210, 87, 255 }, { 122, 226, 255, 255 }
    assert.are.same(gold, live.ButtonNormalColor)
    assert.are.same(cyan, history.ButtonNormalColor)
    assert.are.equal("official://image/11082", live.NormalImage)
    assert.is_false(live.StretchAreaPercentEnabled)
    history.OnClicked:Fire()
    assert.are.same(cyan, live.ButtonNormalColor)
    assert.are.same(gold, history.ButtonNormalColor)
    node(s, "btn_statsClose").OnClicked:Fire()
    node(s, "btn_entryActivity").OnClicked:Fire()
    for _, name in ipairs({ "btn_statsModeRealtime", "btn_statsTab_1", "btn_statsClose",
        "btn_activityRefresh", "btn_activityClose", "btn_dailyShare", "btn_signInDay_2" }) do
      local btn = node(s, name)
      assert.are.equal("official://image/11082", btn.NormalImage, name)
      assert.are.same({ 42, 21, 9, 255 }, btn.ButtonTextColor, name)
    end
    local day = node(s, "btn_signInDay_2")
    assert.is_true(day.Disabled)
    assert.are.same({ 223, 199, 172, 255 }, day.ButtonDisableColor)
    s.runtime:stop()
  end)

  it("三档主屏显示精确进位，五入口通往已有三类商店与十款皮肤", function()
    for _, width in ipairs({ 1280, 1920, 2560 }) do
      local s = scene.start(width, width * 9 / 16)
      s.snapshot.combat.growth = { level = 1, balance = 10000, learned = {} }
      s.snapshot.entitlements = { diamondBalance = 10800 }
      s:apply()
      assert.are.equal("10,000 万贝里", node(s, "label_beriBalance").Text)
      assert.are.equal("10,800 钻石", node(s, "label_diamondBalance").Text)
      s.snapshot.combat.growth.balance = 100010000
      s:apply()
      assert.are.equal("1.0001 兆贝里", node(s, "label_beriBalance").Text)
      local toggle = node(s, "btn_toggleTop5")
      local center = scene.screen_position(toggle)
      toggle.OnClicked:Fire()
      assert.is_true(toggle:HitTest(center))
      toggle.OnClicked:Fire()
      assert.is_true(node(s, "list_top5Rows").Visible)
      local bar = node(s, "panel_topEntries")
      assert.are.equal(5, #bar:GetChildren())
      assert.is_false(node(s, "m0_sample_shop_panel").Visible)
      node(s, "btn_entryGoldShop").OnClicked:Fire()
      assert.is_true(node(s, "market_list").Visible)
      assert.matches("金豆商城", node(s, "market_title").Text)
      local reconcile = node(s, "market_reconcile")
      assert.is_true(reconcile.Parent.Visible and reconcile.TouchEnabled)
      reconcile.OnClicked:Fire()
      assert.are.equal(constants.MESSAGE_TYPES.SHOP_RECONCILE_REQUEST, s.messages[#s.messages].type)
      node(s, "market_close").OnClicked:Fire()
      node(s, "btn_entryAccessoryShop").OnClicked:Fire()
      assert.is_true(node(s, "m1_ammo_shop_panel").Visible)
      s.main.shopPanel:close_ammo_shop()
      node(s, "btn_entrySkinShop").OnClicked:Fire()
      assert.matches("战舰商城", node(s, "market_title").Text)
      local distinct = {}
      for page = 1, 2 do
        for i = 1, 5 do
          local uri = node(s, "market_icon_" .. i).Image
          assert.matches("^custom://[%w_-]+$", uri)
          assert.is_nil(distinct[uri])
          distinct[uri] = true
        end
        if page == 1 then node(s, "market_next").OnClicked:Fire() end
      end
      s.runtime:stop()
    end
  end)

  it("统计五榜九列固定本人真实名次，历史三榜默认最大赏格且保留负分，过期页回包无效", function()
    local s = scene.start()
    node(s, "btn_entryStats").OnClicked:Fire()
    local request = last_request(s, "realtime")
    assert.are.equal("bounty", request.tabId)
    assert.is_true(node(s, "mask_modalBackdrop").Visible)
    assert.is_true(node(s, "panel_statsModal").Visible)
    local rows = {}
    for i = 1, 100 do
      rows[i] = {
        rank = i, playerId = "p" .. i, displayName = "同名", level = 3, kills = 1, deaths = 3, netKills = -2,
        maxStreak = 1, earnedBounty = 10000, currentBounty = 20000 - i, alive = true,
      }
    end
    rows[1].playerId, rows[1].displayName = "production_ai_0001", "咸鱼船长"
    local msg = {
      type = "stats_sync", requestId = request.requestId, mode = "realtime", tabId = "bounty",
      selfPlayerId = "p2", version = 1, totalCount = 100, rows = rows,
    }
    deliver(s, msg)
    local list, pinned = node(s, "list_statsRows"), node(s, "panel_statsPinnedSelf")
    assert.are.equal("EUIListView", list.Kind)
    assert.are.equal(99, #list:GetChildren())
    assert.are.equal(node(s, "panel_statsModal"), pinned.Parent)
    assert.is_true(node(s, "img_statsSelfDivider").Visible)
    assert.are.equal(9, #pinned:GetChildren())
    assert.are.equal("2", node(s, "label_statsSelf_rank").Text)
    assert.are.equal("p2", node(s, "label_statsSelf_playerId").Text)
    assert.are.equal("咸鱼船长", node(s, "label_statsRow_1_playerId").Text)
    assert.are.equal("p3", node(s, "label_statsRow_2_playerId").Text)
    assert.are.equal("-2", node(s, "label_statsSelf_netKills").Text)
    assert.are.equal("10,000 万贝里", node(s, "label_statsSelf_earnedBounty").Text)
    assert.are.equal("3", node(s, "label_statsRow_2_rank").Text)
    assert.are.equal("100", node(s, "label_statsRow_99_rank").Text)
    for index, id in ipairs({ "bounty", "reward", "kills", "net_kills", "max_streak" }) do
      node(s, "btn_statsTab_" .. index).OnClicked:Fire()
      assert.are.equal(id, last_request(s, "realtime").tabId)
    end
    node(s, "btn_statsModeHistory").OnClicked:Fire()
    local query = last_request(s, "history")
    assert.are.equal("max_bounty", query.tabId)
    assert.is_false(node(s, "btn_statsTab_4").Visible)
    assert.is_false(node(s, "btn_statsTab_5").Visible)
    deliver(s, {
      type = "stats_sync", mode = "history", requestId = query.requestId, requestedTabId = query.tabId,
      selfPlayerId = "p2",
      entriesByBoard = { max_bounty = { { rank = 1, rank_key = "p2", value = 12000 } } },
    })
    deliver(s, msg)
    assert.is_true(node(s, "label_statsFallbackNotice").Visible)
    assert.are.equal("榜单数据同步约有 10 分钟延迟", node(s, "label_statsFallbackNotice").Text)
    assert.are.equal(0, #list:GetChildren())
    assert.are.equal("1.2 亿贝里", node(s, "label_statsSelf_value").Text)
    node(s, "btn_statsTab_2").OnClicked:Fire()
    local net = last_request(s, "history")
    assert.are.equal("net_kills", net.tabId)
    deliver(s, {
      type = "stats_sync", mode = "history", requestId = net.requestId, requestedTabId = net.tabId,
      selfPlayerId = "p2",
      entriesByBoard = { net_kills = { { rank = 1, rank_key = "p1", value = -3 } } },
    })
    assert.are.equal("榜单数据同步约有 10 分钟延迟", node(s, "label_statsFallbackNotice").Text)
    assert.is_false(node(s, "panel_statsPinnedSelf").Visible)
    assert.are.equal("-3", node(s, "label_statsRow_1_value").Text)
    node(s, "btn_statsTab_2").OnClicked:Fire()
    local retryNet = last_request(s, "history")
    deliver(s, {
      type = "stats_sync", mode = "history", requestId = retryNet.requestId, requestedTabId = retryNet.tabId,
      selfPlayerId = "p2",
      entriesByBoard = { net_kills = {} }, reason = "history_unavailable",
    })
    local notice = node(s, "label_statsFallbackNotice")
    assert.is_true(notice.Visible)
    assert.is_truthy(notice.Text:find("历史榜暂不可用", 1, true))
    assert.is_truthy(notice.Text:find("10 分钟", 1, true))
    node(s, "btn_statsTab_3").OnClicked:Fire()
    assert.are.equal("total_bounty", last_request(s, "history").tabId)
    node(s, "btn_statsModeRealtime").OnClicked:Fire()
    assert.is_true(node(s, "btn_statsTab_5").Visible)
    node(s, "btn_statsModeHistory").OnClicked:Fire()
    assert.are.equal("max_bounty", last_request(s, "history").tabId)
    node(s, "btn_statsClose").OnClicked:Fire()
    assert.are.equal("close", last_request(s, "close").mode)
    assert.is_false(node(s, "mask_modalBackdrop").Visible)
    assert.is_false(node(s, "panel_statsModal").Visible)
    s.runtime:stop()
  end)

  it("任务按服务端进度亮红点，签到单发，保留邀新已领与订阅、粉丝团待核实", function()
    local s = scene.start()
    node(s, "btn_entryActivity").OnClicked:Fire()
    assert.is_true(node(s, "panel_activityModal").Visible)
    assert.is_true(node(s, "mask_modalBackdrop").Visible)
    local function update(version, request, claimed, ready)
      deliver(s, {
        type = "activity_sync", version = version, requestId = request,
        state = {
          wallet = { diamonds = 5000, beri = 100 },
          signIn = { claimedDays = claimed and 3 or 2, claimedToday = claimed },
          dailyShare = { claimedToday = true, claimedCount = 3 },
          permanentTasks = { claimed = { like = true }, pendingVerification = { subscribe = true } },
          invite = { highestObservedCount = 1, claimedThresholds = { [1] = true } },
          fanClub = { claimedHighestLevel = 3, highestObservedLevel = 4 },
        },
        runtimeCtx = { shareStatsReady = ready, isInFanClub = true, fanClubLevel = 4 },
      })
    end
    update(1, last_request(s, "refresh").requestId, false, false)
    assert.are.equal("1", node(s, "label_activityBadge").Text)
    assert.is_true(node(s, "label_activityBadge").Visible)
    assert.is_true(node(s, "label_inviteSyncNotice").Visible)
    assert.is_true(node(s, "label_fanClubPendingNotice").Visible)
    assert.matches("待核实", node(s, "label_subscribeStatus").Text)
    assert.matches("已领取", node(s, "label_inviteStatus_1").Text)
    assert.matches("1,800 钻石", node(s, "label_skinGoalHint").Text)
    local before = #s.messages
    node(s, "btn_signInDay_2").OnClicked:Fire()
    node(s, "btn_signInDay_4").OnClicked:Fire()
    assert.are.equal(before, #s.messages)
    local third = node(s, "btn_signInDay_3")
    third.OnClicked:Fire()
    third.OnClicked:Fire()
    assert.are.equal(before + 1, #s.messages)
    assert.is_true(node(s, "label_activityBadge").Visible)
    update(2, last_request(s, "sign_in").requestId, true, true)
    update(1, nil, false, false)
    assert.is_false(node(s, "label_activityBadge").Visible)
    assert.is_false(node(s, "label_inviteSyncNotice").Visible)
    assert.matches("已领取", third.ButtonText)
    assert.is_true(third.Disabled)
    node(s, "btn_activityClose").OnClicked:Fire()
    assert.is_false(node(s, "panel_activityModal").Visible)
    assert.is_false(node(s, "mask_modalBackdrop").Visible)
    s.runtime:stop()
  end)

  it("同名击沉双广播每条四秒，重发去重，富文本隔离名字内的格式标记并在重连清空", function()
    local s = scene.start()
    local bar = node(s, "panel_marqueeBar")
    local text = node(s, "rtxt_marqueeBanner")
    assert.is_false(bar.Visible)
    local message = {
      type = "kill_broadcast",
      events = {
        {
          seq = 10, type = "shutdown", killerPlayerId = "one", victimPlayerId = "two",
          killerDisplayName = "浪#l", victimDisplayName = "浪#l", endedStreak = 6, frozenBounty = 12000,
        },
        { seq = 11, type = "streak", killerPlayerId = "one", killerDisplayName = "浪#l", streak = 10, multiplier = 10 },
      },
    }
    deliver(s, message)
    deliver(s, message)
    assert.is_true(bar.Visible)
    assert.matches("#f(c:4CE88A)浪＃l#l", text.Text, 1, true)
    assert.matches("#f(c:FF4D4F)浪＃l#l", text.Text, 1, true)
    assert.matches("#f(c:FFD257)1.2 亿贝里#l", text.Text, 1, true)
    s:tick(3.75)
    assert.matches("终结", text.Text)
    s:tick(0.25)
    assert.matches("已经超神", text.Text)
    s:tick(4)
    assert.is_false(bar.Visible)
    message.events[2].killerDisplayName = "重播改名"
    deliver(s, message)
    assert.is_false(bar.Visible)
    message.events[2].seq = 12
    deliver(s, message)
    assert.is_true(bar.Visible)
    assert.matches("重播改名", text.Text)
    s.snapshot.connectionEpoch = 2
    s:apply()
    assert.is_false(bar.Visible)
    deliver(s, message)
    assert.is_false(bar.Visible)
    s.runtime:stop()
  end)

  it("附近与本人船顶按榜序展示红字金边六称号，区分同名玩家，阵亡和离场立即回收", function()
    local s = scene.start()
    local own = {
      kind = "ship", id = "v1", hp = 500, position = s.snapshot.shipPosition,
      overhead = { playerId = "one", displayName = "海星", streak = 4, alive = true, leaderBoards = {} },
    }
    local other = {
      kind = "ship", id = "v2", hp = 400, position = { x = 60, y = 0, z = 50 }, tenKillScaled = true,
      overhead = {
        playerId = "two", displayName = "海星", streak = 10, alive = true, hasTerminator = true,
        leaderBoards = { "max_streak", "net_kills", "bounty", "reward", "kills" },
      },
    }
    local function update()
      s.runtime.hooks.onAreaChanged(s.runtime, { v1 = own, v2 = other })
    end
    local function find(name)
      for _, root in ipairs(s.state.sceneNodes) do
        if root.Name == name and not root._destroyed then return root end
      end
      error(name)
    end
    update()
    local a, b = find("panel_overhead_v1"), find("panel_overhead_v2")
    local name, titles = b:FindFirstChild("label_name_v2"), b:FindFirstChild("label_titles_v2")
    assert.are.equal("海星  ·  10 连杀", name.Text)
    assert.are.same({ 255, 66, 66, 255 }, name.TextColor)
    assert.are.equal("海贼王  赏金收割王  纵横四海  制霸七武海  超神  称号终结者", titles.Text)
    assert.are.equal(name.FontSize + 3, titles.FontSize)
    assert.is_true(titles.Position.y > name.Position.y)
    assert.is_true(titles.OutlineEnabled)
    assert.are.same({ 255, 43, 43, 255 }, titles.TextColor)
    assert.are.same({ 255, 213, 79, 255 }, titles.OutlineColor)
    assert.are.same({ 255, 255, 255, 255 }, a:FindFirstChild("label_name_v1").TextColor)
    assert.is_false(a:FindFirstChild("label_titles_v1").Visible)
    other.overhead = { playerId = "two", displayName = "海星", streak = 1, alive = true, leaderBoards = {} }
    other.position = { x = 58, y = 0, z = 51 }
    update()
    assert.is_false(titles.Visible)
    assert.are.equal(58, b.Position.x)
    other.hp = 0
    update()
    assert.is_true(b._destroyed)
    assert.is_false(name.Visible)
    s.runtime.hooks.onAreaChanged(s.runtime, {})
    assert.is_true(a._destroyed)
    s.runtime:stop()
  end)

  it("五格恒按实霰链爆燃排列，拒绝锁定切换，已购高亮与回执共享一次装填", function()
    local s = scene.start()
    local bar = node(s, "panel_ammoBar")
    local combat = s.snapshot.combat
    assert.are.equal(5, #bar:GetChildren())
    for i, label in ipairs({ "实心弹", "霰弹", "链弹", "爆破弹", "燃烧弹" }) do
      local button = node(s, "btn_ammoSlot_" .. i)
      assert.is_true(button.Parent == bar)
      assert.are.equal(label, button:FindFirstChild("label_ammoName_" .. i).Text)
      assert.are.equal(i ~= 2, button:FindFirstChild("img_ammoLock_" .. i).Visible)
      assert.matches("://", button:FindFirstChild("img_ammoIcon_" .. i).Image)
    end
    local solid, grape = node(s, "btn_ammoSlot_1"), node(s, "btn_ammoSlot_2")
    local solidRing, grapeRing = node(s, "img_ammoRing_1"), node(s, "img_ammoRing_2")
    -- 按钮本体保持纯白，避免 SE EUIButton 级联乘色把子图标与名称压黑
    assert.are.same({ 255, 255, 255, 255 }, solid.ButtonNormalColor)
    assert.are.same({ 255, 255, 255, 255 }, grape.ButtonNormalColor)
    local selected = grapeRing.Color
    local before = #s.messages
    solid.OnClicked:Fire()
    assert.are.equal(before, #s.messages)
    assert.are.same(selected, grapeRing.Color)
    combat.cooldowns.cannon = s.state.serverNow + 3
    combat.ownedAmmo = { 1, 2 }
    s:apply()
    local ring = node(s, "ring_cannonCD")
    assert.is_near(50, ring.Percent, 0.01)
    solid.OnClicked:Fire()
    local request = last_request(s, "select_ammo")
    assert.are.equal(2, request.ammoId)
    assert.are.same(selected, solidRing.Color)
    assert.are_not.same(selected, grapeRing.Color)
    assert.are.equal(1, combat.ammoId)
    s.runtime.hooks.onWeaponReceipt(s.runtime, {
      action = "select_ammo", accepted = false, operationId = request.operationId, reason = "ammo_locked", ammoId = 2,
    })
    assert.are.same(selected, grapeRing.Color)
    solid.OnClicked:Fire()
    combat.ammoId = 2
    s:apply()
    assert.are.same(selected, solidRing.Color)
    assert.is_near(50, ring.Percent, 0.01)
    s:tick(1)
    assert.is_near(100 / 3, ring.Percent, 0.01)
    assert.are.equal(100, node(s, "bar_hp").Percent)
    assert.matches("1 级", node(s, "label_levelXp").Text)
    s.runtime:stop()
  end)

  it("32 张发布回执按业务键落到五项选卡、十五件配件、十皮肤与两张活动图", function()
    local s = scene.start()
    local manifestImages = require("common.assets.custom_image_manifest")
    local count, seen = 0, {}
    local function check(name, key)
      local image = node(s, name).Image
      assert.matches("^custom://[%w_-]+$", image, name)
      assert.are.equal(manifestImages[key], image, key)
      assert.is_nil(seen[image], key)
      count, seen[image] = count + 1, true
    end
    node(s, "btn_entryActivity").OnClicked:Fire()
    check("img_task_sign_in_7d", "icon_activity_sign_in_7d")
    check("img_task_subscribe", "icon_activity_subscribe")
    node(s, "btn_activityClose").OnClicked:Fire()
    node(s, "btn_entryAccessoryShop").OnClicked:Fire()
    for _, group in ipairs(require("client.rules.ammo_shop").CATEGORIES) do
      node(s, "ammo_shop_tab_" .. group.key).OnClicked:Fire()
      for _, id in ipairs(group.ids) do
        local key = string.format("icon_accessory_%02d", id)
        if manifestImages[key] then check("ammo_shop_icon_" .. id, key) end
      end
    end
    s.main.shopPanel:close_ammo_shop()
    node(s, "btn_entrySkinShop").OnClicked:Fire()
    for i = 1, 10 do
      if i == 6 then node(s, "market_next").OnClicked:Fire() end
      check("market_icon_" .. ((i - 1) % 5 + 1), string.format("icon_goods_skin_%02d", i))
    end
    node(s, "market_close").OnClicked:Fire()
    for _, hand in ipairs({ { 28, 29, 30 }, { 31, 32 } }) do
      s.snapshot.combat.growth = { level = 7, experience = 0, skills = { 1, 10 }, choices = hand }
      s:apply()
      assert.is_true(node(s, "m1_skill_panel").Visible)
      for i, id in ipairs(hand) do check("m1_skill_icon_" .. i, "icon_skill_" .. id) end
    end
    assert.are.equal(32, count)
    s.runtime:stop()
  end)

  it("三档分辨率下右手弧形键位成立（开炮->鱼雷->自瞄共轴、损管/冲刺在左弧），去套圈且拖炮到取消区不发射", function()
    for _, w in ipairs({ 1280, 1920, 2560 }) do
      local s = scene.start(w, w * 9 / 16)
      local aim, cannon, torpedo = node(s, "btn_autoAimToggle"), node(s, "btn_fireCannon"), node(s, "btn_fireTorpedo")
      local sprint, repair, cancel = node(s, "btn_sprint"), node(s, "btn_damageControl"), node(s, "btn_取消瞄准")
      local center = scene.screen_position
      local buttons = s.main.shipPresentation.get_weapon_buttons()
      assert.is_true(cannon == buttons.cannon and torpedo == buttons.torpedo)
      -- 严格正圆与去套圈图标占比 >= 90%
      for _, btn in ipairs({ cannon, torpedo, aim, sprint, repair }) do
        assert.are.equal(btn.Size.x, btn.Size.y, btn.Name)
      end
      assert.is_true(node(s, "img_火炮").Size.x >= cannon.Size.x * 0.90)
      assert.is_true(node(s, "img_鱼雷").Size.x >= torpedo.Size.x * 0.90)
      assert.is_true(node(s, "img_冲刺图标").Size.x >= sprint.Size.x * 0.90)
      assert.is_true(node(s, "img_损管图标").Size.x >= repair.Size.x * 0.90)
      -- 右手弧形几何：开炮最大，鱼雷在开炮正上方，自瞄在鱼雷正上方，损管与冲刺在左弧
      assert.is_near(center(cannon).x, center(torpedo).x, 1.0)
      assert.is_true(center(torpedo).y - torpedo.Size.y / 2 > center(cannon).y + cannon.Size.y / 2)
      assert.is_near(center(torpedo).x, center(aim).x, 1.0)
      assert.is_true(center(aim).y - aim.Size.y / 2 > center(torpedo).y + torpedo.Size.y / 2)
      assert.is_true(center(sprint).x + sprint.Size.x / 2 < center(cannon).x - cannon.Size.x / 2)
      assert.is_true(center(repair).x + repair.Size.x / 2 < center(cannon).x - cannon.Size.x / 2)
      assert.is_true(center(repair).y - repair.Size.y / 2 > center(sprint).y + sprint.Size.y / 2)
      assert.matches("未解锁", node(s, "label_autoAimState").Text)
      local count = #s.messages
      cannon.OnTouchBegan:Fire({ TouchID = 3, BeganPosition = center(cannon) })
      assert.is_true(cancel.Visible)
      cannon.OnTouchEnded:Fire({ TouchID = 3, EndedPosition = center(cancel) })
      assert.are.equal(count, #s.messages)
      s.snapshot.entitlements = { autoAimOwned = true, autoAimEnabled = false }
      s:apply()
      assert.are.same({ 255, 255, 255, 255 }, aim.ButtonNormalColor)
      assert.are.same({ 43, 22, 11, 255 }, node(s, "img_btn_autoAimToggle_ring").Color)
      aim.OnClicked:Fire()
      local msg = s.messages[#s.messages]
      assert.are.equal(constants.MESSAGE_TYPES.AUTO_AIM_TOGGLE_REQUEST, msg.type)
      assert.is_true(msg.enabled)
      s.snapshot.entitlements.autoAimEnabled = true
      s:apply()
      assert.matches("开启", node(s, "label_autoAimState").Text)
      sprint.OnClicked:Fire()
      assert.are.equal("sprint", last_request(s, "sprint").action)
      s.snapshot.combat.cooldowns = { sprint = s.state.serverNow + 15, torpedo = s.state.serverNow + 5 }
      s:apply()
      assert.is_near(50, node(s, "ring_sprintCD").Percent, 0.01)
      assert.is_near(50, node(s, "ring_torpedoCD").Percent, 0.01)
      s.runtime:stop()
    end
  end)

  it("同步首包在启动栈内回送时，真实客户端立即从同一通道订阅一次赏格", function()
    local s = scene.start()
    local bus = require("tests.support.combat_runtime_fixture").start({
      combat = { scene = require("common.domain.scene_config").get_scene() },
    }, s.runtime.hooks)
    local first = bus.client.syncState.currentSnapshot
    local subscriptions = {}
    for _, msg in ipairs(bus.sent) do
      if msg.type == "stats_request" and msg.mode == "hud" then
        subscriptions[#subscriptions + 1] = { msg.entryId, msg.connectionEpoch }
      end
    end
    assert.are.same({ { first.entryId, first.connectionEpoch } }, subscriptions)
    bus.client:stop()
    s.runtime:stop()
  end)

  it("自测仅在 Studio 客户端主动注入，复测前五、弹位和弹窗后恢复主屏，重名报错", function()
    local path = "client/test/ui/m3_ui_playtest.lua"
    local run = { IsStudio = function() return false end }
    local isolated = { game = { GetService = function(_, name)
      assert.are.equal("RunService", name)
      return run
    end } }
    assert.is_nil((assert(loadfile(path, "t", isolated))()))
    run.IsStudio, run.IsClient = function() return true end, function() return false end
    assert.is_nil((assert(loadfile(path, "t", isolated))()))

    local s = scene.start()
    local probe = assert(loadfile(path, "t", s.env))
    local list = node(s, "list_top5Rows")
    assert.is_true(list.Visible)
    for _, visible in ipairs({ true, false }) do
      list.Visible = visible
      local result = probe()
      assert.matches("%[TEST:END%] m3_ui_hud .*failed=0$", result)
      assert.are.equal(visible, list.Visible)
      assert.is_false(node(s, "mask_modalBackdrop").Visible)
      assert.is_false(node(s, "panel_statsModal").Visible)
      assert.is_false(node(s, "panel_activityModal").Visible)
      assert.are.equal("refresh", last_request(s, "refresh").action)
      assert.are.equal("close", last_request(s, "close").mode)
    end
    for _, msg in ipairs(s.messages) do assert.are_not.equal("sign_in", msg.action) end
    local root = node(s, "panel_m3HudRoot")
    s.world:CreateUnit("EUILayout", { Parent = root, Name = "panel_ammoBar" })
    assert.matches("failed=[1-9]", probe())
    s.runtime:stop()
    assert.is_nil(s.screen:FindFirstChild("panel_m3HudRoot", true))
    assert.are.equal(0, s.remote.OnClientEvent:listener_count())
    assert.are.equal(0, s.services.RunService.Heartbeat:listener_count())
  end)

  it("重连只重订一次已打开的统计页，缺增量基线重请，同代迟到包不能抹掉失败提示", function()
    local s = scene.start()
    node(s, "btn_entryStats").OnClicked:Fire()
    node(s, "btn_statsTab_3").OnClicked:Fire()
    local before = last_request(s, "realtime")
    assert.are.equal("kills", before.tabId)
    s.snapshot.connectionEpoch = 2
    s:apply()
    local after = last_request(s, "realtime")
    assert.are.equal(2, after.connectionEpoch)
    assert.are.equal("kills", after.tabId)
    assert.are_not.equal(before.requestId, after.requestId)
    local count = #s.messages
    s:apply()
    assert.are.equal(count, #s.messages)
    deliver(s, {
      type = "stats_sync", mode = "realtime", requestId = after.requestId, tabId = "kills",
      selfPlayerId = "one", version = 5, baseVersion = 3, totalCount = 0, rows = {},
    })
    local retry = last_request(s, "realtime")
    assert.are_not.equal(after.requestId, retry.requestId)
    assert.are.equal("kills", retry.tabId)
    node(s, "btn_statsModeHistory").OnClicked:Fire()
    node(s, "btn_statsTab_2").OnClicked:Fire()
    s.snapshot.connectionEpoch = 3
    s:apply()
    local query = last_request(s, "history")
    assert.are.equal(3, query.connectionEpoch)
    assert.are.equal("net_kills", query.tabId)
    local msg = {
      type = "stats_sync", mode = "history", requestId = query.requestId, requestedTabId = query.tabId,
      selfPlayerId = "one",
      entriesByBoard = { net_kills = {} }, reason = "history_unavailable",
    }
    deliver(s, msg)
    msg.reason = nil
    deliver(s, msg)
    assert.matches("暂不可用", node(s, "label_statsFallbackNotice").Text)
    s.runtime:stop()
  end)

  it("活动推送与领取回执分别按版本和请求号核对，旧包不能解锁或清掉失败提示，重连清进度再查", function()
    local s = scene.start()
    node(s, "btn_entryActivity").OnClicked:Fire()
    local first = node(s, "btn_signInDay_1")
    local notice = node(s, "label_activityNotice")
    local function update(version, id, reason, diamonds)
      deliver(s, {
        type = "activity_sync", version = version, requestId = id, reason = reason,
        state = {
          wallet = { diamonds = diamonds or 6800, beri = 0 }, signIn = { claimedDays = 0, claimedToday = false },
          dailyShare = { claimedCount = 0, claimedToday = false },
          permanentTasks = { claimed = {}, pendingVerification = {} },
          invite = { highestObservedCount = 0, claimedThresholds = {} },
          fanClub = { claimedHighestLevel = 0, highestObservedLevel = 0 },
        },
        runtimeCtx = { shareStatsReady = true, isInFanClub = false, fanClubLevel = 0 },
      })
    end
    update(1, last_request(s, "refresh").requestId)
    assert.matches("已够", node(s, "label_skinGoalHint").Text)
    assert.is_true(first.TouchEnabled)
    first.OnClicked:Fire()
    local claim = last_request(s, "sign_in")
    update(2)
    update(3, "过期请求")
    assert.are.equal("领取中", first.ButtonText)
    assert.is_false(first.TouchEnabled)
    -- 同版回执只结束本次领取，不能把先到的推送余额改回去。
    update(2, claim.requestId, "retry", 0)
    assert.is_true(first.TouchEnabled)
    assert.matches("失败", notice.Text)
    assert.matches("已够", node(s, "label_skinGoalHint").Text)
    -- 同版主动推送也不能通过重新渲染擦掉领取失败提示。
    update(2, nil, nil, 100)
    assert.matches("失败", notice.Text)
    assert.matches("已够", node(s, "label_skinGoalHint").Text)
    update(1)
    assert.matches("失败", notice.Text)
    node(s, "btn_activityRefresh").OnClicked:Fire()
    update(2, last_request(s, "refresh").requestId)
    assert.are.equal("", notice.Text)
    first.OnClicked:Fire()
    local missing = last_request(s, "sign_in")
    node(s, "btn_activityClose").OnClicked:Fire()
    s:tick(2)
    node(s, "btn_entryActivity").OnClicked:Fire()
    local refresh = s.messages[#s.messages]
    assert.are.equal("refresh", refresh.action)
    update(3, missing.requestId)
    assert.is_false(first.TouchEnabled)
    update(4, refresh.requestId)
    assert.is_true(first.TouchEnabled)
    s.snapshot.connectionEpoch = 2
    s:apply()
    assert.are.equal(2, last_request(s, "refresh").connectionEpoch)
    assert.are.equal("同步中", first.ButtonText)
    assert.is_false(first.TouchEnabled)
    update(1)
    assert.is_true(first.TouchEnabled)
    s.runtime:stop()
  end)

  it("阵亡优先回到复活面板，三类商店开闭按死亡号通知，暂停最多走到最后一秒", function()
    for _, name in ipairs({ "btn_entryAccessoryShop", "btn_entryGoldShop", "btn_entrySkinShop" }) do
      local s = scene.start()
      local entry = name == "btn_entrySkinShop" and "btn_entryActivity" or "btn_entryStats"
      node(s, entry).OnClicked:Fire()
      local combat = s.snapshot.combat
      combat.growth = { level = 1, experience = 0, skills = { 1 }, choices = {} }
      s.snapshot.controllable = false
      combat.hp = 0
      combat.death = { id = "d1", reviveAt = s.state.serverNow + 3 }
      s:apply()
      assert.is_false(node(s, "panel_statsModal").Visible)
      assert.is_false(node(s, "panel_activityModal").Visible)
      assert.is_false(node(s, "mask_modalBackdrop").Visible)
      assert.is_true(node(s, "revival_root").Visible)
      node(s, name).OnClicked:Fire()
      s:tick(0.1)
      assert.is_false(node(s, "revival_root").Visible)
      local opened = last_request(s, "shop")
      assert.are.same({ true, "d1" }, { opened.open, opened.deathId })
      combat.death.paused = true
      s:apply()
      s:tick(4)
      if name == "btn_entryAccessoryShop" then
        s.main.shopPanel:close_ammo_shop()
      else
        node(s, "market_close").OnClicked:Fire()
      end
      s:tick(0)
      assert.is_true(node(s, "revival_root").Visible)
      assert.matches("剩 1 秒", node(s, "revival_timer").Text)
      assert.is_false(last_request(s, "shop").open)
      combat.death = { id = "d1", paused = false, reviveAt = s.state.serverNow + 1 }
      s:apply()
      s:tick(1)
      assert.matches("剩 0 秒", node(s, "revival_timer").Text)
      combat.death, combat.hp = nil, 500
      s:apply()
      assert.is_nil(s.screen:FindFirstChild("revival_root", true))
      s.runtime:stop()
    end
  end)

  it("待选、撞击、损管复用原技能操作，收起能继续战斗且损管环按服务时钟更新", function()
    local s = scene.start()
    local combat = s.snapshot.combat
    combat.growth = { level = 3, experience = 0, skills = { 1, 10 }, choices = { 2, 11, 23 } }
    combat.cooldowns.ram = s.state.serverNow + 5
    s:apply()
    node(s, "m1_skill_collapse_btn").OnClicked:Fire()
    local pending = node(s, "btn_pendingSkill")
    assert.is_true(pending.Visible)
    assert.are.equal("1", node(s, "label_pendingSkillCount").Text)
    assert.matches("冷却 5.0s", node(s, "label_ramStatus").Text)
    pending.OnClicked:Fire()
    assert.is_true(node(s, "m1_skill_panel").Visible)
    node(s, "m1_skill_collapse_btn").OnClicked:Fire()
    local repair = node(s, "btn_damageControl")
    assert.is_true(repair.TouchEnabled)
    repair.OnClicked:Fire()
    assert.are.equal("repair", last_request(s, "repair").action)
    combat.cooldowns.repair = s.state.serverNow + 6
    s:apply()
    local timer = node(s, "ring_damageControlCD")
    assert.is_true(timer.Visible)
    assert.is_false(repair.TouchEnabled)
    assert.are.equal("panel_actionCluster", repair.Parent.Name)
    assert.are.equal("panel_bottomCenter", pending.Parent.Name)
    s:tick(6)
    assert.is_false(timer.Visible)
    assert.matches("就绪", node(s, "label_ramStatus").Text)
    s.runtime:stop()
  end)

  it("原生摇杆区保留不可见占位且复用方向与死区，松手与阵亡回中，主屏重建只保留一组输入响应", function()
    local s = scene.start()
    local steerPanel = node(s, "panel_steerControl")
    assert.is_false(steerPanel.Visible)
    assert.is_nil(s.screen:FindFirstChild("img_steerKnob", true))
    assert.is_nil(s.screen:FindFirstChild("img_steerBase", true))
    local sea = s.main.combatHud.sea
    s.input.stick = s.env.Vector2.New(1, 0)
    s:tick(0.1)
    assert.is_true(sea.steerX > 0)
    s.input.stick = s.env.Vector2.New(0.001, 0)
    s:tick(0.1)
    assert.are.equal(0, sea.steerX)
    s.input.IsKeyDown = function(_, key) return key == s.env.Enums.KeyCode.W end
    s:tick(0.1)
    assert.is_true(sea.steerY > 0)
    s.snapshot.controllable = false
    s:apply()
    s:tick(0.1)
    assert.are.equal(0, sea.steerY)

    s.snapshot.controllable = true
    s:apply()
    s:tick(0)
    local old = node(s, "btn_entryStats")
    local oldRepair = node(s, "btn_damageControl")
    local count = s.input.InputBegan:listener_count()
    node(s, "panel_m3HudRoot"):Destroy()
    s:tick(0.1)
    assert.are.equal(0, old.OnClicked:listener_count())
    assert.are.equal(0, oldRepair.OnClicked:listener_count())
    assert.are.equal(1, node(s, "btn_damageControl").OnClicked:listener_count())
    assert.are.equal(count, s.input.InputBegan:listener_count())
    assert.is_not_nil(node(s, "btn_fireCannon"))
    local before = #s.messages
    node(s, "btn_entryStats").OnClicked:Fire()
    assert.are.equal(before + 1, #s.messages)
    assert.is_true(node(s, "panel_statsModal").Visible)
    s.runtime:stop()
    assert.are.equal(0, s.input.InputBegan:listener_count())
    assert.are.equal(0, #s.screen:GetChildren())
  end)

  it("同一连接重建主屏后只采纳新订阅的前五，迟到的旧基线不能抢占版本", function()
    local s = scene.start()
    local prior = last_request(s, "hud")
    node(s, "panel_m3HudRoot"):Destroy()
    s:tick(0.1)
    local current = last_request(s, "hud")
    local function baseline(request, version, name)
      deliver(s, {
        type = "stats_sync", mode = "hud", requestId = request.requestId, tabId = "bounty",
        selfPlayerId = "one", version = version, totalCount = 1, rows = { bounty(1, "one", name, 60) },
      })
    end
    baseline(prior, 8, "过期")
    assert.is_false(node(s, "panel_top5Row_1").Visible)
    baseline(current, 9, "新榜")
    assert.are.equal("新榜", node(s, "label_top5Name_1").Text)
    assert.are_not.equal(prior.requestId, current.requestId)
    s.runtime:stop()
  end)

  it("旧广播可分别省略展示名，私有字段被拒后仍接收同序的合法消息", function()
    local s = scene.start()
    local bar = node(s, "panel_marqueeBar")
    local text = node(s, "rtxt_marqueeBanner")
    local event = {
      seq = 1, type = "shutdown", killerPlayerId = "one", victimPlayerId = "two",
      endedStreak = 5, frozenBounty = 180, killerDisplayName = "海星",
    }
    local message = { type = "kill_broadcast", events = { event } }
    event.killerAccountKey = "private"
    deliver(s, message)
    assert.is_false(bar.Visible)
    event.killerAccountKey = nil
    deliver(s, message)
    assert.matches("#f(c:4CE88A)海星#l", text.Text, 1, true)
    assert.matches("#f(c:FF4D4F)two#l", text.Text, 1, true)
    s:tick(4)
    event.seq, event.killerDisplayName, event.victimDisplayName = 2, nil, "鲸"
    deliver(s, message)
    assert.matches("#f(c:4CE88A)one#l", text.Text, 1, true)
    assert.matches("#f(c:FF4D4F)鲸#l", text.Text, 1, true)
    s.runtime:stop()
  end)

  it("完整装配下宝箱光柱与漂流瓶水圈随区域同步、换批、阵亡复活与停机零孤儿回收", function()
    local s = scene.start()
    local function count_world(kind, prefix)
      local count = 0
      for _, child in ipairs(s.world:GetDescendants()) do
        if not child._destroyed and child.Kind == kind
          and (prefix == nil or (type(child.Name) == "string" and child.Name:sub(1, #prefix) == prefix)) then
          count = count + 1
        end
      end
      return count
    end
    local chest = {
      kind = "pickup", id = "c1", item = "chest", batch = 1,
      position = { x = 150, y = 1.2, z = 150 },
    }
    local bottle = {
      kind = "pickup", id = "b1", item = "bottle", batch = 1,
      position = { x = 175, y = 0, z = 75 },
    }
    s.runtime.syncState.area = { objects = { c1 = chest, b1 = bottle } }
    s.runtime.hooks.onAreaChanged(s.runtime, s.runtime.syncState.area.objects)

    assert.are.equal(2, #s.main.rewardPresenter:get_models())
    assert.are.equal(2, count_world("RenderUnit", "pickup_"))
    assert.are.equal(1, count_world("RenderUnit", "fx_宝箱光柱_"))
    assert.are.equal(1, count_world("RenderUnit", "fx_漂流瓶水圈_"))
    assert.are.equal(1, count_world("SkinUnit", "skin_漂流瓶水圈"))

    local chestBeacon = assert(s.world:FindFirstChild("fx_宝箱光柱_c1"))
    local bottleBeacon = assert(s.world:FindFirstChild("fx_漂流瓶水圈_b1"))
    assert.is_near(1.35, chestBeacon.Position.y, 1e-6)
    assert.is_near(0.20, bottleBeacon.Position.y, 1e-6)

    -- 位移同步不重建
    chest.position = { x = 152, y = 1.2, z = 148 }
    bottle.position = { x = 178, y = 0.4, z = 72 }
    s.runtime.hooks.onAreaChanged(s.runtime, s.runtime.syncState.area.objects)
    assert.are.equal(chestBeacon, s.world:FindFirstChild("fx_宝箱光柱_c1"))
    assert.are.equal(bottleBeacon, s.world:FindFirstChild("fx_漂流瓶水圈_b1"))
    assert.is_near(152, chestBeacon.Position.x, 1e-6)
    assert.is_near(178, bottleBeacon.Position.x, 1e-6)
    assert.is_near(0.20, bottleBeacon.Position.y, 1e-6)

    -- 换 batch 重建与击破移除
    local nextChest = {
      kind = "pickup", id = "c1", item = "chest", batch = 2,
      position = { x = 152, y = 1.2, z = 148 },
    }
    s.runtime.syncState.area.objects = { c1 = nextChest }
    s.runtime.hooks.onAreaChanged(s.runtime, s.runtime.syncState.area.objects)
    assert.is_true(chestBeacon._destroyed)
    assert.is_true(bottleBeacon._destroyed)
    assert.are.equal(1, count_world("RenderUnit", "fx_宝箱光柱_"))
    assert.are.equal(0, count_world("RenderUnit", "fx_漂流瓶水圈_"))
    assert.are.equal(0, count_world("SkinUnit", "skin_漂流瓶水圈"))

    -- 阵亡清零、复活重建
    s.snapshot.combat.hp = 0
    s.snapshot.combat.death = { id = "d-beacon", reviveAt = s.state.serverNow + 5 }
    s:apply()
    assert.are.equal(0, count_world("RenderUnit", "pickup_"))
    assert.are.equal(0, count_world("RenderUnit", "fx_宝箱光柱_"))

    s.snapshot.voyageId = "v2"
    s.snapshot.combat.hp = 500
    s.snapshot.combat.death = nil
    s:apply()
    assert.are.equal(1, count_world("RenderUnit", "pickup_"))
    assert.are.equal(1, count_world("RenderUnit", "fx_宝箱光柱_"))

    -- 停机彻底回收零孤儿
    s.runtime:stop()
    assert.are.equal(0, count_world("RenderUnit", "pickup_"))
    assert.are.equal(0, count_world("RenderUnit", "fx_宝箱光柱_"))
    assert.are.equal(0, count_world("RenderUnit", "fx_漂流瓶水圈_"))
    assert.are.equal(0, count_world("SkinUnit", "skin_漂流瓶水圈"))
  end)

  it("客户端启动壳层执行大气雾幂等兜底：缺失 LightingService 时安全跳过，有 LightingService 时补建定案 Fog", function()
    local skippedScene = scene.start()
    assert.is_table(skippedScene.main.seaFog)
    assert.are.equal("skipped", skippedScene.main.seaFog.status)
    skippedScene.runtime:stop()

    local c = scene.create()
    local lighting = scene.make_node("LightingService", { Name = "LightingService" })
    local sky = scene.make_node("Sky", { Name = "Sky", Parent = lighting, AffectedByFog = false })
    function sky:IsA(className)
      return className == "Sky" or className == "BaseSky" or className == "Unit"
    end
    c.services.LightingService = lighting
    local player = c.services.Players.LocalPlayer
    player.CharacterAdded = require("tests.support.ordered_signal")()
    player.CharacterRemoving = require("tests.support.ordered_signal")()
    player.Character = {}
    c.env.game.GenerateGUID = function() return "fog-test" end
    c.env.game.IsLoaded = function() return true end
    c.env.print = function() end
    local remote = {
      OnClientEvent = require("tests.support.ordered_signal")(),
      FireServer = function() end,
    }
    c.services.ReplicatedStorage = { FindFirstChild = function() return remote end }
    local main = assert(loadfile("client/main.lua", "t", c.env))()
    assert.are.equal("created", main.seaFog.status)
    assert.is_true(main.seaFog.fog.Enabled)
    assert.are.same({ 182, 212, 234, 255 }, main.seaFog.fog.AtmosphericColor)
    assert.is_near(150.0, main.seaFog.fog.AtmosphericStartDistance, 1e-6)
    assert.is_near(480.0, main.seaFog.fog.AtmosphericEndDistance, 1e-6)
    assert.is_true(sky.AffectedByFog)
    main.runtime:stop()
  end)
end)
