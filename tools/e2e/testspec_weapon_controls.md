# 双武器手势试玩规格与复跑记录

## 一、模块信息

| 字段 | 值 |
|---|---|
| 模块路径 | `client.host.weapon_controls` |
| 入口方法 | `client.main` 正常出船，`ship_presentation` 确认船、角色和操控权后调用 `weapon_controls.Init` |
| 挂载根节点 | `LocalPlayer.PlayerGui.EuiManager:GetRootNode()` |

按 [SE 试玩与实机验收](../../docs/playtest.md) 对齐《百人海战大乱斗》的绑定、代码差异和会话。等正常入口可操船后，在仓库根执行。首次注入只挂监听，再次执行同一命令读取计数。回执检查 `execution_mode=sync_eval`、`success=true` 和 `result`，同时按会话核对日志。

```powershell
$map = "百人海战大乱斗"
$session = editor-cli --editor-instance $map --json status | ConvertFrom-Json
editor-cli --editor-instance $map --json exec --platform client --file tools/e2e/m1_weapon_probe.lua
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

用回执中的 `cannon`、`torpedo`、`cancel` 中心定位。后缀 `_ui` 是 EUI 左下原点坐标，`_px` 是经 `ConvertUIToScreenPosition` 换算的设备左上原点坐标，可用于 `editor-cli input touch`。以 `TOUCH` 实收的阶段、位置和 `id` 核对输入。每项开始和结束各读一次探针，比较计数增量。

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

截图在每个中间态单独采集，按会话保存。结束前读取 `RESULT` 与同轮日志，按 `run`、`entry`、`voyage`、`operationId` 对齐。界面销毁自动撤销探针监听。

```powershell
editor-cli --editor-instance $map --json exec --platform client "return require('client.main').weaponProbe.stop()"
editor-cli --editor-instance $map log grep M1_A3 --play-session $session.play_session --log-path $session.log_file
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

首轮能力取证使用集成基线 `b0d153d` 的正常入口和临时重叠按钮。会话 `76e4028`，CLI 0.23.4，在线代码 69 项一致。设备 (982, 626) 对应 EUI (1401.8, 547.0)，异地结束 (807, 444) 对应 (1152.0, 806.9)。顶层吞触后仅该按钮收到 `TouchID=0` 的开始和结束。异地松手也会触发 `OnClicked`，下一次按下时 `EndedPosition` 仍可能沿用旧值。

左下触摸收到了 `JoystickStart/Move/End`，采样长度为 0。`input joystick 1 0` 返回 active，按钮回调内采样仍为 0。W 按住时按钮开始、先松 W 再松按钮两端均有记录。两次 `input touch --phase moved` 都返回 `INPUT_FAILED -32043`。本轮覆盖 PC 单触点与键盘叠加。正式控件的拖动、失焦、截图、真实双触点及 `ScreenGui:SimulateSwipe`、`TakeScreenshot` 留待集成实测。
