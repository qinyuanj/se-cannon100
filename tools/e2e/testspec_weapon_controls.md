# 双武器手势试玩规格与复跑记录

## 一、模块信息

| 字段 | 值 |
|---|---|
| 模块路径 | `client.host.weapon_controls` |
| 入口方法 | `client.main` 正常出船，`ship_presentation` 确认船、角色和操控权后调用 `weapon_controls.Init` |
| 挂载根节点 | `LocalPlayer.PlayerGui.EuiManager:GetRootNode()` |

按 [SE 试玩与实机验收](../../docs/playtest.md) 对齐绑定、代码差异和会话。正常出船后，在仓库根用 PowerShell 7 直接调用 `.exe` 传递多行 Lua。`$map` 可换成本图进程 ID。首次调用挂载[手势探针](m1_weapon_probe.lua)，再次调用读取计数。核对 `execution_mode=sync_eval`、`success=true`、`result_truncated=false` 和 `result`。

```powershell
$CLI = Join-Path $env:USERPROFILE '.eggitor/cli/editor-cli.exe'
$map = "百人海战大乱斗"
$pc = @('--editor-instance', $map, '--json')
$session = & $CLI @pc status | ConvertFrom-Json
function Read-WeaponProbe {
    & $CLI @pc exec --platform client --file tools/e2e/m1_weapon_probe.lua
}
Read-WeaponProbe
```

## 二、节点清单

### UI 层级树

```text
(root)
└── panel_武器 [Layout]
    ├── btn_火炮 [Button]
    │   ├── img_火炮 [Image]
    │   └── label_火炮 [TextLabel]
    ├── btn_鱼雷 [Button]
    │   ├── img_鱼雷 [Image]
    │   └── label_鱼雷 [TextLabel]
    └── btn_取消瞄准 [Button] ◇
```

### 节点属性表

| Name | 类型 | 父节点 Name | 初始可见性 | 说明 |
|---|---|---|---|---|
| `panel_武器` | Layout | (root) | true | 全屏容器，空白区域放行 |
| `btn_火炮` | Button | `panel_武器` | true | 右下主键，记录触点 |
| `img_火炮` | Image | `btn_火炮` | true | 6 磅炮 |
| `label_火炮` | TextLabel | `btn_火炮` | true | 火炮或瞄准距离百分比 |
| `btn_鱼雷` | Button | `panel_武器` | true | 火炮左侧，记录触点 |
| `img_鱼雷` | Image | `btn_鱼雷` | true | 咸鱼鱼雷 |
| `label_鱼雷` | TextLabel | `btn_鱼雷` | true | 鱼雷或瞄准距离百分比 |
| `btn_取消瞄准` | Button | `panel_武器` | false | ◇ 按住时出现，由原武器判定抬起位置 |

## 三、交互逻辑

出船前用 `StarterGui:GetCoreGuiEnabled` 分别记录 `JumpButton`、`RollButton`、`RushButton`、`LiftButton` 和 `Joystick`。武器面板建成后前四项应为关闭，摇杆和其余原生控件保持原值。核对火炮和取消区截图，确认没有原生动作按钮遮挡。失去操控、角色移除或面板销毁后逐项核对原值，其中至少一项在出船前已关闭。重建面板后再测一轮。

用回执中的 `cannon`、`torpedo`、`cancel` 中心定位。后缀 `_ui` 是 EUI 左下原点坐标，`_px` 是经 `ConvertUIToScreenPosition` 换算的设备左上原点坐标，可用于 `input touch`。以 `TOUCH` 实收的阶段、位置和 `id` 核对输入。每项开始和结束各读一次探针，比较计数增量。

| 触发方式 | 触发节点 | 中间态 | 结束态与断言 |
|---|---|---|---|
| 点击 | 火炮或鱼雷 | `active` 为对应武器，`aimMode=tap` | `intents` 加 1，`lastMode=tap`、`lastFraction=1`，方向与船头一致 |
| 长按 | 火炮 | 取消区 `Visible=true`，保留按住截图 | 另一触点先松仍有预览，原触点松开后取消区 `Visible=false` |
| 滑动 | 两种武器分别测 | `moved` 增加，短拖标签 `Text` 为距离百分比，保留拖动截图 | `intents` 仅加 1，核对末次镜头、`lastDir`、`lastFraction` 和 `operationId` |
| 滑动 | 拖入取消区 | `ButtonText=松手取消`，保留取消截图 | 区内松手 `cancelEnds` 加 1，`intents` 不增加。另测移出再松可正常提交 |
| 点击 | 商店空白处、其他弹窗 | 商店有 `SHOP` 记录，已按住的手势收起 | 松开原武器，`intents` 不增加 |
| 并发输入 | 触摸拖动期间按下、松开鼠标或取消另一输入 | 原触点保持 `aimMode=drag` | 先松移动，再松原触点，`intents` 仅加 1 |
| 自动触发 | 失焦、角色移除、控件销毁、换船或同船切换连接代次 | 预览清空，旧抬起无效 | 重建后重新注入，首次点按仅产生一个新编号 |

保持左侧摇杆或 WASD 航行，分别先松武器、先松移动。查看 `JOYSTICK`、`CONTROL` 和 `CLEAR` 的时序。单次手势内 `frames` 为预览心跳数，`joystick`、`wasd` 和 `moving` 分别为有效摇杆帧、按键帧和最近操船指令处于移动的帧数。核对 `seq` 的续发区间、`from`、`to` 和水平累计路程 `meters`，在空旷处复测。PC 键鼠、同一触点异地抬起、真实双触点分别记证。双触点需实测左侧非零摇杆与右侧拖动重叠的两种释放顺序。

### PC 复跑示例

以下坐标取自 1185×889 的游戏画面，EUI 尺寸为 1920×1441。复跑先用 `Read-WeaponProbe` 核对中心，按当前分辨率调整。按住、点按和异地松手用 `input touch`，连续拖动用客户端 `ScreenGui:SimulateSwipe`，后者传 `_ui` 坐标和秒数。截图用 `screenshot game`，按会话保留回执中的 PNG。逐项执行，每次有效松手都先核对下方双端回执再做下一项。

```powershell
& $CLI @pc input touch 1009 718 --phase began
try {
    Read-WeaponProbe
    & $CLI @pc screenshot game
} finally {
    & $CLI @pc input touch 1009 718 --phase ended
}
Read-WeaponProbe
```

点按鱼雷用 `& $CLI @pc input touch 875 741 --phase tap`，换回火炮中心可复跑火炮点按。近射时从火炮中心按下，向右偏 8 像素执行 `& $CLI @pc input touch 1017 718 --phase ended`。

```powershell
function Start-UiSwipe($from, $to, $seconds) {
    $gui = "game:GetService('Players').LocalPlayer.PlayerGui.ScreenGui"
    & $CLI @pc exec --platform client "${gui}:SimulateSwipe(Vector2.New($from), Vector2.New($to), $seconds) return 'started'"
}
Start-UiSwipe '1635,277' '1520,313' 5.4
```

`started` 只表示滑动已发起。看到火炮百分比时执行 `& $CLI @pc screenshot game`。等 `TOUCH` 出现 `phase=ended` 且回读 `active=none` 再开始下一项。用 `Start-UiSwipe '1418,240' '1531,539' 8` 把鱼雷拖入取消区，在「松手取消」出现时截图。用 `Start-UiSwipe '1635,277' '1495,638' 5.2` 穿过取消区再松手。

### 回执与收尾

在单人试玩中只读查询最近一笔新操作。双端编号应与本次 `INTENT` 的 `operationId` 一致。读到上笔编号或 `pending` 时继续回读，取消动作应保持原编号。

```powershell
& $CLI @pc exec --platform client "local s = require('client.main').runtime.syncStats return tostring(s.operationId) .. ' ' .. tostring(s.reason)"
$receipt = @'
local rt = require('server.main').runtime
local id = rt.syncStats.operationId
for _, session in pairs(rt.registry.sessionsByAccount) do
  local receipt = session.weaponReceipts and session.weaponReceipts[id]
  if receipt then return receipt.operationId .. ' ' .. tostring(receipt.reason) end
end
return 'pending'
'@
& $CLI @pc exec --platform server $receipt
```

结束前取 `RESULT`，按 `run`、`entry`、`voyage` 和操作编号对齐日志。面板销毁会自动停止监听，重建后重新执行 `Read-WeaponProbe`。

```powershell
& $CLI @pc exec --platform client "local p = require('client.main').weaponProbe return p and p.stop()"
& $CLI @pc log grep M1_A3 --max-matches 500 --play-session $session.play_session --log-path $session.log_file
& $CLI @pc log trace --play-session $session.play_session --log-path $session.log_file
```

## 四、关键常量

| 常量或比例 | 值 | 用途 |
|---|---|---|
| 满程拖距 | 屏宽的 7.8% 与屏高的 13% 中较小值 | 从按下点计算，超过后按满程 |
| `TAP_FRACTION` | 0.04 | 该比例以内按点按处理 |
| `CONTROL_INPUT_TIMEOUT_SECONDS` | 0.5 秒 | 心跳中断时撤销旧手势 |

## 五、设计意图

武器仅在原触点有效释放时提交。画面和后续落点预览可订阅 `shipPresentation.weaponPreview`，值为瞄准意图、带 `cancelled=true` 的武器或 `nil`。探针按 `weaponReleased` 统计本地意图，实际受理由服务端回执核验。

按下时记录输入来源。全局 `InputObject` 缺少 EUI 的 `TouchID`，触摸时按按钮收到的原触点事件跟踪手势。鼠标左键发起的手势另查丢键与左键取消。Esc、全局中断和弹窗接管均撤销瞄准。

### 首轮输入能力

首轮能力取证使用集成基线 `b0d153d` 的正常入口和临时重叠按钮。会话 `76e4028`，CLI 0.23.4，在线代码 69 项一致。设备 (982, 626) 对应 EUI (1401.8, 547.0)，异地结束 (807, 444) 对应 (1152.0, 806.9)。顶层吞触后仅该按钮收到 `TouchID=0` 的开始和结束。异地松手也会触发 `OnClicked`，下一次按下时 `EndedPosition` 仍可能沿用旧值。

左下触摸收到了 `JoystickStart/Move/End`，采样长度为 0。`input joystick 1 0` 返回 active，按钮回调内采样仍为 0。W 按住时按钮开始、先松 W 再松按钮两端均有记录。两次 `input touch --phase moved` 都返回 `INPUT_FAILED -32043`。

## 六、PC 整合实测

`39bd96f`，SE 会话 `e6a4060`。对照 `reentry-final/events_e6a4060.txt` 与同目录动作回执。以下 `op:n` 是客户端 `run` 下的操作编号后缀。同步探针占用 `op:1`，正常入口的有效释放各产生一个 `INTENT`，双端均查到 `weapon_unhandled`。#27 明确拒绝未接入裁定的意图，实弹和掉血由 #29 验收。

### 正式游戏控件

| 动作及输入 | 探针事件与回执（武器 `TOUCH` 均为 `id=0`） |
|---|---|
| `hold`、`tap`，`input touch` | [按住火炮](../../docs/m1-playtest/held.png)显示「拖至此处取消」。`138.966` 秒开始，`141.039` 秒清空预览并提交 `op:2`。点鱼雷、火炮分别为 `op:3`、`op:4`。三次均为 `tap`，船头方向 `(-1, 0)`，比例 1。 |
| `drag`，火炮滑动 | 收到 5 次 `moved`。`drag_3` 先读到 33%，`178.045` 秒 `PREVIEW` 比例 0.4860 对应[拖动截图 49%](../../docs/m1-playtest/drag.png)。`181.291` 秒松手，`op:5` 方向 `(-0.2959, -0.9552)`，比例 0.8042。 |
| `cancel`、`cross`，滑入与穿过取消区 | [鱼雷拖入取消区](../../docs/m1-playtest/cancel.png)显示「松手取消」。区内松手后从 `aimMode=cancel` 到 `CLEAR`，`cancelEnds` 从 0 到 1，`intents` 保持 4，双端仍是 `op:5`。火炮移出后恢复 `drag`，满程提交 `op:6`。 |
| `near`，火炮异地松手 | 横移 8 像素，`moved` 仍为 18。结束位置产生 `op:7`，`drag` 方向 `(-0.0002, 1)`，比例 0.0866。 |
| `shop`、`interrupt`，点商店及按 Esc | 商店空白处 `(120,165)` 与重试键 `(269,164)` 各有一条 `SHOP`。鱼雷按下后在商店松手，火炮按下后按 Esc 再松手，两次均清空预览，双端仍是 `op:7`。 |
| `weapon-first`，按住 W，火炮滑到 `(1585,321)`，1.8 秒 | 先松火炮，`CLEAR seq=54..68`，130 帧均在移动，累计 20.668 米。`op:8` 比例 0.4448，`seq=72` 时仍在移动，松 W 后服务端停船。 |
| `move-first`，按住 S，鱼雷滑到 `(1460,312)`，3.65 秒 | 先松 S，`CONTROL seq=88 moving=false` 时鱼雷仍在拖动。`CLEAR seq=78..88`，261 帧中移动 78 帧，累计 13.997 米。松鱼雷提交 `op:9`，比例 0.5624。 |
| `joystick`，单独滑动左摇杆 `(300,260) → (396,260)`，2.05 秒 | `JOYSTICK` 依次收到 `start/move/end`，长度最高 95.595。`seq=94` 在移动，`seq=103` 归零停船，服务端 Z 从 46.327 到 66.994，仍是 `op:9`。 |

`hold_8` 的临时只读查询误从公开会话视图读取 `weaponReceipts`，返回 `EXEC_LUA_ERROR`。`tap_1` 在下一次点按前从服务端补读到 `op:2`，与 `hold_7` 客户端回执一致。

### 临时注入与重建

- `interrupt_6` 在鱼雷按住时注入 0.5 秒心跳间隔，`cleared=true`，旧抬起未增加操作。
- `destroy_2` 销毁鱼雷控件时 `clearedImmediately=false`。`destroy_4` 回读时探针和预览均已清空，`destroy_5` 只见一个重建面板，旧抬起后仍为 `op:9`。重新挂探针后点火炮一次得到 `op:10`。
- `character_2` 调用角色钩子，四个原生动作键和摇杆均为开启。重建后四键关闭、摇杆开启，旧抬起无效，点鱼雷一次得到 `op:11`。
- `epoch` 在按住火炮时模拟断连并重请同步，同船代次从 2 到 3。旧抬起仍为 `op:11`。`replay` 用旧代次重发收到 0 条回执，用当前代次重放同号收到 1 条，回执版本 16，本人版本保持 18。重新挂探针后点火炮一次得到 `op:12`，本人版本升至 19。

### 覆盖边界

两种释放顺序实测的是 WASD 与 EUI 拖动重叠，预览期间 `joystick=0`。另在 `9cea965` 的会话 `b66963d` 复核共用触点。`left-ui` 先滑摇杆再按火炮，武器 `began=0`。`right-left` 先按鱼雷再滑摇杆，左侧移动被记为鱼雷的 `id=0` 拖动，摇杆长度为 0。

桌面锁屏，CUA 操作、真实窗口失焦和触屏双指两种释放顺序均未验。多触点乱序、鼠标丢键、其他弹窗接管、换船与原生键初始关闭的恢复见离线[手势用例](../../tests/unit/se_cannon100/weapon_gesture_test.lua)和[控件用例](../../tests/unit/se_cannon100/weapon_controls_test.lua)。
