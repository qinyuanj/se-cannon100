{
  "type": "suite",
  "tags": [],
  "help": "pre-commit、CI 与里程碑验收共用的分级门禁",
  "prune": false,
  "parallel": true
}
# 仓库门禁

每页一条命令。`inputs` 列出命令读取的全部仓库路径（支持 `:(exclude)<path>` 排除子目录），内容与上次通过时一致则直接复用结果。带 `slow` 标签的重型页面（`LoadProbes`、`Transport`、`Revive`、`Growth`）仅在 `-All`、`-Fresh`（PR CI）或 `-Page` 时运行。测试金字塔分级与触发规范见 `docs/testing-pyramid.md`。

```agnesse
define COMMAND_PATTERN
python tools/agnesse/serve.py
```

```agnesse
contents
```
