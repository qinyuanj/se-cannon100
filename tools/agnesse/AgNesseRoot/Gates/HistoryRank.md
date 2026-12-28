{
  "type": "test",
  "tags": ["slow"],
  "help": "240 组净击杀乱序重放",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | HistoryRank |
| --- | --- | --- | --- |
| inputs | common server tests/support tests/unit/se_cannon100/slow/m3_history_rank_matrix_test.lua .busted tests/native/helper.lua |
| check | exit code of | busted --run=full tests/unit/se_cannon100/slow/m3_history_rank_matrix_test.lua | 0 |
