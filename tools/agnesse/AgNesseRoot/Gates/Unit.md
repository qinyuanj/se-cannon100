{
  "type": "test",
  "tags": [],
  "help": "玩法规则与视图用例",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Unit |
| --- | --- | --- | --- |
| inputs | client common server data tools tests .busted |
| check | exit code of | busted --run=full tests/unit/se_cannon100 | 0 |
