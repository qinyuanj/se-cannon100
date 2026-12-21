# se-cannon

Lua 5.4 工程起点；玩法和地图配置尚未定义。范围与命令见 `README.md`。

- 提交前运行 `lua tools/cli.lua test full --compact`。它只证明语法、结构、分层和文本基线；玩法或运行时需要另验。
- `common/` 保持纯 Lua 且不得 `require` `client/` 或 `server/`；`client/` 与 `server/` 互不依赖。具体规则在 `tools/test.lua`。
- 接入编辑器、引擎 API、素材或工具链时，先在本仓写明公开契约与来源；其他地图的配置、内部路径和历史不进入本仓。
- 增加或移动 Lua 文件后重跑校验。只有有意变更结构基线时才改 `tools/test.lua` 的锚点。
- 思考、回复、注释与文档用中文；标识符、路径和命令保留英文。
