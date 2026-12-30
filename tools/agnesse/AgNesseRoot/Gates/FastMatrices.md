{
  "type": "test",
  "tags": ["l2"],
  "help": "L2 快速矩阵与机器人回归（机器人、账本随机、720 邀新、240 历史榜）",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | FastMatrices |
| --- | --- | --- | --- |
| inputs | common :(exclude)common/domain/release_manifest.lua :(exclude)common/assets/official_catalog.lua :(exclude)common/assets/custom_image_manifest.lua :(exclude)common/packages server tests/support/bot_runner_fixture.lua tests/support/datastore_fixture.lua tests/support/m3_test_helpers.lua tests/support/ordered_signal.lua tests/native/helper.lua tests/unit/se_cannon100/slow/bot_runner_test.lua tests/unit/se_cannon100/slow/m1_random_replay_test.lua tests/unit/se_cannon100/slow/m3_invite_matrix_test.lua tests/unit/se_cannon100/slow/m3_history_rank_matrix_test.lua .busted |
| check | exit code of | busted --run=full tests/unit/se_cannon100/slow/bot_runner_test.lua tests/unit/se_cannon100/slow/m1_random_replay_test.lua tests/unit/se_cannon100/slow/m3_invite_matrix_test.lua tests/unit/se_cannon100/slow/m3_history_rank_matrix_test.lua | 0 |
