{
  "type": "test",
  "tags": ["l2"],
  "help": "L2 宿主集成、全外观与百船客户端离线用例",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | UnitHost |
| --- | --- | --- | --- |
| inputs | client common server data tests/unit/se_cannon100/integration tests/support tests/fixtures tests/native/helper.lua .busted |
| check | exit code of | busted --run=full tests/unit/se_cannon100/integration | 0 |
