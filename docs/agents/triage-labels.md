# Triage Labels

The skills speak in terms of five canonical triage roles. This file maps those roles to the actual label strings used in this repo's issue tracker.

| Label in mattpocock/skills | Label in our tracker (`qinyuanj/se-cannon100`) | Meaning |
| -------------------------- | ------------------------------------------- | ------- |
| `needs-triage`             | `needs-triage`                              | 维护者需要评估这个 issue |
| `needs-info`               | `needs-info`                                | 等待报告者补充信息 |
| `ready-for-agent`          | `ready-for-agent`                           | 规格完整，可交给 AFK agent 实现 |
| `ready-for-human`          | `ready-for-human`                           | 需要由人来实现 |
| `wontfix`                  | `wontfix`                                   | 不会处理 |

When a skill mentions a role (e.g. "apply the AFK-ready triage label"), use the corresponding label string from this table.

`gh label list -R qinyuanj/se-cannon100` 可以先看哪些标签已存在；缺的角色标签用 `gh label create <name>` 补建，不要用近似名称替代上表五个名字。
