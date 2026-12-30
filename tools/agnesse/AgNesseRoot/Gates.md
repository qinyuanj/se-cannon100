{
  "type": "suite",
  "tags": [],
  "help": "pre-commit、CI 与里程碑验收共用的分级门禁",
  "prune": false,
  "parallel": true
}
# 仓库门禁

每页一条命令。frontmatter 的 `tags` 声明唯一金字塔层级标签（`l0`、`l1`、`l2`、`l2.5`、`l3`），供 `tools/check.ps1 -Tier <层级>` 与 PR CI 分层作业筛选。`inputs` 列出命令读取的全部仓库路径（支持 `:(exclude)<path>` 排除子目录），内容与上次通过时一致则直接复用结果。带 `slow` 标签的 5 个 `l3` 重型页面（`LoadProbes`、`Transport`、`Revive`、`Growth`、`RepairMatrix`）仅在 `-All`、`-Fresh`、`-Tier l3`（PR CI 的 `l3-slow` 作业）或 `-Page` 时运行。测试金字塔分级与触发规范见 `docs/testing-pyramid.md`。

```agnesse
define COMMAND_PATTERN
python tools/agnesse/serve.py
```

```agnesse
contents
```
