{
  "type": "test",
  "tags": [],
  "help": "机器人模拟与账本随机回归",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | Bots |
| --- | --- | --- | --- |
| inputs | client common server tools tests/support tests/native/helper.lua tests/unit/se_cannon100/slow .busted |
| check | exit code of | busted --run=full tests/unit/se_cannon100/slow/bot_runner_test.lua tests/unit/se_cannon100/slow/m1_random_replay_test.lua | 0 |
