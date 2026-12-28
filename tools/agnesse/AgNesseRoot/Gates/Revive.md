{
  "type": "test",
  "tags": ["slow"],
  "help": "720 组复活重放",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Revive |
| --- | --- | --- | --- |
| inputs | common server tests/support tests/unit/se_cannon100/slow/m2_revive_matrix_test.lua .busted tests/native/helper.lua |
| check | exit code of | busted --run=full tests/unit/se_cannon100/slow/m2_revive_matrix_test.lua | 0 |
