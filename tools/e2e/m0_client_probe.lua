-- M0 客户端实机只读探针：经 editor-cli exec --platform client 注入，单次调用返回当前运行态快照。
-- 仅读取 client.main 暴露的运行时对象，不写入状态，不依赖跨次调用保留的全局表。
local okRun, runService = pcall(function()
  return game:GetService("RunService")
end)
local isStudio = okRun and runService ~= nil
  and type(runService.IsStudio) == "function"
  and runService:IsStudio() == true
if not isStudio then
  return "M0_CLIENT ok=false err=not_studio"
end

local okMain, main = pcall(require, "client.main")
if not okMain or type(main) ~= "table" or type(main.runtime) ~= "table" then
  return "M0_CLIENT ok=false err=main_unavailable"
end

local runtime = main.runtime
local sync = runtime.syncState or {}
local snapshot = sync.currentSnapshot or {}
local readiness = sync.readiness or {}
local shipState = type(main.shipPresentation) == "table" and main.shipPresentation.state or {}
local shop = main.shopPanel
local view = type(shop) == "table" and shop.viewState or {}
local root = type(shop) == "table" and shop.rootNode or nil

local childCount = 0
local visibleChildren = 0
if root then
  local okChildren, children = pcall(function()
    return root:GetChildren()
  end)
  if okChildren and children then
    childCount = #children
    for index = 1, childCount do
      local okVis, visible = pcall(function()
        return children[index].Visible
      end)
      if okVis and visible == true then
        visibleChildren = visibleChildren + 1
      end
    end
  end
end

local ok = runtime.remoteEvent ~= nil
  and sync.recoveryStatus == "ready"
  and snapshot.entryId ~= nil
  and snapshot.voyageId ~= nil
  and snapshot.controllable == true
  and readiness.scene == true
  and readiness.character == true
  and readiness.network == true
  and shipState.shipUnit ~= nil
  and shipState.boundVoyageId == snapshot.voyageId
  and shop ~= nil
  and shop.uiBuilt == true
  and root ~= nil
  and childCount >= 9
  and view.hasShopSync == true
  and view.entryId == snapshot.entryId

local lines = {
  string.format(
    "M0_CLIENT ok=%s remoteEvent=%s syncStatus=%s syncEntry=%s syncVoyage=%s snapProgress=%d snapControllable=%s scene=%s character=%s network=%s shipBoundVoyage=%s shipUnit=%s shipControllable=%s shopUiBuilt=%s shopRoot=%s shopChildren=%d shopVisible=%d shopEntry=%s shopRecovery=%s shopDiamond=%d",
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
    tonumber(view.diamondBalance) or 0
  ),
  "M0_CLIENT_HEADER text=" .. tostring(shop and shop.headerLabel and shop.headerLabel.Text),
  "M0_CLIENT_STATUS text=" .. tostring(shop and shop.statusLabel and shop.statusLabel.Text),
}
local widgets = type(shop) == "table" and shop.itemWidgets or {}
local autoAim = widgets["auto_aim"] or {}
local diamond = widgets["diamond_100"] or {}
lines[#lines + 1] = "M0_CLIENT_AUTOAIM label=" .. tostring(autoAim.label and autoAim.label.Text)
  .. " buyDisabled=" .. tostring(autoAim.buyButton and autoAim.buyButton.Disabled == true)
  .. " toggle=" .. tostring(autoAim.toggleButton and autoAim.toggleButton.ButtonText)
lines[#lines + 1] = "M0_CLIENT_DIAMOND label=" .. tostring(diamond.label and diamond.label.Text)
  .. " buyDisabled=" .. tostring(diamond.buyButton and diamond.buyButton.Disabled == true)
return table.concat(lines, "\n")
