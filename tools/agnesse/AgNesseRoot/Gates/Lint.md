{
  "type": "test",
  "tags": ["l0"],
  "help": "L0 全仓 Lua 语法与 Luacheck 零告警检查",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Lint |
| --- | --- | --- | --- |
| inputs | .busted .luacheckrc client common server tools tests data |
| check | exit code of | busted --run=full tests/native/lint_test.lua | 0 |
