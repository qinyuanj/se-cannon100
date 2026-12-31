{
  "type": "test",
  "tags": ["l1"],
  "help": "L1 纯规则与视图快速单测（零 tools 依赖）",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | UnitRules |
| --- | --- | --- | --- |
| inputs | client common server data tools/e2e/m1_sync_probe.lua tests/unit/se_cannon100 :(exclude)tests/unit/se_cannon100/integration :(exclude)tests/unit/se_cannon100/slow tests/support tests/fixtures tests/native/helper.lua .busted |
| check | exit code of | busted --run=full tests/unit/se_cannon100 | 0 |
