{
  "type": "test",
  "tags": ["l3", "slow"],
  "help": "L3 M2 百船压测探针与客户端帧率日志回归",
  "prune": false
}

| import |
| --- |
| tools/agnesse/fixtures |

| script | gates.Gate | LoadProbes |
| --- | --- | --- | --- |
| inputs | client common server tools/e2e/m2_load.ps1 tools/e2e/m2_load_probe.lua tools/e2e/m2_load_client.lua tools/e2e/m2_load_stage.lua tools/e2e/m2_studio_frames.lua tools/e2e/m1_metrics_probe.lua tools/e2e/m1_helm_probe.lua tools/seam.lua tests/native/load tests/support/bot_runner_fixture.lua tests/support/datastore_fixture.lua tests/support/fs_fixture.lua tests/support/ordered_signal.lua tests/native/helper.lua .busted |
| check | exit code of | busted --run=full tests/native/load | 0 |
