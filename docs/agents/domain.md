# Domain Docs

本仓是 single-context，仓库根的 `GLOSSARY.md` 与 `docs/adr/` 现已存在。工程技能在探索与设计时，按下述方式读取并增量维护领域文档。

## 探索前先读

- 仓库根的 `GLOSSARY.md`。
- 若存在 `GLOSSARY-MAP.md`：它指向每个上下文的 `GLOSSARY.md`，读与当前主题相关的各份。
- 与你要动的领域相关的 `docs/adr/` 决策；multi-context 时也看 `src/<context>/docs/adr/`。

领域文档由 `/domain-modeling` 按需增量维护。术语落定后补充 `GLOSSARY.md`，符合 ADR 条件的决策落定后在 `docs/adr/` 记录。不为未决概念预写占位条目或草稿 ADR。

## 文件结构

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

产出中一旦出现领域概念（issue 标题、重构提议、假设、测试名称），使用 `GLOSSARY.md` 中定义的术语，不要漂移到术语表明确回避的同义词。

如果需要的概念还没有收录：先确认是不是在发明项目不用的语言（重新考虑）；也可能是真实的术语缺口，记下来交给 `/domain-modeling`。

## 标记 ADR 冲突

产出与现行 `docs/adr/` 决策冲突时，要显式提出，不要静默覆盖：

> _Contradicts ADR-0007 (<title>), but worth reopening because…_
