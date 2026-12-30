{
  "type": "test",
  "tags": ["l1"],
  "help": "L1 CLI 与工程工具单测（与业务代码及 E2E 探针解耦）",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | CliTools |
| --- | --- | --- | --- |
| inputs | tools :(exclude)tools/e2e :(exclude)tools/agnesse common/assets tests/native/cli tests/support tests/native/helper.lua .busted .emmyrc.json policy.edn EggyAPI.lua |
| check | exit code of | busted --run=full tests/native/cli | 0 |
