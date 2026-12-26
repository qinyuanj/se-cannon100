# SE 试玩与实机验收

在仓库根用 PowerShell 7 执行。`$CLI` 指 `editor-cli`。先用 `editor-instances list` 确认本图的精确地图名、进程 ID 或 HTTP 端口。试玩前用 `code diff --workspace <宿主目录>` 核对在线版本。探针由 CLI 临时注入，运行时模块来自地图。

```powershell
pwsh -File tools/e2e/m0_smoke.ps1 -EditorInstance 百人海战大乱斗
pwsh -File tools/e2e/m0_smoke.ps1 -EditorInstance 百人海战大乱斗 -Assets -OutDir tmp/m0-assets
pwsh -File tools/e2e/m0_smoke.ps1 -EditorInstance 百人海战大乱斗 -Voyage -OutDir tmp/m0-voyage
```

- **默认冒烟**核对双端首包、航次、战舰 Lv1 子件、商店关键控件、截图帧和会话错误。目视检查同目录的 `m0_smoke.png`，确认文字可读、比例正确、船体与角色在画面中。脚本自启的试玩会在退出时停止，`-KeepPlaying` 可保留现场。复用已有试玩时由发起者结束。
- **`-Assets`** 逐项加载清单。船体核对普通和十杀尺寸下的四向运动、镜像、挂点、装饰碰撞和回收。弹体核对网格、转向和碰撞开关。岛礁核对旋转后子件、碰撞数量、横向树干射线和穿冠射线。每项独立注入并回收临时实例。`runtime` 记录本轮实测，`gaps` 来自清单。
- **证据汇总**默认扫描 `tmp/asset-previews`，可用 `-PreviewDir` 指定目录。按[命名规范](asset-official-selection.md#65-文件命名与存放路径约定)核对 PNG 文件头和宽高。可用 `-ReopenDir` 指向对应批次的历史回执目录，其中 `sessions.json` 记录不同的 `oldPid`、`newPid` 及 `cleanBefore`、`cleanAfter`，`saved.json` 和 `reopened.json` 的 `prefabs` 按 URI 映射名称。缺少回执时 `reopen` 标为 `pending`。图像或重开证据缺失时 `assets.evidence_complete` 为假。美术验收按[资产流程](assets-and-map.md#混合搬迁流水线与保底重组)审图。
- **`-Voyage`** 使用正常键盘输入，要求单人、单船、尚未经过检查点的新航次。按船速和航线配置经过北、东、南、西四点，检查角色站位、炮口跟随、双端进度和北岸停船余量，再驶回北侧。完成绕岛会按正常记账链路增加测试进度。重复完整试航需重开试玩。

## 长任务交接

默认检查点为 `tmp/m0-smoke/summary.json`。分批执行时为各批指定独立 `-OutDir`。每个资产与每个航行采样点完成后更新摘要。

1. 接手先核对 `updated_at`、`git_head`、`worktree_dirty` 与当前检出。检查 `map_id`、`editor_state`、`play_session` 和实时 `status --json`，确认宿主代码差异。
2. 按 `requested`、`phase`、`assets.pending`、`voyage.samples` 和 `error` 确认停点。切换了实例或航次时重新采集该轮证据。绕岛检查若在记账后失败，重试前先回读进度。
3. 清理临时目录前，将待上传的商店母图、成品图与验收回执一起归档。

`all_passed` 覆盖本轮请求的自动化检查，退出码 0 表示通过。保存与重开需要单独执行并提供回执。运行中断时查最后写入的阶段和错误。

## 试玩、截图与分辨率

- `play start` / `play restart` 成功只确认启动请求已提交。轮询 `$CLI status --json` 至 `in_game_runtime=true` 且 `editor_state=playing`，再等约 3 秒让 Lua `space` 就绪。加载期间 `in_game_runtime` 可能已为真，此时 `exec` 会报 `game VM not ready`。
- `play stop` 成功后必须轮询到 `edit_mode=true`、`in_game_runtime=false`、`editor_state=idle`，再执行下一次编辑或启动。`play_session` 可能保留最近一次试玩会话 ID，不能用它是否为空判断当前是否在试玩。
- 预览分辨率只能在编辑模式切换，启动试玩后无法更改。多分辨率验收按「编辑模式切分辨率 → `play start` → `screenshot game` → `play stop` 回编辑模式」循环。
- `screenshot game` 要求编辑器窗口在前台且非最小化，否则触发 `FRAME_NEAR_BLACK`。

## 向量与颜色

- 传给引擎 API 与 EUI 节点属性的向量和颜色使用 `Vector2.New` / `Vector3.New` / `Color.New`；纯 Lua 离线配置表可保留 `{ r, g, b, a }` 并在边界适配器统一转换。

## EUI

- 销毁 `EUISceneNode`：先设子 label 与 root `Visible = false`，再 `RemoveFromParent()` 并显式调用 `Destroy()`。只调 `RemoveFromParent() + Release()` 会让 3D 头顶文本永久残留浮空，不随玩家阵亡消失。
- `EggyUnit:SetScale` 必须传 `Vector3.New(s, s, s)`，不要传三个数字，否则运行时报 `attempt to index a number value (local 'scale')`，体型缩放失效。
