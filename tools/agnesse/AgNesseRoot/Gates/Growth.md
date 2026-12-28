{
  "type": "test",
  "tags": ["slow"],
  "help": "选技能状态枚举",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Growth |
| --- | --- | --- | --- |
| inputs | common tests/unit/se_cannon100/slow/m2_offline_enumeration_test.lua .busted tests/native/helper.lua |
| check | exit code of | busted --run=full tests/unit/se_cannon100/slow/m2_offline_enumeration_test.lua | 0 |
