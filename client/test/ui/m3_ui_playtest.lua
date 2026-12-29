-- 在主屏就绪后主动注入。只点开合与查询，截图标记交给外部试玩工具。
-- luacheck: read globals game
local run = game:GetService("RunService")
if not run:IsStudio() or not run:IsClient() then return end

local passed, failed = 0, 0
local player = game:GetService("Players").LocalPlayer
local screen = player.PlayerGui.EuiManager:GetRootNode()
local root = screen:FindFirstChild("panel_m3HudRoot")
print("[TEST:BEGIN] m3_ui_hud")

local function check(name, ok)
    if ok then
        passed = passed + 1
        print("[TEST:PASS] " .. name)
    else
        failed = failed + 1
        print("[TEST:FAIL] " .. name)
    end
end

local function verify_names(parent, seen)
    for _, child in ipairs(parent:GetChildren()) do
        local name = child.Name
        if seen[name] or name == "" then check("节点名称重复或为空 " .. name, false) end
        seen[name] = true
        verify_names(child, seen)
    end
end

local function node(name)
    return assert(root:FindFirstChild(name, true), name)
end

local function click(name)
    node(name).OnClicked:Fire(player)
end

local function check_hud()
    verify_names(root, { [root.Name] = true })
    check("五个入口", #node("panel_topEntries"):GetChildren() == 5)
    check("固定五个弹位", #node("panel_ammoBar"):GetChildren() == 5)
    for i, name in ipairs({ "实心弹", "霰弹", "链弹", "爆破弹", "燃烧弹" }) do
        local slot = node("btn_ammoSlot_" .. i)
        check("第" .. i .. "格" .. name, slot:FindFirstChild("label_ammoName_" .. i).Text == name)
    end
    local list = node("list_top5Rows")
    local expanded = list.Visible
    click("btn_toggleTop5")
    check("切换前五", list.Visible ~= expanded)
    click("btn_toggleTop5")
    check("恢复前五", list.Visible == expanded)
    print("[TEST:SCREENSHOT_REQUEST] m3_hud")
end

local function check_panels()
    local mask = node("mask_modalBackdrop")
    assert(not mask.Visible, "请先关闭弹窗")
    click("btn_entryStats")
    check("打开统计", mask.Visible and node("panel_statsModal").Visible)
    check("实时九列", #node("panel_statsHeader"):GetChildren() == 9)
    click("btn_statsModeHistory")
    check("历史三列", #node("panel_statsHeader"):GetChildren() == 3)
    click("btn_statsClose")
    check("关闭统计", not mask.Visible and not node("panel_statsModal").Visible)
    click("btn_entryActivity")
    check("打开活动", mask.Visible and node("panel_activityModal").Visible)
    check("七日签到", node("btn_signInDay_7").Visible)
    click("btn_activityClose")
    check("关闭活动", not mask.Visible and not node("panel_activityModal").Visible)
end

local function exercise()
    assert(root and root.Visible, "主屏尚未就绪")
    check_hud()
    check_panels()
end

local ok, reason = pcall(exercise)
if not ok then check(tostring(reason), false) end
local summary = string.format("[TEST:END] m3_ui_hud | passed=%d failed=%d", passed, failed)
print(summary)
return summary
