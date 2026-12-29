-- 通过 editor-cli exec --platform client 注入，仅读取当前 Studio 航次。
local MODEL_PART_MAX_LOCAL_DISTANCE = 8
local MIN_VISIBLE_OPACITY = 0.05
local GEOMETRY_EPSILON = 0.5

local function distance(a, b)
  return math.sqrt((a.x - b.x) ^ 2 + (a.y - b.y) ^ 2 + (a.z - b.z) ^ 2)
end

local function check_model(state, snapshot, stats)
  local manifest = require("common.assets.migrated_manifest")
  local tier = snapshot.combat and snapshot.combat.hullTier
  local entry = manifest.get_entry(tier and "ship_lv" .. tier or manifest.DEFAULT_SHIP_KEY)
  local adapter = state.appearanceAdapter
  local handle = assert(state.appearanceHandle, "appearance_handle_missing")
  local root = assert(handle.rootUnit, "appearance_root_missing")
  local ship = assert(state.shipUnit, "ship_missing")
  assert(adapter.id == "ship_preset:" .. entry.key and handle.adapterId == adapter.id, "appearance_adapter_mismatch")
  assert(entry.prefabUri and handle.presetUri == entry.prefabUri and adapter.presetUri == entry.prefabUri,
    "appearance_uri_mismatch")
  assert(handle.voyageId == snapshot.voyageId, "appearance_voyage_mismatch")
  assert(root.Parent == ship, "appearance_parent_mismatch")
  assert(ship.ModelVisible == false, "authoritative_hull_visible")

  local pivot = ship:GetPivot()
  local model = pivot:ToObjectSpace(root:GetPivot())
  local expected = handle.localPivot
  stats.pivotError = math.max(distance(model.Position, expected.Position),
    distance(model.LookVector, expected.LookVector), distance(model.RightVector, expected.RightVector))
  assert(stats.pivotError <= 0.01, "appearance_pivot_mismatch")

  stats.expected = entry.sourceBaseline.childCount
  local minX, maxX = math.huge, -math.huge
  local minY, maxY = math.huge, -math.huge
  local minZ, maxZ = math.huge, -math.huge
  for _, part in ipairs(root:GetDescendants()) do
    if part.RenderMeshId then
      stats.count = stats.count + 1
      assert(part.ModelVisible, "render_part_hidden:" .. part.Name)
      assert(part.ModelAlpha > MIN_VISIBLE_OPACITY, "render_part_transparent:" .. part.Name)
      stats.visible = stats.visible + 1
      local pos = pivot:ToObjectSpace(part:GetPivot()).Position
      stats.maxDistance = math.max(stats.maxDistance, math.sqrt(pos.x ^ 2 + pos.y ^ 2 + pos.z ^ 2))
      assert(stats.maxDistance <= MODEL_PART_MAX_LOCAL_DISTANCE, "render_part_out_of_bounds:" .. part.Name)
      minX, maxX = math.min(minX, pos.x), math.max(maxX, pos.x)
      minY, maxY = math.min(minY, pos.y), math.max(maxY, pos.y)
      minZ, maxZ = math.min(minZ, pos.z), math.max(maxZ, pos.z)
    end
  end
  assert(stats.count > 0 and stats.count == stats.expected, "render_part_count_mismatch")
  assert(maxX - minX >= 0.5 and maxY - minY >= 0.5 and maxZ - minZ >= 1, "render_layout_collapsed")
end

local function fits(node, bounds)
  local size, anchor, pos = node.Size, node.Anchor, node.Position
  local left = pos.x - anchor.x * size.x
  local bottom = pos.y - anchor.y * size.y
  return size.x > 0 and size.y > 0 and left >= -GEOMETRY_EPSILON and bottom >= -GEOMETRY_EPSILON
    and left + size.x <= bounds.x + GEOMETRY_EPSILON and bottom + size.y <= bounds.y + GEOMETRY_EPSILON
end

-- EUI 的 Color.a 按 0～255 回读，Opacity 按 0～1 回读。
local function visible_color(color)
  return color and color.a > 255 * MIN_VISIBLE_OPACITY
end

local function check_control(node, root, screen, kind, allowHiddenRoot)
  if not node then return "shop_control_missing" end
  if not node.Visible and not (kind == "root" and allowHiddenRoot) then return "shop_hidden" end
  if node.Opacity <= MIN_VISIBLE_OPACITY then return "shop_transparent" end
  if kind == "root" then
    if not fits(node, screen) then return "shop_root_outside" end
    if not visible_color(node.Color) then return "shop_transparent" end
    return
  end
  if not root or node.Parent ~= root then return "shop_detached" end
  if not fits(node, root.Size) then return "shop_outside" end
  local text = kind == "label" and node.Text or node.ButtonText
  if type(text) ~= "string" or not text:match("%S") then return "shop_empty_text" end
  if kind == "label" then
    if not visible_color(node.TextColor) then return "shop_text_transparent" end
  elseif not visible_color(node.ButtonTextColor) or not visible_color(node.ButtonNormalColor)
      or not visible_color(node.ButtonDisableColor) then
    return "shop_control_transparent"
  end
end

local function run_probe()
  if not game:GetService("RunService"):IsStudio() then return "M0_CLIENT ok=false err=not_studio" end
  local loaded, main = pcall(require, "client.main")
  if not loaded or not main.runtime then return "M0_CLIENT ok=false err=main_unavailable" end
  local runtime = main.runtime
  local sync = runtime.syncState or {}
  local snapshot = sync.currentSnapshot or {}
  local readiness = sync.readiness or {}
  local shipState = main.shipPresentation and main.shipPresentation.state or {}
  local shipUnit, handle = shipState.shipUnit, shipState.appearanceHandle
  local adapter = shipState.appearanceAdapter or {}
  local shop = main.shopPanel or {}
  local view, root = shop.viewState or {}, shop.rootNode
  local failures = {}
  local function fail(reason)
    failures[#failures + 1] = reason
  end

  if not runtime.remoteEvent then fail("remote_event_missing") end
  if sync.recoveryStatus ~= "ready" then fail("sync_not_ready") end
  if not snapshot.entryId or not snapshot.voyageId or snapshot.controllable ~= true then fail("snapshot_not_ready") end
  if readiness.scene ~= true or readiness.character ~= true or readiness.network ~= true then fail("world_not_ready") end
  if shipState.boundVoyageId ~= snapshot.voyageId then fail("ship_voyage_mismatch") end
  if shop.uiBuilt ~= true or view.hasShopSync ~= true or view.entryId ~= snapshot.entryId then fail("shop_not_ready") end

  local stats = { count = 0, expected = 0, visible = 0, maxDistance = 0 }
  local modelOK, reason = pcall(check_model, shipState, snapshot, stats)
  local renderIssue = modelOK and "none" or tostring(reason):gsub("%s+", "_")
  if not modelOK then fail(renderIssue) end

  local manager = game:GetService("Players").LocalPlayer.PlayerGui.EuiManager
  local screen = manager:GetDeviceResolution()
  if not root or not root.Parent or root.Parent ~= manager:GetRootNode() then fail("shop_root_detached") end
  local children = root and root:GetChildren() or {}
  local childCount, visibleChildren = #children, 0
  for _, child in ipairs(children) do
    if child.Visible then visibleChildren = visibleChildren + 1 end
  end
  local widgets = shop.itemWidgets or {}
  local autoAim, diamond = widgets.auto_aim or {}, widgets.diamond_100 or {}
  local controls = {
    { "root", root, "root" },
    { "header", shop.headerLabel, "label" },
    { "status", shop.statusLabel, "label" },
    { "retry", shop.retryButton, "button" },
    { "reconcile", shop.reconcileButton, "button" },
    { "autoAimLabel", autoAim.label, "label" },
    { "autoAimBuy", autoAim.buyButton, "button" },
    { "autoAimToggle", autoAim.toggleButton, "button" },
    { "diamondLabel", diamond.label, "label" },
    { "diamondBuy", diamond.buyButton, "button" },
  }
  if childCount < #controls - 1 then fail("shop_children_missing") end
  -- #78 M3 主屏接管商城入口后，同步就绪的旧样品商店根默认收起，此时要求 M3 主屏已构建且可见。
  local hud = main.combatHud
  local m3HudReady = type(shop.onShopChanged) == "function"
    and type(hud) == "table" and hud.uiBuilt == true
    and hud.rootNode ~= nil and hud.rootNode.Name == "panel_m3HudRoot"
    and hud.rootNode.Visible == true
  local validControls = 0
  for _, control in ipairs(controls) do
    local issue = check_control(control[2], root, screen, control[3], m3HudReady)
    if issue then
      fail(issue .. ":" .. control[1])
    else
      validControls = validControls + 1
    end
  end
  local ok = #failures == 0
  local errorText = ok and "none" or table.concat(failures, ",")
  local lines = {
    string.format(
      "M0_CLIENT ok=%s remoteEvent=%s syncStatus=%s syncEntry=%s syncVoyage=%s snapProgress=%d snapControllable=%s scene=%s character=%s network=%s shipBoundVoyage=%s shipUnit=%s shipControllable=%s shopUiBuilt=%s shopRoot=%s shopChildren=%d shopVisible=%d shopEntry=%s shopRecovery=%s shopDiamond=%d appearance=%s appearanceHandle=%s appearanceRoot=%s hullVisible=%s renderParts=%d/%d renderVisible=%d renderMaxLocal=%.3f appearancePivotError=%s renderIssue=%s shopScreen=%.0fx%.0f shopValid=%d/%d err=%s",
      tostring(ok),
      tostring(runtime.remoteEvent ~= nil),
      tostring(sync.recoveryStatus),
      tostring(snapshot.entryId),
      tostring(snapshot.voyageId),
      tonumber(snapshot.confirmedProgress) or 0,
      tostring(snapshot.controllable == true),
      tostring(readiness.scene == true),
      tostring(readiness.character == true),
      tostring(readiness.network == true),
      tostring(shipState.boundVoyageId),
      tostring(shipState.shipUnit ~= nil),
      tostring(shipState.controllable == true),
      tostring(shop ~= nil and shop.uiBuilt == true),
      tostring(root ~= nil),
      childCount,
      visibleChildren,
      tostring(view.entryId),
      tostring(view.recoveryStatus),
      tonumber(view.diamondBalance) or 0,
      tostring(adapter.id),
      tostring(handle ~= nil),
      tostring(handle and handle.rootUnit ~= nil or false),
      tostring(shipUnit and shipUnit.ModelVisible == true),
      stats.count, stats.expected, stats.visible, stats.maxDistance,
      stats.pivotError and string.format("%.5f", stats.pivotError) or "unreadable",
      renderIssue,
      screen.x, screen.y,
      validControls, #controls,
      errorText
    ),
    "M0_CLIENT_HEADER text=" .. tostring(shop and shop.headerLabel and shop.headerLabel.Text),
    "M0_CLIENT_STATUS text=" .. tostring(shop and shop.statusLabel and shop.statusLabel.Text),
  }
  lines[#lines + 1] = "M0_CLIENT_AUTOAIM label=" .. tostring(autoAim.label and autoAim.label.Text)
    .. " buyDisabled=" .. tostring(autoAim.buyButton and autoAim.buyButton.Disabled == true)
    .. " toggle=" .. tostring(autoAim.toggleButton and autoAim.toggleButton.ButtonText)
  lines[#lines + 1] = "M0_CLIENT_DIAMOND label=" .. tostring(diamond.label and diamond.label.Text)
    .. " buyDisabled=" .. tostring(diamond.buyButton and diamond.buyButton.Disabled == true)
  return table.concat(lines, "\n")
end

local okProbe, result = pcall(run_probe)
if not okProbe then
  return "M0_CLIENT ok=false err=probe_error:" .. tostring(result):gsub("%s+", "_")
end
return result
