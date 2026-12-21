# Domain Docs

本仓是 single-context。工程技能在探索代码库时，按下述方式使用本仓**可能已经懒建**的领域文档。

## 探索前：如已有，先读

- 仓库根的 `GLOSSARY.md`（若存在）。
- 若存在 `GLOSSARY-MAP.md`：它指向每个上下文的 `GLOSSARY.md`，读与当前主题相关的各份。
- 与你要动的领域相关的 `docs/adr/` 决策（若存在）；multi-context 时也看 `src/<context>/docs/adr/`。

这些文件目前可能还不存在。**不存在就静默继续**：不要报缺失，也不要主动建议预建。领域文档由 `/domain-modeling`（经 `/grill-with-docs`、`/improve-codebase-architecture` 到达）**懒建**——只有真实的术语或决策被敲定时，才创建 `GLOSSARY.md` 或 `docs/adr/`。开局不预建。

## 文件结构（创建之后）

Single-context（本仓的形态）：

```
/
├── GLOSSARY.md
├── docs/adr/
│   ├── 0001-<决策>.md
│   └── 0002-<决策>.md
├── client/
├── common/
├── server/
└── tools/
```

如果以后出现 `GLOSSARY-MAP.md`，就是 multi-context：它把每个上下文的 `GLOSSARY.md` 串起来；system-wide ADR 放 `docs/adr/`，各上下文 ADR 放 `src/<context>/docs/adr/`。

## 使用术语表的词汇

产出中一旦出现领域概念（issue 标题、重构提议、假设、测试名称），使用 `GLOSSARY.md`（若已存在）中定义的术语，不要漂移到术语表明确回避的同义词。

如果需要的概念还没有收录：先确认是不是在发明项目不用的语言（重新考虑）；也可能是真实的术语缺口，记下来交给 `/domain-modeling`。

## 标记 ADR 冲突

`docs/adr/` 若已有决策，而你的产出与它冲突，要显式提出，不要静默覆盖：

> _Contradicts ADR-0007 (<title>), but worth reopening because…_
