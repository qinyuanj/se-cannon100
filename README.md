# se-cannon

`se-cannon` 的工程起点：建立 Lua 5.4 的 `client/`、`common/`、`server/` 分区、仓库结构校验和只读 CI。

当前只有工程骨架和静态校验，不含可运行地图、玩法逻辑、素材、宿主 API 或编辑器配置。

## 校验

要求 Lua 5.4，在仓库根运行：

```sh
lua tools/cli.lua test full
lua tools/cli.lua test full --compact
lua tools/cli.lua --help
```

`test full` 是最小质量门，检查：

- 全仓 `.lua` 的 Lua 5.4 语法；
- `client/`、`common/`、`server/`、`tools/` 分区和入口锚点；
- `common/` 不依赖 `client/` 或 `server/`，`client/` 与 `server/` 互不依赖（字面 `require`）；
- 受检文本无 BOM、使用 LF 并以换行结尾。

这是静态检查，不是玩法、运行时或地图验收。GitHub Actions 使用同一入口，权限仅为 `contents: read`。

## 布局

- `client/`：客户端入口占位。
- `common/`：三端共享的纯 Lua 模块；目前只有仓库身份。
- `server/`：服务端入口占位。
- `tools/`：无第三方依赖的 Lua 5.4 命令入口和静态校验器。
