{
  "type": "suite",
  "tags": [],
  "help": "pre-commit、CI 与 M1 验收共用的门禁",
  "prune": false,
  "parallel": true
}
# 仓库门禁

每页一条命令。`inputs` 列出命令读取的全部仓库路径，内容与上次通过时一致则直接复用结果。`.` 表示整个仓库。带 `slow` 标签的页面只在 `-All`、`-Fresh` 或 `-Page` 时运行。

```agnesse
define COMMAND_PATTERN
python tools/agnesse/serve.py
```

```agnesse
contents
```
