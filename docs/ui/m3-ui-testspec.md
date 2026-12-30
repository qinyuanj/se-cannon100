# Testspec：m3_ui_hud

## 一、模块信息

| 字段 | 值 |
|------|-----|
| 模块路径 | `client.rules.m3.hud_layout` / `client.rules.m3.stats_panel_view` / `client.rules.m3.activity_panel_view` / `client.rules.m3.broadcast_banner_view`（由 M3-INT2 宿主视图层统一装配，由 M3-E1 集中集成试玩验收） |
| 入口方法 | `M.Init()` — 显式初始化主屏 HUD 与统计/活动弹窗节点树 |
| 挂载根节点 | `euiManager:GetRootNode()` |

## 二、节点清单

### UI 层级树

```text
(root)
└── panel_m3HudRoot [Layout]  全屏
    ├── panel_top5Bounty [Layout]  左上角
    │   ├── btn_toggleTop5 [Button]  贴顶
    │   │   └── label_top5Title [TextLabel]  左侧
    │   └── list_top5Rows [ListView]  靠下
    │       ├── panel_top5Row_{i} [Layout]  居中
    │       └── ... 共5个, 纵向排列
    ├── panel_topEntries [Layout]  贴顶水平居中
    │   ├── btn_entryStats [Button]  左侧
    │   ├── btn_entryActivity [Button]  左侧
    │   │   └── label_activityBadge [TextLabel]  右上角 ◇
    │   ├── btn_entryGoldShop [Button]  居中
    │   ├── btn_entryAccessoryShop [Button]  右侧
    │   └── btn_entrySkinShop [Button]  右侧
    ├── panel_currencyBar [Layout]  右上角
    │   ├── label_beriBalance [TextLabel]  左侧
    │   └── label_diamondBalance [TextLabel]  右侧
    ├── panel_marqueeBar [Layout]  贴顶水平居中 ◇
    │   └── rtxt_marqueeBanner [RichTextLabel]  居中
    ├── panel_steerControl [Layout]  左下角
    │   ├── img_steerBase [Image]  居中
    │   └── img_steerKnob [Image]  居中
    ├── panel_bottomCenter [Layout]  贴底水平居中
    │   ├── bar_hp [LoadingBar]  左上角
    │   │   └── label_hp [TextLabel]  居中
    │   ├── btn_pendingSkill [Button]  右上角 ◇
    │   │   └── label_pendingSkillCount [TextLabel]  右侧
    │   ├── bar_xp [LoadingBar]  居中
    │   │   └── label_levelXp [TextLabel]  居中
    │   └── panel_ammoBar [Layout]  贴底
    │       ├── btn_ammoSlot_{i} [Button]  居中
    │       │   ├── img_ammoIcon_{i} [Image]  居中
    │       │   ├── img_ammoLock_{i} [Image]  居中覆盖 ◇
    │       │   └── label_ammoName_{i} [TextLabel]  贴底
    │       └── ... 共5个, 固定顺序实心弹/霰弹/链弹/爆破弹/燃烧弹水平排列
    ├── panel_actionCluster [Layout]  右下角（右手拇指弧形键位）
    │   ├── panel_ramStatus [Layout]  左上角（只读被动撞击徽章，非按钮）
    │   │   └── label_ramStatus [TextLabel]  居中
    │   ├── btn_damageControl [Button]  左弧上方（严格正圆）
    │   │   └── ring_damageControlCD [ProgressTimer]  居中覆盖 ◇
    │   ├── btn_sprint [Button]  左弧下方（严格正圆）
    │   │   └── ring_sprintCD [ProgressTimer]  居中覆盖 ◇
    │   ├── btn_autoAimToggle [Button]  右列顶端（严格正圆，位于鱼雷正上方）
    │   │   └── label_autoAimState [TextLabel]  底部
    │   ├── btn_fireTorpedo [Button]  右列中部（严格正圆，位于开炮正上方）
    │   │   └── ring_torpedoCD [ProgressTimer]  居中覆盖 ◇
    │   └── btn_fireCannon [Button]  右下最大主键（严格正圆）
    │       └── ring_cannonCD [ProgressTimer]  居中覆盖 ◇
    ├── mask_modalBackdrop [Image]  全屏 ◇
    ├── panel_statsModal [Layout]  居中 ◇
    │   ├── btn_statsClose [Button]  右上角
    │   ├── btn_statsModeRealtime [Button]  左上角
    │   ├── btn_statsModeHistory [Button]  左上角
    │   ├── panel_statsTabs [Layout]  贴顶
    │   │   ├── btn_statsTab_{i} [Button]  居中
    │   │   └── ... 实时模式共5个, 历史模式共4个, 水平排列
    │   ├── label_statsFallbackNotice [TextLabel]  贴顶 ◇
    │   ├── list_statsRows [ListView]  居中
    │   ├── img_statsSelfDivider [Image]  靠下 ◇
    │   └── panel_statsPinnedSelf [Layout]  贴底 ◇
    └── panel_activityModal [Layout]  居中 ◇
        ├── btn_activityClose [Button]  右上角
        ├── panel_signIn7d [Layout]  贴顶
        │   ├── btn_signInDay_{i} [Button]  居中
        │   └── ... 共7个, 水平排列
        ├── btn_dailyShare [Button]  左侧
        ├── panel_taskLike [Layout]  左侧
        ├── panel_taskFavorite [Layout]  居中
        ├── panel_taskSubscribe [Layout]  右侧
        │   └── label_subscribeStatus [TextLabel]  右上角
        ├── panel_inviteSection [Layout]  靠下
        │   ├── label_inviteSyncNotice [TextLabel]  贴顶 ◇
        │   ├── panel_inviteTier_{i} [Layout]  居中
        │   └── ... 共5个, 对应1/3/5/10/20人档位水平排列
        ├── panel_fanClubReward [Layout]  贴底
        │   └── label_fanClubPendingNotice [TextLabel]  右侧 ◇
        └── label_skinGoalHint [TextLabel]  贴底
```

> ◇ = 初始隐藏 (Visible=false)

### 节点属性表

| Name | 类型 | 父节点 Name | 初始可见性 | 说明 |
|------|------|-------------|-----------|------|
| `panel_m3HudRoot` | Layout | (root) | true | M3 主屏与弹窗统一根节点，按当前分辨率等比缩放 |
| `panel_top5Bounty` | Layout | `panel_m3HudRoot` | true | 左上可收起实时赏格前五容器 |
| `btn_toggleTop5` | Button | `panel_top5Bounty` | true | 展开/收起赏格前五切换条 |
| `label_top5Title` | TextLabel | `btn_toggleTop5` | true | 赏格前五标题与折叠指示文本 |
| `list_top5Rows` | ListView | `panel_top5Bounty` | true | 前五名赏格列表，收起态隐藏 |
| `panel_top5Row_{i}` | Layout | `list_top5Rows` | true | 第 1～5 名赏格行，阵亡者赏格显「待复活」 |
| `panel_topEntries` | Layout | `panel_m3HudRoot` | true | 顶部五功能入口容器 |
| `btn_entryStats` | Button | `panel_topEntries` | true | 打开数据统计面板入口 |
| `btn_entryActivity` | Button | `panel_topEntries` | true | 打开免费活动任务面板入口 |
| `label_activityBadge` | TextLabel | `btn_entryActivity` | false | 活动可领红点计数，大于 0 时显示 |
| `btn_entryGoldShop` | Button | `panel_topEntries` | true | 打开金豆商城入口 |
| `btn_entryAccessoryShop` | Button | `panel_topEntries` | true | 打开配件商店入口 |
| `btn_entrySkinShop` | Button | `panel_topEntries` | true | 打开战舰商城入口 |
| `panel_currencyBar` | Layout | `panel_m3HudRoot` | true | 右上货币余额展示条 |
| `label_beriBalance` | TextLabel | `panel_currencyBar` | true | 万贝里紧凑缩写余额（严格超过 10,000 才进位） |
| `label_diamondBalance` | TextLabel | `panel_currencyBar` | true | 钻石千分位余额 |
| `panel_marqueeBar` | Layout | `panel_m3HudRoot` | false | 顶部独立走马灯行，位于入口栏下方且不遮挡赏格前五 |
| `rtxt_marqueeBanner` | RichTextLabel | `panel_marqueeBar` | true | 富文本双广播内容（终结广播绿标击沉者、红标目标） |
| `panel_steerControl` | Layout | `panel_m3HudRoot` | false | 左下原生摇杆安全避让占位容器（视觉与交互均由蛋仔原生摇杆承载，不再自绘叠层假摇杆） |
| `panel_bottomCenter` | Layout | `panel_m3HudRoot` | true | 下方中央生命、经验、待选与五弹位容器 |
| `bar_hp` | LoadingBar | `panel_bottomCenter` | true | 战舰生命条 |
| `label_hp` | TextLabel | `bar_hp` | true | 当前生命与最大生命文本 |
| `btn_pendingSkill` | Button | `panel_bottomCenter` | false | 待选技能入口按钮，有待选次数时显示，可收起不阻断战斗 |
| `label_pendingSkillCount` | TextLabel | `btn_pendingSkill` | true | 待选技能剩余次数角标 |
| `bar_xp` | LoadingBar | `panel_bottomCenter` | true | 等级经验进度条 |
| `label_levelXp` | TextLabel | `bar_xp` | true | 等级与经验文本（满级显「满级」） |
| `panel_ammoBar` | Layout | `panel_bottomCenter` | true | 五固定弹位横向容器 |
| `btn_ammoSlot_{i}` | Button | `panel_ammoBar` | true | 固定弹位 1～5：实心弹、霰弹、链弹、爆破弹、燃烧弹，新档默认选中第 2 格 |
| `img_ammoIcon_{i}` | Image | `btn_ammoSlot_{i}` | true | 弹药图标 |
| `img_ammoLock_{i}` | Image | `btn_ammoSlot_{i}` | false | 未解锁弹位锁定遮罩，未解锁格同步置为可见 |
| `label_ammoName_{i}` | TextLabel | `btn_ammoSlot_{i}` | true | 弹位名称文本 |
| `panel_actionCluster` | Layout | `panel_m3HudRoot` | true | 右下战斗动作按钮簇 |
| `btn_damageControl` | Button | `panel_actionCluster` | true | 损管技能按钮 |
| `ring_damageControlCD` | ProgressTimer | `btn_damageControl` | false | 损管冷却环形遮罩 |
| `btn_sprint` | Button | `panel_actionCluster` | true | 冲刺技能按钮 |
| `ring_sprintCD` | ProgressTimer | `btn_sprint` | false | 冲刺冷却环形遮罩 |
| `btn_autoAimToggle` | Button | `panel_actionCluster` | true | 自瞄开关，严格位于鱼雷按钮正上方 |
| `label_autoAimState` | TextLabel | `btn_autoAimToggle` | true | 自瞄开启/关闭/未解锁状态文本 |
| `btn_fireTorpedo` | Button | `panel_actionCluster` | true | 鱼雷发射按钮 |
| `ring_torpedoCD` | ProgressTimer | `btn_fireTorpedo` | false | 鱼雷冷却环形遮罩 |
| `panel_ramStatus` | Layout | `panel_actionCluster` | true | 被动无畏撞击就绪与冷却状态徽章 |
| `label_ramStatus` | TextLabel | `panel_ramStatus` | true | 被动撞击冷却倒计时或就绪文本 |
| `btn_fireCannon` | Button | `panel_actionCluster` | true | 主开炮按钮 |
| `ring_cannonCD` | ProgressTimer | `btn_fireCannon` | false | 火炮装填环形遮罩 |
| `mask_modalBackdrop` | Image | `panel_m3HudRoot` | false | 弹窗半透明底遮罩（战斗中开弹窗仍可受击） |
| `panel_statsModal` | Layout | `panel_m3HudRoot` | false | 数据统计弹窗容器（同服实时五榜与历史三榜） |
| `btn_statsClose` | Button | `panel_statsModal` | true | 关闭数据统计弹窗按钮 |
| `btn_statsModeRealtime` | Button | `panel_statsModal` | true | 切换至同服实时五榜模式 |
| `btn_statsModeHistory` | Button | `panel_statsModal` | true | 切换至历史三榜与贡献榜模式 |
| `panel_statsTabs` | Layout | `panel_statsModal` | true | 榜单页签栏 |
| `btn_statsTab_{i}` | Button | `panel_statsTabs` | true | 实时五榜或历史四榜页签按钮 |
| `label_statsFallbackNotice` | TextLabel | `panel_statsModal` | false | 贡献榜待核实兜底说明文案，触发兜底时显示 |
| `list_statsRows` | ListView | `panel_statsModal` | true | 榜单滚动区（移出本人并保留他人原名次） |
| `img_statsSelfDivider` | Image | `panel_statsModal` | false | 本人固定底行上方的分隔线，本人在榜时显示 |
| `panel_statsPinnedSelf` | Layout | `panel_statsModal` | false | 固定在底部的本人完整行，显示本人真实名次 |
| `panel_activityModal` | Layout | `panel_m3HudRoot` | false | 免费活动任务弹窗容器 |
| `btn_activityClose` | Button | `panel_activityModal` | true | 关闭活动弹窗按钮 |
| `panel_signIn7d` | Layout | `panel_activityModal` | true | 七日签到区域容器 |
| `btn_signInDay_{i}` | Button | `panel_signIn7d` | true | 第 1～7 日签到格子（断签续领、手动点击领取） |
| `btn_dailyShare` | Button | `panel_activityModal` | true | 每日分享按钮（每日 100 钻石） |
| `panel_taskLike` | Layout | `panel_activityModal` | true | 点赞永久任务卡片（100 钻石） |
| `panel_taskFavorite` | Layout | `panel_activityModal` | true | 收藏永久任务卡片（150 钻石） |
| `panel_taskSubscribe` | Layout | `panel_activityModal` | true | 订阅永久任务卡片（200 钻石） |
| `label_subscribeStatus` | TextLabel | `panel_taskSubscribe` | true | 订阅状态文本（已领取/待达成/待核实） |
| `panel_inviteSection` | Layout | `panel_activityModal` | true | 邀请首次进图 5 档进度容器 |
| `label_inviteSyncNotice` | TextLabel | `panel_inviteSection` | false | 分享统计未就绪提示条（保留已保存进度） |
| `panel_inviteTier_{i}` | Layout | `panel_inviteSection` | true | 邀新 1/3/5/10/20 人档位卡片 |
| `panel_fanClubReward` | Layout | `panel_activityModal` | true | 粉丝团 1～30 级（每级 100 万贝里）补领区 |
| `label_fanClubPendingNotice` | TextLabel | `panel_fanClubReward` | false | 超出已核实等级范围的待核实提示 |
| `label_skinGoalHint` | TextLabel | `panel_activityModal` | true | 免费钻石距 6,800 钻石皮肤缺口或余量提示 |

## 三、交互逻辑

### 功能组：左上赏格前五折叠

#### 交互 1：点击切换赏格前五展开与收起

| 字段 | 内容 |
|------|------|
| 触发方式 | 点击 |
| 触发节点 | `btn_toggleTop5` |
| 效果描述 | 在展开态与收起态之间切换赏格前五面板，收起时仅保留顶部标题栏并释放左上视野，不遮挡顶部走马灯或左下舵盘 |

**中间态：**

| 节点 | 属性变化 | 持续时间 |
|------|---------|---------|
| `list_top5Rows` | Visible 在 true 与 false 之间切换 | 持续至再次点击 |
| `panel_top5Bounty` | 高度在展开高度与收起高度之间切换 | 持续至再次点击 |

**结束态：**

| 节点 | 属性恢复 |
|------|---------|
| `btn_toggleTop5` | TouchEnabled = true，文案指示下一次切换方向 |

### 功能组：五固定弹位切换

#### 交互 2：点击固定弹位切换当前弹药

| 字段 | 内容 |
|------|------|
| 触发方式 | 点击 |
| 触发节点 | `btn_ammoSlot_{i}` |
| 效果描述 | 五个固定弹位恒定为实心弹、霰弹、链弹、爆破弹、燃烧弹，新档默认选中第 2 格霰弹。点击已解锁弹位立即切换选中高亮并共享火炮装填进度；点击未解锁弹位保持原选中格不变 |

**中间态：**

| 节点 | 属性变化 | 持续时间 |
|------|---------|---------|
| `btn_ammoSlot_{i}` | 已解锁时切换为选中态高亮边框，未解锁时保持锁定状态不变 | 持续至下次有效切换 |

**结束态：**

| 节点 | 属性恢复 |
|------|---------|
| `panel_ammoBar` | 始终恰好有 1 个已解锁弹位处于选中态 |

### 功能组：数据统计面板与本人固定底行

#### 交互 3：打开、切换与关闭数据统计面板

| 字段 | 内容 |
|------|------|
| 触发方式 | 点击 |
| 触发节点 | `btn_entryStats` |
| 效果描述 | 打开数据统计弹窗，默认展示同服实时赏格榜九列数据；本人在榜时，本人行从滚动区移出并经分隔线固定在底部展示真实名次，滚动区其余玩家严格保留原全局排名 |

**中间态：**

| 节点 | 属性变化 | 持续时间 |
|------|---------|---------|
| `mask_modalBackdrop` | Visible = true | 持续至点击 `btn_statsClose` |
| `panel_statsModal` | Visible = true | 持续至点击 `btn_statsClose` |
| `img_statsSelfDivider` | 本人在榜时 Visible = true，不在榜时 Visible = false | 持续至关闭弹窗 |
| `panel_statsPinnedSelf` | 本人在榜时 Visible = true 且显示真实排名与九列数据 | 持续至关闭弹窗 |

**结束态：**

| 节点 | 属性恢复 |
|------|---------|
| `mask_modalBackdrop` | 点击 `btn_statsClose` 后 Visible = false |
| `panel_statsModal` | 点击 `btn_statsClose` 后 Visible = false |

#### 交互 4：切换至历史榜并触发贡献榜兜底

| 字段 | 内容 |
|------|------|
| 触发方式 | 点击 |
| 触发节点 | `btn_statsModeHistory` |
| 效果描述 | 切换至历史三榜视图；当贡献榜口径尚未核实时，默认兜底展示历史最大赏格并显示待核实提示文案，同时保持本人底行固定与他人原名次不变 |

**中间态：**

| 节点 | 属性变化 | 持续时间 |
|------|---------|---------|
| `label_statsFallbackNotice` | 贡献榜未核实时 Visible = true，核实后 Visible = false | 持续至切回实时榜或关闭弹窗 |

**结束态：**

| 节点 | 属性恢复 |
|------|---------|
| `list_statsRows` | 展示生效历史榜单的其余玩家行并保留原始名次 |

### 功能组：免费活动任务面板

#### 交互 5：打开活动面板并手动领取今日签到

| 字段 | 内容 |
|------|------|
| 触发方式 | 点击 |
| 触发节点 | `btn_entryActivity` |
| 效果描述 | 打开免费活动面板，展示七日签到、每日分享、赞藏订、邀新五档与粉丝团补领状态；点击处于可领态的 `btn_signInDay_{i}` 后向服务端发起领取，到账后同步更新已领态与顶部红点计数 |

**中间态：**

| 节点 | 属性变化 | 持续时间 |
|------|---------|---------|
| `mask_modalBackdrop` | Visible = true | 持续至点击 `btn_activityClose` |
| `panel_activityModal` | Visible = true | 持续至点击 `btn_activityClose` |
| `label_inviteSyncNotice` | 分享统计未就绪时 Visible = true 且不清空已领档位 | 持续至统计就绪 |
| `label_fanClubPendingNotice` | 粉丝团等级超过已核实上限时 Visible = true | 持续至关闭弹窗 |

**结束态：**

| 节点 | 属性恢复 |
|------|---------|
| `mask_modalBackdrop` | 点击 `btn_activityClose` 后 Visible = false |
| `panel_activityModal` | 点击 `btn_activityClose` 后 Visible = false |
| `label_activityBadge` | 可领项归零后 Visible = false |

### 功能组：独立走马灯双广播

#### 交互 6：击沉事件触发同服双广播队列播报

| 字段 | 内容 |
|------|------|
| 触发方式 | 自动触发 |
| 触发节点 | `panel_marqueeBar` |
| 效果描述 | 收到击沉事件后，若目标冻结连杀达到 5 及以上且击沉者达到新连杀里程碑，严格按「先终结广播、再新连杀广播」顺序依次播报；终结广播以绿色标击沉者、红色标目标、金色标冻结赏格；队空后隐藏走马灯行 |

**中间态：**

| 节点 | 属性变化 | 持续时间 |
|------|---------|---------|
| `panel_marqueeBar` | Visible = true | 每条 `DEFAULT_BANNER_DURATION_SECONDS` 秒 |
| `rtxt_marqueeBanner` | 依次展示终结广播富文本与新连杀广播富文本 | 每条 `DEFAULT_BANNER_DURATION_SECONDS` 秒 |

**结束态：**

| 节点 | 属性恢复 |
|------|---------|
| `panel_marqueeBar` | Visible = false |

**定时器参数：**

| 参数 | 值 |
|------|-----|
| interval | 4 秒 |
| repeatCount | 2 |
| 总时长 | 8 秒 |

## 四、关键常量

| 常量名 | 值 | 用途 |
|--------|-----|------|
| `hud_layout.BASE_WIDTH` | 1920 | 响应式布局基准屏幕宽度（像素） |
| `hud_layout.BASE_HEIGHT` | 1080 | 响应式布局基准屏幕高度（像素） |
| `hud_layout.SAFE_INSET_BASE` | 20 | 基准分辨率下四周安全边距（像素） |
| `hud_layout.TOP5_EXPANDED_HEIGHT` | 256 | 左上赏格前五展开态高度（像素） |
| `hud_layout.TOP5_COLLAPSED_HEIGHT` | 46 | 左上赏格前五收起态高度（像素） |
| `hud_layout.AMMO_SLOT_COUNT` | 5 | 下方中央固定弹位数量 |
| `hud_layout.DEFAULT_AMMO_SLOT_INDEX` | 2 | 新档默认选中弹位序号（第 2 格霰弹） |
| `hud_layout.DEFAULT_AMMO_ID` | 1 | 新档默认选中弹药业务编号（霰弹） |
| `currency_format.YI_THRESHOLD_WAN` | 10000 | 万贝里进位至亿贝里的严格阈值（大于此值才进位） |
| `currency_format.ZHAO_THRESHOLD_WAN` | 100000000 | 亿贝里进位至兆贝里的严格阈值（大于此值才进位） |
| `stats_panel_view.STATS_COLUMN_COUNT` | 9 | 同服实时五榜共用列数 |
| `broadcast_banner_view.TITLE_FONT_SIZE_DELTA` | 3 | 船顶称号相对玩家名的字号增量（比名字大 3 字号） |
| `broadcast_banner_view.DEFAULT_NAME_FONT_SIZE` | 20 | 船顶玩家名默认字号 |
| `broadcast_banner_view.RED_NAME_STREAK_THRESHOLD` | 5 | 触发红名与终结广播的连杀下限（同步 `bounty_rules.RED_NAME_STREAK`） |
| `broadcast_banner_view.GODLIKE_STREAK_THRESHOLD` | 10 | 切换超神模板与 1.5 倍体积的连杀下限（同步 `bounty_rules.GODLIKE_STREAK`） |
| `broadcast_banner_view.GODLIKE_VOLUME_FACTOR` | 1.5 | 十杀超神船体体积倍率（同步 `bounty_rules.GODLIKE_VOLUME_FACTOR`） |
| `broadcast_banner_view.GODLIKE_AXIS_SCALE` | 1.144714... | 十杀超神单轴线性缩放 `1.5^(1/3)`（同步 `bounty_rules.GODLIKE_AXIS_SCALE`） |
| `broadcast_banner_view.DEFAULT_BANNER_DURATION_SECONDS` | 4 | 单条独立走马灯广播的展示时长（秒） |
| `activity_panel_view.SIGN_IN_TOTAL_DIAMONDS` | 4300 | 七日签到累计总钻石数（同步 `activity_catalog`） |
| `activity_panel_view.INVITE_TOTAL_DIAMONDS` | 12820 | 邀请首次进图五档累计总钻石数（同步 `activity_catalog`） |
| `activity_panel_view.FAN_CLUB_MAX_LEVEL` | 30 | 粉丝团策划最高奖励等级（同步 `activity_catalog`） |
| `activity_panel_view.FAN_CLUB_DEFAULT_VERIFIED_MAX_LEVEL` | 3 | 粉丝团平台接口已核实默认等级上限（同步 `activity_catalog`） |
| `activity_panel_view.ENTRY_SKIN_DIAMOND_PRICE` | 6800 | 免费活动进度条对齐的入门皮肤钻石价（同步 `commerce_catalog`） |

## 五、设计意图

#129 主屏重构（16:9 主画布 + 方案 Y 海盗木船暖棕古铜风 + 2A 去双层套圈 + 3B 右手弧形键位）。顶栏三段齐平贴顶：左上赏格前五仅避开正式发布态最左侧返回按钮与下方系统商城；右上货币条、奖励状态面板与奖励提示条等宽且严格共右轴线，避开最右上系统警告图标；走马灯位于五入口正下方。底部去巨型底盒，使用原生 11180 异形血条框、细经验条与五枚正圆去套圈弹药键，左下直接使用原生摇杆。右下采用右手拇指弧形大热区（右列下至上依次为开炮、鱼雷、索敌/自瞄，左弧为损管、冲刺，被动撞击为只读古铜小牌匾，拖瞄取消区独立置于左上方开阔海面）。

本套 UI 视图规则模块覆盖《百人海战大乱斗》M3 阶段完整战斗主屏 HUD、同服实时五榜与历史三榜数据统计面板、免费活动任务面板、独立双广播走马灯以及船顶称号与红名表现。所有模块保持纯 Lua 零引擎依赖，先通过离线单测与本地 HTML 预览验证视觉布局和数学无重叠边界，再交由 M3-INT2 宿主装配层统一创建运行时 EggyUI 节点，并由 M3-E1 完成集中集成试玩与实机截图验收。

主屏采用以 1920x1080 为基准的等比安全区缩放策略，确保在 1280x720、1920x1080、2560x1440 等主流 PC 分辨率下，左上可收起赏格前五、顶部五功能入口、右上货币条、顶部独立走马灯行、左下舵盘、下方中央五固定弹位以及右下战斗动作簇彼此保持明确间距且严格无重叠。其中下方五固定弹位锁定为「实心弹、霰弹、链弹、爆破弹、燃烧弹」顺序、新档默认选中第 2 格霰弹，右下自瞄开关严格锚定在鱼雷按钮正上方，避免玩家误触。

所有金额显示均经单一格式化器处理：内部计算与排序始终保留万贝里原值，仅在紧凑显示槽严格超过 10,000 时逐级进位到亿贝里与兆贝里，交易明细则完整保留千分位万贝里原值，防止四舍五入或误进位造成对账歧义。数据统计面板通过「滚动区移出本人 + 底部固定分隔线本人行」的结构，确保百人同服下玩家无论排在第 1 名还是第 100 名都能一眼看清自身真实名次，同时不破坏滚动区其他玩家的原始名次序号。

免费活动面板与双广播系统着重处理边界与平台缺口：订阅与粉丝团超 3 级奖励在平台接口核实前明确标注「待核实」，分享统计未就绪时保护已存邀新进度不归零；船顶称号严格按五榜固定顺序排列后再挂临时称号「称号终结者」，采用比玩家名大 3 字号的红字金边样式以在混战海面保持高辨识度；同一次击沉同时触发终结与新连杀时，独立走马灯队列按先终结后新连杀顺序完整播报，不互相覆盖。
