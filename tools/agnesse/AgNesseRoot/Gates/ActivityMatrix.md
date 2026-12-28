{
  "type": "test",
  "tags": ["slow"],
  "help": "720 组邀新排列重放",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | ActivityMatrix |
| --- | --- | --- | --- |
| inputs | common server tests/unit/se_cannon100/slow/m3_invite_matrix_test.lua .busted tests/native/helper.lua |
| check | exit code of | busted --run=full tests/unit/se_cannon100/slow/m3_invite_matrix_test.lua | 0 |
