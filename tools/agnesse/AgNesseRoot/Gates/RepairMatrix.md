{
  "type": "test",
  "tags": ["l3", "slow"],
  "help": "L3 300 钻石 720 组补发重放",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | RepairMatrix |
| --- | --- | --- | --- |
| inputs | common server tests/support tests/unit/se_cannon100/slow/m4_repair_matrix_test.lua .busted tests/native/helper.lua |
| check | exit code of | busted --run=full tests/unit/se_cannon100/slow/m4_repair_matrix_test.lua | 0 |
