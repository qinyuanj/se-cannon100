# Issue tracker: GitHub

本仓的 issue 与规格放在 GitHub Issues：`qinyuanj/se-cannon100`（公开仓库）。所有操作走 `gh` CLI。

## 约定

- **确认目标仓库**：`gh` 会从 `git remote -v` 推断仓库；每个会话第一次 `gh issue create` 前，先 `gh repo view --json nameWithOwner` 确认是 `qinyuanj/se-cannon100`。不要往其他仓库建本仓的 issue。
- **公开仓库**：不要把本机绝对路径、用户名、凭据或私有 workspace 细节写进 issue、评论或 PR 正文；占位路径用 `D:/path/to/LuaSource_<你的地图名>`。
- **创建**：`gh issue create --title "..." --body "..."`。多行正文用 heredoc。
- **阅读**：`gh issue view <number> --json number,title,body,labels,comments`。
- **列出**：`gh issue list --state open --json number,title,body,labels,comments --jq '[.[] | {number, title, body, labels: [.labels[].name], comments: [.comments[].body]}]'`，按需加 `--label` / `--state`。
- **设为子任务（sub-issue）**：`gh issue create --parent <parent> ...`，或事后 `gh issue edit <parent> --add-sub-issue <child>`（`gh` 2.94+）。旧版 `gh`：`gh api --method POST repos/<owner>/<repo>/issues/<parent>/sub_issues -F sub_issue_id=<child-db-id>`（是数据库 id）。没有 sub-issue 能力时，在子 issue 正文顶部写 `Part of #<parent>`。
- **阻塞关系（Blocking）**：用 GitHub 原生的 issue dependencies：`gh issue create --blocked-by <n>,<n> ...`，或 `gh issue edit <child> --add-blocked-by <blocker>`（`gh` 2.94+）。旧版：`gh api --method POST repos/<owner>/<repo>/issues/<child>/dependencies/blocked_by -F issue_id=<blocker-db-id>`，其中 `<blocker-db-id>` 用 `gh api repos/<owner>/<repo>/issues/<n> --jq .id` 取数字数据库 id，不是 `#number`。无法用依赖时，在子 issue 正文顶部写 `Blocked by: #<n>, #<n>`；所有 blocker 关闭才算解除阻塞。
- **数未关闭的 blocker**：`gh api repos/<owner>/<repo>/issues/<n> --jq .issue_dependencies_summary.blocked_by`（只计仍开启的；0 即可以开始）。`gh issue view <n> --json blockedBy` 会包含已关闭的，需要自己过滤：`--jq '[.blockedBy.nodes[] | select(.state == "OPEN")] | length'`。
- **评论**：`gh issue comment <number> --body "..."`。
- **加 / 减标签**：`gh issue edit <number> --add-label "..."` / `--remove-label "..."`。标签词汇见 `docs/agents/triage-labels.md`；先 `gh label list` 确认存在，缺的用 `gh label create <name>` 补建。
- **关闭**：先 `gh issue comment <number> --body "..."` 说明理由，再 `gh issue close <number>`。已关闭的 issue 上 `gh issue close --comment` 会丢掉评论还返回 0，别用它补评论。
- PR 与 issue 共用编号；裸 `#42` 可能是 PR。用 `gh pr view 42` / `gh issue view 42` 分辨。

## Pull requests as a triage surface

**PRs as a request surface: no.**

## When a skill says "publish to the issue tracker"

Create a GitHub issue in `qinyuanj/se-cannon100`.

## When a skill says "fetch the relevant ticket"

Read it as in **Read an issue** above.
