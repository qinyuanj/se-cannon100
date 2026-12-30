{
  "type": "test",
  "tags": ["l0"],
  "help": "L0 仓库机械契约：目录、分层架构、编码与 spoke 校验",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Contracts |
| --- | --- | --- | --- |
| inputs | .busted .emmyrc.json .gitattributes .gitignore .luacheckrc AGENTS.md CODING_STANDARD.md GLOSSARY.md README.md eggy.json policy.edn uml-quality.json .github client common server tools tests data docs |
| check | exit code of | busted --run=full tests/native/repo_contracts_test.lua | 0 |
