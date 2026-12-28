{
  "type": "test",
  "tags": [],
  "help": "语法、Luacheck、仓库契约、CLI 与探针",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Native |
| --- | --- | --- | --- |
| inputs | . |
| check | exit code of | busted --run=full tests/native | 0 |
